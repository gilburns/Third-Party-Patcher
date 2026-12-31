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

/// Failed rollbacks of a label to `version`. After the apply-failure threshold the rollback
/// pass gives up until the label is taken out of RollbackHold.
nonisolated struct RollbackAttempt: Codable, Equatable {
    var version: String
    var failures: Int
    var lastDate: Date
    var gaveUp: Bool
}

/// What the rollback pass does for a label in RollbackHold, given its manifest and the
/// version on disk.
nonisolated enum RollbackDecision: Equatable {
    /// Install `entry`. `drift` is true when a held app moved off its held version (its
    /// own updater is probably still on), so it is rolled back again.
    case rollBack(RollbackEntry, drift: Bool)
    /// Already rolled back and still at the held version: nothing to do.
    case holding
    /// The installed version is already the previous one, without a hold recorded: record
    /// the hold, nothing to install.
    case alreadyAtPrevious(String)
    /// Rolling back to `version` failed too often; not retried until RollbackHold changes.
    case gaveUp(version: String, failures: Int)
    /// Can't roll back: why.
    case notReady(String)
}

/// The last attempt to seed a label (download the installed version at enrolment) that
/// did not end in a kept installer.
nonisolated struct RollbackSeedAttempt: Codable, Equatable {
    /// The label's appNewVersion when the attempt was made.
    var appNewVersion: String
    var date: Date
    var reason: String
    /// True when retrying can't help until the vendor serves another version (the download
    /// was a different version, or its version couldn't be read). False for failures worth
    /// retrying later, such as a failed download.
    var waitForNewVersion: Bool

    /// Hours before a retryable failure is tried again.
    static let retryHours = 24.0

    /// True when seeding should not be tried for `appNewVersion` at `now`.
    func blocks(appNewVersion current: String, now: Date = Date()) -> Bool {
        guard current == appNewVersion else { return false }
        return waitForNewVersion || now.timeIntervalSince(date) < Self.retryHours * 3600
    }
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
    /// Set when seeding failed; cleared by any capture.
    var seedAttempt: RollbackSeedAttempt?
    /// Versions whose installers were deleted to keep the store under RollbackMaxCacheMB.
    /// Seeding and the bundle archive skip them, so the store doesn't refill and evict
    /// the same version on every run. A forward install of the version clears it.
    var evictedForCap: [String]?
    /// Failed rollbacks, while the label is in RollbackHold. Cleared by a successful
    /// rollback and when the label leaves RollbackHold.
    var rollbackAttempt: RollbackAttempt?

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
        seedAttempt = nil
        let keep = Set([current, previous].compactMap { $0 })
        let evicted = entries.filter { !keep.contains($0.version) }
        entries.removeAll { !keep.contains($0.version) }
        let capped = (evictedForCap ?? []).filter { keep.contains($0) && $0 != entry.version }
        evictedForCap = capped.isEmpty ? nil : capped
        return evicted
    }

    /// True when `version` was dropped for the size cap and shouldn't be re-captured
    /// except by a real install.
    func wasEvictedForCap(_ version: String) -> Bool {
        evictedForCap?.contains(version) == true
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

    /// What the rollback pass does for this label (in RollbackHold) with `installedVersion`
    /// on disk. A hold pins the target to the held version, so an app that updated itself
    /// goes back to the same version, not to whatever the slots would pick.
    func rollbackDecision(installedVersion: String) -> RollbackDecision {
        let target: RollbackEntry
        var drift = false
        if let hold {
            if installedVersion == hold.version { return .holding }
            guard let e = entry(for: hold.version) else {
                return .notReady("the installer for held version \(hold.version) is no longer kept")
            }
            target = e
            drift = true
        } else {
            if let previous, installedVersion == previous { return .alreadyAtPrevious(previous) }
            guard let e = rollbackTarget(installedVersion: installedVersion) else {
                if installedVersion == current {
                    return .notReady(previous == nil
                        ? "no previous version is kept yet"
                        : "the installer for previous version \(previous!) is no longer kept")
                }
                return .notReady("no installer is kept")
            }
            target = e
        }
        if let attempt = rollbackAttempt, attempt.gaveUp, attempt.version == target.version {
            return .gaveUp(version: attempt.version, failures: attempt.failures)
        }
        return .rollBack(target, drift: drift)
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

    // MARK: Size cap

    /// One entry to delete to bring the store under the cap.
    struct Eviction: Equatable {
        let label: String
        let version: String
        let bytes: Int64
    }

    /// The entries to delete, in order, to bring `manifests` (label → manifest) under
    /// `capBytes`. Nothing when the cap is 0 or already met. Held labels are never touched.
    /// Order:
    /// 1. current entries whose version is the vendor's latest (`latestVersions`, label →
    ///    appNewVersion), largest first — they can be downloaded again;
    /// 2. previous entries, oldest capture first — the label stops being rollback-ready.
    /// When only held labels are left the plan stops short of the cap.
    static func evictionPlan(manifests: [String: RollbackManifest], latestVersions: [String: String],
                             capBytes: Int64) -> [Eviction] {
        var total = manifests.values.reduce(Int64(0)) { $0 + $1.entries.reduce(0) { $0 + $1.sizeBytes } }
        guard capBytes > 0, total > capBytes else { return [] }

        let unheld = manifests.filter { $0.value.hold == nil }.sorted { $0.key < $1.key }
        let previous = unheld.compactMap { label, m in m.previousEntry.map { (label, $0) } }
            .sorted { $0.1.capturedDate < $1.1.capturedDate }
            .map { Eviction(label: $0.0, version: $0.1.version, bytes: $0.1.sizeBytes) }

        var plan: [Eviction] = []
        for e in redownloadable(manifests: manifests, latestVersions: latestVersions) + previous {
            guard total > capBytes else { break }
            plan.append(e)
            total -= e.bytes
        }
        return plan
    }

    /// Kept installers that can be downloaded again: unheld labels' current entries whose
    /// version is the vendor's latest (`latestVersions`, label → appNewVersion), largest
    /// first. Deleting one leaves the label rollback-ready. Also what goes first when the
    /// disk is nearly full.
    static func redownloadable(manifests: [String: RollbackManifest],
                               latestVersions: [String: String]) -> [Eviction] {
        manifests.filter { $0.value.hold == nil }.sorted { $0.key < $1.key }
            .compactMap { label, m -> Eviction? in
                guard let e = m.currentEntry, latestVersions[label] == e.version else { return nil }
                return Eviction(label: label, version: e.version, bytes: e.sizeBytes)
            }
            .sorted { $0.bytes > $1.bytes }
    }

    /// What `reclaimSpace` deleted, or failed to delete.
    struct Reclaimed {
        let eviction: Eviction
        let error: Error?
    }

    /// Deletes the redownloadable kept installers of labels not in `sparing`, largest
    /// first, while `needsSpace` holds for the space available. `latestVersion` gives a
    /// label's appNewVersion. Returns the space afterwards and what was deleted; the
    /// caller logs it.
    static func reclaimSpace(disk: DiskSpace, sparing: Set<String>,
                             latestVersion: (String) -> String?,
                             while needsSpace: (DiskSpace) -> Bool) -> (disk: DiskSpace, reclaimed: [Reclaimed]) {
        guard needsSpace(disk) else { return (disk, []) }
        var manifests: [String: RollbackManifest] = [:]
        var latest: [String: String] = [:]
        for label in labels() where !sparing.contains(label) {
            guard let m = manifest(for: label) else { continue }
            manifests[label] = m
            if let v = latestVersion(label), !v.isEmpty { latest[label] = v }
        }
        var disk = disk
        var reclaimed: [Reclaimed] = []
        for e in redownloadable(manifests: manifests, latestVersions: latest) {
            guard needsSpace(disk) else { break }
            do {
                try evict(label: e.label, version: e.version)
                reclaimed.append(Reclaimed(eviction: e, error: nil))
            } catch {
                reclaimed.append(Reclaimed(eviction: e, error: error))
            }
            disk = DiskSpace.current() ?? disk
        }
        return (disk, reclaimed)
    }

    /// Deletes one entry's installer for the size cap. The slot pointers stay, so the
    /// rollback target rules still see the version; the entry is just no longer kept.
    static func evict(label: String, version: String) throws {
        guard var manifest = manifest(for: label), let e = manifest.entry(for: version) else { return }
        let dir = labelDirectory(for: label).appendingPathComponent(e.file).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
        manifest.entries.removeAll { $0.version == version }
        if !manifest.wasEvictedForCap(version) { manifest.evictedForCap = (manifest.evictedForCap ?? []) + [version] }
        try save(manifest, for: label)
    }

    /// Records a seeding failure in the label's manifest, creating it if needed.
    static func recordSeedFailure(label: String, attempt: RollbackSeedAttempt) throws {
        var manifest = manifest(for: label) ?? RollbackManifest()
        manifest.seedAttempt = attempt
        try save(manifest, for: label)
    }

    // MARK: Hold

    /// The kept installer of `entry` on disk.
    static func fileURL(of entry: RollbackEntry, label: String) -> URL {
        labelDirectory(for: label).appendingPathComponent(entry.file)
    }

    /// Labels whose manifest records a hold (rolled back and held).
    static func heldLabels() -> [String] {
        labels().filter { manifest(for: $0)?.hold != nil }
    }

    /// Records that `label` was rolled back to `version` and is held there. Clears any
    /// failed-attempt record.
    static func setHold(label: String, version: String, date: Date = Date()) throws {
        var manifest = manifest(for: label) ?? RollbackManifest()
        manifest.hold = RollbackHoldState(version: version, since: date)
        manifest.rollbackAttempt = nil
        try save(manifest, for: label)
    }

    /// Clears the hold and any failed-attempt record. Returns the hold that was cleared.
    @discardableResult
    static func clearHold(label: String) throws -> RollbackHoldState? {
        guard var manifest = manifest(for: label) else { return nil }
        let old = manifest.hold
        guard old != nil || manifest.rollbackAttempt != nil else { return nil }
        manifest.hold = nil
        manifest.rollbackAttempt = nil
        try save(manifest, for: label)
        return old
    }

    /// Counts a failed rollback to `version`. At `threshold` failures (minimum 1) the
    /// attempt is marked given up. Returns the updated record.
    @discardableResult
    static func recordRollbackFailure(label: String, version: String, threshold: Int,
                                      date: Date = Date()) throws -> RollbackAttempt {
        var manifest = manifest(for: label) ?? RollbackManifest()
        var attempt = manifest.rollbackAttempt?.version == version
            ? manifest.rollbackAttempt!
            : RollbackAttempt(version: version, failures: 0, lastDate: date, gaveUp: false)
        attempt.failures += 1
        attempt.lastDate = date
        attempt.gaveUp = attempt.failures >= max(threshold, 1)
        manifest.rollbackAttempt = attempt
        try save(manifest, for: label)
        return attempt
    }

    /// Deletes one entry and its installer, for a file that failed its integrity check.
    /// Unlike `evict`, the version is not marked, so a real capture can bring it back.
    static func removeEntry(label: String, version: String) throws {
        guard var manifest = manifest(for: label), let e = manifest.entry(for: version) else { return }
        let dir = labelDirectory(for: label).appendingPathComponent(e.file).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
        manifest.entries.removeAll { $0.version == version }
        try save(manifest, for: label)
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
