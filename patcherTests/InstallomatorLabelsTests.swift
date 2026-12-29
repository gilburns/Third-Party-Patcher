//
//  InstallomatorLabelsTests.swift
//  patcherTests
//

import Foundation
import Testing

struct InstallomatorLabelsTests {

    private let upstream = InstallomatorLabels.upstreamSource
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(source: String? = nil, labels: String = "aaa", hoursAgo: Double = 1,
                       tracker: String? = nil) -> InstallomatorLabels.State {
        .init(source: source ?? upstream, labelsSHA256: labels,
              downloadedAt: now.addingTimeInterval(-hoursAgo * 3600), trackerSHA256: tracker)
    }

    private func decide(source: String? = nil, local: String? = "aaa", state: InstallomatorLabels.State?,
                        tracker: String?) -> InstallomatorLabels.Decision {
        InstallomatorLabels.decision(source: source ?? upstream, local: local, state: state,
                                     tracker: tracker, now: now)
    }

    private func isDownload(_ decision: InstallomatorLabels.Decision) -> Bool {
        if case .download = decision { return true }
        return false
    }

    // MARK: - Fingerprint

    /// Expected value from the tracker's own pipeline over the same files:
    /// `for f in *.sh; do printf "%s\t%s\n" "${f:r}" "$(shasum -a 256 "$f" | cut -d" " -f1)"; done | LC_ALL=C sort | shasum -a 256`
    @Test func fingerprintMatchesTheTrackerDefinition() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallomatorLabelsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [
            "zoom.sh": "zoom)\n    ;;\n", "Zebra.sh": "Zebra)\n", "foo.sh": "foo\n", "foo-bar.sh": "foo-bar\n",
            // Neither is a label.
            "README.md": "x", ".hidden.sh": "hidden"
        ]
        for (name, text) in files {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        #expect(InstallomatorLabels.fingerprint(of: folder)
                == "b81e55a050305f56b43973ab4271f02115fba05eb8ff9c9f2580bfe4b87aee0f")
    }

    @Test func fingerprintIsNilWithoutLabels() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallomatorLabelsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(InstallomatorLabels.fingerprint(of: folder) == nil)
        #expect(InstallomatorLabels.fingerprint(of: folder.appendingPathComponent("missing")) == nil)
    }

    // MARK: - Decision with tracker data

    @Test func downloadsWithoutLocalLabels() {
        #expect(isDownload(decide(local: nil, state: state(), tracker: "aaa")))
    }

    @Test func upToDateWhenTheTrackerMatches() {
        #expect(!isDownload(decide(state: nil, tracker: "aaa")))
    }

    @Test func downloadsWhenTheTrackerDiffers() {
        #expect(isDownload(decide(state: state(), tracker: "bbb")))
    }

    @Test func downloadsOnlyOncePerTrackerFingerprint() {
        // Downloaded for "bbb" and got newer labels than the tracker has seen.
        #expect(!isDownload(decide(local: "ccc", state: state(labels: "ccc", tracker: "bbb"), tracker: "bbb")))
        // The tracker moves on to something else again.
        #expect(isDownload(decide(local: "ccc", state: state(labels: "ccc", tracker: "bbb"), tracker: "ddd")))
    }

    @Test func downloadsWhenTheSourceChanges() {
        #expect(isDownload(decide(state: state(source: "Fork/Installomator/main"), tracker: "aaa")))
    }

    // MARK: - Decision without tracker coverage

    @Test func forkIgnoresTheTrackerAndUsesTheInterval() {
        let fork = "Fork/Installomator/main"
        #expect(!isDownload(decide(source: fork, state: state(source: fork, hoursAgo: 23), tracker: "bbb")))
        #expect(isDownload(decide(source: fork, state: state(source: fork, hoursAgo: 24), tracker: "aaa")))
    }

    @Test func upstreamWithoutTrackerDataUsesTheInterval() {
        #expect(!isDownload(decide(state: state(hoursAgo: 2), tracker: nil)))
        #expect(isDownload(decide(state: state(hoursAgo: 25), tracker: nil)))
    }

    @Test func downloadsWhenNeverCompared() {
        #expect(isDownload(decide(state: nil, tracker: nil)))
    }

    // MARK: - Tracker fingerprint parsing

    private func trackerFile(_ fields: [String: Any]) throws -> Data {
        var file: [String: Any] = [
            "schemaVersion": 2,
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "labels": [["label": "example", "status": "success"]]
        ]
        for (key, value) in fields { file[key] = value }
        return try JSONSerialization.data(withJSONObject: file)
    }

    @Test func readsTheTrackerFingerprint() throws {
        let snapshot = try #require(LabelTracker.parseSnapshot(try trackerFile(["labelsSHA256": "ABC123"])))
        #expect(snapshot.labelsSHA256 == "abc123")
        #expect(snapshot.entries["example"] != nil)
    }

    @Test func olderTrackerFilesHaveNoFingerprint() throws {
        #expect(LabelTracker.parseSnapshot(try trackerFile([:]))?.labelsSHA256 == nil)
        let bareArray = try JSONSerialization.data(withJSONObject: [["label": "example"]])
        #expect(LabelTracker.parseSnapshot(bareArray)?.labelsSHA256 == nil)
    }

    @Test func staleTrackerFingerprintIsNotUsed() throws {
        let old = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-72 * 3600))
        let snapshot = try #require(LabelTracker.parseSnapshot(try trackerFile(["labelsSHA256": "abc", "generatedAt": old])))
        #expect(snapshot.labelsSHA256 == nil)
    }
}
