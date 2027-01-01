//
//  SelfUpdate.swift
//  patcher
//
//  Self-update handoff: installing a newer Third Party Patcher pkg from outside the
//  scheduler's launchd job.
//
//  The pkg's preinstall boots out com.gilburns.patcher.scheduler, and launchd kills
//  every process in that job — including a patcher child that started the install.
//  So the install is handed to a separate one-shot launchd job:
//
//    1. `patcher selfUpdate` (run by the scheduler at the end of a cycle) downloads and
//       verifies the pkg, copies its own binary into SelfUpdate/, writes request.json
//       and a job plist, and bootstraps com.gilburns.patcher.selfupdate.
//    2. That job runs `patcher-selfupdate selfUpdateApply`: waits for patcher to go
//       idle, runs installer, makes sure the scheduler came back (reloading it if the
//       install failed after preinstall unloaded it), and writes result.json.
//    3. The (new) scheduler calls `reconcile()` at the start of every cycle: once
//       result.json exists it records the outcome, unloads the job, and removes SelfUpdate/.
//
//  The helper is the OLD version's code and the reconcile is the NEW version's, so
//  Request and Result are a cross-version contract: only add optional fields.
//
//    Patcher/SelfUpdate/
//      request.json                              — written at handoff
//      result.json                               — written by the helper when it finishes
//      com.gilburns.patcher.selfupdate.plist     — the helper's launchd job
//      patcher-selfupdate                        — copy of the handing-off patcher binary
//      <pkg>                                     — the verified installer package
//

import Foundation

/// Exit codes for `patcher selfUpdate`, read by the scheduler.
enum SelfUpdateExit: Int32 {
    case upToDate    = 0
    case handedOff   = 10
    case inProgress  = 11
    /// Skipped: too little disk space to download or install the package. Retried on
    /// the next check, like any other skip.
    case lowDiskSpace = 12
    case failed      = 1
}

enum SelfUpdate {

    /// Third Party Patcher's own Installomator label. Never installed by the normal apply.
    static let label = "thirdpartypatcher"
    static let packageID = "com.gilburns.patcher"

    static let jobLabel = "com.gilburns.patcher.selfupdate"
    static let schedulerJobLabel = "com.gilburns.patcher.scheduler"
    static let schedulerPlistPath = "/Library/LaunchDaemons/com.gilburns.patcher.scheduler.plist"

    /// Name of the copied helper binary. Deliberately not "patcher", so the helper's
    /// "wait until no patcher process is running" check doesn't match itself.
    static let helperName = "patcher-selfupdate"
    static let applySubcommand = "selfUpdateApply"

    /// A handoff with no result after this long is treated as abandoned (helper crashed,
    /// Mac restarted mid-install) and cleaned up so a later cycle can try again.
    static let abandonAfter: TimeInterval = 2 * 3600

    // MARK: Locations

    static var folderURL: URL    { AppConstants.patcherFolderURL.appendingPathComponent("SelfUpdate") }
    static var requestURL: URL   { folderURL.appendingPathComponent("request.json") }
    static var resultURL: URL    { folderURL.appendingPathComponent("result.json") }
    static var jobPlistURL: URL  { folderURL.appendingPathComponent("\(jobLabel).plist") }
    static var helperURL: URL    { folderURL.appendingPathComponent(helperName) }

    // MARK: Records

    struct Request: Codable, Equatable {
        var pkgPath: String
        var fromVersion: String
        var toVersion: String
        var requestedAt: Date
        /// The patcher process that made the handoff; the helper waits for it to exit.
        var handoffPID: Int32
    }

    struct Result: Codable, Equatable {
        var succeeded: Bool
        var installerExitStatus: Int32?
        /// pkg receipt version after the install, if it could be read.
        var installedVersion: String?
        /// True when the helper had to load the scheduler itself.
        var schedulerReloaded: Bool
        var finishedAt: Date
        var message: String
    }

    static func loadRequest() -> Request? { load(Request.self, from: requestURL) }
    static func loadResult()  -> Result?  { load(Result.self,  from: resultURL) }

    @discardableResult
    static func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(value)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Logger.log("❌ Self-update: could not write \(url.lastPathComponent): \(error)")
            return false
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    // MARK: Versions

    /// True when `candidate` is a strictly newer version than `current`.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard !candidate.isEmpty, !current.isEmpty else { return false }
        return candidate.compare(current, options: .numeric) == .orderedDescending
    }

    // MARK: Reconcile

    enum ReconcileAction: Equatable {
        /// Nothing handed off.
        case none
        /// The helper is still working (or about to start) — leave everything alone.
        case inProgress
        /// The helper finished — record the result and clean up.
        case finish(Result)
        /// No result and no running helper for too long — clean up.
        case abandon
    }

    /// Decides what to do with the SelfUpdate folder. Pure, for tests.
    /// `folderExists` covers leftovers with no readable request (clean them up).
    static func reconcileAction(folderExists: Bool, request: Request?, result: Result?,
                                helperRunning: Bool, now: Date) -> ReconcileAction {
        guard folderExists else { return .none }
        if let result { return .finish(result) }
        if helperRunning { return .inProgress }
        guard let request else { return .abandon }
        return now.timeIntervalSince(request.requestedAt) >= abandonAfter ? .abandon : .inProgress
    }

    /// Records a finished self-update and removes its job and folder. Called by the scheduler
    /// at the start of every cycle. Returns true while a self-update is still in progress, so
    /// the caller doesn't start another one.
    @discardableResult
    static func reconcile(now: Date = Date()) -> Bool {
        // The common case: nothing handed off. Skip the launchctl call.
        guard FileManager.default.fileExists(atPath: folderURL.path) else { return false }
        let request = loadRequest()
        let action = reconcileAction(
            folderExists: true,
            request: request,
            result: loadResult(),
            helperRunning: launchdJobIsRunning(jobLabel),
            now: now
        )

        switch action {
        case .none:
            return false

        case .inProgress:
            if let request {
                Logger.log("🔄 Self-update to \(request.toVersion) in progress — waiting for it to finish.")
            }
            return true

        case .finish(let result):
            let from = request?.fromVersion ?? "?"
            let to   = result.installedVersion ?? request?.toVersion ?? "?"
            if result.succeeded {
                Logger.log("✅ Self-update installed: \(from) → \(to) (now running \(AppConstants.patcherVersion))")
                recordApplied(label: label, fromVersion: from, toVersion: to, date: result.finishedAt)
            } else {
                let target = request?.toVersion ?? "?"
                Logger.log("❌ Self-update \(from) → \(target) failed: \(result.message)")
            }
            if result.schedulerReloaded {
                Logger.log("⚠️ Self-update: the scheduler did not come back on its own — the helper reloaded it.")
            }
            cleanUp()
            return false

        case .abandon:
            if let request {
                Logger.log("⚠️ Self-update to \(request.toVersion) never reported a result (handed off \(request.requestedAt)) — cleaning up.")
            } else {
                Logger.log("⚠️ Self-update: leftover files with no readable request — cleaning up.")
            }
            cleanUp()
            return false
        }
    }

    /// Unloads the helper job (if loaded) and removes the SelfUpdate folder.
    static func cleanUp() {
        if launchdJobIsLoaded(jobLabel) {
            _ = runLaunchctl(["bootout", "system/\(jobLabel)"])
        }
        do {
            if FileManager.default.fileExists(atPath: folderURL.path) {
                try FileManager.default.removeItem(at: folderURL)
            }
        } catch {
            Logger.log("⚠️ Self-update: could not remove \(folderURL.path): \(error)")
        }
    }

    // MARK: launchd

    /// True when `launchctl print system/<label>` succeeds (the job is loaded).
    static func launchdJobIsLoaded(_ label: String) -> Bool {
        runLaunchctl(["print", "system/\(label)"]).status == 0
    }

    /// True when the job is loaded and its process is running.
    static func launchdJobIsRunning(_ label: String) -> Bool {
        let result = runLaunchctl(["print", "system/\(label)"])
        return result.status == 0 && printOutputShowsRunning(result.output)
    }

    /// Parses `launchctl print` output for the job's own `state = running` line.
    /// Nested blocks (endpoints, event triggers) carry their own "state" lines at a deeper
    /// indent, so only the first one — the job's — counts.
    static func printOutputShowsRunning(_ output: String) -> Bool {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("state = ") else { continue }
            return trimmed == "state = running"
        }
        return false
    }

    @discardableResult
    static func runLaunchctl(_ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            Logger.log("❌ launchctl \(args.joined(separator: " ")) failed to launch: \(error)")
            return (-1, "")
        }
    }
}
