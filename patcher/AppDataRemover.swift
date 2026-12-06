//
//  AppDataRemover.swift
//  patcher
//
//  App data cleanup (RemovalAppData): once removal has removed an app and no copy with its
//  bundle ID is left on the Mac, deletes the app's data in every user's Library and in
//  /Library — or, in report mode, lists it with sizes. Matching rules live in
//  Shared/AppRemoval.swift (`AppDataLocation`, `AppDataMatcher`).
//

import Foundation

/// One item of a removed app's data.
struct AppDataItem: Equatable {
    enum Kind: Equatable {
        case file
        /// A launchd job plist whose program was inside the removed app. Booted out before
        /// it's deleted.
        case launchdJob(services: [String])
    }

    let path: String
    let kind: Kind
    /// Home folder owner, for per-user items.
    let owner: String?

    var isPreferences: Bool {
        path.hasSuffix(".plist") && path.contains("/Library/Preferences/")
    }
}

/// Every installed app's bundle ID and names, read once per pass and only when a match
/// needs it: matching stops at a longer bundle ID or a name another app uses.
final class InstalledAppsInventory {
    private struct App {
        let path: String
        let bundleID: String?
        let names: [String]
    }

    private lazy var apps: [App] = {
        let fm = FileManager.default
        var paths = Set<String>()
        var folders = ["/Applications", "/Applications/Utilities"]
        let users = (try? fm.contentsOfDirectory(atPath: "/Users")) ?? []
        folders += users.filter { !$0.hasPrefix(".") && $0 != "Shared" }.map { "/Users/\($0)/Applications" }
        for folder in folders {
            for name in ((try? fm.contentsOfDirectory(atPath: folder)) ?? []) where name.hasSuffix(".app") {
                paths.insert("\(folder)/\(name)")
            }
        }
        // Copies in cloud storage are never read (see SafePlist), so they can't keep data.
        paths.formUnion(allAppsFromSpotlight().filter { !SafePlist.isCloudPath($0) })

        return paths.map { path in
            let info = SafePlist.info(ofBundle: path)
            let fileName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let names = [fileName, info?["CFBundleName"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
            return App(path: path, bundleID: info?["CFBundleIdentifier"] as? String, names: names)
        }
    }()

    /// Apps still installed, leaving out anything at or inside `excluded` (copies being
    /// removed this pass, which in report mode are still on disk).
    func others(excluding excluded: [String]) -> (bundleIDs: Set<String>, names: Set<String>) {
        let prefixes = excluded.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var ids = Set<String>(), names = Set<String>()
        for app in apps where !excluded.contains(app.path) && !prefixes.contains(where: { app.path.hasPrefix($0) }) {
            if let id = app.bundleID { ids.insert(id) }
            // An app kept inside a Library folder is some app's internals, not an installed
            // app — often inside the very data folder being matched (Claude keeps a
            // "claude.app" in Application Support/Claude). Its name doesn't block a match.
            if !Self.isInLibrary(app.path) { names.formUnion(app.names.map { $0.lowercased() }) }
        }
        return (ids, names)
    }

    static func isInLibrary(_ path: String) -> Bool {
        let parts = (path as NSString).pathComponents
        if parts.count > 2, parts[1] == "Library" { return true }
        return parts.count > 4 && parts[1] == "Users" && parts[3] == "Library"
    }

    private func allAppsFromSpotlight() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["kMDItemContentType == 'com.apple.application-bundle'", "-0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Logger.log("⚠️ Removal: mdfind failed listing installed apps: \(error)")
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "")
            .components(separatedBy: "\0")
            .filter { !$0.isEmpty && !$0.hasPrefix("/Volumes/") && !$0.hasPrefix("/System/") }
    }
}

/// Finds a removed app's data.
enum AppDataScanner {

    static func scan(bundle: RemovalState.RemovedBundle, tier: RemovalAppDataTier, homes: [String],
                     inventory: InstalledAppsInventory, excludedApps: [String]) -> [AppDataItem] {
        let fm = FileManager.default
        var items: [AppDataItem] = []
        var others: (bundleIDs: Set<String>, names: Set<String>)?

        for location in AppDataLocation.locations(for: tier) {
            let bases: [(folder: String, owner: String?)] = location.isPerUser
                ? homes.map { ("\($0)/\(location.folder)", ($0 as NSString).lastPathComponent) }
                : [(location.folder, nil)]
            for base in bases {
                guard let entries = try? fm.contentsOfDirectory(atPath: base.folder) else { continue }
                // Cheap pre-filter, so the inventory is only read when something might match.
                let id = bundle.bundleID.lowercased()
                let names = Set(bundle.names.map { $0.lowercased() })
                let possible = entries.filter {
                    let lowered = $0.lowercased()
                    return lowered == id || lowered.hasPrefix(id + ".") || (location.matchesName && names.contains(lowered))
                }
                guard !possible.isEmpty else { continue }
                if others == nil { others = inventory.others(excluding: excludedApps) }
                let matched = AppDataMatcher.matches(
                    entries: possible, location: location, bundleID: bundle.bundleID, names: bundle.names,
                    otherBundleIDs: others?.bundleIDs ?? [], otherNames: others?.names ?? [])
                items += matched.map { AppDataItem(path: "\(base.folder)/\($0)", kind: .file, owner: base.owner) }
            }
        }

        // launchd jobs apps install at runtime (e.g. an updater agent) whose program was
        // inside the removed app: dead now, and launchd would keep trying to start them.
        if tier >= .disposable, !fm.fileExists(atPath: bundle.path) {
            let prefix = bundle.path.hasSuffix("/") ? bundle.path : bundle.path + "/"
            var folders: [(folder: String, owner: String?, domain: JobDomain)] = [
                ("/Library/LaunchAgents", nil, .everySession),
                ("/Library/LaunchDaemons", nil, .system),
            ]
            folders += homes.map { ("\($0)/Library/LaunchAgents", ($0 as NSString).lastPathComponent, .owner) }
            for (folder, owner, domain) in folders {
                for name in ((try? fm.contentsOfDirectory(atPath: folder)) ?? []) where name.hasSuffix(".plist") {
                    let path = "\(folder)/\(name)"
                    guard let plist = NSDictionary(contentsOfFile: path) as? [String: Any] else { continue }
                    let program = (plist["Program"] as? String) ?? (plist["ProgramArguments"] as? [String])?.first
                    guard let program, program.hasPrefix(prefix) else { continue }
                    let label = (plist["Label"] as? String) ?? (name as NSString).deletingPathExtension
                    items.append(AppDataItem(path: path, kind: .launchdJob(services: domain.services(label: label, owner: owner)),
                                             owner: owner))
                }
            }
        }
        return items
    }

    enum JobDomain {
        case system, everySession, owner

        func services(label: String, owner: String?) -> [String] {
            switch self {
            case .system:
                return ["system/\(label)"]
            case .everySession:
                return guiSessionUIDs.map { "gui/\($0)/\(label)" }
            case .owner:
                guard let owner, let uid = getpwnam(owner)?.pointee.pw_uid else { return [] }
                return ["gui/\(uid)/\(label)"]
            }
        }
    }
}

/// Deletes app data items, with one line per item for the log and history.
enum AppDataEraser {

    struct Result: Equatable {
        let path: String
        let line: String
        let deleted: Bool
    }

    static func erase(_ items: [AppDataItem]) -> [Result] {
        let fm = FileManager.default
        var results: [Result] = []
        let sessions = Set(guiSessionUIDs)

        for item in items {
            let size = formattedSize(of: item.path)
            switch item.kind {
            case .launchdJob(let services):
                for service in services { SelfUpdate.runLaunchctl(["bootout", service]) }
            case .file:
                // A logged-in user's cfprefsd caches their preferences: delete through it,
                // or the cached values come back if the app is reinstalled this session.
                if item.isPreferences, let owner = item.owner,
                   let uid = getpwnam(owner)?.pointee.pw_uid, sessions.contains(uid) {
                    deleteDefaults(path: item.path, owner: owner, uid: uid)
                }
            }
            do {
                try fm.removeItem(atPath: item.path)
                results.append(Result(path: item.path, line: "deleted \(item.path) (\(size))", deleted: true))
            } catch where (error as NSError).code == NSFileNoSuchFileError {
                results.append(Result(path: item.path, line: "deleted \(item.path) (\(size))", deleted: true))
            } catch {
                results.append(Result(path: item.path,
                                      line: "couldn't delete \(item.path): \(error.localizedDescription)",
                                      deleted: false))
            }
        }
        return results
    }

    static func describe(_ items: [AppDataItem]) -> [String] {
        items.map { "\($0.path) (\(formattedSize(of: $0.path)))" }
    }

    /// `defaults delete` as the user, so their cfprefsd drops the domain.
    private static func deleteDefaults(path: String, owner: String, uid: uid_t) {
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var arguments = ["asuser", "\(uid)", "/usr/bin/sudo", "-u", owner, "/usr/bin/defaults"]
        if path.contains("/Preferences/ByHost/") {
            // "<domain>.<host UUID>.plist"
            arguments += ["-currentHost", "delete", (file as NSString).deletingPathExtension]
        } else {
            arguments += ["delete", file]
        }
        SelfUpdate.runLaunchctl(arguments)
    }

    static func formattedSize(of path: String) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(allocatedSize(of: path)), countStyle: .file)
    }

    private static func allocatedSize(of path: String) -> Int {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else { return 0 }
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        func size(_ url: URL) -> Int {
            let values = try? url.resourceValues(forKeys: keys)
            return values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0
        }
        let url = URL(fileURLWithPath: path)
        guard isDirectory.boolValue else { return size(url) }
        var total = 0
        let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        while let next = enumerator?.nextObject() as? URL { total += size(next) }
        return total
    }
}
