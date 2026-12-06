//
//  DockCleaner.swift
//  patcher
//
//  Dock tiles of removed app copies: once removal has removed a copy, a Dock tile pointing
//  at it is repointed at the copy kept in /Applications, or taken out when there's none.
//  Logged-in users' Docks are changed through their cfprefsd and the Dock is restarted;
//  logged-out users' Dock preferences are edited on disk.
//

import Foundation

/// The pure part: changes one Dock preferences dictionary.
enum DockTileEditor {

    enum Change: Equatable {
        /// The tile now points at `with`.
        case replaced(path: String, with: String)
        /// The tile was taken out.
        case removed(path: String)

        var path: String {
            switch self {
            case .replaced(let path, _), .removed(let path): return path
            }
        }
    }

    /// `removed`: app copies removal removed. `replacements`: removed copy → the copy kept in
    /// /Applications to point its tile at. A removed copy without one loses its tile, and so
    /// does any tile in Recent Applications. A tile whose replacement is already in the Dock
    /// is taken out rather than duplicated.
    static func update(_ dock: inout [String: Any], removed: [String],
                       replacements: [String: String]) -> [Change] {
        let removedPaths = Set(removed.map(normalize))
        let targets = Dictionary(replacements.map { (normalize($0.key), normalize($0.value)) },
                                 uniquingKeysWith: { first, _ in first })
        var changes: [Change] = []

        for section in ["persistent-apps", "recent-apps"] {
            guard let tiles = dock[section] as? [[String: Any]] else { continue }
            var present = Set(tiles.compactMap(path(of:)))
            var kept: [[String: Any]] = []
            var changed = false
            for var tile in tiles {
                guard let path = path(of: tile), removedPaths.contains(path) else {
                    kept.append(tile)
                    continue
                }
                changed = true
                if section == "persistent-apps", let target = targets[path], !present.contains(target) {
                    retarget(&tile, to: target)
                    present.insert(target)
                    kept.append(tile)
                    changes.append(.replaced(path: path, with: target))
                } else {
                    changes.append(.removed(path: path))
                }
            }
            if changed { dock[section] = kept }
        }
        return changes
    }

    /// The file path a tile points at.
    static func path(of tile: [String: Any]) -> String? {
        guard let data = tile["tile-data"] as? [String: Any],
              let file = data["file-data"] as? [String: Any],
              let string = file["_CFURLString"] as? String else { return nil }
        // 15: a URL string; 0: a POSIX path.
        if (file["_CFURLStringType"] as? Int) == 0 { return normalize(string) }
        guard let url = URL(string: string), url.isFileURL else { return nil }
        return normalize(url.path)
    }

    /// Points a tile at `target`. Its bookmark and dates describe the old copy and would win
    /// over the URL, so they go; the Dock writes new ones.
    private static func retarget(_ tile: inout [String: Any], to target: String) {
        guard var data = tile["tile-data"] as? [String: Any] else { return }
        data["file-data"] = [
            "_CFURLString": URL(fileURLWithPath: target, isDirectory: true).absoluteString,
            "_CFURLStringType": 15,
        ] as [String: Any]
        for key in ["book", "file-mod-date", "parent-mod-date"] { data[key] = nil }
        tile["tile-data"] = data
    }

    private static func normalize(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}

/// Reads and writes each user's Dock preferences.
enum DockCleaner {

    struct UserResult {
        let owner: String
        let changes: [DockTileEditor.Change]
        /// Why the Dock couldn't be changed; nil when it was (or `apply` was false).
        let error: String?
    }

    /// Updates every user's Dock (or, with `apply` false, works out what would change).
    static func clean(homes: [String], removed: [String], replacements: [String: String],
                      apply: Bool) -> [UserResult] {
        guard !removed.isEmpty else { return [] }
        let sessions = Set(guiSessionUIDs)
        var results: [UserResult] = []

        for home in homes {
            let owner = (home as NSString).lastPathComponent
            guard let pw = getpwnam(owner)?.pointee else { continue }
            let user = DockUser(owner: owner, uid: pw.pw_uid, gid: pw.pw_gid,
                                file: "\(home)/Library/Preferences/com.apple.dock.plist",
                                loggedIn: sessions.contains(pw.pw_uid))
            guard var dock = user.read() else { continue }
            let changes = DockTileEditor.update(&dock, removed: removed, replacements: replacements)
            guard !changes.isEmpty else { continue }
            results.append(UserResult(owner: owner, changes: changes, error: apply ? user.write(dock) : nil))
        }
        return results
    }
}

private struct DockUser {
    let owner: String
    let uid: uid_t
    let gid: gid_t
    let file: String
    let loggedIn: Bool

    func read() -> [String: Any]? {
        let data: Data?
        if loggedIn {
            // cfprefsd's copy, which may be newer than the file.
            data = asUser(["/usr/bin/defaults", "export", "com.apple.dock", "-"]).flatMap { $0.status == 0 ? $0.output : nil }
        } else {
            data = FileManager.default.contents(atPath: file)
        }
        guard let data else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Returns nil on success, or why it failed.
    func write(_ dock: [String: Any]) -> String? {
        do {
            if loggedIn {
                let data = try PropertyListSerialization.data(fromPropertyList: dock, format: .xml, options: 0)
                guard let imported = asUser(["/usr/bin/defaults", "import", "com.apple.dock", "-"], input: data),
                      imported.status == 0 else { return "defaults import failed" }
                _ = asUser(["/usr/bin/killall", "Dock"])
            } else {
                let data = try PropertyListSerialization.data(fromPropertyList: dock, format: .binary, options: 0)
                try data.write(to: URL(fileURLWithPath: file), options: .atomic)
                // Written as root: hand it back to its owner.
                try FileManager.default.setAttributes(
                    [.ownerAccountID: NSNumber(value: uid), .groupOwnerAccountID: NSNumber(value: gid),
                     .posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: file)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Runs a command as this user, in their session. nil when that isn't possible (not root
    /// and not this user, e.g. a dry run by another account).
    private func asUser(_ command: [String], input: Data? = nil) -> (status: Int32, output: Data)? {
        if getuid() == 0 {
            return run("/bin/launchctl", ["asuser", "\(uid)", "/usr/bin/sudo", "-u", owner] + command, input: input)
        }
        guard getuid() == uid else { return nil }
        return run(command[0], Array(command.dropFirst()), input: input)
    }

    private func run(_ executable: String, _ arguments: [String], input: Data?) -> (status: Int32, output: Data)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do {
            try process.run()
        } catch {
            return nil
        }
        if let input {
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}
