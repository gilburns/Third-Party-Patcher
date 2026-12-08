//
//  RollbackStoreTests.swift
//  patcherTests
//
//  Rollback (RollbackLabels): enrolment matching, eligibility, the current/previous slot
//  rules, rollback-target selection, and the on-disk store (capture, prune, purge).
//  Store tests need PATCHER_DATA_DIR (set by the patcherTests scheme).
//

import Testing
import Foundation

// MARK: - Enrolment

struct RollbackEnrolmentTests {

    @Test func nothingIsEnrolledByDefault() {
        let prefs = Preferences(testPrefs: [:])
        #expect(prefs.rollbackLabelsConfigured.isEmpty)
        #expect(!prefs.isRollbackEnrolled("googlechrome"))
    }

    @Test func exactNamesAndWildcardsMatch() {
        let prefs = Preferences(testPrefs: ["RollbackLabels": " googlechrome  microsoft* zo?m "])
        #expect(prefs.isRollbackEnrolled("googlechrome"))
        #expect(prefs.isRollbackEnrolled("microsoftword"))
        #expect(prefs.isRollbackEnrolled("zoom"))
        #expect(!prefs.isRollbackEnrolled("googlechromepkg"))
        #expect(!prefs.isRollbackEnrolled("slack"))
    }

    @Test func requiredAndOptionalTokensExpand() {
        let prefs = Preferences(testPrefs: ["RollbackLabels": "@Required",
                                            "RequiredLabels": "zoom", "OptionalLabels": "slack"])
        #expect(prefs.isRollbackEnrolled("zoom"))
        #expect(!prefs.isRollbackEnrolled("slack"))

        let both = Preferences(testPrefs: ["RollbackLabels": "@required @optional",
                                           "RequiredLabels": "zoom", "OptionalLabels": "slack"])
        #expect(both.isRollbackEnrolled("slack"))
        #expect(!both.isRollbackEnrolled("firefox"))
    }

    @Test func starEnrolsEverythingButPatchersOwnLabel() {
        let prefs = Preferences(testPrefs: ["RollbackLabels": "*"])
        #expect(prefs.isRollbackEnrolled("anything"))
        #expect(!prefs.isRollbackEnrolled(SelfUpdate.label))
    }
}

// MARK: - Eligibility

struct RollbackEligibilityTests {

    @Test(arguments: ["dmg", "zip", "tbz", "appInDmgInZip"])
    func appCopyTypesAreEligible(type: String) {
        #expect(RollbackStore.eligibilityProblem(type: type, cliInstaller: nil, updateTool: "") == nil)
    }

    @Test(arguments: ["pkg", "pkgInZip", "pkgInDmg", "pkgInDmgInZip", "updateronly", ""])
    func otherTypesAreNot(type: String) {
        #expect(RollbackStore.eligibilityProblem(type: type, cliInstaller: nil, updateTool: nil) != nil)
    }

    @Test func vendorInstallToolsAreNotEligible() {
        #expect(RollbackStore.eligibilityProblem(type: "dmg", cliInstaller: "Setup.app/Contents/MacOS/Setup", updateTool: nil) != nil)
        #expect(RollbackStore.eligibilityProblem(type: "dmg", cliInstaller: nil, updateTool: "/usr/local/bin/updater") != nil)
    }
}

// MARK: - Slots

struct RollbackManifestTests {

    private func entry(_ version: String) -> RollbackEntry {
        RollbackEntry(version: version, file: "\(version)/App.dmg", type: "dmg", teamID: "ABCDE12345",
                      sizeBytes: 100, sha256: "x", capturedDate: Date(timeIntervalSince1970: 0), source: .applied)
    }

    @Test func firstInstallFillsCurrentOnly() {
        var m = RollbackManifest()
        #expect(m.recordForwardInstall(entry("1.0")).isEmpty)
        #expect(m.current == "1.0")
        #expect(m.previous == nil)
        #expect(m.entries.map(\.version) == ["1.0"])
    }

    @Test func newVersionMovesCurrentToPrevious() {
        var m = RollbackManifest()
        m.recordForwardInstall(entry("1.0"))
        #expect(m.recordForwardInstall(entry("2.0")).isEmpty)
        #expect(m.current == "2.0")
        #expect(m.previous == "1.0")
    }

    @Test func thirdVersionEvictsTheOldest() {
        var m = RollbackManifest()
        m.recordForwardInstall(entry("1.0"))
        m.recordForwardInstall(entry("2.0"))
        let evicted = m.recordForwardInstall(entry("3.0"))
        #expect(evicted.map(\.version) == ["1.0"])
        #expect(m.current == "3.0")
        #expect(m.previous == "2.0")
        #expect(Set(m.entries.map(\.version)) == ["2.0", "3.0"])
    }

    @Test func reinstallingCurrentKeepsPrevious() {
        var m = RollbackManifest()
        m.recordForwardInstall(entry("1.0"))
        m.recordForwardInstall(entry("2.0"))
        var again = entry("2.0"); again.sha256 = "y"
        #expect(m.recordForwardInstall(again).isEmpty)
        #expect(m.current == "2.0")
        #expect(m.previous == "1.0")
        #expect(m.currentEntry?.sha256 == "y")
        #expect(m.entries.count == 2)
    }

    @Test func installingThePreviousVersionForwardSwapsTheSlots() {
        var m = RollbackManifest()
        m.recordForwardInstall(entry("1.0"))
        m.recordForwardInstall(entry("2.0"))
        #expect(m.recordForwardInstall(entry("1.0")).isEmpty)
        #expect(m.current == "1.0")
        #expect(m.previous == "2.0")
        #expect(m.entries.count == 2)
    }

    @Test func rollbackTargetFollowsTheInstalledVersion() {
        var m = RollbackManifest()
        #expect(m.rollbackTarget(installedVersion: "1.0") == nil)
        m.recordForwardInstall(entry("1.0"))
        #expect(m.rollbackTarget(installedVersion: "1.0") == nil)       // nothing older kept
        m.recordForwardInstall(entry("2.0"))
        #expect(m.rollbackTarget(installedVersion: "2.0")?.version == "1.0")
        #expect(m.rollbackTarget(installedVersion: "1.0") == nil)       // already rolled back
        #expect(m.rollbackTarget(installedVersion: "2.1")?.version == "2.0")  // changed outside Patcher
    }

    @Test func manifestRoundTripsThroughJSON() throws {
        var m = RollbackManifest()
        m.recordForwardInstall(entry("1.0"))
        m.hold = RollbackHoldState(version: "1.0", since: Date(timeIntervalSince1970: 1_000))
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        #expect(try dec.decode(RollbackManifest.self, from: enc.encode(m)) == m)
    }
}

// MARK: - Store on disk (requires PATCHER_DATA_DIR)

struct RollbackStoreDiskTests {

    private let fm = FileManager.default
    private func uniqueLabel() -> String { "test-\(UUID().uuidString)" }

    /// A fake installer in the staging cache, as apply would leave it.
    private func stagedFile(label: String, name: String = "App.dmg", contents: String) throws -> URL {
        let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func sha256MatchesAKnownDigest() throws {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: url)
        defer { try? fm.removeItem(at: url) }
        #expect(try RollbackStore.sha256(of: url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func versionFolderNamesCannotEscapeTheLabelFolder() {
        #expect(RollbackStore.versionFolderName("1.2.3") == "1.2.3")
        #expect(RollbackStore.versionFolderName("../x") == "_.._x")
        #expect(RollbackStore.versionFolderName("a/b:c") == "a_b_c")
        #expect(RollbackStore.versionFolderName("") == "_")
    }

    @Test func captureMovesTheInstallerAndRotates() throws {
        let label = uniqueLabel()
        defer { try? RollbackStore.purge(label: label) }

        let first = try stagedFile(label: label, contents: "v1")
        try RollbackStore.capture(label: label, installer: first, version: "1.0", type: "dmg",
                                  teamID: "ABCDE12345", source: .applied)
        #expect(!fm.fileExists(atPath: first.path))     // moved, not copied

        let second = try stagedFile(label: label, contents: "v2-longer")
        try RollbackStore.capture(label: label, installer: second, version: "2.0", type: "dmg",
                                  teamID: "ABCDE12345", source: .applied)
        let third = try stagedFile(label: label, name: "App-3.dmg", contents: "v3")
        let evicted = try RollbackStore.capture(label: label, installer: third, version: "3.0", type: "dmg",
                                                teamID: "ABCDE12345", source: .applied)

        #expect(evicted.map(\.version) == ["1.0"])
        let labelDir = RollbackStore.labelDirectory(for: label)
        #expect(!fm.fileExists(atPath: labelDir.appendingPathComponent("1.0").path))
        #expect(fm.fileExists(atPath: labelDir.appendingPathComponent("2.0/App.dmg").path))
        #expect(fm.fileExists(atPath: labelDir.appendingPathComponent("3.0/App-3.dmg").path))

        let manifest = try #require(RollbackStore.manifest(for: label))
        #expect(manifest.current == "3.0")
        #expect(manifest.previous == "2.0")
        #expect(manifest.previousEntry?.sizeBytes == 9)
        #expect(manifest.previousEntry?.sha256 == (try RollbackStore.sha256(of: labelDir.appendingPathComponent("2.0/App.dmg"))))
        #expect(RollbackStore.bytes(for: label) == 11)
        #expect(RollbackStore.labels().contains(label))
    }

    @Test func pruneRemovesWhatTheManifestDoesNotList() throws {
        let label = uniqueLabel()
        defer { try? RollbackStore.purge(label: label) }
        let file = try stagedFile(label: label, contents: "v1")
        try RollbackStore.capture(label: label, installer: file, version: "1.0", type: "zip",
                                  teamID: "ABCDE12345", source: .applied)

        let labelDir = RollbackStore.labelDirectory(for: label)
        try fm.createDirectory(at: labelDir.appendingPathComponent("0.9"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: labelDir.appendingPathComponent("0.9/Old.zip"))
        try Data("stray".utf8).write(to: labelDir.appendingPathComponent("1.0/stray.txt"))

        let removed = try RollbackStore.pruneUnlisted(label: label)
        #expect(Set(removed) == ["0.9", "1.0/stray.txt"])
        #expect(fm.fileExists(atPath: labelDir.appendingPathComponent("1.0/App.dmg").path))
        #expect(fm.fileExists(atPath: RollbackStore.manifestURL(for: label).path))
    }

    @Test func pruneDropsAFolderWithNoManifest() throws {
        let label = uniqueLabel()
        let labelDir = RollbackStore.labelDirectory(for: label)
        try fm.createDirectory(at: labelDir.appendingPathComponent("1.0"), withIntermediateDirectories: true)
        try RollbackStore.pruneUnlisted(label: label)
        #expect(!fm.fileExists(atPath: labelDir.path))
    }

    @Test func purgeRemovesTheLabelFolderAndToleratesAbsence() throws {
        let label = uniqueLabel()
        let file = try stagedFile(label: label, contents: "v1")
        try RollbackStore.capture(label: label, installer: file, version: "1.0", type: "dmg",
                                  teamID: "ABCDE12345", source: .applied)
        try RollbackStore.purge(label: label)
        #expect(!fm.fileExists(atPath: RollbackStore.labelDirectory(for: label).path))
        try RollbackStore.purge(label: label)   // nothing there: no throw
    }
}
