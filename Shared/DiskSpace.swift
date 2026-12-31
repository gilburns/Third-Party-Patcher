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

// MARK: - Menu notice

/// What PatcherMenu tells the user when low disk space is holding updates back.
nonisolated struct DiskPause: Equatable {
    let downloadsPaused: Bool
    let installsPaused: Bool
    let availableBytes: Int64

    /// nil when nothing is waiting, or the space available blocks nothing that is.
    static func evaluate(disk: DiskSpace?, stageFloorGB: Int, applyFloorGB: Int,
                         hasUpdatesToDownload: Bool, hasUpdatesToInstall: Bool) -> DiskPause? {
        guard let disk else { return nil }
        let downloads = hasUpdatesToDownload
            && disk.blocks(.stage, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB)
        let installs  = hasUpdatesToInstall
            && disk.blocks(.apply, stageFloorGB: stageFloorGB, applyFloorGB: applyFloorGB)
        guard downloads || installs else { return nil }
        return DiskPause(downloadsPaused: downloads, installsPaused: installs,
                         availableBytes: disk.availableBytes)
    }
}
