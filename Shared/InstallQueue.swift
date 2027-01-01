//
//  InstallQueue.swift
//
//  Self-service installs waiting to run, plus the outcome of recent ones.
//
//  patcherscheduler (root) owns `Config/install_queue.json`: the XPC handler adds a
//  label when Available Software asks for an install, the queued work item removes it
//  when the install starts, and the outcome is appended to `finished` when it ends.
//  Available Software only reads the file (through its Config folder watcher) to show
//  the Activity pane. The running install itself is described by active_phase.json.
//
//  Install requests are not persisted across daemon restarts: the scheduler clears
//  the file at startup, because the work items behind it lived only in memory.
//

import Foundation

struct InstallQueue: Codable, Equatable {

    struct Entry: Codable, Equatable {
        let label: String
        let requestedAt: Date
    }

    struct Outcome: Codable, Equatable {
        let label: String
        let succeeded: Bool
        let finishedAt: Date
        /// The update wasn't installed because the app was open and the user chose not
        /// to quit it (or couldn't be asked). Not a failure.
        var skipped: Bool? = nil
        /// The update wasn't installed because the Mac was too low on storage. Not a failure.
        var lowDiskSpace: Bool? = nil
    }

    /// Labels waiting to run, oldest first.
    var queued: [Entry] = []
    /// Most recent outcomes, newest last; capped at `finishedLimit`.
    var finished: [Outcome] = []

    static let finishedLimit = 50

    static var fileURL: URL {
        AppConstants.patcherConfigFolderURL.appendingPathComponent("install_queue.json")
    }

    // MARK: - Reading

    /// The current queue, or an empty one when the file is missing or unreadable.
    static func load() -> InstallQueue {
        guard let data = try? Data(contentsOf: fileURL) else { return InstallQueue() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(InstallQueue.self, from: data)) ?? InstallQueue()
    }

    func contains(_ label: String) -> Bool {
        queued.contains { $0.label == label }
    }

    // MARK: - Writing (patcherscheduler only)

    /// Serializes read-modify-write cycles: XPC requests arrive on XPC threads while
    /// the work queue removes entries and records outcomes.
    private static let lock = NSLock()

    /// Adds `label` to the end of the queue. Returns false if it is already queued.
    @discardableResult
    static func enqueue(_ label: String, at date: Date = Date()) -> Bool {
        mutate { queue in
            guard !queue.contains(label) else { return false }
            queue.queued.append(Entry(label: label, requestedAt: date))
            return true
        }
    }

    /// Removes `label` from the queue. Returns false if it wasn't queued — either it
    /// was cancelled or the queue was cleared.
    @discardableResult
    static func remove(_ label: String) -> Bool {
        mutate { queue in
            guard queue.contains(label) else { return false }
            queue.queued.removeAll { $0.label == label }
            return true
        }
    }

    /// Records how an install ended.
    static func recordOutcome(label: String, succeeded: Bool, skipped: Bool = false,
                              lowDiskSpace: Bool = false, at date: Date = Date()) {
        mutate { queue in
            queue.finished.append(Outcome(label: label, succeeded: succeeded, finishedAt: date,
                                          skipped: skipped ? true : nil,
                                          lowDiskSpace: lowDiskSpace ? true : nil))
            if queue.finished.count > finishedLimit {
                queue.finished.removeFirst(queue.finished.count - finishedLimit)
            }
        }
    }

    /// Deletes the file — used at daemon startup, when no queued work survives.
    static func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }

    @discardableResult
    private static func mutate<T>(_ body: (inout InstallQueue) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        var queue = load()
        let original = queue
        let result = body(&queue)
        if queue != original { queue.save() }
        return result
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: AppConstants.patcherConfigFolderURL,
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.fileURL, options: .atomic)
    }
}
