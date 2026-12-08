//
//  RollbackStore.swift
//  patcher
//
//  The rollback store (RollbackLabels): for each enrolled label, the installer of the
//  version Patcher last installed forward ("current") and of the version that one
//  replaced ("previous"), so the app can be rolled back to the previous version.
//
//    .../Patcher/Rollback/<label>/manifest.json
//    .../Patcher/Rollback/<label>/<version>/<installer>
//
//  This lives outside Cache/<label>/ on purpose: StagedCache treats any non-bookkeeping
//  file in a label's cache folder as a staged update, so a kept installer there would be
//  applied as one.
//
//  The manifest is the only record of what is kept. Files it does not list are pruned.
//  Writers throw rather than log: this file is compiled into the app targets too.
//

import Foundation
import CryptoKit

/// How an installer entered the store.
nonisolated enum RollbackSource: String, Codable {
    /// Kept after Patcher installed it.
    case applied
    /// Downloaded when the label was enrolled, for the version already installed.
    case seeded
    /// Archived from the outgoing app bundle just before an update replaced it.
    case bundle
}

/// One kept installer.
nonisolated struct RollbackEntry: Codable, Equatable {
    var version: String
    /// Path relative to the label's store folder: `<version>/<file name>`.
    var file: String
    /// Installomator label type at capture (dmg, zip, tbz, appInDmgInZip).
    var type: String
    var teamID: String
    var sizeBytes: Int64
    var sha256: String
    var capturedDate: Date
    var source: RollbackSource
}

/// A label rolled back and held at `version` (RollbackHold). Written by the rollback pass.
nonisolated struct RollbackHoldState: Codable, Equatable {
    var version: String
    var since: Date
}

/// A label's manifest.json: the kept entries and the two slots that point at them.
///
/// Slots move only on a forward install. A rollback or a re-apply never moves them, so
/// rolling back can't evict the newer version.
nonisolated struct RollbackManifest: Codable, Equatable {
    var entries: [RollbackEntry] = []
    /// The newest version Patcher has installed forward.
    var current: String?
    /// The version `current` replaced.
    var previous: String?
    var hold: RollbackHoldState?

    func entry(for version: String?) -> RollbackEntry? {
        guard let version else { return nil }
        return entries.first { $0.version == version }
    }

    var currentEntry: RollbackEntry?  { entry(for: current) }
    var previousEntry: RollbackEntry? { entry(for: previous) }

    /// Records a forward install of `entry`. A new version moves current to previous; the
    /// same version as current replaces it and leaves previous alone. Returns the entries
    /// that are no longer in either slot, for the caller to delete. An older entry for
    /// `entry.version` is dropped without being returned: its folder now holds `entry`.
    mutating func recordForwardInstall(_ entry: RollbackEntry) -> [RollbackEntry] {
        let newPrevious = current == entry.version ? previous : current
        entries.removeAll { $0.version == entry.version }
        entries.append(entry)
        current  = entry.version
        previous = newPrevious
        let keep = Set([current, previous].compactMap { $0 })
        let evicted = entries.filter { !keep.contains($0.version) }
        entries.removeAll { !keep.contains($0.version) }
        return evicted
    }

    /// The entry a rollback installs, given the version on disk:
    /// - installed is current → previous
    /// - installed is previous → nil (already rolled back)
    /// - installed is neither (changed outside Patcher) → current, the last version
    ///   Patcher installed
    /// Slots record install order, so versions are never compared as strings here.
    func rollbackTarget(installedVersion: String) -> RollbackEntry? {
        if installedVersion == current  { return previousEntry }
        if installedVersion == previous { return nil }
        return currentEntry
    }
}

nonisolated enum RollbackStore {

    static let manifestFileName = "manifest.json"

    /// Label types whose installs Patcher does itself by copying an app bundle. Every
    /// pkg type is excluded: a package can lay down payloads outside the app, and
    /// installing an older one does not undo what a newer one added.
    static let eligibleTypes: Set<String> = ["dmg", "zip", "tbz", "appInDmgInZip"]

    /// Why a label can't be rolled back, or nil when it can. Labels that hand the install
    /// to a vendor tool (CLIInstaller, updateTool) are excluded: the tool may refuse to
    /// downgrade.
    static func eligibilityProblem(type: String, cliInstaller: String?, updateTool: String?) -> String? {
        if !(cliInstaller ?? "").isEmpty { return "installs with CLIInstaller" }
        if !(updateTool ?? "").isEmpty   { return "installs with updateTool" }
        if !eligibleTypes.contains(type) { return "type '\(type)' is not supported" }
        return nil
    }

    // MARK: Locations

    static func labelDirectory(for label: String) -> URL {
        AppConstants.rollbackFolderURL.appendingPathComponent(label)
    }

    static func manifestURL(for label: String) -> URL {
        labelDirectory(for: label).appendingPathComponent(manifestFileName)
    }

    /// Labels with a folder in the store.
    static func labels() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: AppConstants.rollbackFolderURL, includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        return urls
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: Manifest

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// The label's manifest, or nil when it has none or it can't be read.
    static func manifest(for label: String) -> RollbackManifest? {
        guard let data = try? Data(contentsOf: manifestURL(for: label)) else { return nil }
        return try? decoder().decode(RollbackManifest.self, from: data)
    }

    static func save(_ manifest: RollbackManifest, for label: String) throws {
        try FileManager.default.createDirectory(at: labelDirectory(for: label), withIntermediateDirectories: true)
        try encoder().encode(manifest).write(to: manifestURL(for: label), options: .atomic)
    }

    // MARK: Capture

    /// Moves `installer` into the store as `version`'s entry and records it as a forward
    /// install, deleting whatever drops out of both slots. `installer` should be on the
    /// same volume as the store (the staging cache is), so the move is a rename.
    /// Returns the evicted entries. On a throw before the move, `installer` is untouched.
    @discardableResult
    static func capture(label: String, installer: URL, version: String, type: String,
                        teamID: String, source: RollbackSource, date: Date = Date()) throws -> [RollbackEntry] {
        let fm = FileManager.default
        let labelDir   = labelDirectory(for: label)
        let versionDir = labelDir.appendingPathComponent(versionFolderName(version))
        let fileName   = installer.lastPathComponent
        let size       = (try fm.attributesOfItem(atPath: installer.path)[.size] as? NSNumber)?.int64Value ?? 0
        let digest     = try sha256(of: installer)

        var manifest = self.manifest(for: label) ?? RollbackManifest()

        if fm.fileExists(atPath: versionDir.path) { try fm.removeItem(at: versionDir) }
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try fm.moveItem(at: installer, to: versionDir.appendingPathComponent(fileName))

        let entry = RollbackEntry(version: version,
                                  file: "\(versionDir.lastPathComponent)/\(fileName)",
                                  type: type, teamID: teamID, sizeBytes: size, sha256: digest,
                                  capturedDate: date, source: source)
        let evicted = manifest.recordForwardInstall(entry)
        try save(manifest, for: label)
        for old in evicted {
            let dir = labelDir.appendingPathComponent(old.file).deletingLastPathComponent()
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        }
        return evicted
    }

    /// A version string as a single folder name: path separators and a leading dot are
    /// replaced so a version can't escape the label folder.
    static func versionFolderName(_ version: String) -> String {
        var name = version.replacingOccurrences(of: "/", with: "_")
                          .replacingOccurrences(of: ":", with: "_")
        if name.isEmpty || name.hasPrefix(".") { name = "_" + name }
        return name
    }

    // MARK: Cleanup

    /// Deletes the label's whole store folder. Nothing to delete is not an error.
    static func purge(label: String) throws {
        let dir = labelDirectory(for: label)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    /// Deletes everything in the label's folder that the manifest does not list (stray
    /// files, left-over version folders, the whole folder when there is no readable
    /// manifest). Returns the relative paths removed.
    @discardableResult
    static func pruneUnlisted(label: String) throws -> [String] {
        let fm = FileManager.default
        let labelDir = labelDirectory(for: label)
        guard fm.fileExists(atPath: labelDir.path) else { return [] }
        guard let manifest = manifest(for: label) else {
            try fm.removeItem(at: labelDir)
            return [labelDir.lastPathComponent]
        }
        let listedFiles = Set(manifest.entries.map(\.file))
        let listedDirs  = Set(manifest.entries.map { ($0.file as NSString).deletingLastPathComponent })
        var removed: [String] = []
        for top in try fm.contentsOfDirectory(atPath: labelDir.path) where top != manifestFileName {
            let topURL = labelDir.appendingPathComponent(top)
            guard listedDirs.contains(top) else {
                try fm.removeItem(at: topURL); removed.append(top); continue
            }
            for name in try fm.contentsOfDirectory(atPath: topURL.path) where !listedFiles.contains("\(top)/\(name)") {
                try fm.removeItem(at: topURL.appendingPathComponent(name)); removed.append("\(top)/\(name)")
            }
        }
        return removed
    }

    // MARK: Size and integrity

    /// Bytes recorded for the label's kept entries.
    static func bytes(for label: String) -> Int64 {
        manifest(for: label)?.entries.reduce(0) { $0 + $1.sizeBytes } ?? 0
    }

    /// Bytes recorded across the whole store.
    static func totalBytes() -> Int64 {
        labels().reduce(0) { $0 + bytes(for: $1) }
    }

    /// Hex SHA-256 of a file, read in chunks so large installers aren't loaded whole.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
