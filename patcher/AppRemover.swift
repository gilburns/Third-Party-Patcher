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
            .union(state.identityAttempts.keys) where !listed.contains(label) {
            state.labels[label] = nil
            state.labelRefusals[label] = nil
            state.identityAttempts[label] = nil
            try? FileManager.default.removeItem(at: RemovalIdentity.url(for: label))
            Logger.verbose("🗑️ Removal: \(label) is no longer in RemovalLabels — state cleared")
        }
    }

    guard !labels.isEmpty else {
        if showAll && conflicts.isEmpty { Logger.log("ℹ️ Removal: RemovalLabels is empty — nothing to do.") }
        if !dryRun && state != originalState { state.save() }
        return summary
    }

    let labelsVersion = loadEffectiveLabelsVersion()
    let homes = userHomeFolders()
    let excludedHomeFolders = prefs.removalExcludedHomeFolders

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

        let found = findAppCopies(bundleName: identity.bundleName, homes: homes)
        var seen = Set<String>()

        for path in found {
            seen.insert(path)
            let result = evaluateCopy(path: path, identity: identity, mode: mode, scope: scope,
                                      runningAction: prefs.removalRunningAppAction,
                                      excludedHomeFolders: excludedHomeFolders,
                                      previous: state.labels[label]?[path], state: &state, say: say)

            switch result.outcome {
            case .removed:   summary.removed += 1
            case .candidate: summary.candidates += 1
            case .refused:   summary.refused += 1
            case .skipped:   summary.skipped += 1
            case .failed:    summary.failed += 1
            case .gone:      break
            }

            let isNews = state.isNews(label: label, path: path, outcome: result.outcome,
                                      reason: result.reason, mode: mode)
            if isNews || result.outcome == .removed {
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
                state.labels[label]?[path] = nil
                if mode == .remove && prefs.removalNotifyUser {
                    notifyRemoved(identity: identity, homeOwner: result.homeOwner)
                }
            } else {
                state.labels[label, default: [:]][path] = RemovalState.PathState(
                    fingerprint: result.fingerprint, verdict: result.verdict,
                    outcome: result.outcome, reason: result.reason, mode: mode)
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
    }

    if !dryRun {
        RemovalHistory.append(records)
        if state != originalState { state.save() }
    }

    if summary.news > 0 || showAll {
        say("🗑️ Removal pass complete — \(summary.removed) removed, \(summary.candidates) would be removed, \(summary.skipped) skipped, \(summary.failed) failed, \(summary.refused) refused")
    } else {
        Logger.verbose("🗑️ Removal pass: nothing new (\(summary.candidates) candidate(s), \(summary.refused) refused, \(summary.skipped) skipped)")
    }
    return summary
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
           let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path {
            let result = ZshScriptRunner.runScriptResult(at: scriptPath, arguments: [labelFileURL.path])
            if let output = result.output.flatMap({ $0.isEmpty ? nil : parseScriptOutput($0) }),
               let identity = RemovalIdentity(label: label, output: output, labelsVersion: labelsVersion) {
                identity.save()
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
            identity.save()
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

    func logLine(identity: RemovalIdentity, path: String) -> String {
        let label = identity.label
        let what = "\(identity.displayName) at \(path)"
        let version = record.version.map { " v\($0)" } ?? ""
        switch outcome {
        case .removed:
            let quit = quitProcesses.isEmpty ? "" : " (quit \(quitProcesses.joined(separator: ", ")))"
            return "✅ \(label): removed \(what)\(version)\(quit)"
        case .candidate:
            let quit = quitProcesses.isEmpty ? "" : " — would quit \(quitProcesses.joined(separator: ", "))"
            return "🔎 \(label): would remove \(what)\(version)\(quit) [report mode]"
        case .refused:
            return "⛔ \(label): not removing \(what)\(version) — \(reason?.explanation ?? "refused")"
        case .skipped:
            return "⏸️ \(label): not removing \(what) yet — \(reason?.explanation ?? "skipped")"
        case .failed:
            return "❌ \(label): failed to remove \(what) — \(reason?.explanation ?? "failed")"
        case .gone:
            return "👋 \(label): \(path) is no longer present"
        }
    }
}

private func evaluateCopy(path: String, identity: RemovalIdentity, mode: RemovalMode,
                          scope: RemovalScope, runningAction: RemovalRunningAppAction,
                          excludedHomeFolders: [String],
                          previous: RemovalState.PathState?, state: inout RemovalState,
                          say: (String) -> Void) -> CopyResult {
    let info = NSDictionary(contentsOfFile: "\(path)/Contents/Info.plist") as? [String: Any]
    let version = (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String)
    let bundleID = info?["CFBundleIdentifier"] as? String
    let fingerprint = bundleFingerprint(path: path, version: version)

    var result = CopyResult(
        outcome: .refused, reason: nil, verdict: nil, fingerprint: "", homeOwner: nil,
        record: RemovalRecord(date: Date(), label: identity.label, name: identity.displayName,
                              path: path, outcome: .refused, reason: nil, mode: mode,
                              bundleID: bundleID, version: version))

    func finish(_ outcome: RemovalOutcome, _ reason: RemovalReason?) -> CopyResult {
        result.outcome = outcome
        result.reason = reason
        result.record = RemovalRecord(date: Date(), label: identity.label, name: identity.displayName,
                                      path: path, outcome: outcome, reason: reason, mode: mode,
                                      bundleID: bundleID, version: version, teamID: result.record.teamID,
                                      homeOwner: result.homeOwner,
                                      quitProcesses: result.quitProcesses.isEmpty ? nil : result.quitProcesses)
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
    if let previous, !previous.fingerprint.isEmpty, previous.fingerprint == fingerprint {
        result.verdict = previous.verdict
    } else {
        let check = verifyBundle(path: path, expectedTeamID: identity.expectedTeamID)
        result.verdict = check.reason
        result.record.teamID = check.teamID
    }
    result.fingerprint = fingerprint
    if let verdict = result.verdict { return finish(.refused, verdict) }

    // 3. Who is running it.
    let running = processesInBundle(resolvedBundlePath: resolved)
    result.quitProcesses = running.map(\.description)

    if mode == .report { return finish(.candidate, nil) }

    if !running.isEmpty {
        if runningAction == .wait { return finish(.skipped, .appRunning) }
        guard quit(running, bundlePath: resolved) else { return finish(.failed, .quitFailed) }
    }

    // 4. Remove it.
    if let failure = deleteBundle(path: path, state: &state, say: say) {
        return finish(.failed, failure)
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

/// Checks that the bundle is the label's app and safe to remove on its own: not an App
/// Store install, validly signed by the expected Team ID, and without embedded helpers or
/// extensions that removing the bundle alone would leave registered with the system.
/// Returns nil `reason` when it passes.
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

    for folder in ["SystemExtensions", "LaunchServices", "LoginItems", "LaunchDaemons", "LaunchAgents"] {
        let url = "\(path)/Contents/Library/\(folder)"
        if let items = try? fm.contentsOfDirectory(atPath: url), items.contains(where: { !$0.hasPrefix(".") }) {
            return (.embeddedComponents, teamID)
        }
    }
    return (nil, teamID)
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

/// Tells the home folder's owner (or every logged-in user, for /Applications) the app was removed.
private func notifyRemoved(identity: RemovalIdentity, homeOwner: String?) {
    let uid: uid_t? = homeOwner.flatMap { getpwnam($0)?.pointee.pw_uid }
    UserNotificationQueue.enqueue(PatcherNotificationEvent(
        kind:     .appRemoved,
        title:    .appRemovedTitle(app: identity.displayName),
        body:     .appWasRemoved(app: identity.displayName),
        threadID: "removal",
        iconPath: resolveLabelIcon(label: identity.label),
        label:    identity.label
    ).targeted(to: uid))
}
