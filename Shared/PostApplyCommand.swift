//
//  PostApplyCommand.swift
//
//  The admin's PostApplyCommand (for example `/usr/local/bin/jamf recon`) runs once
//  after updates are installed, so an MDM's inventory catches up without waiting
//  for its next check-in.
//
//  patcher (root) records each label it installs in `Config/post_apply_command.json`.
//  patcherscheduler runs the command when its work ends: after the quiet and the
//  dialog apply passes of a cycle, or after an on-demand install. One run covers
//  everything installed since the last one. PostApplyCommandMinimumIntervalMinutes
//  holds a run back after a recent one; the labels stay recorded, so the next
//  scheduler cycle runs it once the interval has passed.
//

import Foundation

struct PostApplyCommandState: Codable, Equatable {

    /// Labels installed since the command last ran, in install order, no repeats.
    var pendingLabels: [String] = []
    /// When the command last ran.
    var lastRunDate: Date?

    static var fileURL: URL {
        AppConstants.patcherConfigFolderURL.appendingPathComponent("post_apply_command.json")
    }

    /// The recorded state, or an empty one when the file is missing or unreadable.
    static func load() -> PostApplyCommandState {
        guard let data = try? Data(contentsOf: fileURL) else { return PostApplyCommandState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PostApplyCommandState.self, from: data)) ?? PostApplyCommandState()
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: AppConstants.patcherConfigFolderURL,
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    /// Adds labels to the pending list, keeping install order and dropping repeats.
    mutating func record(_ labels: [String]) {
        for label in labels where !pendingLabels.contains(label) {
            pendingLabels.append(label)
        }
    }

    /// Records labels installed by an apply (patcher only).
    static func recordInstalled(_ labels: [String]) {
        guard !labels.isEmpty else { return }
        var state = load()
        state.record(labels)
        state.save()
    }

    /// When the command may run next: now if anything is pending and the minimum
    /// interval has passed since the last run; nil when nothing is pending.
    func nextRunDate(minimumIntervalMinutes: Int) -> Date? {
        guard !pendingLabels.isEmpty else { return nil }
        guard let lastRunDate, minimumIntervalMinutes > 0 else { return .distantPast }
        return lastRunDate.addingTimeInterval(TimeInterval(minimumIntervalMinutes * 60))
    }

    /// Whether the command should run now.
    func isDue(now: Date, minimumIntervalMinutes: Int) -> Bool {
        guard let next = nextRunDate(minimumIntervalMinutes: minimumIntervalMinutes) else { return false }
        return next <= now
    }
}
