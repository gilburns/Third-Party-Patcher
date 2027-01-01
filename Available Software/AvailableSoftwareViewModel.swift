//
//  AvailableSoftwareViewModel.swift
//  Available Software
//
//  Created by Gil Burns on 4/25/26.
//

import Foundation
import AppKit
import Combine

@MainActor
final class AvailableSoftwareViewModel: ObservableObject {
    
    @Published var preferences  = Preferences()
    @Published var activePhase: String?
    @Published var activeLabel: String?
    @Published var activeStatus: String?
    /// 0…1 while the running download or install reports progress.
    @Published var activeFraction: Double?
    /// Item progress for a scan, check, download or apply phase: item `current` of
    /// `total` (1-based) is under way. nil for self-service installs and phases that
    /// don't report items.
    @Published var activeItemProgress: ItemProgress?

    struct ItemProgress: Equatable {
        let current: Int
        let total: Int
        let label: String
        /// Display name from patcher, when it knows one.
        let name: String?

        /// Overall progress across the phase, moving within the current item when it
        /// reports a fraction.
        func overall(itemFraction: Double?) -> Double {
            guard total > 0 else { return 0 }
            let done = Double(max(current - 1, 0)) + min(max(itemFraction ?? 0, 0), 1)
            return min(done / Double(total), 1)
        }
    }

    // MARK: - Install queue

    /// Queued self-service installs and recent outcomes, as recorded by the daemon.
    @Published private(set) var installQueue = InstallQueue()
    /// Labels sent to the daemon whose request it hasn't confirmed yet, so their
    /// buttons switch to "Queued" at once rather than after the round trip.
    @Published private var pendingRequests: Set<String> = []
    /// Outcomes at or before this are hidden from the Activity pane. Starts at launch,
    /// so a new session doesn't list installs from an earlier one.
    @Published private var outcomesClearedAt = Date()

    /// Labels waiting to install, in the order they will run.
    var queuedLabels: [String] {
        var labels = installQueue.queued.map(\.label)
        for label in pendingRequests.sorted() where !labels.contains(label) && label != installingLabel {
            labels.append(label)
        }
        return labels
    }

    func isQueued(_ label: String) -> Bool {
        pendingRequests.contains(label) || installQueue.contains(label)
    }

    /// The label being installed right now, if the running phase is a self-service install
    /// or an update the user pushed through from PatcherMenu ("update").
    var installingLabel: String? { activePhase == "install" || activePhase == "update" ? activeLabel : nil }

    /// Installs finished since launch (or since the list was cleared), newest first,
    /// one per label.
    var recentOutcomes: [InstallQueue.Outcome] {
        var seen: Set<String> = []
        return installQueue.finished.reversed().filter { outcome in
            outcome.finishedAt > outcomesClearedAt
                && outcome.label != installingLabel
                && !isQueued(outcome.label)
                && seen.insert(outcome.label).inserted
        }
    }

    func clearRecentOutcomes() { outcomesClearedAt = Date() }
    
    // MARK: - My Software data
    
    @Published var stagedPatches: [StagedPatch]  = []
    /// Free space and the updates patcher held back for it, read with the other lists,
    /// so buttons that would only be stopped by low space can be disabled.
    @Published var diskSpace: DiskSpace? = DiskSpace.current()
    @Published var diskHeld = DiskHeldItems.load()
    @Published var managedApps:   [ManagedApp]   = []
    @Published var updateHistory: [HistoryEntry] = []
    
    struct StagedPatch: Identifiable {
        let id: String          // Installomator label
        let displayName: String
        let installedVersion: String?   // from the discovered plist; nil when unknown
        let newVersion: String
        let stagedDate: Date?
        let iconURL: URL?
    }
    
    struct ManagedApp: Identifiable {
        let id: String          // Installomator label
        let displayName: String
        let updateStatus: String    // "upToDate" | "updateRequired" | "held" | "userSpace" | "unknown"
        let iconURL: URL?
        let installPaths: [String]  // all paths from foundInstalls
        let publisher: String?
        let appDescription: String?
        let keywords: [String]
        let category: String?
        let isStageSkipped: Bool    // true if stage will skip it (version-mismatch throttle, stageBrokenLabels, applyBrokenVersions)
        let installedVersion: String?   // from the discovered plist; nil when unknown
        let availableVersion: String?   // appNewVersion; nil when unknown
        
        var primaryAppPath: String? {
            // Prefer a non-user-space .app; fall back to any .app
            installPaths.first(where: { $0.hasSuffix(".app") && !$0.hasPrefix("/Users/") })
            ?? installPaths.first(where: { $0.hasSuffix(".app") })
        }
    }
    
    struct HistoryEntry: Identifiable {
        let id = UUID()
        let label: String
        let displayName: String
        let date: Date
        let eventType: String       // "applied" | "selfService" | "discovered" | "rolledBack"
        let fromVersion: String?
        let toVersion: String?
        let iconURL: URL?
    }
    
    // MARK: - Private
    
    private var xpcConnection: NSXPCConnection?
    private var configDirWatcher: DispatchSourceFileSystemObject?
    private var configDirFD: Int32 = -1
    private var appliedIconPath: String? // icon path last applied to the Dock/Finder
    private var launchObserver: NSObjectProtocol?
    /// Re-reads free space every minute, as PatcherMenu does, so the low-storage banner
    /// and the buttons it disables follow the disk between data reloads.
    private var diskTimer: Timer?
    
    init() {
        appliedIconPath = Preferences().customAppIconPath
        startConfigDirWatch()
        loadMySoftwareData()
        diskTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshDiskSpace() }
        }
        // The view model is created during launch; AppKit resets the Dock tile when
        // launching finishes, wiping a badge set here. Re-apply it once launch completes.
        launchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateDockBadge() }
        }
    }
    
    deinit {
        configDirWatcher?.cancel()
        if configDirFD >= 0 { close(configDirFD) }
    }
    
    // MARK: - Config directory watcher
    
    private func startConfigDirWatch() {
        let path = AppConstants.patcherConfigFolderURL.path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        configDirFD = fd
        
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .write,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in self?.reloadActivity() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        configDirWatcher = source
        
        reloadActivity()
    }
    
    /// Re-reads active_phase.json and install_queue.json. Runs on every write in the
    /// Config folder, including each progress update during an install.
    private func reloadActivity() {
        let queue = InstallQueue.load()
        if queue != installQueue { installQueue = queue }

        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
        let dict = (try? Data(contentsOf: url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let phase = dict?["phase"] as? String
        let label = phase == nil ? nil : dict?["label"] as? String

        // A phase ended if it stopped, or if another took its place: queued installs run
        // back to back, and the watcher can coalesce the brief gap between them.
        let previousPhase = activePhase
        let previousLabel = activeLabel
        let ended = previousPhase != nil && (phase != previousPhase || label != previousLabel)

        activePhase = phase
        activeLabel = label
        // Worded from PatcherNotifier's Dialogs table in this user's language.
        activeStatus = phase == nil ? nil : DialogText(jsonObject: dict?["statusDetail"])?.text
        activeFraction = phase == nil ? nil : (dict?["fraction"] as? NSNumber)?.doubleValue
        if phase != nil,
           let current = (dict?["current"] as? NSNumber)?.intValue,
           let total = (dict?["total"] as? NSNumber)?.intValue,
           let itemLabel = dict?["itemLabel"] as? String {
            let progress = ItemProgress(current: current, total: total, label: itemLabel,
                                        name: dict?["itemName"] as? String)
            if progress != activeItemProgress { activeItemProgress = progress }
        } else if activeItemProgress != nil {
            activeItemProgress = nil
        }

        if ended {
            // Refresh My Software data when a patcher phase finishes
            loadMySoftwareData()
            if previousPhase == "install", let previousLabel {
                addInstalledAppToDock(label: previousLabel)
            }
        }
    }
    
    private func addInstalledAppToDock(label: String) {
        guard preferences.addToDockOnSelfServiceInstall else { return }
        
        var appPath: String?
        
        // Primary: foundInstalls in the discovered plist, written by patcher after install
        let discoveredURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        if let data = try? Data(contentsOf: discoveredURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            
            let foundInstalls = dict["foundInstalls"] as? [[String: Any]] ?? []
            appPath = foundInstalls
                .compactMap { $0["path"] as? String }
                .first(where: { $0.hasSuffix(".app") && !$0.hasPrefix("/Users/") })
            ?? foundInstalls
                .compactMap { $0["path"] as? String }
                .first(where: { $0.hasSuffix(".app") })
            
            // Fallback: construct path from name if foundInstalls is empty
            if appPath == nil, let name = dict["name"] as? String, !name.isEmpty {
                let candidate = "/Applications/\(name).app"
                if FileManager.default.fileExists(atPath: candidate) {
                    appPath = candidate
                }
            }
            // Fallback: construct path from name if foundInstalls is empty
            if appPath == nil, let name = dict["appName"] as? String, !name.isEmpty {
                let candidate = "/Applications/\(name)"
                if FileManager.default.fileExists(atPath: candidate) {
                    appPath = candidate
                }
            }
        }
        
        // Fallback: managedApps (already loaded by loadMySoftwareData above)
        if appPath == nil {
            appPath = managedApps.first(where: { $0.id == label })?.primaryAppPath
        }
        
        guard let resolvedPath = appPath else {
            NSLog("DockManager: could not resolve app path for label %@", label)
            return
        }
        
        DockManager.addApp(at: resolvedPath)
    }
    
    // MARK: - XPC
    
    /// Adds `label` to the daemon's install queue. It starts right away if nothing
    /// else is running, otherwise after the work ahead of it.
    func installLabel(_ label: String) {
        guard !isQueued(label), label != installingLabel else { return }
        pendingRequests.insert(label)
        
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error: %@", error.localizedDescription)
            Task { @MainActor [weak self] in
                self?.xpcConnection = nil
                self?.pendingRequests.remove(label)
            }
        }) as? PatcherXPCProtocol else {
            NSLog("AvailableSoftware XPC: failed to obtain proxy for installLabel '\(label)'")
            pendingRequests.remove(label)
            return
        }
        proxy.installLabel(label) { [weak self] success, message in
            NSLog("AvailableSoftware XPC installLabel reply: success=%d message=%@", success, message)
            Task { @MainActor [weak self] in
                // The daemon has written install_queue.json by the time it replies;
                // read it before dropping the placeholder so the row doesn't flicker.
                self?.reloadActivity()
                self?.pendingRequests.remove(label)
            }
        }
    }

    /// Installs one pending update now, the same way PatcherMenu's per-row button does:
    /// the daemon queues it with self-service installs and runs `patcher ensure <label>
    /// --user-initiated` (staged installer reused, apply window, no deferral prompt). It
    /// reports as phase "update", so `installingLabel` covers it.
    func updateLabelNow(_ label: String) {
        guard !isQueued(label), label != installingLabel else { return }
        pendingRequests.insert(label)

        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (update-now): %@", error.localizedDescription)
            Task { @MainActor [weak self] in
                self?.xpcConnection = nil
                self?.pendingRequests.remove(label)
            }
        }) as? PatcherXPCProtocol else {
            NSLog("AvailableSoftware XPC: failed to obtain proxy for updateLabelNow '\(label)'")
            pendingRequests.remove(label)
            return
        }
        proxy.updateLabelNow(label) { [weak self] success, message in
            NSLog("AvailableSoftware XPC updateLabelNow reply: success=%d message=%@", success, message)
            Task { @MainActor [weak self] in
                // The daemon has written install_queue.json by the time it replies.
                self?.reloadActivity()
                self?.pendingRequests.remove(label)
            }
        }
    }

    /// Removes a queued install before it starts.
    func cancelQueuedInstall(_ label: String) {
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (cancel): %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        proxy.cancelQueuedInstall(label) { [weak self] success, message in
            NSLog("AvailableSoftware XPC cancelQueuedInstall reply: success=%d message=%@", success, message)
            Task { @MainActor [weak self] in self?.reloadActivity() }
        }
    }

    /// Removes every queued install that hasn't started yet.
    func cancelAllQueuedInstalls() {
        for label in installQueue.queued.map(\.label) {
            cancelQueuedInstall(label)
        }
    }
    
    /// Triggers the apply phase to install all staged pending updates.
    func triggerApply() {
        guard activeLabel == nil else { return }
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (apply): %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        proxy.triggerPhase("apply") { _, _ in }
    }
    
    /// Triggers the stage phase to download pending updates.
    func triggerStage() {
        guard activeLabel == nil else { return }
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (stage): %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        proxy.triggerPhase("stage") { _, _ in }
    }
    
    /// Triggers the check phase to look for available updates.
    func triggerCheck() {
        guard activeLabel == nil else { return }
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (check): %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        proxy.triggerPhase("check") { _, _ in }
    }
    
    /// Triggers the scan phase for full discovery of installed applications.
    func triggerScan() {
        guard activeLabel == nil else { return }
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware XPC error (scan): %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        proxy.triggerPhase("scan") { _, _ in }
    }
    
    private func setupXPCConnection() {
        let conn = NSXPCConnection(machServiceName: AppConstants.patcherXPCServiceName, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: PatcherXPCProtocol.self)
        conn.invalidationHandler = { NSLog("AvailableSoftware XPC connection invalidated") }
        conn.interruptionHandler = { NSLog("AvailableSoftware XPC connection interrupted") }
        conn.resume()
        xpcConnection = conn
    }
    
    // MARK: - Icon change detection
    
    func checkIconChange() {
        let newPath = Preferences().customAppIconPath
        guard newPath != appliedIconPath else { return }
        appliedIconPath = newPath
        
        // Ask the daemon to apply the Finder icon change immediately (root required).
        let bundlePath = Bundle.main.bundlePath
        if xpcConnection == nil { setupXPCConnection() }
        guard let proxy = xpcConnection?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            NSLog("AvailableSoftware iconChange XPC error: %@", error.localizedDescription)
            Task { @MainActor [weak self] in self?.xpcConnection = nil }
        }) as? PatcherXPCProtocol else { return }
        
        proxy.setAppIcon(iconPath: newPath, bundlePath: bundlePath) { success, message in
            NSLog("AvailableSoftware setAppIcon (change): success=%d message=%@", success, message)
            guard success else { return }
            Task { @MainActor in self.promptRelaunch() }
        }
    }
    
    private func promptRelaunch() {
        let alert = NSAlert()
        alert.messageText = String(localized: "App Icon Changed")
        alert.informativeText = String(localized: "The app icon preference has been updated. Relaunch to apply the new icon to the Dock and app switcher.")
        alert.addButton(withTitle: String(localized: "Relaunch Now"))
        alert.addButton(withTitle: String(localized: "Later", comment: "Alert button: relaunch the app later instead of now."))
        alert.alertStyle = .informational
        if alert.runModal() == .alertFirstButtonReturn {
            relaunchApp()
        }
    }
    
    private func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Brief delay lets the current process fully tear down before the new one opens.
        task.arguments = ["-c", "sleep 0.5 && open \"\(bundlePath)\""]
        try? task.run()
        NSApp.terminate(nil)
    }
    
    // MARK: - Scheduler activity snapshot (read-only, for the About panel)
    
    struct SchedulerActivitySnapshot: Codable {
        var lastScanDate:     Date?
        var lastCheckDate:    Date?
        var lastStageDate:    Date?
        var lastApplyDate:    Date?
        var lastMetaSyncDate: Date?
    }
    
    @Published var schedulerSnapshot: SchedulerActivitySnapshot?

    /// Whether any full scan has discovered apps yet — gates the Check for Updates action.
    @Published var hasDiscoveredApps = false
    
    private func loadSchedulerSnapshot() -> SchedulerActivitySnapshot? {
        let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("scheduler_state.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SchedulerActivitySnapshot.self, from: data)
    }
    
    // MARK: - Disk space

    /// Reads free space and the held-back list again, publishing only what changed.
    func refreshDiskSpace() {
        let disk = DiskSpace.current()
        if disk != diskSpace { diskSpace = disk }
        let held = DiskHeldItems.load()
        if held != diskHeld { diskHeld = held }
    }

    /// Updates waiting to download: needing an update, not staged, and not skipped by stage.
    var pendingDownloadApps: [ManagedApp] {
        let stagedIDs = Set(stagedPatches.map(\.id))
        return managedApps.filter { $0.updateStatus == "updateRequired" && !stagedIDs.contains($0.id) && !$0.isStageSkipped }
    }

    /// What the low-storage banner says, or nil when low space isn't holding anything back.
    /// Unlike PatcherMenu, installs count whenever one is downloaded, monthly patch day or
    /// not: the banner is about what the user can start from here, and below the apply
    /// floor Apply is disabled.
    var diskPause: DiskPause? {
        let downloads = Set(pendingDownloadApps.map(\.id))
        let installs  = Set(stagedPatches.map(\.id))
        return DiskPause.evaluate(
            disk: diskSpace,
            stageFloorGB: preferences.diskMinimumFreeGBStage,
            applyFloorGB: preferences.diskMinimumFreeGBApply,
            hasUpdatesToDownload: !downloads.isEmpty,
            hasUpdatesToInstall: !installs.isEmpty,
            held: diskHeld,
            pendingDownloads: downloads,
            pendingInstalls: installs,
            pendingRollbacks: Set(preferences.rollbackHoldConfigured)
        )
    }

    /// Display names for the banner's held-back labels, in its order.
    func diskPauseAppNames(_ labels: [String]) -> [String] {
        labels.map { label in
            stagedPatches.first { $0.id == label }?.displayName
                ?? managedApps.first { $0.id == label }?.displayName
                ?? label
        }
    }

    /// True when low space would stop a Download new Updates run before its first download.
    var downloadsBlockedByDisk: Bool {
        DiskOnDemand.blocksDownloads(disk: diskSpace, stageFloorGB: preferences.diskMinimumFreeGBStage)
    }

    /// True when low space would stop an Apply pending updates run from installing anything.
    var installsBlockedByDisk: Bool {
        DiskOnDemand.blocksInstalls(disk: diskSpace, applyFloorGB: preferences.diskMinimumFreeGBApply)
    }

    /// True when installing `label` now would only be skipped for low space.
    func updateBlockedByDisk(_ label: String) -> Bool {
        DiskOnDemand.blocksUpdate(label: label, staged: stagedPatches.contains { $0.id == label },
                                  disk: diskSpace, held: diskHeld,
                                  stageFloorGB: preferences.diskMinimumFreeGBStage,
                                  applyFloorGB: preferences.diskMinimumFreeGBApply)
    }

    // MARK: - My Software loaders
    
    func loadMySoftwareData() {
        checkIconChange()
        preferences      = Preferences()
        stagedPatches    = buildStagedPatches()
        diskSpace        = DiskSpace.current()
        diskHeld         = DiskHeldItems.load()
        managedApps      = buildManagedApps()
        hasDiscoveredApps = discoveredAppsExist()
        updateHistory    = buildUpdateHistory()
        schedulerSnapshot = loadSchedulerSnapshot()
        updateDockBadge()
    }
    
    private func updateDockBadge() {
        // Pending updates (staged) + pending downloads, matching the two sidebar counts.
        let stagedIDs = Set(stagedPatches.map { $0.id })
        let pendingDownloads = managedApps.filter { $0.updateStatus == "updateRequired" && !stagedIDs.contains($0.id) && !$0.isStageSkipped }.count
        let count = stagedPatches.count + pendingDownloads
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : ""
    }
    
    private func buildStagedPatches() -> [StagedPatch] {
        let result = StagedCache.entries().map { entry in
            let discoveredURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(entry.label).plist")
            let discovered = (try? Data(contentsOf: discoveredURL))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            let installed = discovered?["installedVersion"] as? String
            return StagedPatch(
                id: entry.label,
                displayName: resolveDisplayName(for: entry.label),
                installedVersion: installed?.isEmpty == false ? installed : nil,
                newVersion: entry.appNewVersion,
                stagedDate: entry.stagedDate,
                iconURL: resolveIconURL(for: entry.label)
            )
        }

        return result.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
    
    private func isVersionMismatchThrottled(label: String, currentAppNewVersion: String) -> Bool {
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
        return daysSince < preferences.versionMismatchThrottleDays
    }
    
    private func buildManagedApps() -> [ManagedApp] {
        let discoveredURL = AppConstants.patcherDiscoveredFolderURL
        guard let plists = try? FileManager.default.contentsOfDirectory(
            at: discoveredURL, includingPropertiesForKeys: nil
        ) else { return [] }
        
        let ignoreUserSpace = preferences.ignoreAppsInHomeFolder

        let config = (try? Data(contentsOf: AppConstants.patcherConfigFileURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let stageBrokenLabels = Set(config?["stageBrokenLabels"] as? [String] ?? [])
        let applyBrokenVersions = config?["applyBrokenVersions"] as? [String: String] ?? [:]

        var result: [ManagedApp] = []
        for plist in plists where plist.pathExtension == "plist" {
            let label = plist.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: plist),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            
            let name = dict["name"] as? String ?? (label.prefix(1).uppercased() + label.dropFirst())
            
            // Extract all install paths from foundInstalls.
            let foundInstalls = dict["foundInstalls"] as? [[String: Any]] ?? []
            let installPaths = foundInstalls.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
            
            // Determine whether all known install paths are in user space.
            let allUserSpace = !installPaths.isEmpty && installPaths.allSatisfy { $0.hasPrefix("/Users/") }
            
            let status: String
            if allUserSpace && ignoreUserSpace {
                // IgnoreAppsInHomeFolder = true — patcher will never update this app.
                status = "userSpace"
            } else if dict["updateStatus"] as? String == "delayed" {
                // Held back by UpdateDelayDays — not surfaced to the user until the delay ends.
                status = "upToDate"
            } else {
                status = dict["updateStatus"] as? String ?? "unknown"
            }
            
            // Mirror stage phase (and PatcherMenu's pending downloads): skip throttled,
            // stage-broken, and apply-broken-at-this-version labels.
            let isStageSkipped: Bool
            if status == "updateRequired" {
                let availableVersion = dict["appNewVersion"] as? String ?? ""
                if stageBrokenLabels.contains(label) {
                    isStageSkipped = true
                } else if let brokenVersion = applyBrokenVersions[label],
                          availableVersion == brokenVersion || availableVersion.isEmpty {
                    isStageSkipped = true
                } else {
                    isStageSkipped = isVersionMismatchThrottled(label: label, currentAppNewVersion: availableVersion)
                }
            } else {
                isStageSkipped = false
            }
            
            let meta = loadManagedAppMetadata(for: label)
            result.append(ManagedApp(
                id:             label,
                displayName:    name,
                updateStatus:   status,
                iconURL:        resolveIconURL(for: label),
                installPaths:   installPaths,
                publisher:      meta.publisher,
                appDescription: meta.description,
                keywords:       meta.keywords,
                category:       meta.category,
                isStageSkipped: isStageSkipped,
                installedVersion: (dict["installedVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                availableVersion: (dict["appNewVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ))
        }
        
        return result.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
    
    /// Loads publisher, description, keywords, and category for a label from local
    /// managed metadata or the synced metadata repo. No remote fetch — these are
    /// installed apps and the fields are only needed for search.
    private func loadManagedAppMetadata(for label: String) -> (publisher: String?, description: String?, keywords: [String], category: String?) {
        let langCode = Locale.preferredLanguages.first?.components(separatedBy: "-").first ?? "en"
        let bases = [
            AppConstants.managedMetadataFolderURL,
            AppConstants.installomatorMetadataFolderURL.appendingPathComponent("Metadata")
        ]
        for base in bases {
            let candidates: [URL] = langCode == "en"
            ? [base.appendingPathComponent("\(label).plist")]
            : [base.appendingPathComponent("\(langCode)/\(label).plist"),
               base.appendingPathComponent("\(label).plist")]
            for url in candidates {
                guard FileManager.default.fileExists(atPath: url.path),
                      let data = try? Data(contentsOf: url),
                      let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { continue }
                let kw = (dict["Keywords"] as? String ?? "")
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                return (
                    publisher:   dict["Publisher"]   as? String,
                    description: dict["Description"] as? String,
                    keywords:    kw,
                    category:    dict["Category"]    as? String
                )
            }
        }
        return (nil, nil, [], nil)
    }
    
    private func buildUpdateHistory() -> [HistoryEntry] {
        let cacheURL = AppConstants.patcherCacheFolderURL
        guard let subdirs = try? FileManager.default.contentsOfDirectory(
            at: cacheURL, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return [] }
        
        let iso = ISO8601DateFormatter()
        var result: [HistoryEntry] = []
        
        for dir in subdirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let label = dir.lastPathComponent
            let historyURL = dir.appendingPathComponent("history.json")
            guard let data = try? Data(contentsOf: historyURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawEvents = json["events"] as? [[String: Any]]
            else { continue }
            
            let name    = resolveDisplayName(for: label)
            let icon    = resolveIconURL(for: label)
            var pending = false
            
            for raw in rawEvents {
                guard let type = raw["type"] as? String,
                      let dateStr = raw["date"] as? String,
                      let date = iso.date(from: dateStr)
                else { continue }
                
                switch type {
                case "selfServiceInstall":
                    pending = true
                case "applied":
                    result.append(HistoryEntry(
                        label: label, displayName: name, date: date,
                        eventType: pending ? "selfService" : "applied",
                        fromVersion: raw["fromVersion"] as? String,
                        toVersion:   raw["toVersion"]   as? String,
                        iconURL: icon
                    ))
                    pending = false
                case "rolledBack":
                    result.append(HistoryEntry(
                        label: label, displayName: name, date: date,
                        eventType: "rolledBack",
                        fromVersion: raw["fromVersion"] as? String,
                        toVersion:   raw["toVersion"]   as? String,
                        iconURL: icon
                    ))
                case "discovered":
                    result.append(HistoryEntry(
                        label: label, displayName: name, date: date,
                        eventType: "discovered",
                        fromVersion: nil,
                        toVersion: raw["installedVersion"] as? String,
                        iconURL: icon
                    ))
                default:
                    break
                }
            }
        }
        
        return result.sorted { $0.date > $1.date }
    }
    
}
