//
//  PatcherCore.swift
//  patcher
//
//  Created by Gil Burns on 3/9/25.
//

import Foundation
import ArgumentParser
import Security
import IOKit.pwr_mgt

/// Set by the SIGTERM handler (main.swift) and checked between installations in the
/// apply loop. Written once on the GCD signal-handler thread; read periodically on the
/// main thread — the benign race is intentional: at worst one extra item starts before
/// the flag is seen.
nonisolated(unsafe) var shutdownRequested = false

/// Labels whose package runInstaller refused because it installs Third Party Patcher
/// itself (see packageInstallsSelf). The apply loop marks that version broken at once
/// instead of counting toward the failure threshold. Apply runs on one thread.
nonisolated(unsafe) var refusedSelfPackageLabels: Set<String> = []

// MARK: - Idle Sleep Prevention

/// Holds a PreventUserIdleSystemSleep power assertion until released.
/// Long label runs (scan, check, stage) otherwise stall whenever the Mac idle-sleeps:
/// a 30-second label timeout can stretch to 25+ minutes of wall-clock time, and network
/// calls interrupted by sleep get the label wrongly recorded as broken.
/// Only idle sleep is blocked — lid close, the Apple menu and low battery still sleep the Mac.
final class IdleSleepAssertion {
    private var assertionID = IOPMAssertionID(0)
    private var held = false
    private let reason: String

    init(reason: String) {
        self.reason = reason
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Third Party Patcher: \(reason)" as CFString,
            &assertionID
        )
        held = (result == kIOReturnSuccess)
        if held {
            Logger.log("☕ Preventing idle sleep during \(reason)")
        } else {
            Logger.log("⚠️ Could not create idle-sleep assertion for \(reason) (IOReturn \(result)) — continuing without it")
        }
    }

    func release() {
        guard held else { return }
        IOPMAssertionRelease(assertionID)
        held = false
        Logger.verbose("☕ Released idle-sleep assertion for \(reason)")
    }

    deinit { release() }
}

// MARK: - Setup Folders
func configureLogging() {
    Logger.isVerbose = Preferences().logVerbose
}

func setupApplicationSupportFolders(quiet: Bool = false) {
    if !quiet { Logger.log("Checking for and creating application support folders...") }
    let folders = [
        AppConstants.patcherFolderURL.path,
        AppConstants.patcherCacheFolderURL.path,
        AppConstants.patcherConfigFolderURL.path,
        AppConstants.patcherNotificationQueueFolderURL.path,
        AppConstants.patcherNotificationResponseFolderURL.path,
        AppConstants.patcherDiscoveredFolderURL.path,
        AppConstants.installomatorFolderURL.path,
        AppConstants.managedLabelsFolderURL.path,
        AppConstants.managedIconsFolderURL.path,
        AppConstants.managedMetadataFolderURL.path,
        AppConstants.patcherScannedFolderURL.path,
        AppConstants.removalIdentitiesFolderURL.path,
        AppConstants.rollbackFolderURL.path,
        AppConstants.patcherTempFolderURL.path
    ]
    
    // Create required folders if they don't exist
    for folder in folders {
        if !FileManager.default.fileExists(atPath: folder) {
            do {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [
                    .posixPermissions: 0o755,
                    .ownerAccountID: NSNumber(value: 0),
                    .groupOwnerAccountID: NSNumber(value: 0)
                ])
                if quiet { Logger.verbose("Created folder: \(folder)") } else { Logger.log("Created folder: \(folder)") }
            } catch {
                Logger.log("Failed to create folder: \(folder), error: \(error)")
            }
        }
    }

    // Render the composed dialog icon up front, not only when a window first opens:
    // PatcherMenu and Available Software run as the user and can only read it, so it
    // has to exist (in its current design version) before they look for it.
    if getuid() == 0 { _ = composedComputerIcon() }
}

// MARK: - Repair Permissions

func repairPermissions() {
    let root = AppConstants.patcherFolderURL
    let fm = FileManager.default

    guard fm.fileExists(atPath: root.path) else {
        Logger.log("❌ Patcher data folder not found: \(root.path)")
        return
    }

    Logger.log("🔧 Repairing ownership and permissions under \(root.path)…")

    var fixedCount = 0
    var errorCount = 0

    func applyAttributes(to url: URL, isDirectory: Bool) {
        let mode: Int = isDirectory ? 0o755 : 0o644
        do {
            try fm.setAttributes([
                .posixPermissions: mode,
                .ownerAccountID: NSNumber(value: 0),
                .groupOwnerAccountID: NSNumber(value: 0)
            ], ofItemAtPath: url.path)
            Logger.verbose("  \(isDirectory ? "755" : "644") root:wheel  \(url.path)")
            fixedCount += 1
        } catch {
            Logger.log("⚠️ Could not repair \(url.lastPathComponent): \(error.localizedDescription)")
            errorCount += 1
        }
    }

    // Apply to the root folder itself
    applyAttributes(to: root, isDirectory: true)

    guard let enumerator = fm.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: []
    ) else {
        Logger.log("❌ Failed to enumerate \(root.path)")
        return
    }

    for case let url as URL in enumerator {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        applyAttributes(to: url, isDirectory: isDir)
    }

    if errorCount == 0 {
        Logger.log("✅ Repair complete — \(fixedCount) items set to root:wheel (dirs 755, files 644).")
    } else {
        Logger.log("⚠️ Repair complete — \(fixedCount) items updated, \(errorCount) errors.")
    }
}

// MARK: - Installomator Labels Setup
func setupInstallomatorLabels() {
    // Check if Installomator labels exist
    Logger.log("Checking for Installomator labels...")
    if !FileManager.default.fileExists(atPath: AppConstants.installomatorLabelsFolderURL.path) {
        Logger.log("Installomator labels not found. Downloading...")
        let dispatchGroup = DispatchGroup()
        
        dispatchGroup.enter()
        installomatorUpdate {
            dispatchGroup.leave()
        }
        
        // **Wait here before exiting function**
        dispatchGroup.wait()
    }
    Logger.log("Installomator labels are set up.")
}

// MARK: - Installomator Update
func installomatorUpdate(completion: @escaping () -> Void) {
    switch InstallomatorLabels.currentDecision() {
    case .upToDate(let reason):
        Logger.log("Installomator labels are up to date: \(reason)")
        completion()
    case .download(let reason):
        Logger.log("Updating Installomator labels: \(reason)")
        InstallomatorLabels.installInstallomatorLabels(trackerSHA256: LabelTracker.upstreamLabelsSHA256) { _, message in
            Logger.log(message)
            completion()
        }
    }
}

// MARK: - Environment
func logEnvironmentVariables() {
    
    let sysInfo = getEnvironmentVars()
    Logger.verbose("📦 Environment variables:")
    
    for (key, value) in sysInfo {
        Logger.verbose("\(key): \(value)")
    }
}

/// MARK: - Progress pre-count helpers

/// Returns the number of label files that scan will process (for progress bar sizing).
func countScanLabels() -> Int { buildLabelFileList().count }

/// Returns the number of scanned plists (uninstalled labels eligible for light scan).
func countLightScanLabels() -> Int {
    (try? FileManager.default.contentsOfDirectory(
        at: AppConstants.patcherScannedFolderURL, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "plist" }.count) ?? 0
}

/// Returns the number of discovered plists that check will process (for progress bar sizing).
func countCheckLabels() -> Int {
    (try? FileManager.default.contentsOfDirectory(
        at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "plist" }.count) ?? 0
}

/// Returns the number of discovered plists with updateStatus == "updateRequired".
func countPendingUpdates() -> Int {
    let fm = FileManager.default
    guard let plists = try? fm.contentsOfDirectory(
        at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil
    ) else { return 0 }

    let prefs = Preferences()
    let stageBroken = Set(loadStageBrokenState().labels)
    let applyBrokenVersions = loadApplyBrokenState().brokenVersions
    let ignoreHomeFolder = prefs.ignoreAppsInHomeFolder
    let throttleDays = prefs.versionMismatchThrottleDays

    // Load staged labels so we don't double-count items already downloaded
    let stagedLabels = Set(StagedCache.entries().map(\.label))
    let heldLabels = rollbackHeldLabels(prefs: prefs)

    return plists.filter { $0.pathExtension == "plist" }.filter { url in
        let label = url.deletingPathExtension().lastPathComponent
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let status = dict["updateStatus"] as? String, status == "updateRequired"
        else { return false }

        guard !stagedLabels.contains(label) else { return false }
        guard !stageBroken.contains(label) else { return false }
        guard !heldLabels.contains(label) else { return false }

        let appNewVersion = dict["appNewVersion"] as? String ?? ""

        if let brokenVersion = applyBrokenVersions[label],
           appNewVersion == brokenVersion || appNewVersion.isEmpty { return false }

        if ignoreHomeFolder,
           let foundInstalls = dict["foundInstalls"] as? [[String: Any]],
           !foundInstalls.isEmpty,
           foundInstalls.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) { return false }

        if unknownVersionThrottleActive(label: label, intervalDays: throttleDays, currentAppNewVersion: appNewVersion) { return false }

        return true
    }.count
}

/// Returns the number of discovered apps that will actually be downloaded in the next stage run.
/// Mirrors the skip logic in downloadAndStageUpdates exactly so the count matches what the loop processes.
func countStageableUpdates() -> Int {
    let fm = FileManager.default
    guard let plists = try? fm.contentsOfDirectory(
        at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil
    ) else { return 0 }

    let prefs = Preferences()
    let stageBroken = Set(loadStageBrokenState().labels)
    let applyBrokenVersions = loadApplyBrokenState().brokenVersions
    let ignoreHomeFolder = prefs.ignoreAppsInHomeFolder
    let ignoreUnknown = prefs.ignoreUnknownVersionLabels
    let unknownThrottleDays = prefs.unknownVersionCheckIntervalDays
    let versionMismatchThrottleDays = prefs.versionMismatchThrottleDays
    let heldLabels = rollbackHeldLabels(prefs: prefs)

    return plists.filter { $0.pathExtension == "plist" }.filter { url in
        let label = url.deletingPathExtension().lastPathComponent
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let status = dict["updateStatus"] as? String,
              status == UpdateStatus.updateRequired.rawValue || status == UpdateStatus.unknown.rawValue
        else { return false }

        guard !stageBroken.contains(label) else { return false }
        guard !heldLabels.contains(label) else { return false }

        let appNewVersion   = dict["appNewVersion"] as? String ?? ""
        let downloadURLStr  = dict["downloadURL"]   as? String ?? ""

        if let brokenVersion = applyBrokenVersions[label],
           appNewVersion == brokenVersion || appNewVersion.isEmpty { return false }

        // Mirror the main loop's already-staged check exactly: version AND URL must match.
        // A broad "has any stagedTimestamp" check is wrong — the cache may hold an older
        // staging whose version differs from the current appNewVersion, and the main loop
        // would re-download it while the broad check would exclude it from the count.
        if StagedCache.isStaged(label: label, appNewVersion: appNewVersion, downloadURL: downloadURLStr) { return false }

        if status == UpdateStatus.unknown.rawValue {
            if ignoreUnknown { return false }
            if unknownVersionThrottleActive(label: label, intervalDays: unknownThrottleDays) { return false }
        }

        if status == UpdateStatus.updateRequired.rawValue,
           unknownVersionThrottleActive(label: label, intervalDays: versionMismatchThrottleDays,
                                        currentAppNewVersion: appNewVersion) { return false }

        if ignoreHomeFolder,
           let foundInstalls = dict["foundInstalls"] as? [[String: Any]],
           !foundInstalls.isEmpty,
           foundInstalls.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) { return false }

        return true
    }.count
}

// MARK: - Start Scanning
/// Scans labels and writes their discovered or scanned plists.
/// Returns false when no label files were available, so nothing was scanned.
///
/// - Parameter changedLabelsOnly: run only the labels added or changed since the last
///   scan (see `LabelManifest`), plus labels no scan has evaluated yet, such as one that is
///   no longer ignored as a duplicate. Removed labels' plists are cleaned up, and the
///   broken list carries over except for labels that changed. Falls back to every label
///   when the last scan's labels aren't known or can't be compared.
@discardableResult
func scanAppsForUpdates(changedLabelsOnly: Bool = false, progressHandler: ((Int, Int, String) -> Void)? = nil) -> Bool {
    let scanStart = Date()
    let iso = ISO8601DateFormatter()
    Logger.log("🔍 Scan started at \(iso.string(from: scanStart))")
    let sleepAssertion = IdleSleepAssertion(reason: "scan")
    defer { sleepAssertion.release() }

    let preferences = Preferences()
    Logger.log("📋 Preferences source: \(preferences.source)")

    // Retrieve and filter ".sh" files, merging managed label overrides/additions
    let shFiles = buildLabelFileList()
    let allLabelNames = shFiles.map { $0.deletingPathExtension().lastPathComponent }

    let ignoredPatterns = buildIgnoredPatterns(allLabels: allLabelNames, preferences: preferences)
    if !ignoredPatterns.isEmpty {
        Logger.log("⏭️ Ignored label patterns: \(ignoredPatterns.joined(separator: ", "))")
    }
    LabelTracker.preload()

    let requiredLabels = Set(preferences.requiredLabels)
    if !requiredLabels.isEmpty {
        Logger.log("⭐ Required labels: \(requiredLabels.sorted().joined(separator: ", "))")
    }

    // Load Installomator version and previously broken labels
    let currentInstallomatorVersion = loadEffectiveLabelsVersion()
    Logger.log("📦 Labels version: \(currentInstallomatorVersion)")

    let previousBrokenState = loadPreviousBrokenState()

    // The label files this scan runs against, saved at the end for the next changed-labels scan.
    let currentLabelHashes = LabelManifest.hashes(of: shFiles)
    // Label files that can't work are skipped, not run, so they're never marked broken.
    var invalidLabels = LabelValidation.problems(files: shFiles)
    let managedVersion = loadManagedLabelsVersion()
    var changes: (added: Set<String>, changed: Set<String>, removed: Set<String>)?
    if changedLabelsOnly {
        switch LabelManifest.plan(previous: LabelManifest.load(), current: currentLabelHashes,
                                  managedVersion: managedVersion,
                                  installomatorLabelsEnabled: !preferences.installomatorLabelsDisable,
                                  brokenListVersion: previousBrokenState.installomatorVersion) {
        case .changes(let added, let changed, let removed):
            changes = (added, changed, removed)
        case .fullScan(let reason):
            Logger.log("ℹ️ Changed-labels scan: \(reason) — scanning every label instead.")
        }
    }

    // A changed-labels scan keeps the last scan's broken list, which belongs to the labels
    // it ran against, but retries labels whose files changed since.
    let brokenAutoSkip: Set<String>
    if let changes {
        brokenAutoSkip = Set(previousBrokenState.labels).subtracting(changes.changed)
            .subtracting(invalidLabels.keys)
    } else {
        brokenAutoSkip = carriedScanBrokenLabels(previousBrokenState, currentVersion: currentInstallomatorVersion)
            .subtracting(invalidLabels.keys)
    }
    if !brokenAutoSkip.isEmpty {
        Logger.log("⚠️ Auto-skipping \(brokenAutoSkip.count) label(s) broken in version \(currentInstallomatorVersion): \(brokenAutoSkip.sorted().joined(separator: ", "))")
    }

    guard !shFiles.isEmpty else {
        Logger.log("❌ No label files found — nothing to scan. Add managed labels or enable Installomator labels.")
        return false
    }

    func isIgnored(_ label: String) -> Bool {
        !ignoredPatterns.isEmpty && labelIsIgnored(label, patterns: ignoredPatterns) && !requiredLabels.contains(label)
    }

    var filesToScan = shFiles
    if let changes {
        // Labels no scan has evaluated: neither discovered nor scanned, and not ignored,
        // broken or waiting out the GitHub rate limit.
        let fm = FileManager.default
        let deferred = Set(GitHubRateLimit.loadDeferral().labels)
        let unevaluated = Set(allLabelNames).subtracting(changes.added).subtracting(changes.changed).filter { label in
            !isIgnored(label) && !brokenAutoSkip.contains(label) && !deferred.contains(label)
                && invalidLabels[label] == nil
                && !fm.fileExists(atPath: AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist").path)
                && !fm.fileExists(atPath: AppConstants.patcherScannedFolderURL.appendingPathComponent("\(label).plist").path)
        }
        let targets = changes.added.union(changes.changed).union(unevaluated)
        filesToScan = shFiles.filter { targets.contains($0.deletingPathExtension().lastPathComponent) }

        Logger.log("🔍 Changed-labels scan: \(changes.added.count) added, \(changes.changed.count) changed, \(changes.removed.count) removed, \(unevaluated.count) not yet evaluated")
        for (title, labels) in [("Added", changes.added), ("Changed", changes.changed),
                                ("Removed", changes.removed), ("Not yet evaluated", unevaluated)] where !labels.isEmpty {
            Logger.log("   \(title): \(labels.sorted().joined(separator: ", "))")
        }
        for label in changes.removed.sorted() {
            removeDiscoveredPlistIfPresent(label: label)
            removeScannedPlistIfPresent(label: label)
            removeStagedInstallFileIfPresent(label: label)
        }
        // Labels that are ignored now, for instance as the duplicate of an added label.
        // A full scan does the same for every ignored label.
        for label in allLabelNames where !targets.contains(label) && isIgnored(label) {
            removeDiscoveredPlistIfPresent(label: label)
            removeStagedInstallFileIfPresent(label: label)
        }
    }

    let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)!.path

    var scannedCount = 0
    var ignoredCount = 0
    var brokenSkippedCount = 0
    var invalidSkippedCount = 0
    var newlyBrokenLabels: [String] = []
    var trackerResolvedLabels: [String] = []
    var brokenRetriedLabels: Set<String> = []
    var recoveredLabels: Set<String> = []
    var gitHubDeferredLabels: Set<String> = []
    var gitHubFallbackLabels: [String] = []
    var resolvedLabels: Set<String> = []

    if let reset = GitHubRateLimit.resetDate() {
        let time = DateFormatter.localizedString(from: reset, dateStyle: .none, timeStyle: .short)
        Logger.log("⏳ GitHub API rate limit in effect until \(time) — api.github.com calls will be skipped; affected labels are deferred.")
    }

    // Iterate through each script file
    for fileURL in filesToScan {
        let label = fileURL.deletingPathExtension().lastPathComponent

        if !ignoredPatterns.isEmpty && labelIsIgnored(label, patterns: ignoredPatterns) {
            if requiredLabels.contains(label) {
                Logger.log("⭐ \(label) is required — overriding ignored pattern")
            } else {
                Logger.log("⏭️ Ignoring label: \(label)")
                ignoredCount += 1
                removeDiscoveredPlistIfPresent(label: label)
                removeStagedInstallFileIfPresent(label: label)
                continue
            }
        }

        if let problem = invalidLabels[label] {
            Logger.log("--------------------------------------------------")
            logInvalidLabel(label, fileURL: fileURL, problem: problem)
            invalidSkippedCount += 1
            removeDiscoveredPlistIfPresent(label: label)
            removeScannedPlistIfPresent(label: label)
            removeStagedInstallFileIfPresent(label: label)
            continue
        }

        if brokenAutoSkip.contains(label) {
            if requiredLabels.contains(label) {
                Logger.log("⭐ \(label) is required — overriding broken-skip")
            } else if LabelTracker.shouldRetryBrokenLabel(label) {
                Logger.log("--------------------------------------------------")
                Logger.log("🔁 \(label) is on the broken list, but Installomator-Tracker resolves it — retrying")
                brokenRetriedLabels.insert(label)
            } else {
                Logger.log("--------------------------------------------------")
                Logger.log("⚠️ Skipping previously broken label: \(label)")
                brokenSkippedCount += 1
                removeDiscoveredPlistIfPresent(label: label)
                removeStagedInstallFileIfPresent(label: label)
                continue
            }
        }

        scannedCount += 1
        progressHandler?(scannedCount, filesToScan.count, label)
        Logger.log("--------------------------------------------------")
        Logger.log("📜 Processing script: \(fileURL.lastPathComponent)")

        // Re-write process_label.sh if it was removed while the scan was in progress.
        if !FileManager.default.fileExists(atPath: scriptPath) {
            Logger.log("⚠️ process_label.sh disappeared — re-writing.")
            guard ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh) != nil else {
                Logger.log("❌ Failed to re-write process_label.sh — aborting scan.")
                break
            }
        }

        // Run the script (falling back to Installomator-Tracker values if it fails).
        // A result the GitHub API rate limit left incomplete is retried later instead
        // of being marked broken or written over the last good result.
        let resolution = runLabel(label: label, labelFileURL: fileURL, scriptPath: scriptPath, useTracker: true)
        // The file changed since it was checked above and is invalid now.
        if let problem = resolution.invalidReason {
            invalidLabels[label] = problem
            invalidSkippedCount += 1
            continue
        }
        if resolution.deferredByGitHubRateLimit {
            logGitHubDeferral(label)
            gitHubDeferredLabels.insert(label)
            continue
        }
        // Hit the limit but still came back complete — the github.com release-page
        // fallback (or a non-API source) did the work.
        if resolution.gitHubThrottled { gitHubFallbackLabels.append(label) }
        guard let jsonDict = resolution.output else {
            if !brokenRetriedLabels.contains(label) { newlyBrokenLabels.append(label) }
            continue
        }
        if jsonDict["resolvedVia"] as? String == "tracker" { trackerResolvedLabels.append(label) }
        if brokenRetriedLabels.contains(label) { recoveredLabels.insert(label) }
        resolvedLabels.insert(label)

        // Now we have jsonDict containing parsed output from the script
        processScriptData(jsonDict)
    }

    // Build the persistent broken label list:
    // - Same Installomator version: carry forward skipped labels and merge any newly broken ones,
    //   minus broken labels that were retried and resolved this time
    // - New Installomator version: carry forward only labels whose file is unchanged
    // - Changed-labels scan: carry forward, minus labels removed or resolved this time
    let updatedBrokenLabels: [String]
    if let changes {
        updatedBrokenLabels = Set(previousBrokenState.labels).subtracting(changes.removed)
            .subtracting(resolvedLabels).union(newlyBrokenLabels)
            .subtracting(invalidLabels.keys).sorted()
    } else {
        updatedBrokenLabels = Array(brokenAutoSkip.union(newlyBrokenLabels)
            .subtracting(recoveredLabels).subtracting(invalidLabels.keys)).sorted()
    }

    let scanEnd = Date()
    let duration = scanEnd.timeIntervalSince(scanStart)
    Logger.log("✅ \(changes == nil ? "Scan" : "Changed-labels scan") complete — \(scannedCount) scanned, \(ignoredCount) ignored, \(brokenSkippedCount) broken-skipped, \(invalidSkippedCount) invalid, \(newlyBrokenLabels.count) newly broken, \(trackerResolvedLabels.count) via tracker, \(recoveredLabels.count) of \(brokenRetriedLabels.count) broken retried recovered, \(gitHubDeferredLabels.count) deferred by GitHub rate limit, \(gitHubFallbackLabels.count) resolved despite GitHub rate limit, \(String(format: "%.2f", duration))s")
    if !newlyBrokenLabels.isEmpty {
        Logger.log("⚠️ Newly broken labels: \(newlyBrokenLabels.joined(separator: ", "))")
    }
    if !trackerResolvedLabels.isEmpty {
        Logger.log("🛰️ Resolved via Installomator-Tracker: \(trackerResolvedLabels.joined(separator: ", "))")
    }
    if !gitHubFallbackLabels.isEmpty {
        Logger.log("⏳ Resolved despite the GitHub API rate limit: \(gitHubFallbackLabels.joined(separator: ", "))")
    }
    if !recoveredLabels.isEmpty {
        Logger.log("🔁 Recovered from the broken list: \(recoveredLabels.sorted().joined(separator: ", "))")
    }
    if !updatedBrokenLabels.isEmpty {
        Logger.log("📋 Cumulative broken labels (\(updatedBrokenLabels.count)): \(updatedBrokenLabels.joined(separator: ", "))")
    }
    if !invalidLabels.isEmpty {
        Logger.log("🚫 Invalid labels (\(invalidLabels.count)): \(invalidLabels.keys.sorted().joined(separator: ", "))")
    }

    defer {
        LabelManifest(managedVersion: managedVersion,
                      installomatorLabelsEnabled: !preferences.installomatorLabelsDisable,
                      labelsVersion: currentInstallomatorVersion,
                      labels: currentLabelHashes).save()
    }

    if changes != nil {
        let scannedLabels = Set(filesToScan.map { $0.deletingPathExtension().lastPathComponent })
        updateConfigJSON([
            "lastScanChangedStart": iso.string(from: scanStart),
            "lastScanChangedEnd": iso.string(from: scanEnd),
            "lastScanChangedDurationSeconds": duration,
            "lastScanChangedLabels": scannedLabels.sorted(),
            // The broken list now belongs to these labels.
            "lastScanFullInstallomatorVersion": currentInstallomatorVersion,
            "lastScanBrokenLabels": updatedBrokenLabels,
            "invalidLabels": invalidLabels
        ])
        saveGitHubDeferral(deferred: gitHubDeferredLabels, attempted: scannedLabels)
        return true
    }

    updateConfigJSON([
        "lastScanFullStart": iso.string(from: scanStart),
        "lastScanFullEnd": iso.string(from: scanEnd),
        "lastScanFullDurationSeconds": duration,
        "lastScanFullInstallomatorVersion": currentInstallomatorVersion,
        "lastScanFullLabelCount": scannedCount,
        "lastScanFullIgnoredCount": ignoredCount,
        "lastScanFullBrokenSkippedCount": brokenSkippedCount,
        "lastScanFullTrackerResolvedLabels": trackerResolvedLabels.sorted(),
        "lastScanFullBrokenRecoveredLabels": recoveredLabels.sorted(),
        "lastScanBrokenLabels": updatedBrokenLabels,
        "invalidLabels": invalidLabels
    ])
    // The scan attempted every label, so its deferrals replace any earlier list.
    saveGitHubDeferral(deferred: gitHubDeferredLabels, attempted: [], replace: true)
    return true
}

// MARK: - Scan Single Label (used by EnsureTool)

// MARK: - Light Scan

/// Lightweight discovery pass over previously-uninstalled labels.
/// Reads each <label>.plist from the Scanned folder, performs the same local
/// install check (app path / pkg receipt) as the full scan — no label scripts,
/// no network requests — and calls scanSingleLabel only for labels now found installed.
func checkScannedAppsForInstall() {
    let fm = FileManager.default
    guard let plistURLs = (try? fm.contentsOfDirectory(
        at: AppConstants.patcherScannedFolderURL, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "plist" }), !plistURLs.isEmpty else {
        Logger.log("ℹ️ Light scan: no uninstalled labels to check.")
        return
    }

    Logger.log("🔍 Light scan: checking \(plistURLs.count) uninstalled label(s) for new installs…")
    var checkedCount  = 0
    var newlyFound: [String] = []

    for plistURL in plistURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        let label = plistURL.deletingPathExtension().lastPathComponent
        checkedCount += 1

        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else {
            Logger.log("⚠️ Light scan: failed to read scanned plist for '\(label)' — skipping.")
            continue
        }

        guard let version = lightScanDetectInstall(plist: plist, label: label) else { continue }

        Logger.log("✅ Light scan: '\(label)' is now installed (v\(version)) — running full label scan…")
        scanSingleLabel(label)
        newlyFound.append(label)
    }

    if newlyFound.isEmpty {
        Logger.log("🔍 Light scan complete: \(checkedCount) checked, nothing newly installed.")
    } else {
        Logger.log("🔍 Light scan complete: \(checkedCount) checked, \(newlyFound.count) newly installed: \(newlyFound.joined(separator: ", "))")
    }
}

/// Checks whether the app or package described by a cached scanned plist is currently installed.
/// Mirrors the install-detection logic in processScriptData without re-running any label scripts.
/// Returns the installed version string, or nil if the app/pkg is still not present.
private func lightScanDetectInstall(plist: [String: Any], label: String) -> String? {
    let packageID  = plist["packageID"]  as? String ?? ""
    let appName    = plist["appName"]    as? String ?? ""
    let name       = plist["name"]       as? String ?? ""
    let versionKey = plist["versionKey"] as? String
    let targetDir  = plist["targetDir"]  as? String
    let type       = plist["type"]       as? String ?? ""

    if !packageID.isEmpty {
        return getPackageVersion(packageID: packageID)
    }
    let appWithExtension = appName.isEmpty ? "\(name).app" : appName
    return getApplicationVersion(appWithExtension: appWithExtension,
                                  versionKey: versionKey,
                                  targetDir: targetDir,
                                  expectedTeamID: isPkgInstallerType(type) ? nil : plist["expectedTeamID"] as? String)?.first?.version
}

// MARK: - Scan Single Label (used by EnsureTool and Light Scan)

/// Evaluates one Installomator label and writes its discovered plist.
/// Does NOT update scan-phase config.json stats or touch the broken-label list.
/// Returns true if the label was found, run, and processed without error.
@discardableResult
func scanSingleLabel(_ labelName: String, bypassUpdateDelay: Bool = false) -> Bool {
    // Removal labels in remove mode are never patched — not by the light scan, the
    // Applications folder watcher, or a self-service install.
    if Preferences().removalLabelsExcludedFromPatching.contains(labelName) {
        Logger.log("⛔ scanSingleLabel: '\(labelName)' is listed in RemovalLabels — not scanning it for patching")
        return false
    }
    guard let labelFileURL = resolveLabel(name: labelName) else {
        Logger.log("❌ scanSingleLabel: no label file found for '\(labelName)'")
        return false
    }

    guard let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path else {
        Logger.log("❌ scanSingleLabel: failed to write process script")
        return false
    }

    Logger.log("📜 scanSingleLabel: processing '\(labelName)'")

    guard let jsonDict = resolveLabelOutput(label: labelName, labelFileURL: labelFileURL, scriptPath: scriptPath,
                                            useTracker: true) else {
        Logger.log("❌ scanSingleLabel: '\(labelName)' could not be resolved")
        return false
    }

    processScriptData(jsonDict, forceInstall: true, bypassUpdateDelay: bypassUpdateDelay)
    return true
}


/// MARK: - Check Discovered Apps
func checkDiscoveredAppsForUpdates(progressHandler: ((Int, Int, String, String) -> Void)? = nil) {
    let checkStart = Date()
    let iso = ISO8601DateFormatter()
    Logger.log("🔎 Update check started at \(iso.string(from: checkStart))")
    let sleepAssertion = IdleSleepAssertion(reason: "update check")
    defer { sleepAssertion.release() }

    let preferences = Preferences()
    Logger.log("📋 Preferences source: \(preferences.source)")

    let allLabelNames = buildLabelFileList().map { $0.deletingPathExtension().lastPathComponent }

    let ignoredPatterns = buildIgnoredPatterns(allLabels: allLabelNames, preferences: preferences)
    if !ignoredPatterns.isEmpty {
        Logger.log("⏭️ Ignored label patterns: \(ignoredPatterns.joined(separator: ", "))")
    }

    let requiredLabels = Set(preferences.requiredLabels)
    if !requiredLabels.isEmpty {
        Logger.log("⭐ Required labels: \(requiredLabels.sorted().joined(separator: ", "))")
    }

    let currentInstallomatorVersion = loadEffectiveLabelsVersion()
    Logger.log("📦 Labels version: \(currentInstallomatorVersion)")

    let previousBrokenState = loadPreviousBrokenState()
    let brokenAutoSkip = carriedScanBrokenLabels(previousBrokenState, currentVersion: currentInstallomatorVersion)
    if !brokenAutoSkip.isEmpty {
        Logger.log("⚠️ Auto-skipping \(brokenAutoSkip.count) label(s) broken in version \(currentInstallomatorVersion): \(brokenAutoSkip.sorted().joined(separator: ", "))")
    }

    let discoveredFolderURL = AppConstants.patcherDiscoveredFolderURL
    let fileManager = FileManager.default

    do {
        // Derive label list from previously discovered plists
        let discoveredLabels = try fileManager.contentsOfDirectory(at: discoveredFolderURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()

        guard !discoveredLabels.isEmpty else {
            Logger.log("ℹ️ No previously discovered apps found — run 'patcher scan' first.")
            return
        }

        Logger.log("📋 \(discoveredLabels.count) previously discovered label(s) to check.")

        let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)!.path

        var checkedCount = 0
        var ignoredCount = 0
        var brokenSkippedCount = 0
        var newlyBrokenLabels: [String] = []
        var trackerResolvedLabels: [String] = []
        var brokenRetriedLabels: Set<String> = []
        var recoveredLabels: Set<String> = []
        var gitHubDeferredLabels: Set<String> = []
        var gitHubAttemptedLabels: Set<String> = []
        var invalidFound: [String: String] = [:]
        var gitHubFallbackLabels: [String] = []

        for label in discoveredLabels {
            if !ignoredPatterns.isEmpty && labelIsIgnored(label, patterns: ignoredPatterns) {
                if requiredLabels.contains(label) {
                    Logger.log("⭐ \(label) is required — overriding ignored pattern")
                } else {
                    Logger.log("⏭️ Ignoring label: \(label)")
                    ignoredCount += 1
                    removeDiscoveredPlistIfPresent(label: label)
                    removeScannedPlistIfPresent(label: label)
                    removeStagedInstallFileIfPresent(label: label)
                    continue
                }
            }

            if brokenAutoSkip.contains(label) {
                if requiredLabels.contains(label) {
                    Logger.log("⭐ \(label) is required — overriding broken-skip")
                } else if LabelTracker.shouldRetryBrokenLabel(label) {
                    Logger.log("--------------------------------------------------")
                    Logger.log("🔁 \(label) is on the broken list, but Installomator-Tracker resolves it — retrying")
                    brokenRetriedLabels.insert(label)
                } else {
                    Logger.log("--------------------------------------------------")
                    Logger.log("⚠️ Skipping previously broken label: \(label)")
                    removeDiscoveredPlistIfPresent(label: label)
                    removeScannedPlistIfPresent(label: label)
                    removeStagedInstallFileIfPresent(label: label)
                    brokenSkippedCount += 1
                    continue
                }
            }

            guard let labelFileURL = resolveLabel(name: label) else {
                Logger.log("⚠️ Label file not found for discovered app '\(label)' — removing discovered plist.")
                removeDiscoveredPlistIfPresent(label: label)
                removeScannedPlistIfPresent(label: label)
                removeStagedInstallFileIfPresent(label: label)
                continue
            }

            checkedCount += 1
            let displayName: String = {
                let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
                if let data = try? Data(contentsOf: plistURL),
                   let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let name = dict["name"] as? String, !name.isEmpty { return name }
                return label
            }()
            progressHandler?(checkedCount, discoveredLabels.count, displayName, label)
            Logger.log("--------------------------------------------------")
            Logger.log("🔎 Checking: \(label).sh")

            // Re-write process_label.sh if it was removed while the check was in progress.
            if !FileManager.default.fileExists(atPath: scriptPath) {
                Logger.log("⚠️ process_label.sh disappeared — re-writing.")
                guard ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh) != nil else {
                    Logger.log("❌ Failed to re-write process_label.sh — aborting check.")
                    break
                }
            }

            gitHubAttemptedLabels.insert(label)
            let resolution = runLabel(label: label, labelFileURL: labelFileURL, scriptPath: scriptPath, useTracker: true)
            if let problem = resolution.invalidReason {
                invalidFound[label] = problem
                removeDiscoveredPlistIfPresent(label: label)
                removeScannedPlistIfPresent(label: label)
                removeStagedInstallFileIfPresent(label: label)
                continue
            }
            if resolution.deferredByGitHubRateLimit {
                logGitHubDeferral(label)
                gitHubDeferredLabels.insert(label)
                continue
            }
            // Hit the limit but still came back complete — the github.com release-page
            // fallback (or a non-API source) did the work.
            if resolution.gitHubThrottled { gitHubFallbackLabels.append(label) }
            guard let jsonDict = resolution.output else {
                if !brokenRetriedLabels.contains(label) { newlyBrokenLabels.append(label) }
                continue
            }
            if jsonDict["resolvedVia"] as? String == "tracker" { trackerResolvedLabels.append(label) }
            if brokenRetriedLabels.contains(label) { recoveredLabels.insert(label) }

            processScriptData(jsonDict)
        }

        // Carried-over broken labels plus newly broken ones, minus broken labels that
        // were retried and resolved this time
        let updatedBrokenLabels = Array(brokenAutoSkip.union(newlyBrokenLabels)
            .subtracting(recoveredLabels).subtracting(invalidFound.keys)).sorted()
        recordInvalidLabels(invalidFound)

        let checkEnd = Date()
        let duration = checkEnd.timeIntervalSince(checkStart)
        Logger.log("--------------------------------------------------")
        Logger.log("✅ Update check complete — \(checkedCount) checked, \(ignoredCount) ignored, \(brokenSkippedCount) broken-skipped, \(invalidFound.count) invalid, \(newlyBrokenLabels.count) newly broken, \(trackerResolvedLabels.count) via tracker, \(recoveredLabels.count) of \(brokenRetriedLabels.count) broken retried recovered, \(gitHubDeferredLabels.count) deferred by GitHub rate limit, \(gitHubFallbackLabels.count) resolved despite GitHub rate limit, \(String(format: "%.2f", duration))s")
        if !newlyBrokenLabels.isEmpty {
            Logger.log("⚠️ Newly broken labels: \(newlyBrokenLabels.joined(separator: ", "))")
        }
        if !trackerResolvedLabels.isEmpty {
            Logger.log("🛰️ Resolved via Installomator-Tracker: \(trackerResolvedLabels.joined(separator: ", "))")
        }
        if !gitHubFallbackLabels.isEmpty {
            Logger.log("⏳ Resolved despite the GitHub API rate limit: \(gitHubFallbackLabels.joined(separator: ", "))")
        }
        if !recoveredLabels.isEmpty {
            Logger.log("🔁 Recovered from the broken list: \(recoveredLabels.sorted().joined(separator: ", "))")
        }
        if !updatedBrokenLabels.isEmpty {
            Logger.log("📋 Cumulative broken labels (\(updatedBrokenLabels.count)): \(updatedBrokenLabels.joined(separator: ", "))")
        }

        updateConfigJSON([
            "lastCheckStart": iso.string(from: checkStart),
            "lastCheckEnd": iso.string(from: checkEnd),
            "lastCheckDurationSeconds": duration,
            "lastCheckInstallomatorVersion": currentInstallomatorVersion,
            "lastCheckLabelCount": checkedCount,
            "lastCheckIgnoredCount": ignoredCount,
            "lastCheckBrokenSkippedCount": brokenSkippedCount,
            "lastCheckTrackerResolvedLabels": trackerResolvedLabels.sorted(),
            "lastCheckBrokenRecoveredLabels": recoveredLabels.sorted(),
            "lastScanBrokenLabels": updatedBrokenLabels
        ])
        saveGitHubDeferral(deferred: gitHubDeferredLabels, attempted: gitHubAttemptedLabels)

    } catch {
        Logger.log("❌ Error during update check: \(error)")
    }
}


/// The ignored-label patterns for this run: the IgnoredLabels preference plus labels
/// patcher excludes itself (self-protection, MDM-managed apps, non-production labels,
/// pkg duplicates, duplicate label groups). The append helpers log what they add.
private func buildIgnoredPatterns(allLabels: [String], preferences: Preferences) -> [String] {
    var patterns = preferences.ignoredLabels
    appendSelfProtectionLabel(to: &patterns)
    appendManagedAppLabels(to: &patterns, preferences: preferences)
    appendNonProductionLabels(to: &patterns, allLabels: allLabels, preferences: preferences)
    appendPkgLabelDuplicates(to: &patterns, allLabels: allLabels, preferences: preferences)
    appendDuplicateLabels(to: &patterns, allLabels: allLabels, preferences: preferences)
    appendRemovalLabels(to: &patterns, preferences: preferences)
    return patterns
}

/// Labels in RemovalLabels are removed, never patched, once RemovalMode is `remove` (report
/// mode leaves patching alone). They are exact names (no wildcards); RequiredLabels already
/// wins over them (see Preferences.removalLabels).
private func appendRemovalLabels(to patterns: inout [String], preferences: Preferences) {
    let removal = preferences.removalLabelsExcludedFromPatching
    guard !removal.isEmpty else { return }
    Logger.log("🗑️ Removal labels (not patched): \(removal.joined(separator: ", "))")
    patterns.append(contentsOf: removal.map(escapedLikePattern))
}

/// `label` as an NSPredicate LIKE pattern that matches only itself.
private func escapedLikePattern(_ label: String) -> String {
    label.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "*", with: "\\*")
        .replacingOccurrences(of: "?", with: "\\?")
}

private func labelIsIgnored(_ label: String, patterns: [String]) -> Bool {
    patterns.contains { NSPredicate(format: "self LIKE[c] %@", $0).evaluate(with: label) }
}

/// Returns true when Microsoft AutoUpdate (MAU) update policies are pushed via MDM
/// and updates are not set to Manual.
/// Reads `HowToCheck` from the managed plist: any value other than "Manual" (e.g.
/// "AutomaticDownload", "AutomaticCheck") means MAU is controlling updates.
private func isMicrosoftSuiteManaged() -> Bool {
    let path = "/Library/Managed Preferences/com.microsoft.autoupdate2.plist"
    guard let dict = NSDictionary(contentsOfFile: path) as? [String: Any] else { return false }
    if let howToCheck = dict["HowToCheck"] as? String, howToCheck == "Manual" {
        return false
    }
    return true
}

/// Returns true when Microsoft EdgeUpdater policies are pushed via MDM and the
/// `updatePolicies.global.UpdateDefault` key is 0 (disabled) or 1 (automatic silent).
/// Values 2+ (manual-only, notify-only) are treated as unmanaged for our purposes.
private func isMicrosoftEdgeManaged() -> Bool {
    let path = "/Library/Managed Preferences/com.microsoft.EdgeUpdater.plist"
    guard let dict            = NSDictionary(contentsOfFile: path) as? [String: Any],
          let updatePolicies  = dict["updatePolicies"]             as? [String: Any],
          let global          = updatePolicies["global"]           as? [String: Any],
          let updateDefault   = global["UpdateDefault"]            as? Int
    else { return false }
    return updateDefault == 0 || updateDefault == 1
}

/// Reads the Google Keystone managed plist and returns the effective `UpdateDefault`
/// value for `appID`, falling back to the `global` policy if no per-app key exists.
/// Returns `true` when the value is 0 (disabled) or 1 (automatic silent updates).
private func isGoogleAppManaged(_ appID: String) -> Bool {
    let path = "/Library/Managed Preferences/com.google.Keystone.plist"
    guard let dict           = NSDictionary(contentsOfFile: path) as? [String: Any],
          let updatePolicies = dict["updatePolicies"] as? [String: Any]
    else { return false }
    let appPolicy    = updatePolicies[appID]    as? [String: Any]
    let globalPolicy = updatePolicies["global"] as? [String: Any]
    guard let updateDefault = (appPolicy ?? globalPolicy)?["UpdateDefault"] as? Int
    else { return false }
    return updateDefault == 0 || updateDefault == 1
}

private func isGoogleChromeManaged() -> Bool { isGoogleAppManaged("com.google.Chrome") }
private func isGoogleDriveManaged()  -> Bool { isGoogleAppManaged("com.google.GoogleDrive") }

/// Unconditionally appends Third Party Patcher's own Installomator label ("thirdpartypatcher")
/// to `patterns` so the app can never target itself for patching, regardless of user
/// preferences. This guards against the label being picked up as an update once it exists
/// in the Installomator labels repo.
private func appendSelfProtectionLabel(to patterns: inout [String]) {
    let selfLabel = "thirdpartypatcher"
    guard !patterns.contains(selfLabel) else { return }
    patterns.append(selfLabel)
}

/// Appends any MDM-managed vendor label sets to `patterns` when `IgnoreManagedApps` is enabled.
private func appendManagedAppLabels(to patterns: inout [String], preferences: Preferences) {
    guard preferences.ignoreManagedApps else { return }
    if isMicrosoftSuiteManaged() {
        let labels = AppConstants.microsoftSuiteLabels.split(separator: " ").map(String.init)
        patterns.append(contentsOf: labels)
        Logger.log("🏢 Microsoft Suite MDM-managed — appending \(labels.count) labels to ignored list")
    }
    if isMicrosoftEdgeManaged() {
        let labels = AppConstants.microsoftEdgeLabels.split(separator: " ").map(String.init)
        patterns.append(contentsOf: labels)
        Logger.log("🌐 Microsoft Edge MDM-managed — appending \(labels.count) labels to ignored list")
    }
    if isGoogleChromeManaged() {
        let labels = AppConstants.googleChromeLabels.split(separator: " ").map(String.init)
        patterns.append(contentsOf: labels)
        Logger.log("🌐 Google Chrome MDM-managed — appending \(labels.count) labels to ignored list")
    }
    if isGoogleDriveManaged() {
        let labels = AppConstants.googleDriveLabels.split(separator: " ").map(String.init)
        patterns.append(contentsOf: labels)
        Logger.log("☁️ Google Drive MDM-managed — appending \(labels.count) labels to ignored list")
    }
}

/// Appends non-production label variants (e.g. "beta", "canary", "dev" suffixed labels) to
/// `patterns` when `IgnoreNonProductionLabels` is enabled. A label is only treated as a
/// non-production variant when a production label of the same base name also exists in
/// `allLabels` — e.g. "microsoftedgebeta" and "microsoftedgedev" are ignored because
/// "microsoftedge" is also present, but a label like "figma" is untouched, and a
/// hypothetical "somethingbeta" is left alone if "something" is not also a known label.
private func appendNonProductionLabels(to patterns: inout [String], allLabels: [String], preferences: Preferences) {
    guard preferences.ignoreNonProductionLabels else { return }
    let suffixes = preferences.nonProductionLabelSuffixes
    guard !suffixes.isEmpty else { return }

    let labelSet = Set(allLabels)
    var nonProductionLabels: [String] = []
    for label in allLabels {
        for suffix in suffixes where label.count > suffix.count && label.hasSuffix(suffix) {
            let baseName = String(label.dropLast(suffix.count))
            if labelSet.contains(baseName) {
                nonProductionLabels.append(label)
                break
            }
        }
    }
    if !nonProductionLabels.isEmpty {
        patterns.append(contentsOf: nonProductionLabels)
        Logger.log("🧪 Non-production label variants — appending \(nonProductionLabels.count) labels to ignored list: \(nonProductionLabels.sorted().joined(separator: ", "))")
    }
}

/// Appends one label of each pkg/non-pkg label pair to `patterns`, keeping only the label
/// preferred by `PreferPkgLabels`. E.g. "bbedit" and "bbeditpkg" both exist as separate
/// Installomator labels delivering the same app via different installer mechanisms — only one
/// should ever be active. When `PreferPkgLabels` is true (default) the non-pkg label
/// ("bbedit") is ignored in favor of the pkg label; when false, the pkg label is ignored
/// in favor of the non-pkg label.
private func appendPkgLabelDuplicates(to patterns: inout [String], allLabels: [String], preferences: Preferences) {
    let pkgSuffix = "pkg"
    let labelSet = Set(allLabels)
    var duplicateLabels: [String] = []
    for label in allLabels where label.count > pkgSuffix.count && label.hasSuffix(pkgSuffix) {
        let baseName = String(label.dropLast(pkgSuffix.count))
        guard labelSet.contains(baseName) else { continue }
        duplicateLabels.append(preferences.preferPkgLabels ? baseName : label)
    }
    if !duplicateLabels.isEmpty {
        patterns.append(contentsOf: duplicateLabels)
        Logger.log("📦 Pkg/non-pkg label duplicates — appending \(duplicateLabels.count) labels to ignored list: \(duplicateLabels.sorted().joined(separator: ", "))")
    }
}

/// Appends the non-kept members of each duplicate label group (see DuplicateLabels) to
/// `patterns` when `IgnoreDuplicateLabels` is enabled, so each app is managed by one label.
private func appendDuplicateLabels(to patterns: inout [String], allLabels: [String], preferences: Preferences) {
    guard preferences.ignoreDuplicateLabels else { return }
    let selection = DuplicateLabels.selection(groups: DuplicateLabels.groups,
                                              allLabels: Set(allLabels),
                                              required: Set(preferences.requiredLabels),
                                              preferPkgLabels: preferences.preferPkgLabels)
    selection.notes.forEach { Logger.log($0) }
    if !selection.ignored.isEmpty {
        patterns.append(contentsOf: selection.ignored)
        Logger.log("🧩 Duplicate labels — appending \(selection.ignored.count) labels to ignored list: \(selection.ignored.sorted().joined(separator: ", "))")
    }
}

func parseScriptOutput(_ output: String) -> [String: Any]? {
    // Convert JSON string to a dictionary
    if let jsonData = output.data(using: .utf8) {
        do {
            if let jsonDict = try JSONSerialization.jsonObject(with: jsonData, options: []) as? [String: Any] {
                return jsonDict
            }
        } catch {
            Logger.log("Failed to parse JSON output: \(error)")
        }
    }
    return nil
}

enum UpdateStatus: String {
    case updateRequired
    /// Newer version available but held back by UpdateDelayDays — not staged or applied yet.
    case delayed
    case upToDate
    case wouldDowngrade
    case unknown
    /// Rolled back and held at its installed version (RollbackHold): a newer version
    /// exists but is not staged, applied or counted as pending until the label is released.
    case held
}

struct FoundInstall {
    let path: String
    let version: String
    let discoveryMethod: String
}

/// Runs a label and returns its validated output. When the label fails locally, falls back
/// to Installomator-Tracker values where that applies (see LabelTracker.fallbackOutput);
/// such output carries `resolvedVia = "tracker"`. Returns nil when the label can't be resolved.
///
/// With `useTracker`, Installomator-Tracker values are used instead of running the label
/// when they apply to this label file and this Mac (see LabelTracker.scanOutput). Scans
/// pass it; staging doesn't, since it re-runs a label to get a fresher URL than the scan's.
func resolveLabelOutput(label: String, labelFileURL: URL, scriptPath: String,
                        useTracker: Bool = false) -> [String: Any]? {
    runLabel(label: label, labelFileURL: labelFileURL, scriptPath: scriptPath, useTracker: useTracker).output
}

/// A label run's resolved output plus whether the GitHub API rate limit got in its way.
struct LabelResolution {
    let output: [String: Any]?
    let gitHubThrottled: Bool
    /// Set when the label file failed LabelValidation, so it wasn't run. Such a label is
    /// skipped, not broken.
    var invalidReason: String? = nil

    /// True when the rate limit left this result incomplete — the label failed, or came
    /// back without appNewVersion — so it should be retried later rather than marked
    /// broken or written over the last good result. Installomator-Tracker values count
    /// as complete.
    var deferredByGitHubRateLimit: Bool {
        guard gitHubThrottled else { return false }
        guard let output else { return true }
        if output["resolvedVia"] as? String == "tracker" { return false }
        return ((output["appNewVersion"] as? String) ?? "").isEmpty
    }
}

/// Like resolveLabelOutput, but also reports whether the run hit the GitHub API rate limit.
func runLabel(label: String, labelFileURL: URL, scriptPath: String,
              useTracker: Bool = false) -> LabelResolution {
    if let problem = LabelValidation.problem(label: label, fileURL: labelFileURL) {
        logInvalidLabel(label, fileURL: labelFileURL, problem: problem)
        return LabelResolution(output: nil, gitHubThrottled: false, invalidReason: problem)
    }
    if useTracker,
       let output = LabelTracker.scanOutput(label: label, labelFileURL: labelFileURL),
       validateLabelRequiredKeys(output, label: label) {
        return LabelResolution(output: output, gitHubThrottled: false)
    }

    let result = ZshScriptRunner.runScriptResult(at: scriptPath, arguments: [labelFileURL.path])
    let parsed = result.output.flatMap { $0.isEmpty ? nil : parseScriptOutput($0) }

    if let parsed, validateLabelRequiredKeys(parsed, label: label) {
        return LabelResolution(output: parsed, gitHubThrottled: result.gitHubThrottled)
    }
    if parsed == nil {
        let how = result.timedOut ? "timed out" : "exit \(result.exitStatus.map(String.init) ?? "?")"
        Logger.log("❌ Failed to run script or parse JSON for \(labelFileURL.path) (\(how))")
    }
    let fallback = LabelTracker.fallbackOutput(label: label, labelFileURL: labelFileURL,
                                               result: result, localOutput: parsed)
    return LabelResolution(output: fallback, gitHubThrottled: result.gitHubThrottled)
}

// MARK: - Invalid labels

/// Logs that a label file failed LabelValidation and is skipped. A managed label that does
/// is not replaced by the Installomator label of the same name.
func logInvalidLabel(_ label: String, fileURL: URL, problem: String) {
    if fileURL.path.hasPrefix(AppConstants.managedLabelsFolderURL.path) {
        Logger.log("🚫 Managed label \(label).sh is invalid: \(problem). Skipping it — the Installomator label of the same name is not used in its place.")
    } else {
        Logger.log("🚫 Label \(label).sh is invalid: \(problem). Skipping it.")
    }
}

/// Adds labels found invalid outside a scan to config.json's `invalidLabels`. Each scan
/// rewrites the whole list.
private func recordInvalidLabels(_ found: [String: String]) {
    guard !found.isEmpty else { return }
    let config = (try? Data(contentsOf: AppConstants.patcherConfigFileURL))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    var invalid = config["invalidLabels"] as? [String: String] ?? [:]
    invalid.merge(found) { $1 }
    updateConfigJSON(["invalidLabels": invalid])
}

// MARK: - GitHub rate-limit deferral

/// Logs that `label` was deferred by the GitHub API rate limit.
private func logGitHubDeferral(_ label: String) {
    let until = GitHubRateLimit.resetDate().map {
        " until \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short))"
    } ?? ""
    Logger.log("⏳ \(label): GitHub API rate limit reached — keeping the previous result and retrying\(until)")
}

/// Saves the rate-limit deferral list to config.json. `attempted` labels drop off the
/// existing list (they ran this time), `deferred` ones are added, and the retry time
/// becomes the recorded reset — or now, if the limit has already reset.
/// A full scan passes `replace: true`, since it attempted every label.
private func saveGitHubDeferral(deferred: Set<String>, attempted: Set<String>, replace: Bool = false) {
    let existing = GitHubRateLimit.loadDeferral().labels
    let previous = replace ? [] : Set(existing)
    let labels = previous.subtracting(attempted).union(deferred).sorted()
    if labels.isEmpty && existing.isEmpty { return }   // nothing deferred before or now
    var updates: [String: Any] = [GitHubRateLimit.deferredLabelsKey: labels]
    if labels.isEmpty {
        updates[GitHubRateLimit.deferredUntilKey] = ""
    } else {
        let until = GitHubRateLimit.resetDate() ?? Date()
        updates[GitHubRateLimit.deferredUntilKey] = ISO8601DateFormatter().string(from: until)
        let time = DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short)
        Logger.log("⏳ GitHub API rate limit — \(labels.count) label(s) deferred, retrying after \(time): \(labels.joined(separator: ", "))")
        if Preferences().gitHubToken == nil {
            Logger.log("ℹ️ Unauthenticated GitHub API calls are limited to 60/hour per public IP. Set GitHubToken to raise the limit.")
        }
    }
    updateConfigJSON(updates)
}

/// Re-runs labels deferred by the GitHub API rate limit (the scheduler calls this once
/// the limit has reset). Labels that resolve are processed as a check would; labels
/// that hit the limit again stay deferred; labels that fail without hitting it are
/// added to the broken list.
func retryGitHubDeferredLabels() {
    let deferral = GitHubRateLimit.loadDeferral()
    guard !deferral.labels.isEmpty else {
        Logger.log("ℹ️ No labels deferred by the GitHub API rate limit.")
        return
    }
    if let reset = GitHubRateLimit.resetDate() {
        let time = DateFormatter.localizedString(from: reset, dateStyle: .none, timeStyle: .short)
        Logger.log("⏳ GitHub API rate limit still in effect until \(time) — not retrying \(deferral.labels.count) deferred label(s) yet.")
        return
    }

    let preferences = Preferences()
    let allLabelNames = buildLabelFileList().map { $0.deletingPathExtension().lastPathComponent }
    let ignoredPatterns = buildIgnoredPatterns(allLabels: allLabelNames, preferences: preferences)
    let requiredLabels = Set(preferences.requiredLabels)

    guard let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path else {
        Logger.log("❌ Failed to write process script — not retrying deferred labels.")
        return
    }

    Logger.log("🔁 Retrying \(deferral.labels.count) label(s) deferred by the GitHub API rate limit: \(deferral.labels.joined(separator: ", "))")
    var attempted: Set<String> = []
    var deferredAgain: Set<String> = []
    var newlyBroken: [String] = []
    var invalidFound: [String: String] = [:]
    var resolvedCount = 0

    for label in deferral.labels {
        attempted.insert(label)
        if labelIsIgnored(label, patterns: ignoredPatterns) && !requiredLabels.contains(label) {
            Logger.log("⏭️ \(label) is now ignored — dropping it from the deferred list")
            continue
        }
        guard let labelFileURL = resolveLabel(name: label) else {
            Logger.log("⚠️ Label file not found for deferred label '\(label)' — dropping it")
            continue
        }
        Logger.log("--------------------------------------------------")
        Logger.log("📜 Retrying deferred label: \(label)")
        let resolution = runLabel(label: label, labelFileURL: labelFileURL, scriptPath: scriptPath, useTracker: true)
        if let problem = resolution.invalidReason {
            invalidFound[label] = problem
            continue
        }
        if resolution.deferredByGitHubRateLimit {
            logGitHubDeferral(label)
            deferredAgain.insert(label)
            continue
        }
        guard let jsonDict = resolution.output else {
            newlyBroken.append(label)
            continue
        }
        processScriptData(jsonDict)
        resolvedCount += 1
    }

    if !newlyBroken.isEmpty {
        let currentVersion = loadEffectiveLabelsVersion()
        let previous = loadPreviousBrokenState()
        let carried = carriedScanBrokenLabels(previous, currentVersion: currentVersion)
        let updated = carried.union(newlyBroken).sorted()
        Logger.log("⚠️ Newly broken labels: \(newlyBroken.joined(separator: ", "))")
        updateConfigJSON(["lastScanBrokenLabels": updated])
    }
    recordInvalidLabels(invalidFound)
    saveGitHubDeferral(deferred: deferredAgain, attempted: attempted)
    Logger.log("✅ Deferred-label retry complete — \(resolvedCount) resolved, \(deferredAgain.count) still deferred, \(newlyBroken.count) newly broken")
}

func validateLabelRequiredKeys(_ jsonDict: [String: Any], label: String) -> Bool {
    let requiredKeys = ["name", "type", "downloadURL", "expectedTeamID"]
    let missing = requiredKeys.filter { key in
        guard let value = jsonDict[key] as? String else { return true }
        return value.isEmpty
    }
    guard missing.isEmpty else {
        Logger.log("⚠️ Broken label \(label) — missing required keys: \(missing.joined(separator: ", "))")
        return false
    }
    return true
}


func processScriptData(_ jsonDict: [String: Any], forceInstall: Bool = false, bypassUpdateDelay: Bool = false) {
    // Process the JSON data immediately after each script runs
    if let label = jsonDict["label"] as? String,
       let name = jsonDict["name"] as? String,
       let appCustomVersion = jsonDict["appCustomVersion"] as? String,
       let appName = jsonDict["appName"] as? String,
       let appNewVersionRaw = jsonDict["appNewVersion"] as? String,
       let archiveName = jsonDict["archiveName"] as? String,
       let blockingProcesses = jsonDict["blockingProcesses"] as? [String],
       let cliArguments = jsonDict["CLIArguments"] as? String,
       let cliInstaller = jsonDict["CLIInstaller"] as? String,
       let curlOptions = jsonDict["curlOptions"] as? String,
       let downloadURL = jsonDict["downloadURL"] as? String,
       let expectedTeamID = jsonDict["expectedTeamID"] as? String,
       let installerTool = jsonDict["installerTool"] as? String,
       let packageID = jsonDict["packageID"] as? String,
       let pkgName = jsonDict["pkgName"] as? String,
       let targetDir = jsonDict["targetDir"] as? String,
       let timeStamp = jsonDict["timeStamp"] as? String,
       let type = jsonDict["type"] as? String,
       let updateTool = jsonDict["updateTool"] as? String,
       let updateToolArguments = jsonDict["updateToolArguments"] as? String,
       let updateToolRunAsCurrentUser = jsonDict["updateToolRunAsCurrentUser"] as? String,
       let versionKey = jsonDict["versionKey"] as? String
    {
        let appNewVersion = sanitizedVersion(appNewVersionRaw)
        if appNewVersion.isEmpty && !appNewVersionRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Logger.log("⚠️ Ignoring appNewVersion for \(label) — not a valid version: \(appNewVersionRaw.prefix(80))")
        }

        Logger.verbose("label: \(label)")
        Logger.verbose("name: \(name)")
        Logger.verbose("appCustomVersion: \(appCustomVersion)")
        Logger.verbose("appName: \(appName)")
        Logger.verbose("appNewVersion: \(appNewVersion) (raw: \(appNewVersionRaw))")
        Logger.verbose("archiveName: \(archiveName)")
        Logger.verbose("blockingProcesses: \(blockingProcesses)")
        Logger.verbose("cliArguments: \(cliArguments)")
        Logger.verbose("cliInstaller: \(cliInstaller)")
        Logger.verbose("curlOptions: \(curlOptions)")
        Logger.verbose("downloadURL: \(downloadURL)")
        Logger.verbose("expectedTeamID: \(expectedTeamID)")
        Logger.verbose("installerTool: \(installerTool)")
        Logger.verbose("packageID: \(packageID)")
        Logger.verbose("pkgName: \(pkgName)")
        Logger.verbose("targetDir: \(targetDir)")
        Logger.verbose("timeStamp: \(timeStamp)")
        Logger.verbose("type: \(type)")
        Logger.verbose("updateTool: \(updateTool)")
        Logger.verbose("updateToolArguments: \(updateToolArguments)")
        Logger.verbose("updateToolRunAsCurrentUser: \(updateToolRunAsCurrentUser)")
        Logger.verbose("versionKey: \(versionKey)")
        
        
        let installedVersion: String?
        var foundInstalls: [FoundInstall]? = nil

        if !appCustomVersion.isEmpty && isBogusInstalledVersion(appCustomVersion) {
            Logger.log("⚠️ Ignoring invalid appCustomVersion for \(label): \(appCustomVersion)")
        }

        if !appCustomVersion.isEmpty && !isBogusInstalledVersion(appCustomVersion) {
            Logger.log("🔍 appCustomVersion resolved: \(appCustomVersion)")
            installedVersion = appCustomVersion
        } else if !packageID.isEmpty {
            Logger.log("🔍 Checking pkg receipt for: \(packageID)")
            installedVersion = getPackageVersion(packageID: packageID)
            // The receipt is authoritative for the installed version, but also look for the
            // app bundle so foundInstalls records where it lives (icons, relaunch, Dock path).
            // Many pkgs install only CLI tools or non-/Applications payloads — no match is fine.
            if installedVersion != nil {
                let appWithExtension = !appName.isEmpty ? appName : name + ".app"
                foundInstalls = getApplicationVersion(appWithExtension: appWithExtension, versionKey: versionKey,
                                                      targetDir: targetDir, logNotFound: false)
                if foundInstalls == nil {
                    Logger.log("ℹ️ No app bundle found for pkg-installed \(label) — foundInstalls omitted")
                }
            }
        } else {
            let appWithExtension: String
            if !appName.isEmpty {
                appWithExtension = appName
            } else {
                appWithExtension = name + ".app"
            }
            Logger.log("🔍 Checking for updates for: \(appWithExtension)...")
            let installs = getApplicationVersion(appWithExtension: appWithExtension, versionKey: versionKey, targetDir: targetDir,
                                                 expectedTeamID: isPkgInstallerType(type) ? nil : expectedTeamID)
            installedVersion = installs.flatMap {
                oldestInstalledVersion($0, ignoreAppsInHomeFolder: Preferences().ignoreAppsInHomeFolder)
            }
            if let installs, installs.count > 1, let installedVersion {
                Logger.log("🔢 \(installs.count) copies found — status from the oldest counted: \(installedVersion)")
            }
            foundInstalls = installs
        }

        guard let installedVersion else {
            if forceInstall && !appNewVersion.isEmpty {
                // App/pkg not installed — write plist so staging will download and install it.
                Logger.log("⬆️ \(label) not installed — marking as updateRequired (forceInstall)")
                var cleanDict = jsonDict
                cleanDict["appNewVersion"] = appNewVersion
                writeDiscoveredPlist(label: label, jsonDict: cleanDict,
                                     installedVersion: "", updateStatus: .updateRequired,
                                     foundInstalls: nil)
                
                removeScannedPlistIfPresent(label: label)
                
            } else {
                // App/pkg not installed — retain scan metadata for future use.
                var cleanDict = jsonDict
                cleanDict["appNewVersion"] = appNewVersion
                writeScannedPlist(label: label, jsonDict: cleanDict)
                
                // The app's last-known paths, read before the discovered plist is removed.
                let prevPlistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
                let prevPaths: [String]
                if let data = try? Data(contentsOf: prevPlistURL),
                   let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let installs = dict["foundInstalls"] as? [[String: Any]] {
                    prevPaths = installs.compactMap { $0["path"] as? String }
                } else {
                    prevPaths = []
                }

                removeDiscoveredPlistIfPresent(label: label)

                // If the app's last-known paths were all on an external volume that is
                // simply not mounted, keep the staged installer for when it reconnects.
                if !prevPaths.isEmpty && prevPaths.allSatisfy({ isOnUnmountedVolume($0) }) {
                    Logger.log("ℹ️ \(label) not found — install paths on an unmounted volume; staged installer retained")
                } else {
                    removeStagedInstallFileIfPresent(label: label)
                    // A rollback installer can't be downloaded again, so it is dropped only
                    // when no last-known copy is still on disk (a missed detection keeps it).
                    if !prevPaths.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
                        purgeRollbackStore(label: label, reason: "the app is no longer installed")
                    }
                }
            }
            return
        }

        var updateStatus: UpdateStatus
        if appNewVersion.isEmpty {
            updateStatus = .unknown
        } else {
            switch appNewVersion.compare(installedVersion, options: .numeric) {
            case .orderedDescending:
                updateStatus = .updateRequired     // available is numerically newer
            case .orderedSame:
                updateStatus = .upToDate
            case .orderedAscending:
                // available sorts before installed — likely a stale/broken label scrape
                if appNewVersion == installedVersion {
                    updateStatus = .upToDate       // identical strings, just in case
                } else {
                    updateStatus = .wouldDowngrade
                }
            }
        }

        // Rolled back and still at the held version: the newer version is recorded (so
        // reports can show it) but not pending.
        if updateStatus == .updateRequired,
           let hold = RollbackStore.manifest(for: label)?.hold, hold.version == installedVersion {
            Logger.log("⏸️ Held at \(installedVersion) by RollbackHold — latest is \(appNewVersion)")
            updateStatus = .held
        }

        var delayEligibleDate: Date? = nil
        switch updateStatus {
        case .held:
            break
        case .updateRequired:
            Logger.log("⬆️ Update required: \(installedVersion) → \(appNewVersion)")
            recordUpdateFoundIfNeeded(label: label, installedVersion: installedVersion, availableVersion: appNewVersion, date: Date())
            if !bypassUpdateDelay,
               let hold = UpdateDelay.hold(label: label, installedVersion: installedVersion,
                                           availableVersion: appNewVersion,
                                           history: LabelHistory.load(label: label),
                                           prefs: Preferences()) {
                Logger.log("⏳ Update delayed: \(appNewVersion) first seen \(ISO8601DateFormatter().string(from: hold.versionFirstSeen)) — eligible \(ISO8601DateFormatter().string(from: hold.eligibleDate)) (\(hold.delayDays)-day delay)")
                updateStatus = .delayed
                delayEligibleDate = hold.eligibleDate
                removeStagedInstallFileIfPresent(label: label)
            }
        case .delayed:
            break   // only assigned above
        case .upToDate:
            Logger.log("👍 Up to date: \(installedVersion)")
            discardSupersededStagedUpdate(label: label, installedVersion: installedVersion,
                                          usesCustomVersion: !appCustomVersion.isEmpty)
        case .wouldDowngrade:
            Logger.log("⏬ Skipping \(label) — available \(appNewVersion) is older than installed \(installedVersion)")
            discardSupersededStagedUpdate(label: label, installedVersion: installedVersion,
                                          usesCustomVersion: !appCustomVersion.isEmpty)
        case .unknown:
            Logger.log("❓ Update status unknown — no latest version info available")
        }

        var cleanDict = jsonDict
        cleanDict["appNewVersion"] = appNewVersion
        if let delayEligibleDate {
            cleanDict["delayEligibleDate"] = delayEligibleDate
        }
        writeDiscoveredPlist(label: label, jsonDict: cleanDict, installedVersion: installedVersion, updateStatus: updateStatus, foundInstalls: foundInstalls)
    } else {
        Logger.log("⚠️ Missing expected keys in JSON output")
    }
}



func loadInstallomatorVersion() -> String {
    guard let version = try? String(contentsOf: AppConstants.installomatorVersionFileURL, encoding: .utf8) else {
        return "unknown"
    }
    return version.trimmingCharacters(in: .whitespacesAndNewlines)
}

func loadManagedLabelsVersion() -> String {
    guard let version = try? String(contentsOf: AppConstants.managedLabelsVersionFileURL, encoding: .utf8) else {
        return ""
    }
    return version.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Returns a combined version string covering both Installomator and managed labels.
/// When either version changes, broken labels are rechecked.
func loadEffectiveLabelsVersion() -> String {
    let installomator = Preferences().installomatorLabelsDisable ? "" : loadInstallomatorVersion()
    let managed       = loadManagedLabelsVersion()
    switch (installomator.isEmpty, managed.isEmpty) {
    case (false, false): return "\(installomator)+managed:\(managed)"
    case (false, true):  return installomator
    case (true,  false): return "managed:\(managed)"
    case (true,  true):  return ""
    }
}


/// The scan-broken labels that still apply with the labels now on disk (see
/// `LabelManifest.carriedBrokenLabels`): a label stays broken until its own file changes.
func carriedScanBrokenLabels(_ previous: (labels: [String], installomatorVersion: String),
                             currentVersion: String) -> Set<String> {
    LabelManifest.carriedBrokenLabels(
        previous.labels, brokenListVersion: previous.installomatorVersion, currentVersion: currentVersion,
        manifest: LabelManifest.load(), managedVersion: loadManagedLabelsVersion(),
        installomatorLabelsEnabled: !Preferences().installomatorLabelsDisable,
        currentHash: { label in resolveLabel(name: label).flatMap { LabelManifest.hashes(of: [$0])[label] } })
}

func loadPreviousBrokenState() -> (labels: [String], installomatorVersion: String) {
    guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
          let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ([], "")
    }
    let labels = config["lastScanBrokenLabels"] as? [String] ?? []
    let version = config["lastScanFullInstallomatorVersion"] as? String ?? ""
    return (labels, version)
}


func loadStageBrokenState() -> (labels: [String], installomatorVersion: String, failedAttempts: [String: Int],
                                 labelHashes: [String: String], managedLabelsVersion: String?) {
    guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
          let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ([], "", [:], [:], nil)
    }
    let labels = config["stageBrokenLabels"] as? [String] ?? []
    let version = config["stageInstallomatorVersion"] as? String ?? ""
    let failedAttempts = config["stageFailedAttempts"] as? [String: Int] ?? [:]
    let labelHashes = config["stageLabelHashes"] as? [String: String] ?? [:]
    let managedVersion = config["stageManagedLabelsVersion"] as? String
    return (labels, version, failedAttempts, labelHashes, managedVersion)
}

func loadApplyBrokenState() -> (failedAttempts: [String: Int], brokenVersions: [String: String]) {
    guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
          let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ([:], [:])
    }
    let failedAttempts = config["applyFailedAttempts"] as? [String: Int] ?? [:]
    let brokenVersions = config["applyBrokenVersions"] as? [String: String] ?? [:]
    return (failedAttempts, brokenVersions)
}


func updateConfigJSON(_ updates: [String: Any]) {
    let configURL = AppConstants.patcherConfigFileURL
    var config: [String: Any] = [:]

    // Load existing config if present
    if let data = try? Data(contentsOf: configURL),
       let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        config = existing
    }

    for (key, value) in updates {
        config[key] = value
    }

    do {
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: configURL, options: .atomic)
        Logger.log("💾 Updated config.json")
    } catch {
        Logger.log("❌ Failed to write config.json: \(error)")
    }
}


/// Returns true if `path` starts with `/Volumes/<name>/` and that volume is not currently mounted.
/// Used to distinguish a temporarily-absent external drive from a genuinely uninstalled app.
func isOnUnmountedVolume(_ path: String) -> Bool {
    guard path.hasPrefix("/Volumes/") else { return false }
    let parts = path.dropFirst("/Volumes/".count).components(separatedBy: "/")
    guard let volName = parts.first, !volName.isEmpty else { return false }
    return !FileManager.default.fileExists(atPath: "/Volumes/\(volName)")
}

func removeDiscoveredPlistIfPresent(label: String) {
    let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
    guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
    do {
        try FileManager.default.removeItem(at: plistURL)
        Logger.log("🗑️ Removed discovered plist for ignored label: \(label)")
    } catch {
        Logger.log("❌ Failed to remove discovered plist for \(label): \(error)")
    }
}

func removeScannedPlistIfPresent(label: String) {
    let plistURL = AppConstants.patcherScannedFolderURL.appendingPathComponent("\(label).plist")
    guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
    do {
        try FileManager.default.removeItem(at: plistURL)
        Logger.log("🗑️ Removed scanned plist for ignored label: \(label)")
    } catch {
        Logger.log("❌ Failed to remove scanned plist for \(label): \(error)")
    }
}

func removeStagedInstallFileIfPresent(label: String) {
    let cacheBaseURL = AppConstants.patcherCacheFolderURL
    let labelDirURL = cacheBaseURL.appendingPathComponent(label)
    
    // A cache dir with only metadata.json (or empty) means nothing is staged
    if let stagedFileURL = StagedCache.stagedFile(in: labelDirURL) {
        guard FileManager.default.fileExists(atPath: stagedFileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: stagedFileURL)
            Logger.log("🗑️ Removed staged installer for label: \(label)")
        } catch {
            Logger.log("❌ Failed to remove staged installer for \(label): \(error)")
        }
    }
}

func writeDiscoveredPlist(label: String, jsonDict: [String: Any], installedVersion: String, updateStatus: UpdateStatus, foundInstalls: [FoundInstall]? = nil) {
    var plistDict = jsonDict
    plistDict["installedVersion"] = installedVersion
    plistDict["updateStatus"] = updateStatus.rawValue

    if let foundInstalls {
        plistDict["foundInstalls"] = foundInstalls.map { ["path": $0.path, "version": $0.version, "discoveryMethod": $0.discoveryMethod] }
    }

    let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")

    do {
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        Logger.log("💾 Wrote discovered plist: \(plistURL.lastPathComponent)")
    } catch {
        Logger.log("❌ Failed to write discovered plist for \(label): \(error)")
    }
    recordDiscoveredIfNeeded(label: label, installedVersion: installedVersion, date: Date())

    // Remove any stale scanned plist — label is now installed/discovered
    let scannedURL = AppConstants.patcherScannedFolderURL.appendingPathComponent("\(label).plist")
    try? FileManager.default.removeItem(at: scannedURL)
}

/// Writes scan metadata for a label whose app/pkg was not found installed.
/// Saves to the Scanned folder so downstream tools can access label metadata
/// without re-running the full scan. Uses verbose logging to avoid log noise
/// at the scale of 1000+ labels per scan.
func writeScannedPlist(label: String, jsonDict: [String: Any]) {
    let plistURL = AppConstants.patcherScannedFolderURL.appendingPathComponent("\(label).plist")
    do {
        let data = try PropertyListSerialization.data(fromPropertyList: jsonDict, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        Logger.verbose("💾 Wrote scanned plist: \(plistURL.lastPathComponent)")
    } catch {
        Logger.log("❌ Failed to write scanned plist for \(label): \(error)")
    }
}


/// Finds the installed copies of `appWithExtension`: the label's targetDir and the standard
/// Applications folders first, then anything else Spotlight finds.
///
/// `expectedTeamID`, when given, is checked against copies found only by Spotlight: a
/// same-named bundle elsewhere on disk that isn't signed by the label's team is another app
/// (a dev build, a different vendor's app) and must not be reported or installed over. The
/// standard locations are not checked — they are where the label installs anyway, and a
/// vendor that changed Team ID would otherwise stop being patched. Pass nil for pkg types,
/// whose Team ID is the package signer's, not necessarily the app's.
func getApplicationVersion(appWithExtension: String, versionKey: String? = "CFBundleShortVersionString", targetDir: String? = nil, expectedTeamID: String? = nil, logNotFound: Bool = true) -> [FoundInstall]? {
    let fileManager = FileManager.default
    let keyToCheck = versionKey?.isEmpty == false ? versionKey! : "CFBundleShortVersionString"
    let ignoreExternalVolumes = Preferences().ignoreAppsOnExternalVolumes

    // Build paths to check: targetDir first (if provided), then standard locations as fallback
    var appPaths = [
        "/Applications/\(appWithExtension)",
        "/Applications/Utilities/\(appWithExtension)"
    ]
    if let targetDir, !targetDir.isEmpty {
        let dir = targetDir.hasSuffix("/") ? String(targetDir.dropLast()) : targetDir
        appPaths.insert("\(dir)/\(appWithExtension)", at: 0)
    }

    var found: [FoundInstall] = []

    for appPath in appPaths {
        if ignoreExternalVolumes && appPath.hasPrefix("/Volumes/") { continue }
        guard fileManager.fileExists(atPath: appPath) else { continue }

        if fileManager.fileExists(atPath: "\(appPath)/Contents/_MASReceipt") {
            Logger.log("🛍️ \(appWithExtension) at \(appPath) is an App Store install — skipping")
            continue
        }

        Logger.log("✅ Found \(appWithExtension) at \(appPath)")

        let infoPlistPath = "\(appPath)/Contents/Info.plist"
        if let plistData = NSDictionary(contentsOfFile: infoPlistPath),
           let version = plistData[keyToCheck] as? String {
            Logger.log("📦 \(appWithExtension) Version: \(version) (Key: \(keyToCheck))")
            found.append(FoundInstall(path: appPath, version: version, discoveryMethod: "path"))
        } else {
            Logger.log("⚠️ Failed to retrieve version info for \(appWithExtension) at \(appPath)")
        }
    }

    // Supplement with mdfind to catch installs outside the checked paths
    let foundPaths = Set(found.map { $0.path })
    for appPath in runMdfind(appWithExtension: appWithExtension, ignoreExternalVolumes: ignoreExternalVolumes) {
        guard !foundPaths.contains(appPath) else { continue }

        if fileManager.fileExists(atPath: "\(appPath)/Contents/_MASReceipt") {
            Logger.log("🛍️ \(appWithExtension) at \(appPath) is an App Store install — skipping")
            continue
        }

        if let expectedTeamID, !expectedTeamID.isEmpty {
            let teamID = bundleTeamID(path: appPath)
            guard teamID == expectedTeamID else {
                Logger.log("🚫 \(appWithExtension) at \(appPath) is signed by \(teamID ?? "no Team ID"), not \(expectedTeamID) — skipping")
                continue
            }
        }

        Logger.log("✅ Found \(appWithExtension) via mdfind at \(appPath)")

        let infoPlistPath = "\(appPath)/Contents/Info.plist"
        if let plistData = NSDictionary(contentsOfFile: infoPlistPath),
           let version = plistData[keyToCheck] as? String {
            Logger.log("📦 \(appWithExtension) Version: \(version) via mdfind")
            found.append(FoundInstall(path: appPath, version: version, discoveryMethod: "mdfind"))
        } else {
            Logger.log("⚠️ Failed to retrieve version info for \(appWithExtension) at \(appPath)")
        }
    }

    if found.isEmpty {
        if logNotFound { Logger.log("❌ Application \(appWithExtension) not found via paths or mdfind") }
        return nil
    }

    return found
}

/// The version that decides an app label's update status when several copies are installed:
/// the oldest, so one stale copy is updated even when another is current (apply installs
/// over every copy). With IgnoreAppsInHomeFolder on, copies under /Users/ don't count —
/// apply won't touch them — unless every copy is there; those labels are skipped later.
func oldestInstalledVersion(_ installs: [FoundInstall], ignoreAppsInHomeFolder: Bool) -> String? {
    var counted = installs
    if ignoreAppsInHomeFolder {
        let outsideHome = installs.filter { !$0.path.hasPrefix("/Users/") }
        if !outsideHome.isEmpty { counted = outsideHome }
    }
    return counted.map(\.version).min { $0.compare($1, options: .numeric) == .orderedAscending }
}

/// The Team ID a bundle (or other code) is signed with, or nil when it is unsigned or
/// Apple-platform signed. Reads the signature only; it does not validate it.
func bundleTeamID(path: String) -> String? {
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
          let staticCode else { return nil }
    return staticCodeTeamID(staticCode)
}

/// The Team ID in a static code object's signing information, or nil when there is none.
func staticCodeTeamID(_ staticCode: SecStaticCode) -> String? {
    var signingInfo: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &signingInfo) == errSecSuccess,
          let teamID = (signingInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          !teamID.isEmpty else { return nil }
    return teamID
}

/// Whether an Installomator type installs through a package, whose expectedTeamID is the
/// package signer's rather than the app's.
func isPkgInstallerType(_ type: String) -> Bool {
    ["pkg", "pkgInZip", "pkgInDmg", "pkgInDmgInZip"].contains(type)
}

func runMdfind(appWithExtension: String, ignoreExternalVolumes: Bool = false) -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
    process.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemFSName == '\(appWithExtension)'", "-0"]

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        Logger.log("❌ mdfind failed for \(appWithExtension): \(error)")
        return []
    }

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    guard let output = String(data: data, encoding: .utf8) else { return [] }
    return output.components(separatedBy: "\0").filter { path in
        guard !path.isEmpty else { return false }
        if ignoreExternalVolumes && path.hasPrefix("/Volumes/") { return false }
        if isIgnoredScanPath(path) { return false }
        return !path.hasPrefix("/Library/") && !path.hasPrefix("/System/")
    }
}

/// Paths that mdfind may surface but should never be treated as real installs
/// (Trash contents, and Parallels/Virtual Machines shared Applications folders, browser apps, cloud storage).
private func isIgnoredScanPath(_ path: String) -> Bool {
    if path.contains("/.Trash/") { return true }
    // Chromium-based browsers keep web-app shims in "<Browser> Apps.localized"
    // (Chrome Apps, Edge Apps, Brave Browser Apps, Vivaldi Apps, Chromium Apps, …).
    if path.range(of: #"/Applications/[^/]+ Apps\.localized/"#, options: .regularExpression) != nil { return true }
    // Apps that keep a copy of themselves for their own updater (e.g. Spotify), and
    // Xcode's derived data / archives.
    if path.contains("/Library/Application Support/") { return true }
    if path.contains("/Library/Developer/Xcode/") { return true }
    if path.contains("/Applications (Parallels)/") { return true }
    if path.contains("/Applications (Virtual Machines)/") { return true }
    if path.contains("/Library/CloudStorage/") { return true }
    if path.contains("/Library/Daemon Containers/") { return true }
    if path.contains("/Library/Mobile Documents/") { return true }
    return false
}


func getPackageVersion(packageID: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
    process.arguments = ["--pkg-info-plist", packageID]

    let outputPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = Pipe()

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        Logger.log("❌ Failed to run pkgutil for \(packageID): \(error)")
        return nil
    }

    guard process.terminationStatus == 0 else {
        Logger.log("❌ Package \(packageID) not installed (pkgutil exit \(process.terminationStatus))")
        return nil
    }

    // Package IS installed — read version from receipt.
    let data = outputPipe.fileHandleForReading.readDataToEndOfFile()

    do {
        if let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let version = plist["pkg-version"] as? String,
           !version.isEmpty,
           !version.split(separator: ".").allSatisfy({ $0 == "0" }) {
            Logger.log("📦 Package \(packageID) installed version: \(version)")
            return version
        }
    } catch {
        Logger.log("❌ Failed to parse pkgutil output for \(packageID): \(error)")
    }

    Logger.log("⚠️ Package \(packageID) version could not be determined from receipt")
    return nil
}


func appendToCSV(_ row: String) {
    if let data = row.data(using: .utf8) {
        if let fileHandle = try? FileHandle(forWritingTo: AppConstants.csvFilePath) {
            defer { fileHandle.closeFile() }
            fileHandle.seekToEndOfFile()
            fileHandle.write(data)
        } else {
            Logger.log("⚠️ Could not open file for writing: \(AppConstants.csvFilePath.path)")
        }
    }
}

func getEnvironmentVars() -> [String: String] {
    var systemInfo: [String: String] = [
        "computername": Host.current().localizedName ?? "Mac",
        "computermodel": marketingModel,
        "serialnumber": deviceSerialNumber,
        "username": consoleUserInfo.username,
        "user ID": consoleUserInfo.userID,
        "userfullname": NSFullUserName(),
        "osversion": ProcessInfo.processInfo.osVersionString,
        "osname": ProcessInfo.processInfo.osName
    ]

    let env = ProcessInfo.processInfo.environment
    for (key, value) in env {
        systemInfo[key] = value
    }
    return systemInfo
}


// MARK: - Apply Updates

/// Returns the number of days since the oldest staged update in the cache.
/// Reads `stagedTimestamp` from each label's metadata.json and returns the
/// age of the earliest one in whole days, or 0 if no staged timestamps are found.
/// Returns true if any label cache directory contains a staged install file
/// (any file other than metadata.json and history.json).
func hasStagedUpdates() -> Bool {
    StagedCache.labelDirectories().contains { StagedCache.stagedFile(in: $0) != nil }
}

func daysSinceOldestStagedUpdate() -> Int {
    guard let first = StagedCache.entries().compactMap(\.stagedDate).min() else { return 0 }
    return max(0, Calendar.current.dateComponents([.day], from: first, to: Date()).day ?? 0)
}

/// When the pending updates first appeared, for placing the hard deadline: the
/// scheduler's `firstPendingDate` (what PatcherMenu measures from), else the oldest
/// staged update, as `daysSinceOldestStagedUpdate` falls back for a manual run.
func schedulerFirstPendingDate() -> Date? {
    struct State: Decodable { var firstPendingDate: Date? }
    let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("scheduler_state.json")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let data = try? Data(contentsOf: url),
       let date = (try? decoder.decode(State.self, from: data))?.firstPendingDate {
        return date
    }
    return StagedCache.entries().compactMap(\.stagedDate).min()
}

/// Returns the number of days since the monthly patch day this month.
/// Day 0 = the target date itself; +1 for each subsequent day.
/// Returns 0 if the target date has not yet arrived this month.
func daysSinceMonthlyPatchDay(prefs: Preferences, now: Date = Date()) -> Int {
    var cal = Calendar.current
    cal.locale = Locale(identifier: "en_US_POSIX")
    var comps = cal.dateComponents([.year, .month], from: now)
    comps.weekday        = prefs.patchingWeekday
    comps.weekdayOrdinal = prefs.patchingWeekOfMonth
    guard let targetDate = cal.date(from: comps), targetDate <= now else { return 0 }
    return max(0, cal.dateComponents([.day], from: targetDate, to: now).day ?? 0)
}

/// A rollback for applyUpdates' rollback mode: the version the installer cloned into the
/// label's cache folder holds, and its type (a bundle archive is a zip whatever the
/// label's type).
struct RollbackInstall: Equatable {
    let version: String
    let type: String
}

/// Installs staged updates. With `rollback` (from the rollback pass), it installs only
/// those labels' cloned rollback installers, as at the hard deadline: no deferral prompt
/// or per-app deferrals, running apps are asked to quit with a countdown and then quit,
/// and nothing counts as a deferral or touches the forward-update failure counts.
func applyUpdates(labelFilter: String? = nil, suppressDialog: Bool = false, daysPending: Int? = nil, userInitiated: Bool = false, silentApply: Bool = false, bypassIgnoreHomeFolder: Bool = false, askBeforeQuittingApps: Bool = false, rollback: [String: RollbackInstall]? = nil) {
    let applyStart = Date()
    let iso = ISO8601DateFormatter()
    let rollbackMode = rollback != nil
    Logger.log("🔧 Apply\(silentApply ? " (silent)" : "")\(rollbackMode ? " (rollback)" : "") started at \(iso.string(from: applyStart))")
    detachStalePatcherMounts()

    let prefs = Preferences()

    // Below DiskMinimumFreeGBApply, nothing is installed, on demand included (the
    // scheduler already holds a scheduled apply back). Kept rollback installers that can
    // be downloaded again go first. A rollback ignores the floor.
    if !rollbackMode, let disk = DiskSpace.current(),
       disk.isBelow(floorGB: prefs.diskMinimumFreeGBApply) {
        let floor = prefs.diskMinimumFreeGBApply
        let result = RollbackStore.reclaimSpace(
            disk: disk, sparing: Set(prefs.rollbackHoldConfigured),
            latestVersion: { discoveredPlist(for: $0)?["appNewVersion"] as? String },
            while: { $0.isBelow(floorGB: floor) })
        for r in result.reclaimed where r.error == nil {
            Logger.log("💾 Low disk space — deleted the kept \(r.eviction.label) v\(r.eviction.version) rollback installer (\(formattedBytes(r.eviction.bytes))); it can be downloaded again.")
        }
        if let reason = result.disk.blockReason(for: .apply, stageFloorGB: 0, applyFloorGB: floor) {
            Logger.log("💾 Apply skipped — \(reason). Free up space to install updates.")
            return
        }
    }

    // Labels in RollbackHold, or rolled back and held, are left to the rollback pass.
    let heldLabels: Set<String> = rollbackMode ? [] : rollbackHeldLabels(prefs: prefs)

    let applyBrokenState = loadApplyBrokenState()
    var applyFailedAttempts = applyBrokenState.failedAttempts
    var applyBrokenVersions = applyBrokenState.brokenVersions
    let applyFailThreshold  = prefs.applyFailThreshold

    // Determine how many days this patch cycle has been running.
    // Monthly mode: days since the configured patch day.
    // Deadline mode: use the value passed by the scheduler (days since firstPendingDate),
    //   which is authoritative. Fall back to daysSinceOldestStagedUpdate() only when
    //   running without a scheduler-provided value (e.g., manual CLI invocation).
    let effectiveDaysPending: Int
    if prefs.monthlyPatchingCadenceEnabled {
        effectiveDaysPending = daysSinceMonthlyPatchDay(prefs: prefs)
        Logger.log("ℹ️ Days pending (monthly patch cycle): \(effectiveDaysPending)")
    } else if let dp = daysPending {
        effectiveDaysPending = dp
        Logger.log("ℹ️ Days pending (from scheduler): \(effectiveDaysPending)")
    } else {
        effectiveDaysPending = daysSinceOldestStagedUpdate()
        Logger.log("ℹ️ Days pending (oldest staged update): \(effectiveDaysPending)")
    }
    let ignoreAppsInHomeFolder = prefs.ignoreAppsInHomeFolder && !bypassIgnoreHomeFolder
    // ConvertAppsInHomeFolder is fully ignored when IgnoreAppsInHomeFolder is true.
    // Self-service installs always convert: the user explicitly requested managed placement.
    let effectiveConvert = bypassIgnoreHomeFolder && prefs.ignoreAppsInHomeFolder
        ? true
        : prefs.convertAppsInHomeFolder && !ignoreAppsInHomeFolder
    if bypassIgnoreHomeFolder && prefs.ignoreAppsInHomeFolder {
        Logger.log("⚡ IgnoreAppsInHomeFolder bypassed — user-space copy will be converted to /Applications")
    }
    var blockingAction = BlockingProcessAction(rawValue: prefs.blockingProcessAction)
    // A rollback can't wait: apps that would be skipped (defer) or only notified are asked
    // to quit with a countdown instead, as at the hard deadline.
    if rollbackMode, blockingAction == .defer_ || blockingAction == .notify {
        blockingAction = .prompt
    }
    // The user asked for this one update now (PatcherMenu's per-item install): an open
    // app gets the quit prompt rather than being quit unasked (kill) or skipped (defer,
    // notify). `ignore` installs without quitting anything, so it stays.
    if askBeforeQuittingApps, !rollbackMode,
       blockingAction == .kill || blockingAction == .defer_ || blockingAction == .notify {
        Logger.log("ℹ️ Apply: user asked for this update — open apps get the quit prompt (BlockingProcessAction '\(prefs.blockingProcessAction)' not used).")
        blockingAction = .prompt
    }
    let hardDeadlineReached = rollbackMode
        || (prefs.deadlineDaysHard > 0 && effectiveDaysPending >= prefs.deadlineDaysHard)
    let countdownSeconds = prefs.blockingProcessCountdownSeconds

    // Apps the user deferred on their own stay out of the apply until their deferral ends,
    // except at the hard deadline, or when the user asked for the install (PatcherMenu,
    // Available Software). Apps unchecked in this run's prompt are added below.
    var appDeferrals: Set<String> = (userInitiated || hardDeadlineReached || labelFilter != nil)
        ? [] : DeferralState.load().deferredLabels()
    if !appDeferrals.isEmpty {
        Logger.log("⏸️ Apply: deferred by the user until later — \(appDeferrals.sorted().joined(separator: ", "))")
    }

    let cacheBaseURL = AppConstants.patcherCacheFolderURL
    let fileManager = FileManager.default

    // Declared before do/catch so it's accessible in the catch block for cleanup.
    var dialog: (any ApplyPresenter)? = nil

    do {
        var labelDirs = try fileManager.contentsOfDirectory(at: cacheBaseURL, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            // Never install our own pkg in-process: its preinstall stops the scheduler,
            // and launchd kills this patcher with it. Self-update hands it off instead.
            .filter { $0.lastPathComponent != SelfUpdate.label }
        if let labelFilter {
            labelDirs = labelDirs.filter { $0.lastPathComponent == labelFilter }
        }
        if let rollback {
            labelDirs = labelDirs.filter { rollback[$0.lastPathComponent] != nil }
        } else if !heldLabels.isEmpty {
            let held = labelDirs.map(\.lastPathComponent).filter { heldLabels.contains($0) }
            if !held.isEmpty {
                Logger.log("⏸️ Apply: held by RollbackHold, not updated — \(held.joined(separator: ", "))")
            }
            labelDirs.removeAll { heldLabels.contains($0.lastPathComponent) }
        }

        // ── Pre-scan: build the dialog item list before starting installs ──────────
        // The apply window needs the full list at launch time.
        var dialogItems: [ApplyItem] = []
        for dirURL in labelDirs {
            guard StagedCache.stagedFile(in: dirURL) != nil else { continue }
            let lbl = dirURL.lastPathComponent
            if appDeferrals.contains(lbl) { continue }
            let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(lbl).plist")

            var displayName = lbl
            var iconPath: String? = nil
            var installedVersion: String? = nil
            var newVersion: String? = nil
            var isBlocked = false

            if let data = try? Data(contentsOf: plistURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                if let n = plist["name"] as? String, !n.isEmpty {
                    displayName = n
                }
                installedVersion = plist["installedVersion"] as? String
                newVersion       = rollback?[lbl]?.version ?? plist["appNewVersion"] as? String

                // Determine blocking processes (same rules applied at apply time):
                //   ["NONE"]  → nothing blocks
                //   []        → the label's "name" value is the blocker
                //   [...]     → the listed process names are blockers
                let rawBlockers = plist["blockingProcesses"] as? [String] ?? []
                let blockerName = plist["name"] as? String
                let effectiveBlockers: [String]
                if rawBlockers == ["NONE"] {
                    effectiveBlockers = []
                } else if rawBlockers.isEmpty {
                    effectiveBlockers = blockerName.map { [$0] } ?? []
                } else {
                    effectiveBlockers = rawBlockers
                }
                isBlocked = effectiveBlockers.contains(where: { isProcessRunning($0) })

                // Use the first existing .app bundle path as the icon source.
                // PatcherNotifier accepts .app bundle paths directly.
                if let installs = plist["foundInstalls"] as? [[String: Any]] {
                    for install in installs {
                        if let appPath = install["path"] as? String,
                           appPath.hasSuffix(".app"),
                           fileManager.fileExists(atPath: appPath) {
                            iconPath = appPath
                            break
                        }
                    }
                }
                // For pkg-only installs (no foundInstalls or no .app path found),
                // fall back to the locally synced metadata icon.
                if iconPath == nil {
                    let metaIcon = resolveLabelIcon(label: (lbl))
                    if fileManager.fileExists(atPath: metaIcon) {
                        iconPath = metaIcon
                    }
                }
            }
            dialogItems.append(ApplyItem(label: lbl, displayName: displayName, iconPath: iconPath, installedVersion: installedVersion, newVersion: newVersion, isBlocked: isBlocked))
        }

        // ── Deferral gate + progress dialog ────────────────────────────────────
        if rollbackMode {
            // Always the window, even in notification mode: a rollback is announced up
            // front and can't be put off. Nobody logged in: no window, installs silently.
            if !dialogItems.isEmpty, let controller = Presenters.makeApplyWindow() {
                if isConsoleScreenLocked {
                    Logger.log("🔒 Rollback: screen is locked — no prompt; open apps are asked to quit with a countdown")
                } else {
                    controller.showRollbackPrompt(items: dialogItems, prefs: prefs)
                }
                dialog = controller
            }
        } else if !suppressDialog, !silentApply, !dialogItems.isEmpty, prefs.applyNotificationsEnabled,
           let presenter = NotificationApplyPresenter.makeIfAvailable() {
            // Notification mode has no up-front deferral prompt: apps that aren't running are
            // installed straight away, and each running app gets its own Quit & Update prompt.
            // Skipped prompts still count as deferrals (blockedSkipOccurred below).
            Logger.log("▶️ Apply: notification mode — no deferral prompt.")
            dialog = presenter
        } else if !suppressDialog, !silentApply, !dialogItems.isEmpty, let controller = Presenters.makeApplyWindow() {
            if prefs.applyNotificationsEnabled {
                Logger.log("ℹ️ Apply: notifications unavailable — falling back to a window.")
            }

            if userInitiated {
                // User explicitly chose to apply from PatcherMenu — skip the deferral prompt
                // entirely and go straight to the patching window.
                Logger.log("▶️ Apply: user-initiated — skipping deferral prompt.")
            } else if !hardDeadlineReached, isConsoleScreenLocked {
                // Nobody is there to answer — the prompt would time out and auto-defer the
                // whole run. A locked Mac is a good time to patch: proceed, and let the
                // blocking-process check skip any app that is running. Not recorded as a
                // deferral outcome, since no choice was made.
                Logger.log("🔒 Apply: screen is locked — skipping deferral prompt; running apps will be skipped.")
            } else {
                // Check for an unexpired deferral recorded in a previous run.
                var deferralState = DeferralState.load()

                // Show the pre-install deferral prompt.
                let schedule     = PatchSchedule(prefs: prefs)
                let promptResult = controller.showDeferralPrompt(
                    items:                  dialogItems,
                    daysPending:            effectiveDaysPending,
                    hardDeadlineReached:    hardDeadlineReached,
                    hardDeadline:           schedule.hardDeadlineDate(firstPendingDate: schedulerFirstPendingDate()),
                    allowedDeferralMinutes: schedule.allowedDeferralMinutes(daysPending: effectiveDaysPending),
                    prefs:                  prefs
                )

                let pendingLabels = dialogItems.map(\.label)
                switch promptResult {
                case .partial(let deferred, let minutes):
                    recordDeferralOutcome(labels: pendingLabels, result: promptResult, date: Date())
                    deferralState.recordAppDeferral(labels: deferred, minutes: minutes)
                    deferralState.save()
                    appDeferrals.formUnion(deferred)
                    dialogItems.removeAll { deferred.contains($0.label) }
                    Logger.log("⏸️ Apply: \(deferred.joined(separator: ", ")) deferred for \(formatDeferralDuration(minutes)) (deferral #\(deferralState.count), user #\(deferralState.userDeferralCount)); installing the rest.")
                case .deferred(let minutes):
                    recordDeferralOutcome(labels: pendingLabels, result: promptResult, date: Date())
                    deferralState.recordDeferral(minutes: minutes, kind: .user)
                    deferralState.save()
                    Logger.log("⏸️ Apply deferred for \(formatDeferralDuration(minutes)) (deferral #\(deferralState.count), user #\(deferralState.userDeferralCount)). Exiting.")
                    return
                case .timedOutDeferred(let minutes):
                    recordDeferralOutcome(labels: pendingLabels, result: promptResult, date: Date())
                    deferralState.recordDeferral(minutes: minutes, kind: .timedOut)
                    deferralState.save()
                    Logger.log("⏸️ Apply auto-deferred (timer) for \(formatDeferralDuration(minutes)) (deferral #\(deferralState.count), timed-out #\(deferralState.timedOutDeferralCount)). Exiting.")
                    return
                case .deadlineForced:
                    recordDeferralOutcome(labels: pendingLabels, result: promptResult, date: Date())
                    Logger.log("▶️ Apply: hard deadline reached — proceeding")
                case .proceed:
                    recordDeferralOutcome(labels: pendingLabels, result: promptResult, date: Date())
                    Logger.log("▶️ Apply: user chose to continue")
                }
            }

            dialog = controller
        }
        dialog?.launchProgressDialog(items: dialogItems)

        var appliedCount = 0
        var appliedLabels: [String] = []   // for PostApplyCommand
        var nothingToInstallCount = 0
        var skippedCount = 0
        var failedCount = 0
        var currentItemIndex = 0
        var blockedSkipOccurred = false
        var diskHeldApply: [String: DiskHeldItems.Item] = [:]
        var quietInstalled: [(item: ApplyItem, version: String)] = []

        for labelDirURL in labelDirs {
            let label = labelDirURL.lastPathComponent

            // Stop before starting a new installation if shutdown was requested.
            // Any installation already in progress ran to completion — this is
            // the only safe point to honour a SIGTERM without risking a half-applied pkg.
            if shutdownRequested {
                Logger.log("⚠️ Shutdown requested — stopping apply before '\(label)'. Already applied: \(appliedCount).")
                dialog?.setProgressText(.shutdownStopping(applied: appliedCount))
                break
            }

            // Deferred by the user on its own: left for a later apply.
            if appDeferrals.contains(label) {
                Logger.verbose("⏸️ \(label) — deferred by the user, not installing this run")
                continue
            }

            // A cache dir with only metadata.json (or empty) means nothing is staged
            guard let stagedFileURL = StagedCache.stagedFile(in: labelDirURL) else {
                Logger.verbose("📭 \(label) — nothing staged to install")
                nothingToInstallCount += 1
                continue
            }

            currentItemIndex += 1
            let dialogItem = dialogItems.first(where: { $0.label == label })
                ?? ApplyItem(label: label, displayName: label)

            // Read the discovered plist for install metadata
            let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
                Logger.log("⚠️ \(label) — could not read discovered plist, skipping")
                dialog?.setSkipped(item: dialogItem, reason: .noPlist)
                skippedCount += 1
                continue
            }

            guard let type = rollback?[label]?.type ?? plist["type"] as? String, !type.isEmpty else {
                Logger.log("⚠️ \(label) — missing type in discovered plist, skipping")
                dialog?.setSkipped(item: dialogItem, reason: .noType)
                skippedCount += 1
                continue
            }

            let appNewVersion         = rollback?[label]?.version ?? plist["appNewVersion"] as? String ?? ""
            let priorInstalledVersion = plist["installedVersion"] as? String ?? ""
            let appName               = plist["appName"] as? String
            let name                  = plist["name"] as? String
            let foundInstalls         = plist["foundInstalls"] as? [[String: Any]] ?? []

            // For app-based installer types, verify at least one recorded install path
            // still exists. If all paths are gone the app was removed by the user — skip
            // and discard the staged file so it is not applied on future runs either.
            // Pkg-based types are exempt: their installers run regardless of app presence.
            let isPkgBased = isPkgInstallerType(type)
            if !isPkgBased, !foundInstalls.isEmpty {
                let anyPathExists = foundInstalls.contains { install in
                    guard let path = install["path"] as? String else { return false }
                    return fileManager.fileExists(atPath: path)
                }
                if !anyPathExists {
                    let installPaths = foundInstalls.compactMap { $0["path"] as? String }
                    let allOnUnmountedVolume = !installPaths.isEmpty && installPaths.allSatisfy { isOnUnmountedVolume($0) }
                    if allOnUnmountedVolume {
                        let volumes = Array(Set(installPaths.compactMap { path -> String? in
                            let parts = path.dropFirst("/Volumes/".count).components(separatedBy: "/")
                            guard let v = parts.first, !v.isEmpty else { return nil }
                            return "/Volumes/\(v)"
                        })).sorted().joined(separator: ", ")
                        dialog?.setSkipped(item: dialogItem, reason: .unavailableDrive)
                        Logger.log("⏭️ \(label) — skipping, volume not mounted: \(volumes)")
                        skippedCount += 1
                        continue
                    }
                    Logger.log("⏭️ \(label) — no recorded install paths exist (app was removed) — discarding staged update")
                    removeStagedInstallFileIfPresent(label: label)
                    purgeRollbackStore(label: label, reason: "the app was removed")
                    removeDiscoveredPlistIfPresent(label: label)
                    dialog?.setSkipped(item: dialogItem, reason: .appRemoved)
                    skippedCount += 1
                    continue
                }
            }

            // Pre-resolve app-based install targets before touching the progress UI.
            // Doing this now — rather than inside the switch below, after setInProgress
            // has already put the item in the animated "wait" state — means a label that
            // is guaranteed to be skipped (every recorded path excluded by
            // IgnoreAppsInHomeFolder, or the only remaining target sitting on an unmounted
            // volume) never starts the spinner in the first place. Previously such items
            // could sit "Installing…" indefinitely, or (for the unmounted-volume case) show
            // a skipped reason while the spinner kept animating because the row had
            // already entered the "wait" status.
            let cliInstaller = plist["CLIInstaller"] as? String
            let useCLI = !(cliInstaller?.isEmpty ?? true)
            var resolvedTargets: [String] = []
            let appCopies = AppCopyResults()
            var resolvedToDelete: [String] = []
            if !isPkgBased, !useCLI {
                let (targets, toDelete) = resolveInstallTargets(
                    foundInstalls: foundInstalls,
                    appName: appName,
                    name: name,
                    label: label,
                    ignoreAppsInHomeFolder: ignoreAppsInHomeFolder,
                    effectiveConvert: effectiveConvert,
                    // A rollback installs its older version over every copy; with no known
                    // version there's nothing to compare against.
                    skipCopiesAt: rollbackMode || appNewVersion.isEmpty ? nil : appNewVersion,
                    versionKey: plist["versionKey"] as? String
                )
                guard !targets.isEmpty else {
                    Logger.log("⏭️ \(label) — no install targets after applying preferences")
                    dialog?.setSkipped(item: dialogItem, reason: .noInstallTarget)
                    skippedCount += 1
                    continue
                }

                // If any target is under /Volumes/, verify the volume is mounted.
                // A missing volume is not an install failure — keep the staged file
                // and retry next cycle when the drive may be reconnected.
                let unmountedVolumes: [String] = targets.compactMap { path in
                    guard path.hasPrefix("/Volumes/") else { return nil }
                    let parts = path.dropFirst("/Volumes/".count).components(separatedBy: "/")
                    guard let volName = parts.first, !volName.isEmpty else { return nil }
                    let mountPoint = "/Volumes/\(volName)"
                    return fileManager.fileExists(atPath: mountPoint) ? nil : mountPoint
                }
                if !unmountedVolumes.isEmpty {
                    let names = Array(Set(unmountedVolumes)).sorted().joined(separator: ", ")
                    dialog?.setSkipped(item: dialogItem, reason: .unavailableDrive)
                    Logger.log("⏭️ \(label) — skipping, volume not mounted: \(names)")
                    skippedCount += 1
                    continue
                }

                resolvedTargets = targets
                resolvedToDelete = toDelete
            }

            // Too big to install in the space left: skip just this one before anyone is
            // asked to quit the app. Not a failure; the staged file is kept, and the label
            // waits in disk_held.json until it fits.
            if let stagedBytes = (try? fileManager.attributesOfItem(atPath: stagedFileURL.path)[.size] as? NSNumber)?.int64Value,
               let disk = DiskSpace.current() {
                let need = DiskSpace.applyNeed(stagedBytes: stagedBytes)
                if !disk.fits(needBytes: need, reserveBytes: DiskSpace.applyReserveBytes) {
                    Logger.log("💾 \(label) — skipping, needs about \(formattedBytes(need)) to install (\(disk.summary))")
                    if !rollbackMode { diskHeldApply[label] = DiskHeldItems.Item(needBytes: need, date: Date()) }
                    dialog?.setSkipped(item: dialogItem, reason: .lowDiskSpace)
                    skippedCount += 1
                    continue
                }
            }

            // Determine blocking processes:
            //   ["NONE"]  → nothing blocks
            //   []        → the label's "name" value is the blocker
            //   [...]     → the listed process names are blockers
            let rawBlockers = plist["blockingProcesses"] as? [String] ?? []
            let effectiveBlockers: [String]
            if rawBlockers == ["NONE"] {
                effectiveBlockers = []
            } else if rawBlockers.isEmpty {
                effectiveBlockers = name.map { [$0] } ?? []
            } else {
                effectiveBlockers = rawBlockers
            }

            var shouldRelaunchBlockedApp = false

            // Silent apply: skip any item whose blocking process is running.
            // Never kill, never prompt, never record as a deferral.
            if silentApply {
                if let runningBlocker = effectiveBlockers.first(where: { isProcessRunning($0) }) {
                    Logger.log("⏭️ \(label) — silent apply: '\(runningBlocker)' is running — skipping")
                    skippedCount += 1
                    continue
                }
            } else if blockingAction != .ignore,
                      let runningBlocker = effectiveBlockers.first(where: { isProcessRunning($0) }) {
                Logger.log("⏸️ \(label) — '\(runningBlocker)' is running (action: \(prefs.blockingProcessAction))")

                // Fast user switching: a copy is open in another logged-in user's session.
                // Prompting the person at the screen to quit it would close someone else's
                // app, possibly with unsaved work, so skip the update instead (counted as a
                // blocking-process deferral). At the hard deadline, prompt as usual when the
                // person at the screen also has it open; when only other users do, quit it
                // without a prompt, as a timed-out prompt would. `kill`, `defer` and
                // `ignore` already behave the same for every user.
                var forceQuitAtDeadline = false
                if blockingAction == .prompt || blockingAction == .notify {
                    // Judged against the user this run prompts, fixed at the start of the run,
                    // so a switch to another user mid-run can't redirect a prompt.
                    let ownership = BlockingProcessOwnership(owners: processOwnerUIDs(runningBlocker),
                                                             consoleUID: dialog?.promptUID ?? consoleUserUID)
                    if ownership.otherUserRunning {
                        if blockingAction == .prompt, hardDeadlineReached {
                            if !ownership.consoleUserRunning {
                                Logger.log("⚠️ \(label) — '\(runningBlocker)' is open only in another user's session — hard deadline reached, force-quitting without a prompt")
                                recordBlockingProcessEvent(label: label,
                                                           type: LabelHistoryEvent.EventType.blockingProcessTimedOut,
                                                           processName: runningBlocker, date: Date())
                                forceQuit(runningBlocker)
                                forceQuitAtDeadline = true
                            }
                            // else: fall through to the normal prompt for the user at the screen.
                        } else {
                            Logger.log("👥 \(label) — '\(runningBlocker)' is open in another user's session — skipping instead of prompting")
                            recordBlockingProcessEvent(label: label,
                                                       type: LabelHistoryEvent.EventType.blockingProcessOtherUser,
                                                       processName: runningBlocker, date: Date())
                            dialog?.setSkipped(item: dialogItem, reason: .inUseByAnotherUser)
                            skippedCount += 1
                            blockedSkipOccurred = true
                            continue
                        }
                    }
                }

                // Locked screen, or the user this run prompts has switched away: nobody is
                // there to answer a prompt, and letting it time out would force-quit an app
                // that may hold unsaved work. Skip it (counted as a blocking-process deferral)
                // and keep installing everything else. At the hard deadline the prompt runs as
                // normal and may force-quit.
                let promptUserAway = dialog?.promptUID.map { isAwayFromScreen(uid: $0) } ?? isConsoleScreenLocked
                if !forceQuitAtDeadline, blockingAction == .prompt, !hardDeadlineReached, promptUserAway {
                    Logger.log("🔒 \(label) — screen is locked or the user has switched away — skipping instead of prompting")
                    recordBlockingProcessEvent(label: label,
                                               type: LabelHistoryEvent.EventType.blockingProcessScreenLocked,
                                               processName: runningBlocker, date: Date())
                    dialog?.setSkipped(item: dialogItem, reason: .screenLocked)
                    skippedCount += 1
                    blockedSkipOccurred = true
                    continue
                }

                let response = forceQuitAtDeadline ? BlockingActionResponse.proceed : dialog?.handleBlockingProcess(
                    processName:        runningBlocker,
                    item:               dialogItem,
                    action:             blockingAction,
                    countdownSeconds:   countdownSeconds,
                    deferIfScreenLocks: !hardDeadlineReached
                ) ?? {
                    // No dialog: apply the action silently. A rollback with nobody to ask
                    // quits the app, as a timed-out prompt would.
                    switch rollbackMode ? .kill : blockingAction {
                    case .kill:
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                        p.arguments = ["-x", runningBlocker]
                        try? p.run(); p.waitUntilExit()
                        Thread.sleep(forTimeInterval: 2.0)
                        return BlockingActionResponse.proceed
                    default:
                        return BlockingActionResponse.skip
                    }
                }()

                if response == .skip {
                    dialog?.setSkipped(item: dialogItem, reason: .appRunning)
                    skippedCount += 1
                    blockedSkipOccurred = true
                    continue
                }
                // User explicitly clicked "Quit <App>" — reopen the app after a successful install.
                if response == .proceedRelaunch { shouldRelaunchBlockedApp = true }
                // .proceed and .proceedRelaunch both fall through to install below
            }

            dialog?.setInProgress(item: dialogItem, current: currentItemIndex, total: dialogItems.count)
            PhaseProgress.item(current: currentItemIndex, total: max(dialogItems.count, currentItemIndex),
                               label: label, name: dialogItem.displayName)
            // Install progress reports go to this item's row, and to the Activity pane,
            // until the install ends. nil when neither is listening; otherwise the handler
            // pushed over (itself nil when none was).
            let previousProgress: LiveProgress.Handler??
            if let dialog {
                previousProgress = LiveProgress.push { detail in
                    dialog.setItemProgress(item: dialogItem, detail: detail)
                    PhaseProgress.fraction(detail.fraction)
                }
            } else if PhaseProgress.isReporting {
                previousProgress = LiveProgress.push { detail in PhaseProgress.fraction(detail.fraction) }
            } else {
                previousProgress = nil
            }
            Logger.log("📦 Installing: \(label) v\(appNewVersion) (\(type))")
            Logger.log("   File: \(stagedFileURL.lastPathComponent)")

            let success: Bool

            switch type {
            case "pkg":
                success = runInstaller(pkgPath: stagedFileURL.path, label: label)

            case "pkgInZip":
                let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("install-\(UUID().uuidString)").path
                do { try fileManager.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
                defer { try? fileManager.removeItem(atPath: tempDir) }
                success = unzipped(filePath: stagedFileURL.path, to: tempDir) {
                    guard let pkgPath = findItem(ext: "pkg", in: tempDir) else {
                        Logger.log("⚠️ No .pkg found in ZIP for \(label)")
                        return false
                    }
                    return runInstaller(pkgPath: pkgPath, label: label)
                } ?? false

            case "pkgInDmgInZip":
                let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("install-\(UUID().uuidString)").path
                do { try fileManager.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
                defer { try? fileManager.removeItem(atPath: tempDir) }
                success = unzipped(filePath: stagedFileURL.path, to: tempDir) {
                    guard let dmgPath = findItem(ext: "dmg", in: tempDir) else {
                        Logger.log("⚠️ No .dmg found in ZIP for \(label)")
                        return false
                    }
                    return withMountedDMG(at: dmgPath) { mountPoint in
                        guard let pkgPath = findItem(ext: "pkg", in: mountPoint) else {
                            Logger.log("⚠️ No .pkg found in DMG (inside ZIP) for \(label)")
                            return false
                        }
                        return runInstaller(pkgPath: pkgPath, label: label)
                    } ?? false
                } ?? false

            case "pkgInDmg":
                success = withMountedDMG(at: stagedFileURL.path) { mountPoint in
                    guard let pkgPath = findItem(ext: "pkg", in: mountPoint) else {
                        Logger.log("⚠️ No .pkg found in DMG for \(label)")
                        return false
                    }
                    return runInstaller(pkgPath: pkgPath, label: label)
                } ?? false

            default:
                // App-based types: dmg, zip, tbz, appInDmgInZip
                let installerTool = plist["installerTool"] as? String
                let cliArguments  = plist["CLIArguments"]  as? String
                let updateToolRunAsCurrentUser = !((plist["updateToolRunAsCurrentUser"] as? String) ?? "").isEmpty

                let targets: [String]
                let toDelete: [String]

                if useCLI {
                    // foundInstalls is ignored — the CLI tool handles installation entirely
                    Logger.log("   CLI installer: \(cliInstaller!)")
                    targets  = []
                    toDelete = []
                } else {
                    targets  = resolvedTargets
                    toDelete = resolvedToDelete
                    if !rollbackMode {
                        archiveOutgoingBundleForRollback(label: label, plist: plist, foundInstalls: foundInstalls,
                                                         newVersion: appNewVersion, prefs: prefs)
                    }
                }

                success = installAppFromStagedFile(
                    stagedFilePath: stagedFileURL.path,
                    type: type,
                    appName: appName,
                    name: name,
                    targets: targets,
                    toDelete: toDelete,
                    cliInstaller: cliInstaller,
                    installerTool: installerTool,
                    cliArguments: cliArguments,
                    updateToolRunAsCurrentUser: updateToolRunAsCurrentUser,
                    label: label,
                    copies: appCopies
                )
            }

            if let previousProgress { LiveProgress.pop(restoring: previousProgress) }

            // Every target was on another drive without room for the copy: the update
            // waits, like one too big for the startup disk. Not a failure; the staged file
            // is kept, and the app there is untouched, so reopen it if it was quit.
            if !success, appCopies.onlySkippedForSpace {
                Logger.log("💾 \(label) — skipping, no room on \(appCopies.skippedForSpace.joined(separator: ", "))")
                dialog?.setSkipped(item: dialogItem, reason: .lowDiskSpace)
                skippedCount += 1
                if shouldRelaunchBlockedApp, let uid = dialog?.promptUID ?? consoleUserUID {
                    relaunchApp(foundInstalls: foundInstalls, uid: uid)
                }
                continue
            }

            if success, rollbackMode {
                try? fileManager.removeItem(at: stagedFileURL)   // the clone; the store keeps its copy
                finishRollback(label: label, fromVersion: priorInstalledVersion, toVersion: appNewVersion)
                dialog?.setSuccess(item: dialogItem, toVersion: appNewVersion)
                appliedCount += 1
                appliedLabels.append(label)
                if shouldRelaunchBlockedApp, let uid = dialog?.promptUID ?? consoleUserUID {
                    relaunchApp(foundInstalls: foundInstalls, uid: uid)
                }
            } else if rollbackMode {
                dialog?.setFailed(item: dialogItem)
                failedCount += 1
                // Out of space: not the installer's fault, so it doesn't count toward
                // giving up. A rollback ignores the apply floor, so only a full disk counts.
                if let disk = DiskSpace.current(), disk.explainsFailure(floorGB: 0) {
                    Logger.log("💾 The disk is nearly full (\(disk.summary)) — not counted as a failed rollback of \(label)")
                } else {
                    noteRollbackFailure(label: label, version: appNewVersion, threshold: applyFailThreshold)
                }
            } else if success {
                // When appNewVersion was unknown at staging time (e.g. pkgInDmg version inspection
                // is unsupported), read the actual version that is now on disk so history and the
                // discovered plist reflect the real installed version.
                let effectiveToVersion = appNewVersion.isEmpty
                    ? (postInstallVersion(label: label, plist: plist) ?? "")
                    : appNewVersion

                updateDiscoveredPlist(label: label, updates: [
                    "installedVersion": effectiveToVersion,
                    "updateStatus": UpdateStatus.upToDate.rawValue
                ])

                // For self-service installs, find the app on disk and persist its
                // location in foundInstalls so Available Software can resolve the
                // Dock path immediately after install completes. Pkg-based labels are
                // included: when the pkg drops an app bundle it is recorded the same way;
                // when it only installs CLI tools or other payloads, nothing is found.
                if bypassIgnoreHomeFolder {
                    let appWithExtension: String
                    if let an = appName, !an.isEmpty {
                        appWithExtension = an.hasSuffix(".app") ? an : "\(an).app"
                    } else if let n = name, !n.isEmpty {
                        appWithExtension = "\(n).app"
                    } else {
                        appWithExtension = "\(label).app"
                    }
                    let versionKey = plist["versionKey"] as? String
                    if let freshInstalls = getApplicationVersion(appWithExtension: appWithExtension, versionKey: versionKey,
                                                                 expectedTeamID: isPkgBased ? nil : plist["expectedTeamID"] as? String,
                                                                 logNotFound: !isPkgBased),
                       !freshInstalls.isEmpty {
                        let installDicts = freshInstalls.map {
                            ["path": $0.path, "version": $0.version, "discoveryMethod": $0.discoveryMethod]
                        }
                        updateDiscoveredPlist(label: label, updates: ["foundInstalls": installDicts])
                        Logger.log("📍 Self-service: updated foundInstalls for \(label) — \(freshInstalls.map { $0.path }.joined(separator: ", "))")
                    }
                }

                keepForRollbackOrDelete(stagedFileURL: stagedFileURL, label: label, type: type,
                                        version: effectiveToVersion, plist: plist, prefs: prefs)
                appendCacheInstallTimestamp(label: label, timestamp: iso.string(from: Date()), labelCacheURL: labelDirURL)
                recordApplied(label: label, fromVersion: priorInstalledVersion, toVersion: effectiveToVersion, date: Date())
                appendWebhookApplyResult(label: label, displayName: dialogItem.displayName,
                                         fromVersion: priorInstalledVersion.isEmpty ? nil : priorInstalledVersion,
                                         toVersion: effectiveToVersion.isEmpty ? nil : effectiveToVersion,
                                         success: true)
                dialog?.setSuccess(item: dialogItem, toVersion: effectiveToVersion)
                Logger.log("✅ Successfully installed \(label)")
                appliedCount += 1
                appliedLabels.append(label)
                if silentApply { quietInstalled.append((dialogItem, effectiveToVersion)) }
                applyFailedAttempts.removeValue(forKey: label)
                applyBrokenVersions.removeValue(forKey: label)
                // Reopen for the user who was prompted (and so owned the app), even if
                // someone else has since switched in.
                if shouldRelaunchBlockedApp, let uid = dialog?.promptUID ?? consoleUserUID {
                    relaunchApp(foundInstalls: foundInstalls, uid: uid)
                }
            } else {
                appendWebhookApplyResult(label: label, displayName: dialogItem.displayName,
                                         fromVersion: priorInstalledVersion.isEmpty ? nil : priorInstalledVersion,
                                         toVersion: nil, success: false,
                                         reason: "Installation failed")
                dialog?.setFailed(item: dialogItem)
                Logger.log("❌ Failed to install \(label)")
                failedCount += 1
                if refusedSelfPackageLabels.contains(label) {
                    // Retrying can't help: drop the download and don't re-stage this version.
                    Logger.log("🚫 \(label) v\(appNewVersion) marked broken — staged file deleted, will not be re-staged")
                    try? fileManager.removeItem(at: stagedFileURL)
                    applyBrokenVersions[label] = appNewVersion
                    applyFailedAttempts.removeValue(forKey: label)
                    continue
                }
                // Out of space: not the update's fault, so it isn't counted toward the
                // threshold that deletes the staged file and abandons the version.
                if let disk = DiskSpace.current(), disk.explainsFailure(floorGB: prefs.diskMinimumFreeGBApply) {
                    Logger.log("💾 The disk is nearly full (\(disk.summary)) — not counted as an apply failure for \(label)")
                    continue
                }
                let attempts = (applyFailedAttempts[label] ?? 0) + 1
                applyFailedAttempts[label] = attempts
                Logger.log("   Apply failure count for \(label): \(attempts)/\(applyFailThreshold)")
                if attempts >= applyFailThreshold {
                    Logger.log("🚫 \(label) reached apply failure threshold — staged file deleted, v\(appNewVersion) will not be re-staged")
                    try? fileManager.removeItem(at: stagedFileURL)
                    applyBrokenVersions[label] = appNewVersion
                    applyFailedAttempts.removeValue(forKey: label)
                }
            }
        }

        // Items too big to install in the space left. A full run replaces the list; a
        // run for one label updates only that label. Rollback runs leave it alone.
        if !rollbackMode {
            var held = DiskHeldItems.load()
            if let labelFilter {
                held.apply[labelFilter] = diskHeldApply[labelFilter]
            } else {
                held.apply = diskHeldApply
            }
            do { try held.save() } catch {
                Logger.log("⚠️ Could not save the items held back for disk space: \(error.localizedDescription)")
            }
        }

        let applyEnd = Date()
        let duration = applyEnd.timeIntervalSince(applyStart)
        Logger.log("--------------------------------------------------")
        Logger.log("✅ Apply complete — \(appliedCount) installed, \(nothingToInstallCount) nothing-to-install, \(skippedCount) skipped, \(failedCount) failed, \(String(format: "%.2f", duration))s")

        if silentApply, prefs.quietApplyNotifications, !quietInstalled.isEmpty {
            queueInstalledNotifications(quietInstalled, kind: .quietApplyInstalled, threadID: "quietApply", background: true)
        }

        dialog?.complete(applied: appliedCount, skipped: skippedCount, failed: failedCount)
        // Wait for the user to click Done (or for the auto-dismiss timer to fire).
        // waitForDialog() returns as soon as the window closes, so clicking Done
        // is immediate — no fixed sleep delay.
        let timeout: TimeInterval? = prefs.unattendedExit ? TimeInterval(prefs.unattendedExitSeconds) : nil
        dialog?.waitForDialog(timeout: timeout)

        // The scheduler runs PostApplyCommand once its work ends, so a quiet pass and the
        // dialog pass that follows it share one run.
        if !appliedLabels.isEmpty, !prefs.postApplyCommand.isEmpty {
            PostApplyCommandState.recordInstalled(appliedLabels)
            Logger.log("ℹ️ PostApplyCommand: recorded \(appliedLabels.count) installed label(s) for the scheduler to report.")
        }

        // If any label was skipped due to a blocking process, count that as a deferral.
        // This keeps the deadline counter accurate even when the user didn't see the prompt.
        // Silent apply skips are intentionally excluded — they are background opportunistic
        // installs and should not advance the deadline counter.
        // A rollback leaves deferrals, the deadline counters and the apply statistics alone.
        if rollbackMode { return }

        if blockedSkipOccurred, !silentApply {
            var deferralState = DeferralState.load()
            deferralState.recordBlockingProcessSkip()
            deferralState.save()
            Logger.log("ℹ️ Blocking-process skip recorded as deferral #\(deferralState.count) (blocking-process #\(deferralState.blockingProcessDeferralCount)).")
        }

        // Reset deferral only when all staged updates have been applied.
        // If some were skipped (blocking process still running), keep the
        // deferral count so the deadline logic remains accurate.
        if !hasStagedUpdates() {
            var deferralState = DeferralState.load()
            deferralState.reset()
            deferralState.save()
            Logger.log("ℹ️ All staged updates applied — deferral state reset.")
        } else {
            // Forget per-app deferrals of apps that were installed.
            var deferralState = DeferralState.load()
            let staged = Set(StagedCache.labelDirectories()
                .filter { StagedCache.stagedFile(in: $0) != nil }
                .map(\.lastPathComponent))
            deferralState.pruneAppDeferrals(keeping: staged)
            deferralState.save()
            Logger.log("ℹ️ Some staged updates remain — deferral state preserved.")
        }

        // When suppressDialog or no dialog items were staged, skip config update
        // for single-label ensure runs so they don't corrupt fleet-wide stats.
        if labelFilter == nil {
            updateConfigJSON([
                "lastApplyStart": iso.string(from: applyStart),
                "lastApplyEnd": iso.string(from: applyEnd),
                "lastApplyDurationSeconds": duration,
                "lastApplyCount": appliedCount,
                "lastApplyNothingToInstallCount": nothingToInstallCount,
                "lastApplySkippedCount": skippedCount,
                "lastApplyFailedCount": failedCount,
                "applyFailedAttempts": applyFailedAttempts,
                "applyBrokenVersions": applyBrokenVersions
            ])
        }

    } catch {
        dialog?.dismiss()
        Logger.log("❌ Error during apply: \(error)")
    }
}


/// Returns the version string as-is if it looks like a real version, or "" if it looks like
/// HTML garbage or other scraping noise. Two rules are applied:
///   1. Length > 40 characters → rejected (all known real version strings fit well within this)
///   2. Any character outside [0-9 A-Z a-z . - _ + :] → rejected (catches HTML entities, spaces, tags)
/// Returns true if an `appCustomVersion` result cannot be a real installed version.
/// A denylist on purpose: versions containing text are legitimate. Mirrors
/// `isBogusInstalledVersion` in the label-processing zsh script (Shared/Constants.swift).
func isBogusInstalledVersion(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return true }
    // nothing but zeros and separators, e.g. "0", ".", "0.0.0"
    let filler = CharacterSet(charactersIn: "0._-").union(.whitespacesAndNewlines)
    if trimmed.unicodeScalars.allSatisfy({ filler.contains($0) }) { return true }
    // error text a tool wrote to stdout
    let lower = trimmed.lowercased()
    let errorPhrases = ["does not exist", "doesn't exist", "will create", "no such file",
                        "domain/default pair", "could not", "not found"]
    return errorPhrases.contains { lower.contains($0) }
}

/// Returns the label's `appNewVersion`, or "" when it looks like scraped junk
/// (HTML, error text) rather than a version. Spaces, parentheses and commas are
/// allowed for versions like "6.0.3 GM (b6887, 1d60b527)" (iLok).
func sanitizedVersion(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    guard trimmed.count <= 40 else { return "" }
    let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._-+:(), ")
    guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "" }
    return trimmed
}


/// Returns true if a process with the given name is currently running.
/// Uses `pgrep -x` for an exact-name match.
/// UIDs of the regular users (uid 500 and up) running a process with this exact name.
/// Uses the same `pgrep -x` match as `isProcessRunning`, then reads each match's owner.
/// System and root-owned processes are left out, so they never count as another user's app.
func processOwnerUIDs(_ processName: String) -> Set<uid_t> {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-x", processName]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError  = FileHandle.nullDevice
    do { try process.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let pids = String(decoding: data, as: UTF8.self)
        .split(whereSeparator: \.isNewline)
        .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    return Set(pids.compactMap(ownerUID(of:)).filter { $0 >= 500 })
}

/// The real UID that owns `pid`, or nil when the process is gone.
func ownerUID(of pid: pid_t) -> uid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_pcred.p_ruid
}

/// How a running blocking app's copies are split between the person at the screen and
/// other logged-in users (fast user switching).
struct BlockingProcessOwnership: Equatable {
    /// Some copy belongs to a user who isn't at the screen. That user can't see a prompt,
    /// and the person at the screen can't save their work.
    let otherUserRunning: Bool
    /// Some copy belongs to the user at the screen.
    let consoleUserRunning: Bool

    init(owners: Set<uid_t>, consoleUID: uid_t?) {
        let console = consoleUID.flatMap { $0 > 0 ? $0 : nil }
        otherUserRunning   = owners.contains { $0 != console }
        consoleUserRunning = console.map(owners.contains) ?? false
    }
}

func isProcessRunning(_ processName: String) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-x", processName]
    process.standardOutput = FileHandle.nullDevice
    process.standardError  = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    } catch {
        return false
    }
}


/// Resolves the set of install target paths for an app-based label, applying home-folder preferences.
/// Returns the paths to install to and any /Users/ paths to delete first (for the convert case).
func resolveInstallTargets(
    foundInstalls: [[String: Any]],
    appName: String?,
    name: String?,
    label: String,
    ignoreAppsInHomeFolder: Bool,
    effectiveConvert: Bool,
    skipCopiesAt newVersion: String? = nil,
    versionKey: String? = nil
) -> (targets: [String], toDelete: [String]) {
    // No prior installs recorded — default to /Applications/<appBundleName>
    if foundInstalls.isEmpty {
        let bundleName: String
        if let appName, !appName.isEmpty {
            bundleName = appName.hasSuffix(".app") ? appName : "\(appName).app"
        } else if let name, !name.isEmpty {
            bundleName = "\(name).app"
        } else {
            bundleName = "\(label).app"
        }
        Logger.log("ℹ️ No foundInstalls for \(label) — defaulting to /Applications/\(bundleName)")
        return (["/Applications/\(bundleName)"], [])
    }

    var targetSet = Set<String>()
    var toDelete:  [String] = []

    for install in foundInstalls {
        guard let path = install["path"] as? String else { continue }
        if path.hasPrefix("/Users/") {
            if ignoreAppsInHomeFolder {
                Logger.log("⏭️ Skipping /Users/ path: \(path) (IgnoreAppsInHomeFolder)")
            } else if effectiveConvert {
                toDelete.append(path)
                let bundleName = (path as NSString).lastPathComponent
                let dest = "/Applications/\(bundleName)"
                if targetSet.insert(dest).inserted {
                    Logger.log("🔄 Will convert: \(path) → \(dest)")
                }
            } else if !isCopyCurrent(path) {
                targetSet.insert(path)
            }
        } else if !isCopyCurrent(path) {
            targetSet.insert(path)
        }
    }
    // Every copy already current (e.g. updated since the scan): install as before rather
    // than report nothing to do for an item the scan found out of date.
    if targetSet.isEmpty && toDelete.isEmpty {
        return resolveInstallTargets(foundInstalls: foundInstalls, appName: appName, name: name, label: label,
                                     ignoreAppsInHomeFolder: ignoreAppsInHomeFolder,
                                     effectiveConvert: effectiveConvert)
    }
    return (targets: Array(targetSet).sorted(), toDelete: toDelete)

    /// A copy at or past the version being installed is left alone, so a stale copy
    /// elsewhere doesn't mean replacing one that is already current. Reads the version on
    /// disk now; the scan's record can be hours old.
    func isCopyCurrent(_ path: String) -> Bool {
        guard let newVersion,
              let version = installedBundleVersion(atPath: path, versionKey: versionKey),
              version.compare(newVersion, options: .numeric) != .orderedAscending else { return false }
        Logger.log("⏭️ \(path) is already at \(version) — leaving it as is")
        return true
    }
}


/// Mounts/extracts the staged file by type, then either runs a CLI installer or copies the .app to each target.
private func installAppFromStagedFile(
    stagedFilePath: String,
    type: String,
    appName: String?,
    name: String?,
    targets: [String],
    toDelete: [String],
    cliInstaller: String?,
    installerTool: String?,
    cliArguments: String?,
    updateToolRunAsCurrentUser: Bool = false,
    label: String,
    copies: AppCopyResults = AppCopyResults()
) -> Bool {
    // Delete /Users/ originals first (convert case; no-op when CLI installer is used)
    for path in toDelete {
        do {
            try FileManager.default.removeItem(atPath: path)
            Logger.log("🗑️ Removed: \(path)")
        } catch {
            Logger.log("⚠️ Could not remove \(path): \(error)")
        }
    }

    let useCLI = !(cliInstaller?.isEmpty ?? true)

    switch type {
    case "dmg":
        return withMountedDMG(at: stagedFilePath) { mountPoint in
            if useCLI {
                return runCLIInstaller(cliInstaller: cliInstaller!, installerTool: installerTool, cliArguments: cliArguments, in: mountPoint, label: label, runAsCurrentUser: updateToolRunAsCurrentUser)
            }
            return findAndInstallApp(in: mountPoint, appName: appName, name: name, targets: targets, label: label, copies: copies)
        } ?? false

    case "zip":
        let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("install-\(UUID().uuidString)").path
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: stagedFilePath, to: tempDir) {
            if useCLI {
                return runCLIInstaller(cliInstaller: cliInstaller!, installerTool: installerTool, cliArguments: cliArguments, in: tempDir, label: label, runAsCurrentUser: updateToolRunAsCurrentUser)
            }
            return findAndInstallApp(in: tempDir, appName: appName, name: name, targets: targets, label: label, copies: copies)
        } ?? false

    case "tbz":
        let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("install-\(UUID().uuidString)").path
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return untarred(filePath: stagedFilePath, to: tempDir) {
            if useCLI {
                return runCLIInstaller(cliInstaller: cliInstaller!, installerTool: installerTool, cliArguments: cliArguments, in: tempDir, label: label, runAsCurrentUser: updateToolRunAsCurrentUser)
            }
            return findAndInstallApp(in: tempDir, appName: appName, name: name, targets: targets, label: label, copies: copies)
        } ?? false

    case "appInDmgInZip":
        let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("install-\(UUID().uuidString)").path
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: stagedFilePath, to: tempDir) {
            guard let dmgPath = findItem(ext: "dmg", in: tempDir) else {
                Logger.log("⚠️ No .dmg found in ZIP for \(label)")
                return false
            }
            return withMountedDMG(at: dmgPath) { mountPoint in
                if useCLI {
                    return runCLIInstaller(cliInstaller: cliInstaller!, installerTool: installerTool, cliArguments: cliArguments, in: mountPoint, label: label, runAsCurrentUser: updateToolRunAsCurrentUser)
                }
                return findAndInstallApp(in: mountPoint, appName: appName, name: name, targets: targets, label: label, copies: copies)
            } ?? false
        } ?? false

    default:
        Logger.log("⚠️ Unsupported app type '\(type)' for installation")
        return false
    }
}


/// What happened to each install target of one app-based install.
final class AppCopyResults {
    var installed: [String] = []
    var failed: [String] = []
    /// Targets on another drive skipped because the copy wouldn't fit there.
    var skippedForSpace: [String] = []

    /// True when the only targets not installed were skipped for space on another drive
    /// and none was installed: the update waits, it didn't fail.
    var onlySkippedForSpace: Bool {
        installed.isEmpty && failed.isEmpty && !skippedForSpace.isEmpty
    }
}

/// Finds the .app bundle in a directory and installs it to each target path. A target on
/// another drive without room for the copy is skipped, not failed, so a full external
/// drive never holds back the copy on the startup disk.
private func findAndInstallApp(in directory: String, appName: String?, name: String?, targets: [String], label: String,
                               copies: AppCopyResults = AppCopyResults()) -> Bool {
    let appPath: String?
    if let appName, !appName.isEmpty {
        let target = appName.hasSuffix(".app") ? appName : "\(appName).app"
        appPath = findItemNamed(target, in: directory) ?? findItem(ext: "app", in: directory)
    } else if let name, !name.isEmpty {
        appPath = findItemNamed("\(name).app", in: directory) ?? findItem(ext: "app", in: directory)
    } else {
        appPath = findItem(ext: "app", in: directory)
    }

    guard let sourceApp = appPath else {
        Logger.log("⚠️ No .app found in \(directory) for \(label)")
        return false
    }
    Logger.log("   Source: \(sourceApp)")

    // Measured once, only when a target is on another drive. The app is already
    // expanded (or mounted), so this is its real size, not an estimate.
    var appBytes: Int64?
    for target in targets {
        if DiskSpace.isOnOtherDrive(target) {
            let bytes = appBytes ?? fileSizes(in: sourceApp).values.reduce(0, +)
            appBytes = bytes
            let drive = URL(fileURLWithPath: target).deletingLastPathComponent()
            if let disk = DiskSpace.current(at: drive), !disk.fitsOtherDriveCopy(appBytes: bytes) {
                let need = DiskSpace.otherDriveCopyNeed(appBytes: bytes)
                Logger.log("💾 Skipping \(target) — the copy needs about \(formattedBytes(need)) free on that drive (\(disk.summary)). The app there is left as it is.")
                copies.skippedForSpace.append(target)
                continue
            }
        }
        if copyApp(from: sourceApp, to: target, label: label) {
            Logger.log("✅ Installed to: \(target)")
            setInstalledCopyOwnership(at: target, label: label)
            clearQuarantineIfPresent(at: target, label: label)
            copies.installed.append(target)
        } else {
            Logger.log("❌ Failed to install to: \(target)")
            copies.failed.append(target)
        }
    }
    return copies.failed.isEmpty && !copies.onlySkippedForSpace
}


/// Resolves the full path to the CLI installer executable within a mounted/extracted container.
/// Uses `installerTool` as the search anchor if provided, otherwise uses the first path component
/// of `cliInstaller`. The returned path is: parent-of-found-anchor + "/" + cliInstaller.
private func resolveCLIInstallerPath(cliInstaller: String, installerTool: String?, in directory: String) -> String? {
    let searchTarget: String
    if let tool = installerTool, !tool.isEmpty {
        searchTarget = tool
    } else {
        // Derive anchor from first component of the CLIInstaller path ("Install.app/Contents/..." → "Install.app")
        searchTarget = (cliInstaller as NSString).pathComponents.first ?? cliInstaller
    }

    guard let foundTool = findItemNamed(searchTarget, in: directory) else {
        Logger.log("⚠️ Could not find '\(searchTarget)' in container for CLI installer")
        return nil
    }

    // The CLIInstaller path is relative from the same parent directory that contains the anchor
    let baseDir = (foundTool as NSString).deletingLastPathComponent
    return (baseDir as NSString).appendingPathComponent(cliInstaller)
}


/// Finds the CLI installer executable inside a container directory and runs it with the given arguments.
private func runCLIInstaller(cliInstaller: String, installerTool: String?, cliArguments: String?, in directory: String, label: String, runAsCurrentUser: Bool = false) -> Bool {
    guard let executablePath = resolveCLIInstallerPath(cliInstaller: cliInstaller, installerTool: installerTool, in: directory) else {
        Logger.log("❌ Could not resolve CLI installer path for \(label)")
        return false
    }

    guard FileManager.default.fileExists(atPath: executablePath) else {
        Logger.log("❌ CLI installer not found at resolved path: \(executablePath)")
        return false
    }

    Logger.log("   Executable: \(executablePath)")

    let args = cliArguments.map { shellSplit($0) } ?? []
    if !args.isEmpty {
        Logger.log("   Arguments: \(args.joined(separator: " "))")
    }

    let process = Process()

    if runAsCurrentUser, let uid = consoleUserUID, uid > 0 {
        // Run in the console user's login session via launchctl asuser.
        // This gives the process the user's environment and GUI session context.
        Logger.log("   Running as user (UID \(uid))")
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["asuser", "\(uid)", executablePath] + args
    } else {
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = args
    }

    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        Logger.log("❌ CLI installer launch error for \(label): \(error)")
        return false
    }

    let output = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Logger.log("   Output: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    guard process.terminationStatus == 0 else {
        let errMsg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        Logger.log("❌ CLI installer failed (exit \(process.terminationStatus)) for \(label): \(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))")
        return false
    }
    return true
}


/// Removes the existing app at the target path and copies the new one using ditto.
private func copyApp(from sourceApp: String, to targetPath: String, label: String) -> Bool {
    let fileManager = FileManager.default
    let parentDir = (targetPath as NSString).deletingLastPathComponent

    do { try fileManager.createDirectory(atPath: parentDir, withIntermediateDirectories: true) } catch {}

    if fileManager.fileExists(atPath: targetPath) {
        do {
            try fileManager.removeItem(atPath: targetPath)
        } catch {
            Logger.log("❌ Could not remove existing app at \(targetPath): \(error)")
            return false
        }
    }

    // ditto has no percentage, but -V prints "copying file ./path ..." as each file
    // starts. Weighting each by its size gives the share of the app copied so far.
    let copyProgress = DittoCopyProgress(source: sourceApp)
    let errors = LockedLines()

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-V", sourceApp, targetPath]
    do {
        LiveProgress.report(.copying(fraction: 0))
        _ = try runStreaming(process, onStderr: { line in
            if let path = dittoCopiedPath(line) {
                let fraction = copyProgress.starting(path)
                LiveProgress.report(.copying(fraction: fraction))
            } else if !line.hasPrefix(">>> ") && !line.hasPrefix("hardlinked ") && !line.hasPrefix("linked ") {
                errors.append(line)
            }
        })
    } catch {
        Logger.log("❌ ditto launch error for \(label): \(error)")
        return false
    }
    guard process.terminationStatus == 0 else {
        let msg = errors.joined
        Logger.log("❌ ditto failed for \(label): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        return false
    }
    LiveProgress.report(.copying(fraction: 1))
    return fileManager.fileExists(atPath: targetPath)
}


/// The home folder a path is in (`/Users/<name>`), or nil outside one. /Users/Shared is
/// not a home folder.
func homeFolder(containing path: String) -> String? {
    let parts = (path as NSString).standardizingPath.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count >= 3, parts[0] == "Users", parts[1] != "Shared" else { return nil }
    return "/Users/\(parts[1])"
}

/// The owner an installed copy should have: root:wheel in /Applications, the home folder's
/// owner and group in a home folder, nil (left as copied) anywhere else.
func installedCopyOwner(for path: String) -> (uid: UInt32, gid: UInt32, name: String)? {
    let standard = (path as NSString).standardizingPath
    if standard.hasPrefix("/Applications/") { return (0, 0, "root:wheel") }
    guard let home = homeFolder(containing: standard),
          let attrs = try? FileManager.default.attributesOfItem(atPath: home),
          let uid = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
          let gid = (attrs[.groupOwnerAccountID] as? NSNumber)?.uint32Value, uid != 0 else { return nil }
    return (uid, gid, attrs[.ownerAccountName] as? String ?? "\(uid)")
}

/// Sets the owner of a freshly installed copy (see installedCopyOwner). ditto, running as
/// root, keeps the owner recorded in the vendor's archive — often UID 501, whoever that is
/// on this Mac — so without this a home copy isn't its owner's and an /Applications copy
/// belongs to an arbitrary user.
private func setInstalledCopyOwnership(at path: String, label: String) {
    guard let (uid, gid, owner) = installedCopyOwner(for: path) else { return }

    let chown = Process()
    chown.executableURL = URL(fileURLWithPath: "/usr/sbin/chown")
    chown.arguments = ["-R", "\(uid):\(gid)", path]   // -R doesn't follow symlinks
    chown.standardOutput = Pipe()
    let errPipe = Pipe()
    chown.standardError = errPipe
    do {
        try chown.run()
        chown.waitUntilExit()
    } catch {
        Logger.log("❌ chown launch error for \(label): \(error)")
        return
    }
    if chown.terminationStatus == 0 {
        Logger.log("👤 Set owner of \(path) to \(owner)")
    } else {
        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        Logger.log("⚠️ Could not set owner of \(path) to \(owner): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
}


/// Checks the newly installed app for a com.apple.quarantine attribute and strips it if found.
/// Our own download/extract pipeline (URLSession/curl, ditto, hdiutil) never applies this
/// attribute, but some vendor archives ship it already set on the app bundle. Left in place,
/// it triggers an "unidentified developer" Gatekeeper prompt the next time the app is opened
/// (e.g. via relaunchApp's `open` call), which would block an otherwise-unattended install.
private func clearQuarantineIfPresent(at path: String, label: String) {
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
    check.arguments = ["-p", "com.apple.quarantine", path]
    check.standardOutput = Pipe()
    check.standardError = Pipe()
    do {
        try check.run()
    } catch {
        return
    }
    check.waitUntilExit()
    guard check.terminationStatus == 0 else { return }

    Logger.log("⚠️ Quarantine attribute found on installed app for \(label) — removing.")

    let remove = Process()
    remove.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
    remove.arguments = ["-rd", "com.apple.quarantine", path]
    remove.standardOutput = Pipe()
    let errPipe = Pipe()
    remove.standardError = errPipe
    do {
        try remove.run()
        remove.waitUntilExit()
    } catch {
        Logger.log("❌ xattr launch error while removing quarantine for \(label): \(error)")
        return
    }
    if remove.terminationStatus == 0 {
        Logger.log("✅ Quarantine attribute removed for \(label).")
    } else {
        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        Logger.log("❌ Failed to remove quarantine attribute for \(label): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
}


/// Runs /usr/sbin/installer to install a .pkg to the root volume.
private func runInstaller(pkgPath: String, label: String) -> Bool {
    // Every in-process pkg install passes through here. Our own pkg's preinstall stops the
    // scheduler, and launchd would kill this patcher mid-install — whatever the label is
    // named. Only self-update (SelfUpdateEnabled, the 'thirdpartypatcher' label) installs it.
    if packageInstallsSelf(pkgPath: pkgPath) {
        Logger.log("🚫 \(label): package installs Third Party Patcher itself (\(SelfUpdate.packageID)) — not installing. Use SelfUpdateEnabled to update Third Party Patcher.")
        refusedSelfPackageLabels.insert(label)
        return false
    }
    Logger.log("📦 Running installer for \(label)...")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/installer")
    // -verboseR: machine-readable progress ("installer:%42.5", "installer:PHASE:…"),
    // read live for the window. Other lines are logged as before.
    process.arguments = ["-pkg", pkgPath, "-target", "/", "-verboseR"]
    let messages = LockedLines()
    let output: StreamedOutput
    do {
        LiveProgress.report(.installing(fraction: 0))
        output = try runStreaming(process, onStdout: { line in
            switch parseInstallerLine(line) {
            case .percent(let fraction): LiveProgress.report(.installing(fraction: fraction))
            case .phase:                 break      // the percentage says more than the phase name
            case .message(let text):     messages.append(text)
            }
        })
    } catch {
        Logger.log("❌ installer launch error for \(label): \(error)")
        return false
    }
    let logged = messages.joined.trimmingCharacters(in: .whitespacesAndNewlines)
    if !logged.isEmpty {
        Logger.log("   installer: \(logged)")
    }
    guard process.terminationStatus == 0 else {
        let errMsg = output.stderr
        Logger.log("❌ installer failed (exit \(process.terminationStatus)): \(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))")
        return false
    }
    return true
}


/// Reads the version that is actually installed on disk after a successful install.
/// Used when appNewVersion was unknown at staging time (e.g. pkgInDmg, where version
/// inspection is not supported). Priority: package receipt → app bundle Info.plist.
private func postInstallVersion(label: String, plist: [String: Any]) -> String? {
    let fm = FileManager.default

    // 1. Package receipt — most reliable for pkg-based installers.
    if let packageID = plist["packageID"] as? String, !packageID.isEmpty {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        p.arguments = ["--pkg-info-plist", packageID]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError  = Pipe()
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        if p.terminationStatus == 0,
           let dict = try? PropertyListSerialization.propertyList(
               from: pipe.fileHandleForReading.readDataToEndOfFile(),
               options: [], format: nil) as? [String: Any],
           let version = dict["pkg-version"] as? String,
           !version.isEmpty,
           !version.split(separator: ".").allSatisfy({ $0 == "0" }) {
            Logger.log("ℹ️ postInstallVersion: \(label) → \(version) (via pkgutil)")
            return version
        }
    }

    // 2. App bundle Info.plist in standard install locations.
    let versionKey = (plist["versionKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? "CFBundleShortVersionString"

    let appBundleName: String? = {
        if let n = plist["appName"] as? String, !n.isEmpty { return n }
        if let n = plist["name"]    as? String, !n.isEmpty { return n + ".app" }
        return nil
    }()

    let searchRoots = ["/Applications", "/Applications/Utilities"]

    if let appBundleName {
        for root in searchRoots {
            let appPath = "\(root)/\(appBundleName)"
            guard fm.fileExists(atPath: appPath) else { continue }
            if let dict = NSDictionary(contentsOfFile: "\(appPath)/Contents/Info.plist"),
               let version = dict[versionKey] as? String, !version.isEmpty {
                Logger.log("ℹ️ postInstallVersion: \(label) → \(version) (via bundle at \(appPath))")
                return version
            }
        }
    }

    // 3. Any .app path recorded in foundInstalls (covers non-standard locations).
    if let foundInstalls = plist["foundInstalls"] as? [[String: Any]] {
        for install in foundInstalls {
            guard let path = install["path"] as? String, path.hasSuffix(".app"),
                  fm.fileExists(atPath: path) else { continue }
            if let dict = NSDictionary(contentsOfFile: "\(path)/Contents/Info.plist"),
               let version = dict[versionKey] as? String, !version.isEmpty {
                Logger.log("ℹ️ postInstallVersion: \(label) → \(version) (via foundInstalls at \(path))")
                return version
            }
        }
    }

    Logger.log("ℹ️ postInstallVersion: could not determine installed version for \(label)")
    return nil
}

// MARK: - Rollback store

/// After a successful install: moves the installer into the rollback store when the label
/// is enrolled in RollbackLabels and eligible, otherwise deletes it as before. Any failure
/// to keep it falls back to deleting, so a full or unwritable store never leaves the file
/// behind in the staging cache, where it would be applied again.
private func keepForRollbackOrDelete(stagedFileURL: URL, label: String, type: String,
                                     version: String, plist: [String: Any], prefs: Preferences) {
    defer { try? FileManager.default.removeItem(at: stagedFileURL) }   // no-op once moved
    guard prefs.isRollbackEnrolled(label) else { return }
    if rollbackLowOnSpace("not keeping the \(label) v\(version) installer", prefs: prefs) { return }
    if let problem = RollbackStore.eligibilityProblem(type: type,
                                                      cliInstaller: plist["CLIInstaller"] as? String,
                                                      updateTool: plist["updateTool"] as? String) {
        Logger.log("↩️ Rollback: \(label) is enrolled but can't be rolled back (\(problem)) — installer not kept")
        return
    }
    guard !version.isEmpty else {
        Logger.log("↩️ Rollback: \(label) installed an unknown version — installer not kept")
        return
    }
    do {
        let evicted = try RollbackStore.capture(label: label, installer: stagedFileURL, version: version,
                                                type: type, teamID: plist["expectedTeamID"] as? String ?? "",
                                                source: .applied)
        Logger.log("↩️ Rollback: kept the \(label) v\(version) installer")
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackCaptured, version: version,
                            detail: RollbackSource.applied.rawValue)
        for old in evicted { Logger.verbose("↩️ Rollback: dropped \(label) v\(old.version)") }
    } catch {
        Logger.log("⚠️ Rollback: could not keep the \(label) v\(version) installer: \(error.localizedDescription)")
    }
    enforceRollbackCap(prefs: prefs)
}

/// True (and logs why) when the disk is too full to keep rollback installers: below
/// DiskMinimumFreeGBStage. Updates still install; they just leave nothing new to roll
/// back to. `what` finishes "Rollback: …", e.g. "not keeping the zoom v6.1 installer".
private func rollbackLowOnSpace(_ what: String, prefs: Preferences) -> Bool {
    let floor = prefs.diskMinimumFreeGBStage
    guard let disk = DiskSpace.current(), disk.isBelow(floorGB: floor) else { return false }
    Logger.log("💾 Rollback: \(what) — \(disk.summary), below DiskMinimumFreeGBStage (\(floor) GB)")
    return true
}

/// Deletes a label's rollback store, logging what happened. `reason` finishes the sentence
/// "Rollback: removed the store for <label> — …".
func purgeRollbackStore(label: String, reason: String) {
    guard FileManager.default.fileExists(atPath: RollbackStore.labelDirectory(for: label).path) else { return }
    do {
        try RollbackStore.purge(label: label)
        Logger.log("↩️ Rollback: removed the store for \(label) — \(reason)")
    } catch {
        Logger.log("⚠️ Rollback: could not remove the store for \(label): \(error.localizedDescription)")
    }
}

/// Reads a discovered plist, or nil.
private func discoveredPlist(for label: String) -> [String: Any]? {
    let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
}

/// Why a label's installers can't be kept, from its discovered plist, or nil when they can.
private func rollbackProblem(_ plist: [String: Any]) -> String? {
    RollbackStore.eligibilityProblem(type: plist["type"] as? String ?? "",
                                     cliInstaller: plist["CLIInstaller"] as? String,
                                     updateTool: plist["updateTool"] as? String)
}

private func formattedBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// Deletes kept installers until the store fits RollbackMaxCacheMB (see
/// RollbackStore.evictionPlan for the order). Logs when held labels alone exceed it.
func enforceRollbackCap(prefs: Preferences) {
    let capMB = prefs.rollbackMaxCacheMB
    guard capMB > 0 else { return }
    let capBytes = Int64(capMB) * 1_048_576
    var manifests: [String: RollbackManifest] = [:]
    var latest: [String: String] = [:]
    let holdList = Set(prefs.rollbackHoldConfigured)
    for label in RollbackStore.labels() {
        guard var m = RollbackStore.manifest(for: label) else { continue }
        // About to be rolled back: protect its installers as if already held.
        if m.hold == nil, holdList.contains(label) { m.hold = RollbackHoldState(version: "", since: Date()) }
        manifests[label] = m
        if let v = discoveredPlist(for: label)?["appNewVersion"] as? String, !v.isEmpty { latest[label] = v }
    }
    for e in RollbackStore.evictionPlan(manifests: manifests, latestVersions: latest, capBytes: capBytes) {
        do {
            try RollbackStore.evict(label: e.label, version: e.version)
            Logger.log("↩️ Rollback: deleted the \(e.label) v\(e.version) installer (\(formattedBytes(e.bytes))) to stay under RollbackMaxCacheMB (\(capMB) MB)")
        } catch {
            Logger.log("⚠️ Rollback: could not delete the \(e.label) v\(e.version) installer: \(error.localizedDescription)")
        }
    }
    let total = RollbackStore.totalBytes()
    if total > capBytes {
        Logger.log("⚠️ Rollback: the store holds \(formattedBytes(total)), over RollbackMaxCacheMB (\(capMB) MB); the rest belongs to held labels and is kept")
    }
}

/// Seeding: for each enrolled, eligible label that is up to date and has no kept
/// installer for its installed version, downloads that version once, so the first update
/// after enrolment leaves a version to roll back to. Kept only when the download's Team
/// ID verifies and its version is the installed version.
private func seedRollbackStore(prefs: Preferences, bandwidthLimit: String?) {
    if !prefs.rollbackLabelsConfigured.isEmpty,
       rollbackLowOnSpace("not seeding", prefs: prefs) { return }
    let capBytes = Int64(prefs.rollbackMaxCacheMB) * 1_048_576
    let fm = FileManager.default
    let plists = ((try? fm.contentsOfDirectory(at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "plist" }
        .map { $0.deletingPathExtension().lastPathComponent }
        .sorted()

    for label in plists where prefs.isRollbackEnrolled(label) {
        guard let plist = discoveredPlist(for: label), rollbackProblem(plist) == nil else { continue }
        let installed = plist["installedVersion"] as? String ?? ""
        let latest    = plist["appNewVersion"] as? String ?? ""
        guard plist["updateStatus"] as? String == UpdateStatus.upToDate.rawValue, !installed.isEmpty,
              latest.compare(installed, options: .numeric) == .orderedSame else { continue }
        if prefs.ignoreAppsInHomeFolder,
           let installs = plist["foundInstalls"] as? [[String: Any]], !installs.isEmpty,
           installs.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) { continue }

        let manifest = RollbackStore.manifest(for: label)
        if manifest?.hold != nil || manifest?.entry(for: installed) != nil
            || manifest?.wasEvictedForCap(installed) == true
            || manifest?.seedAttempt?.blocks(appNewVersion: latest) == true { continue }

        if capBytes > 0, RollbackStore.totalBytes() >= capBytes {
            Logger.log("↩️ Rollback: the store is at RollbackMaxCacheMB — seeding paused")
            return
        }

        guard let urlString = plist["downloadURL"] as? String, let url = URL(string: urlString),
              let teamID = plist["expectedTeamID"] as? String, !teamID.isEmpty,
              let type = plist["type"] as? String else { continue }

        func fail(_ reason: String, waitForNewVersion: Bool) {
            Logger.log("↩️ Rollback: could not seed \(label) v\(installed) — \(reason)")
            recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackSeedFailed, version: installed,
                                detail: reason, skipIfRepeat: true)
            do {
                try RollbackStore.recordSeedFailure(label: label, attempt: RollbackSeedAttempt(
                    appNewVersion: latest, date: Date(), reason: reason, waitForNewVersion: waitForNewVersion))
            } catch {
                Logger.log("⚠️ Rollback: could not record the seeding failure for \(label): \(error.localizedDescription)")
            }
        }

        Logger.log("--------------------------------------------------")
        Logger.log("↩️ Rollback: seeding \(label) v\(installed) (the installed version)")
        let workDir = AppConstants.patcherTempFolderURL.appendingPathComponent("rollback-seed-\(UUID().uuidString)")
        do { try fm.createDirectory(at: workDir, withIntermediateDirectories: true) } catch {
            Logger.log("⚠️ Rollback: could not create a work folder for \(label): \(error.localizedDescription)")
            continue
        }
        defer { try? fm.removeItem(at: workDir) }
        let file = workDir.appendingPathComponent(resolveDownloadFilename(from: url, label: label, type: type))

        switch downloadFile(from: url, to: file, bandwidthLimit: bandwidthLimit,
                            curlOptions: plist["curlOptions"] as? String) {
        case .success:
            break
        case .httpError(let status):
            fail("download failed (HTTP \(status))", waitForNewVersion: false); continue
        case .failed:
            fail("download failed", waitForNewVersion: false); continue
        }

        guard verifyTeamID(downloadedFilePath: file.path, type: type, expectedTeamID: teamID, label: label) else {
            fail("Team ID verification failed", waitForNewVersion: true); continue
        }

        // appCustomVersion labels report versions in their own scheme, so the file's
        // version isn't comparable; trust the label, as staging does.
        if ((plist["appCustomVersion"] as? String) ?? "").isEmpty {
            guard let fileVersion = extractVersionFromDownloadedApp(
                filePath: file.path, type: type, versionKey: plist["versionKey"] as? String,
                packageID: plist["packageID"] as? String, appName: plist["appName"] as? String,
                name: plist["name"] as? String, label: label) else {
                fail("the download's version could not be read", waitForNewVersion: true); continue
            }
            guard fileVersion.compare(installed, options: .numeric) == .orderedSame else {
                fail("the vendor now serves v\(fileVersion)", waitForNewVersion: true); continue
            }
        }

        do {
            try RollbackStore.capture(label: label, installer: file, version: installed, type: type,
                                      teamID: teamID, source: .seeded)
            Logger.log("↩️ Rollback: seeded \(label) v\(installed)")
            recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackCaptured, version: installed,
                                detail: RollbackSource.seeded.rawValue)
        } catch {
            fail("could not keep the download: \(error.localizedDescription)", waitForNewVersion: false)
        }
    }
}

/// When staging downloaded an update that turned out to be the installed version, keeps
/// it as the label's seed instead of discarding it, if the label wants one. Returns true
/// when the file was taken.
private func seedFromStagingDownload(label: String, file: URL, version: String, plist: [String: Any],
                                     prefs: Preferences) -> Bool {
    guard prefs.isRollbackEnrolled(label), rollbackProblem(plist) == nil,
          let type = plist["type"] as? String else { return false }
    let manifest = RollbackStore.manifest(for: label)
    guard manifest?.hold == nil, manifest?.entry(for: version) == nil,
          manifest?.wasEvictedForCap(version) != true else { return false }
    do {
        try RollbackStore.capture(label: label, installer: file, version: version, type: type,
                                  teamID: plist["expectedTeamID"] as? String ?? "", source: .seeded)
        Logger.log("↩️ Rollback: kept the download as the \(label) v\(version) seed")
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackCaptured, version: version,
                            detail: RollbackSource.seeded.rawValue)
        return true
    } catch {
        Logger.log("⚠️ Rollback: could not keep the \(label) v\(version) download: \(error.localizedDescription)")
        return false
    }
}

/// Just before an update replaces an enrolled app whose installed version has no kept
/// installer (it was behind when enrolled, so it couldn't be seeded), zips the outgoing
/// bundle into the store, so the update leaves a version to roll back to. The archive is
/// a zip holding one .app and installs through the zip path. A failure never blocks the
/// update.
private func archiveOutgoingBundleForRollback(label: String, plist: [String: Any],
                                              foundInstalls: [[String: Any]], newVersion: String,
                                              prefs: Preferences) {
    guard prefs.isRollbackEnrolled(label), rollbackProblem(plist) == nil else { return }
    let prior = plist["installedVersion"] as? String ?? ""
    guard !prior.isEmpty, prior != newVersion else { return }
    let manifest = RollbackStore.manifest(for: label)
    guard manifest?.hold == nil else { return }

    let fm = FileManager.default
    let copies = foundInstalls.filter {
        guard let path = $0["path"] as? String else { return false }
        return path.hasSuffix(".app") && fm.fileExists(atPath: path)
    }
    guard let install = copies.first(where: { $0["version"] as? String == prior }) ?? copies.first,
          let appPath = install["path"] as? String else { return }
    let version = (install["version"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? prior
    guard manifest?.entry(for: version) == nil, manifest?.wasEvictedForCap(version) != true else { return }

    let teamID = plist["expectedTeamID"] as? String ?? ""
    guard !teamID.isEmpty, extractTeamID(fromApp: appPath) == teamID else {
        Logger.log("↩️ Rollback: not archiving \(appPath) — its Team ID is not \(teamID)")
        return
    }

    if rollbackLowOnSpace("not archiving the outgoing \(label) v\(version)", prefs: prefs) { return }

    let workDir = AppConstants.patcherTempFolderURL.appendingPathComponent("rollback-bundle-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: workDir) }
    let zip = workDir.appendingPathComponent(((appPath as NSString).lastPathComponent as NSString)
        .deletingPathExtension + ".zip")
    let start = Date()
    do {
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", appPath, zip.path]
        ditto.standardOutput = Pipe()
        ditto.standardError = Pipe()
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            Logger.log("⚠️ Rollback: could not archive \(appPath) (ditto exit \(ditto.terminationStatus)) — updating without it")
            return
        }
        try RollbackStore.capture(label: label, installer: zip, version: version, type: "zip",
                                  teamID: teamID, source: .bundle)
        let size = RollbackStore.manifest(for: label)?.entry(for: version)?.sizeBytes ?? 0
        Logger.log("↩️ Rollback: archived the outgoing \(label) v\(version) (\(formattedBytes(size)), \(String(format: "%.1f", Date().timeIntervalSince(start)))s)")
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackCaptured, version: version,
                            detail: RollbackSource.bundle.rawValue)
    } catch {
        Logger.log("⚠️ Rollback: could not archive \(appPath): \(error.localizedDescription) — updating without it")
    }
}

/// Stage-phase upkeep: purges the stores of labels no longer enrolled (a held label keeps
/// its store until released), prunes files the manifests don't list, seeds newly enrolled
/// labels, then enforces RollbackMaxCacheMB.
func rollbackStoreUpkeep(prefs: Preferences, bandwidthLimit: String?) {
    pruneRollbackStore(prefs: prefs)
    seedRollbackStore(prefs: prefs, bandwidthLimit: bandwidthLimit)
    enforceRollbackCap(prefs: prefs)
}

private func pruneRollbackStore(prefs: Preferences) {
    for label in RollbackStore.labels() {
        if !prefs.isRollbackEnrolled(label) {
            if let hold = RollbackStore.manifest(for: label)?.hold {
                Logger.log("⚠️ Rollback: \(label) is no longer in RollbackLabels but is held at v\(hold.version) — store kept until released")
            } else {
                purgeRollbackStore(label: label, reason: "no longer in RollbackLabels")
                continue
            }
        }
        do {
            for path in try RollbackStore.pruneUnlisted(label: label) {
                Logger.log("↩️ Rollback: removed \(label)/\(path), which the manifest does not list")
            }
        } catch {
            Logger.log("⚠️ Rollback: could not tidy the store for \(label): \(error.localizedDescription)")
        }
    }
}

/// Writes the post-install metadata.json, recording installedTimestamp and preserving any
/// unknownVersionCheckCount. Removes the staged-file keys (appNewVersion, downloadURL,
/// stagedTimestamp) so the stage deduplication check does not falsely match on the next run.
// MARK: - Rollback pass (RollbackHold)

/// Labels stage and apply leave alone: listed in RollbackHold (the rollback pass rolls
/// them back), or rolled back and held until the pass releases them.
func rollbackHeldLabels(prefs: Preferences) -> Set<String> {
    Set(prefs.rollbackHoldConfigured).union(RollbackStore.heldLabels())
}

/// What the rollback pass last logged for each label, so a scheduled pass (every cycle)
/// logs a condition once when it appears and stays quiet while it lasts.
private struct RollbackPassNotes {
    private static let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("rollback_pass.json")
    let showAll: Bool
    private let last: [String: String]
    private var seen: [String: String] = [:]

    init(showAll: Bool) {
        self.showAll = showAll
        last = (try? Data(contentsOf: Self.url))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// Logs `message` for `label` when it is new (or every time when run by hand).
    mutating func note(_ label: String, _ message: String) {
        seen[label] = message
        if showAll || last[label] != message { Logger.log(message) } else { Logger.verbose(message) }
    }

    /// Keeps only what was noted this pass.
    func save() {
        guard seen != last else { return }
        if seen.isEmpty {
            try? FileManager.default.removeItem(at: Self.url)
        } else if let data = try? JSONEncoder().encode(seen) {
            try? data.write(to: Self.url, options: .atomic)
        }
    }
}

/// The rollback pass (`patcher rollback`). The scheduler runs it every cycle, after the
/// removal pass, while RollbackHold lists a label or any label is held. The installers are
/// already on disk, so it isn't gated by network, battery, metered network, Focus or the
/// apply disk floor. A rollback whose install won't fit in the space left waits, listed in
/// disk_held.json, with no window.
///
/// - A label taken out of RollbackHold is released: its hold is cleared and it goes back
///   to normal patching.
/// - Each label in RollbackHold that isn't rolled back yet (or moved off its held version)
///   has its kept installer checked and cloned into its cache folder, and all of them are
///   installed in one apply in rollback mode.
func runRollbackPass(showAll: Bool) {
    let prefs = Preferences()
    let holdList = prefs.rollbackHoldConfigured
    let holdSet = Set(holdList)
    var notes = RollbackPassNotes(showAll: showAll)
    defer { notes.save() }

    for label in RollbackStore.labels() where !holdSet.contains(label) {
        guard let m = RollbackStore.manifest(for: label), m.hold != nil || m.rollbackAttempt != nil else { continue }
        releaseRollbackHold(label: label)
    }

    let removal = Set(prefs.removalLabelsExcludedFromPatching)
    var installs: [String: RollbackInstall] = [:]
    var diskHeld: [String: DiskHeldItems.Item] = [:]
    defer {
        // The pass covers every RollbackHold label, so this replaces the list.
        var held = DiskHeldItems.load()
        if held.rollback != diskHeld {
            held.rollback = diskHeld
            do { try held.save() } catch {
                Logger.log("⚠️ Rollback: could not save \(DiskHeldItems.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }
    for label in holdList {
        if removal.contains(label) {
            notes.note(label, "⏭️ Rollback: \(label) is in RemovalLabels — removed, not rolled back")
            continue
        }
        guard prefs.isRollbackEnrolled(label) else {
            notes.note(label, "⚠️ Rollback: \(label) is in RollbackHold but not enrolled in RollbackLabels — can't roll back")
            continue
        }
        guard let plist = discoveredPlist(for: label) else {
            notes.note(label, "⚠️ Rollback: \(label) is in RollbackHold but isn't installed (no discovered app) — nothing to roll back")
            continue
        }
        if let problem = rollbackProblem(plist) {
            notes.note(label, "⚠️ Rollback: \(label) can't be rolled back — \(problem)")
            continue
        }
        let installed = plist["installedVersion"] as? String ?? ""
        guard !installed.isEmpty else {
            notes.note(label, "⚠️ Rollback: \(label) has no known installed version — not rolled back")
            continue
        }
        guard let manifest = RollbackStore.manifest(for: label) else {
            notes.note(label, "⚠️ Rollback: \(label) is not rollback-ready — no installer is kept")
            continue
        }

        switch manifest.rollbackDecision(installedVersion: installed) {
        case .holding:
            notes.note(label, "⏸️ Rollback: \(label) is held at \(installed)")
        case .alreadyAtPrevious(let version):
            do {
                try RollbackStore.setHold(label: label, version: version)
                markHeld(label: label)
                notes.note(label, "⏸️ Rollback: \(label) is already at previous version \(version) — held there")
            } catch {
                notes.note(label, "⚠️ Rollback: could not record the hold for \(label): \(error.localizedDescription)")
            }
        case .gaveUp(let version, let failures):
            notes.note(label, "🚫 Rollback: \(label) → \(version) failed \(failures) time(s) — not retried until \(label) is taken out of RollbackHold")
        case .notReady(let why):
            notes.note(label, "⚠️ Rollback: \(label) is not rollback-ready — \(why)")
        case .rollBack(let entry, let drift):
            if drift {
                // Every time, not once: the app's own updater is fighting the hold.
                Logger.log("⚠️ Rollback: \(label) changed to \(installed) while held at \(entry.version) — its own updater is probably still on; rolling back again")
                recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.heldVersionDrift, version: entry.version,
                                    fromVersion: entry.version, toVersion: installed)
            }
            // A rollback ignores the apply floor (it's urgent), but not the space the
            // install itself needs: without it the rollback window would open every cycle
            // only to skip. Kept installers that can be downloaded again go first.
            let need = DiskSpace.applyNeed(stagedBytes: entry.sizeBytes)
            if !rollbackFits(need: need, sparing: holdSet) {
                notes.note(label, "💾 Rollback: \(label) → \(entry.version) waiting for disk space — needs about \(formattedBytes(need)) to install")
                diskHeld[label] = DiskHeldItems.Item(needBytes: need, date: Date())
                continue
            }
            guard cloneFromRollbackStore(label: label, entry: entry, plist: plist) else {
                notes.note(label, "⚠️ Rollback: \(label) → \(entry.version) not started (see above)")
                continue
            }
            notes.note(label, "↩️ Rollback: \(label) \(installed) → \(entry.version)")
            installs[label] = RollbackInstall(version: entry.version, type: entry.type)
        }
    }

    guard !installs.isEmpty else { return }
    applyUpdates(rollback: installs)
    // A clone left behind by a skip or failure is removed; the next pass clones again.
    for label in installs.keys { removeStagedInstallFileIfPresent(label: label) }
}

/// True when an install needing `need` bytes leaves the apply reserve free, after deleting
/// kept installers (of labels not in `sparing`) that can be downloaded again if needed.
/// True when the space can't be read.
private func rollbackFits(need: Int64, sparing: Set<String>) -> Bool {
    guard let disk = DiskSpace.current() else { return true }
    let reserve = DiskSpace.applyReserveBytes
    let result = RollbackStore.reclaimSpace(
        disk: disk, sparing: sparing,
        latestVersion: { discoveredPlist(for: $0)?["appNewVersion"] as? String },
        while: { !$0.fits(needBytes: need, reserveBytes: reserve) })
    for r in result.reclaimed {
        let e = r.eviction
        if let error = r.error {
            Logger.log("⚠️ Rollback: could not delete the kept \(e.label) v\(e.version) installer to make room: \(error.localizedDescription)")
        } else {
            Logger.log("💾 Rollback: deleted the kept \(e.label) v\(e.version) installer (\(formattedBytes(e.bytes))) to make room; it can be downloaded again.")
        }
    }
    return result.disk.fits(needBytes: need, reserveBytes: reserve)
}

/// Checks a kept installer (checksum and Team ID) and clones it into the label's cache
/// folder, replacing anything staged there. Used for a rollback (so a staged forward
/// update can't be applied over it) and for a release that re-applies the kept newer
/// version. A file that fails a check is deleted from the store. True when the clone is
/// in place.
private func cloneFromRollbackStore(label: String, entry: RollbackEntry, plist: [String: Any]) -> Bool {
    let fm = FileManager.default
    let source = RollbackStore.fileURL(of: entry, label: label)
    func drop(_ why: String) -> Bool {
        Logger.log("❌ Rollback: the kept \(label) v\(entry.version) installer \(why) — deleted from the store")
        try? RollbackStore.removeEntry(label: label, version: entry.version)
        return false
    }
    guard fm.fileExists(atPath: source.path) else { return drop("is missing") }
    guard (try? RollbackStore.sha256(of: source)) == entry.sha256 else { return drop("failed its checksum") }
    let teamID = entry.teamID.isEmpty ? (plist["expectedTeamID"] as? String ?? "") : entry.teamID
    if !teamID.isEmpty,
       !verifyTeamID(downloadedFilePath: source.path, type: entry.type, expectedTeamID: teamID, label: label) {
        return drop("failed its Team ID check (expected \(teamID))")
    }

    removeStagedInstallFileIfPresent(label: label)
    let cacheDir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
    let clone = cacheDir.appendingPathComponent(source.lastPathComponent)
    do {
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: clone.path) { try fm.removeItem(at: clone) }
        try fm.copyItem(at: source, to: clone)   // an APFS clone: no extra space
        return true
    } catch {
        Logger.log("❌ Rollback: could not stage the \(label) v\(entry.version) installer: \(error.localizedDescription)")
        return false
    }
}

/// Sets a held label's discovered status to `held`, so it drops out of pending counts
/// before the next check.
private func markHeld(label: String) {
    guard let plist = discoveredPlist(for: label),
          plist["updateStatus"] as? String == UpdateStatus.updateRequired.rawValue else { return }
    updateDiscoveredPlist(label: label, updates: ["updateStatus": UpdateStatus.held.rawValue])
}

/// After a successful rollback install: records the hold and the version now on disk.
private func finishRollback(label: String, fromVersion: String, toVersion: String) {
    let plist = discoveredPlist(for: label)
    let latest = plist?["appNewVersion"] as? String ?? ""
    let status: UpdateStatus = latest.compare(toVersion, options: .numeric) == .orderedDescending ? .held : .upToDate
    updateDiscoveredPlist(label: label, updates: ["installedVersion": toVersion, "updateStatus": status.rawValue])
    do {
        try RollbackStore.setHold(label: label, version: toVersion)
    } catch {
        Logger.log("⚠️ Rollback: could not record the hold for \(label): \(error.localizedDescription)")
    }
    Logger.log("✅ Rolled back \(label) \(fromVersion) → \(toVersion); held until it is taken out of RollbackHold")
    recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rolledBack, version: toVersion,
                        fromVersion: fromVersion, toVersion: toVersion)
    appendWebhookRollback(label: label, displayName: plist?["name"] as? String ?? label,
                          outcome: "rolledBack", fromVersion: fromVersion, toVersion: toVersion)
}

/// After a failed rollback install: counts it, and gives up at the apply-failure threshold.
private func noteRollbackFailure(label: String, version: String, threshold: Int) {
    do {
        let attempt = try RollbackStore.recordRollbackFailure(label: label, version: version, threshold: threshold)
        let reason = attempt.gaveUp
            ? "installation failed \(attempt.failures) time(s) — giving up until it is taken out of RollbackHold"
            : "installation failed (\(attempt.failures)/\(max(threshold, 1))) — retrying next cycle"
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackFailed, version: version, detail: reason)
        let plist = discoveredPlist(for: label)
        appendWebhookRollback(label: label, displayName: plist?["name"] as? String ?? label, outcome: "failed",
                              fromVersion: plist?["installedVersion"] as? String, toVersion: version, reason: reason)
        if attempt.gaveUp {
            Logger.log("🚫 Rollback: \(label) → \(version) failed \(attempt.failures) time(s) — giving up until \(label) is taken out of RollbackHold")
        } else {
            Logger.log("❌ Rollback: \(label) → \(version) failed (\(attempt.failures)/\(max(threshold, 1))) — retrying next cycle")
        }
    } catch {
        Logger.log("⚠️ Rollback: could not record the failed rollback of \(label): \(error.localizedDescription)")
    }
}

/// Releases a label that has left RollbackHold. The label goes back to normal patching:
/// it is re-run to get the latest version, and when that is still the version kept in the
/// store's current slot, the kept installer is staged so no download is needed. Either
/// way the update then waits for the user like any other (deferrals, deadlines and
/// blocking-process rules apply).
private func releaseRollbackHold(label: String) {
    let hold: RollbackHoldState?
    do {
        hold = try RollbackStore.clearHold(label: label)
    } catch {
        Logger.log("⚠️ Rollback: could not release \(label): \(error.localizedDescription)")
        return
    }
    guard let hold else {
        Logger.log("ℹ️ Rollback: \(label) left RollbackHold — failed rollback attempts cleared")
        return
    }
    Logger.log("▶️ Rollback: \(label) released from \(hold.version) — back to normal patching")
    recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackReleased, version: hold.version)
    appendWebhookRollback(label: label, displayName: discoveredPlist(for: label)?["name"] as? String ?? label,
                          outcome: "released", fromVersion: hold.version, toVersion: nil)

    // Re-run the label now that the hold is gone, so its status reflects the latest
    // version. Offline, fall back to the version the last check recorded.
    let plist: [String: Any]
    if let refreshed = refreshDiscoveredPlist(label: label, forceInstall: false, bypassUpdateDelay: false) {
        plist = refreshed
    } else {
        Logger.log("ℹ️ Rollback: could not re-run \(label) — using the last checked version")
        guard var stored = discoveredPlist(for: label) else { return }
        if stored["updateStatus"] as? String == UpdateStatus.held.rawValue {
            let installed = stored["installedVersion"] as? String ?? ""
            let latest = stored["appNewVersion"] as? String ?? ""
            let status: UpdateStatus = latest.isEmpty ? .unknown
                : latest.compare(installed, options: .numeric) == .orderedDescending ? .updateRequired : .upToDate
            updateDiscoveredPlist(label: label, updates: ["updateStatus": status.rawValue])
            stored["updateStatus"] = status.rawValue
        }
        plist = stored
    }
    restageKeptVersionOnRelease(label: label, plist: plist)
}

/// After a release: when the latest version is the one kept in the store's current slot
/// (the version the label was rolled back from), stages that installer instead of
/// downloading it again. Anything else is left to the next stage.
func restageKeptVersionOnRelease(label: String, plist: [String: Any]) {
    guard plist["updateStatus"] as? String == UpdateStatus.updateRequired.rawValue else { return }
    let latest = plist["appNewVersion"] as? String ?? ""
    guard !latest.isEmpty,
          let entry = RollbackStore.manifest(for: label)?.currentEntry,
          entry.version == latest else {
        Logger.log("ℹ️ Rollback: \(label) \(latest) is not kept — the next stage downloads it")
        return
    }
    let type = plist["type"] as? String ?? ""
    guard entry.type == type else {
        // A bundle archive (zip) can't be installed as a dmg or pkg update.
        Logger.log("ℹ️ Rollback: the kept \(label) v\(latest) is a \(entry.type), not a \(type) — the next stage downloads it")
        return
    }
    guard cloneFromRollbackStore(label: label, entry: entry, plist: plist) else { return }
    writeCacheMetadata(label: label, appNewVersion: latest,
                       downloadURL: plist["downloadURL"] as? String ?? "",
                       timestamp: ISO8601DateFormatter().string(from: Date()))
    Logger.log("▶️ Rollback: staged the kept \(label) v\(latest) installer — no download needed")
    recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.rollbackReapplied, version: latest)
}

private func appendCacheInstallTimestamp(label: String, timestamp: String, labelCacheURL: URL) {
    let metadataURL = labelCacheURL.appendingPathComponent("metadata.json")
    var metadata: [String: Any] = [:]
    if let data = try? Data(contentsOf: metadataURL),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        metadata = json
    }
    // Strip staged-file fields — they're no longer valid once the file has been applied and removed
    metadata.removeValue(forKey: "appNewVersion")
    metadata.removeValue(forKey: "downloadURL")
    metadata.removeValue(forKey: "stagedTimestamp")
    metadata["installedTimestamp"] = timestamp
    do {
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: metadataURL, options: .atomic)
    } catch {
        Logger.log("⚠️ Failed to write install timestamp for \(label): \(error)")
    }
}


// MARK: - Download and Stage Updates

func downloadAndStageUpdates(bypassBandwidthLimit: Bool = false,
                             bypassIgnoreHomeFolder: Bool = false,
                             bypassUpdateDelay: Bool = false,
                             labelFilter: String? = nil,
                             onDownloadStart: ((Int, Int, String, String) -> Void)? = nil,
                             onDownloadComplete: ((Int, Int) -> Void)? = nil) {
    let stageStart = Date()
    let iso = ISO8601DateFormatter()
    Logger.log("⬇️ Staging started at \(iso.string(from: stageStart))")
    let sleepAssertion = IdleSleepAssertion(reason: "staging")
    defer { sleepAssertion.release() }

    let prefs = Preferences()
    Logger.log("📋 Preferences source: \(prefs.source)")
    let failThreshold = prefs.stageDownloadFailThreshold
    let stageFloorGB = prefs.diskMinimumFreeGBStage
    let applyFloorGB = prefs.diskMinimumFreeGBApply
    let bandwidthLimit: String? = bypassBandwidthLimit ? nil : prefs.downloadBandwidthLimit
    if bypassBandwidthLimit {
        Logger.log("⚡ Bandwidth limit bypassed (stageOnDemand)")
    } else if let bandwidthLimit {
        Logger.log("🐢 Bandwidth limit active: \(bandwidthLimit)/s")
    }
    let ignoreAppsInHomeFolder = prefs.ignoreAppsInHomeFolder && !bypassIgnoreHomeFolder
    if bypassIgnoreHomeFolder && prefs.ignoreAppsInHomeFolder {
        Logger.log("⚡ IgnoreAppsInHomeFolder bypassed (self-service install)")
    }
    let ignoreUnknownVersionLabels = prefs.ignoreUnknownVersionLabels
    let unknownVersionCheckIntervalDays = prefs.unknownVersionCheckIntervalDays
    let versionMismatchThrottleDays = prefs.versionMismatchThrottleDays
    let currentInstallomatorVersion = loadEffectiveLabelsVersion()

    // Load previous apply broken state (versions abandoned after install failures)
    let previousApplyBrokenState = loadApplyBrokenState()
    var applyBrokenVersions = previousApplyBrokenState.brokenVersions

    // Load previous stage broken state. Each label's failures carry over until its own
    // label file changes; a new Managed Labels version resets them all.
    var labelHashCache: [String: String?] = [:]
    func currentLabelHash(_ label: String) -> String? {
        if let cached = labelHashCache[label] { return cached }
        let hash = resolveLabel(name: label).flatMap { LabelManifest.hashes(of: [$0])[label] }
        labelHashCache[label] = hash
        return hash
    }
    let managedLabelsVersion = loadManagedLabelsVersion()
    let previousStageState = loadStageBrokenState()
    let carried = StageBrokenState.carriedOver(
        brokenLabels: previousStageState.labels, failedAttempts: previousStageState.failedAttempts,
        recordedHashes: previousStageState.labelHashes,
        recordedManagedVersion: previousStageState.managedLabelsVersion, managedVersion: managedLabelsVersion,
        currentHash: currentLabelHash)
    let stageBrokenAutoSkip = carried.state.brokenLabels
    var stageFailedAttempts = carried.state.failedAttempts
    var newlyStageBrokenLabels: [String] = []
    if !carried.reset.isEmpty {
        let why = previousStageState.managedLabelsVersion.map { $0 != managedLabelsVersion } == true
            ? "Managed Labels version changed" : "label file changed"
        Logger.log("ℹ️ Resetting stage failures (\(why)): \(carried.reset.joined(separator: ", "))")
    }

    if !stageBrokenAutoSkip.isEmpty {
        Logger.log("ℹ️ \(stageBrokenAutoSkip.count) stage-broken label(s) will be skipped (threshold: \(failThreshold))")
    }

    let discoveredFolderURL = AppConstants.patcherDiscoveredFolderURL
    let fileManager = FileManager.default

    do {
        var plistFiles = try fileManager.contentsOfDirectory(at: discoveredFolderURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let labelFilter {
            plistFiles = plistFiles.filter { $0.deletingPathExtension().lastPathComponent == labelFilter }
        }

        var stagedCount = 0
        var alreadyStagedCount = 0
        var skippedCount = 0
        var brokenSkippedCount = 0
        var unknownIgnoredCount = 0
        var unknownThrottledCount = 0
        var versionMismatchThrottledCount = 0
        var unknownCheckedUpToDateCount = 0
        var failedCount = 0
        var diskHeldCount = 0
        var diskHeldStage: [String: DiskHeldItems.Item] = [:]

        // Pre-count items that will actually be downloaded, for progress reporting.
        let stageTotal: Int = onDownloadStart != nil ? countStageableUpdates() : 0
        var stagingCount = 0

        let heldLabels = rollbackHeldLabels(prefs: prefs)

        for plistURL in plistFiles {
            let label = plistURL.deletingPathExtension().lastPathComponent

            // RollbackHold: the rollback pass owns this label until it is released.
            if heldLabels.contains(label) {
                Logger.log("--------------------------------------------------")
                Logger.log("⏸️ Skipping \(label) — held by RollbackHold")
                skippedCount += 1
                continue
            }

            // Skip stage-broken labels
            if stageBrokenAutoSkip.contains(label) {
                Logger.log("--------------------------------------------------")
                Logger.log("🚫 Skipping \(label) — marked stage-broken (failed \(stageFailedAttempts[label] ?? failThreshold)+ times)")
                brokenSkippedCount += 1
                continue
            }

            // A label file that can't work isn't staged from, and doesn't count as a failure.
            if let labelFileURL = resolveLabel(name: label),
               let problem = LabelValidation.problem(label: label, fileURL: labelFileURL) {
                Logger.log("--------------------------------------------------")
                logInvalidLabel(label, fileURL: labelFileURL, problem: problem)
                skippedCount += 1
                continue
            }

            guard let plistData = try? Data(contentsOf: plistURL),
                  var plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
                Logger.log("⚠️ Could not read plist for \(label)")
                continue
            }

            // Only stage items that need an update or have unknown status
            let updateStatus = plist["updateStatus"] as? String ?? ""
            guard updateStatus == UpdateStatus.updateRequired.rawValue || updateStatus == UpdateStatus.unknown.rawValue else {
                Logger.log("--------------------------------------------------")
                Logger.log("⏭️ Skipping \(label) — status: \(updateStatus)")
                skippedCount += 1
                continue
            }

            // Skip if all installs are in a home folder and IgnoreAppsInHomeFolder is enabled
            if ignoreAppsInHomeFolder,
               let foundInstalls = plist["foundInstalls"] as? [[String: Any]],
               !foundInstalls.isEmpty,
               foundInstalls.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) {
                Logger.log("--------------------------------------------------")
                Logger.log("⏭️ Skipping \(label) — all installs are in /Users/ (IgnoreAppsInHomeFolder)")
                skippedCount += 1
                continue
            }

            // Apply unknown-version policy: preference skip or time-based throttle
            if updateStatus == UpdateStatus.unknown.rawValue {
                if ignoreUnknownVersionLabels {
                    Logger.log("--------------------------------------------------")
                    Logger.log("⏭️ Skipping \(label) — unknown version items ignored (IgnoreUnknownVersionLabels)")
                    unknownIgnoredCount += 1
                    continue
                }
                if unknownVersionThrottleActive(label: label, intervalDays: unknownVersionCheckIntervalDays) {
                    Logger.log("--------------------------------------------------")
                    Logger.log("⏳ Skipping \(label) — unknown version check within \(unknownVersionCheckIntervalDays)-day throttle window")
                    unknownThrottledCount += 1
                    continue
                }
            }

            var appNewVersion = plist["appNewVersion"] as? String ?? ""

            // Skip labels whose last-attempted install version was abandoned after repeated failures.
            // If a newer version is now available, clear the broken state and allow staging to proceed.
            if let brokenVersion = applyBrokenVersions[label] {
                if appNewVersion == brokenVersion || appNewVersion.isEmpty {
                    Logger.log("--------------------------------------------------")
                    Logger.log("🚫 Skipping \(label) — v\(brokenVersion) was abandoned after \(prefs.applyFailThreshold) install failures")
                    brokenSkippedCount += 1
                    continue
                } else {
                    Logger.log("ℹ️ \(label) has new version v\(appNewVersion) (was broken at v\(brokenVersion)) — clearing apply-broken state")
                    applyBrokenVersions.removeValue(forKey: label)
                }
            }

            // Throttle re-downloads for labels where a previous download found the script-reported
            // version didn't match the actual packaged version. Invalidated automatically when
            // appNewVersion changes (meaning a genuine new release appeared).
            if updateStatus == UpdateStatus.updateRequired.rawValue {
                if unknownVersionThrottleActive(label: label, intervalDays: versionMismatchThrottleDays, currentAppNewVersion: appNewVersion) {
                    Logger.log("--------------------------------------------------")
                    Logger.log("⏳ Skipping \(label) — previously downloaded version matched installed, within \(versionMismatchThrottleDays)-day throttle window")
                    versionMismatchThrottledCount += 1
                    continue
                }
            }

            guard var downloadURLString = plist["downloadURL"] as? String, !downloadURLString.isEmpty,
                  var downloadURL = URL(string: downloadURLString) else {
                Logger.log("--------------------------------------------------")
                Logger.log("⚠️ Invalid or missing downloadURL for \(label)")
                failedCount += 1
                continue
            }

            guard let expectedTeamID = plist["expectedTeamID"] as? String, !expectedTeamID.isEmpty else {
                Logger.log("--------------------------------------------------")
                Logger.log("⚠️ Missing expectedTeamID for \(label)")
                failedCount += 1
                continue
            }

            guard let type = plist["type"] as? String, !type.isEmpty else {
                Logger.log("--------------------------------------------------")
                Logger.log("⚠️ Missing type for \(label)")
                failedCount += 1
                continue
            }

            // Check if this exact version and URL is already staged in the cache
            if StagedCache.isStaged(label: label, appNewVersion: appNewVersion, downloadURL: downloadURLString) {
                Logger.log("--------------------------------------------------")
                Logger.log("✅ Already staged: \(label) v\(appNewVersion) — skipping download")
                alreadyStagedCount += 1
                continue
            }

            // Low disk space: stop before this download. Nothing left counts as a failure;
            // a later stage run picks up where this one stopped.
            if let disk = DiskSpace.current(),
               let reason = disk.blockReason(for: .stage, stageFloorGB: stageFloorGB, applyFloorGB: 0) {
                Logger.log("--------------------------------------------------")
                Logger.log("💾 Stage stopped before \(label) — \(reason). The remaining downloads wait for free space.")
                break
            }

            Logger.log("--------------------------------------------------")
            Logger.log("⬇️ Staging: \(label) v\(appNewVersion) (\(type))")
            Logger.log("   URL: \(downloadURLString)")

            stagingCount += 1
            let displayName: String = {
                guard let data = try? Data(contentsOf: plistURL),
                      let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                      let name = dict["name"] as? String, !name.isEmpty else { return label }
                return name
            }()
            onDownloadStart?(stagingCount, stageTotal, displayName, label)

            // Create per-label cache directory
            let labelCacheURL = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
            do {
                try fileManager.createDirectory(at: labelCacheURL, withIntermediateDirectories: true)
            } catch {
                Logger.log("❌ Failed to create cache directory for \(label): \(error)")
                failedCount += 1
                continue
            }

            let resolved = resolveDownloadFilenameAndSize(from: downloadURL, label: label, type: type)
            var fileName = resolved.fileName
            Logger.log("   File: \(fileName)")
            var destinationURL = labelCacheURL.appendingPathComponent(fileName)

            // Too big for the space left: skip just this one, so smaller updates still
            // download. The download plus its unpacking must leave the apply floor free.
            // Not a failure; the label waits in disk_held.json until it fits.
            if let size = resolved.contentLength, let disk = DiskSpace.current() {
                let need = DiskSpace.stageNeed(downloadBytes: size, type: type)
                let reserve = DiskSpace.stageReserveBytes(applyFloorGB: applyFloorGB)
                Logger.log("   Size: \(formattedBytes(size)) (needs about \(formattedBytes(need)) to stage; \(disk.summary))")
                if !disk.fits(needBytes: need, reserveBytes: reserve) {
                    Logger.log("💾 Skipping \(label) — needs about \(formattedBytes(need)) and would leave less than \(formattedBytes(reserve)) free. It downloads once there is room.")
                    diskHeldStage[label] = DiskHeldItems.Item(needBytes: need, date: Date())
                    diskHeldCount += 1
                    onDownloadComplete?(stagingCount, stageTotal)
                    continue
                }
            }

            var curlOptions = plist["curlOptions"] as? String
            if let curlOptions, !curlOptions.isEmpty {
                Logger.log("   curlOptions: \(curlOptions)")
            }

            // Download
            Logger.log("⬇️ Downloading \(fileName)...")
            var downloadResult = downloadFile(from: downloadURL, to: destinationURL, bandwidthLimit: bandwidthLimit, curlOptions: curlOptions)

            // A 401/403/410 usually means a signed/expiring downloadURL lapsed between the check and
            // this stage (display assertion held off staging, or check/stage intervals far apart).
            // Re-run the label once for a fresh URL and retry before counting a failure.
            if case .httpError(let status) = downloadResult, [401, 403, 410].contains(status) {
                Logger.log("🔄 HTTP \(status) for \(label) — re-running label to refresh downloadURL")
                let wasInstalled = !(plist["installedVersion"] as? String ?? "").isEmpty
                if let refreshed = refreshDiscoveredPlist(label: label, forceInstall: !wasInstalled,
                                                          bypassUpdateDelay: bypassUpdateDelay) {
                    let refreshedStatus = refreshed["updateStatus"] as? String ?? ""
                    let refreshedURLString = refreshed["downloadURL"] as? String ?? ""
                    if refreshedStatus != UpdateStatus.updateRequired.rawValue && refreshedStatus != UpdateStatus.unknown.rawValue {
                        Logger.log("ℹ️ \(label) is now '\(refreshedStatus)' after refresh — not retrying")
                        onDownloadComplete?(stagingCount, stageTotal)
                        skippedCount += 1
                        continue
                    } else if refreshed["type"] as? String != type || refreshed["expectedTeamID"] as? String != expectedTeamID {
                        Logger.log("ℹ️ \(label) type or Team ID changed after refresh — will stage on next run")
                        onDownloadComplete?(stagingCount, stageTotal)
                        skippedCount += 1
                        continue
                    } else if refreshedURLString == downloadURLString {
                        Logger.log("⚠️ Refresh returned the same downloadURL for \(label) — not retrying")
                    } else if let refreshedURL = URL(string: refreshedURLString) {
                        plist = refreshed
                        appNewVersion = refreshed["appNewVersion"] as? String ?? ""
                        downloadURLString = refreshedURLString
                        downloadURL = refreshedURL
                        curlOptions = refreshed["curlOptions"] as? String
                        fileName = resolveDownloadFilename(from: downloadURL, label: label, type: type)
                        destinationURL = labelCacheURL.appendingPathComponent(fileName)
                        Logger.log("   Refreshed URL: \(downloadURLString)")
                        Logger.log("⬇️ Retrying download of \(fileName)...")
                        downloadResult = downloadFile(from: downloadURL, to: destinationURL, bandwidthLimit: bandwidthLimit, curlOptions: curlOptions)
                    }
                } else {
                    Logger.log("⚠️ Label refresh failed for \(label) — not retrying")
                }
            }

            onDownloadComplete?(stagingCount, stageTotal)   // advance progress bar regardless of outcome
            guard case .success = downloadResult else {
                let reason: String
                if case .httpError(let status) = downloadResult {
                    reason = "Download failed (HTTP \(status))"
                } else {
                    reason = "Download failed"
                }
                Logger.log("❌ \(reason) for \(label)")
                failedCount += 1
                // Out of space: not the label's fault, so it isn't counted, and the
                // downloads after it would fail the same way.
                if let disk = DiskSpace.current(), disk.explainsFailure(floorGB: stageFloorGB) {
                    try? fileManager.removeItem(at: destinationURL)
                    Logger.log("💾 The disk is nearly full (\(disk.summary)) — not counted as a failure for \(label). Stage stopped; the remaining downloads wait for free space.")
                    break
                }
                let attempts = (stageFailedAttempts[label] ?? 0) + 1
                stageFailedAttempts[label] = attempts
                Logger.log("   Failure count for \(label): \(attempts)/\(failThreshold)")
                if attempts >= prefs.webhookStageFailureThreshold {
                    let displayName = plist["name"] as? String ?? label
                    appendWebhookStageFailure(label: label, displayName: displayName,
                                              reason: reason, consecutiveFailures: attempts)
                }
                if attempts >= failThreshold {
                    Logger.log("🚫 \(label) reached failure threshold — marking as stage-broken")
                    newlyStageBrokenLabels.append(label)
                }
                continue
            }
            Logger.log("✅ Download complete: \(destinationURL.path)")

            // Verify team ID
            Logger.log("🔍 Verifying Team ID for \(label) (expected: \(expectedTeamID))...")
            guard verifyTeamID(downloadedFilePath: destinationURL.path, type: type, expectedTeamID: expectedTeamID, label: label) else {
                Logger.log("❌ Team ID verification failed for \(label) — removing download")
                try? fileManager.removeItem(at: destinationURL)
                failedCount += 1
                let attempts = (stageFailedAttempts[label] ?? 0) + 1
                stageFailedAttempts[label] = attempts
                Logger.log("   Failure count for \(label): \(attempts)/\(failThreshold)")
                if attempts >= prefs.webhookStageFailureThreshold {
                    let displayName = plist["name"] as? String ?? label
                    appendWebhookStageFailure(label: label, displayName: displayName,
                                              reason: "Team ID verification failed", consecutiveFailures: attempts)
                }
                if attempts >= failThreshold {
                    Logger.log("🚫 \(label) reached failure threshold — marking as stage-broken")
                    newlyStageBrokenLabels.append(label)
                }
                continue
            }

            // Success — clear any previous failure count for this label
            stageFailedAttempts.removeValue(forKey: label)

            Logger.log("✅ Team ID verified for \(label)")

            // Always inspect the downloaded file to verify the actual version.
            // Scripts can report an appNewVersion that doesn't match what was packaged
            // (e.g. Spotify), which would cause unnecessary stage/apply cycles.
            let installedVersion = plist["installedVersion"] as? String ?? ""
            let versionKey       = plist["versionKey"]       as? String
            let packageID        = plist["packageID"]         as? String
            let appName          = plist["appName"]           as? String
            let name             = plist["name"]              as? String
            let expectedLabel    = appNewVersion.isEmpty ? "unknown" : appNewVersion

            // A label with an appCustomVersion function reports the installed version in its
            // own scheme (e.g. foxitpdfreader trims CFBundleShortVersionString to 3 components),
            // and appNewVersion is written to match it. The raw bundle version of the download
            // is not comparable to either — 2026.2.1.72098 sorts after 2026.2.1, so trusting it
            // staged an "update" that never stopped being newer than installed. Trust the label.
            let usesCustomVersion = !((plist["appCustomVersion"] as? String) ?? "").isEmpty
            if usesCustomVersion && !appNewVersion.isEmpty {
                Logger.log("ℹ️ \(label) resolves its installed version with appCustomVersion — staging with script-reported version \(appNewVersion) (downloaded file version not compared)")
                cleanLabelCache(labelCacheURL, keeping: fileName)
                writeCacheMetadata(label: label, appNewVersion: appNewVersion, downloadURL: downloadURLString, timestamp: iso.string(from: Date()))
                recordStaged(label: label, availableVersion: appNewVersion, downloadURL: downloadURLString,
                             stagedFilePath: labelCacheURL.appendingPathComponent(fileName).path, date: Date())
                stagedCount += 1
                continue
            }

            Logger.log("🔍 Verifying downloaded version for \(label) (expected: \(expectedLabel), installed: \(installedVersion.isEmpty ? "unknown" : installedVersion))…")

            if let downloadedVersion = extractVersionFromDownloadedApp(
                filePath: destinationURL.path, type: type,
                versionKey: versionKey, packageID: packageID,
                appName: appName, name: name, label: label) {

                Logger.log("   Downloaded version: \(downloadedVersion)")
                if !appNewVersion.isEmpty && downloadedVersion != appNewVersion {
                    Logger.log("⚠️ Version mismatch for \(label): script reported \(appNewVersion), downloaded file is \(downloadedVersion)")
                }

                let versionOrder = installedVersion.isEmpty
                    ? ComparisonResult.orderedDescending
                    : downloadedVersion.compare(installedVersion, options: .numeric)

                if versionOrder == .orderedSame {
                    Logger.log("👍 No update needed — downloaded version matches installed (\(downloadedVersion))")
                    if !seedFromStagingDownload(label: label, file: destinationURL, version: installedVersion,
                                                plist: plist, prefs: prefs) {
                        try? fileManager.removeItem(at: destinationURL)
                    }
                    updateDiscoveredPlist(label: label, updates: ["appNewVersion": downloadedVersion])
                    writeUnknownCheckMetadata(label: label, timestamp: iso.string(from: Date()), appNewVersion: appNewVersion, labelCacheURL: labelCacheURL)
                    unknownCheckedUpToDateCount += 1
                } else if versionOrder == .orderedAscending {
                    Logger.log("⏬ Would downgrade \(label): downloaded \(downloadedVersion) is older than installed \(installedVersion) — skipping")
                    try? fileManager.removeItem(at: destinationURL)
                    updateDiscoveredPlist(label: label, updates: ["appNewVersion": downloadedVersion, "updateStatus": UpdateStatus.wouldDowngrade.rawValue])
                    writeUnknownCheckMetadata(label: label, timestamp: iso.string(from: Date()), appNewVersion: appNewVersion, labelCacheURL: labelCacheURL)
                    unknownCheckedUpToDateCount += 1
                } else {
                    // Update confirmed — stage with the actual downloaded version
                    let arrow = installedVersion.isEmpty ? downloadedVersion : "\(installedVersion) → \(downloadedVersion)"
                    Logger.log("⬆️ Update confirmed: \(arrow)")
                    recordUpdateFoundIfNeeded(label: label, installedVersion: installedVersion,
                                              availableVersion: downloadedVersion, date: Date())
                    updateDiscoveredPlist(label: label, updates: [
                        "appNewVersion": downloadedVersion,
                        "updateStatus": UpdateStatus.updateRequired.rawValue
                    ])
                    cleanLabelCache(labelCacheURL, keeping: fileName)
                    writeCacheMetadata(label: label, appNewVersion: downloadedVersion, downloadURL: downloadURLString, timestamp: iso.string(from: Date()))
                    recordStaged(label: label, availableVersion: downloadedVersion, downloadURL: downloadURLString,
                                 stagedFilePath: labelCacheURL.appendingPathComponent(fileName).path, date: Date())
                    stagedCount += 1
                }
            } else {
                // Cannot extract version — fall back to script-reported appNewVersion if available
                let fallback = appNewVersion
                Logger.log("⚠️ Could not determine version from downloaded file for \(label) — staging with \(fallback.isEmpty ? "unknown version" : "script-reported version \(fallback)")")
                cleanLabelCache(labelCacheURL, keeping: fileName)
                writeCacheMetadata(label: label, appNewVersion: fallback, downloadURL: downloadURLString, timestamp: iso.string(from: Date()))
                recordStaged(label: label, availableVersion: fallback, downloadURL: downloadURLString,
                             stagedFilePath: labelCacheURL.appendingPathComponent(fileName).path, date: Date())
                stagedCount += 1
            }
        }

        // Items too big for the space left. A full run replaces the list; a run for one
        // label updates only that label.
        var held = DiskHeldItems.load()
        if let labelFilter {
            held.stage[labelFilter] = diskHeldStage[labelFilter]
        } else {
            held.stage = diskHeldStage
        }
        do { try held.save() } catch {
            Logger.log("⚠️ Could not save the items held back for disk space: \(error.localizedDescription)")
        }

        // Carried-over broken labels plus this run's, each recorded with its label file.
        let updatedStageState = StageBrokenState(brokenLabels: stageBrokenAutoSkip.union(newlyStageBrokenLabels),
                                                 failedAttempts: stageFailedAttempts)
        let updatedStageBrokenLabels = updatedStageState.brokenLabels.sorted()

        let stageEnd = Date()
        let duration = stageEnd.timeIntervalSince(stageStart)
        Logger.log("--------------------------------------------------")
        Logger.log("✅ Staging complete — \(stagedCount) staged, \(alreadyStagedCount) already staged, \(skippedCount) skipped, \(brokenSkippedCount) broken-skipped, \(unknownIgnoredCount) unknown-ignored, \(unknownThrottledCount) unknown-throttled, \(versionMismatchThrottledCount) mismatch-throttled, \(unknownCheckedUpToDateCount) checked-up-to-date, \(diskHeldCount) held for disk space, \(failedCount) failed, \(String(format: "%.2f", duration))s")

        updateConfigJSON([
            "lastStageStart": iso.string(from: stageStart),
            "lastStageEnd": iso.string(from: stageEnd),
            "lastStageDurationSeconds": duration,
            "lastStagedCount": stagedCount,
            "lastStageAlreadyStagedCount": alreadyStagedCount,
            "lastStageSkippedCount": skippedCount,
            "lastStageBrokenSkippedCount": brokenSkippedCount,
            "lastStageUnknownIgnoredCount": unknownIgnoredCount,
            "lastStageUnknownThrottledCount": unknownThrottledCount,
            "lastStageVersionMismatchThrottledCount": versionMismatchThrottledCount,
            "lastStageUnknownCheckedUpToDateCount": unknownCheckedUpToDateCount,
            "lastStageFailedCount": failedCount,
            "stageBrokenLabels": updatedStageBrokenLabels,
            "stageInstallomatorVersion": currentInstallomatorVersion,
            "stageFailedAttempts": stageFailedAttempts,
            "stageLabelHashes": updatedStageState.hashesToRecord(currentHash: currentLabelHash),
            "stageManagedLabelsVersion": managedLabelsVersion,
            "applyBrokenVersions": applyBrokenVersions
        ])

    } catch {
        Logger.log("❌ Error during staging: \(error)")
    }

    // A single-label stage (self-service, ensure) leaves the rest of the store alone.
    if labelFilter == nil { rollbackStoreUpkeep(prefs: prefs, bandwidthLimit: bandwidthLimit) }
}

enum DownloadResult {
    case success
    /// Server answered with a non-2xx status (after redirects); no file is left behind.
    case httpError(Int)
    case failed
}

// MARK: - HTTPS-only downloads

/// Returns the URL with an `http` scheme rewritten to `https` (dropping an explicit
/// port 80). Every download goes over https, whether its URL came from a label run,
/// Installomator-Tracker or a staging refresh. Hosts without https fail to download.
func httpsUpgraded(_ url: URL) -> URL {
    guard url.scheme?.lowercased() == "http",
          var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    components.scheme = "https"
    if components.port == 80 { components.port = nil }
    return components.url ?? url
}

/// Upgrades any redirect to an `http` URL to `https`, so a download can't be moved
/// off https mid-transfer. (A command-line tool gets no App Transport Security.)
private final class HTTPSRedirectUpgrader: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "http" else {
            completionHandler(request)
            return
        }
        var upgraded = request
        upgraded.url = httpsUpgraded(url)
        Logger.log("🔒 Redirect to http upgraded to https: \(upgraded.url?.absoluteString ?? "")")
        completionHandler(upgraded)
    }
}

private let httpsOnlySession = URLSession(configuration: .default,
                                          delegate: HTTPSRedirectUpgrader(), delegateQueue: nil)

func downloadFile(from requestedURL: URL, to destination: URL, bandwidthLimit: String? = nil, curlOptions: String? = nil) -> DownloadResult {
    // Remove any stale file at the destination before downloading
    try? FileManager.default.removeItem(at: destination)

    let url = httpsUpgraded(requestedURL)
    if url != requestedURL {
        Logger.log("🔒 Download URL upgraded to https: \(url.absoluteString)")
    }

    // Use curl when a bandwidth limit or label-specific curl options are present
    if bandwidthLimit != nil || curlOptions != nil {
        return downloadFileWithCurl(from: url, to: destination, limitRate: bandwidthLimit, curlOptions: curlOptions)
    }

    let semaphore = DispatchSemaphore(value: 0)
    var result = DownloadResult.failed

    let task = httpsOnlySession.downloadTask(with: url) { tempURL, response, error in
        defer { semaphore.signal() }
        if let error {
            Logger.log("❌ Download error: \(error.localizedDescription)")
            return
        }
        // URLSession treats an error page as a successful download — check the status explicitly.
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            Logger.log("❌ Download error: HTTP \(http.statusCode)")
            result = .httpError(http.statusCode)
            return
        }
        guard let tempURL else { return }
        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
            result = .success
        } catch {
            Logger.log("❌ Failed to move downloaded file: \(error)")
        }
    }
    task.resume()

    // Report progress while waiting. Servers that don't send a length leave the bar spinning.
    while semaphore.wait(timeout: .now() + 0.25) == .timedOut {
        reportDownload(received: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive)
    }
    return result
}

/// Reports a download's progress, or just the bytes so far when the total isn't known.
private func reportDownload(received: Int64, expected: Int64) {
    if expected > 0 {
        let fraction = Double(received) / Double(expected)
        LiveProgress.report(.downloading(fraction: fraction, received: received, total: expected))
    } else {
        LiveProgress.report(.downloading(fraction: nil, received: received, total: nil))
    }
}

private func downloadFileWithCurl(from url: URL, to destination: URL, limitRate: String?, curlOptions: String?) -> DownloadResult {
    // --fail makes HTTP >= 400 a non-zero exit instead of saving the error page;
    // --write-out reports the final status (after redirects) on stdout.
    // --progress-bar draws "###…  45.2%" on stderr, redrawn with "\r"; it is read below
    // for the window, and the rest of stderr (errors) is kept for the log.
    // --proto/--proto-redir =https: https only, including every redirect. curl can't
    // upgrade a redirect the way URLSession does, so a redirect to http fails the download.
    var args: [String] = ["-L", "-o", destination.path, "--progress-bar",
                          "--fail", "--write-out", "%{http_code}",
                          "--proto", "=https", "--proto-redir", "=https"]

    if let limitRate {
        args += ["--limit-rate", limitRate]
    }

    if let curlOptions, !curlOptions.isEmpty {
        args += parseCurlOptions(curlOptions)
    }

    args.append(url.absoluteString)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    process.arguments = args
    let errors = LockedLines()
    let output: StreamedOutput
    do {
        LiveProgress.report(.downloading(fraction: nil, received: nil, total: nil))
        output = try runStreaming(process, onStderr: { line in
            if let fraction = curlProgressFraction(line) {
                LiveProgress.report(.downloading(fraction: fraction, received: nil, total: nil))
            } else if !line.allSatisfy({ "#=O-  ".contains($0) }) {
                errors.append(line)     // not progress-bar drawing
            }
        })
    } catch {
        Logger.log("❌ curl launch error: \(error)")
        try? FileManager.default.removeItem(at: destination)
        return .failed
    }
    let httpStatus = Int(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    guard process.terminationStatus == 0 else {
        let msg = errors.joined
        Logger.log("❌ curl failed (exit \(process.terminationStatus)): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        try? FileManager.default.removeItem(at: destination)
        return httpStatus >= 400 ? .httpError(httpStatus) : .failed
    }
    return FileManager.default.fileExists(atPath: destination.path) ? .success : .failed
}

/// Re-runs a label's script during staging to get a fresh downloadURL, updating the
/// discovered plist through processScriptData exactly as a check would.
/// Returns the refreshed plist, or nil if the label could not be re-run.
private func refreshDiscoveredPlist(label: String, forceInstall: Bool, bypassUpdateDelay: Bool) -> [String: Any]? {
    guard let labelFileURL = resolveLabel(name: label),
          let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path,
          let jsonDict = resolveLabelOutput(label: label, labelFileURL: labelFileURL, scriptPath: scriptPath) else {
        return nil
    }

    processScriptData(jsonDict, forceInstall: forceInstall, bypassUpdateDelay: bypassUpdateDelay)

    let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
    guard let data = try? Data(contentsOf: plistURL),
          let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
        return nil
    }
    return plist
}

/// Parses a curl options string into Process arguments.
/// Two-pass approach:
///   1. shellSplit — handles shell-style quoting (single/double quotes, backslash escapes)
///   2. Rejoin pass — for known argument-taking flags, collects subsequent non-flag tokens
///      into a single value, fixing labels that omit inner quoting around multi-word values
///      (e.g. --user-agent Mozilla/5.0 (Macintosh; ...) stored without quotes).
private func parseCurlOptions(_ string: String) -> [String] {
    let tokens = shellSplit(string)

    // Flags that consume exactly one following argument
    let flagsTakingArg: Set<String> = [
        "-H", "--header",
        "-A", "--user-agent",
        "-e", "--referer",
        "-x", "--proxy",
        "-b", "--cookie",
        "-u", "--user",
        "--limit-rate",
        "--connect-timeout", "--max-time",
        "--cacert", "--cert", "--key",
        "--resolve", "--interface",
    ]

    var result: [String] = []
    var i = tokens.startIndex
    while i < tokens.endIndex {
        let token = tokens[i]
        let next = tokens.index(after: i)
        if flagsTakingArg.contains(token), next < tokens.endIndex {
            result.append(token)
            i = next
            // Collect value tokens until we hit another flag or run out of tokens.
            // Tokens that start with '-' are treated as new flags, not part of the value.
            var valueParts: [String] = [tokens[i]]
            i = tokens.index(after: i)
            while i < tokens.endIndex, !tokens[i].hasPrefix("-") {
                valueParts.append(tokens[i])
                i = tokens.index(after: i)
            }
            result.append(valueParts.joined(separator: " "))
        } else {
            result.append(token)
            i = tokens.index(after: i)
        }
    }
    return result
}

/// Tokenizes a shell-style string into individual arguments, respecting single and double quotes.
/// e.g. `-H "User-Agent: foo bar"` → ["-H", "User-Agent: foo bar"]
private func shellSplit(_ string: String) -> [String] {
    var args: [String] = []
    var current = ""
    var inSingle = false
    var inDouble = false
    var i = string.startIndex

    while i < string.endIndex {
        let c = string[i]
        if inSingle {
            if c == "'" { inSingle = false }
            else { current.append(c) }
        } else if inDouble {
            if c == "\"" {
                inDouble = false
            } else if c == "\\" {
                let next = string.index(after: i)
                if next < string.endIndex { current.append(string[next]); i = next }
            } else {
                current.append(c)
            }
        } else {
            switch c {
            case "'":  inSingle = true
            case "\"": inDouble = true
            case "\\":
                let next = string.index(after: i)
                if next < string.endIndex { current.append(string[next]); i = next }
            default:
                if c.isWhitespace {
                    if !current.isEmpty { args.append(current); current = "" }
                } else {
                    current.append(c)
                }
            }
        }
        i = string.index(after: i)
    }
    if !current.isEmpty { args.append(current) }
    return args
}

/// Resolves the best filename for a download.
/// Priority: Content-Disposition header → URL last path component (if extension matches) → label.extension
private func resolveDownloadFilename(from url: URL, label: String, type: String) -> String {
    resolveDownloadFilenameAndSize(from: url, label: label, type: type).fileName
}

/// `resolveDownloadFilename`, plus the download's size from the same HEAD request's
/// Content-Length, when the server sends one.
private func resolveDownloadFilenameAndSize(from url: URL, label: String,
                                            type: String) -> (fileName: String, contentLength: Int64?) {
    let head = headResponseInfo(url: url)
    return (downloadFilename(from: url, label: label, type: type, disposition: head.filename),
            head.contentLength)
}

private func downloadFilename(from url: URL, label: String, type: String, disposition: String?) -> String {
    let expectedExtension: String
    switch type {
    case "dmg", "pkgInDmg":
        expectedExtension = "dmg"
    case "pkg":
        expectedExtension = "pkg"
    case "zip", "pkgInZip", "appInDmgInZip", "pkgInDmgInZip":
        expectedExtension = "zip"
    case "tbz":
        expectedExtension = "tbz"
    default:
        expectedExtension = type
    }

    // 1. Ask the server
    if let name = disposition, !name.isEmpty {
        Logger.log("   Filename from Content-Disposition: \(name)")
        return name
    }

    // 2. URL last path component — only accept if its extension matches the expected type
    let lastComponent = url.lastPathComponent
    if !lastComponent.isEmpty,
       (lastComponent as NSString).pathExtension.lowercased() == expectedExtension {
        return lastComponent
    }

    // 3. Fallback: label name with the correct extension
    return "\(label).\(expectedExtension)"
}

/// Issues a HEAD request (following redirects) and returns the filename from the
/// Content-Disposition header and the size from Content-Length, each when present.
private func headResponseInfo(url: URL) -> (filename: String?, contentLength: Int64?) {
    var request = URLRequest(url: httpsUpgraded(url), timeoutInterval: 15)
    request.httpMethod = "HEAD"

    let semaphore = DispatchSemaphore(value: 0)
    var filename: String? = nil
    var contentLength: Int64? = nil

    httpsOnlySession.dataTask(with: request) { _, response, _ in
        defer { semaphore.signal() }
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return }
        if let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
            filename = parseContentDispositionFilename(disposition)
        }
        // -1 when the server doesn't say. A tiny figure is a redirect page or similar.
        if http.expectedContentLength > 1_000_000 { contentLength = http.expectedContentLength }
    }.resume()

    semaphore.wait()
    return (filename, contentLength)
}

/// Parses a Content-Disposition header value and returns the filename.
/// Handles both `filename*=charset''encoded` (RFC 5987) and `filename="name"` forms.
private func parseContentDispositionFilename(_ disposition: String) -> String? {
    let parts = disposition.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }

    // Prefer filename*= (RFC 5987 — supports Unicode and percent-encoding)
    for part in parts where part.lowercased().hasPrefix("filename*=") {
        let value = String(part.dropFirst("filename*=".count)).trimmingCharacters(in: .whitespaces)
        // Format: charset'language'encoded-value  (e.g. UTF-8''My%20App.dmg)
        let tokens = value.components(separatedBy: "'")
        if tokens.count >= 3 {
            return tokens[2].removingPercentEncoding
        }
    }

    // Fall back to filename= (plain or quoted)
    for part in parts where part.lowercased().hasPrefix("filename=") {
        var value = String(part.dropFirst("filename=".count)).trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\"") && value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.isEmpty ? nil : value
    }

    return nil
}


func verifyTeamID(downloadedFilePath: String, type: String, expectedTeamID: String, label: String) -> Bool {
    let tempDir = AppConstants.patcherTempFolderURL.appendingPathComponent("verify_\(label)_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    do {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    } catch {
        Logger.log("❌ Failed to create verification temp directory: \(error)")
        return false
    }

    let foundTeamID: String?

    switch type {

    case "dmg":
        foundTeamID = withMountedDMG(at: downloadedFilePath) { mountPoint in
            findItem(ext: "app", in: mountPoint).flatMap { extractTeamID(fromApp: $0) }
        }

    case "pkg":
        foundTeamID = extractTeamID(fromPkg: downloadedFilePath)

    case "zip":
        foundTeamID = unzipped(filePath: downloadedFilePath, to: tempDir.path) {
            findItem(ext: "app", in: tempDir.path).flatMap { extractTeamID(fromApp: $0) }
        }

    case "tbz":
        foundTeamID = untarred(filePath: downloadedFilePath, to: tempDir.path) {
            findItem(ext: "app", in: tempDir.path).flatMap { extractTeamID(fromApp: $0) }
        }

    case "pkgInDmg":
        foundTeamID = withMountedDMG(at: downloadedFilePath) { mountPoint in
            findItem(ext: "pkg", in: mountPoint).flatMap { extractTeamID(fromPkg: $0) }
        }

    case "pkgInZip":
        foundTeamID = unzipped(filePath: downloadedFilePath, to: tempDir.path) {
            findItem(ext: "pkg", in: tempDir.path).flatMap { extractTeamID(fromPkg: $0) }
        }

    case "appInDmgInZip":
        foundTeamID = unzipped(filePath: downloadedFilePath, to: tempDir.path) {
            guard let dmgPath = findItem(ext: "dmg", in: tempDir.path) else { return nil }
            return withMountedDMG(at: dmgPath) { mountPoint in
                findItem(ext: "app", in: mountPoint).flatMap { extractTeamID(fromApp: $0) }
            }
        }

    case "pkgInDmgInZip":
        foundTeamID = unzipped(filePath: downloadedFilePath, to: tempDir.path) {
            guard let dmgPath = findItem(ext: "dmg", in: tempDir.path) else { return nil }
            return withMountedDMG(at: dmgPath) { mountPoint in
                findItem(ext: "pkg", in: mountPoint).flatMap { extractTeamID(fromPkg: $0) }
            }
        }

    default:
        Logger.log("⚠️ Unknown type '\(type)' — cannot verify Team ID")
        return false
    }

    guard let foundTeamID else {
        Logger.log("❌ Could not extract Team ID from downloaded \(type)")
        return false
    }

    Logger.log("🔍 Found Team ID: \(foundTeamID)")
    return foundTeamID == expectedTeamID
}

// MARK: - Staging helpers

/// Returns true if the DMG at the given path contains an SLA that would block programmatic mounting.
private func dmgHasSLA(at path: String) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = ["imageinfo", path, "-plist"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return false }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        Logger.log("⚠️ hdiutil imageinfo failed for \(path)")
        return false
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
          let properties = plist["Properties"] as? [String: Any],
          let hasSLA = properties["Software License Agreement"] as? Bool else {
        return false
    }
    return hasSLA
}

/// Converts an SLA-protected DMG to a plain UDRW image (removing the SLA) and replaces the
/// original file in place. Returns true on success.
private func convertDmgWithSLA(at path: String) -> Bool {
    let tempFileURL = AppConstants.patcherTempFolderURL.appendingPathComponent("sla_\(UUID().uuidString).dmg")
    defer { try? FileManager.default.removeItem(at: tempFileURL) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = ["convert", "-format", "UDRW", "-o", tempFileURL.path, path]
    process.standardOutput = Pipe()
    process.standardError = Pipe()

    guard (try? process.run()) != nil else {
        Logger.log("❌ Failed to launch hdiutil convert")
        return false
    }
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
        Logger.log("❌ hdiutil convert failed (exit \(process.terminationStatus))")
        return false
    }
    guard FileManager.default.fileExists(atPath: tempFileURL.path) else {
        Logger.log("❌ Converted DMG not found at expected path")
        return false
    }

    do {
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: tempFileURL.path, toPath: path)
    } catch {
        Logger.log("❌ Failed to replace DMG with converted version: \(error)")
        return false
    }

    return true
}

/// Detaches any DMG mount points left over from a previous interrupted patcher run.
/// Logs each stale mount found; silent when there is nothing to clean up.
/// Returns the number of stale mounts detached.
@discardableResult
func detachStalePatcherMounts() -> Int {
    let info = Process()
    info.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    info.arguments = ["info", "-plist"]
    let outPipe = Pipe()
    info.standardOutput = outPipe
    info.standardError = Pipe()
    guard (try? info.run()) != nil else { return 0 }
    info.waitUntilExit()
    guard info.terminationStatus == 0 else { return 0 }

    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
          let root = plist as? [String: Any],
          let images = root["images"] as? [[String: Any]] else { return 0 }

    let tempBase = AppConstants.patcherTempFolderURL.path
    var staleCount = 0

    for image in images {
        guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
        for entity in entities {
            guard let mountPoint = entity["mount-point"] as? String else { continue }
            let lastComponent = URL(fileURLWithPath: mountPoint).lastPathComponent
            guard mountPoint.hasPrefix(tempBase), lastComponent.hasPrefix("dmg_") else { continue }

            staleCount += 1
            let imagePath = (image["image-path"] as? String) ?? "(unknown)"
            Logger.log("🧹 Stale DMG mount: \(mountPoint) ← \(imagePath)")

            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mountPoint, "-force", "-quiet"]
            detach.standardOutput = Pipe()
            detach.standardError = Pipe()
            if (try? detach.run()) != nil {
                detach.waitUntilExit()
                if detach.terminationStatus == 0 {
                    Logger.log("✅ Detached stale mount: \(mountPoint)")
                } else {
                    Logger.log("⚠️ Failed to detach \(mountPoint) (exit \(detach.terminationStatus))")
                }
            }
        }
    }

    if staleCount > 0 {
        Logger.log("🧹 Cleaned up \(staleCount) stale patcher DMG mount(s)")
    }
    return staleCount
}

/// Mounts a DMG at a temporary mount point, runs the closure, then detaches.
/// Automatically handles SLA-protected DMGs by converting them before mounting.
private func withMountedDMG<T>(at filePath: String, body: (String) -> T?) -> T? {
    LiveProgress.report(.openingDiskImage)
    // Preflight: detect and remove SLA before mounting
    if dmgHasSLA(at: filePath) {
        Logger.log("⚠️ DMG contains an SLA — converting before mount...")
        guard convertDmgWithSLA(at: filePath) else {
            Logger.log("❌ Failed to convert SLA DMG at \(filePath)")
            return nil
        }
        Logger.log("✅ SLA removed — proceeding with mount")
    }

    let mountPoint = AppConstants.patcherTempFolderURL.appendingPathComponent("dmg_\(UUID().uuidString)").path
    try? FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)

    let attach = Process()
    attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    attach.arguments = ["attach", filePath, "-mountpoint", mountPoint, "-nobrowse", "-noverify", "-noautoopen", "-quiet"]
    attach.standardOutput = Pipe()
    attach.standardError = Pipe()

    guard (try? attach.run()) != nil else {
        try? FileManager.default.removeItem(atPath: mountPoint)
        return nil
    }
    attach.waitUntilExit()

    guard attach.terminationStatus == 0 else {
        Logger.log("❌ hdiutil attach failed (exit \(attach.terminationStatus))")
        try? FileManager.default.removeItem(atPath: mountPoint)
        return nil
    }

    defer {
        let detach = Process()
        detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        detach.arguments = ["detach", mountPoint, "-quiet", "-force"]
        detach.standardOutput = Pipe()
        detach.standardError = Pipe()
        try? detach.run()
        detach.waitUntilExit()
        try? FileManager.default.removeItem(atPath: mountPoint)
    }

    return body(mountPoint)
}

/// Unzips a file to a directory, runs the closure, returns its result (or nil on failure).
private func unzipped<T>(filePath: String, to directory: String, body: () -> T?) -> T? {
    LiveProgress.report(.extracting)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-xk", filePath, directory]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        Logger.log("❌ ditto unzip failed (exit \(process.terminationStatus))")
        return nil
    }
    return body()
}

/// Untars a .tbz file to a directory, runs the closure, returns its result (or nil on failure).
private func untarred<T>(filePath: String, to directory: String, body: () -> T?) -> T? {
    LiveProgress.report(.extracting)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    process.arguments = ["-xjf", filePath, "-C", directory]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        Logger.log("❌ tar failed (exit \(process.terminationStatus))")
        return nil
    }
    return body()
}

/// Returns the path of the first item with the given extension found recursively under a directory.
private func findItem(ext: String, in directory: String) -> String? {
    guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return nil }
    for case let name as String in enumerator {
        if (name as NSString).pathExtension.lowercased() == ext.lowercased() {
            return (directory as NSString).appendingPathComponent(name)
        }
    }
    return nil
}

/// Returns the path of the first item whose last path component matches the given name (case-insensitive),
/// searching recursively under a directory.
private func findItemNamed(_ name: String, in directory: String) -> String? {
    guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return nil }
    let target = name.lowercased()
    for case let relativePath as String in enumerator {
        if (relativePath as NSString).lastPathComponent.lowercased() == target {
            return (directory as NSString).appendingPathComponent(relativePath)
        }
    }
    return nil
}

/// Extracts the Team ID from a signed .app bundle via spctl (Gatekeeper assessment).
private func extractTeamID(fromApp appPath: String) -> String? {
    do {
        let result = try SignatureInspector.inspectAppSignature(appPath: appPath)
        guard result["Accepted"] as? Bool == true else {
            Logger.log("⚠️ App signature not accepted at \(appPath)")
            return nil
        }
        return result["DeveloperTeam"] as? String
    } catch {
        Logger.log("❌ Signature inspection failed for app at \(appPath): \(error)")
        return nil
    }
}

/// Extracts the Team ID from a signed .pkg via spctl (Gatekeeper assessment).
private func extractTeamID(fromPkg pkgPath: String) -> String? {
    do {
        let result = try SignatureInspector.inspectPackageSignature(pkgPath: pkgPath)
        guard result["Accepted"] as? Bool == true else {
            Logger.log("⚠️ Package signature not accepted at \(pkgPath)")
            return nil
        }
        return result["DeveloperTeam"] as? String
    } catch {
        Logger.log("❌ Signature inspection failed for pkg at \(pkgPath): \(error)")
        return nil
    }
}

/// The version in an installed bundle's Info.plist, or nil when it can't be read. Quiet,
/// unlike readAppBundleVersion: a nil here just means the copy is installed over.
private func installedBundleVersion(atPath appPath: String, versionKey: String?) -> String? {
    let key = (versionKey?.isEmpty == false) ? versionKey! : "CFBundleShortVersionString"
    guard let version = NSDictionary(contentsOfFile: "\(appPath)/Contents/Info.plist")?[key] as? String,
          !version.isEmpty else { return nil }
    return version
}

/// Reads the version string from an .app bundle's Info.plist.
/// Uses versionKey if provided and non-empty, otherwise falls back to CFBundleShortVersionString.
private func readAppBundleVersion(atPath appPath: String, versionKey: String?) -> String? {
    let key = (versionKey?.isEmpty == false) ? versionKey! : "CFBundleShortVersionString"
    let infoPlistPath = "\(appPath)/Contents/Info.plist"
    guard let plistData = NSDictionary(contentsOfFile: infoPlistPath),
          let version = plistData[key] as? String else {
        Logger.log("⚠️ Could not read \(key) from \(infoPlistPath)")
        return nil
    }
    return version
}


/// Extracts the version from a downloaded file based on its Installomator type.
/// Handles app-based types (dmg, zip, tbz, appInDmgInZip) and pkg-based types (pkg, pkgInZip, pkgInDmgInZip).
private func extractVersionFromDownloadedApp(filePath: String, type fileType: String, versionKey: String?, packageID: String?, appName: String?, name: String?, label: String) -> String? {
    let tempDir = AppConstants.patcherTempFolderURL
        .appendingPathComponent("version-inspect-\(UUID().uuidString)")
        .path

    switch fileType {
    case "dmg":
        return withMountedDMG(at: filePath) { mountPoint in
            guard let appPath = findItem(ext: "app", in: mountPoint) else {
                Logger.log("⚠️ No .app found in DMG for \(label)")
                return nil
            }
            return readAppBundleVersion(atPath: appPath, versionKey: versionKey)
        }

    case "zip":
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: filePath, to: tempDir) {
            guard let appPath = findItem(ext: "app", in: tempDir) else {
                Logger.log("⚠️ No .app found in ZIP for \(label)")
                return nil
            }
            return readAppBundleVersion(atPath: appPath, versionKey: versionKey)
        }

    case "tbz":
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return untarred(filePath: filePath, to: tempDir) {
            guard let appPath = findItem(ext: "app", in: tempDir) else {
                Logger.log("⚠️ No .app found in TBZ for \(label)")
                return nil
            }
            return readAppBundleVersion(atPath: appPath, versionKey: versionKey)
        }

    case "appInDmgInZip":
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: filePath, to: tempDir) {
            guard let dmgPath = findItem(ext: "dmg", in: tempDir) else {
                Logger.log("⚠️ No .dmg found in ZIP for \(label)")
                return nil
            }
            return withMountedDMG(at: dmgPath) { mountPoint in
                guard let appPath = findItem(ext: "app", in: mountPoint) else {
                    Logger.log("⚠️ No .app found in DMG (inside ZIP) for \(label)")
                    return nil
                }
                return readAppBundleVersion(atPath: appPath, versionKey: versionKey)
            }
        }

    case "pkg":
        if let pkgID = packageID, !pkgID.isEmpty {
            return extractVersionFromExpandedPkg(pkgPath: filePath, packageID: packageID, versionKey: versionKey, label: label)
        } else {
            return extractVersionFromFullyExpandedPkg(pkgPath: filePath, appName: appName, name: name, versionKey: versionKey, label: label)
        }

    case "pkgInZip":
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: filePath, to: tempDir) {
            guard let pkgPath = findItem(ext: "pkg", in: tempDir) else {
                Logger.log("⚠️ No .pkg found in ZIP for \(label)")
                return nil
            }
            if let pkgID = packageID, !pkgID.isEmpty {
                return extractVersionFromExpandedPkg(pkgPath: pkgPath, packageID: packageID, versionKey: versionKey, label: label)
            } else {
                return extractVersionFromFullyExpandedPkg(pkgPath: pkgPath, appName: appName, name: name, versionKey: versionKey, label: label)
            }
        }

    case "pkgInDmgInZip":
        do { try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true) } catch {}
        defer { try? FileManager.default.removeItem(atPath: tempDir) }
        return unzipped(filePath: filePath, to: tempDir) {
            guard let dmgPath = findItem(ext: "dmg", in: tempDir) else {
                Logger.log("⚠️ No .dmg found in ZIP for \(label)")
                return nil
            }
            return withMountedDMG(at: dmgPath) { mountPoint in
                guard let pkgPath = findItem(ext: "pkg", in: mountPoint) else {
                    Logger.log("⚠️ No .pkg found in DMG (inside ZIP) for \(label)")
                    return nil
                }
                if let pkgID = packageID, !pkgID.isEmpty {
                    return extractVersionFromExpandedPkg(pkgPath: pkgPath, packageID: packageID, versionKey: versionKey, label: label)
                } else {
                    return extractVersionFromFullyExpandedPkg(pkgPath: pkgPath, appName: appName, name: name, versionKey: versionKey, label: label)
                }
            }
        }

    default:
        Logger.log("⚠️ Unknown type '\(fileType)' for version inspection — skipping \(label)")
        return nil
    }
}


/// Expands a .pkg file with pkgutil and extracts the version from its Distribution or PackageInfo XML.
func extractVersionFromExpandedPkg(pkgPath: String, packageID: String?, versionKey: String?, label: String) -> String? {
    let expandDir = AppConstants.patcherTempFolderURL
        .appendingPathComponent("pkg-expand-\(UUID().uuidString)")
        .path
    defer { try? FileManager.default.removeItem(atPath: expandDir) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
    process.arguments = ["--expand", pkgPath, expandDir]
    process.standardOutput = Pipe()
    let errPipe = Pipe()
    process.standardError = errPipe
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        Logger.log("❌ pkgutil --expand failed for \(label): \(error)")
        return nil
    }
    guard process.terminationStatus == 0 else {
        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        Logger.log("❌ pkgutil --expand non-zero exit for \(label): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        return nil
    }

    // Product archive: Distribution file at root
    let distributionPath = "\(expandDir)/Distribution"
    if FileManager.default.fileExists(atPath: distributionPath) {
        return extractVersionFromDistributionXML(atPath: distributionPath, packageID: packageID, versionKey: versionKey, label: label)
    }

    // Component package: PackageInfo at root
    let packageInfoPath = "\(expandDir)/PackageInfo"
    if FileManager.default.fileExists(atPath: packageInfoPath) {
        return extractVersionFromPackageInfoXML(atPath: packageInfoPath, label: label)
    }

    Logger.log("⚠️ No Distribution or PackageInfo found in expanded pkg for \(label)")
    return nil
}


/// Parses a Distribution XML file and returns the bundle version for the given packageID.
/// Falls back to the first bundle-version element found if the packageID doesn't match.
private func extractVersionFromDistributionXML(atPath path: String, packageID: String?, versionKey: String?, label: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path),
          let doc = try? XMLDocument(data: data, options: []) else {
        Logger.log("⚠️ Failed to parse Distribution XML for \(label)")
        return nil
    }

    let key = (versionKey?.isEmpty == false) ? versionKey! : "CFBundleShortVersionString"

    // Try: version attribute on <pkg-ref> elements.
    if let pkgID = packageID, !pkgID.isEmpty {
        let xpathPkgRef = "//pkg-ref[@id='\(pkgID)']/@version"
        if let nodes = try? doc.nodes(forXPath: xpathPkgRef) {
            for node in nodes {
                let value = node.stringValue ?? ""
                if !value.isEmpty, !value.split(separator: ".").allSatisfy({ $0 == "0" }) {
                    Logger.verbose("ℹ️ Found version from pkg-ref[@version] for '\(pkgID)' in Distribution for \(label)")
                    return value
                }
            }
        }
    }

    // Fallback: matching pkg-ref first
    if let pkgID = packageID, !pkgID.isEmpty {
        let xpath = "//pkg-ref[@id='\(pkgID)']/bundle-version/bundle/@\(key)"
        if let nodes = try? doc.nodes(forXPath: xpath),
           let value = nodes.first?.stringValue, !value.isEmpty {
            Logger.verbose("ℹ️ Found version from pkg-ref/bundle-version/bundle for '\(pkgID)' in Distribution for \(label)")
            return value
        }
        Logger.log("ℹ️ No bundle version for packageID '\(pkgID)' in Distribution for \(label) — trying any pkg-ref")
    }

    // Fallback: first bundle-version element anywhere in the document
    let xpath = "//bundle-version/bundle/@\(key)"
    if let nodes = try? doc.nodes(forXPath: xpath),
       let value = nodes.first?.stringValue, !value.isEmpty {
        Logger.verbose("ℹ️ Found version from bundle-version/bundle for '\(key)' in Distribution for \(label)")
        return value
    }

    // Last resort: any pkg-ref with a non-zero version attribute
    let xpathAnyPkgRef = "//pkg-ref/@version"
    if let nodes = try? doc.nodes(forXPath: xpathAnyPkgRef) {
        for node in nodes {
            let value = node.stringValue ?? ""
            if !value.isEmpty, !value.split(separator: ".").allSatisfy({ $0 == "0" }) {
                Logger.verbose("ℹ️ Found version from any pkg-ref[@version] in Distribution for \(label)")
                return value
            }
        }
    }

    Logger.log("⚠️ No bundle version found in Distribution XML for \(label)")
    return nil
}


/// Parses a PackageInfo XML file and returns the version attribute from the root pkg-info element.
private func extractVersionFromPackageInfoXML(atPath path: String, label: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path),
          let doc = try? XMLDocument(data: data, options: []) else {
        Logger.log("⚠️ Failed to parse PackageInfo XML for \(label)")
        return nil
    }
    if let nodes = try? doc.nodes(forXPath: "/pkg-info/@version"),
       let value = nodes.first?.stringValue, !value.isEmpty {
        return value
    }
    Logger.log("⚠️ No version attribute found in PackageInfo for \(label)")
    return nil
}


/// Fully expands a .pkg (including its Payload) and reads the version from the enclosed .app bundle.
/// Used when no packageID is available to drive XML-based version extraction.
/// Searches for appName.app first, then name.app, then any .app as a last resort.
private func extractVersionFromFullyExpandedPkg(pkgPath: String, appName: String?, name: String?, versionKey: String?, label: String) -> String? {
    let expandDir = AppConstants.patcherTempFolderURL
        .appendingPathComponent("pkg-full-expand-\(UUID().uuidString)")
        .path
    defer { try? FileManager.default.removeItem(atPath: expandDir) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
    process.arguments = ["--expand-full", pkgPath, expandDir]
    process.standardOutput = Pipe()
    let errPipe = Pipe()
    process.standardError = errPipe
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        Logger.log("❌ pkgutil --expand-full failed for \(label): \(error)")
        return nil
    }
    guard process.terminationStatus == 0 else {
        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        Logger.log("❌ pkgutil --expand-full non-zero exit for \(label): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        return nil
    }

    // Determine the target .app bundle name: appName > name + ".app" > any .app
    let appPath: String?
    if let appName = appName, !appName.isEmpty {
        let target = appName.hasSuffix(".app") ? appName : "\(appName).app"
        appPath = findItemNamed(target, in: expandDir) ?? findItem(ext: "app", in: expandDir)
        if appPath == nil { Logger.log("⚠️ '\(target)' not found in fully expanded pkg for \(label) — no .app fallback found either") }
    } else if let name = name, !name.isEmpty {
        let target = "\(name).app"
        appPath = findItemNamed(target, in: expandDir) ?? findItem(ext: "app", in: expandDir)
        if appPath == nil { Logger.log("⚠️ '\(target)' not found in fully expanded pkg for \(label) — no .app fallback found either") }
    } else {
        appPath = findItem(ext: "app", in: expandDir)
        if appPath == nil { Logger.log("⚠️ No .app found in fully expanded pkg for \(label)") }
    }

    guard let resolvedAppPath = appPath else { return nil }
    Logger.log("   Found app bundle at: \(resolvedAppPath)")
    return readAppBundleVersion(atPath: resolvedAppPath, versionKey: versionKey)
}


/// Discards a staged update when the installed version has caught up outside of patcher's
/// apply phase (e.g. MDM push, manual user update, or another tool).
///
/// Called from processScriptData for upToDate and wouldDowngrade results. In both cases
/// the installed version is ≥ the latest available from the label script, so any staged
/// file waiting in the cache is superseded and can be removed.
///
/// Includes a safety check: if the staged version is somehow newer than the installed
/// version (unusual but theoretically possible if the label script reports a different
/// version than what was staged), the staged update is left intact. The check is skipped for
/// labels that resolve their installed version with `appCustomVersion`: that version is in the
/// label's own scheme, so a staged version recorded from the download's bundle (before such
/// labels were staged with the script-reported version) is not comparable and must not pin it.
private func discardSupersededStagedUpdate(label: String, installedVersion: String, usesCustomVersion: Bool = false) {
    let labelCacheURL = StagedCache.labelDirectory(for: label)
    let metaURL       = labelCacheURL.appendingPathComponent(StagedCache.metadataFileName)
    let fm            = FileManager.default

    let stagedFiles = StagedCache.stagedFiles(in: labelCacheURL)
    guard !stagedFiles.isEmpty else { return }

    let stagedVersion = StagedCache.metadata(in: labelCacheURL)?["appNewVersion"] as? String ?? ""

    if !usesCustomVersion, !stagedVersion.isEmpty,
       installedVersion.compare(stagedVersion, options: .numeric) == .orderedAscending {
        Logger.log("ℹ️ Staged \(stagedVersion) is newer than installed \(installedVersion) for '\(label)' — keeping staged update.")
        return
    }

    let desc = stagedVersion.isEmpty ? "version unknown" : "staged: \(stagedVersion)"
    Logger.log("🗑️ '\(label)': discarding superseded staged update (installed: \(installedVersion), \(desc)).")

    for file in stagedFiles {
        do {
            try fm.removeItem(at: file)
        } catch {
            Logger.log("❌ Failed to remove staged file '\(file.lastPathComponent)' for '\(label)': \(error)")
        }
    }

    if let data = try? Data(contentsOf: metaURL),
       var meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        meta.removeValue(forKey: "stagedTimestamp")
        meta.removeValue(forKey: "appNewVersion")
        meta.removeValue(forKey: "downloadURL")
        if let updated = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? updated.write(to: metaURL, options: .atomic)
        }
    }
}


/// Relaunches the primary app from a discovered plist's foundInstalls list as the console user.
///
/// Called after a successful install when the user explicitly clicked "Quit <App>" in the
/// blocking-process prompt. Prefers the first non-/Users/ .app path (system-level install),
/// falling back to the first .app path if all installs are user-scoped.
/// Labels with no .app in foundInstalls (e.g. pkgs that install only CLI tools) are silently skipped.
private func relaunchApp(foundInstalls: [[String: Any]], uid: uid_t) {
    let appPaths = foundInstalls
        .compactMap { $0["path"] as? String }
        .filter { $0.hasSuffix(".app") }

    guard !appPaths.isEmpty else {
        Logger.log("ℹ️ Relaunch: no .app path in foundInstalls — skipping.")
        return
    }

    let appPath = appPaths.first(where: { !$0.hasPrefix("/Users/") }) ?? appPaths[0]
    Logger.log("🚀 Relaunching '\(appPath)' as uid \(uid)…")

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments     = ["asuser", "\(uid)", "/usr/bin/open", appPath]
    p.standardOutput = Pipe()
    p.standardError  = Pipe()
    try? p.run()
    p.waitUntilExit()

    Logger.log(p.terminationStatus == 0
        ? "✅ Relaunch: '\((appPath as NSString).lastPathComponent)' opened."
        : "⚠️ Relaunch: open exited \(p.terminationStatus) for '\(appPath)'.")
}


/// Removes all files in a label's cache directory except metadata.json and the newly staged file.
/// Call this after a successful download before writing cache metadata.
private func cleanLabelCache(_ labelCacheURL: URL, keeping newFileName: String) {
    for fileURL in StagedCache.stagedFiles(in: labelCacheURL) {
        let name = fileURL.lastPathComponent
        guard name != newFileName else { continue }
        do {
            try FileManager.default.removeItem(at: fileURL)
            Logger.log("🗑️ Removed stale cache file: \(name)")
        } catch {
            Logger.log("⚠️ Could not remove stale cache file \(name): \(error)")
        }
    }
}


/// Writes a metadata.json file to the label's cache directory recording what was staged.
/// This is the authoritative record of what is currently in the cache — not the discovered plist.
func writeCacheMetadata(label: String, appNewVersion: String, downloadURL: String, timestamp: String) {
    let metadataURL = AppConstants.patcherCacheFolderURL
        .appendingPathComponent(label)
        .appendingPathComponent("metadata.json")
    let metadata: [String: String] = [
        "appNewVersion": appNewVersion,
        "downloadURL": downloadURL,
        "stagedTimestamp": timestamp
    ]
    do {
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: metadataURL, options: .atomic)
        Logger.log("💾 Wrote cache metadata for \(label)")
    } catch {
        Logger.log("❌ Failed to write cache metadata for \(label): \(error)")
    }
}

/// Reads the metadata.json from the label's cache directory.
/// Returns nil if the file doesn't exist or can't be parsed.
func loadCacheMetadata(label: String) -> [String: String]? {
    let metadataURL = AppConstants.patcherCacheFolderURL
        .appendingPathComponent(label)
        .appendingPathComponent("metadata.json")
    guard let data = try? Data(contentsOf: metadataURL),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
        return nil
    }
    return dict
}


/// Returns true if a label was recently downloaded, found up-to-date, and should be throttled.
/// Pass `currentAppNewVersion` to enable automatic invalidation: if appNewVersion changed since
/// the throttle was written (e.g. a real update arrived), the throttle is ignored.
private func unknownVersionThrottleActive(label: String, intervalDays: Int, currentAppNewVersion: String = "") -> Bool {
    let metadataURL = AppConstants.patcherCacheFolderURL
        .appendingPathComponent(label)
        .appendingPathComponent("metadata.json")
    guard let data = try? Data(contentsOf: metadataURL),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let timestampStr = json["lastCheckedUpToDateTimestamp"] as? String else {
        return false
    }
    // If a version was recorded at throttle time and it no longer matches, a real update arrived.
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


/// Writes up-to-date check metadata to the label's cache directory.
/// Records the timestamp and the appNewVersion that was active at check time (for throttle invalidation).
/// The count only resets when a new version is actually detected (new metadata.json written by writeCacheMetadata).
private func writeUnknownCheckMetadata(label: String, timestamp: String, appNewVersion: String = "", labelCacheURL: URL) {
    let metadataURL = labelCacheURL.appendingPathComponent("metadata.json")
    var existingCount = 0
    if let data = try? Data(contentsOf: metadataURL),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        existingCount = json["unknownVersionCheckCount"] as? Int ?? 0
    }
    let newCount = existingCount + 1
    var metadata: [String: Any] = [
        "lastCheckedUpToDateTimestamp": timestamp,
        "unknownVersionCheckCount": newCount
    ]
    if !appNewVersion.isEmpty {
        metadata["throttledAtAppNewVersion"] = appNewVersion
    }
    do {
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: metadataURL, options: .atomic)
        Logger.log("💾 Wrote up-to-date check metadata for \(label) (check #\(newCount))")
    } catch {
        Logger.log("⚠️ Failed to write up-to-date check metadata for \(label): \(error)")
    }
}


// MARK: - Managed label resolution

/// Returns the URL for a label's `.sh` file, preferring a managed override when present.
/// Checks `managedLabelsFolderURL/<name>.sh` first, falls back to
/// `installomatorLabelsFolderURL/<name>.sh`. Returns nil if neither exists.
func resolveLabel(name: String) -> URL? {
    let managed = AppConstants.managedLabelsFolderURL.appendingPathComponent("\(name).sh")
    if FileManager.default.fileExists(atPath: managed.path) {
        return managed
    }
    guard !Preferences().installomatorLabelsDisable else { return nil }
    let standard = AppConstants.installomatorLabelsFolderURL.appendingPathComponent("\(name).sh")
    return FileManager.default.fileExists(atPath: standard.path) ? standard : nil
}

/// Builds the combined, sorted label file list for a scan.
/// Starts from Installomator labels, then overlays any `.sh` files found in the
/// managed labels folder — overriding same-named Installomator labels and adding new ones.
/// Logs a summary of overrides and additions.
func buildLabelFileList() -> [URL] {
    let fm = FileManager.default
    let prefs = Preferences()

    // Base: Installomator labels keyed by label name (skipped when disabled by preference)
    var labelMap: [String: URL] = [:]
    if prefs.installomatorLabelsDisable {
        Logger.log("ℹ️ Installomator labels disabled — using managed labels only.")
    } else if let installomatorFiles = try? fm.contentsOfDirectory(
        at: AppConstants.installomatorLabelsFolderURL, includingPropertiesForKeys: nil
    ) {
        for url in installomatorFiles where url.pathExtension == "sh" {
            labelMap[url.deletingPathExtension().lastPathComponent] = url
        }
    }

    // Overlay: managed labels
    var overrideNames: [String] = []
    var additionNames: [String] = []

    if fm.fileExists(atPath: AppConstants.managedLabelsFolderURL.path),
       let managedFiles = try? fm.contentsOfDirectory(
           at: AppConstants.managedLabelsFolderURL, includingPropertiesForKeys: nil
       ) {
        for url in managedFiles where url.pathExtension == "sh" {
            let name = url.deletingPathExtension().lastPathComponent
            if labelMap[name] != nil {
                overrideNames.append(name)
            } else {
                additionNames.append(name)
            }
            labelMap[name] = url
        }
    }

    if !overrideNames.isEmpty {
        Logger.log("📦 Managed label overrides (\(overrideNames.count)): \(overrideNames.sorted().joined(separator: ", "))")
    }
    if !additionNames.isEmpty {
        Logger.log("📦 Managed label additions (\(additionNames.count)): \(additionNames.sorted().joined(separator: ", "))")
    }

    return labelMap.values.sorted { $0.lastPathComponent < $1.lastPathComponent }
}


/// Merges updates into an existing discovered plist without overwriting unrelated keys.
func updateDiscoveredPlist(label: String, updates: [String: Any]) {
    let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
    guard let data = try? Data(contentsOf: plistURL),
          var plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
        Logger.log("⚠️ Could not read discovered plist for \(label)")
        return
    }
    for (key, value) in updates { plist[key] = value }
    do {
        let updated = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try updated.write(to: plistURL, options: .atomic)
    } catch {
        Logger.log("❌ Failed to update discovered plist for \(label): \(error)")
    }
}


// MARK: - Dialog interaction recording

/// Records the outcome of the deferral prompt against every pending label.
/// Defined here (patcher-only) because DeferralPromptResult is patcher-only.
func recordDeferralOutcome(labels: [String], result: DeferralPromptResult, date: Date) {
    if case .partial(let deferred, let minutes) = result {
        for label in labels {
            LabelHistory.append(event: deferred.contains(label) ? .userDeferred(date: date, minutes: minutes)
                                                               : .userContinued(date: date),
                                label: label)
        }
        Logger.verbose("📖 History: \(deferred.count) deferred, \(labels.count - deferred.count) continued")
        return
    }
    let event: LabelHistoryEvent
    switch result {
    case .partial:
        return      // handled above
    case .proceed:
        event = .userContinued(date: date)
    case .deferred(let minutes):
        event = .userDeferred(date: date, minutes: minutes)
    case .timedOutDeferred(let minutes):
        event = .timedOutDeferred(date: date, minutes: minutes)
    case .deadlineForced:
        event = .deadlineForced(date: date)
    }
    for label in labels {
        LabelHistory.append(event: event, label: label)
    }
    Logger.verbose("📖 History: deferral outcome '\(event.type)' recorded for \(labels.count) label(s)")
}


// MARK: - Ensure status

/// Updates the status in `active_phase.json` during a `patcher ensure` run.
/// The scheduler writes the file before launching patcher and removes it after; this
/// function updates it in-place so the UI can show granular progress.
///
/// `statusDetail` is a typed value Available Software words in the user's language.
func writeEnsureStatus(_ status: DialogText, fraction: Double? = nil) {
    let url = AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
    var dict: [String: Any] = [:]
    if let data = try? Data(contentsOf: url),
       let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        dict = existing
    }
    dict["statusDetail"] = status.jsonObject
    // 0…1 while a download or install reports progress; absent otherwise.
    dict["fraction"] = fraction
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Phase progress

/// Per-item progress for a scheduler phase (scan, check, stage, apply), written into
/// `active_phase.json` for Available Software's Activity pane. Unlike the progress
/// window, it's reported on every run, scheduled or on demand.
///
/// Only an existing file is updated: the scheduler writes it before launching patcher
/// and removes it after, so a patcher run from the command line leaves nothing behind.
/// `patcher ensure` runs (`phase` = "install" for a catalog install, "update" for
/// PatcherMenu's update-now) keep their own status (`writeEnsureStatus`), so this stays
/// out of the apply step inside them.
///
/// Writes are throttled — a full scan reports 1,000+ labels, and each write wakes the
/// app's Config folder watcher — with a trailing write so a slow item still shows up.
enum PhaseProgress {

    /// Whether this process is running a scheduler phase that takes item progress.
    /// Settled once: the scheduler writes the phase before launching patcher.
    static let isReporting: Bool = {
        guard let dict = readActivePhase(), let phase = dict["phase"] as? String else { return false }
        return phase != "install" && phase != "update"
    }()

    private static let lock = NSLock()
    private static var lastWrite = Date.distantPast
    private static var pending: [String: Any]?
    private static var flushScheduled = false
    private static let minInterval: TimeInterval = 0.25

    private static var url: URL {
        AppConstants.patcherConfigFolderURL.appendingPathComponent("active_phase.json")
    }

    /// Item `current` of `total` (1-based) has started. `name` is the display name
    /// when known; the app falls back to the catalog's name for `label`.
    static func item(current: Int, total: Int, label: String, name: String? = nil) {
        guard isReporting else { return }
        var fields: [String: Any] = ["current": current, "total": total, "itemLabel": label,
                                     "fraction": NSNull()]
        fields["itemName"] = name ?? NSNull()
        // The first and last items always land; those in between are throttled.
        submit(fields, force: current <= 1 || current >= total)
    }

    /// How far the current item is along (0…1), or nil for a spinner.
    static func fraction(_ fraction: Double?) {
        guard isReporting else { return }
        submit(["fraction": fraction ?? NSNull()], force: false)
    }

    private static func submit(_ fields: [String: Any], force: Bool) {
        lock.lock(); defer { lock.unlock() }
        pending = (pending ?? [:]).merging(fields) { _, new in new }
        let wait = minInterval - Date().timeIntervalSince(lastWrite)
        if force || wait <= 0 {
            flushLocked()
        } else if !flushScheduled {
            flushScheduled = true
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + wait) {
                lock.lock(); defer { lock.unlock() }
                flushScheduled = false
                flushLocked()
            }
        }
    }

    private static func flushLocked() {
        guard let fields = pending else { return }
        pending = nil
        lastWrite = Date()
        guard var dict = readActivePhase() else { return }
        for (key, value) in fields {
            if value is NSNull { dict.removeValue(forKey: key) } else { dict[key] = value }
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func readActivePhase() -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - Log maintenance

/// Deletes log files in /Library/Logs/Patcher older than `days` days.
/// Returns the number of files deleted.
@discardableResult
func cleanLogs(olderThanDays days: Int) -> Int {
    let logDir = Logger.logDirectory
    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: logDir, includingPropertiesForKeys: [.contentModificationDateKey]
    ) else {
        Logger.log("⚠️ cleanLogs: could not list log directory '\(logDir.path)'.")
        return 0
    }

    let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
    var deleted = 0
    var errors  = 0

    for entry in entries where entry.pathExtension == "log" {
        guard let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              modified < cutoff
        else { continue }

        do {
            try FileManager.default.removeItem(at: entry)
            Logger.log("🗑️ cleanLogs: removed '\(entry.lastPathComponent)'.")
            deleted += 1
        } catch {
            Logger.log("❌ cleanLogs: failed to remove '\(entry.lastPathComponent)': \(error).")
            errors += 1
        }
    }

    Logger.log("✅ cleanLogs: \(deleted) file(s) removed, \(errors) error(s) (threshold: \(days) days).")
    return deleted
}


// MARK: - Cleanup after run
func cleanupAfterRun() {
    detachStalePatcherMounts()
    do {
        try FileManager.default.removeItem(atPath: AppConstants.patcherTempFolderURL.path)
        Logger.log("Deleted directory: \(AppConstants.patcherTempFolderURL.path)")
    } catch {
        Logger.log("Failed to delete directory: \(error)")
    }
}
