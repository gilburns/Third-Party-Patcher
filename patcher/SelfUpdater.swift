//
//  SelfUpdater.swift
//  patcher
//
//  The patcher side of the self-update handoff (see Shared/SelfUpdate.swift):
//    - runSelfUpdate:      find, download, verify and hand off a newer pkg
//    - runSelfUpdateApply: the helper that installs it from its own launchd job
//

import Foundation
import Security

// MARK: - Handoff

/// Checks for a newer Third Party Patcher, verifies it, and hands the install to a
/// separate launchd job. With `localPkg`, skips the label and download and hands off
/// that package instead (for testing), after the same checks.
func runSelfUpdate(localPkg: String? = nil) -> SelfUpdateExit {
    let current = AppConstants.patcherVersion

    if SelfUpdate.reconcile() {
        return .inProgress
    }

    guard let ownTeamID = runningTeamID() else {
        Logger.log("❌ Self-update: this patcher binary has no Team ID (unsigned or ad-hoc signed) — refusing to self-update.")
        return .failed
    }

    let fm = FileManager.default
    do {
        try fm.createDirectory(at: SelfUpdate.folderURL, withIntermediateDirectories: true,
                               attributes: rootOnlyWritable(isDirectory: true))
    } catch {
        Logger.log("❌ Self-update: could not create \(SelfUpdate.folderURL.path): \(error)")
        return .failed
    }
    // Anything below this point that doesn't hand off must clean up the folder.
    var handedOff = false
    defer { if !handedOff { SelfUpdate.cleanUp() } }

    // ── Get the package ───────────────────────────────────────────────────────
    let pkgURL: URL
    var labelVersion: String? = nil
    if let localPkg {
        let source = URL(fileURLWithPath: localPkg)
        pkgURL = SelfUpdate.folderURL.appendingPathComponent(source.lastPathComponent)
        do {
            try fm.copyItem(at: source, to: pkgURL)
        } catch {
            Logger.log("❌ Self-update: could not copy \(localPkg): \(error)")
            return .failed
        }
        Logger.log("🧪 Self-update: using local package \(localPkg)")
    } else {
        guard let resolved = resolveSelfUpdateLabel() else { return .failed }
        labelVersion = resolved.version
        guard SelfUpdate.isNewer(resolved.version, than: current) else {
            Logger.log("✅ Self-update: up to date (running \(current), latest \(resolved.version)).")
            return .upToDate
        }
        if let reason = DiskSpace.current()?.selfUpdateBlockReason(pkgBytes: nil) {
            Logger.log("💾 Self-update: \(resolved.version) available, but skipping for now — \(reason).")
            return .lowDiskSpace
        }
        Logger.log("⬆️ Self-update: \(resolved.version) available (running \(current)) — downloading \(resolved.url.absoluteString)")
        let name = resolved.url.lastPathComponent.hasSuffix(".pkg")
            ? resolved.url.lastPathComponent : "ThirdPartyPatcher-\(resolved.version).pkg"
        pkgURL = SelfUpdate.folderURL.appendingPathComponent(name)
        let result = downloadFile(from: resolved.url, to: pkgURL,
                                  bandwidthLimit: Preferences().downloadBandwidthLimit)
        guard case .success = result else {
            Logger.log("❌ Self-update: download failed (\(result)).")
            return .failed
        }
    }

    // ── Verify ────────────────────────────────────────────────────────────────
    // Signed by the same team as the running binary — not whatever the label says,
    // so a managed label can't point self-update at someone else's package.
    guard verifyTeamID(downloadedFilePath: pkgURL.path, type: "pkg",
                       expectedTeamID: ownTeamID, label: SelfUpdate.label) else {
        Logger.log("❌ Self-update: package is not signed by Team ID \(ownTeamID) — not installing.")
        return .failed
    }
    guard let pkgVersion = extractVersionFromExpandedPkg(pkgPath: pkgURL.path, packageID: SelfUpdate.packageID,
                                                         versionKey: nil, label: SelfUpdate.label) else {
        Logger.log("❌ Self-update: could not read the package version — not installing.")
        return .failed
    }
    if let labelVersion, labelVersion != pkgVersion {
        Logger.log("⚠️ Self-update: label reported \(labelVersion) but the package is \(pkgVersion) — using the package version.")
    }
    guard SelfUpdate.isNewer(pkgVersion, than: current) else {
        Logger.log("⏭️ Self-update: package version \(pkgVersion) is not newer than \(current) — not installing.")
        return localPkg == nil ? .upToDate : .failed
    }
    _ = try? fm.setAttributes(rootOnlyWritable(isDirectory: false), ofItemAtPath: pkgURL.path)

    // ── Room to install ───────────────────────────────────────────────────────
    // The download (or local copy) is already on disk, so this is the space left for
    // the installer to write the payload. The package is deleted on the way out.
    let pkgBytes = (try? fm.attributesOfItem(atPath: pkgURL.path)[.size] as? NSNumber)?.int64Value
    if let pkgBytes, let reason = DiskSpace.current()?.selfUpdateBlockReason(pkgBytes: pkgBytes) {
        Logger.log("💾 Self-update: not installing \(pkgVersion) for now — \(reason).")
        return .lowDiskSpace
    }

    // ── Hand off ──────────────────────────────────────────────────────────────
    guard handOff(pkgURL: pkgURL, from: current, to: pkgVersion) else { return .failed }
    handedOff = true
    return .handedOff
}

/// Runs the self label and returns its version and download URL.
private func resolveSelfUpdateLabel() -> (version: String, url: URL)? {
    guard let labelFileURL = resolveLabel(name: SelfUpdate.label) else {
        Logger.log("❌ Self-update: no '\(SelfUpdate.label)' label file found.")
        return nil
    }
    guard let scriptPath = ZshScriptRunner.writeScriptToFile(AppConstants.processLabelZsh)?.path else {
        Logger.log("❌ Self-update: failed to write the label process script.")
        return nil
    }
    let resolution = runLabel(label: SelfUpdate.label, labelFileURL: labelFileURL, scriptPath: scriptPath)
    guard let output = resolution.output else {
        Logger.log(resolution.gitHubThrottled
            ? "⏳ Self-update: GitHub API rate limit reached — will try again next time."
            : "❌ Self-update: the '\(SelfUpdate.label)' label could not be resolved.")
        return nil
    }
    let type = output["type"] as? String ?? ""
    guard type == "pkg" else {
        Logger.log("❌ Self-update: label type is '\(type)', expected 'pkg'.")
        return nil
    }
    guard let version = output["appNewVersion"] as? String, !version.isEmpty else {
        Logger.log("❌ Self-update: label returned no appNewVersion.")
        return nil
    }
    guard let urlString = output["downloadURL"] as? String, let url = URL(string: urlString) else {
        Logger.log("❌ Self-update: label returned no usable downloadURL.")
        return nil
    }
    return (version, url)
}

/// Copies this binary into SelfUpdate/, writes the request and job plist, and starts the job.
private func handOff(pkgURL: URL, from: String, to: String) -> Bool {
    let fm = FileManager.default
    guard let ownPath = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
        Logger.log("❌ Self-update: could not locate the running patcher binary.")
        return false
    }
    do {
        if fm.fileExists(atPath: SelfUpdate.helperURL.path) {
            try fm.removeItem(at: SelfUpdate.helperURL)
        }
        try fm.copyItem(at: ownPath, to: SelfUpdate.helperURL)
        try fm.setAttributes(rootOnlyWritable(isDirectory: true), ofItemAtPath: SelfUpdate.helperURL.path)
    } catch {
        Logger.log("❌ Self-update: could not copy the helper binary: \(error)")
        return false
    }

    let request = SelfUpdate.Request(pkgPath: pkgURL.path, fromVersion: from, toVersion: to,
                                     requestedAt: Date(), handoffPID: AppConstants.currentPid)
    guard SelfUpdate.write(request, to: SelfUpdate.requestURL) else { return false }

    let job: [String: Any] = [
        "Label": SelfUpdate.jobLabel,
        "ProgramArguments": [SelfUpdate.helperURL.path, SelfUpdate.applySubcommand],
        "RunAtLoad": true,
        "KeepAlive": false,
        "StandardErrorPath": "/Library/Logs/Patcher/selfupdate_stderr.log",
        "StandardOutPath": "/dev/null",
    ]
    do {
        let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        try data.write(to: SelfUpdate.jobPlistURL, options: .atomic)
        // launchd refuses plists that aren't root-owned or are group/world-writable.
        try fm.setAttributes(rootOnlyWritable(isDirectory: false), ofItemAtPath: SelfUpdate.jobPlistURL.path)
    } catch {
        Logger.log("❌ Self-update: could not write the job plist: \(error)")
        return false
    }

    // A job left loaded by an earlier attempt would make bootstrap fail.
    if SelfUpdate.launchdJobIsLoaded(SelfUpdate.jobLabel) {
        SelfUpdate.runLaunchctl(["bootout", "system/\(SelfUpdate.jobLabel)"])
    }
    let bootstrap = SelfUpdate.runLaunchctl(["bootstrap", "system", SelfUpdate.jobPlistURL.path])
    guard bootstrap.status == 0 else {
        Logger.log("❌ Self-update: launchctl bootstrap failed (\(bootstrap.status)): \(bootstrap.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        return false
    }
    Logger.log("🚀 Self-update: handed off \(from) → \(to) to \(SelfUpdate.jobLabel). The scheduler will restart during the install.")
    return true
}

/// The Team ID the running binary is signed with, or nil if unsigned / ad-hoc.
private func runningTeamID() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return dict[kSecCodeInfoTeamIdentifier as String] as? String
}

private func rootOnlyWritable(isDirectory: Bool) -> [FileAttributeKey: Any] {
    [.posixPermissions: isDirectory ? 0o755 : 0o644,
     .ownerAccountID: NSNumber(value: 0),
     .groupOwnerAccountID: NSNumber(value: 0)]
}

// MARK: - Helper (runs in com.gilburns.patcher.selfupdate)

/// Installs the handed-off package and writes result.json. Never throws: every path
/// ends in a result (when the request is readable) so the scheduler can clean up.
func runSelfUpdateApply() {
    Logger.log("🔧 Self-update helper started (pid \(AppConstants.currentPid), \(AppConstants.patcherVersion)).")
    guard let request = SelfUpdate.loadRequest() else {
        Logger.log("❌ Self-update helper: no readable request.json — nothing to do.")
        return
    }

    func finish(succeeded: Bool, exitStatus: Int32? = nil, reloaded: Bool = false, _ message: String) {
        let installed = getPackageVersion(packageID: SelfUpdate.packageID)
        let result = SelfUpdate.Result(succeeded: succeeded, installerExitStatus: exitStatus,
                                       installedVersion: installed, schedulerReloaded: reloaded,
                                       finishedAt: Date(), message: message)
        SelfUpdate.write(result, to: SelfUpdate.resultURL)
        Logger.log("\(succeeded ? "✅" : "❌") Self-update helper: \(message)")
    }

    guard FileManager.default.fileExists(atPath: request.pkgPath) else {
        finish(succeeded: false, "package missing at \(request.pkgPath)")
        return
    }

    // Let the handing-off patcher exit, then wait for any other patcher run to finish:
    // preinstall stops the scheduler, and launchd takes its patcher children with it.
    _ = waitUntil(timeout: 300) { kill(request.handoffPID, 0) != 0 }
    guard waitUntil(timeout: 1800, poll: 5, { !isProcessRunning("patcher") }) else {
        finish(succeeded: false, "patcher stayed busy for 30 minutes — not installing")
        return
    }

    Logger.log("📦 Self-update helper: installing \(request.toVersion) from \(request.pkgPath)")
    let status = runInstallerCommand(pkgPath: request.pkgPath)

    // postinstall reloads the scheduler (after a 10 s pause). If the install failed after
    // preinstall unloaded it, nothing will — load it here so patching doesn't stop.
    var reloaded = false
    if !waitUntil(timeout: 120, poll: 2, { SelfUpdate.launchdJobIsRunning(SelfUpdate.schedulerJobLabel) }) {
        Logger.log("⚠️ Self-update helper: scheduler not running after install — reloading it.")
        if SelfUpdate.launchdJobIsLoaded(SelfUpdate.schedulerJobLabel) {
            SelfUpdate.runLaunchctl(["kickstart", "system/\(SelfUpdate.schedulerJobLabel)"])
        } else {
            SelfUpdate.runLaunchctl(["bootstrap", "system", SelfUpdate.schedulerPlistPath])
        }
        reloaded = true
        if !waitUntil(timeout: 30, poll: 2, { SelfUpdate.launchdJobIsRunning(SelfUpdate.schedulerJobLabel) }) {
            Logger.log("❌ Self-update helper: scheduler still not running — it will start at the next restart.")
        }
    }

    let installed = getPackageVersion(packageID: SelfUpdate.packageID) ?? ""
    if status == 0 && installed == request.toVersion {
        finish(succeeded: true, exitStatus: status, reloaded: reloaded, "installed \(request.fromVersion) → \(installed)")
    } else if status == 0 {
        finish(succeeded: false, exitStatus: status, reloaded: reloaded,
               "installer succeeded but the receipt shows \(installed.isEmpty ? "no version" : installed), expected \(request.toVersion)")
    } else {
        finish(succeeded: false, exitStatus: status, reloaded: reloaded, "installer exited \(status)")
    }
}

/// Runs /usr/sbin/installer, logging its output. Returns its exit status (-1 if it couldn't launch).
private func runInstallerCommand(pkgPath: String) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/installer")
    process.arguments = ["-pkg", pkgPath, "-target", "/"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty { Logger.log("installer: \(text)") }
        return process.terminationStatus
    } catch {
        Logger.log("❌ Self-update helper: installer failed to launch: \(error)")
        return -1
    }
}

/// Polls `condition` until it's true or `timeout` seconds pass. Returns the final value.
private func waitUntil(timeout: TimeInterval, poll: TimeInterval = 1, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        Thread.sleep(forTimeInterval: poll)
    }
}

// MARK: - Package ID guard

/// True when the flat package at `pkgPath` installs Third Party Patcher's own package ID,
/// whatever label it came from. Reads only the PackageInfo / Distribution files from the
/// archive's table of contents, so large payloads are never unpacked. Returns false when
/// the package can't be read (bundle-style or damaged pkgs): those can't be ours, and
/// installer reports the damage itself.
func packageInstallsSelf(pkgPath: String) -> Bool {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: pkgPath, isDirectory: &isDir), !isDir.boolValue else {
        return false
    }

    let listing = runXar(["-tf", pkgPath])
    guard listing.status == 0 else { return false }
    let metadataFiles = listing.output.split(separator: "\n").map(String.init).filter {
        let name = ($0 as NSString).lastPathComponent
        return name == "PackageInfo" || name == "Distribution"
    }
    guard !metadataFiles.isEmpty else { return false }

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pkgid-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    do {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    } catch {
        return false
    }
    guard runXar(["-xf", pkgPath, "-C", tempDir.path] + metadataFiles).status == 0 else { return false }

    // PackageInfo: <pkg-info identifier="…">. Distribution: <pkg-ref id="…">.
    let needle = "\"\(SelfUpdate.packageID)\""
    return metadataFiles.contains { file in
        guard let text = try? String(contentsOf: tempDir.appendingPathComponent(file), encoding: .utf8) else {
            return false
        }
        return text.contains("identifier=\(needle)") || text.contains("id=\(needle)")
    }
}

private func runXar(_ args: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xar")
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    } catch {
        return (-1, "")
    }
}
