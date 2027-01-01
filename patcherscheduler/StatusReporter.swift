//
//  StatusReporter.swift
//  patcherscheduler
//
//  Reads SchedulerState + Preferences and prints the current patching schedule,
//  either as a human-readable table or as JSON / plist.
//
//  Usage:
//    patcherscheduler status            → table
//    patcherscheduler status --json     → JSON
//    patcherscheduler status --plist    → plist (XML)
//

import Foundation

struct StatusReporter {

    let state: SchedulerState
    let prefs: Preferences
    let now:   Date
    let power: PowerStatus
    let network: NetworkCost
    let disk: DiskSpace?

    init() {
        self.state   = SchedulerState.load()
        self.prefs   = Preferences()
        self.now     = Date()
        self.power   = PowerStatus.current()
        self.network = NetworkCost.current()
        self.disk    = DiskSpace.current()
    }

    // MARK: - Entry

    func run(args: [String]) {
        if args.contains("--json") {
            printJSON()
        } else if args.contains("--plist") {
            printPlist()
        } else {
            printTable()
        }
    }


    // MARK: - Data model

    struct PhaseInfo {
        let phase: String
        let lastRun: Date?
        let intervalLabel: String
        let nextRun: Date?          // nil = "No pending updates" / not applicable
        let note: String?           // extra contextual note (e.g. "label update trigger")
    }

    func buildPhaseInfos() -> [PhaseInfo] {
        var infos: [PhaseInfo] = []

        // ── Scan ──────────────────────────────────────────────────────────────
        let scanInterval = prefs.scanIntervalDays
        let scanNext: Date? = state.lastScanDate.map {
            Calendar.current.date(byAdding: .day, value: scanInterval, to: $0)!
        }
        var scanNote: String? = nil
        if prefs.scanOnLabelUpdate, let lastScan = state.lastScanDate {
            let current = loadInstallomatorVersion()
            let atScan  = state.installomatorVersionAtLastScan ?? ""
            if !current.isEmpty && current != atScan {
                scanNote = "label update pending (last scan: \(atScan), current: \(current))"
            }
        }
        infos.append(PhaseInfo(
            phase: "Scan",
            lastRun: state.lastScanDate,
            intervalLabel: "\(scanInterval)d",
            nextRun: scanNext,
            note: scanNote
        ))

        // ── Check ─────────────────────────────────────────────────────────────
        let checkInterval = prefs.checkIntervalHours
        let checkNext: Date? = state.lastCheckDate.map {
            $0.addingTimeInterval(TimeInterval(checkInterval * 3600))
        }
        infos.append(PhaseInfo(
            phase: "Check",
            lastRun: state.lastCheckDate,
            intervalLabel: "\(checkInterval)h",
            nextRun: checkNext,
            note: nil
        ))

        // ── Stage ─────────────────────────────────────────────────────────────
        let stageInterval = prefs.stageIntervalHours
        let stageNext: Date? = state.lastStageDate.map {
            $0.addingTimeInterval(TimeInterval(stageInterval * 3600))
        }
        infos.append(PhaseInfo(
            phase: "Stage",
            lastRun: state.lastStageDate,
            intervalLabel: "\(stageInterval)h",
            nextRun: stageNext,
            note: nil
        ))

        // ── Apply ─────────────────────────────────────────────────────────────
        let applyInterval = prefs.applyIntervalHours
        let applyNext: Date?
        let applyNote: String?

        if prefs.monthlyPatchingCadenceEnabled {
            applyNext = nextMonthlyPatchDate()
            applyNote = "monthly cadence (\(weekdayName(prefs.patchingWeekday)), week \(prefs.patchingWeekOfMonth))"
        } else if let firstPending = state.firstPendingDate {
            let daysPending = Calendar.current.dateComponents([.day], from: firstPending, to: now).day ?? 0
            if let lastApply = state.lastApplyDate {
                applyNext = lastApply.addingTimeInterval(TimeInterval(applyInterval * 3600))
            } else {
                applyNext = now   // overdue — never applied
            }
            applyNote = "deadline mode, \(daysPending)d pending (first: \(shortDate(firstPending)))"
        } else {
            applyNext = nil
            applyNote = "no pending updates recorded"
        }
        infos.append(PhaseInfo(
            phase: "Apply",
            lastRun: state.lastApplyDate,
            intervalLabel: prefs.monthlyPatchingCadenceEnabled ? "monthly" : "\(applyInterval)h",
            nextRun: applyNext,
            note: applyNote
        ))

        return infos
    }


    // MARK: - Table output

    func printTable() {
        let infos = buildPhaseInfos()
        let w = 70

        print(String(repeating: "═", count: w))
        print(" Patcher Schedule Status  —  \(shortDateTime(now))")
        if let delay = deploymentDelayLine() {
            print(" \(delay)")
        }
        print(" \(powerLine())")
        print(" \(networkLine())")
        print(" \(diskLine())")
        if let rollback = rollbackLine() {
            print(" \(rollback)")
        }
        print(String(repeating: "═", count: w))
        print(" \(col("Phase", 7))  \(col("Last Run", 21))  \(col("Interval", 10))  Next Run")
        print(String(repeating: "─", count: w))

        for info in infos {
            let lastStr = info.lastRun.map { shortDateTime($0) } ?? "never"
            let nextStr = nextRunString(info.nextRun)
            let relStr  = info.nextRun.map { "  (\(relativeTime($0)))" } ?? ""
            print(" \(col(info.phase, 7))  \(col(lastStr, 21))  \(col(info.intervalLabel, 10))  \(nextStr)\(relStr)")
            if let note = info.note {
                print("          ↳ \(note)")
            }
        }

        print(String(repeating: "═", count: w))
    }

    /// Left-pads (or truncates) `s` to exactly `width` characters.
    private func col(_ s: String, _ width: Int) -> String {
        if s.count >= width { return s }
        return s + String(repeating: " ", count: width - s.count)
    }


    // MARK: - JSON output

    func printJSON() {
        let dict = buildDict()
        guard let data = try? JSONSerialization.data(withJSONObject: dict,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        print(String(data: data, encoding: .utf8) ?? "")
    }


    // MARK: - Plist output

    func printPlist() {
        let dict = buildDict()
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict,
                                                              format: .xml, options: 0) else { return }
        print(String(data: data, encoding: .utf8) ?? "")
    }


    // MARK: - Shared dict builder

    private func buildDict() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let infos = buildPhaseInfos()

        func phaseDict(_ info: PhaseInfo) -> [String: Any] {
            var d: [String: Any] = [
                "intervalLabel": info.intervalLabel,
                "isDue": info.nextRun.map { $0 <= now } ?? false
            ]
            if let lr = info.lastRun  { d["lastRun"]  = iso.string(from: lr) }
            if let nr = info.nextRun  { d["nextRun"]  = iso.string(from: nr) }
            if let note = info.note   { d["note"]     = note }
            return d
        }

        var out: [String: Any] = ["generatedAt": iso.string(from: now)]
        for info in infos { out[info.phase.lowercased()] = phaseDict(info) }

        // Initial deployment delay
        if prefs.initialScanDelayEnabled {
            var dd: [String: Any] = ["enabled": true]
            if let fl = state.firstLaunchDate {
                dd["firstLaunchDate"] = iso.string(from: fl)
                if let d = state.initialScanDelaySeconds {
                    dd["delaySeconds"] = d
                    if let ended = state.initialScanDelayEndedByUserDate {
                        dd["status"] = "endedByUser"
                        dd["endedByUserDate"] = iso.string(from: ended)
                    } else {
                        let elapsed = now.timeIntervalSince(fl) >= TimeInterval(d)
                        dd["status"] = elapsed ? "completed" : "waiting"
                        if !elapsed {
                            let remaining = TimeInterval(d) - now.timeIntervalSince(fl)
                            dd["remainingSeconds"] = Int(remaining)
                        }
                    }
                } else {
                    dd["status"] = "not applied (disabled at first launch)"
                }
            } else {
                dd["status"] = "first launch not yet recorded"
            }
            out["initialDeploymentDelay"] = dd
        } else {
            out["initialDeploymentDelay"] = ["enabled": false]
        }

        // Power state and which phases it currently blocks
        var pd: [String: Any] = [
            "formFactor":           power.formFactor,
            "powerSource":          power.source.rawValue,
            "onBattery":            power.isOnBattery,
            "allowedPhasesOnBattery": prefs.batteryAllowedPhases.sorted().map(\.rawValue),
            "batteryMinimumPercent": prefs.batteryMinimumPercent,
            "blockedPhases":        batteryBlockedPhases().map(\.rawValue)
        ]
        if let pct = power.batteryPercent { pd["batteryPercent"] = pct }
        out["power"] = pd

        // Network cost and which phases it currently blocks
        var nd: [String: Any] = [
            "interface":              network.interface.rawValue,
            "expensive":              network.isExpensive,
            "lowDataMode":            network.isConstrained,
            "metered":                isMetered,
            "allowedPhasesOnMetered": prefs.meteredAllowedPhases.sorted().map(\.rawValue),
            "includeLowDataMode":     prefs.meteredIncludeLowDataMode,
            "maxBlockedDays":         prefs.meteredMaxBlockedDays,
            "blockedPhases":          meteredBlockedPhases().map(\.rawValue)
        ]
        if let since = state.meteredBlockedSince {
            nd["blockedSince"] = ISO8601DateFormatter().string(from: since)
            nd["daysBlocked"]  = MeteredGate.daysBlocked(since: since, now: now)
        }
        out["network"] = nd

        // Disk space and which phases it currently blocks
        var dd: [String: Any] = [
            "minimumFreeGBStage": prefs.diskMinimumFreeGBStage,
            "minimumFreeGBApply": prefs.diskMinimumFreeGBApply,
            "notifyUser":         prefs.diskLowSpaceNotifyUser,
            "blockedPhases":      diskBlockedPhases().map(\.rawValue)
        ]
        if let disk {
            dd["availableBytes"] = disk.availableBytes
            let held = DiskHeldItems.load()
            dd["heldDownloads"] = held.stillHeldForStage(disk: disk, applyFloorGB: prefs.diskMinimumFreeGBApply)
            dd["heldInstalls"]  = held.stillHeldForApply(disk: disk)
            dd["heldRollbacks"] = held.stillHeldForRollback(disk: disk)
                .filter(Set(prefs.rollbackHoldConfigured).contains)
        }
        if let notified = state.lowDiskNotifiedDate {
            dd["userNotified"] = ISO8601DateFormatter().string(from: notified)
        }
        out["disk"] = dd

        // Rollback store totals (RollbackLabels / RollbackHold)
        out["rollback"] = prefs.rollbackStatusReport().totalsObject()

        return out
    }


    // MARK: - Helpers

    private func nextRunString(_ date: Date?) -> String {
        guard let date else { return "—" }
        if date <= now { return "due now" }
        return shortDateTime(date)
    }

    private func relativeTime(_ date: Date) -> String {
        let diff = date.timeIntervalSince(now)
        if diff < 0 { return "overdue" }
        let totalMinutes = Int(diff / 60)
        let days    = totalMinutes / (60 * 24)
        let hours   = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    private func shortDateTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private func deploymentDelayLine() -> String? {
        guard prefs.initialScanDelayEnabled, let fl = state.firstLaunchDate,
              let d = state.initialScanDelaySeconds else { return nil }
        if let ended = state.initialScanDelayEndedByUserDate {
            return "Initial deployment delay: ended early by user scan (\(shortDateTime(ended)))"
        }
        let elapsed = now.timeIntervalSince(fl) >= TimeInterval(d)
        if elapsed { return "Initial deployment delay: completed" }
        let remaining = TimeInterval(d) - now.timeIntervalSince(fl)
        return "Initial deployment delay: \(relativeTime(now.addingTimeInterval(remaining))) remaining"
    }

    /// Phases the current power state would block, in phase order.
    /// "Rollback: 3 enrolled, 2 ready, 1 held, 840 MB kept", or nil when nothing is enrolled.
    private func rollbackLine() -> String? {
        let r = prefs.rollbackStatusReport()
        guard r.enrolledCount > 0 else { return nil }
        let kept = ByteCountFormatter.string(fromByteCount: r.storeBytes, countStyle: .file)
        return "Rollback: \(r.enrolledCount) enrolled, \(r.readyLabels.count) ready, \(r.heldLabels.count) held, \(kept) kept"
    }

    private func batteryBlockedPhases() -> [GatedPhase] {
        GatedPhase.allCases.filter {
            power.blockReason(for: $0, allowedOnBattery: prefs.batteryAllowedPhases,
                              minimumPercent: prefs.batteryMinimumPercent) != nil
        }
    }

    /// e.g. "Power: laptop, on battery (42%) — blocked on battery: stage, apply"
    private func powerLine() -> String {
        let blocked = batteryBlockedPhases()
        guard !blocked.isEmpty else { return "Power: \(power.summary)" }
        return "Power: \(power.summary) — blocked on battery: \(blocked.map(\.rawValue).joined(separator: ", "))"
    }

    /// Phases the space available would block, in phase order.
    private func diskBlockedPhases() -> [GatedPhase] {
        guard let disk else { return [] }
        return GatedPhase.allCases.filter {
            disk.blocks($0, stageFloorGB: prefs.diskMinimumFreeGBStage, applyFloorGB: prefs.diskMinimumFreeGBApply)
        }
    }

    /// e.g. "Disk: 8.2 GB available — blocked on low space: stage"
    private func diskLine() -> String {
        guard let disk else { return "Disk: free space unknown" }
        var line = "Disk: \(disk.summary)"
        let blocked = diskBlockedPhases()
        if !blocked.isEmpty {
            line += " — blocked on low space: \(blocked.map(\.rawValue).joined(separator: ", "))"
        }
        let held = DiskHeldItems.load()
        let items = held.stillHeldForStage(disk: disk, applyFloorGB: prefs.diskMinimumFreeGBApply)
            + held.stillHeldForApply(disk: disk)
            + held.stillHeldForRollback(disk: disk).filter(Set(prefs.rollbackHoldConfigured).contains)
        if !items.isEmpty {
            line += " — too big for the space left: \(Array(Set(items)).sorted().joined(separator: ", "))"
        }
        return line
    }

    private var isMetered: Bool {
        network.isMetered(includeLowDataMode: prefs.meteredIncludeLowDataMode)
    }

    /// Phases the current network would block, in phase order. A phase past the
    /// MeteredMaxBlockedDays override isn't listed — the scheduler will run it.
    private func meteredBlockedPhases() -> [GatedPhase] {
        GatedPhase.allCases.filter {
            var since = state.meteredBlockedSince
            if case .blocked = MeteredGate.decide(
                phase: $0, metered: isMetered, allowed: prefs.meteredAllowedPhases,
                maxBlockedDays: prefs.meteredMaxBlockedDays, blockedSince: &since, now: now
            ) { return true }
            return false
        }
    }

    /// e.g. "Network: Wi-Fi, personal hotspot — blocked on metered: stage (3 of 30 days)"
    private func networkLine() -> String {
        let blocked = meteredBlockedPhases()
        guard !blocked.isEmpty else { return "Network: \(network.summary)" }
        var line = "Network: \(network.summary) — blocked on metered: \(blocked.map(\.rawValue).joined(separator: ", "))"
        let limit = prefs.meteredMaxBlockedDays
        if let since = state.meteredBlockedSince, limit > 0 {
            line += " (\(MeteredGate.daysBlocked(since: since, now: now)) of \(limit) days)"
        }
        return line
    }

    private func nextMonthlyPatchDate() -> Date? {
        var cal = Calendar.current
        cal.locale = Locale(identifier: "en_US_POSIX")
        // Try this month first, then next month
        for offset in 0...1 {
            guard let baseMonth = cal.date(byAdding: .month, value: offset, to: now) else { continue }
            var comps = cal.dateComponents([.year, .month], from: baseMonth)
            comps.weekday        = prefs.patchingWeekday
            comps.weekdayOrdinal = prefs.patchingWeekOfMonth
            if let candidate = cal.date(from: comps), candidate > now { return candidate }
        }
        return nil
    }

    private func weekdayName(_ weekday: Int) -> String {
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let index = max(0, min(weekday - 1, 6))
        return names[index]
    }

    private func loadInstallomatorVersion() -> String {
        (try? String(contentsOf: AppConstants.installomatorVersionFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
