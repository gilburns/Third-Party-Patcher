//
//  StageBrokenState.swift
//  patcher
//
//  Which stage failures carry over to the next stage run.
//

import Foundation

/// Stage-broken labels and failure counts, kept per label file.
///
/// Each failure is recorded with the SHA-256 of the label file it happened with
/// (`stageLabelHashes` in config.json). A label's failures carry over until its own file
/// changes, so a label update elsewhere no longer resets them. A new Managed Labels
/// Version.txt resets every label, which is how an admin asks for broken labels to be
/// retried (see Managed Labels).
struct StageBrokenState: Equatable {
    var brokenLabels: Set<String>
    var failedAttempts: [String: Int]

    /// What carries over from the last stage run, and the labels whose state was dropped
    /// because their file changed (or no file is recorded for them).
    /// - Parameter currentHash: SHA-256 of the label's file now; nil when there's none.
    static func carriedOver(brokenLabels: [String], failedAttempts: [String: Int],
                            recordedHashes: [String: String],
                            recordedManagedVersion: String?, managedVersion: String,
                            currentHash: (String) -> String?) -> (state: StageBrokenState, reset: [String]) {
        let labels = Set(brokenLabels).union(failedAttempts.keys)
        if let recordedManagedVersion, recordedManagedVersion != managedVersion {
            return (StageBrokenState(brokenLabels: [], failedAttempts: [:]), labels.sorted())
        }
        let kept = labels.filter { label in
            guard let recorded = recordedHashes[label] else { return false }
            return recorded == currentHash(label)
        }
        return (StageBrokenState(brokenLabels: Set(brokenLabels).intersection(kept),
                                 failedAttempts: failedAttempts.filter { kept.contains($0.key) }),
                labels.subtracting(kept).sorted())
    }

    /// The label file hashes to record: one for every label with state.
    func hashesToRecord(currentHash: (String) -> String?) -> [String: String] {
        var hashes: [String: String] = [:]
        for label in brokenLabels.union(failedAttempts.keys) {
            if let hash = currentHash(label) { hashes[label] = hash }
        }
        return hashes
    }
}
