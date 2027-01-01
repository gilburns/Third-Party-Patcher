//
//  DiskSpace.swift
//  patcher
//
//  Free space on the volume holding Patcher's data folder. The scheduler uses this to
//  hold back stage (downloads) and apply (installs) when the disk is nearly full
//  (DiskMinimumFreeGBStage / DiskMinimumFreeGBApply). patcher uses it to stop a stage run
//  partway and to keep out-of-space failures from counting against a label.
//

import Foundation

// MARK: - Disk space

nonisolated struct DiskSpace: Equatable {

    /// Bytes available for important work, including purgeable space macOS frees on
    /// demand (local snapshots, evictable iCloud files). On APFS this is the number
    /// Storage settings shows; the plain free-space figure can be many gigabytes lower.
    let availableBytes: Int64

    /// Gigabytes in this file: decimal, like Finder and Storage settings.
    static let bytesPerGB: Int64 = 1_000_000_000

    /// Below this a failure is put down to lack of space even when the floors are off,
    /// since an installer or download can't do much in under 2 GB.
    static let outOfSpaceBytes: Int64 = 2 * bytesPerGB

    /// "8.2 GB available"
    var summary: String {
        "\(ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .decimal)) available"
    }

    /// True when less than `floorGB` gigabytes are available. A floor of 0 never is.
    func isBelow(floorGB: Int) -> Bool {
        floorGB > 0 && availableBytes < Int64(floorGB) * Self.bytesPerGB
    }

    /// True when a failed download or install is likely down to lack of space: below
    /// `floorGB`, or below `outOfSpaceBytes` whatever the floor.
    func explainsFailure(floorGB: Int) -> Bool {
        isBelow(floorGB: floorGB) || availableBytes < Self.outOfSpaceBytes
    }

    // MARK: Gating decision

    /// The floor (in GB) and preference key that apply to `phase`, or nil when disk
    /// space doesn't gate it. Only stage and apply write to disk in any quantity.
    static func floor(for phase: GatedPhase, stageFloorGB: Int,
                      applyFloorGB: Int) -> (gigabytes: Int, key: String)? {
        switch phase {
        case .stage: return (stageFloorGB, "DiskMinimumFreeGBStage")
        case .apply: return (applyFloorGB, "DiskMinimumFreeGBApply")
        case .scan, .check: return nil
        }
    }

    /// True when the space available blocks `phase` under the given floors.
    func blocks(_ phase: GatedPhase, stageFloorGB: Int, applyFloorGB: Int) -> Bool {
        guard let floor = Self.floor(for: phase, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB)
        else { return false }
        return isBelow(floorGB: floor.gigabytes)
    }

    /// Log-friendly reason `phase` is blocked, or nil when it may run.
    func blockReason(for phase: GatedPhase, stageFloorGB: Int, applyFloorGB: Int) -> String? {
        guard let floor = Self.floor(for: phase, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB),
              isBelow(floorGB: floor.gigabytes) else { return nil }
        return "\(summary), below \(floor.key) (\(floor.gigabytes) GB)"
    }

    // MARK: Per-item estimates

    /// Rough space a download of `downloadBytes` needs while it is staged. A disk image
    /// is mounted to check it, which takes no space. Archives are unzipped and flat
    /// packages expanded to a temp folder to check the Team ID and version, so for a
    /// while they take the download plus about twice it again.
    static func stageNeed(downloadBytes: Int64, type: String) -> Int64 {
        type == "dmg" ? downloadBytes : downloadBytes * 3
    }

    /// Rough space installing a staged file of `stagedBytes` needs: the new app or
    /// package payload is written out, about twice the size of the compressed file.
    static func applyNeed(stagedBytes: Int64) -> Int64 {
        stagedBytes * 2
    }

    /// Space a download must leave free: the apply floor, so the update can still be
    /// installed, and never less than `outOfSpaceBytes`.
    static func stageReserveBytes(applyFloorGB: Int) -> Int64 {
        max(Int64(applyFloorGB) * bytesPerGB, outOfSpaceBytes)
    }

    /// Space an install must leave free.
    static let applyReserveBytes: Int64 = outOfSpaceBytes

    // MARK: Other drives

    /// Space an app copy to a drive under /Volumes must find free there, before the old
    /// copy is deleted: twice the new app. The download and expansion happen on the
    /// internal drive, so only the app itself lands on the other drive, and deleting the
    /// old copy (about the same size) frees roughly one more app's worth before the copy.
    /// That drive's space doesn't count toward DiskMinimumFreeGBStage/Apply.
    static func otherDriveCopyNeed(appBytes: Int64) -> Int64 {
        appBytes * 2
    }

    /// True when a copy of an app of `appBytes` may go to this drive.
    func fitsOtherDriveCopy(appBytes: Int64) -> Bool {
        availableBytes >= Self.otherDriveCopyNeed(appBytes: appBytes)
    }

    /// True for an install target on a drive under /Volumes rather than the startup disk.
    static func isOnOtherDrive(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/")
    }

    // MARK: Self-update

    /// Why a self-update should be skipped for lack of space, or nil when it may go on.
    /// Self-update ignores DiskMinimumFreeGBStage/Apply: its package is small (tens of
    /// MB), and a newer patcher may be the fix for whatever is filling the disk. It only
    /// has to leave `outOfSpaceBytes` free. With `pkgBytes` nil (before the download),
    /// only that reserve is checked; once the size is known, installing the package
    /// (`applyNeed`) must still leave it free.
    func selfUpdateBlockReason(pkgBytes: Int64?) -> String? {
        let reserve = Self.outOfSpaceBytes
        let need = pkgBytes.map { Self.applyNeed(stagedBytes: $0) } ?? 0
        guard !fits(needBytes: need, reserveBytes: reserve) else { return nil }
        let reserveText = ByteCountFormatter.string(fromByteCount: reserve, countStyle: .decimal)
        guard need > 0 else { return "\(summary), below the \(reserveText) a self-update leaves free" }
        let needText = ByteCountFormatter.string(fromByteCount: need, countStyle: .decimal)
        return "\(summary); installing needs about \(needText) and must leave \(reserveText) free"
    }

    /// True when `needBytes` can be used and still leave `reserveBytes` free.
    func fits(needBytes: Int64, reserveBytes: Int64) -> Bool {
        availableBytes - needBytes >= reserveBytes
    }

    // MARK: Reading the current state

    /// Reads the space available on the volume holding `url` (default: Patcher's data
    /// folder, or its nearest existing parent). nil when it can't be read, so a read
    /// failure never blocks patching.
    static func current(at url: URL = AppConstants.patcherFolderURL) -> DiskSpace? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey]
        guard let values = try? probe.resourceValues(forKeys: keys) else { return nil }
        return from(importantUsage: values.volumeAvailableCapacityForImportantUsage,
                    available: values.volumeAvailableCapacity)
    }

    /// Picks the figure to use. The important-usage figure includes purgeable space but
    /// can come back nil or 0 in some contexts; then the plain free space is used.
    static func from(importantUsage: Int64?, available: Int?) -> DiskSpace? {
        if let importantUsage, importantUsage > 0 { return DiskSpace(availableBytes: importantUsage) }
        if let available { return DiskSpace(availableBytes: Int64(available)) }
        return nil
    }
}

// MARK: - Items held back for space

/// Updates skipped because they alone need more space than is free, though the floors
/// allow downloads and installs in general. Written by patcher (root) to
/// Config/disk_held.json; read by the scheduler (to notify and to tell when space has
/// come back) and by PatcherMenu (to name the apps in its notice).
nonisolated struct DiskHeldItems: Codable, Equatable {

    struct Item: Codable, Equatable {
        /// Estimated bytes the download or install needs.
        var needBytes: Int64
        var date: Date
    }

    /// Updates not downloaded, by label.
    var stage: [String: Item] = [:]
    /// Staged updates not installed, by label.
    var apply: [String: Item] = [:]
    /// RollbackHold labels whose kept installer won't fit to install, by label. Written
    /// by the rollback pass, which ignores the apply floor but not the space an install needs.
    var rollback: [String: Item] = [:]

    var isEmpty: Bool { stage.isEmpty && apply.isEmpty && rollback.isEmpty }

    init(stage: [String: Item] = [:], apply: [String: Item] = [:], rollback: [String: Item] = [:]) {
        self.stage = stage
        self.apply = apply
        self.rollback = rollback
    }

    /// Any missing section reads as empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stage    = try c.decodeIfPresent([String: Item].self, forKey: .stage) ?? [:]
        apply    = try c.decodeIfPresent([String: Item].self, forKey: .apply) ?? [:]
        rollback = try c.decodeIfPresent([String: Item].self, forKey: .rollback) ?? [:]
    }

    static var url: URL {
        AppConstants.patcherConfigFolderURL.appendingPathComponent("disk_held.json")
    }

    /// The saved items; empty when there's no file or it can't be read.
    static func load() -> DiskHeldItems {
        guard let data = try? Data(contentsOf: url) else { return DiskHeldItems() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(DiskHeldItems.self, from: data)) ?? DiskHeldItems()
    }

    /// Saves the items, or deletes the file when there are none. World-readable, so
    /// PatcherMenu can read it.
    func save() throws {
        let fm = FileManager.default
        if isEmpty {
            if fm.fileExists(atPath: Self.url.path) { try fm.removeItem(at: Self.url) }
            return
        }
        try fm.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: Self.url.path)
    }

    /// Labels in `items` that still don't fit in the space available, sorted.
    static func stillHeld(_ items: [String: Item], disk: DiskSpace, reserveBytes: Int64) -> [String] {
        items.filter { !disk.fits(needBytes: $0.value.needBytes, reserveBytes: reserveBytes) }
            .keys.sorted()
    }

    /// Stage-held labels that still don't fit, given the apply floor.
    func stillHeldForStage(disk: DiskSpace, applyFloorGB: Int) -> [String] {
        Self.stillHeld(stage, disk: disk, reserveBytes: DiskSpace.stageReserveBytes(applyFloorGB: applyFloorGB))
    }

    /// Apply-held labels that still don't fit.
    func stillHeldForApply(disk: DiskSpace) -> [String] {
        Self.stillHeld(apply, disk: disk, reserveBytes: DiskSpace.applyReserveBytes)
    }

    /// Rollback-held labels that still don't fit.
    func stillHeldForRollback(disk: DiskSpace) -> [String] {
        Self.stillHeld(rollback, disk: disk, reserveBytes: DiskSpace.applyReserveBytes)
    }
}

// MARK: - Menu notice

/// What PatcherMenu tells the user when low disk space is holding updates back.
nonisolated struct DiskPause: Equatable {
    let downloadsPaused: Bool
    let installsPaused: Bool
    let availableBytes: Int64
    /// Labels held back on their own because they need more space than is free, when
    /// the floors don't pause everything. Empty when a floor pauses that phase outright.
    var heldLabels: [String] = []

    /// nil when nothing is waiting, or the space available blocks nothing that is.
    /// `held` names the items patcher held back on their own; only those still waiting
    /// (`pendingDownloads` / `pendingInstalls`) and still too big for the space count.
    static func evaluate(disk: DiskSpace?, stageFloorGB: Int, applyFloorGB: Int,
                         hasUpdatesToDownload: Bool, hasUpdatesToInstall: Bool,
                         held: DiskHeldItems = DiskHeldItems(),
                         pendingDownloads: Set<String> = [], pendingInstalls: Set<String> = [],
                         pendingRollbacks: Set<String> = []) -> DiskPause? {
        guard let disk else { return nil }
        let downloads = hasUpdatesToDownload
            && disk.blocks(.stage, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB)
        let installs  = hasUpdatesToInstall
            && disk.blocks(.apply, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB)
        var heldLabels: [String] = []
        if !downloads {
            heldLabels += held.stillHeldForStage(disk: disk, applyFloorGB: applyFloorGB)
                .filter(pendingDownloads.contains)
        }
        if !installs {
            heldLabels += held.stillHeldForApply(disk: disk).filter(pendingInstalls.contains)
        }
        // A rollback ignores the apply floor, so it's listed even when installs are paused.
        heldLabels += held.stillHeldForRollback(disk: disk).filter(pendingRollbacks.contains)
        guard downloads || installs || !heldLabels.isEmpty else { return nil }
        return DiskPause(downloadsPaused: downloads, installsPaused: installs,
                         availableBytes: disk.availableBytes,
                         heldLabels: Array(Set(heldLabels)).sorted())
    }
}

// MARK: - On-demand actions

/// Whether low disk space would stop an on-demand action before it does anything, so
/// PatcherMenu and Available Software can disable its button. Mirrors patcher: a stage
/// run stops before its first download below DiskMinimumFreeGBStage, an apply installs
/// nothing below DiskMinimumFreeGBApply, and a single update too big for the space left
/// is skipped.
nonisolated enum DiskOnDemand {

    /// True when a Download new Updates run would stop before its first download.
    static func blocksDownloads(disk: DiskSpace?, stageFloorGB: Int) -> Bool {
        disk?.isBelow(floorGB: stageFloorGB) ?? false
    }

    /// True when an Apply pending updates run would install nothing.
    static func blocksInstalls(disk: DiskSpace?, applyFloorGB: Int) -> Bool {
        disk?.isBelow(floorGB: applyFloorGB) ?? false
    }

    /// True when installing `label` now would only be skipped for space. `staged` says
    /// whether its download is already on disk; one that isn't must download first.
    static func blocksUpdate(label: String, staged: Bool, disk: DiskSpace?, held: DiskHeldItems,
                             stageFloorGB: Int, applyFloorGB: Int) -> Bool {
        guard let disk else { return false }
        if disk.isBelow(floorGB: applyFloorGB) { return true }
        if staged {
            return held.stillHeldForApply(disk: disk).contains(label)
        }
        return disk.isBelow(floorGB: stageFloorGB)
            || held.stillHeldForStage(disk: disk, applyFloorGB: applyFloorGB).contains(label)
    }
}
