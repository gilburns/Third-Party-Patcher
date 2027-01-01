//
//  PatcherScheduler.swift
//  patcher
//
//  Created by Gil Burns on 4/15/26.
//

import Foundation

/// The patcher subcommand Process currently being waited on, for the SIGTERM handler
/// (main.swift) to forward the signal to. Written only on the work queue; read on the
/// GCD signal-handler thread.
nonisolated(unsafe) var activeChildProcess: Process?

// MARK: - Scheduler

struct PatcherScheduler {

    let prefs: Preferences

    func runCycle() {

        // 0. Self-update reconcile: record a finished handoff and clean up after it.
        //    Local-only, so it runs before every other check. True while the helper is
        //    still installing, so no second self-update starts.
        let selfUpdateInProgress = SelfUpdate.reconcile(now: Date())

        // 1. One-time initial deployment delay. Evaluated first so the delay is
        //    recorded in scheduler state before the menu bar app reads it.
        let delayElapsed = initialDeploymentDelayElapsed()

        // 2. User LaunchAgent management (menu bar app, notifier). Runs even during
        //    the initial delay — it's local-only, and lets PatcherMenu show the countdown.
        manageMenuBarApp()
        manageNotifierApp()

        guard delayElapsed else {
            Logger.log("ℹ️ Initial deployment delay has not elapsed — skipping cycle.")
            return
        }

        // ── App removal ───────────────────────────────────────────────────────
        // RemovalLabels: local-only and quick, so it runs every cycle ahead of the patch
        // phases, with no network, battery, metered or Focus gating. patcher logs only
        // what changed since the last pass.
        if !prefs.removalLabelsConfigured.isEmpty {
            _ = runSubcommandStatus("remove", args: ["--scheduled"], quiet: true)
        }

        // ── Rollback ──────────────────────────────────────────────────────────
        // RollbackHold: a rollback is urgent and its installers are already on disk, so it
        // runs every cycle after removal with no network, battery, metered or Focus gating,
        // and ignores the apply disk floor. patcher holds back only a rollback that won't fit.
        // It also releases labels taken out of RollbackHold, so it keeps running while any
        // label is still held.
        if !prefs.rollbackHoldConfigured.isEmpty || !RollbackStore.heldLabels().isEmpty {
            _ = runSubcommandStatus("rollback", args: ["--scheduled"], quiet: true)
        }

        var state   = SchedulerState.load()
        let now     = Date()
        var dirty   = false
        var scanRan = false

        // ── Metered network ───────────────────────────────────────────────────
        // Read once per cycle. Back on an unmetered network, the blocked clock resets,
        // so MeteredMaxBlockedDays counts consecutive days without one.
        let network   = NetworkCost.current()
        let onMetered = network.isMetered(includeLowDataMode: prefs.meteredIncludeLowDataMode)
        if !onMetered, state.meteredBlockedSince != nil {
            state.meteredBlockedSince = nil
            Logger.log("📶 On an unmetered network (\(network.summary)) — metered hold cleared.")
            dirty = true
        }
        var meteredOverridden = Set<GatedPhase>()

        // ── Disk space ────────────────────────────────────────────────────────
        // Each gated phase reads the space fresh (a stage run can fill the disk before
        // apply). Here, once low space no longer holds anything back (space is back above
        // the floors, or nothing is waiting behind them), the low-space notification is
        // withdrawn and its clock reset, so the next shortage notifies at once.
        if state.lowDiskNotifiedDate != nil, let disk = DiskSpace.current() {
            let aboveFloors = !disk.isBelow(floorGB: prefs.diskMinimumFreeGBStage)
                && !disk.isBelow(floorGB: prefs.diskMinimumFreeGBApply)
            let downloadsHeld = disk.isBelow(floorGB: prefs.diskMinimumFreeGBStage) && !unstagedPendingLabels().isEmpty
            let installsHeld = disk.isBelow(floorGB: prefs.diskMinimumFreeGBApply) && !stagedLabels().isEmpty
            if !downloadsHeld, !installsHeld, diskHeldWaiting(disk: disk).isEmpty {
                state.lowDiskNotifiedDate = nil
                UserNotificationQueue.enqueue(.withdraw(replaceID: Self.lowDiskNotificationID))
                Logger.log(aboveFloors
                    ? "💾 Disk space is back above the floors (\(disk.summary)) — low-space notice cleared."
                    : "💾 Low disk space is no longer holding any update back (\(disk.summary)) — low-space notice cleared.")
                dirty = true
            }
        }

        /// True (and logs why) when battery, disk-space or metered-network policy forbids
        /// running `phase` this cycle. Call only when the phase is otherwise due, so idle cycles
        /// don't log and the metered clock only starts when something is actually held back.
        /// `checkDisk: false` skips the disk floors, for work that checks its own space.
        func blocked(_ phase: GatedPhase, _ phaseName: String, checkDisk: Bool = true) -> Bool {
            if blockedByBattery(phase, phaseName: phaseName) { return true }
            // Before the metered check, so a disk-blocked phase doesn't start the metered clock.
            let notifiedBefore = state.lowDiskNotifiedDate
            let diskBlocked = checkDisk && blockedByDisk(phase, phaseName: phaseName, state: &state, now: now)
            if state.lowDiskNotifiedDate != notifiedBefore { dirty = true }
            if diskBlocked { return true }
            let hadClock = state.meteredBlockedSince != nil
            let decision = MeteredGate.decide(
                phase: phase, metered: onMetered, allowed: prefs.meteredAllowedPhases,
                maxBlockedDays: prefs.meteredMaxBlockedDays,
                blockedSince: &state.meteredBlockedSince, now: now
            )
            if !hadClock && state.meteredBlockedSince != nil {
                // Stage with nothing to download is still held (a check this cycle could
                // find something), but nothing is waiting yet, so don't start the clock.
                if phase == .stage && !hasUnstagedPendingUpdates() {
                    state.meteredBlockedSince = nil
                } else {
                    dirty = true
                }
            }
            switch decision {
            case .run:
                return false
            case .blocked(let days):
                let limit = prefs.meteredMaxBlockedDays
                let override = limit > 0 ? "runs anyway after \(limit) day(s), \(days) so far" : "no override"
                Logger.log("📶 \(phaseName) skipped — \(network.summary); '\(phase.rawValue)' is not in MeteredAllowedPhases (\(override)). Will retry on an unmetered network.")
                return true
            case .override(let days):
                if !meteredOverridden.contains(phase) {
                    Logger.log("⚠️ \(phaseName): held back \(days) day(s) on a metered network (\(network.summary)) — MeteredMaxBlockedDays (\(prefs.meteredMaxBlockedDays)) reached, running anyway.")
                }
                meteredOverridden.insert(phase)
                return false
            }
        }

        // ── Pre-evaluate which network-dependent phases are due ───────────────
        // Computed upfront so we can perform one connectivity check before
        // touching the network, rather than failing mid-run.
        // A phase the battery or metered-network policy blocks counts as not due: its
        // timer isn't reset, so it runs on a later cycle once the Mac is on AC, charged,
        // or on an unmetered network.
        let scanKind     = self.scanKind(state: state, now: now)
        let scanAllowed  = scanKind != nil && !blocked(.scan, "Scan")
        // A full scan covers check, light scan and the rate-limit retry; a changed-labels
        // scan covers only the labels it runs, so they stay due.
        let scanDue      = scanAllowed && scanKind == .full
        let changedLabelsScanDue = scanAllowed && scanKind == .changedLabels
        // Light scan is only relevant when full scan won't already cover it this cycle.
        // It needs the network only when it finds newly-installed labels (scanSingleLabel).
        let lightScanDue = !scanDue && shouldRunLightScan(state: state, now: now)
                           && !blocked(.scan, "Light scan")
        // Check is only relevant when scan won't already cover it this cycle.
        let checkDue     = !scanDue && shouldRunCheck(state: state, now: now)
                           && !blocked(.check, "Check")
        // Labels a scan or check deferred because the GitHub API rate limit ran out,
        // retried once it has reset. Not needed when a full scan runs this cycle.
        let gitHubRetryDue = !scanDue && shouldRetryGitHubDeferred(now: now)
                             && !blocked(.scan, "GitHub rate-limit retry")
        let stageDue     = shouldRunStage(state: state, now: now)
        let metadataDue  = shouldRunMetadataSync(state: state, now: now)

        // ── Apply lookahead ────────────────────────────────────────────────────
        // If apply's schedule condition would already be satisfied one cycle from now,
        // and discovered items still need downloading, stage them a cycle early so
        // apply runs as a full pass instead of a partial one once its window opens.
        let applyDueNextCycle = resolveApplySchedule(
            state: state, now: now.addingTimeInterval(AppConstants.schedulerCycleIntervalSeconds)
        ) != nil
        let stageCatchUpNeeded = !stageDue && applyDueNextCycle && hasUnstagedPendingUpdates()
        if stageCatchUpNeeded {
            Logger.log("ℹ️ Stage: apply due next cycle with unstaged updates — staging early.")
        }
        let stageRuns = (stageDue || stageCatchUpNeeded) && !blocked(.stage, "Stage")

        // Self-update downloads a pkg, so it follows the stage battery / metered rules, but
        // not DiskMinimumFreeGBStage: the pkg is small, and `patcher selfUpdate` checks
        // its own space (DiskSpace.selfUpdateBlockReason) before downloading and installing.
        let selfUpdateDue = prefs.selfUpdateEnabled && !selfUpdateInProgress
                            && shouldRunSelfUpdate(state: state, now: now)
                            && !blocked(.stage, "Self-update", checkDisk: false)

        // ── Internet connectivity check ───────────────────────────────────────
        // Performed once, only when at least one phase requires the network.
        // Verifies real internet access AND rules out captive-portal situations
        // with a plain-HTTP probe of captive.apple.com (as macOS does), falling back
        // to https://www.apple.com/library/test/success.html on a network error.
        // apply is intentionally excluded — it runs from already-staged files.
        // lightScan is included because scanSingleLabel (called on hits) needs the network.
        let networkPhaseDue = scanDue || changedLabelsScanDue || lightScanDue || checkDue || gitHubRetryDue || stageRuns || metadataDue || selfUpdateDue
        let networkOK: Bool
        if networkPhaseDue {
            networkOK = isInternetAvailable()
            if !networkOK {
                Logger.log("⚠️ No internet connectivity (or captive portal detected) — scan/check/stage skipped this cycle.")
            }
        } else {
            networkOK = true   // no network phase due; value unused below
        }

        // ── Metadata sync ─────────────────────────────────────────────────────
        if metadataDue && networkOK {
            syncMetadata(state: &state, now: now)
            dirty = true
        }

        // ── Scan ──────────────────────────────────────────────────────────────
        // Long interval (default 30 days). Also fires when Installomator labels
        // have been updated since the last scan.
        // Scan discovers apps AND checks versions — no separate check needed after.
        // Silent and read-only — no Focus check.
        if scanDue && networkOK {
            writeActivePhase("scan")
            let scanStatus = runSubcommandStatus("scan")
            clearActivePhase()
            if scanStatus == AppConstants.labelsUnavailableExitCode {
                Logger.log("⚠️ Scan: no labels available — not recording scan; will retry next cycle.")
            } else {
                state.lastScanDate   = now
                state.lastCheckDate  = now   // scan includes the check — reset check timer too
                state.installomatorVersionAtLastScan = loadEffectiveLabelsVersion()
                scanRan = true
                dirty   = true

                // Piggyback log cleanup on the scan cadence (~30 days).
                // Runs after the scan so slow log I/O doesn't delay the scan itself.
                if prefs.logRetentionDays > 0 {
                    runSubcommand("cleanLogs")
                }
            }
        }

        // ── Changed-labels scan ───────────────────────────────────────────────
        // Labels were updated since the last scan: scan only the labels added or
        // changed. Not a full scan, so the scan and check timers are left alone.
        if changedLabelsScanDue && networkOK {
            writeActivePhase("scan")
            let scanStatus = runSubcommandStatus("scan", args: ["--changed-labels"])
            clearActivePhase()
            if scanStatus == AppConstants.labelsUnavailableExitCode {
                Logger.log("⚠️ Changed-labels scan: no labels available — will retry next cycle.")
            } else {
                state.installomatorVersionAtLastScan = loadEffectiveLabelsVersion()
                dirty = true
            }
        }

        // ── Light Scan ────────────────────────────────────────────────────────
        // Default 24 h. Checks scanned-folder plists for apps that
        // have since been installed by other means (MDM, user install, etc.).
        // No label scripts run; network only needed when a new install is found.
        // Skipped when a full scan ran this cycle (full scan already covered everything).
        if lightScanDue && networkOK {
            writeActivePhase("lightScan")
            runSubcommand("lightScan")
            clearActivePhase()
            state.lastLightScanDate = now
            dirty = true
        } else if scanRan {
            Logger.log("ℹ️ Light scan: skipped — full scan ran this cycle.")
        }

        // ── GitHub rate-limit retry ───────────────────────────────────────────
        // Re-runs only the labels deferred by the GitHub API rate limit, so they
        // don't wait for the next full scan. No scheduler timer: patcher clears
        // the deferred list as labels resolve.
        if gitHubRetryDue && networkOK {
            writeActivePhase("scan")
            runSubcommand("retryRateLimited")
            clearActivePhase()
        }

        // ── Check ─────────────────────────────────────────────────────────────
        // Short interval (default 4 h). Checks versions for already-discovered apps.
        // Skipped when scan ran this cycle — scan already performed the same work.
        if checkDue && networkOK {
            writeActivePhase("check")
            runSubcommand("check")
            clearActivePhase()
            state.lastCheckDate = now
            dirty = true
        } else if scanRan {
            Logger.log("ℹ️ Check: skipped — scan ran this cycle.")
        }

        // ── Stage ─────────────────────────────────────────────────────────────
        // Same interval as check (default 4 h). Downloads pending updates.
        // Also runs early (stageCatchUpNeeded) when apply is due next cycle and
        // items are still unstaged, so apply doesn't run a partial pass.
        // Check display assertions — a download can saturate bandwidth during a
        // presentation. Focus/DND alone doesn't block a silent background download.
        if stageRuns && networkOK {
            let bypassFocus = isFocusDeadlineReached(state: state, now: now) || isHardDeadlineReached(state: state, now: now)
            if prefs.focusCheckEnabled && !bypassFocus,
               let presenter = FocusDetector.activeDisplayAssertion(ignoredProcesses: prefs.focusIgnoredProcesses) {
                Logger.log("⏸️ Stage deferred — display assertion held by '\(presenter)'")
            } else {
                writeActivePhase("stage")
                runSubcommand("stage")
                clearActivePhase()
                state.lastStageDate = now
                // Track when updates first appeared so daysPending is accurate at apply time.
                if hasStagedUpdates() {
                    if state.firstPendingDate == nil {
                        state.firstPendingDate = now
                        Logger.log("ℹ️ Pending updates detected — firstPendingDate set to \(now).")
                    }
                } else {
                    state.firstPendingDate = nil
                }
                dirty = true
            }
        }

        // ── Apply ─────────────────────────────────────────────────────────────
        // Gated by the apply schedule (monthly cadence or deadline-based).
        // Checks active deferrals, Focus blockers, and hard deadline.
        if let applySchedule = resolveApplySchedule(state: state, now: now) {
            let deferralState = DeferralState.load()
            let staged = stagedLabels()
            if deferralState.isActive(now: now) {
                Logger.log("⏸️ Apply: deferral active — \(formatDeferralDuration(deferralState.remainingMinutes(now: now))) remaining.")
            } else if !applySchedule.hardDeadlineReached, !staged.isEmpty,
                      staged.isSubset(of: deferralState.deferredLabels(now: now)) {
                Logger.log("⏸️ Apply: every pending app is deferred by the user — waiting.")
            } else if blocked(.apply, "Apply") {
                // Logged by blocked(). No deferral is recorded and deadlines don't override
                // it — apply runs on the first cycle the power state, network and disk
                // space allow.
            } else if prefs.focusCheckEnabled && !applySchedule.focusDeadlineReached && !applySchedule.hardDeadlineReached,
               let blocker = FocusDetector.activeBlocker(ignoredProcesses: prefs.focusIgnoredProcesses) {
                let focusMins = prefs.deferralTimerFocus
                var deferral = DeferralState.load()
                deferral.recordFocusDeferral(minutes: focusMins)
                deferral.save()
                Logger.log("⏸️ Apply deferred \(formatDeferralDuration(focusMins)) — \(blocker)")
            } else {
                if applySchedule.hardDeadlineReached {
                    Logger.log("⚠️ Hard deadline reached — forcing apply regardless of Focus / deferral.")
                } else if applySchedule.focusDeadlineReached {
                    Logger.log("⚠️ Focus deadline reached — ignoring Focus / presentation state.")
                }
                let daysPending = state.firstPendingDate.map {
                    Calendar.current.dateComponents([.day], from: $0, to: now).day ?? 0
                } ?? 0

                // Safety net: the apply lookahead normally stages everything a cycle early,
                // but a new item can be discovered this same cycle, or a large download from
                // the lookahead pass may still be in flight. Catch up here so apply still runs
                // as a full pass rather than silently skipping unstaged items.
                if hasUnstagedPendingUpdates() {
                    if blocked(.stage, "Pre-apply stage") {
                        Logger.log("⚠️ Apply: unstaged updates found but staging isn't allowed right now — proceeding with apply for what's already staged.")
                    } else if isInternetAvailable() {
                        Logger.log("⚠️ Apply: unstaged updates found — staging before apply to avoid a partial pass.")
                        writeActivePhase("stage")
                        runSubcommand("stage")
                        clearActivePhase()
                        state.lastStageDate = now
                        dirty = true
                    } else {
                        Logger.log("⚠️ Apply: unstaged updates found but no internet connectivity — proceeding with apply for what's already staged.")
                    }
                }

                // Silent pre-pass: install anything whose blocking process isn't running.
                // Skipped items are not counted as deferrals.
                if prefs.quietApplyEnabled {
                    writeActivePhase("applyQuiet")
                    runSubcommand("applyQuiet")
                    clearActivePhase()
                }

                // Interactive apply: only if items remain after the quiet pre-pass
                // (or always, when quiet apply is disabled — preserves current behaviour).
                if !prefs.quietApplyEnabled || hasStagedUpdates() {
                    writeActivePhase("apply")
                    runSubcommand("apply", args: ["--days-pending", "\(daysPending)"])
                    clearActivePhase()
                }

                state.lastApplyDate = now
                // Clear firstPendingDate once all staged updates have been installed.
                if !hasStagedUpdates() {
                    state.firstPendingDate = nil
                    Logger.log("ℹ️ All updates applied — firstPendingDate cleared.")
                }
                if prefs.webhookSchedule.lowercased() == "immediate" {
                    runSubcommand("sendReport")
                    state.lastWebhookReportDate = now
                }
                dirty = true
            }
        }

        // ── Webhook report (scheduled modes) ─────────────────────────────────
        // "immediate" is handled inline after each apply run above.
        // All other schedules (daily, weekly, monthly, patchDay) are evaluated here
        // so they fire on any scheduler tick, even cycles where apply didn't run.
        if prefs.webhookSchedule.lowercased() != "immediate",
           isWebhookReportDue(state: state, now: now) {
            runSubcommand("sendReport")
            state.lastWebhookReportDate = now
            dirty = true
        }

        // Safety net: clear firstPendingDate whenever no staged updates remain, regardless
        // of which code path removed the files (apply, check discarding a superseded staged
        // update, manual install outside the scheduler, etc.).  Prevents the deadline clock
        // from continuing to count after all patches are gone.
        if state.firstPendingDate != nil && !hasStagedUpdates() {
            state.firstPendingDate = nil
            Logger.log("ℹ️ No staged updates remain — firstPendingDate cleared.")
            dirty = true
        }

        // Once a phase held back on a metered network has run under the
        // MeteredMaxBlockedDays override, restart the clock: further downloads wait for an
        // unmetered network (or another full MeteredMaxBlockedDays) rather than all running
        // on the hotspot from now on.
        let overrideRan = meteredOverridden.contains { phase in
            switch phase {
            case .scan:  return state.lastScanDate == now || state.lastLightScanDate == now
            case .check: return state.lastCheckDate == now
            case .stage: return state.lastStageDate == now
            case .apply: return state.lastApplyDate == now
            }
        }
        if overrideRan {
            state.meteredBlockedSince = nil
            Logger.log("📶 Metered override used — hold clock restarted.")
            dirty = true
        }

        // ── Items held back for disk space ────────────────────────────────────
        // Stage and apply skip single updates too big for the space left while the
        // floors still allow the rest. Tell the user which apps are waiting.
        if let disk = DiskSpace.current() {
            let waiting = diskHeldWaiting(disk: disk)
            if !waiting.isEmpty {
                let notifiedBefore = state.lowDiskNotifiedDate
                notifyLowDisk(disk, apps: waiting.map(displayName(for:)), state: &state, now: now)
                if state.lowDiskNotifiedDate != notifiedBefore { dirty = true }
            }
        }

        // ── Post-apply command ────────────────────────────────────────────────
        // After both apply passes, so a quiet pass and the dialog pass share one run.
        // Also sends a run held back by the minimum interval on an earlier cycle.
        runPostApplyCommandIfDue()

        // ── Self-update ───────────────────────────────────────────────────────
        // Last, after state is saved: a handoff installs the pkg from a separate launchd
        // job, and the pkg's preinstall stops this daemon partway through. Nothing may be
        // left running or unsaved when that happens. The timer is set even when the check
        // fails, so a failing self-update retries on the check interval, not every cycle.
        let selfUpdateRuns = selfUpdateDue && networkOK
        if selfUpdateRuns {
            state.lastSelfUpdateCheckDate = now
            dirty = true
        }

        if dirty { state.save() }

        if selfUpdateRuns {
            let status = runSubcommandStatus("selfUpdate", okStatuses: [SelfUpdateExit.handedOff.rawValue,
                                                                         SelfUpdateExit.inProgress.rawValue,
                                                                         SelfUpdateExit.lowDiskSpace.rawValue])
            if status == SelfUpdateExit.handedOff.rawValue {
                Logger.log("🚀 Self-update handed off — the scheduler will be restarted by the installer.")
            }
        }
    }

    func shouldRunSelfUpdate(state: SchedulerState, now: Date) -> Bool {
        guard let last = state.lastSelfUpdateCheckDate else {
            Logger.log("ℹ️ Self-update: never checked — scheduling now.")
            return true
        }
        let intervalHours = prefs.checkIntervalHours
        let hoursSince = Int(now.timeIntervalSince(last) / 3600)
        if hoursSince >= intervalHours {
            Logger.log("ℹ️ Self-update: due (\(hoursSince)h since last, interval \(intervalHours)h).")
            return true
        }
        Logger.verbose("ℹ️ Self-update: not due (\(hoursSince)/\(intervalHours)h since last check).")
        return false
    }


    // MARK: - Battery power

    /// True (and logs why) when the current power state forbids running `phase`,
    /// per `BatteryAllowedPhases` and `BatteryMinimumPercent`. Reads the power state
    /// fresh on each call, since a long scan or download can drain the battery
    /// before a later phase in the same cycle. Call only when the phase is otherwise
    /// due, so idle cycles don't log.
    private func blockedByBattery(_ phase: GatedPhase, phaseName: String) -> Bool {
        guard let reason = PowerStatus.current().blockReason(
            for: phase,
            allowedOnBattery: prefs.batteryAllowedPhases,
            minimumPercent: prefs.batteryMinimumPercent
        ) else { return false }
        Logger.log("🔋 \(phaseName) skipped — \(reason). Will retry next cycle.")
        return true
    }


    // MARK: - Disk space

    /// Notification Center identifier for the low-disk-space notification, so a repeat
    /// replaces the last one and recovery can withdraw it.
    static let lowDiskNotificationID = "lowDiskSpace"

    /// True (and logs why) when low disk space forbids running `phase`, per
    /// DiskMinimumFreeGBStage / DiskMinimumFreeGBApply. Before blocking, deletes kept
    /// rollback installers that can be downloaded again, until the floor is met. Deadlines
    /// don't override it: an install with no room would only fail. Notifies the user when
    /// something is actually waiting. Call only when the phase is otherwise due.
    private func blockedByDisk(_ phase: GatedPhase, phaseName: String,
                               state: inout SchedulerState, now: Date) -> Bool {
        let stageFloor = prefs.diskMinimumFreeGBStage
        let applyFloor = prefs.diskMinimumFreeGBApply
        guard let floor = DiskSpace.floor(for: phase, stageFloorGB: stageFloor, applyFloorGB: applyFloor),
              var disk = DiskSpace.current(), disk.isBelow(floorGB: floor.gigabytes) else { return false }

        disk = reclaimRollbackSpace(floorGB: floor.gigabytes, disk: disk)
        guard let reason = disk.blockReason(for: phase, stageFloorGB: stageFloor, applyFloorGB: applyFloor)
        else { return false }
        Logger.log("💾 \(phaseName) skipped — \(reason). Will retry next cycle.")

        let waiting = phase == .stage ? !unstagedPendingLabels().isEmpty : !stagedLabels().isEmpty
        if waiting { notifyLowDisk(disk, state: &state, now: now) }
        return true
    }

    /// Deletes kept rollback installers that can be downloaded again, largest first,
    /// until `floorGB` is met or none are left. Returns the space available afterwards.
    private func reclaimRollbackSpace(floorGB: Int, disk: DiskSpace) -> DiskSpace {
        let result = RollbackStore.reclaimSpace(
            disk: disk, sparing: Set(prefs.rollbackHoldConfigured),
            latestVersion: { label in
                let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
                guard let data = try? Data(contentsOf: url),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { return nil }
                return plist["appNewVersion"] as? String
            },
            while: { $0.isBelow(floorGB: floorGB) })
        for r in result.reclaimed {
            let e = r.eviction
            if let error = r.error {
                Logger.log("⚠️ Low disk space — could not delete the kept \(e.label) v\(e.version) installer: \(error.localizedDescription)")
            } else {
                let size = ByteCountFormatter.string(fromByteCount: e.bytes, countStyle: .file)
                Logger.log("💾 Low disk space — deleted the kept \(e.label) v\(e.version) rollback installer (\(size)); it can be downloaded again.")
            }
        }
        return result.disk
    }

    /// Labels patcher held back on their own for disk space that are still waiting and
    /// still too big for the space available, including RollbackHold rollbacks.
    private func diskHeldWaiting(disk: DiskSpace) -> [String] {
        let held = DiskHeldItems.load()
        guard !held.isEmpty else { return [] }
        let downloads = held.stillHeldForStage(disk: disk, applyFloorGB: prefs.diskMinimumFreeGBApply)
            .filter(unstagedPendingLabels().contains)
        let installs = held.stillHeldForApply(disk: disk).filter(stagedLabels().contains)
        let rollbacks = held.stillHeldForRollback(disk: disk).filter(Set(prefs.rollbackHoldConfigured).contains)
        return Array(Set(downloads + installs + rollbacks)).sorted()
    }

    /// The app's name from its discovered plist, or the label.
    private func displayName(for label: String) -> String {
        let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["name"] as? String, !name.isEmpty else { return label }
        return name
    }

    /// Tells the user low disk space is holding updates back, at most once every
    /// DiskLowSpaceNotifyIntervalDays, when DiskLowSpaceNotifyUser allows it.
    /// `apps` names the updates held back on their own; empty when a floor holds back
    /// everything.
    private func notifyLowDisk(_ disk: DiskSpace, apps: [String] = [], state: inout SchedulerState, now: Date) {
        guard prefs.diskLowSpaceNotifyUser else { return }
        let interval = TimeInterval(prefs.diskLowSpaceNotifyIntervalDays) * 86_400
        if let last = state.lowDiskNotifiedDate, now.timeIntervalSince(last) < interval { return }
        UserNotificationQueue.enqueue(PatcherNotificationEvent(
            kind:      .lowDiskSpace,
            title:     .lowDiskSpaceTitle,
            body:      apps.isEmpty ? .lowDiskSpaceBody(availableBytes: disk.availableBytes)
                                    : .lowDiskSpaceAppsBody(apps: apps, availableBytes: disk.availableBytes),
            threadID:  Self.lowDiskNotificationID,
            replaceID: Self.lowDiskNotificationID,
            lifetime:  interval
        ))
        state.lowDiskNotifiedDate = now
        Logger.log("💾 Notified the user that low disk space is holding updates back (\(disk.summary)).")
    }


    // MARK: - Initial deployment delay

    private func initialDeploymentDelayElapsed() -> Bool {
        var state = SchedulerState.load()
        let now   = Date()

        // First launch is recorded even when the delay is disabled, so enabling
        // InitialScanDelayEnabled later doesn't stall devices that are already running.
        if state.firstLaunchDate == nil {
            state.firstLaunchDate = now
            guard prefs.initialScanDelayEnabled else {
                state.save()
                return true
            }
            let maxDelay = max(0, prefs.initialScanDelayMaxSeconds)
            state.initialScanDelaySeconds = maxDelay > 0 ? Int.random(in: 0...maxDelay) : 0
            state.save()
            let hours = String(format: "%.1f", Double(state.initialScanDelaySeconds!) / 3600.0)
            Logger.log("ℹ️ First launch — initial scan delay set to \(state.initialScanDelaySeconds!)s (\(hours)h).")
            return false
        }

        guard prefs.initialScanDelayEnabled,
              state.initialScanDelayEndedByUserDate == nil,
              let firstLaunch  = state.firstLaunchDate,
              let delaySeconds = state.initialScanDelaySeconds else {
            return true
        }

        let remaining = TimeInterval(delaySeconds) - now.timeIntervalSince(firstLaunch)
        if remaining > 0 {
            let h = Int(remaining) / 3600
            let m = (Int(remaining) % 3600) / 60
            Logger.log(String(format: "ℹ️ Initial scan delay: %dh %02dm remaining — exiting.", h, m))
            return false
        }

        return true
    }


    // MARK: - Per-subcommand due checks

    /// What a scan has to cover.
    enum ScanKind: Equatable {
        /// Every label: the scan interval elapsed or no scan has run.
        case full
        /// Labels were updated since the last scan: only the added or changed ones
        /// (`patcher scan --changed-labels`, which scans every label when it can't tell).
        case changedLabels
    }

    func shouldRunScan(state: SchedulerState, now: Date) -> Bool {
        scanKind(state: state, now: now) != nil
    }

    func scanKind(state: SchedulerState, now: Date) -> ScanKind? {
        guard let lastScan = state.lastScanDate else {
            Logger.log("ℹ️ Scan: never run — scheduling now.")
            return .full
        }

        let intervalDays = prefs.scanIntervalDays
        let daysSince = Calendar.current.dateComponents([.day], from: lastScan, to: now).day ?? 0

        if daysSince >= intervalDays {
            Logger.log("ℹ️ Scan: due (\(daysSince)d since last, interval \(intervalDays)d).")
            return .full
        }

        if prefs.scanOnLabelUpdate {
            let current = loadEffectiveLabelsVersion()
            let atLastScan = state.installomatorVersionAtLastScan ?? ""
            if !current.isEmpty && current != atLastScan {
                Logger.log("ℹ️ Scan: labels updated (\(atLastScan.isEmpty ? "none" : atLastScan) → \(current)) — scanning changed labels.")
                return .changedLabels
            }
        }

        Logger.log("ℹ️ Scan: not due (\(daysSince)/\(intervalDays)d since last scan).")
        return nil
    }

    func shouldRetryGitHubDeferred(now: Date) -> Bool {
        let deferral = GitHubRateLimit.loadDeferral()
        guard !deferral.labels.isEmpty else { return false }
        guard GitHubRateLimit.retryDue(now: now) else {
            let until = deferral.until.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "unknown"
            Logger.log("ℹ️ GitHub rate-limit retry: \(deferral.labels.count) label(s) deferred until \(until).")
            return false
        }
        Logger.log("ℹ️ GitHub rate-limit retry: due for \(deferral.labels.count) deferred label(s).")
        return true
    }

    func shouldRunLightScan(state: SchedulerState, now: Date) -> Bool {
        // Light scan requires at least one full scan to have run first.
        // This covers the initial deployment delay case — if scan hasn't run yet,
        // neither has the scanned folder been populated, so light scan has nothing to do.
        guard state.lastScanDate != nil else {
            Logger.log("ℹ️ Light scan: full scan has never run — skipping until first scan completes.")
            return false
        }
        guard countLightScanLabels() > 0 else {
            Logger.log("ℹ️ Light scan: no uninstalled labels in Scanned folder — skipping.")
            return false
        }
        guard let lastLightScan = state.lastLightScanDate else {
            Logger.log("ℹ️ Light scan: never run — scheduling now.")
            return true
        }
        let intervalHours = prefs.lightScanIntervalHours
        let hoursSince = Int(now.timeIntervalSince(lastLightScan) / 3600)
        if hoursSince >= intervalHours {
            Logger.log("ℹ️ Light scan: due (\(hoursSince)h since last, interval \(intervalHours)h).")
            return true
        }
        Logger.log("ℹ️ Light scan: not due (\(hoursSince)/\(intervalHours)h since last).")
        return false
    }

    /// Returns the number of scanned plists (uninstalled labels eligible for light scan).
    func countLightScanLabels() -> Int {
        (try? FileManager.default.contentsOfDirectory(
            at: AppConstants.patcherScannedFolderURL, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "plist" }.count) ?? 0
    }

    func shouldRunCheck(state: SchedulerState, now: Date) -> Bool {
        guard let lastCheck = state.lastCheckDate else {
            Logger.log("ℹ️ Check: never run — scheduling now.")
            return true
        }
        let intervalHours = prefs.checkIntervalHours
        let hoursSince = Int(now.timeIntervalSince(lastCheck) / 3600)
        if hoursSince >= intervalHours {
            Logger.log("ℹ️ Check: due (\(hoursSince)h since last, interval \(intervalHours)h).")
            return true
        }
        Logger.log("ℹ️ Check: not due (\(hoursSince)/\(intervalHours)h since last check).")
        return false
    }

    func shouldRunStage(state: SchedulerState, now: Date) -> Bool {
        guard let lastStage = state.lastStageDate else {
            Logger.log("ℹ️ Stage: never run — scheduling now.")
            return true
        }
        let intervalHours = prefs.stageIntervalHours
        let hoursSince = Int(now.timeIntervalSince(lastStage) / 3600)
        if hoursSince >= intervalHours {
            Logger.log("ℹ️ Stage: due (\(hoursSince)h since last, interval \(intervalHours)h).")
            return true
        }
        Logger.log("ℹ️ Stage: not due (\(hoursSince)/\(intervalHours)h since last stage).")
        return false
    }


    // MARK: - Metadata sync

    func shouldRunMetadataSync(state: SchedulerState, now: Date) -> Bool {
        guard prefs.metadataSyncEnabled else {
            Logger.log("ℹ️ MetadataSync: disabled by preference.")
            return false
        }
        if !FileManager.default.fileExists(atPath: AppConstants.installomatorMetadataFolderURL.path) {
            Logger.log("ℹ️ MetadataSync: no local cache found — checking now.")
            return true
        }
        guard let lastCheck = state.lastMetaSyncDate else {
            Logger.log("ℹ️ MetadataSync: never checked — checking now.")
            return true
        }
        let daysSince = Calendar.current.dateComponents([.day], from: lastCheck, to: now).day ?? 0
        let interval  = prefs.metadataSyncIntervalDays
        if daysSince >= interval {
            Logger.log("ℹ️ MetadataSync: due (\(daysSince)d since last check, interval \(interval)d).")
            return true
        }
        Logger.log("ℹ️ MetadataSync: not due (\(daysSince)/\(interval)d since last check).")
        return false
    }

    /// Checks the metadata repo's HEAD SHA against the stored value and downloads the
    /// full tarball only when a new commit is detected — or when there is no local copy
    /// at all, which doesn't depend on the SHA lookup (api.github.com) succeeding.
    private func syncMetadata(state: inout SchedulerState, now: Date, triggeredBy: String = "scheduled") {
        let cacheMissing = !FileManager.default.fileExists(atPath: AppConstants.installomatorMetadataFolderURL.path)
        let latestSHA    = fetchMetadataSHA(prefs: prefs)

        if cacheMissing || (latestSHA != nil && latestSHA != state.lastMetadataSHA) {
            if cacheMissing {
                Logger.log("ℹ️ MetadataSync: no local copy — syncing.")
            } else if let latestSHA {
                Logger.log("ℹ️ MetadataSync: new commit …\(String(latestSHA.suffix(8))) — syncing.")
            }
            writeActivePhase("metadata", triggeredBy: triggeredBy)
            runSubcommand("metadata")
            clearActivePhase()
            if let latestSHA { state.lastMetadataSHA = latestSHA }
        } else if let latestSHA {
            Logger.log("ℹ️ MetadataSync: already up to date (…\(String(latestSHA.suffix(8)))).")
        } else {
            Logger.log("⚠️ MetadataSync: could not fetch latest SHA — will retry at next interval.")
        }
        state.lastMetaSyncDate = now
    }

    /// Hits the GitHub git refs API to retrieve the current HEAD SHA for the
    /// configured metadata branch. Returns nil if the request fails.
    private func fetchMetadataSHA(prefs: Preferences) -> String? {
        let account = prefs.installomatorGitHubMetadataAccount
        let repo    = prefs.installomatorGitHubMetadataRepo
        let branch  = prefs.installomatorGitHubMetadataBranch
        let urlStr  = "https://api.github.com/repos/\(account)/\(repo)/git/ref/heads/\(branch)"
        guard let url = URL(string: urlStr) else { return nil }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("patcher/\(AppConstants.patcherVersion)", forHTTPHeaderField: "User-Agent")

        var sha: String?
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                Logger.log("⚠️ MetadataSync: SHA lookup failed — \(error.localizedDescription)")
                return
            }
            if let failure = gitHubFailureDescription(response: response, data: data) {
                Logger.log("⚠️ MetadataSync: SHA lookup failed — \(failure)")
                return
            }
            guard let data,
                  let json   = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let object = json["object"] as? [String: Any],
                  let s      = object["sha"] as? String
            else { return }
            sha = s
        }.resume()
        semaphore.wait()
        return sha
    }

    // MARK: - Apply schedule

    /// Returns an ApplySchedule when apply should run this cycle, nil otherwise.
    /// The monthly cadence gates apply to a specific day/time window; deadline mode
    /// runs apply once per applyIntervalHours once pending updates are known.
    // MARK: - Webhook report schedule

    /// Returns true when the accumulated webhook report should be sent.
    /// "immediate" is handled inline after each apply run and never reaches this function.
    func isWebhookReportDue(state: SchedulerState, now: Date = Date()) -> Bool {
        let cal  = Calendar.current
        let hour = cal.component(.hour, from: now)

        switch prefs.webhookSchedule.lowercased() {

        case "daily":
            guard hour >= prefs.webhookScheduleHour else { return false }
            guard let last = state.lastWebhookReportDate else { return true }
            return !cal.isDateInToday(last)

        case "weekly":
            // weekday component: 1=Sun … 7=Sat; preference is 0=Sun … 6=Sat
            let todayWeekday = cal.component(.weekday, from: now) - 1
            guard todayWeekday == prefs.webhookScheduleWeekday,
                  hour >= prefs.webhookScheduleHour else { return false }
            guard let last = state.lastWebhookReportDate else { return true }
            let days = cal.dateComponents([.day], from: last, to: now).day ?? 0
            return days >= 7

        case "monthly":
            guard hour >= prefs.webhookScheduleHour else { return false }
            let lastDayOfMonth = cal.range(of: .day, in: .month, for: now)?.count ?? 31
            let targetDay = min(prefs.webhookScheduleMonthDay, lastDayOfMonth)
            guard cal.component(.day, from: now) == targetDay else { return false }
            guard let last = state.lastWebhookReportDate else { return true }
            let days = cal.dateComponents([.day], from: last, to: now).day ?? 0
            return days >= 28

        case "patchday":
            // Send once per apply run: fires on the next scheduler cycle after apply completes
            // (or later if the scheduler is not running frequently).
            guard let lastApply = state.lastApplyDate else { return false }
            guard let lastReport = state.lastWebhookReportDate else { return true }
            return lastApply > lastReport

        default:
            return false  // "immediate" and unrecognised values: not handled here
        }
    }

    private func resolveApplySchedule(state: SchedulerState, now: Date) -> ApplySchedule? {
        if prefs.monthlyPatchingCadenceEnabled {
            return resolveMonthlyApplySchedule(state: state, now: now)
        } else {
            return resolveDeadlineApplySchedule(state: state, now: now)
        }
    }

    func resolveMonthlyApplySchedule(state: SchedulerState, now: Date) -> ApplySchedule? {
        let cal = Calendar.current
        guard let targetDate = monthlyTargetDate(for: now) else {
            Logger.log("⚠️ Apply: could not compute monthly target date.")
            return nil
        }

        let isPatchDay     = cal.isDate(now, inSameDayAs: targetDate)
        let isPastPatchDay = !isPatchDay && now > targetDate

        guard isPatchDay || isPastPatchDay else {
            Logger.log("ℹ️ Apply: monthly — patch day is \(formatted(targetDate)).")
            return nil
        }

        if isPatchDay {
            // On the patch day: respect the configured time window.
            guard isWithinPatchingWindow(now: now) else {
                Logger.log("ℹ️ Apply: monthly — today is patch day but outside time window.")
                return nil
            }
            // Don't re-trigger on every 10-minute wake if apply already ran today.
            // Exception: if the user deferred on patch day and the timer has now expired,
            // prompt again even though apply already ran today.
            if let lastApply = state.lastApplyDate, cal.isDate(lastApply, inSameDayAs: now) {
                let deferral = DeferralState.load()
                // Only bypass if the expiry is after the last apply — an expiry that predates
                // the last run was already consumed by it and should not trigger another prompt.
                let deferralExpired = deferral.deferralEnded(after: lastApply, now: now)
                if deferralExpired {
                    Logger.log("ℹ️ Apply: monthly — deferral expired on patch day, prompting again.")
                } else {
                    Logger.log("ℹ️ Apply: monthly — already applied today.")
                    return nil
                }
            }
        } else {
            // After the patch day: updates remain pending (e.g. deferred or blocked).
            // Retry every applyIntervalHours rather than every 10-minute wake.
            // Exception: if a deferral timer has just expired, prompt immediately
            // regardless of the interval — the user is waiting for the next prompt.
            if let lastApply = state.lastApplyDate {
                let hoursSince    = Int(now.timeIntervalSince(lastApply) / 3600)
                let intervalHours = prefs.applyIntervalHours
                if hoursSince < intervalHours {
                    let deferral = DeferralState.load()
                    let deferralExpired = deferral.deferralEnded(after: lastApply, now: now)
                    if deferralExpired {
                        Logger.log("ℹ️ Apply: monthly — deferral expired, bypassing \(intervalHours)h interval.")
                    } else {
                        Logger.log("ℹ️ Apply: monthly — not due (\(hoursSince)/\(intervalHours)h since last apply).")
                        return nil
                    }
                }
            }
        }

        return ApplySchedule(
            focusDeadlineReached: isFocusDeadlineReached(state: state, now: now),
            hardDeadlineReached:  isHardDeadlineReached(state: state, now: now)
        )
    }

    func resolveDeadlineApplySchedule(state: SchedulerState, now: Date) -> ApplySchedule? {
        guard let referenceDate = state.firstPendingDate else {
            Logger.log("ℹ️ Apply: no pending updates recorded — skipping.")
            return nil
        }

        // Respect applyIntervalHours — don't apply every 10-minute wake.
        // Exception: if a deferral timer has just expired, prompt immediately.
        if let lastApply = state.lastApplyDate {
            let hoursSince = Int(now.timeIntervalSince(lastApply) / 3600)
            let intervalHours = prefs.applyIntervalHours
            if hoursSince < intervalHours {
                let deferral = DeferralState.load()
                // Only bypass if the expiry is after the last apply — an expiry that predates
                // the last run was already consumed by it and should not trigger another prompt.
                let deferralExpired = deferral.deferralEnded(after: lastApply, now: now)
                if deferralExpired {
                    Logger.log("ℹ️ Apply: deferral expired, bypassing \(intervalHours)h interval.")
                } else {
                    Logger.log("ℹ️ Apply: not due (\(hoursSince)/\(intervalHours)h since last apply).")
                    return nil
                }
            }
        }

        let daysPending = Calendar.current.dateComponents([.day], from: referenceDate, to: now).day ?? 0
        Logger.log("ℹ️ Apply: deadline mode — \(daysPending) day(s) pending (focus \(prefs.deadlineDaysFocus)d, hard \(prefs.deadlineDaysHard)d).")
        return ApplySchedule(
            focusDeadlineReached: prefs.deadlineDaysFocus > 0 && daysPending >= prefs.deadlineDaysFocus,
            hardDeadlineReached:  prefs.deadlineDaysHard  > 0 && daysPending >= prefs.deadlineDaysHard
        )
    }

    func isFocusDeadlineReached(state: SchedulerState, now: Date) -> Bool {
        PatchSchedule(prefs: prefs).isFocusDeadlineReached(firstPendingDate: state.firstPendingDate, now: now)
    }

    func isHardDeadlineReached(state: SchedulerState, now: Date) -> Bool {
        PatchSchedule(prefs: prefs).isHardDeadlineReached(firstPendingDate: state.firstPendingDate, now: now)
    }


    // MARK: - Helpers

    /// Returns true when the device has working internet access and is not behind
    /// a captive portal.
    ///
    /// The primary probe is plain HTTP to http://captive.apple.com/hotspot-detect.html,
    /// the same check macOS itself uses.  Captive portals intercept plain HTTP, so
    /// behind one the probe gets the portal's redirect or login page back right away
    /// and the portal is reported as such.  Over HTTPS a portal can't present a valid
    /// certificate, so the request just fails or hangs until it times out.  Probing
    /// HTTP only decides whether to try the network; the downloads themselves stay
    /// HTTPS and verified.
    ///
    /// If the primary probe gets a network error or an unexpected HTTP status (no
    /// route, DNS failure, timeout, outbound port 80 blocked), a second probe of
    /// https://www.apple.com/library/test/success.html tells a blocked or unresolvable
    /// captive.apple.com apart from no connectivity.  The fallback is skipped when a
    /// portal is detected, since it would only hang behind the portal.
    private func isInternetAvailable() -> Bool {
        let primary = probeConnectivity("http://captive.apple.com/hotspot-detect.html")
        let primaryFailure: String
        switch primary {
        case .success:
            Logger.log("ℹ️ Connectivity: internet available.")
            return true
        case .captivePortal(let detail):
            Logger.log("⚠️ Connectivity: captive portal detected (\(detail)) — treating as no internet.")
            return false
        case .failure(let detail):
            primaryFailure = detail
        }

        switch probeConnectivity("https://www.apple.com/library/test/success.html") {
        case .success:
            Logger.log("⚠️ Connectivity: captive.apple.com check failed (\(primaryFailure)) but "
                       + "www.apple.com responded — internet available; captive.apple.com may be "
                       + "blocked or failing to resolve on this network.")
            return true
        case .captivePortal(let detail), .failure(let detail):
            Logger.log("ℹ️ Connectivity: check failed (no route or captive portal) — "
                       + "captive.apple.com: \(primaryFailure); www.apple.com: \(detail).")
            return false
        }
    }

    /// Outcome of one connectivity probe.
    private enum ProbeResult {
        /// HTTP 200 with a body containing "Success".
        case success
        /// A redirect, or a 200 with some other page: something on the network
        /// answered in the server's place.
        case captivePortal(String)
        /// A network error, or no usable response.
        case failure(String)
    }

    /// Refuses redirects so a portal's 30x comes back as the response itself rather
    /// than being followed, possibly to an HTTPS login page that would then fail on
    /// its certificate and look like a plain network error.
    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Makes a synchronous GET to `urlString` and classifies the answer.
    private func probeConnectivity(_ urlString: String) -> ProbeResult {
        guard let url = URL(string: urlString) else { return .failure("invalid URL") }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let session = URLSession(configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var result: ProbeResult = .failure("no response")
        let semaphore = DispatchSemaphore(value: 0)

        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                result = .failure(error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else { return }
            switch http.statusCode {
            case 200:
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                result = body.contains("Success") ? .success : .captivePortal("unexpected page returned")
            case 300..<400:
                let target = http.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0)?.host } ?? "unknown host"
                result = .captivePortal("HTTP \(http.statusCode) redirect to \(target)")
            default:
                result = .failure("HTTP \(http.statusCode)")
            }
        }.resume()

        semaphore.wait()
        return result
    }

    @discardableResult
    private func runSubcommand(_ subcommand: String, args: [String] = []) -> Bool {
        runSubcommandStatus(subcommand, args: args) == 0
    }

    /// Runs a patcher subcommand and returns its exit status (-1 if it couldn't be launched).
    /// `okStatuses` are nonzero exits that mean an expected outcome, not a failure — logged
    /// without the ❌ so they don't read as errors.
    /// `quiet` logs start and success only when verbose logging is on (for subcommands
    /// that run every cycle); failures are always logged.
    private func runSubcommandStatus(_ subcommand: String, args: [String] = [], okStatuses: Set<Int32> = [],
                                     quiet: Bool = false) -> Int32 {
        let fullArgs = ([subcommand] + args).joined(separator: " ")
        let note: (String) -> Void = quiet ? { Logger.verbose($0) } : { Logger.log($0) }
        note("▶️ Running: patcher \(fullArgs)")
        let process = Process()
        process.executableURL = AppConstants.patcherBinaryURL
        process.arguments = [subcommand] + args
        do {
            try process.run()
            activeChildProcess = process      // expose to SIGTERM handler
            process.waitUntilExit()
            activeChildProcess = nil
            let status = process.terminationStatus
            if status == 0 {
                note("✅ patcher \(fullArgs) completed")
            } else if okStatuses.contains(status) {
                note("✅ patcher \(fullArgs) completed (exit \(status))")
            } else {
                Logger.log("❌ patcher \(fullArgs) exited \(status)")
            }
            return status
        } catch {
            activeChildProcess = nil
            Logger.log("❌ Failed to launch patcher \(fullArgs): \(error)")
            return -1
        }
    }

    private func loadEffectiveLabelsVersion() -> String {
        let installomator: String
        if prefs.installomatorLabelsDisable {
            installomator = ""
        } else {
            installomator = (try? String(contentsOf: AppConstants.installomatorVersionFileURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let managed = (try? String(contentsOf: AppConstants.managedLabelsVersionFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (installomator.isEmpty, managed.isEmpty) {
        case (false, false): return "\(installomator)+managed:\(managed)"
        case (false, true):  return installomator
        case (true,  false): return "managed:\(managed)"
        case (true,  true):  return ""
        }
    }

    func monthlyTargetDate(for date: Date) -> Date? {
        PatchSchedule(prefs: prefs).monthlyTargetDate(for: date)
    }

    func isWithinPatchingWindow(now: Date) -> Bool {
        PatchSchedule(prefs: prefs).isWithinPatchingWindow(now: now)
    }

    private func formatted(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }

    /// Returns true if any label cache directory contains a staged install file
    /// (i.e. any file other than metadata.json and history.json).
    // MARK: - User LaunchAgent management

    /// Reconciles the `ShowMenuBarApp` preference against the PatcherMenu LaunchAgent.
    /// Called once per scheduler wake — is a no-op in the common case where state already matches.
    private func manageMenuBarApp() {
        let binaryURL = AppConstants.patcherMenuAppURL.appendingPathComponent("Contents/MacOS/PatcherMenu")
        reconcileLaunchAgent(
            name:     "PatcherMenu",
            enabled:  prefs.showMenuBarApp,
            plistURL: AppConstants.patcherMenuLaunchAgentURL,
            binaryURL: binaryURL,
            plist: [
                "Label":            AppConstants.patcherMenuLaunchAgentLabel,
                "ProgramArguments": [binaryURL.path],
                "RunAtLoad":        true,
                "KeepAlive":        true
            ]
        )
    }

    /// Reconciles the PatcherNotifier LaunchAgent against the preferences that use it:
    /// the windows (SwiftDialogEnabled, ShowScanCheckProgressDialog) and notifications
    /// (QuietApplyNotifications, ApplyDialogSize = notifications).
    /// The agent is launched on demand by launchd whenever the notification queue folder
    /// changes (WatchPaths), and at login to deliver anything queued while logged out.
    private func manageNotifierApp() {
        let binaryURL = AppConstants.patcherNotifierAppURL.appendingPathComponent("Contents/MacOS/PatcherNotifier")
        let enabled   = prefs.dialogsEnabled
                     || prefs.showScanCheckProgressDialog
                     || (prefs.quietApplyEnabled && prefs.quietApplyNotifications)
                     || prefs.applyNotificationsEnabled
                     || (!prefs.removalLabels.isEmpty && prefs.removalMode == .remove && prefs.removalNotifyUser)
        if enabled {
            try? FileManager.default.createDirectory(
                at: AppConstants.patcherNotificationQueueFolderURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        }
        reconcileLaunchAgent(
            name:     "PatcherNotifier",
            enabled:  enabled,
            plistURL: AppConstants.patcherNotifierLaunchAgentURL,
            binaryURL: binaryURL,
            plist: [
                "Label":                  AppConstants.patcherNotifierLaunchAgentLabel,
                "ProgramArguments":       [binaryURL.path],
                "RunAtLoad":              true,
                "WatchPaths":             [AppConstants.patcherNotificationQueueFolderURL.path],
                "LimitLoadToSessionType": "Aqua",
                "ProcessType":            "Interactive"
            ]
        )
        UserNotificationQueue.pruneExpired()
        DialogSessionStore.pruneExpired()
    }

    /// Installs, updates, or removes a per-user LaunchAgent in /Library/LaunchAgents and
    /// bootstraps/boots it out in every logged-in GUI session — the console user and any
    /// users switched out via fast user switching. The plist is rewritten (and the agent
    /// reloaded) only when its contents differ from what is on disk. Users who log in later
    /// get the agent from launchd at login.
    private func reconcileLaunchAgent(name: String, enabled: Bool, plistURL: URL, binaryURL: URL, plist: [String: Any]) {
        let plistExists = FileManager.default.fileExists(atPath: plistURL.path)

        if enabled {
            let current = NSDictionary(contentsOf: plistURL)
            if let current, current.isEqual(to: plist) {
                // The plist is current, but the agent may still be unloaded: a pkg whose
                // preinstall ran and whose postinstall didn't (failed install, failed
                // self-update) leaves agents booted out. Load it wherever it's missing.
                guard let label = plist["Label"] as? String else { return }
                for uid in guiSessionUIDs where runLaunchctl(["print", "gui/\(uid)/\(label)"]) != 0 {
                    let rc = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
                    Logger.log(rc == 0 || rc == 36
                        ? "✅ \(name) LaunchAgent was not loaded for uid \(uid) — reloaded."
                        : "⚠️ \(name) LaunchAgent was not loaded for uid \(uid); bootstrap exited \(rc).")
                }
                return
            }
            guard FileManager.default.fileExists(atPath: binaryURL.path) else {
                Logger.log("⚠️ \(name) binary not found at \(binaryURL.path) — skipping LaunchAgent install.")
                return
            }
            let uids = guiSessionUIDs
            if plistExists {
                // Contents changed — unload the old definition before loading the new one.
                for uid in uids { runLaunchctl(["bootout", "gui/\(uid)", plistURL.path]) }
            }
            guard writeLaunchAgent(plist, name: name, to: plistURL) else { return }
            guard !uids.isEmpty else {
                Logger.log("ℹ️ \(name): no user logged in — LaunchAgent written, will load at next login.")
                return
            }
            for uid in uids {
                let rc = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
                // exit 36 = already bootstrapped; treat as success
                Logger.log(rc == 0 || rc == 36
                    ? "✅ \(name) LaunchAgent bootstrapped for uid \(uid)."
                    : "⚠️ \(name) LaunchAgent bootstrap for uid \(uid) exited \(rc).")
            }
        } else {
            guard plistExists else { return }
            for uid in guiSessionUIDs {
                let rc = runLaunchctl(["bootout", "gui/\(uid)", plistURL.path])
                Logger.log(rc == 0
                    ? "✅ \(name) LaunchAgent unloaded for uid \(uid)."
                    : "⚠️ \(name) LaunchAgent bootout for uid \(uid) exited \(rc) — removing plist anyway.")
            }
            do {
                try FileManager.default.removeItem(at: plistURL)
                Logger.log("✅ \(name) LaunchAgent plist removed.")
            } catch {
                Logger.log("❌ Failed to remove \(name) LaunchAgent plist: \(error)")
            }
        }
    }

    /// Writes a LaunchAgent plist to the given URL (root:wheel 644).
    @discardableResult
    private func writeLaunchAgent(_ plist: [String: Any], name: String, to url: URL) -> Bool {
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            Logger.log("✅ \(name) LaunchAgent written to \(url.path)")
            return true
        } catch {
            Logger.log("❌ Failed to write \(name) LaunchAgent: \(error)")
            return false
        }
    }

    /// Runs launchctl with the given arguments. Returns the exit code.
    @discardableResult
    private func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments     = arguments
        process.standardOutput = Pipe()
        process.standardError  = Pipe()
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func hasStagedUpdates() -> Bool {
        StagedCache.labelDirectories().contains { StagedCache.stagedFile(in: $0) != nil }
    }

    /// Labels with a staged update waiting to install.
    private func stagedLabels() -> Set<String> {
        Set(StagedCache.labelDirectories()
            .filter { StagedCache.stagedFile(in: $0) != nil }
            .map(\.lastPathComponent))
    }

    /// Returns true when a discovered item needs updating and stage would download it,
    /// but it has no staged file waiting in Cache/ yet — i.e. apply would have to skip it today.
    /// Used to decide whether to run a catch-up stage pass ahead of, or immediately before, apply.
    /// Items too big to download in the space left (disk_held.json) don't count: staging
    /// again would only skip them, so they don't trigger a catch-up stage every cycle.
    private func hasUnstagedPendingUpdates() -> Bool {
        var unstaged = unstagedPendingLabels()
        if !unstaged.isEmpty, let disk = DiskSpace.current() {
            unstaged.subtract(DiskHeldItems.load()
                .stillHeldForStage(disk: disk, applyFloorGB: prefs.diskMinimumFreeGBApply))
        }
        return !unstaged.isEmpty
    }

    /// Discovered labels that need updating but have no staged file in Cache/ yet, minus
    /// those the stage phase would skip (stage-broken, apply-broken version, home-folder
    /// only, version-mismatch throttled). The same list PatcherMenu counts.
    private func unstagedPendingLabels() -> Set<String> {
        StageCandidates.labels(prefs: prefs, staged: stagedLabels())
    }


    // MARK: - On-demand phase (XPC-triggered)

    /// Runs a single phase immediately, bypassing cadence checks.
    /// Called from the XPC handler on the serial work queue.
    func runOnDemand(phase: String) {
        Logger.log("▶️ On-demand '\(phase)' triggered via XPC.")
        var state = SchedulerState.load()
        let now   = Date()
        var dirty = false

        let showProgress = Preferences().showScanCheckProgressDialog

        switch phase {
        case "scan":
            // Sync metadata first when due (always, on a fresh install) so the scan
            // has app icons — the scheduled cycle does the same before its scan.
            if shouldRunMetadataSync(state: state, now: now) {
                syncMetadata(state: &state, now: now, triggeredBy: "xpc")
            }
            writeActivePhase("scan", triggeredBy: "xpc")
            let scanStatus = runSubcommandStatus("scan", args: showProgress ? ["--user-initiated"] : [])
            clearActivePhase()
            if scanStatus == AppConstants.labelsUnavailableExitCode {
                Logger.log("⚠️ Scan: no labels available — not recording scan; scheduler will retry.")
            } else {
                state.lastScanDate  = now
                state.lastCheckDate = now
                state.installomatorVersionAtLastScan = loadEffectiveLabelsVersion()
            }
            // A user-initiated scan ends any pending initial deployment delay — the
            // user has asked for this device to start working. Applies even when the
            // scan had no labels, so the scheduler's own retry isn't held back.
            if prefs.initialScanDelayEnabled,
               state.initialScanDelayEndedByUserDate == nil,
               let firstLaunch  = state.firstLaunchDate,
               let delaySeconds = state.initialScanDelaySeconds,
               now.timeIntervalSince(firstLaunch) < TimeInterval(delaySeconds) {
                state.initialScanDelayEndedByUserDate = now
                Logger.log("ℹ️ Initial deployment delay ended early by user-initiated scan.")
            }
            dirty = true

        case "check":
            writeActivePhase("check", triggeredBy: "xpc")
            runSubcommand("check", args: showProgress ? ["--user-initiated"] : [])
            clearActivePhase()
            state.lastCheckDate = now
            dirty = true

        case "stage":
            writeActivePhase("stage", triggeredBy: "xpc")
            runSubcommand("stage", args: showProgress ? ["--user-initiated"] : [])
            clearActivePhase()
            state.lastStageDate = now
            if hasStagedUpdates() {
                if state.firstPendingDate == nil {
                    state.firstPendingDate = now
                    Logger.log("ℹ️ Pending updates detected — firstPendingDate set.")
                }
            } else {
                state.firstPendingDate = nil
            }
            dirty = true

        case "apply":
            // On-demand apply bypasses cadence and deadline checks — user explicitly requested it.
            // --user-initiated suppresses the deferral prompt so patching begins immediately.
            // Always runs the full interactive apply — no quiet pre-pass — so the user
            // immediately sees the dialog and knows something is happening.
            let daysPending = state.firstPendingDate.map {
                Calendar.current.dateComponents([.day], from: $0, to: now).day ?? 0
            } ?? 0
            let applyArgs = ["--user-initiated", "--days-pending", "\(daysPending)"]
            writeActivePhase("apply", triggeredBy: "xpc")
            runSubcommand("apply", args: applyArgs)
            clearActivePhase()
            state.lastApplyDate = now
            if !hasStagedUpdates() {
                state.firstPendingDate = nil
                Logger.log("ℹ️ All updates applied — firstPendingDate cleared.")
            }
            if Preferences().webhookSchedule.lowercased() == "immediate" {
                runSubcommand("sendReport")
                state.lastWebhookReportDate = now
            }
            dirty = true

        case "metadata":
            writeActivePhase("metadata", triggeredBy: "xpc")
            runSubcommand("metadata")
            clearActivePhase()
            // Fetch and record the current SHA so the next cadence check is accurate.
            if let sha = fetchMetadataSHA(prefs: prefs) {
                state.lastMetadataSHA = sha
            }
            state.lastMetaSyncDate = now
            dirty = true

        default:
            Logger.log("⚠️ runOnDemand: unrecognized phase '\(phase)'")
        }

        // Safety net: clear firstPendingDate if no staged updates remain after any
        // on-demand phase (e.g., check discarding a superseded staged update).
        if state.firstPendingDate != nil && !hasStagedUpdates() {
            state.firstPendingDate = nil
            Logger.log("ℹ️ No staged updates remain — firstPendingDate cleared.")
            dirty = true
        }

        if dirty { state.save() }
        runPostApplyCommandIfDue()
    }


    // MARK: - Active phase status file

    private func writeActivePhase(_ phase: String, label: String? = nil, triggeredBy: String = "scheduled") {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
        var dict: [String: Any] = [
            "phase": phase,
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "triggeredBy": triggeredBy
        ]
        if let label { dict["label"] = label }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted) else { return }
        try? FileManager.default.createDirectory(at: AppConstants.patcherConfigFolderURL,
                                                  withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Runs a targeted label scan triggered by the Applications folder watcher.
    /// Calls `patcher lightScan --label <label>` to get fresh version info for a
    /// single label without running the full light scan.
    /// Does NOT update lastLightScanDate — watcher triggers are independent of the
    /// scheduled light scan cadence.
    func runWatcherTriggeredScan(_ label: String) {
        Logger.log("▶️ AppWatcher: scanning '\(label)'…")
        runSubcommand("lightScan", args: ["--label", label])
    }

    /// Installs a single label via `patcher ensure <label>`.
    func ensureLabel(_ label: String) {
        // Low space would only stop it: not started, and not a failed self-service install
        // (no history event, no webhook).
        if diskBlocksOnDemand(label) {
            Logger.log("💾 Self-service install of '\(label)' not started — \(DiskSpace.current()?.summary ?? "low disk space"). Free up space to install it.")
            InstallQueue.recordOutcome(label: label, succeeded: false, lowDiskSpace: true)
            return
        }
        Logger.log("ℹ️ Self-service install: starting 'patcher ensure \(label)'")
        let started = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        // Record intent before running so the event is captured even if patcher exits non-zero.
        recordSelfServiceInstall(label: label, date: Date())
        writeActivePhase("install", label: label, triggeredBy: "xpc")
        runSubcommand("ensure", args: [label])
        // If apply failed the staged file and metadata.json stagedTimestamp remain.
        // Clean them up so patcher doesn't treat this as a pending update on the next cycle.
        let succeeded = !cleanupFailedSelfServiceStage(label) && selfServiceInstallFound(label)
        // Stopped for space partway (a download or install too big for the space left,
        // or the apply floor): reported as such, not as a failed install.
        let heldForSpace = !succeeded && stoppedForDiskSpace(label, since: started)
        // Outcome first, then clear the phase, so the Activity pane never shows the
        // install in neither place.
        InstallQueue.recordOutcome(label: label, succeeded: succeeded, lowDiskSpace: heldForSpace)
        clearActivePhase()
        if heldForSpace {
            Logger.log("💾 Self-service install of '\(label)' stopped — not enough storage. Free up space to install it.")
            runPostApplyCommandIfDue()
            return
        }
        sendSelfServiceWebhook(label: label, prefs: prefs)
        runPostApplyCommandIfDue()
        if succeeded {
            Logger.log("✅ Self-service install complete for label '\(label)'")
        } else {
            Logger.log("⚠️ Self-service install for label '\(label)' finished without an installed app.")
        }
    }

    /// Updates one pending app now, for PatcherMenu's per-item install button:
    /// `patcher ensure <label> --user-initiated` reuses a staged installer (or downloads
    /// one), then applies it with the usual window and a quit prompt for an open app.
    /// Unlike `ensureLabel` it is an ordinary update: no self-service history event or
    /// webhook, and a failed install keeps its staged installer for the next apply.
    func updateLabelNow(_ label: String) {
        if diskBlocksOnDemand(label) {
            Logger.log("💾 Update now for '\(label)' not started — \(DiskSpace.current()?.summary ?? "low disk space"). Free up space to install it.")
            InstallQueue.recordOutcome(label: label, succeeded: false, lowDiskSpace: true)
            return
        }
        Logger.log("ℹ️ Update now: starting 'patcher ensure \(label) --user-initiated'")
        // History dates are stored to the second; round down so this run's events count.
        let started = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        // "update", not "install": Available Software adds the app to the Dock when an
        // "install" phase ends, which is only right for a catalog install.
        writeActivePhase("update", label: label, triggeredBy: "xpc")
        runSubcommand("ensure", args: [label, "--user-initiated"])

        let events = (LabelHistory.load(label: label)?.events ?? []).filter { $0.date >= started }
        let applied = events.contains { $0.type == LabelHistoryEvent.EventType.applied }
        let skippedTypes: Set<String> = [
            LabelHistoryEvent.EventType.blockingProcessSkipped,
            LabelHistoryEvent.EventType.blockingProcessScreenLocked,
            LabelHistoryEvent.EventType.blockingProcessOtherUser,
        ]
        let skipped = !applied && events.contains { skippedTypes.contains($0.type) }
        let heldForSpace = !applied && !skipped && stoppedForDiskSpace(label, since: started)
        InstallQueue.recordOutcome(label: label, succeeded: applied, skipped: skipped, lowDiskSpace: heldForSpace)
        clearActivePhase()

        var state = SchedulerState.load()
        var dirty = false
        if state.firstPendingDate != nil && !hasStagedUpdates() {
            state.firstPendingDate = nil
            Logger.log("ℹ️ No staged updates remain — firstPendingDate cleared.")
            dirty = true
        }
        if applied, Preferences().webhookSchedule.lowercased() == "immediate" {
            runSubcommand("sendReport")
            state.lastWebhookReportDate = Date()
            dirty = true
        }
        if dirty { state.save() }
        runPostApplyCommandIfDue()

        if applied {
            Logger.log("✅ Update now complete for label '\(label)'")
        } else if skipped {
            Logger.log("⏭️ Update now for label '\(label)' skipped — the app was open.")
        } else if heldForSpace {
            Logger.log("💾 Update now for label '\(label)' stopped — not enough storage.")
        } else {
            Logger.log("⚠️ Update now for label '\(label)' finished without installing.")
        }
    }

    /// True when low space would only stop installing `label` now: the same check that
    /// disables the buttons in PatcherMenu and Available Software.
    private func diskBlocksOnDemand(_ label: String) -> Bool {
        DiskOnDemand.blocksUpdate(label: label, staged: stagedLabels().contains(label),
                                  disk: DiskSpace.current(), held: DiskHeldItems.load(),
                                  stageFloorGB: prefs.diskMinimumFreeGBStage,
                                  applyFloorGB: prefs.diskMinimumFreeGBApply)
    }

    /// True when a `patcher ensure` run that began at `start` was stopped for space: it
    /// held the label back as too big (disk_held.json), or space is now below a floor
    /// that stops downloads or installs.
    private func stoppedForDiskSpace(_ label: String, since start: Date) -> Bool {
        let held = DiskHeldItems.load()
        if let item = held.stage[label] ?? held.apply[label], item.date >= start { return true }
        guard let disk = DiskSpace.current() else { return false }
        return disk.isBelow(floorGB: prefs.diskMinimumFreeGBApply)
            || (!stagedLabels().contains(label) && disk.isBelow(floorGB: prefs.diskMinimumFreeGBStage))
    }

    /// Whether `patcher ensure` left the label installed. The apply phase records an
    /// `applied` history event only on success, so one after the `selfServiceInstall`
    /// event `ensureLabel` wrote before running means this install worked. Failing that,
    /// a Discovered plist showing the label installed and up to date counts: ensure
    /// applies nothing when the current version is already there.
    ///
    /// (Not `foundInstalls`: pkg labels that install no app bundle, such as golang or
    /// escrowbuddy, never get one.)
    private func selfServiceInstallFound(_ label: String) -> Bool {
        if let events = LabelHistory.load(label: label)?.events,
           let start = events.lastIndex(where: { $0.type == LabelHistoryEvent.EventType.selfServiceInstall }),
           events[(start + 1)...].contains(where: { $0.type == LabelHistoryEvent.EventType.applied }) {
            return true
        }
        let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        let installed = (dict["installedVersion"] as? String).map { !$0.isEmpty } ?? false
        return installed && dict["updateStatus"] as? String == "upToDate"
    }

    /// Returns true if the install failed and its staged files were cleaned up.
    @discardableResult
    private func cleanupFailedSelfServiceStage(_ label: String) -> Bool {
        let labelCacheURL = StagedCache.labelDirectory(for: label)
        let fm = FileManager.default

        // If metadata.json no longer has stagedTimestamp, apply succeeded — nothing to do.
        let metaURL = labelCacheURL.appendingPathComponent(StagedCache.metadataFileName)
        guard let data = try? Data(contentsOf: metaURL),
              var meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              meta["stagedTimestamp"] != nil
        else { return false }

        Logger.log("⚠️ Self-service install for '\(label)' failed — cleaning up staged files.")

        // Delete staged files (anything that isn't metadata.json or history.json).
        for file in StagedCache.stagedFiles(in: labelCacheURL) {
            do {
                try fm.removeItem(at: file)
                Logger.log("🗑️ Removed staged file: \(file.lastPathComponent)")
            } catch {
                Logger.log("❌ Failed to remove staged file \(file.lastPathComponent): \(error)")
            }
        }

        // Strip staged-file keys from metadata.json, matching what appendCacheInstallTimestamp does on success.
        meta.removeValue(forKey: "stagedTimestamp")
        meta.removeValue(forKey: "appNewVersion")
        meta.removeValue(forKey: "downloadURL")
        if let updated = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? updated.write(to: metaURL, options: .atomic)
        }

        // Remove the discovered plist so patcher doesn't see this as a pending update.
        // scanSingleLabel (called by patcher ensure) creates it; on failure it must be removed.
        let discoveredURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        if fm.fileExists(atPath: discoveredURL.path) {
            do {
                try fm.removeItem(at: discoveredURL)
                Logger.log("🗑️ Removed discovered plist for '\(label)' after failed self-service install.")
            } catch {
                Logger.log("❌ Failed to remove discovered plist for '\(label)': \(error)")
            }
        }
        return true
    }

    private func clearActivePhase() {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
        try? FileManager.default.removeItem(at: url)
    }
}
