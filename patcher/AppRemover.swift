//
//  AppRemover.swift
//  patcher
//
//  The removal pass (`patcher remove`): finds the apps of RemovalLabels, checks each copy
//  is really that app and safe to remove, then reports it (RemovalMode = report) or
//  quits and removes it (RemovalMode = remove). Policy lives in Shared/AppRemoval.swift.
//
//  Runs every scheduler cycle, so it stays quiet unless something changed: a finding is
//  logged and recorded once, when its outcome differs from the last pass.
//

import Foundation
import Security

// MARK: - Entry point

struct RemovalPassSummary {
    var removed = 0
    var candidates = 0
    var refused = 0
    var skipped = 0
    var failed = 0
    var news = 0
    /// App data items deleted, or that would be in report mode (RemovalAppData).
    var appData = 0
}

/// Runs one removal pass. `labelFilter` limits it to one label. `dryRun` forces report
/// mode whatever RemovalMode says and changes nothing on disk: no state, history, webhook
/// entries, label-file cleanup or pending deletes. It starts from empty state, so every
/// finding is logged, not just what changed since the last pass. `showAll` (a run by hand)
/// also logs every finding and the summary; history and webhook entries are still written
/// only for what changed.
@discardableResult
func runRemovalPass(labelFilter: String? = nil, dryRun: Bool = false,
                    showAll: Bool = false) -> RemovalPassSummary {
    let prefs = Preferences()
    let mode: RemovalMode = dryRun ? .report : prefs.removalMode
    let scope = prefs.removalScope
    var state = dryRun ? RemovalState() : RemovalState.load()
    let originalState = state
    var summary = RemovalPassSummary()
    var records: [RemovalRecord] = []

    // Logged once, before the first line this pass has to say.
    var announced = false
    func say(_ message: String) {
        if !announced {
            announced = true
            Logger.log("--------------------------------------------------")
            Logger.log("🗑️ Removal pass — mode: \(mode.rawValue)\(dryRun ? " (dry run)" : ""), scope: \(scope.rawValue), running apps: \(prefs.removalRunningAppAction.rawValue)")
            let excluded = prefs.removalExcludedHomeFolders
            if !excluded.isEmpty {
                Logger.log("🗑️ Excluded home folders: \(excluded.joined(separator: ", "))")
            }
        }
        Logger.log(message)
    }

    retryPendingDeletes(&state, say: say)

    // Labels listed in both RemovalLabels and RequiredLabels: RequiredLabels wins.
    let conflicts = Set(prefs.removalLabelsConfigured).subtracting(prefs.removalLabels)
        .subtracting([SelfUpdate.label])
    for label in conflicts.sorted() where showAll || state.labelRefusals[label] != .requiredLabel {
        say("⚠️ \(label): \(RemovalReason.requiredLabel.explanation)")
        state.labelRefusals[label] = .requiredLabel
    }

    var labels = prefs.removalLabels
    if let labelFilter {
        guard labels.contains(labelFilter) else {
            Logger.log("ℹ️ Removal: '\(labelFilter)' is not in RemovalLabels — nothing to do.")
            return summary
        }
        labels = [labelFilter]
    } else {
        // Forget labels no longer listed.
        let listed = Set(labels).union(conflicts)
        for label in Set(state.labels.keys).union(state.labelRefusals.keys)
            .union(state.identityAttempts.keys).union(state.removedBundles.keys)
            .union(state.appDataReported.keys).union(state.appDataHeld.keys) where !listed.contains(label) {
            state.labels[label] = nil
            state.labelRefusals[label] = nil
            state.identityAttempts[label] = nil
            state.removedBundles[label] = nil
            state.appDataReported[label] = nil
            state.appDataHeld[label] = nil
            try? FileManager.default.removeItem(at: RemovalIdentity.url(for: label))
            Logger.verbose("🗑️ Removal: \(label) is no longer in RemovalLabels — state cleared")
        }
    }

    guard !labels.isEmpty else {
        if showAll && conflicts.isEmpty { Logger.log("ℹ️ Removal: RemovalLabels is empty — nothing to do.") }
        if !dryRun && state != originalState { saveRemovalState(state) }
        return summary
    }

    let labelsVersion = loadEffectiveLabelsVersion()
    let homes = userHomeFolders()
    let excludedHomeFolders = prefs.removalExcludedHomeFolders
    let probe = ComponentActivityProbe()
    let appDataTier = prefs.removalAppData
    let installedApps = InstalledAppsInventory()
    // Apps removed before removal kept a list of them (or before this label had any).
    lazy var history = RemovalHistory.load()
    // Dock tiles of removed copies, fixed once for every label at the end of the pass.
    var dockRemoved: [String] = []
    var dockReplacements: [String: String] = [:]
    var dockLabels: [String: String] = [:]

    for label in labels {
        // Resolved before the cleanup below: the label's last Discovered/Scanned plist is
        // a fallback when the label script can't be run.
        let identity = resolveRemovalIdentity(label: label, labelsVersion: labelsVersion,
                                              state: &state, say: say)

        // In remove mode a removal label is never patched: drop anything the patch phases
        // left behind. Report mode (and a dry run, which forces it) leaves them alone.
        if mode == .remove {
            removeDiscoveredPlistIfPresent(label: label)
            removeScannedPlistIfPresent(label: label)
            removeStagedInstallFileIfPresent(label: label)
            purgeRollbackStore(label: label, reason: "it is in RemovalLabels")
        }

        guard let identity else {
            if showAll || state.labelRefusals[label] != .identityUnavailable {
                say("⚠️ \(label): \(RemovalReason.identityUnavailable.explanation)")
                state.labelRefusals[label] = .identityUnavailable
            }
            continue
        }

        if let refusal = identity.refusal {
            let reason = RemovalReason(refusal)
            if state.labelRefusals[label] != reason {
                say("⛔ \(label) (\(identity.displayName)): not removable — \(reason.explanation)")
                state.labelRefusals[label] = reason
                summary.news += 1
            } else if showAll {
                say("⛔ \(label) (\(identity.displayName)): not removable — \(reason.explanation)")
            }
            summary.refused += 1
            state.labels[label] = nil
            continue
        }
        if state.labelRefusals[label] != nil {
            Logger.verbose("🗑️ \(label): label is now eligible for removal")
            state.labelRefusals[label] = nil
        }

        // /Applications copies first: a home copy whose embedded components are active may
        // still be removed when a verified /Applications copy is kept (see `isSurvivor`).
        let found = findAppCopies(bundleName: identity.bundleName, homes: homes)
        let ordered = found.filter { !isHomePath($0) } + found.filter { isHomePath($0) }
        var seen = Set<String>()
        var evaluated: [(path: String, result: CopyResult)] = []
        var applicationsResults: [(path: String, result: CopyResult)] = []
        var verifiedSurvivors: [String: Bool] = [:]
        var newsPaths = Set<String>()

        func hasSurvivor(bundleID: String?) -> Bool {
            guard let bundleID else { return false }
            return applicationsResults.contains { entry in
                guard entry.result.record.bundleID == bundleID else { return false }
                if let known = verifiedSurvivors[entry.path] { return known }
                let kept = isSurvivor(path: entry.path, result: entry.result,
                                      expectedTeamID: identity.expectedTeamID)
                verifiedSurvivors[entry.path] = kept
                return kept
            }
        }

        // Another copy of the same app that removal leaves in place (an excluded folder, a git
        // working tree, ~/Library, a volume…): its components must not be taken down.
        func keptCopy(otherThan path: String, bundleID: String?) -> String? {
            guard let bundleID else { return nil }
            return found.first { other in
                guard other != path, !isSymlink(other),
                      bundleIdentifier(of: other) == bundleID else { return false }
                let decision = RemovalPathPolicy.evaluate(
                    path: other, resolvedPath: realPath(other), expectedBundleName: identity.bundleName,
                    scope: scope, excludedHomeFolders: excludedHomeFolders)
                switch decision {
                case .allowed, .rejected(.notExpectedBundle): return false
                case .rejected: return true
                }
            }
        }

        for path in ordered {
            seen.insert(path)
            let result = evaluateCopy(path: path, identity: identity, mode: mode, scope: scope,
                                      runningAction: prefs.removalRunningAppAction,
                                      excludedHomeFolders: excludedHomeFolders,
                                      probe: probe, hasSurvivor: hasSurvivor,
                                      keptCopy: { keptCopy(otherThan: $0, bundleID: $1) },
                                      previous: state.labels[label]?[path], state: &state, say: say)
            evaluated.append((path, result))
            if !isHomePath(path) { applicationsResults.append((path, result)) }

            switch result.outcome {
            case .removed:   summary.removed += 1
            case .candidate: summary.candidates += 1
            case .refused:   summary.refused += 1
            case .skipped:   summary.skipped += 1
            case .failed:    summary.failed += 1
            case .gone, .dataCandidate, .dataRemoved: break   // not outcomes of a copy
            }

            let isNews = state.isNews(label: label, path: path, outcome: result.outcome,
                                      reason: result.reason, mode: mode)
            if isNews || result.outcome == .removed {
                newsPaths.insert(path)
                summary.news += 1
                say(result.logLine(identity: identity, path: path))
                records.append(result.record)
                if !dryRun, [.removed, .candidate, .failed].contains(result.outcome) {
                    appendWebhookRemoval(label: label, displayName: identity.displayName, path: path,
                                         outcome: result.outcome, reason: result.reason?.explanation)
                }
            } else if showAll {
                say(result.logLine(identity: identity, path: path))
            }

            if result.outcome == .removed {
                if let bundleID = result.record.bundleID {
                    state.recordRemovedBundle(label: label, RemovalState.RemovedBundle(
                        bundleID: bundleID, names: bundleNames(path: path, bundleName: result.bundleName),
                        path: path, date: Date()))
                }
                state.labels[label]?[path] = nil
            } else {
                state.labels[label, default: [:]][path] = RemovalState.PathState(
                    fingerprint: result.fingerprint, verdict: result.verdict,
                    outcome: result.outcome, reason: result.reason, mode: mode)
            }
        }

        // One notification per person for this label, however many copies went.
        if mode == .remove && prefs.removalNotifyUser {
            let removed = evaluated.filter { $0.result.outcome == .removed }
            let removedIDs = Set(removed.compactMap { $0.result.record.bundleID })
            let remaining = found.filter { path in
                !removed.contains { $0.path == path } && FileManager.default.fileExists(atPath: path)
                    && bundleIdentifier(of: path).map(removedIDs.contains) == true
            }
            for notice in RemovalNotificationPlanner.plan(removed: removed.map(\.path), remaining: remaining) {
                notifyRemoved(identity: identity, notice: notice)
            }
        }

        // Dock tiles: removed copies (report mode: copies that would be removed, when news).
        let dockGone = evaluated.filter { entry in
            mode == .remove ? entry.result.outcome == .removed
                : entry.result.outcome == .candidate && (showAll || newsPaths.contains(entry.path))
        }
        for (path, result) in dockGone {
            dockRemoved.append(path)
            dockLabels[path] = label
            // The copy kept in /Applications with the same bundle ID, if any.
            if let bundleID = result.record.bundleID, let kept = evaluated.first(where: { entry in
                entry.path.hasPrefix("/Applications/") && entry.result.outcome == .refused
                    && entry.result.record.bundleID == bundleID
                    && FileManager.default.fileExists(atPath: entry.path)
            }) {
                dockReplacements[path] = kept.path
            }
        }

        // Paths seen last time that are gone now.
        for (path, previous) in state.labels[label] ?? [:] where !seen.contains(path) {
            state.labels[label]?[path] = nil
            if previous.outcome == .refused && previous.reason == .outsideScope { continue }
            say("👋 \(label): \(path) is no longer present")
            records.append(RemovalRecord(date: Date(), label: label, name: identity.displayName,
                                         path: path, outcome: .gone, reason: nil, mode: mode))
        }
        if state.labels[label]?.isEmpty == true { state.labels[label] = nil }

        // 3. The data of removed copies, once no copy of the app is left.
        if appDataTier != .none {
            if state.removedBundles[label] == nil {
                let seeded = history.filter { $0.label == label && $0.outcome == .removed && $0.bundleID != nil }
                for record in seeded {
                    state.recordRemovedBundle(label: label, RemovalState.RemovedBundle(
                        bundleID: record.bundleID ?? "", names: bundleNames(path: record.path, bundleName: nil),
                        path: record.path, date: record.date))
                }
            }
            // Report mode: copies that would be removed count as removed, though still on disk.
            let candidates = evaluated.filter { $0.result.outcome == .candidate }
            var bundles = state.removedBundles[label] ?? []
            for (path, result) in candidates {
                guard let bundleID = result.record.bundleID else { continue }
                bundles.append(RemovalState.RemovedBundle(
                    bundleID: bundleID, names: bundleNames(path: path, bundleName: result.bundleName),
                    path: path, date: Date()))
            }
            // Copies still on the Mac (refused, skipped, excluded…) keep their app's data.
            let remaining: [(path: String, bundleID: String)] = found
                .filter { path in FileManager.default.fileExists(atPath: path) && !candidates.contains { $0.path == path } }
                .compactMap { path in bundleIdentifier(of: path).map { (path, $0) } }
            let remainingIDs = Set(remaining.map(\.bundleID))
            let held = Set(bundles.map(\.bundleID)).intersection(remainingIDs)
            let keptBy = remaining.filter { held.contains($0.bundleID) }.map(\.path).sorted()
            if keptBy.isEmpty {
                state.appDataHeld[label] = nil
            } else if showAll || state.appDataHeld[label] != keptBy {
                say("ℹ️ \(label): keeping \(identity.displayName) app data — a copy that isn't removed is still on this Mac: \(keptBy.joined(separator: ", "))")
                state.appDataHeld[label] = keptBy
            }
            removeAppData(label: label, identity: identity, bundles: bundles.filter { !remainingIDs.contains($0.bundleID) },
                          tier: appDataTier, mode: mode, homes: homes, inventory: installedApps,
                          excludedApps: candidates.map(\.path), showAll: showAll,
                          state: &state, records: &records, summary: &summary, say: say)
        }
    }

    for user in DockCleaner.clean(homes: homes, removed: dockRemoved, replacements: dockReplacements,
                                  apply: mode == .remove) {
        for change in user.changes {
            let label = dockLabels[change.path] ?? "removal"
            let verb: String
            switch change {
            case .replaced(let path, let target):
                verb = "\(mode == .remove ? "replaced" : "would replace") \(path) with \(target)"
            case .removed(let path):
                verb = "\(mode == .remove ? "removed" : "would remove") \(path)"
            }
            say("🧭 \(label): Dock of \(user.owner): \(verb)")
        }
        if let error = user.error {
            say("⚠️ Removal: couldn't update the Dock of \(user.owner): \(error)")
        }
    }

    if !dryRun {
        do {
            try RemovalHistory.append(records)
        } catch {
            Logger.log("⚠️ Removal: failed to save history: \(error)")
        }
        if state != originalState { saveRemovalState(state) }
    }

    if summary.news > 0 || showAll {
        let data = appDataTier == .none ? "" : ", \(summary.appData) app data item(s) \(mode == .remove ? "deleted" : "would be deleted")"
        say("🗑️ Removal pass complete — \(summary.removed) removed, \(summary.candidates) would be removed, \(summary.skipped) skipped, \(summary.failed) failed, \(summary.refused) refused\(data)")
    } else {
        Logger.verbose("🗑️ Removal pass: nothing new (\(summary.candidates) candidate(s), \(summary.refused) refused, \(summary.skipped) skipped)")
    }
    return summary
}

// MARK: - Saving

// The shared writers throw rather than log: Logger is main-actor isolated in the app targets
// that also compile Shared/AppRemoval.swift.

private func saveRemovalState(_ state: RemovalState) {
    do {
        try state.save()
    } catch {
        Logger.log("⚠️ Removal: failed to save state: \(error)")
    }
}

private func saveRemovalIdentity(_ identity: RemovalIdentity) {
    do {
        try identity.save()
    } catch {
        Logger.log("⚠️ Removal: failed to save identity for \(identity.label): \(error)")
    }
}

// MARK: - App data

/// Deletes (or reports) the data of a label's removed bundles. Logs and records only what
/// changed: report-mode findings once until they change, failures once until they change.
private func removeAppData(label: String, identity: RemovalIdentity, bundles: [RemovalState.RemovedBundle],
                           tier: RemovalAppDataTier, mode: RemovalMode, homes: [String],
                           inventory: InstalledAppsInventory, excludedApps: [String], showAll: Bool,
                           state: inout RemovalState, records: inout [RemovalRecord],
                           summary: inout RemovalPassSummary, say: (String) -> Void) {
    // One scan per bundle ID: several removed copies share their data.
    var byID: [String: (bundle: RemovalState.RemovedBundle, items: [AppDataItem])] = [:]
    for bundle in bundles {
        let items = AppDataScanner.scan(bundle: bundle, tier: tier, homes: homes,
                                        inventory: inventory, excludedApps: excludedApps)
        var entry = byID[bundle.bundleID] ?? (bundle, [])
        entry.items += items.filter { item in !entry.items.contains { $0.path == item.path } }
        byID[bundle.bundleID] = entry
    }
    let found = byID.values.filter { !$0.items.isEmpty }.sorted { $0.bundle.bundleID < $1.bundle.bundleID }
    guard !found.isEmpty else {
        state.appDataReported[label] = nil
        return
    }

    let allPaths = found.flatMap { $0.items.map(\.path) }.sorted()
    let isNews = state.appDataReported[label] != allPaths
    var notDeleted: [String] = []

    for (bundle, items) in found {
        let what = "\(identity.displayName) (\(bundle.bundleID))"
        func record(_ outcome: RemovalOutcome, _ lines: [String]) {
            records.append(RemovalRecord(date: Date(), label: label, name: identity.displayName,
                                         path: bundle.path, outcome: outcome, reason: nil, mode: mode,
                                         bundleID: bundle.bundleID, appData: lines))
        }

        if mode == .report {
            summary.appData += items.count
            guard isNews || showAll else { continue }
            let lines = AppDataEraser.describe(items)
            say("🔎 \(label): would delete \(items.count) item(s) of \(what) app data [report mode]")
            for line in lines { say("    \(line)") }
            if isNews {
                summary.news += 1
                record(.dataCandidate, lines)
            }
            continue
        }

        let results = AppDataEraser.erase(items)
        let deleted = results.filter(\.deleted)
        let failed = results.filter { !$0.deleted }
        summary.appData += deleted.count
        // Failures are retried every pass; logged again only when they change.
        let failuresAreNews = isNews || !deleted.isEmpty || showAll
        if !deleted.isEmpty || failuresAreNews {
            say("🧹 \(label): deleted \(deleted.count) of \(items.count) item(s) of \(what) app data")
            for result in results where result.deleted || failuresAreNews { say("    \(result.line)") }
            summary.news += 1
            record(.dataRemoved, results.filter { $0.deleted || failuresAreNews }.map(\.line))
        }
        notDeleted += failed.map(\.path)
        if !failed.isEmpty {
            Logger.verbose("⚠️ \(label): \(failed.count) item(s) of \(what) app data couldn't be deleted — will retry")
        }
    }

    // What's left: everything in report mode, the failures in remove mode.
    let leftover = mode == .report ? allPaths : notDeleted.sorted()
    state.appDataReported[label] = leftover.isEmpty ? nil : leftover
}

/// Names a removed bundle's data folders may use: its file name and CFBundleName.
private func bundleNames(path: String, bundleName: String?) -> [String] {
    let fileName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    return Array(Set([fileName, bundleName].compactMap { $0 }.filter { !$0.isEmpty })).sorted()
}

// MARK: - Label identity

/// The label's identity: cached when it was read from the current labels version, else
/// read again by running the label script — at most every `identityRetryInterval` when
/// that keeps failing. Falls back to the label's last Discovered/Scanned plist, then to
/// an older cached identity.
private func resolveRemovalIdentity(label: String, labelsVersion: String,
                                    state: inout RemovalState,
                                    say: (String) -> Void) -> RemovalIdentity? {
    let cached = RemovalIdentity.load(label: label)
    if let cached, cached.labelsVersion == labelsVersion { return cached }

    let attempt = state.identityAttempts[label]
    let mayRun = attempt == nil
        || attempt?.labelsVersion != labelsVersion
        || Date().timeIntervalSince(attempt?.date ?? .distantPast) >= RemovalState.identityRetryInterval

    if mayRun {
        state.identityAttempts[label] = RemovalState.IdentityAttempt(labelsVersion: labelsVersion, date: Date())
        if let labelFileURL = resolveLabel(name: label),
           let problem = LabelValidation.problem(label: label, fileURL: labelFileURL) {
            say("🚫 \(label): the label file is invalid (\(problem)) — not running it for removal")
        } else if let labelFileURL = resolveLabel(name: label),
           let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path {
            let result = ZshScriptRunner.runScriptResult(at: scriptPath, arguments: [labelFileURL.path])
            if let output = result.output.flatMap({ $0.isEmpty ? nil : parseScriptOutput($0) }),
               let identity = RemovalIdentity(label: label, output: output, labelsVersion: labelsVersion) {
                saveRemovalIdentity(identity)
                state.identityAttempts[label] = nil
                say("🗑️ \(label): identity read — \(identity.bundleName), Team ID \(identity.expectedTeamID.isEmpty ? "(none)" : identity.expectedTeamID), type \(identity.type)")
                return identity
            }
            say("⚠️ \(label): label script produced no usable output for removal")
        } else {
            say("⚠️ \(label): no label file found for removal")
        }
    }

    // Patch-phase plists from before the label was added to RemovalLabels.
    for folder in [AppConstants.patcherDiscoveredFolderURL, AppConstants.patcherScannedFolderURL] {
        let url = folder.appendingPathComponent("\(label).plist")
        if let data = try? Data(contentsOf: url),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           // An empty version means "retry the script later" while still usable now.
           let identity = RemovalIdentity(label: label, output: plist, labelsVersion: "") {
            saveRemovalIdentity(identity)
            return identity
        }
    }
    return cached
}

// MARK: - Finding copies

/// Real (non-symlink) home folders under /Users, excluding Shared.
private func userHomeFolders() -> [String] {
    let fm = FileManager.default
    let names = (try? fm.contentsOfDirectory(atPath: "/Users")) ?? []
    return names.filter { !$0.hasPrefix(".") && $0 != "Shared" }
        .map { "/Users/\($0)" }
        .filter { var isDir: ObjCBool = false
                  return fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue }
        .sorted()
}

/// Every copy of `bundleName` worth evaluating: the standard locations, each user's
/// Applications, Desktop and Downloads folders, and whatever Spotlight finds. Paths are
/// evaluated against the removal policy later; this only gathers them.
private func findAppCopies(bundleName: String, homes: [String]) -> [String] {
    var paths = ["/Applications/\(bundleName)", "/Applications/Utilities/\(bundleName)"]
    for home in homes {
        for folder in ["Applications", "Desktop", "Downloads"] {
            paths.append("\(home)/\(folder)/\(bundleName)")
        }
    }
    paths += runMdfind(appWithExtension: bundleName, ignoreExternalVolumes: true)

    let fm = FileManager.default
    var seen = Set<String>()
    return paths.compactMap { path -> String? in
        let standard = (path as NSString).standardizingPath
        guard seen.insert(standard).inserted else { return nil }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standard, isDirectory: &isDir), isDir.boolValue else { return nil }
        return standard
    }
}

// MARK: - Evaluating one copy

private struct CopyResult {
    var outcome: RemovalOutcome
    var reason: RemovalReason?
    /// Signature/contents verdict cached for this fingerprint (nil = passed).
    var verdict: RemovalReason?
    /// The bundle's fingerprint once its signature and contents were checked; empty when
    /// they weren't (e.g. the path policy rejected it first), so nothing is cached as passed.
    var fingerprint: String
    var homeOwner: String?
    var quitProcesses: [String] = []
    var record: RemovalRecord
    /// CFBundleName, a name the app's data folders may use.
    var bundleName: String?
    /// What the embedded components meant for this copy, when it ships any.
    var components: EmbeddedComponentPolicy.Decision = .none
    /// For `.cleanup`: the steps planned (report mode) or taken (remove mode).
    var cleanupPlan: ComponentCleanupPlan?
    /// Why a cleanup was refused (`componentNotVerified`) or failed (`componentUnloadFailed`).
    var cleanupProblem: String?
    /// Helper files that couldn't be deleted after the app was. Logged, not retried.
    var cleanupLeftovers: [String] = []

    /// Recorded in history: see `RemovalRecord.components`.
    var componentDescriptions: [String]? {
        switch components {
        case .none: return nil
        case .dormant(let all): return all.map(\.description)
        case .siblingSurvives(let active), .cleanup(let active), .refused(let active),
             .keptElsewhere(let active, _):
            return active.map(\.description)
        }
    }

    /// Recorded in history: see `RemovalRecord.cleanup`.
    var cleanupDescriptions: [String]? {
        guard let cleanupPlan, !cleanupPlan.isEmpty else { return nil }
        let done = outcome == .removed
        var lines = cleanupPlan.bootouts.map { "\(done ? "unloaded" : "would unload") \($0)" }
        lines += cleanupPlan.deletions.map { path in
            cleanupLeftovers.contains(path) ? "couldn't delete \(path)"
                                            : "\(done ? "deleted" : "would delete") \(path)"
        }
        lines += cleanupPlan.sharedHelpers.map { "left shared \($0)" }
        return lines
    }

    /// Appended to a removed or candidate line, so the log says why components didn't stop it.
    private var componentNote: String {
        switch components {
        case .none, .refused, .keptElsewhere: return ""
        case .dormant(let all):
            return " — embedded \(all.map(\.description).joined(separator: ", ")) not active"
        case .siblingSurvives(let active):
            return " — kept /Applications copy still uses \(active.map(\.description).joined(separator: ", "))"
        case .cleanup:
            guard let lines = cleanupDescriptions else { return "" }
            return " — \(lines.joined(separator: "; "))"
        }
    }

    func logLine(identity: RemovalIdentity, path: String) -> String {
        let label = identity.label
        let what = "\(identity.displayName) at \(path)"
        let version = record.version.map { " v\($0)" } ?? ""
        switch outcome {
        case .removed:
            let quit = quitProcesses.isEmpty ? "" : " (quit \(quitProcesses.joined(separator: ", ")))"
            return "✅ \(label): removed \(what)\(version)\(quit)\(componentNote)"
        case .candidate:
            let quit = quitProcesses.isEmpty ? "" : " — would quit \(quitProcesses.joined(separator: ", "))"
            return "🔎 \(label): would remove \(what)\(version)\(quit)\(componentNote) [report mode]"
        case .refused:
            let base = "⛔ \(label): not removing \(what)\(version) — \(reason?.explanation ?? "refused")"
            switch (reason, components) {
            case (.embeddedComponents?, .refused(let active)):
                return "\(base): \(active.map(\.description).joined(separator: ", "))"
            case (.keptCopyUsesComponents?, .keptElsewhere(let active, let kept)):
                return "\(base): \(active.map(\.description).joined(separator: ", ")) (kept copy: \(kept))"
            case (.componentNotVerified?, _):
                return "\(base): \(cleanupProblem ?? "")"
            default:
                return base
            }
        case .skipped:
            return "⏸️ \(label): not removing \(what) yet — \(reason?.explanation ?? "skipped")"
        case .failed:
            let detail = cleanupProblem.map { ": \($0)" } ?? ""
            return "❌ \(label): failed to remove \(what) — \(reason?.explanation ?? "failed")\(detail)"
        case .gone:
            return "👋 \(label): \(path) is no longer present"
        case .dataCandidate, .dataRemoved:
            return "🧹 \(label): app data of \(what)"   // logged by removeAppData, not here
        }
    }
}

private func evaluateCopy(path: String, identity: RemovalIdentity, mode: RemovalMode,
                          scope: RemovalScope, runningAction: RemovalRunningAppAction,
                          excludedHomeFolders: [String],
                          probe: ComponentActivityProbe, hasSurvivor: (String?) -> Bool,
                          keptCopy: (String, String?) -> String?,
                          previous: RemovalState.PathState?, state: inout RemovalState,
                          say: (String) -> Void) -> CopyResult {
    // Read safely: this runs before the path policy, on copies Spotlight may have found in
    // cloud storage (see SafePlist).
    let info = SafePlist.info(ofBundle: path)
    let version = (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String)
    let bundleID = info?["CFBundleIdentifier"] as? String
    let fingerprint = bundleFingerprint(path: path, version: version)

    var result = CopyResult(
        outcome: .refused, reason: nil, verdict: nil, fingerprint: "", homeOwner: nil,
        record: RemovalRecord(date: Date(), label: identity.label, name: identity.displayName,
                              path: path, outcome: .refused, reason: nil, mode: mode,
                              bundleID: bundleID, version: version))
    result.bundleName = info?["CFBundleName"] as? String

    func finish(_ outcome: RemovalOutcome, _ reason: RemovalReason?) -> CopyResult {
        result.outcome = outcome
        result.reason = reason
        result.record = RemovalRecord(date: Date(), label: identity.label, name: identity.displayName,
                                      path: path, outcome: outcome, reason: reason, mode: mode,
                                      bundleID: bundleID, version: version, teamID: result.record.teamID,
                                      homeOwner: result.homeOwner,
                                      quitProcesses: result.quitProcesses.isEmpty ? nil : result.quitProcesses,
                                      components: result.componentDescriptions,
                                      cleanup: result.cleanupDescriptions)
        return result
    }

    // 1. Where it is.
    if isSymlink(path) { return finish(.refused, .symlinked) }
    let resolved = realPath(path)
    switch RemovalPathPolicy.evaluate(path: path, resolvedPath: resolved,
                                      expectedBundleName: identity.bundleName, scope: scope,
                                      excludedHomeFolders: excludedHomeFolders) {
    case .rejected(let rejection): return finish(.refused, RemovalReason(rejection))
    case .allowed(let owner):      result.homeOwner = owner
    }

    // Desktop, Documents and Downloads are privacy-protected: without Full Disk Access
    // the bundle can't be read, which would otherwise look like an unsigned app.
    do {
        _ = try FileManager.default.contentsOfDirectory(atPath: "\(path)/Contents")
    } catch where isPermissionError(error) {
        return finish(.refused, .permissionDenied)
    } catch {}

    // 2. What it is — cached per fingerprint, since a signature check can take a while.
    // A cached embeddedComponents verdict is from before components were checked for
    // activity, which can change without the bundle changing: check again.
    if let previous, !previous.fingerprint.isEmpty, previous.fingerprint == fingerprint,
       previous.verdict != .embeddedComponents {
        result.verdict = previous.verdict
    } else {
        let check = verifyBundle(path: path, expectedTeamID: identity.expectedTeamID)
        result.verdict = check.reason
        result.record.teamID = check.teamID
    }
    result.fingerprint = fingerprint
    if let verdict = result.verdict { return finish(.refused, verdict) }

    // 3. What it ships that the system may run apart from it. Checked every pass and never
    // cached: a login item or helper can be turned on or off without the bundle changing.
    let isHomeCopy = result.homeOwner != nil
    result.components = EmbeddedComponentPolicy.decide(
        components: EmbeddedComponent.inventory(bundlePath: path),
        activity: probe.activity(of:),
        bundlePaths: Array(Set([path, resolved])),
        hasSurvivor: { isHomeCopy && hasSurvivor(bundleID) },
        keptCopy: { keptCopy(path, bundleID) })
    switch result.components {
    case .refused:
        return finish(.refused, .embeddedComponents)
    case .keptElsewhere:
        return finish(.refused, .keptCopyUsesComponents)
    case .cleanup(let active):
        switch probe.cleanupPlan(active: active, bundlePath: resolved, expectedTeamID: identity.expectedTeamID) {
        case .refused(let problem):
            result.cleanupProblem = problem
            return finish(.refused, .componentNotVerified)
        case .plan(let plan):
            result.cleanupPlan = plan
        }
    case .none, .dormant, .siblingSurvives:
        break
    }

    // 4. Who is running it. Processes inside Contents/Library are the helpers and login
    // items cleanup unloads: with RemovalRunningAppAction = wait only the app itself counts,
    // or a copy whose login item always runs would wait forever.
    let running = processesInBundle(resolvedBundlePath: resolved)
    result.quitProcesses = running.map(\.description)

    if mode == .report { return finish(.candidate, nil) }

    let background = resolved + "/Contents/Library/"
    if runningAction == .wait, running.contains(where: { !$0.executable.hasPrefix(background) }) {
        return finish(.skipped, .appRunning)
    }

    // 5. Unload its active components first, so launchd doesn't relaunch what gets quit.
    if let plan = result.cleanupPlan {
        let stillLoaded = plan.bootouts.filter { !bootout($0) }
        if !stillLoaded.isEmpty {
            result.cleanupProblem = "still loaded: \(stillLoaded.joined(separator: ", "))"
            return finish(.failed, .componentUnloadFailed)
        }
    }

    let remaining = processesInBundle(resolvedBundlePath: resolved)
    if !remaining.isEmpty {
        guard quit(remaining, bundlePath: resolved) else { return finish(.failed, .quitFailed) }
    }

    // 6. Remove it, then the blessed helper files it installed. Only once the app is gone:
    // if its removal fails, the helper reloads at the next boot and the app keeps working.
    if let failure = deleteBundle(path: path, state: &state, say: say) {
        return finish(.failed, failure)
    }
    for file in result.cleanupPlan?.deletions ?? [] {
        do {
            try FileManager.default.removeItem(atPath: file)
        } catch where (error as NSError).code == NSFileNoSuchFileError {
        } catch {
            // Not retried: by a later pass the app may be reinstalled and the helper its own again.
            say("⚠️ Removal: couldn't delete \(file): \(error.localizedDescription)")
            result.cleanupLeftovers.append(file)
        }
    }
    return finish(.removed, nil)
}

/// Changes when the bundle is replaced or updated: its version and its Info.plist's
/// modification date.
private func bundleFingerprint(path: String, version: String?) -> String {
    let modified = (try? FileManager.default.attributesOfItem(atPath: "\(path)/Contents/Info.plist"))?[.modificationDate] as? Date
    return "\(version ?? "?")|\(modified.map { String(Int($0.timeIntervalSince1970)) } ?? "?")"
}

/// The canonical path, as the kernel reports it for running processes (`proc_pidpath`).
/// Not URL.resolvingSymlinksInPath, which strips a leading /private and so would never
/// match a process running from /private/….
func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return (path as NSString).standardizingPath }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func isSymlink(_ path: String) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeSymbolicLink
}

// MARK: - Verifying a bundle

/// Checks that the bundle is the label's app: not an App Store install, and validly signed
/// by the expected Team ID. Returns nil `reason` when it passes. Embedded components are a
/// separate check (`EmbeddedComponentPolicy`), since whether they're active can change
/// without the bundle changing.
func verifyBundle(path: String, expectedTeamID: String) -> (reason: RemovalReason?, teamID: String?) {
    let fm = FileManager.default
    if fm.fileExists(atPath: "\(path)/Contents/_MASReceipt") { return (.appStore, nil) }

    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
          let staticCode else { return (.unsigned, nil) }

    var signingInfo: CFDictionary?
    let infoStatus = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                                   &signingInfo)
    let teamID = (signingInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    guard infoStatus == errSecSuccess, let teamID, !teamID.isEmpty else { return (.unsigned, nil) }
    guard teamID == expectedTeamID else { return (.teamIDMismatch, teamID) }

    // The signature must hold for the code itself. Resource validation is skipped: it's
    // slow for large apps, and only the identity matters for removal.
    let validity = SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSDoNotValidateResources), nil)
    guard validity == errSecSuccess else { return (.signatureInvalid, teamID) }
    return (nil, teamID)
}

// MARK: - Embedded components

/// Answers whether each embedded component is active outside its bundle, for one pass.
/// Run as root, so it sees the system domain and every logged-in GUI session.
///
/// A per-user agent or login item registered for someone who isn't logged in is not seen:
/// removing the app then leaves only a stale Login Items entry for them, nothing running.
final class ComponentActivityProbe {
    private let fm = FileManager.default
    private lazy var sessionUIDs: [uid_t] = guiSessionUIDs
    /// /Library/SystemExtensions/db.plist entries; nil when it can't be read.
    private lazy var systemExtensions: [[String: Any]]? = {
        guard let db = NSDictionary(contentsOfFile: "/Library/SystemExtensions/db.plist") as? [String: Any] else {
            Logger.verbose("⚠️ Removal: can't read the system extension database — treating embedded system extensions as active")
            return nil
        }
        return db["extensions"] as? [[String: Any]] ?? []
    }()

    func activity(of component: EmbeddedComponent) -> ComponentActivity {
        switch component.kind {
        case .systemExtension:
            guard let entries = systemExtensions else { return .activatedSystemExtension(origins: []) }
            let active = entries.filter { entry in
                guard entry["identifier"] as? String == component.identifier else { return false }
                // Anything not on its way out counts: activated (enabled or not), waiting
                // for the user's approval, or being validated.
                let state = (entry["state"] as? String ?? "").lowercased()
                return !(state.hasPrefix("terminated") || state.contains("uninstall"))
            }
            if active.isEmpty { return .dormant }
            return .activatedSystemExtension(origins: active.compactMap { $0["originPath"] as? String })

        case .privilegedHelper:
            let installed = fm.fileExists(atPath: "/Library/PrivilegedHelperTools/\(component.identifier)")
                || fm.fileExists(atPath: "/Library/LaunchDaemons/\(component.identifier).plist")
            return installed ? .active : .dormant

        case .launchDaemon:
            return isLoaded("system/\(component.identifier)") ? .active : .dormant

        case .launchAgent, .loginItem:
            let loaded = sessionUIDs.contains { isLoaded("gui/\($0)/\(component.identifier)") }
            return loaded ? .active : .dormant

        case .unrecognized:
            return .active
        }
    }

    // MARK: Cleanup

    /// The cleanup for a last copy whose active components are all cleanable.
    func cleanupPlan(active: [EmbeddedComponent], bundlePath: String,
                     expectedTeamID: String) -> ComponentCleanupPlanner.Result {
        ComponentCleanupPlanner.plan(
            active: active, expectedTeamID: expectedTeamID,
            loadedServices: loadedServices(of:),
            helperInstall: helperInstall(label:),
            otherAppsShipping: { label in
                // Scanned once per pass, so skip apps this pass has removed since.
                (self.helperShippers[label] ?? [])
                    .filter { realPath($0) != bundlePath && self.fm.fileExists(atPath: $0) }
                    .map { ($0 as NSString).lastPathComponent }
                    .sorted()
            })
    }

    /// The launchctl targets where a component is loaded now.
    func loadedServices(of component: EmbeddedComponent) -> [String] {
        switch component.kind {
        case .privilegedHelper, .launchDaemon:
            let service = "system/\(component.identifier)"
            return isLoaded(service) ? [service] : []
        case .launchAgent, .loginItem:
            return sessionUIDs.map { "gui/\($0)/\(component.identifier)" }.filter(isLoaded)
        case .systemExtension, .unrecognized:
            return []
        }
    }

    private func helperInstall(label: String) -> PrivilegedHelperInstall {
        let plistPath = PrivilegedHelperInstall.plistPath(label)
        let toolPath = PrivilegedHelperInstall.toolPath(label)
        let plist = NSDictionary(contentsOfFile: plistPath) as? [String: Any]
        let program = (plist?["Program"] as? String) ?? (plist?["ProgramArguments"] as? [String])?.first
        let toolExists = fm.fileExists(atPath: toolPath)
        var toolTeamID: String?
        if toolExists {
            var staticCode: SecStaticCode?
            var info: CFDictionary?
            if SecStaticCodeCreateWithPath(URL(fileURLWithPath: toolPath) as CFURL, [], &staticCode) == errSecSuccess,
               let staticCode,
               SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess,
               SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess {
                toolTeamID = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
            }
        }
        return PrivilegedHelperInstall(plistExists: fm.fileExists(atPath: plistPath), plistProgram: program,
                                       toolExists: toolExists, toolTeamID: toolTeamID)
    }

    /// Blessed-helper label → the installed apps that ship it, from /Applications,
    /// /Applications/Utilities and each home folder's Applications folder.
    private lazy var helperShippers: [String: [String]] = {
        var folders = ["/Applications", "/Applications/Utilities"]
        let users = (try? fm.contentsOfDirectory(atPath: "/Users")) ?? []
        folders += users.filter { !$0.hasPrefix(".") && $0 != "Shared" }.map { "/Users/\($0)/Applications" }

        var shippers: [String: [String]] = [:]
        for folder in folders {
            for name in ((try? fm.contentsOfDirectory(atPath: folder)) ?? []) where name.hasSuffix(".app") {
                let app = "\(folder)/\(name)"
                for component in EmbeddedComponent.inventory(bundlePath: app) where component.kind == .privilegedHelper {
                    shippers[component.identifier, default: []].append(app)
                }
            }
        }
        return shippers
    }()

    fileprivate func isLoaded(_ service: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", service]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            // Can't tell: the conservative answer keeps the app.
            Logger.log("⚠️ Removal: launchctl print \(service) failed to launch: \(error)")
            return true
        }
    }
}

/// Boots out a launchd service. True once it's no longer loaded, however that came about
/// (it may have exited on its own between the plan and now).
private func bootout(_ service: String) -> Bool {
    let result = SelfUpdate.runLaunchctl(["bootout", service])
    let probe = ComponentActivityProbe()
    for _ in 0..<10 {
        if !probe.isLoaded(service) { return true }
        Thread.sleep(forTimeInterval: 0.3)
    }
    Logger.log("⚠️ Removal: launchctl bootout \(service) exited \(result.status): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
    return false
}

private func bundleIdentifier(of path: String) -> String? {
    SafePlist.info(ofBundle: path)?["CFBundleIdentifier"] as? String
}

private func isHomePath(_ path: String) -> Bool {
    path.hasPrefix("/Users/")
}

/// Whether an /Applications copy, already evaluated this pass, is being kept and is the
/// label's real app — so a home copy of the same app may go without its active components.
/// Kept means refused for a reason that says nothing against its identity: out of scope
/// (RemovalScope = homeFolder) or its own components block it. A copy that will be
/// removed now or later (candidate, removed, skipped, failed) doesn't count.
private func isSurvivor(path: String, result: CopyResult, expectedTeamID: String) -> Bool {
    guard path.hasPrefix("/Applications/"), result.outcome == .refused else { return false }
    switch result.reason {
    case .embeddedComponents, .keptCopyUsesComponents, .componentNotVerified:
        return true   // signature already verified before components were checked
    case .outsideScope:
        // Rejected on location before its signature was checked.
        return verifyBundle(path: path, expectedTeamID: expectedTeamID).reason == nil
    default:
        return false
    }
}

// MARK: - Running processes

struct BundleProcess {
    let pid: pid_t
    let uid: uid_t?
    let executable: String

    var description: String {
        let name = (executable as NSString).lastPathComponent
        guard let uid, let pw = getpwuid(uid) else { return name }
        return "\(name) (\(String(cString: pw.pointee.pw_name)))"
    }
}

/// Every process whose executable lives inside the bundle, in any user's session —
/// matched by path, so a same-named process from another copy is never touched.
func processesInBundle(resolvedBundlePath: String) -> [BundleProcess] {
    let prefix = resolvedBundlePath.hasSuffix("/") ? resolvedBundlePath : resolvedBundlePath + "/"
    let estimate = proc_listallpids(nil, 0)
    guard estimate > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard count > 0 else { return [] }

    var found: [BundleProcess] = []
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    for pid in pids.prefix(Int(count)) where pid > 0 {
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { continue }
        let executable = String(cString: buffer)
        if executable.hasPrefix(prefix) {
            found.append(BundleProcess(pid: pid, uid: ownerUID(of: pid), executable: executable))
        }
    }
    return found
}

/// SIGTERM, up to 5 s to exit, then SIGKILL. True when nothing from the bundle is left running.
private func quit(_ processes: [BundleProcess], bundlePath: String) -> Bool {
    for p in processes { kill(p.pid, SIGTERM) }
    for _ in 0..<10 {
        if processesInBundle(resolvedBundlePath: bundlePath).isEmpty { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    let survivors = processesInBundle(resolvedBundlePath: bundlePath)
    for p in survivors {
        Logger.log("⚠️ Removal: \(p.description) did not quit — force-killing")
        kill(p.pid, SIGKILL)
    }
    for _ in 0..<6 {
        if processesInBundle(resolvedBundlePath: bundlePath).isEmpty { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return false
}

// MARK: - Deleting

/// Renames the bundle aside in its own folder (an atomic step that either fully works or
/// changes nothing), then deletes the renamed copy. A delete that doesn't finish is
/// retried on later passes. Returns the failure reason, or nil when the app is gone.
private func deleteBundle(path: String, state: inout RemovalState, say: (String) -> Void) -> RemovalReason? {
    let fm = FileManager.default
    let folder = (path as NSString).deletingLastPathComponent
    let name = (path as NSString).lastPathComponent
    let aside = "\(folder)/.\(name).patcher-removing-\(UUID().uuidString.prefix(8))"

    do {
        try fm.moveItem(atPath: path, toPath: aside)
    } catch {
        let reason: RemovalReason = isPermissionError(error) ? .permissionDenied : .deleteFailed
        Logger.log("❌ Removal: couldn't move \(path) aside: \(error.localizedDescription)")
        return reason
    }

    do {
        try fm.removeItem(atPath: aside)
    } catch {
        // The app no longer exists under its name; finish deleting it later.
        say("⚠️ Removal: \(path) was moved aside to \(aside) but not fully deleted (\(error.localizedDescription)) — will retry")
        state.pendingDeletes.append(aside)
    }
    unregisterFromLaunchServices(path)
    return nil
}

private func retryPendingDeletes(_ state: inout RemovalState, say: (String) -> Void) {
    guard !state.pendingDeletes.isEmpty else { return }
    state.pendingDeletes = state.pendingDeletes.filter { aside in
        guard FileManager.default.fileExists(atPath: aside) else { return false }
        do {
            try FileManager.default.removeItem(atPath: aside)
            say("🗑️ Removal: finished deleting \(aside)")
            return false
        } catch {
            Logger.verbose("⚠️ Removal: still can't delete \(aside): \(error.localizedDescription)")
            return true
        }
    }
}

private func isPermissionError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain,
       [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(ns.code) { return true }
    for candidate in [ns, ns.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap({ $0 })
    where candidate.domain == NSPOSIXErrorDomain {
        if candidate.code == Int(EPERM) || candidate.code == Int(EACCES) { return true }
    }
    return false
}

/// Drops the removed app from Launch Services so Open With menus and file associations
/// don't point at it. Best effort.
private func unregisterFromLaunchServices(_ path: String) {
    let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    guard FileManager.default.isExecutableFile(atPath: lsregister) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: lsregister)
    p.arguments = ["-u", path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
}

// MARK: - Notifying the user

/// Tells the home folder's owner (or every logged-in user, for /Applications) the app was
/// removed — or, when they still have a copy outside /Applications, that an extra copy was.
private func notifyRemoved(identity: RemovalIdentity, notice: RemovalNotificationPlanner.Notice) {
    let uid: uid_t? = notice.owner.flatMap { getpwnam($0)?.pointee.pw_uid }
    let app = identity.displayName
    let title: DialogText, body: DialogText
    switch notice.message {
    case .removed:
        (title, body) = (.appRemovedTitle(app: app), .appWasRemoved(app: app))
    case .extraCopy:
        (title, body) = (.appCopyRemovedTitle(app: app), .appCopyWasRemoved(app: app))
    }
    UserNotificationQueue.enqueue(PatcherNotificationEvent(
        kind:     .appRemoved,
        title:    title,
        body:     body,
        threadID: "removal",
        iconPath: resolveLabelIcon(label: identity.label),
        label:    identity.label
    ).targeted(to: uid))
}
