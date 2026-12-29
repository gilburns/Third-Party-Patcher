//
//  StageBrokenStateTests.swift
//  patcherTests
//

import Foundation
import Testing

struct StageBrokenStateTests {

    private let hashes = ["broken": "b1", "failing": "f1", "other": "o1"]

    private func carry(recorded: [String: String], current: [String: String],
                       recordedManaged: String? = "", managed: String = "") -> (state: StageBrokenState, reset: [String]) {
        StageBrokenState.carriedOver(brokenLabels: ["broken"], failedAttempts: ["broken": 3, "failing": 1],
                                     recordedHashes: recorded,
                                     recordedManagedVersion: recordedManaged, managedVersion: managed,
                                     currentHash: { current[$0] })
    }

    @Test func unchangedLabelsCarryOver() {
        let result = carry(recorded: hashes, current: hashes)
        #expect(result.state == StageBrokenState(brokenLabels: ["broken"], failedAttempts: ["broken": 3, "failing": 1]))
        #expect(result.reset.isEmpty)
    }

    @Test func aChangedLabelFileResetsOnlyThatLabel() {
        var current = hashes
        current["broken"] = "b2"
        let result = carry(recorded: hashes, current: current)
        #expect(result.state == StageBrokenState(brokenLabels: [], failedAttempts: ["failing": 1]))
        #expect(result.reset == ["broken"])
    }

    @Test func otherLabelsChangingDoesNothing() {
        var current = hashes
        current["other"] = "o2"
        current["new"] = "n1"
        #expect(carry(recorded: hashes, current: current).reset.isEmpty)
    }

    @Test func aRemovedLabelIsReset() {
        var current = hashes
        current["failing"] = nil
        #expect(carry(recorded: hashes, current: current).reset == ["failing"])
    }

    @Test func labelsWithoutARecordedHashAreReset() {
        let result = carry(recorded: [:], current: hashes)
        #expect(result.state == StageBrokenState(brokenLabels: [], failedAttempts: [:]))
        #expect(result.reset == ["broken", "failing"])
    }

    @Test func aNewManagedLabelsVersionResetsEverything() {
        let result = carry(recorded: hashes, current: hashes, recordedManaged: "1", managed: "2")
        #expect(result.state == StageBrokenState(brokenLabels: [], failedAttempts: [:]))
        #expect(result.reset == ["broken", "failing"])
    }

    @Test func noRecordedManagedVersionDoesNotResetEverything() {
        #expect(carry(recorded: hashes, current: hashes, recordedManaged: nil, managed: "2").reset.isEmpty)
    }

    @Test func recordsAHashForEveryLabelWithState() {
        let state = StageBrokenState(brokenLabels: ["broken"], failedAttempts: ["failing": 1, "gone": 2])
        #expect(state.hashesToRecord(currentHash: { hashes[$0] }) == ["broken": "b1", "failing": "f1"])
    }
}
