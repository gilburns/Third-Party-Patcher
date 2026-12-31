//
//  PatcherMenuViewModel.swift
//  PatcherMenu
//
//  Created by Gil Burns on 4/22/26.
//

import AppKit
import Combine
import IOKit.ps
import Network

@MainActor
final class PatcherMenuViewModel: ObservableObject {

    // MARK: - Published state

    @Published var schedulerState: SchedulerStateData?
    @Published var deferralState: DeferralStateData?
    @Published var stagedPatches: [StagedPatch] = []
    @Published var detectedPatches: [DetectedPatch] = []
    @Published var heldApps: [HeldApp] = []
    @Published var hasDiscoveredApps = false
    @Published var preferences = Preferences()
    @Published var lastRefreshed = Date()
    @Published var isLoading = false
    @Published var activePhase: String?
    @Published var activeLabel: String?
    /// Labels waiting in install_queue.json.
    @Published private(set) var queuedLabels: Set<String> = []
    /// Labels whose update-now request is on its way to the scheduler.
    @Published private var requestedLabels: Set<String> = []
    @Published var powerStatus = PowerStatus.current()
    /// Read on each refresh (every minute and on file changes); nil when it can't be read.
    @Published var diskSpace = DiskSpace.current()
    /// Updates patcher held back on their own because they don't fit in the space left.
    @Published var diskHeld = DiskHeldItems.load()
    @Published var networkCost = NetworkCost.unknown

    // MARK: - Data models (local read-only copies)

    struct SchedulerStateData: Codable {
        var firstLaunchDate: Date?
        var initialScanDelaySeconds: Int?
        var initialScanDelayEndedByUserDate: Date?
        var lastScanDate: Date?
        var lastCheckDate: Date?
        var lastStageDate: Date?
        var lastApplyDate: Date?
        var firstPendingDate: Date?
        var deferralCount: Int = 0
        var meteredBlockedSince: Date?
    }

    struct DeferralStateData: Codable {
        var expiryDate: Date?
        var count: Int = 0
        var userDeferralCount: Int = 0
        var timedOutDeferralCount: Int = 0
        var blockingProcessDeferralCount: Int = 0
        var labelExpiries: [String: Date] = [:]

        private enum CodingKeys: String, CodingKey {
            case expiryDate, count, userDeferralCount, timedOutDeferralCount, blockingProcessDeferralCount, labelExpiries
        }

        // Lenient decode — the split counters were added after the first releases,
        // so older deferral_state.json files won't carry them.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            expiryDate                   = try c.decodeIfPresent(Date.self, forKey: .expiryDate)
            count                        = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
            userDeferralCount            = try c.decodeIfPresent(Int.self, forKey: .userDeferralCount) ?? 0
            timedOutDeferralCount        = try c.decodeIfPresent(Int.self, forKey: .timedOutDeferralCount) ?? 0
            blockingProcessDeferralCount = try c.decodeIfPresent(Int.self, forKey: .blockingProcessDeferralCount) ?? 0
            labelExpiries                = try c.decodeIfPresent([String: Date].self, forKey: .labelExpiries) ?? [:]
        }
    }

    enum DeferralCountDisplay {
        case combined, split, userOnly
    }

    struct StagedPatch: Identifiable {
        let id: String          // Installomator label key
        let displayName: String
        let installedVersion: String?   // empty when not installed yet
        let newVersion: String
        let stagedDate: Date?
        let installPaths: [String]
    }

    struct DetectedPatch: Identifiable {
        let id: String          // Installomator label key
        let displayName: String
        let installedVersion: String?   // empty when not installed yet
        let availableVersion: String?
        let installPaths: [String]
    }

    /// An app rolled back and held at its installed version through RollbackHold.
    struct HeldApp: Identifiable {
        let id: String          // Installomator label key
        let displayName: String
        let version: String
        let installPaths: [String]
    }

    // MARK: - Computed properties

    /// True when this process was started by the PatcherMenu LaunchAgent. launchd sets
    /// XPC_SERVICE_NAME to the job label; LaunchServices launches (Finder, `open`) do not.
    /// Quitting a LaunchAgent copy is pointless — KeepAlive relaunches it immediately.
    let launchedByLaunchAgent =
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == AppConstants.patcherMenuLaunchAgentLabel

    var hasPendingPatches: Bool { !stagedPatches.isEmpty }

    var hasDetectedUpdates: Bool { !detectedPatches.isEmpty }

    var deferralCount: Int { deferralState?.count ?? schedulerState?.deferralCount ?? 0 }

    /// Deferrals the user actively chose in the prompt.
    var userDeferralCount: Int { deferralState?.userDeferralCount ?? 0 }

    /// Auto-deferrals: prompt timer time-outs plus blocking-process skips.
    var autoDeferralCount: Int {
        (deferralState?.timedOutDeferralCount ?? 0) + (deferralState?.blockingProcessDeferralCount ?? 0)
    }

    var deferralCountDisplay: DeferralCountDisplay {
        switch preferences.menuDeferralCountDisplay.lowercased() {
        case "combined": return .combined
        case "useronly": return .userOnly
        default:         return .split
        }
    }

    /// The deferral-count line shown in the popover, honoring `MenuDeferralCountDisplay`.
    /// Singular/plural forms ("1 time" / "2 times") live in Localizable.xcstrings.
    var deferralCountText: String {
        switch deferralCountDisplay {
        case .combined:
            return String(localized: "Deferred \(deferralCount) times (includes auto-deferrals)",
                          comment: "Deferral count line. %lld = total deferrals, user-chosen plus automatic.")
        case .split:
            return String(localized: "Deferred \(userDeferralCount) times by you · \(autoDeferralCount) times automatically",
                          comment: "Deferral count line. First %lld = deferrals the user chose; second = automatic ones (prompt timed out, or an app was blocking the update).")
        case .userOnly:
            return String(localized: "Deferred \(userDeferralCount) times by you",
                          comment: "Deferral count line. %lld = deferrals the user chose.")
        }
    }

    /// A coarse "how long until" bucket. The menu turns each case into a whole sentence,
    /// so every sentence is one translatable string rather than an English fragment
    /// spliced into another string.
    enum ApproximateWait: Equatable {
        case hours(Int), minutes(Int), soon

        /// "3 hr" / "45 min", formatted for the user's language.
        var formattedDuration: String {
            switch self {
            case .hours(let h):
                return Duration.seconds(h * 3600).formatted(.units(allowed: [.hours], width: .abbreviated))
            case .minutes(let m):
                return Duration.seconds(m * 60).formatted(.units(allowed: [.minutes], width: .abbreviated))
            case .soon:
                return ""
            }
        }

        /// Hours above one hour, then minutes rounded up to the nearest 5 down to one
        /// scheduler cycle (600 s), then "soon".
        init(remaining: TimeInterval) {
            if remaining > 3600 {
                self = .hours(Int(ceil(remaining / 3600)))
            } else if remaining > 600 {
                self = .minutes(Int(ceil(remaining / 300)) * 5)
            } else {
                self = .soon
            }
        }
    }

    /// Approximately when the next apply prompt will appear.
    /// Coarsely bucketed — no exact countdown — because the prompt fires on the next
    /// scheduler cycle (up to 10 min) after apply comes due: when a deferral ends, or
    /// `ApplyIntervalHours` after an apply that skipped open apps.
    /// Returns nil when nothing is staged, and once apply is more than a cycle overdue:
    /// the prompt is already up, or something else (such as battery power) is holding it.
    var nextPromptWait: ApproximateWait? {
        guard hasPendingPatches,
              let due = schedule.nextApplyDate(
                firstPendingDate: schedulerState?.firstPendingDate,
                lastApplyDate:    schedulerState?.lastApplyDate,
                deferralExpiry:   deferralState?.expiryDate,
                labelExpiries:    deferralState?.labelExpiries ?? [:],
                stagedLabels:     Set(stagedPatches.map(\.id)))
        else { return nil }
        let remaining = due.timeIntervalSince(Date())
        // Scheduler cycle is 600 s. Once due, the prompt fires on the next wake,
        // so "soon" honestly covers both the last minutes of the wait and the cycle after it.
        guard remaining > -600 else { return nil }
        return ApproximateWait(remaining: remaining)
    }

    /// The "Next prompt: …" line, or nil when there is no pending prompt to announce.
    var nextPromptText: String? {
        switch nextPromptWait {
        case nil:
            return nil
        case .soon:
            return String(localized: "Next prompt: soon",
                          comment: "When the next update prompt will appear.")
        case let wait?:
            return String(localized: "Next prompt: in about \(wait.formattedDuration)",
                          comment: "When the next update prompt will appear. %@ = a short duration such as “3 hr” or “45 min”.")
        }
    }

    /// When the one-time initial deployment delay ends. Nil when the delay is disabled,
    /// not yet recorded by the scheduler, ended early by a user-initiated scan, or
    /// finished and the first scan has run.
    var initialDelayEndDate: Date? {
        guard preferences.initialScanDelayEnabled,
              schedulerState?.initialScanDelayEndedByUserDate == nil,
              let firstLaunch = schedulerState?.firstLaunchDate,
              let delay = schedulerState?.initialScanDelaySeconds
        else { return nil }
        let end = firstLaunch.addingTimeInterval(TimeInterval(delay))
        // Keep showing "soon" after the delay ends until the scheduler's first scan lands.
        if end <= Date() && schedulerState?.lastScanDate != nil { return nil }
        return end
    }

    /// The "Update checks start …" line shown during the initial delay.
    /// Bucketed like `nextPromptWait` — work begins on the first scheduler wake after
    /// the delay ends, so an exact countdown would overstate precision.
    var initialDelayText: String? {
        guard let end = initialDelayEndDate else { return nil }
        switch ApproximateWait(remaining: end.timeIntervalSince(Date())) {
        case .soon:
            return String(localized: "Update checks start soon",
                          comment: "Shown during the initial deployment delay, before the first scan.")
        case let wait:
            return String(localized: "Update checks start in about \(wait.formattedDuration)",
                          comment: "Shown during the initial deployment delay. %@ = a short duration such as “3 hr” or “45 min”.")
        }
    }

    /// True while the menu is reloading or the scheduler is running any phase, including
    /// ones with no Last Activity row (metadata sync, light scan, self-service installs).
    /// Drives the header spinner.
    var isBusy: Bool { isLoading || activePhase != nil }

    /// What a fresh install is doing before its first scan lands.
    enum FirstRunStatus: Equatable {
        /// Downloading the Installomator-Metadata catalog (can take minutes).
        case downloadingAppInfo
        /// Running the first discovery scan (also downloads the Installomator labels).
        case scanning
        /// Nothing running yet; the first scheduler cycle hasn't started the work.
        case waiting
    }

    /// Non-nil until the first scan has run, so a fresh install doesn't claim
    /// "All apps up to date" while it is still downloading and scanning. Returns nil
    /// while idle during the initial deployment delay — that has its own line.
    ///
    /// Only a recorded `lastScanDate` ends first-run mode while work is running: the
    /// scan writes Discovered plists as it goes, so `hasDiscoveredApps` turns true
    /// partway through the first scan.
    var firstRunStatus: FirstRunStatus? {
        guard schedulerState?.lastScanDate == nil else { return nil }
        switch activePhase {
        case "metadata":           return .downloadingAppInfo
        case "scan", "lightScan":  return .scanning
        case nil:
            // Discovered apps with no recorded scan: the first scan finished but the
            // scheduler hasn't saved its state yet (it saves at the end of the cycle).
            guard !hasDiscoveredApps, initialDelayText == nil else { return nil }
            return .waiting
        default:                   return nil
        }
    }

    private var schedule: PatchSchedule { PatchSchedule(prefs: preferences) }

    /// Reference date from which deadlines are measured.
    /// Monthly mode: this month's patch day — nil until it has passed (no active deadline yet).
    /// Deadline mode: firstPendingDate.
    var deadlineReference: Date? {
        schedule.deadlineReference(firstPendingDate: schedulerState?.firstPendingDate)
    }

    var hardDeadlineDate: Date? {
        schedule.hardDeadlineDate(firstPendingDate: schedulerState?.firstPendingDate)
    }

    var focusDeadlineDate: Date? {
        schedule.focusDeadlineDate(firstPendingDate: schedulerState?.firstPendingDate)
    }

    var daysUntilHardDeadline: Int? {
        hardDeadlineDate.map {
            Calendar.current.dateComponents([.day], from: Date(), to: $0).day ?? 0
        }
    }

    /// Next upcoming patch day (monthly mode only; nil in deadline-based mode or if none found).
    var nextPatchDay: Date? {
        guard preferences.monthlyPatchingCadenceEnabled else { return nil }
        return schedule.nextPatchDay()
    }

    /// Downloads or installs the scheduler is holding back because of the power state
    /// (BatteryAllowedPhases / BatteryMinimumPercent), or nil when nothing is waiting.
    /// In monthly mode, installs only count once this month's patch day has arrived —
    /// before then the scheduler wouldn't install anyway.
    var powerPause: PowerPause? {
        let installDue = !preferences.monthlyPatchingCadenceEnabled || deadlineReference != nil
        return PowerPause.evaluate(
            power: powerStatus,
            allowedOnBattery: preferences.batteryAllowedPhases,
            minimumPercent: preferences.batteryMinimumPercent,
            hasUpdatesToDownload: hasDetectedUpdates,
            hasUpdatesToInstall: hasPendingPatches && installDue
        )
    }

    /// Downloads or installs the scheduler is holding back because the disk is nearly full
    /// (DiskMinimumFreeGBStage / DiskMinimumFreeGBApply), or nil when nothing is waiting.
    /// Shown only when the power state isn't already pausing updates.
    var diskPause: DiskPause? {
        guard powerPause == nil else { return nil }
        let installDue = !preferences.monthlyPatchingCadenceEnabled || deadlineReference != nil
        return DiskPause.evaluate(
            disk: diskSpace,
            stageFloorGB: preferences.diskMinimumFreeGBStage,
            applyFloorGB: preferences.diskMinimumFreeGBApply,
            hasUpdatesToDownload: hasDetectedUpdates,
            hasUpdatesToInstall: hasPendingPatches && installDue,
            held: diskHeld,
            pendingDownloads: Set(detectedPatches.map(\.id)),
            pendingInstalls: installDue ? Set(stagedPatches.map(\.id)) : [],
            pendingRollbacks: Set(preferences.rollbackHoldConfigured)
        )
    }

    /// Display names of the apps a disk pause names, in its order.
    func displayNames(forLabels labels: [String]) -> [String] {
        labels.map { label in
            detectedPatches.first { $0.id == label }?.displayName
                ?? stagedPatches.first { $0.id == label }?.displayName
                ?? (discoveredPlist(for: label)?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? label
        }
    }

    /// Downloads or installs the scheduler is holding back because the Mac is on a metered
    /// network (MeteredAllowedPhases), or nil when nothing is waiting. Shown only when the
    /// power state or disk space isn't already pausing updates, which take priority.
    var meteredPause: MeteredPause? {
        guard powerPause == nil, diskPause == nil else { return nil }
        let installDue = !preferences.monthlyPatchingCadenceEnabled || deadlineReference != nil
        return MeteredPause.evaluate(
            network: networkCost,
            includeLowDataMode: preferences.meteredIncludeLowDataMode,
            allowed: preferences.meteredAllowedPhases,
            maxBlockedDays: preferences.meteredMaxBlockedDays,
            blockedSince: schedulerState?.meteredBlockedSince,
            now: Date(),
            hasUpdatesToDownload: hasDetectedUpdates,
            hasUpdatesToInstall: hasPendingPatches && installDue
        )
    }

    /// The "Refreshed …" line under the header title.
    var refreshedText: String {
        if Date().timeIntervalSince(lastRefreshed) < 60 {
            return String(localized: "Refreshed just now",
                          comment: "Header subtitle: the menu's data was reloaded less than a minute ago.")
        }
        let ago = lastRefreshed.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        return String(localized: "Refreshed \(ago)",
                      comment: "Header subtitle. %@ = a relative time such as “5 min. ago”, already formatted for the user's language.")
    }

    // MARK: - Init

    private var refreshTimer: Timer?
    private var xpcConnection: NSXPCConnection?
    private var configDirWatcher: DispatchSourceFileSystemObject?
    private var configDirFD: Int32 = -1
    private var powerSourceObserver: NSObjectProtocol?
    private let networkMonitor = NWPathMonitor()

    init() {
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        startConfigDirWatch()
        startPowerSourceWatch()
        startNetworkWatch()
    }

    deinit {
        networkMonitor.cancel()
        configDirWatcher?.cancel()
        if configDirFD >= 0 { close(configDirFD) }
    }

    // MARK: - Refresh

    func refresh() {
        isLoading = true
        schedulerState = loadSchedulerState()
        deferralState = loadDeferralState()
        preferences = Preferences()
        stagedPatches = loadStagedPatches()
        detectedPatches = loadDetectedPatches(excluding: stagedPatches)
        heldApps = loadHeldApps()
        hasDiscoveredApps = discoveredAppsExist()
        powerStatus = PowerStatus.current()
        diskSpace = DiskSpace.current()
        diskHeld = DiskHeldItems.load()
        lastRefreshed = Date()
        isLoading = false
    }

    // MARK: - Power source watcher

    /// Updates `powerStatus` as soon as the Mac is plugged in or unplugged (and as the
    /// charge changes), so the paused-updates notice doesn't wait for the 60 s refresh.
    /// The IOKit callback is a C function pointer that can't capture `self`, so it posts
    /// a notification that this observer picks up on the main queue.
    private func startPowerSourceWatch() {
        guard let source = IOPSNotificationCreateRunLoopSource({ _ in
            NotificationCenter.default.post(name: .patcherPowerSourceChanged, object: nil)
        }, nil)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        powerSourceObserver = NotificationCenter.default.addObserver(
            forName: .patcherPowerSourceChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                let status = PowerStatus.current()
                if self?.powerStatus != status { self?.powerStatus = status }
            }
        }
    }

    // MARK: - Network watcher

    /// Keeps `networkCost` current as the Mac joins or leaves a hotspot or Low Data Mode
    /// network, so the metered notice doesn't wait for the 60 s refresh.
    private func startNetworkWatch() {
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let cost = NetworkCost(path: path)
            Task { @MainActor [weak self] in
                if self?.networkCost != cost { self?.networkCost = cost }
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "com.gilburns.PatcherMenu.network"))
    }

    // MARK: - Config directory watcher

    /// Watches the Config folder for active_phase.json changes. On a fresh install the
    /// menu can launch before the scheduler has created that folder, so keep retrying
    /// until it exists — otherwise the menu never sees the first-run work.
    private func startConfigDirWatch() {
        guard configDirWatcher == nil else { return }
        let path = AppConstants.patcherConfigFolderURL.path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.startConfigDirWatch()
            }
            return
        }
        configDirFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .write,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in self?.reloadActivePhase() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        configDirWatcher = source

        reloadActivePhase()
    }

    private func reloadActivePhase() {
        queuedLabels = Set(InstallQueue.load().queued.map(\.label))
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let phase = dict["phase"] as? String
        else {
            let wasActive = activePhase != nil
            activePhase = nil
            activeLabel = nil
            if wasActive || schedulerStateChanged() { refresh() }
            return
        }
        // Reload when a phase changes too, not only when one ends: back-to-back phases
        // (metadata → scan) can coalesce into one directory event that never sees the
        // file absent, and the menu should pick up whatever the previous phase wrote.
        if phase != activePhase { refresh() }
        activePhase = phase
        activeLabel = dict["label"] as? String
    }

    private var lastSchedulerStateModDate: Date?

    /// True when scheduler_state.json has been rewritten since the last check. The
    /// scheduler saves it once at the end of its cycle, after the last phase has
    /// already cleared active_phase.json, so without this the menu wouldn't see a
    /// newly recorded scan (and drop the first-run notice) until the 60 s refresh.
    private func schedulerStateChanged() -> Bool {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("scheduler_state.json")
        let modDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard modDate != lastSchedulerStateModDate else { return false }
        lastSchedulerStateModDate = modDate
        return true
    }

    // MARK: - XPC

    /// Triggers a scheduler phase immediately via XPC, then refreshes state after a short delay.
    func triggerPhase(_ phase: String) {
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("PatcherMenu XPC error: %@", error.localizedDescription)
            Task { @MainActor [weak self] in
                self?.xpcConnection = nil
                self?.isLoading = false
            }
        }) as? PatcherXPCProtocol else {
            NSLog("PatcherMenu XPC: failed to obtain proxy for phase '\(phase)'")
            return
        }

        isLoading = true
        proxy.triggerPhase(phase) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                self?.refresh()
            }
        }
    }

    /// True while the label's update-now request is being sent, waiting in the install
    /// queue, or installing.
    func isUpdatingNow(_ label: String) -> Bool {
        requestedLabels.contains(label)
            || queuedLabels.contains(label)
            || (activePhase == "update" && activeLabel == label)
    }

    /// Installs one pending update now (downloading it first if it isn't staged yet).
    func updateNow(_ label: String) {
        guard !isUpdatingNow(label) else { return }
        if xpcConnection == nil { setupXPCConnection() }
        requestedLabels.insert(label)
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("PatcherMenu XPC error: %@", error.localizedDescription)
            Task { @MainActor [weak self] in
                self?.xpcConnection = nil
                self?.requestedLabels.remove(label)
            }
        }) as? PatcherXPCProtocol else {
            NSLog("PatcherMenu XPC: failed to obtain proxy for update-now of '\(label)'")
            requestedLabels.remove(label)
            return
        }
        proxy.updateLabelNow(label) { [weak self] ok, message in
            if !ok { NSLog("PatcherMenu: update-now of '%@' refused: %@", label, message) }
            Task { @MainActor [weak self] in
                // The scheduler queued it before replying; the queue file now shows it.
                self?.requestedLabels.remove(label)
                self?.reloadActivePhase()
            }
        }
    }

    private func setupXPCConnection() {
        let conn = NSXPCConnection(machServiceName: AppConstants.patcherXPCServiceName, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: PatcherXPCProtocol.self)
        conn.invalidationHandler = {
            NSLog("PatcherMenu XPC connection invalidated")
            Task { @MainActor in }
        }
        conn.interruptionHandler = {
            NSLog("PatcherMenu XPC connection interrupted")
        }
        conn.resume()
        xpcConnection = conn
    }

    // MARK: - Loaders

    private func loadSchedulerState() -> SchedulerStateData? {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("scheduler_state.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SchedulerStateData.self, from: data)
    }

    private func loadDeferralState() -> DeferralStateData? {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("deferral_state.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DeferralStateData.self, from: data)
    }

    private func loadStagedPatches() -> [StagedPatch] {
        let patches = StagedCache.entries().map { entry in
            let discovered = discoveredPlist(for: entry.label) ?? [:]
            let name = discovered["name"] as? String ?? ""
            return StagedPatch(
                id: entry.label,
                displayName: name.isEmpty ? entry.label : name,
                installedVersion: discovered["installedVersion"] as? String,
                newVersion: entry.appNewVersion,
                stagedDate: entry.stagedDate,
                installPaths: installPaths(from: discovered)
            )
        }

        return patches.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private func loadDetectedPatches(excluding staged: [StagedPatch]) -> [DetectedPatch] {
        let stagedIDs = Set(staged.map(\.id))

        // Load stage-level and apply-level exclusions from config.json so the count
        // matches what the stage phase would actually attempt to download.
        let configExcluded = loadStageExclusions()

        let discoveredURL = AppConstants.patcherDiscoveredFolderURL
        guard let plists = try? FileManager.default.contentsOfDirectory(
            at: discoveredURL, includingPropertiesForKeys: nil
        ) else { return [] }

        let ignoreAppsInHomeFolder = preferences.ignoreAppsInHomeFolder

        var patches: [DetectedPatch] = []
        for plist in plists where plist.pathExtension == "plist" {
            let label = plist.deletingPathExtension().lastPathComponent

            guard !stagedIDs.contains(label) else { continue }
            guard !configExcluded.contains(label) else { continue }
            guard let data = try? Data(contentsOf: plist),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let status = dict["updateStatus"] as? String, status == "updateRequired"
            else { continue }

            // Mirror stage phase: skip if all installs are in /Users/ and IgnoreAppsInHomeFolder is enabled
            if ignoreAppsInHomeFolder,
               let foundInstalls = dict["foundInstalls"] as? [[String: Any]],
               !foundInstalls.isEmpty,
               foundInstalls.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) {
                continue
            }

            // Mirror stage phase: skip if label is within the version-mismatch throttle window
            let availableVersion = dict["appNewVersion"] as? String ?? ""
            if isVersionMismatchThrottled(label: label, currentAppNewVersion: availableVersion,
                                          intervalDays: preferences.versionMismatchThrottleDays) {
                continue
            }

            // Also exclude apply-broken labels whose broken version matches the available version
            if let brokenVersion = configExcluded.applyBrokenVersion(for: label),
               availableVersion == brokenVersion || availableVersion.isEmpty {
                continue
            }

            let version = dict["appNewVersion"] as? String
            let name = dict["name"] as? String ?? label
            patches.append(DetectedPatch(id: label, displayName: name,
                                         installedVersion: dict["installedVersion"] as? String,
                                         availableVersion: version,
                                         installPaths: installPaths(from: dict)))
        }
        return patches.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private func isVersionMismatchThrottled(label: String, currentAppNewVersion: String, intervalDays: Int) -> Bool {
        let metadataURL = AppConstants.patcherCacheFolderURL
            .appendingPathComponent(label)
            .appendingPathComponent("metadata.json")
        guard let data = try? Data(contentsOf: metadataURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestampStr = json["lastCheckedUpToDateTimestamp"] as? String
        else { return false }
        if !currentAppNewVersion.isEmpty,
           let throttledAt = json["throttledAtAppNewVersion"] as? String,
           throttledAt != currentAppNewVersion {
            return false
        }
        let iso = ISO8601DateFormatter()
        guard let lastChecked = iso.date(from: timestampStr) else { return false }
        let daysSince = Calendar.current.dateComponents([.day], from: lastChecked, to: Date()).day ?? Int.max
        return daysSince < intervalDays
    }

    private func loadStageExclusions() -> StageExclusions {
        guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return StageExclusions(broken: [], applyBroken: [:]) }
        let broken = config["stageBrokenLabels"] as? [String] ?? []
        let applyBroken = config["applyBrokenVersions"] as? [String: String] ?? [:]
        return StageExclusions(broken: broken, applyBroken: applyBroken)
    }

    private struct StageExclusions {
        let broken: [String]
        let applyBroken: [String: String]

        func contains(_ label: String) -> Bool { broken.contains(label) }
        func applyBrokenVersion(for label: String) -> String? { applyBroken[label] }
    }

    private func discoveredPlist(for label: String) -> [String: Any]? {
        let url = AppConstants.patcherDiscoveredFolderURL
            .appendingPathComponent("\(label).plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    /// The recorded install paths the apply phase would actually patch. Mirrors
    /// resolveInstallTargets: /Users/ copies are skipped when IgnoreAppsInHomeFolder is on.
    /// (With ConvertAppsInHomeFolder the /Users/ copy is what gets replaced, so it stays.)
    /// Apps whose discovered status is `held` — rolled back and kept at that version by
    /// RollbackHold. They are not pending updates, so they get their own list.
    private func loadHeldApps() -> [HeldApp] {
        let discoveredURL = AppConstants.patcherDiscoveredFolderURL
        guard let plists = try? FileManager.default.contentsOfDirectory(
            at: discoveredURL, includingPropertiesForKeys: nil
        ) else { return [] }

        var held: [HeldApp] = []
        for plist in plists where plist.pathExtension == "plist" {
            let label = plist.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: plist),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  dict["updateStatus"] as? String == "held"
            else { continue }
            held.append(HeldApp(id: label,
                                displayName: dict["name"] as? String ?? label,
                                version: dict["installedVersion"] as? String ?? "",
                                installPaths: installPaths(from: dict)))
        }
        return held.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private func installPaths(from dict: [String: Any]) -> [String] {
        let foundInstalls = dict["foundInstalls"] as? [[String: Any]] ?? []
        let ignoreAppsInHomeFolder = preferences.ignoreAppsInHomeFolder
        return foundInstalls
            .compactMap { $0["path"] as? String }
            .filter { !$0.isEmpty && !(ignoreAppsInHomeFolder && $0.hasPrefix("/Users/")) }
    }

    // MARK: - Finder reveal

    /// Selects the item's installed copies in Finder, skipping any that no longer exist.
    /// Returns false when there was nothing to reveal.
    @discardableResult
    func revealInFinder(_ paths: [String]) -> Bool {
        let urls = paths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return false }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        return true
    }

    /// Opens the label's cache folder in Finder (staged installer, metadata.json, history.json).
    /// Returns false when the folder doesn't exist.
    @discardableResult
    func openCacheFolder(for label: String) -> Bool {
        let labelDir = StagedCache.labelDirectory(for: label)
        guard FileManager.default.fileExists(atPath: labelDir.path) else { return false }
        return NSWorkspace.shared.open(labelDir)
    }

    /// Opens Available Software at a tpp:// destination. The link is handed to the app by
    /// bundle ID, so it works even before Launch Services has picked the app for the scheme.
    func openInAvailableSoftware(_ link: DeepLink) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let appURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: AppConstants.availableSoftwareBundleID
        ) ?? AppConstants.availableSoftwareAppURL
        NSWorkspace.shared.open([link.url], withApplicationAt: appURL,
                                configuration: config, completionHandler: nil)
    }

}

private extension Notification.Name {
    static let patcherPowerSourceChanged = Notification.Name("com.gilburns.patcher.powerSourceChanged")
}
