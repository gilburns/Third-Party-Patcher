//
//  DiskSummary.swift
//  patcherreport
//
//  Disk space for the summary report: free space, the floors, and whether low space is
//  holding back updates that are waiting. The same decision PatcherMenu's notice and
//  Available Software's banner show, so admins (and Jamf Extension Attributes) can see
//  which Macs are held back by disk space.
//

import Foundation

struct DiskSummary {

    /// Free space on the startup volume, as Storage settings counts it; nil when unreadable.
    let availableBytes: Int64?
    let minimumFreeGBStage: Int
    let minimumFreeGBApply: Int
    /// Updates waiting to download are held back by DiskMinimumFreeGBStage.
    let downloadsPaused: Bool
    /// Downloaded updates are held back by DiskMinimumFreeGBApply (whether or not
    /// installs are due yet in monthly mode).
    let installsPaused: Bool
    /// Labels held back on their own as too big for the space left, when the floors
    /// don't already pause that phase. Includes waiting RollbackHold rollbacks.
    let heldLabels: [String]
    /// When the user was last told low space is holding updates back; nil once cleared.
    let userNotifiedDate: Date?

    /// True when low space is holding back anything that is waiting.
    var lowSpace: Bool { downloadsPaused || installsPaused || !heldLabels.isEmpty }

    /// Free space in whole GB (decimal, rounded down), for simple comparisons in scripts.
    var availableGB: Int? { availableBytes.map { Int($0 / DiskSpace.bytesPerGB) } }

    init(_ ctx: ReportContext) {
        let prefs = ctx.prefs
        let disk = DiskSpace.current()
        let staged = Set(StagedCache.entries().filter { $0.stagedDate != nil }.map(\.label))
        let downloads = StageCandidates.labels(prefs: prefs, staged: staged)
        let pause = DiskPause.evaluate(
            disk: disk,
            stageFloorGB: prefs.diskMinimumFreeGBStage,
            applyFloorGB: prefs.diskMinimumFreeGBApply,
            hasUpdatesToDownload: !downloads.isEmpty,
            hasUpdatesToInstall: !staged.isEmpty,
            held: DiskHeldItems.load(),
            pendingDownloads: downloads,
            pendingInstalls: staged,
            pendingRollbacks: Set(prefs.rollbackHoldConfigured)
        )
        availableBytes     = disk?.availableBytes
        minimumFreeGBStage = prefs.diskMinimumFreeGBStage
        minimumFreeGBApply = prefs.diskMinimumFreeGBApply
        downloadsPaused    = pause?.downloadsPaused ?? false
        installsPaused     = pause?.installsPaused ?? false
        heldLabels         = pause?.heldLabels ?? []
        userNotifiedDate   = ctx.schedulerState.lowDiskNotifiedDate
    }

    // MARK: - Output

    func jsonObject() -> [String: Any] {
        var d: [String: Any] = [
            "minimumFreeGBStage": minimumFreeGBStage,
            "minimumFreeGBApply": minimumFreeGBApply,
            "downloadsPaused":    downloadsPaused,
            "installsPaused":     installsPaused,
            "heldLabels":         heldLabels,
            "lowSpace":           lowSpace,
        ]
        if let availableBytes { d["availableBytes"] = availableBytes }
        if let availableGB    { d["availableGB"]    = availableGB }
        if let userNotifiedDate { d["userNotified"] = ISO8601DateFormatter().string(from: userNotifiedDate) }
        return d
    }

    func csvRows() -> [[String]] {
        [
            ["diskAvailableBytes",     availableBytes.map { "\($0)" } ?? ""],
            ["diskAvailableGB",        availableGB.map { "\($0)" } ?? ""],
            ["diskMinimumFreeGBStage", "\(minimumFreeGBStage)"],
            ["diskMinimumFreeGBApply", "\(minimumFreeGBApply)"],
            ["diskDownloadsPaused",    "\(downloadsPaused)"],
            ["diskInstallsPaused",     "\(installsPaused)"],
            ["diskHeldLabels",         heldLabels.joined(separator: " ")],
            ["diskLowSpace",           "\(lowSpace)"],
        ]
    }

    func tableLines() -> [String] {
        func line(_ label: String, _ value: String) -> String { " \(col(label, 34)) \(value)" }
        var lines: [String] = []
        let free = availableBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) } ?? "unknown"
        lines.append(line("Disk free:", "\(free)  (floors: download \(minimumFreeGBStage) GB, install \(minimumFreeGBApply) GB)"))
        let paused: String
        switch (downloadsPaused, installsPaused) {
        case (true, true):  paused = "downloads and installs"
        case (true, false): paused = "downloads"
        case (false, true): paused = "installs"
        default:            paused = "nothing"
        }
        lines.append(line("Paused for disk space:", paused))
        if !heldLabels.isEmpty {
            lines.append(line("Too big for the space left:", heldLabels.joined(separator: ", ")))
        }
        if let userNotifiedDate {
            lines.append(line("User notified:", shortDateTime(userNotifiedDate)))
        }
        return lines
    }
}
