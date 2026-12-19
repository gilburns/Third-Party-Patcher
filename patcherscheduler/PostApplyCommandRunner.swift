//
//  PostApplyCommandRunner.swift
//  patcherscheduler
//
//  Runs the admin's PostApplyCommand once the scheduler's work ends, covering every
//  label patcher recorded as installed since the last run (see PostApplyCommandState).
//

import Foundation

extension PatcherScheduler {

    /// Longest the command may run before it is stopped, so a hung command can't
    /// hold up the scheduler's work queue.
    static let postApplyCommandTimeout: TimeInterval = 600

    /// Runs PostApplyCommand when labels are pending and the minimum interval has passed.
    /// Call at the end of a cycle or on-demand install, after every apply pass has run.
    func runPostApplyCommandIfDue(now: Date = Date()) {
        var state = PostApplyCommandState.load()
        guard !state.pendingLabels.isEmpty else { return }

        let command = prefs.postApplyCommand
        guard !command.isEmpty else {
            // Turned off since the labels were recorded: don't keep them for a later run.
            state.pendingLabels = []
            state.save()
            return
        }

        let interval = prefs.postApplyCommandMinimumIntervalMinutes
        guard state.isDue(now: now, minimumIntervalMinutes: interval) else {
            if let next = state.nextRunDate(minimumIntervalMinutes: interval) {
                Logger.log("⏳ PostApplyCommand: last run under \(interval) minutes ago — \(state.pendingLabels.count) label(s) wait until \(ISO8601DateFormatter().string(from: next)).")
            }
            return
        }

        let labels = state.pendingLabels
        // Clear before running: a command that fails or hangs is not retried every cycle.
        state.pendingLabels = []
        state.lastRunDate = now
        state.save()

        runPostApplyCommand(command, labels: labels)
    }

    private func runPostApplyCommand(_ command: String, labels: [String]) {
        Logger.log("▶️ PostApplyCommand: running for \(labels.count) installed label(s) (\(labels.joined(separator: " "))): \(command)")

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("patcher-post-apply-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: outputURL) }
        guard let output = try? FileHandle(forWritingTo: outputURL) else {
            Logger.log("❌ PostApplyCommand: could not create an output file — not run.")
            return
        }
        defer { try? output.close() }

        var environment = ProcessInfo.processInfo.environment
        // launchd gives daemons a short PATH; include /usr/local/bin so a bare
        // `jamf recon` (and similar agent binaries) still resolves.
        environment["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATCHER_UPDATED_LABELS"] = labels.joined(separator: " ")
        environment["PATCHER_UPDATED_COUNT"] = "\(labels.count)"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        let start = Date()
        do {
            try process.run()
        } catch {
            Logger.log("❌ PostApplyCommand: could not start /bin/zsh: \(error)")
            return
        }
        activeChildProcess = process      // expose to SIGTERM handler
        let timedOut = finished.wait(timeout: .now() + Self.postApplyCommandTimeout) == .timedOut
        if timedOut {
            process.terminate()
            finished.wait()
        }
        activeChildProcess = nil

        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        let text = (try? String(contentsOf: outputURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tail = String(text.suffix(2000))

        if timedOut {
            Logger.log("❌ PostApplyCommand: stopped after \(Int(Self.postApplyCommandTimeout))s without finishing.")
        } else if process.terminationStatus == 0 {
            Logger.log("✅ PostApplyCommand: finished in \(seconds)s.")
        } else {
            Logger.log("❌ PostApplyCommand: exited \(process.terminationStatus) after \(seconds)s.")
        }
        if !tail.isEmpty {
            if timedOut || process.terminationStatus != 0 {
                Logger.log("PostApplyCommand output:\n\(tail)")
            } else {
                Logger.verbose("PostApplyCommand output:\n\(tail)")
            }
        }
    }
}
