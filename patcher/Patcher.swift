//
//  Patcher.swift
//  patcher
//
//  Created by Gil Burns on 3/9/25.
//

import Foundation
import ArgumentParser

struct Patcher: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patcher",
        abstract: "Scans and patches macOS applications using Installomator.",
        version: AppConstants.patcherVersion,
        subcommands: [Scan.self, Check.self, LightScan.self, Remove.self, RollbackCommand.self, RetryRateLimited.self, Stage.self, StageOnDemand.self, Apply.self, ApplyQuiet.self, EnsureTool.self, ResetHistory.self, ResetBrokenState.self, ResetLabel.self, ResetRollback.self, RepairPermissions.self, CleanLogs.self, SendReport.self, TestWebhook.self, SyncMetadata.self, DialogDemo.self, SelfUpdateCommand.self, SelfUpdateApplyCommand.self],
//        defaultSubcommand: Scan.self
    )
}

extension Patcher {
    struct Scan: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Discover installed applications and check for available updates."
        )

        @Flag(name: .long, help: "Show a progress window (used when triggered from PatcherMenu).")
        var userInitiated: Bool = false

        @Flag(name: .long, help: "Scan only labels added or changed since the last scan (used by the scheduler after a label update). Scans every label when the last scan's labels can't be compared.")
        var changedLabels: Bool = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()

            let prefs = Preferences()

            if prefs.installomatorLabelsDisable {
                Logger.log("ℹ️ Installomator labels disabled by preference — skipping label setup and updates.")
            } else {
                setupInstallomatorLabels()
                if prefs.installomatorUpdateDisable {
                    Logger.log("ℹ️ Installomator label updates disabled by preference — skipping update check.")
                } else {
                    let dispatchGroup = DispatchGroup()
                    dispatchGroup.enter()
                    installomatorUpdate { dispatchGroup.leave() }
                    dispatchGroup.wait()
                }
            }

            logEnvironmentVariables()

            let total = userInitiated ? countScanLabels() : 0
            let dialog = userInitiated ? Presenters.makeProgressWindow(
                title:   prefs.appTitle,
                message: .scanningApps(count: total),
                total:   total
            ) : nil

            let labelsAvailable = scanAppsForUpdates(changedLabelsOnly: changedLabels) { current, total, labelName in
                PhaseProgress.item(current: current, total: total, label: labelName)
                dialog?.setProgress(current, of: total, label: .scanningLabel(labelName),
                                    icon: resolveLabelIcon(label: labelName))
            }

            if let dialog {
                dialog.resetIcons()
                let updateCount = countPendingUpdates()
                let summary: DialogText = !labelsAvailable
                    ? .labelsUnavailable
                    : updateCount == 0
                    ? .noUpdatesAvailable
                    : .updatesAvailableToDownload(count: updateCount)
                dialog.update(message: summary)
                dialog.updateProgress(.complete)
                Thread.sleep(forTimeInterval: 5.0)
            }
            dialog?.close()
            cleanupAfterRun()

            // Tell the scheduler this scan didn't happen, so it retries next cycle
            // instead of waiting out ScanIntervalDays.
            if !labelsAvailable {
                throw ExitCode(AppConstants.labelsUnavailableExitCode)
            }
        }
    }
}

extension Patcher {
    struct Check: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Check previously discovered applications for available updates."
        )

        @Flag(name: .long, help: "Show a progress window (used when triggered from PatcherMenu).")
        var userInitiated: Bool = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()

            let prefs = Preferences()

            if prefs.installomatorLabelsDisable {
                Logger.log("ℹ️ Installomator labels disabled by preference — skipping label setup and updates.")
            } else {
                setupInstallomatorLabels()
                if prefs.installomatorUpdateDisable {
                    Logger.log("ℹ️ Installomator label updates disabled by preference — skipping update check.")
                } else {
                    let dispatchGroup = DispatchGroup()
                    dispatchGroup.enter()
                    installomatorUpdate { dispatchGroup.leave() }
                    dispatchGroup.wait()
                }
            }

            logEnvironmentVariables()

            let total = userInitiated ? countCheckLabels() : 0
            let dialog = userInitiated ? Presenters.makeProgressWindow(
                title:   prefs.appTitle,
                message: .checkingApps(count: total),
                total:   total
            ) : nil

            if dialog != nil { Thread.sleep(forTimeInterval: 2.0) }

            checkDiscoveredAppsForUpdates { current, total, displayName, labelId in
                PhaseProgress.item(current: current, total: total, label: labelId, name: displayName)
                let iconPath: String? = {
                    let fm = FileManager.default
                    let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(labelId).plist")
                    if let data = try? Data(contentsOf: plistURL),
                       let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                       let installs = plist["foundInstalls"] as? [[String: Any]] {
                        for install in installs {
                            if let appPath = install["path"] as? String,
                               appPath.hasSuffix(".app"),
                               fm.fileExists(atPath: appPath) {
                                return appPath
                            }
                        }
                    }
                    // May be a remote raw.githubusercontent.com URL before the first
                    // metadata sync — PatcherNotifier downloads URLs, so pass it whole.
                    guard let metaIcon = resolveIconURL(for: labelId) else { return nil }
                    return metaIcon.isFileURL ? metaIcon.path : metaIcon.absoluteString
                }()
                dialog?.setProgress(current, of: total, label: .checkingApp(displayName), icon: iconPath)
            }

            if let dialog {
                dialog.resetIcons()
                let updateCount = countPendingUpdates()
                let summary: DialogText = updateCount == 0
                    ? .noUpdatesAvailable
                    : .updatesAvailableToDownload(count: updateCount)
                dialog.update(message: summary)
                dialog.updateProgress(.complete)
                Thread.sleep(forTimeInterval: 5.0)
            }
            dialog?.close()
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct LightScan: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "lightScan",
            abstract: "Check uninstalled labels for apps installed by other means, without re-running label scripts."
        )

        @Option(name: .long, help: "Scan only this specific label (used by the Applications folder watcher).")
        var label: String?

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()

            if let label {
                Logger.log("🔍 Watcher-triggered scan for '\(label)'")
                scanSingleLabel(label)
            } else {
                checkScannedAppsForInstall()
            }

            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Remove (or, in report mode, report) the apps of labels listed in RemovalLabels."
        )

        @Option(name: .long, help: "Only this label (must be listed in RemovalLabels).")
        var label: String?

        @Flag(name: .long, help: "Report what would be removed without removing anything, whatever RemovalMode says.")
        var dryRun: Bool = false

        @Flag(name: .long, help: .hidden)
        var scheduled: Bool = false

        func run() throws {
            // The scheduler runs this every cycle with --scheduled: quiet in the log unless
            // something changed. Run by hand, every finding is shown.
            Logger.verbose("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.verbose("Process ID: \(AppConstants.currentPid)")
            configureLogging()
            setupApplicationSupportFolders(quiet: true)

            runRemovalPass(labelFilter: label, dryRun: dryRun, showAll: !scheduled)
        }
    }
}

extension Patcher {
    struct RollbackCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rollback",
            abstract: "Roll back the apps of labels listed in RollbackHold to their previous version, and release labels taken out of it."
        )

        @Flag(name: .long, help: .hidden)
        var scheduled: Bool = false

        func run() throws {
            // The scheduler runs this every cycle with --scheduled while anything is held:
            // quiet in the log unless something changed. Run by hand, every finding is shown.
            Logger.verbose("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.verbose("Process ID: \(AppConstants.currentPid)")
            configureLogging()
            setupApplicationSupportFolders(quiet: true)

            runRollbackPass(showAll: !scheduled)
            detachStalePatcherMounts()
            try? FileManager.default.removeItem(at: AppConstants.patcherTempFolderURL)
        }
    }
}

extension Patcher {
    struct RetryRateLimited: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "retryRateLimited",
            abstract: "Re-run labels a scan or check deferred because the GitHub API rate limit was reached."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()
            retryGitHubDeferredLabels()
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct Stage: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download and stage pending updates for previously discovered applications."
        )

        @Option(name: .long, help: "Only stage this label (bypasses bandwidth limit).")
        var label: String?

        @Flag(name: .long, help: "Show a progress dialog (used when triggered from PatcherMenu).")
        var userInitiated: Bool = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()

            let prefs = Preferences()
            let bypass = label != nil || userInitiated

            let total = userInitiated ? countStageableUpdates() : 0
            let dialog = (userInitiated && total > 0) ? Presenters.makeProgressWindow(
                title:   prefs.appTitle,
                message: .downloadingUpdates(count: total),
                total:   total
            ) : nil

            if dialog != nil { Thread.sleep(forTimeInterval: 2.0) }

            // Download progress shows in the window, within each item, and in the
            // Activity pane.
            let reportsProgress = dialog != nil || PhaseProgress.isReporting
            if reportsProgress {
                LiveProgress.push { detail in
                    dialog?.setItemProgress(detail)
                    PhaseProgress.fraction(detail.fraction)
                }
            }
            defer { if reportsProgress { LiveProgress.pop(restoring: nil) } }

            downloadAndStageUpdates(bypassBandwidthLimit: bypass, labelFilter: label,
                onDownloadStart: { current, total, displayName, labelId in
                    PhaseProgress.item(current: current, total: total, label: labelId, name: displayName)
                    let iconPath: String? = {
                        let fm = FileManager.default
                        let plistURL = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(labelId).plist")
                        if let data = try? Data(contentsOf: plistURL),
                           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                           let installs = plist["foundInstalls"] as? [[String: Any]] {
                            for install in installs {
                                if let appPath = install["path"] as? String,
                                   appPath.hasSuffix(".app"),
                                   fm.fileExists(atPath: appPath) {
                                    return appPath
                                }
                            }
                        }
                        let metaIcon = AppConstants.installomatorMetadataFolderURL
                            .appendingPathComponent("Icons")
                            .appendingPathComponent("\(labelId).png")
                        return fm.fileExists(atPath: metaIcon.path) ? metaIcon.path : nil
                    }()
                    dialog?.beginItem(current: current, of: total, label: .downloadingApp(displayName), icon: iconPath)
                },
                onDownloadComplete: { current, total in
                    dialog?.completeItem(current: current, of: total)
                }
            )

            if let dialog {
                dialog.resetIcons()
                let ready = StagedCache.entries().count
                let remaining = countPendingUpdates()
                var parts: [DialogText] = []
                if ready > 0 { parts.append(.updatesReadyToInstall(count: ready)) }
                if remaining > 0 { parts.append(.updatesStillWaitingToDownload(count: remaining)) }
                let summary: DialogText = parts.isEmpty ? .noMoreToDownload : .sentences(parts)
                dialog.update(message: summary)
                dialog.updateProgress(.complete)
                Thread.sleep(forTimeInterval: 5.0)
            }
            dialog?.close()
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct StageOnDemand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "stageOnDemand",
            abstract: "Download and stage pending updates immediately, bypassing any configured bandwidth limit."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")

            setupApplicationSupportFolders()
            downloadAndStageUpdates(bypassBandwidthLimit: true)
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct Apply: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install staged updates for previously discovered applications."
        )

        @Option(name: .long, help: "Only apply the staged update for this label.")
        var label: String?

        @Option(name: .long, help: "Days pending from the scheduler's firstPendingDate (overrides the stagedTimestamp fallback).")
        var daysPending: Int?

        @Flag(name: .long, help: "Skip the deferral prompt and go straight to the patching window (used when triggered from PatcherMenu).")
        var userInitiated: Bool = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()
            applyUpdates(labelFilter: label, daysPending: daysPending, userInitiated: userInitiated)
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct ApplyQuiet: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "applyQuiet",
            abstract: "Silently install staged updates where no blocking process is running. Skipped items are not counted as deferrals."
        )

        @Option(name: .long, help: "Only apply the staged update for this label.")
        var label: String?

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()
            applyUpdates(labelFilter: label, silentApply: true)
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct ResetHistory: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resetHistory",
            abstract: "Delete patch history for all labels, or a single label if specified."
        )

        @Argument(help: "Installomator label whose history should be reset. Omit to reset all labels.")
        var label: String?

        func run() throws {
            configureLogging()
            setupApplicationSupportFolders()

            if let label = label {
                resetLabelHistory(label)
            } else {
                resetAllLabelHistory()
            }

            cleanupAfterRun()
        }

        private func resetLabelHistory(_ label: String) {
            let historyURL = LabelHistory.url(for: label)
            guard FileManager.default.fileExists(atPath: historyURL.path) else {
                Logger.log("ℹ️ No history found for '\(label)' — nothing to reset.")
                return
            }
            do {
                try FileManager.default.removeItem(at: historyURL)
                Logger.log("✅ History reset for '\(label)'.")
            } catch {
                Logger.log("❌ Failed to reset history for '\(label)': \(error)")
            }
        }

        private func resetAllLabelHistory() {
            let cacheURL = AppConstants.patcherCacheFolderURL
            guard let labelDirs = try? FileManager.default.contentsOfDirectory(
                at: cacheURL, includingPropertiesForKeys: [.isDirectoryKey]
            ) else {
                Logger.log("ℹ️ Cache directory is empty or missing — nothing to reset.")
                return
            }

            var resetCount = 0
            var errorCount = 0

            for labelDir in labelDirs {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: labelDir.path, isDirectory: &isDir),
                      isDir.boolValue else { continue }

                let historyURL = labelDir.appendingPathComponent(LabelHistory.fileName)
                guard FileManager.default.fileExists(atPath: historyURL.path) else { continue }

                do {
                    try FileManager.default.removeItem(at: historyURL)
                    Logger.log("✅ History reset for '\(labelDir.lastPathComponent)'.")
                    resetCount += 1
                } catch {
                    Logger.log("❌ Failed to reset history for '\(labelDir.lastPathComponent)': \(error)")
                    errorCount += 1
                }
            }

            if resetCount == 0 && errorCount == 0 {
                Logger.log("ℹ️ No history files found — nothing to reset.")
            } else {
                Logger.log("✅ Reset complete — \(resetCount) reset, \(errorCount) failed.")
            }
        }
    }
}

extension Patcher {
    struct ResetBrokenState: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resetBroken",
            abstract: "Clear broken/failed state for all labels, or a single label if specified."
        )

        @Argument(help: "Installomator label whose broken state should be cleared. Omit to clear all labels.")
        var label: String?

        func run() throws {
            configureLogging()
            setupApplicationSupportFolders()

            if let label {
                resetBrokenStateForLabel(label)
            } else {
                resetAllBrokenState()
            }

            cleanupAfterRun()
        }

        private func resetBrokenStateForLabel(_ label: String) {
            guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                Logger.log("ℹ️ config.json not found or unreadable — nothing to reset.")
                return
            }

            var scanBroken   = config["lastScanBrokenLabels"] as? [String]    ?? []
            var stageBroken  = config["stageBrokenLabels"]    as? [String]    ?? []
            var stageFailed  = config["stageFailedAttempts"]  as? [String: Int]    ?? [:]
            var applyFailed  = config["applyFailedAttempts"]  as? [String: Int]    ?? [:]
            var applyBroken  = config["applyBrokenVersions"]  as? [String: String] ?? [:]

            let wasPresent = scanBroken.contains(label)
                || stageBroken.contains(label)
                || stageFailed[label] != nil
                || applyFailed[label] != nil
                || applyBroken[label] != nil

            guard wasPresent else {
                Logger.log("ℹ️ '\(label)' has no broken/failed state recorded — nothing to reset.")
                return
            }

            scanBroken.removeAll  { $0 == label }
            stageBroken.removeAll { $0 == label }
            stageFailed.removeValue(forKey: label)
            applyFailed.removeValue(forKey: label)
            applyBroken.removeValue(forKey: label)

            updateConfigJSON([
                "lastScanBrokenLabels": scanBroken,
                "stageBrokenLabels":    stageBroken,
                "stageFailedAttempts":  stageFailed,
                "applyFailedAttempts":  applyFailed,
                "applyBrokenVersions":  applyBroken
            ])
            Logger.log("✅ Broken/failed state cleared for '\(label)'.")
        }

        private func resetAllBrokenState() {
            guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
                  (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) != nil else {
                Logger.log("ℹ️ config.json not found or unreadable — nothing to reset.")
                return
            }

            updateConfigJSON([
                "lastScanBrokenLabels": [String](),
                "stageBrokenLabels":    [String](),
                "stageFailedAttempts":  [String: Int](),
                "stageLabelHashes":     [String: String](),
                "applyFailedAttempts":  [String: Int](),
                "applyBrokenVersions":  [String: String]()
            ])
            Logger.log("✅ Broken/failed state cleared for all labels.")
        }
    }
}

extension Patcher {
    struct ResetLabel: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resetLabel",
            abstract: "Fully reset a label: remove its staged cache and move it from Discovered back to Scanned."
        )

        @Argument(help: "Installomator label to reset.")
        var label: String

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()
            setupApplicationSupportFolders()
            performReset(label)
            cleanupAfterRun()
        }

        private func performReset(_ label: String) {
            let fm               = FileManager.default
            let cacheDir         = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
            let discoveredPlist  = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
            let scannedPlist     = AppConstants.patcherScannedFolderURL.appendingPathComponent("\(label).plist")

            let hasCacheDir        = fm.fileExists(atPath: cacheDir.path)
            let hasDiscoveredPlist = fm.fileExists(atPath: discoveredPlist.path)

            guard hasCacheDir || hasDiscoveredPlist else {
                Logger.log("ℹ️ '\(label)' — no cache directory or discovered plist found; nothing to reset.")
                return
            }

            var errors = 0

            // 1. Remove cache directory (staged installer, metadata.json, history.json).
            if hasCacheDir {
                do {
                    try fm.removeItem(at: cacheDir)
                    Logger.log("🗑️ Removed cache directory for '\(label)'.")
                } catch {
                    Logger.log("❌ Failed to remove cache directory for '\(label)': \(error)")
                    errors += 1
                }
            }

            // 2. Strip install-specific keys from the discovered plist and write it to Scanned.
            if hasDiscoveredPlist {
                if let data = try? Data(contentsOf: discoveredPlist),
                   var dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    dict.removeValue(forKey: "installedVersion")
                    dict.removeValue(forKey: "updateStatus")
                    dict.removeValue(forKey: "foundInstalls")
                    do {
                        let scannedData = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
                        try scannedData.write(to: scannedPlist, options: .atomic)
                        Logger.log("💾 Wrote scanned plist for '\(label)'.")
                    } catch {
                        Logger.log("❌ Failed to write scanned plist for '\(label)': \(error)")
                        errors += 1
                    }
                } else {
                    Logger.log("⚠️ Could not read discovered plist for '\(label)' — scanned plist not written.")
                }

                // 3. Remove the discovered plist.
                do {
                    try fm.removeItem(at: discoveredPlist)
                    Logger.log("🗑️ Removed discovered plist for '\(label)'.")
                } catch {
                    Logger.log("❌ Failed to remove discovered plist for '\(label)': \(error)")
                    errors += 1
                }
            }

            if errors == 0 {
                Logger.log("✅ '\(label)' fully reset — will be re-evaluated on next scan.")
            } else {
                Logger.log("⚠️ '\(label)' reset completed with \(errors) error(s) — check log for details.")
            }
        }
    }
}

extension Patcher {
    struct ResetRollback: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resetRollback",
            abstract: "Delete the rollback store (kept installers) for all labels, or a single label if specified."
        )

        @Argument(help: "Installomator label whose rollback store to delete. Omit to delete every label's.")
        var label: String?

        @Flag(name: .long, help: "Also delete the store of a label that is held at a rolled-back version.")
        var force = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()
            setupApplicationSupportFolders()

            let labels = RollbackStore.labels().filter { label == nil || $0 == label }
            if labels.isEmpty {
                Logger.log("ℹ️ No rollback store found\(label.map { " for '\($0)'" } ?? "") — nothing to reset.")
                cleanupAfterRun()
                return
            }
            for name in labels {
                if !force, let hold = RollbackStore.manifest(for: name)?.hold {
                    Logger.log("⚠️ \(name) is held at v\(hold.version) — store kept. Release it first, or use --force.")
                    continue
                }
                purgeRollbackStore(label: name, reason: "resetRollback")
            }
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct RepairPermissions: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "repairPermissions",
            abstract: "Reset ownership (root:wheel) and permissions (dirs 755, files 644) on all patcher data folders."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            // Setup application support folders
            setupApplicationSupportFolders()

            repairPermissions()
            
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct EnsureTool: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ensure",
            abstract: "Ensure a specific label is scanned, staged, and applied. Used to bootstrap required tools (e.g. dialog)."
        )

        @Argument(help: "Installomator label name to ensure is installed and current.")
        var label: String

        @Flag(name: .customLong("user-initiated"),
              help: "Update an app the user asked to update now (PatcherMenu): show the apply window or notifications, ask before quitting an open app, and keep the usual IgnoreAppsInHomeFolder handling.")
        var userInitiated = false

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()

            let prefs = Preferences()
            if prefs.installomatorLabelsDisable {
                Logger.log("ℹ️ Installomator labels disabled by preference — skipping label setup.")
            } else {
                setupInstallomatorLabels()
            }

            // Log Info (Verbose only)
            logEnvironmentVariables()

            guard label != SelfUpdate.label else {
                Logger.log("⏭️ ensure: '\(label)' is Third Party Patcher itself — use 'patcher selfUpdate'.")
                return
            }

            guard !prefs.removalLabelsExcludedFromPatching.contains(label) else {
                Logger.log("⛔ ensure: '\(label)' is listed in RemovalLabels — not installing it.")
                return
            }

            guard !rollbackHeldLabels(prefs: prefs).contains(label) else {
                Logger.log("⏸️ ensure: '\(label)' is held by RollbackHold — not updating it.")
                return
            }

            Logger.log("🔧 Ensuring '\(label)' is current…")

            writeEnsureStatus(.scanning)
            // Self-service request — install the current version now, ignoring UpdateDelayDays.
            guard scanSingleLabel(label, bypassUpdateDelay: true) else {
                Logger.log("❌ ensure: scan failed for '\(label)' — aborting.")
                cleanupAfterRun()
                return
            }

            // Download and install progress shows in Available Software's status line.
            LiveProgress.push { detail in writeEnsureStatus(.progress(detail), fraction: detail.fraction) }
            defer { LiveProgress.pop(restoring: nil) }

            // An installer already staged for this version is reused, not downloaded again.
            writeEnsureStatus(.progress(.downloading(fraction: nil, received: nil, total: nil)))
            downloadAndStageUpdates(bypassBandwidthLimit: true, bypassIgnoreHomeFolder: !userInitiated, bypassUpdateDelay: true, labelFilter: label)
            writeEnsureStatus(.progress(.installing(fraction: nil)))
            if userInitiated {
                // An update the user pushed through from PatcherMenu: the usual apply
                // window (or notifications) without the deferral prompt, and a quit prompt
                // for an open app.
                applyUpdates(labelFilter: label, userInitiated: true, askBeforeQuittingApps: true)
            } else {
                applyUpdates(labelFilter: label, suppressDialog: true, bypassIgnoreHomeFolder: true)
            }

            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct SendReport: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sendReport",
            abstract: "Send the accumulated webhook report and clear the report log."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            let log = loadWebhookReportLog()
            guard !log.isEmpty else {
                Logger.log("ℹ️ Webhook report: nothing accumulated — skipping send.")
                return
            }

            let prefs     = Preferences()
            let threshold = prefs.webhookStageFailureThreshold

            // Apply stage-failure threshold at send time
            let reportableStageFailures = log.stageFailures.filter {
                $0.consecutiveFailures >= threshold
            }

            let successful = log.applyResults.filter(\.success).map {
                WebhookLabelResult(label: $0.label, displayName: $0.displayName,
                                   fromVersion: $0.fromVersion, toVersion: $0.toVersion,
                                   failureReason: nil)
            }
            let applyFailed = log.applyResults.filter { !$0.success }.map {
                WebhookLabelResult(label: $0.label, displayName: $0.displayName,
                                   fromVersion: $0.fromVersion, toVersion: nil,
                                   failureReason: $0.reason ?? "Installation failed")
            }
            let stageFailed = reportableStageFailures.map {
                WebhookLabelResult(label: $0.label, displayName: $0.displayName,
                                   fromVersion: nil, toVersion: nil,
                                   failureReason: "Stage failed (\($0.consecutiveFailures)×): \($0.reason)")
            }
            let removalEntries = log.removals ?? []
            let removalFailed = removalEntries.filter { $0.outcome == RemovalOutcome.failed.rawValue }.map {
                WebhookLabelResult(label: $0.label, displayName: $0.displayName,
                                   fromVersion: nil, toVersion: nil,
                                   failureReason: "Removal failed (\($0.path)): \($0.reason ?? "unknown error")")
            }
            var removals = WebhookRemovalLines()
            for entry in removalEntries {
                let line = "\(entry.displayName) — \(entry.path)"
                switch entry.outcome {
                case RemovalOutcome.removed.rawValue:   removals.removed.append(line)
                case RemovalOutcome.candidate.rawValue: removals.wouldRemove.append(line)
                default: break
                }
            }
            let rollbackEntries = log.rollbacks ?? []
            let rollbackFailed = rollbackEntries.filter { $0.outcome == "failed" }.map {
                WebhookLabelResult(label: $0.label, displayName: $0.displayName,
                                   fromVersion: $0.fromVersion, toVersion: nil,
                                   failureReason: "Rollback to \($0.toVersion ?? "?") failed: \($0.reason ?? "installation failed")")
            }
            var rollbacks = WebhookRollbackLines()
            for entry in rollbackEntries {
                switch entry.outcome {
                case "rolledBack":
                    rollbacks.rolledBack.append("\(entry.displayName) — \(entry.fromVersion ?? "?") → \(entry.toVersion ?? "?")")
                case "released":
                    rollbacks.released.append("\(entry.displayName) — was held at \(entry.fromVersion ?? "?")")
                default: break
                }
            }
            let failed = applyFailed + stageFailed + removalFailed + rollbackFailed

            guard !successful.isEmpty || !failed.isEmpty || !removals.isEmpty || !rollbacks.isEmpty else {
                Logger.log("ℹ️ Webhook report: no reportable events after filtering — skipping send.")
                clearWebhookReportLog()
                return
            }

            Logger.log("📊 Webhook report: \(successful.count) applied, \(applyFailed.count) apply-failed, \(stageFailed.count) stage-failed (threshold \(threshold)×), \(removals.removed.count) removed, \(removals.wouldRemove.count) would-remove, \(removalFailed.count) removal-failed, \(rollbacks.rolledBack.count) rolled back, \(rollbackFailed.count) rollback-failed, \(rollbacks.released.count) released.")

            let device = collectWebhookDeviceInfo()
            sendWebhooks(device: device, successful: successful, failed: failed, removals: removals,
                         rollbacks: rollbacks, prefs: prefs)
            clearWebhookReportLog()
        }
    }
}

extension Patcher {
    struct CleanLogs: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cleanLogs",
            abstract: "Delete log files in /Library/Logs/Patcher older than a specified number of days."
        )

        @Option(name: .long, help: "Delete log files older than this many days. Defaults to the LogRetentionDays preference (default 90). Pass 0 to skip.")
        var days: Int?

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            let retention = days ?? Preferences().logRetentionDays
            guard retention > 0 else {
                Logger.log("ℹ️ cleanLogs: retention set to 0 — skipping.")
                return
            }
            Logger.log("ℹ️ cleanLogs: removing logs older than \(retention) days…")
            cleanLogs(olderThanDays: retention)
        }
    }
}

extension Patcher {
    struct SyncMetadata: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "metadata",
            abstract: "Download and sync the Installomator metadata repository (icons, descriptions) to local storage."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()
            setupApplicationSupportFolders()
            syncMetadataRepo(prefs: Preferences())
            cleanupAfterRun()
        }
    }
}

extension Patcher {
    struct TestWebhook: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "testWebhook",
            abstract: "Send a test webhook notification to validate connectivity and message format."
        )

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            let prefs = Preferences()

            guard !prefs.webhookURLTeams.isEmpty || !prefs.webhookURLSlack.isEmpty else {
                Logger.log("⚠️ No webhook URLs configured (WebhookURLTeams / WebhookURLSlack) — nothing to send.")
                return
            }

            Logger.log("🔍 Collecting device info…")
            let device = collectWebhookDeviceInfo()
            Logger.log("   Computer : \(device.computerName)")
            Logger.log("   Hostname : \(device.hostname)")
            Logger.log("   Serial   : \(device.serialNumber)")
            Logger.log("   User     : \(device.consoleUser.isEmpty ? "(none)" : device.consoleUser)")
            Logger.log("   MDM      : \(device.mdmName)\(device.mdmConsoleURL.map { " — \($0)" } ?? "")")

            let fakeSuccessful: [WebhookLabelResult] = [
                WebhookLabelResult(label: "firefox",   displayName: "Firefox",
                                   fromVersion: "124.0.2",       toVersion: "125.0.1",      failureReason: nil),
                WebhookLabelResult(label: "slack",     displayName: "Slack",
                                   fromVersion: "4.38.2",        toVersion: "4.39.0",       failureReason: nil),
                WebhookLabelResult(label: "zoom",      displayName: "Zoom",
                                   fromVersion: "6.1.5.26030",   toVersion: "6.2.0.31085",  failureReason: nil),
            ]
            let fakeFailed: [WebhookLabelResult] = [
                WebhookLabelResult(label: "microsoftteams", displayName: "Microsoft Teams",
                                   fromVersion: "24065.903.2907", toVersion: nil,
                                   failureReason: "Download failed — teamID mismatch"),
            ]

            Logger.log("📣 Sending test webhook(s)…")
            sendWebhooks(device: device, successful: fakeSuccessful, failed: fakeFailed,
                         prefs: prefs, forceTest: true)
            Logger.log("✅ Test complete.")
        }
    }
}

extension Patcher {
    struct SelfUpdateCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "selfUpdate",
            abstract: "Check for a newer Third Party Patcher and hand its install to a separate launchd job.",
            discussion: """
            Exit status: 0 up to date, 10 handed off, 11 a self-update is already in progress, 12 skipped for low disk space, 1 failed.
            """
        )

        @Option(name: .long, help: "Hand off this local package instead of running the label (testing). Still verified: same Team ID, newer version.")
        var pkg: String?

        func run() throws {
            Logger.log("Patcher Version: \(AppConstants.patcherVersion)")
            Logger.log("Process ID: \(AppConstants.currentPid)")
            configureLogging()

            setupApplicationSupportFolders()
            let result = runSelfUpdate(localPkg: pkg)
            cleanupAfterRun()
            if result != .upToDate { throw ExitCode(result.rawValue) }
        }
    }

    struct SelfUpdateApplyCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: SelfUpdate.applySubcommand,
            abstract: "Install a handed-off self-update. Run only by the com.gilburns.patcher.selfupdate job.",
            shouldDisplay: false
        )

        func run() throws {
            // No cleanupAfterRun(): the helper never creates the per-run temp folder
            // or mounts anything, so there's nothing to clean up.
            configureLogging()
            runSelfUpdateApply()
        }
    }
}
