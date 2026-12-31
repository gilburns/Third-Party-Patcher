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

    @Test func bareStarEnrolsRequiredAndOptionalOnly() {
        let prefs = Preferences(testPrefs: ["RollbackLabels": "*",
                                            "RequiredLabels": "zoom \(SelfUpdate.label)",
                                            "OptionalLabels": "slack"])
        #expect(prefs.isRollbackEnrolled("zoom"))
        #expect(prefs.isRollbackEnrolled("slack"))
        #expect(!prefs.isRollbackEnrolled("anything"))
        #expect(!prefs.isRollbackEnrolled(SelfUpdate.label))
    }

    @Test func holdListIsExactNamesDeduplicated() {
        let prefs = Preferences(testPrefs: ["RollbackHold": " zoom  slack zoom \(SelfUpdate.label) ",
                                            "RollbackMessage": "  Zoom 6.2 crashes on launch.\n"])
        #expect(prefs.rollbackHoldConfigured == ["zoom", "slack"])
        #expect(prefs.rollbackMessage == "Zoom 6.2 crashes on launch.")
        #expect(Preferences(testPrefs: [:]).rollbackHoldConfigured.isEmpty)
        #expect(Preferences(testPrefs: [:]).rollbackMessage.isEmpty)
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

// MARK: - Seeding throttle and size cap

struct RollbackSeedAndCapTests {

    private func entry(_ version: String, bytes: Int64 = 100, captured: TimeInterval = 0) -> RollbackEntry {
        RollbackEntry(version: version, file: "\(version)/App.dmg", type: "dmg", teamID: "ABCDE12345",
                      sizeBytes: bytes, sha256: "x", capturedDate: Date(timeIntervalSince1970: captured), source: .applied)
    }

    private func manifest(_ versions: [(String, Int64, TimeInterval)], held: Bool = false) -> RollbackManifest {
        var m = RollbackManifest()
        for (v, b, t) in versions { m.recordForwardInstall(entry(v, bytes: b, captured: t)) }
        if held { m.hold = RollbackHoldState(version: versions.first!.0, since: Date()) }
        return m
    }

    @Test func capPreferenceDefaultsToNoLimit() {
        #expect(Preferences(testPrefs: [:]).rollbackMaxCacheMB == 0)
        #expect(Preferences(testPrefs: ["RollbackMaxCacheMB": -5]).rollbackMaxCacheMB == 0)
        #expect(Preferences(testPrefs: ["RollbackMaxCacheMB": 2048]).rollbackMaxCacheMB == 2048)
    }

    @Test func aVersionMismatchWaitsForANewVersion() {
        let now = Date()
        let a = RollbackSeedAttempt(appNewVersion: "2.0", date: now.addingTimeInterval(-30 * 86400),
                                    reason: "vendor serves 2.1", waitForNewVersion: true)
        #expect(a.blocks(appNewVersion: "2.0", now: now))
        #expect(!a.blocks(appNewVersion: "2.1", now: now))
    }

    @Test func aFailedDownloadIsRetriedAfterADay() {
        let now = Date()
        let recent = RollbackSeedAttempt(appNewVersion: "2.0", date: now.addingTimeInterval(-3600),
                                         reason: "download failed", waitForNewVersion: false)
        let old = RollbackSeedAttempt(appNewVersion: "2.0", date: now.addingTimeInterval(-25 * 3600),
                                      reason: "download failed", waitForNewVersion: false)
        #expect(recent.blocks(appNewVersion: "2.0", now: now))
        #expect(!old.blocks(appNewVersion: "2.0", now: now))
    }

    @Test func aCaptureClearsTheSeedAttemptAndItsOwnCapMark() {
        var m = manifest([("1.0", 100, 0), ("2.0", 100, 1)])
        m.seedAttempt = RollbackSeedAttempt(appNewVersion: "2.0", date: Date(), reason: "x", waitForNewVersion: true)
        m.evictedForCap = ["2.0", "1.0"]
        m.recordForwardInstall(entry("2.0"))
        #expect(m.seedAttempt == nil)
        #expect(m.evictedForCap == ["1.0"])
        #expect(m.wasEvictedForCap("1.0"))
        #expect(!m.wasEvictedForCap("2.0"))
        m.recordForwardInstall(entry("3.0"))       // 1.0 leaves both slots
        #expect(m.evictedForCap == nil)
    }

    @Test func noPlanWithoutACapOrUnderIt() {
        let ms = ["a": manifest([("1.0", 600, 0), ("2.0", 600, 1)])]
        #expect(RollbackStore.evictionPlan(manifests: ms, latestVersions: ["a": "2.0"], capBytes: 0).isEmpty)
        #expect(RollbackStore.evictionPlan(manifests: ms, latestVersions: ["a": "2.0"], capBytes: 1200).isEmpty)
    }

    @Test func downloadableCurrentsGoFirstLargestFirst() {
        let ms = ["a": manifest([("1.0", 100, 0), ("2.0", 300, 1)]),
                  "b": manifest([("1.0", 100, 0), ("2.0", 500, 1)]),
                  "c": manifest([("1.0", 100, 0), ("2.0", 900, 1)])]       // c's latest is newer: not downloadable
        let plan = RollbackStore.evictionPlan(manifests: ms, latestVersions: ["a": "2.0", "b": "2.0", "c": "3.0"],
                                              capBytes: 1600)
        #expect(plan.map(\.label) == ["b"])
        #expect(plan.first?.version == "2.0")
    }

    @Test func redownloadableListsOnlyUnheldLatestCurrentsLargestFirst() {
        let ms = ["a": manifest([("1.0", 100, 0), ("2.0", 300, 1)]),
                  "b": manifest([("1.0", 100, 0), ("2.0", 500, 1)]),
                  "c": manifest([("1.0", 100, 0), ("2.0", 900, 1)]),               // latest is newer
                  "d": manifest([("1.0", 100, 0), ("2.0", 700, 1)], held: true)]   // held
        let list = RollbackStore.redownloadable(manifests: ms,
                                                latestVersions: ["a": "2.0", "b": "2.0", "c": "3.0", "d": "2.0"])
        #expect(list.map { "\($0.label) \($0.version)" } == ["b 2.0", "a 2.0"])
    }

    @Test func thenPreviousVersionsOldestFirst() {
        let ms = ["a": manifest([("1.0", 400, 50), ("2.0", 400, 60)]),
                  "b": manifest([("1.0", 400, 10), ("2.0", 400, 70)])]
        let plan = RollbackStore.evictionPlan(manifests: ms, latestVersions: [:], capBytes: 1200)
        #expect(plan.map { "\($0.label) \($0.version)" } == ["b 1.0"])
        let more = RollbackStore.evictionPlan(manifests: ms, latestVersions: [:], capBytes: 500)
        #expect(more.map { "\($0.label) \($0.version)" } == ["b 1.0", "a 1.0"])
    }

    @Test func heldLabelsAreNeverEvicted() {
        let ms = ["held": manifest([("1.0", 900, 0), ("2.0", 900, 1)], held: true),
                  "free": manifest([("1.0", 100, 0), ("2.0", 100, 1)])]
        let plan = RollbackStore.evictionPlan(manifests: ms, latestVersions: ["held": "2.0", "free": "2.0"],
                                              capBytes: 500)
        #expect(plan.allSatisfy { $0.label == "free" })
        #expect(plan.count == 2)              // stops short: the held label alone is over the cap
    }

    @Test func evictDeletesTheInstallerAndKeepsTheSlot() throws {
        let fm = FileManager.default
        let label = "test-\(UUID().uuidString)"
        defer { try? RollbackStore.purge(label: label) }
        for v in ["1.0", "2.0"] {
            let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("App.dmg")
            try Data(v.utf8).write(to: file)
            try RollbackStore.capture(label: label, installer: file, version: v, type: "dmg",
                                      teamID: "ABCDE12345", source: .applied)
        }
        try RollbackStore.evict(label: label, version: "1.0")

        let m = try #require(RollbackStore.manifest(for: label))
        #expect(m.previous == "1.0")
        #expect(m.previousEntry == nil)
        #expect(m.wasEvictedForCap("1.0"))
        #expect(!fm.fileExists(atPath: RollbackStore.labelDirectory(for: label).appendingPathComponent("1.0").path))
        #expect(m.rollbackTarget(installedVersion: "2.0") == nil)      // not rollback-ready any more
    }

    @Test func reclaimSpaceDeletesRedownloadableCurrentsAndSparesTheRest() throws {
        let fm = FileManager.default
        let spared = "test-\(UUID().uuidString)"
        let free = "test-\(UUID().uuidString)"
        defer { try? RollbackStore.purge(label: spared); try? RollbackStore.purge(label: free) }
        for label in [spared, free] {
            for v in ["1.0", "2.0"] {
                let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent("App.dmg")
                try Data(v.utf8).write(to: file)
                try RollbackStore.capture(label: label, installer: file, version: v, type: "dmg",
                                          teamID: "ABCDE12345", source: .applied)
            }
        }
        let latest = [spared: "2.0", free: "2.0"]
        let result = RollbackStore.reclaimSpace(disk: DiskSpace(availableBytes: 0), sparing: [spared],
                                                latestVersion: { latest[$0] }, while: { _ in true })
        #expect(result.reclaimed.map { "\($0.eviction.label) \($0.eviction.version)" } == ["\(free) 2.0"])
        #expect(result.reclaimed.allSatisfy { $0.error == nil })
        #expect(RollbackStore.manifest(for: free)?.currentEntry == nil)
        #expect(RollbackStore.manifest(for: spared)?.currentEntry != nil)

        let none = RollbackStore.reclaimSpace(disk: DiskSpace(availableBytes: 0), sparing: [],
                                              latestVersion: { latest[$0] }, while: { _ in false })
        #expect(none.reclaimed.isEmpty)
    }

    @Test func seedFailureCreatesAManifestWithNoEntries() throws {
        let label = "test-\(UUID().uuidString)"
        defer { try? RollbackStore.purge(label: label) }
        let attempt = RollbackSeedAttempt(appNewVersion: "2.0", date: Date(timeIntervalSince1970: 0),
                                          reason: "download failed", waitForNewVersion: false)
        try RollbackStore.recordSeedFailure(label: label, attempt: attempt)
        let m = try #require(RollbackStore.manifest(for: label))
        #expect(m.seedAttempt == attempt)
        #expect(m.entries.isEmpty)
        #expect(try RollbackStore.pruneUnlisted(label: label).isEmpty)   // a bare manifest survives upkeep
    }
}

// MARK: - Rollback decision and hold

struct RollbackHoldTests {

    private func entry(_ version: String) -> RollbackEntry {
        RollbackEntry(version: version, file: "\(version)/App.dmg", type: "dmg", teamID: "ABCDE12345",
                      sizeBytes: 100, sha256: "x", capturedDate: Date(timeIntervalSince1970: 0), source: .applied)
    }

    /// current 2.0, previous 1.0, both kept.
    private func twoSlots() -> RollbackManifest {
        var m = RollbackManifest()
        _ = m.recordForwardInstall(entry("1.0"))
        _ = m.recordForwardInstall(entry("2.0"))
        return m
    }

    @Test func atCurrentRollsBackToPrevious() {
        #expect(twoSlots().rollbackDecision(installedVersion: "2.0") == .rollBack(entry("1.0"), drift: false))
    }

    @Test func alreadyAtPreviousWithoutAHoldJustRecordsIt() {
        #expect(twoSlots().rollbackDecision(installedVersion: "1.0") == .alreadyAtPrevious("1.0"))
    }

    @Test func changedOutsidePatcherGoesToCurrent() {
        #expect(twoSlots().rollbackDecision(installedVersion: "2.5") == .rollBack(entry("2.0"), drift: false))
    }

    @Test func heldAtItsVersionDoesNothing() {
        var m = twoSlots()
        m.hold = RollbackHoldState(version: "1.0", since: Date())
        #expect(m.rollbackDecision(installedVersion: "1.0") == .holding)
    }

    @Test func driftWhileHeldGoesBackToTheHeldVersion() {
        var m = twoSlots()
        m.hold = RollbackHoldState(version: "1.0", since: Date())
        // The app updated itself to 2.0 (current): the slots alone would pick 1.0 too, but
        // to 2.5 they'd pick current 2.0. The hold pins 1.0 either way.
        #expect(m.rollbackDecision(installedVersion: "2.0") == .rollBack(entry("1.0"), drift: true))
        #expect(m.rollbackDecision(installedVersion: "2.5") == .rollBack(entry("1.0"), drift: true))
    }

    @Test func notReadyWithoutAPreviousInstaller() {
        var seeded = RollbackManifest()
        _ = seeded.recordForwardInstall(entry("2.0"))
        guard case .notReady = seeded.rollbackDecision(installedVersion: "2.0") else {
            Issue.record("expected notReady"); return
        }
        var evicted = twoSlots()
        evicted.entries.removeAll { $0.version == "1.0" }
        guard case .notReady(let why) = evicted.rollbackDecision(installedVersion: "2.0") else {
            Issue.record("expected notReady"); return
        }
        #expect(why.contains("1.0"))
        #expect(RollbackManifest().rollbackDecision(installedVersion: "2.0") == .notReady("no installer is kept"))
    }

    @Test func givingUpBlocksOnlyThatTarget() {
        var m = twoSlots()
        m.rollbackAttempt = RollbackAttempt(version: "1.0", failures: 3, lastDate: Date(), gaveUp: true)
        #expect(m.rollbackDecision(installedVersion: "2.0") == .gaveUp(version: "1.0", failures: 3))
        // A different target (the app moved off both slots) is tried.
        #expect(m.rollbackDecision(installedVersion: "2.5") == .rollBack(entry("2.0"), drift: false))
        m.rollbackAttempt?.gaveUp = false
        #expect(m.rollbackDecision(installedVersion: "2.0") == .rollBack(entry("1.0"), drift: false))
    }

    @Test func holdMakesTheCapPlanSkipTheLabel() {
        var m = twoSlots()
        m.hold = RollbackHoldState(version: "1.0", since: Date())
        #expect(RollbackStore.evictionPlan(manifests: ["a": m], latestVersions: ["a": "2.0"], capBytes: 1).isEmpty)
    }

    @Test func failuresCountUpToGivingUpAndHoldClearsThem() throws {
        let label = "test-\(UUID().uuidString)"
        defer { try? RollbackStore.purge(label: label) }

        var a = try RollbackStore.recordRollbackFailure(label: label, version: "1.0", threshold: 2)
        #expect(a.failures == 1 && !a.gaveUp)
        a = try RollbackStore.recordRollbackFailure(label: label, version: "1.0", threshold: 2)
        #expect(a.failures == 2 && a.gaveUp)
        // A different target starts over.
        a = try RollbackStore.recordRollbackFailure(label: label, version: "0.9", threshold: 2)
        #expect(a.failures == 1 && a.version == "0.9")

        try RollbackStore.setHold(label: label, version: "0.9", date: Date(timeIntervalSince1970: 5))
        var m = try #require(RollbackStore.manifest(for: label))
        #expect(m.hold == RollbackHoldState(version: "0.9", since: Date(timeIntervalSince1970: 5)))
        #expect(m.rollbackAttempt == nil)
        #expect(RollbackStore.heldLabels().contains(label))

        #expect(try RollbackStore.clearHold(label: label)?.version == "0.9")
        m = try #require(RollbackStore.manifest(for: label))
        #expect(m.hold == nil)
        #expect(!RollbackStore.heldLabels().contains(label))
        #expect(try RollbackStore.clearHold(label: label) == nil)
    }

    @Test func removeEntryDeletesTheFileWithoutMarkingIt() throws {
        let label = "test-\(UUID().uuidString)"
        defer { try? RollbackStore.purge(label: label) }
        let fm = FileManager.default
        let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("App.dmg")
        try Data("1".utf8).write(to: file)
        try RollbackStore.capture(label: label, installer: file, version: "1.0", type: "dmg",
                                  teamID: "ABCDE12345", source: .applied)
        let kept = try #require(RollbackStore.manifest(for: label)?.currentEntry)
        #expect(fm.fileExists(atPath: RollbackStore.fileURL(of: kept, label: label).path))

        try RollbackStore.removeEntry(label: label, version: "1.0")
        let m = try #require(RollbackStore.manifest(for: label))
        #expect(m.entries.isEmpty)
        #expect(!m.wasEvictedForCap("1.0"))
        #expect(!fm.fileExists(atPath: RollbackStore.fileURL(of: kept, label: label).path))
    }
}

struct RollbackDialogTextTests {
    /// The plural form only (the singular comes from PatcherNotifier.app's catalog, which
    /// tests can't rely on being installed).
    @Test func rollbackPromptText() {
        #expect(DialogText.rollingBack(count: 2).text == "Your IT team is rolling back **2 apps** to the version you had before.")
        #expect(DialogText.rollBackNow.text == "Roll Back Now")
        #expect(DialogText.rollbackPanel.text.hasPrefix("**Why a rollback?**\n"))
    }
}

// MARK: - Release re-apply (requires PATCHER_DATA_DIR)

struct RollbackReleaseTests {

    private let fm = FileManager.default

    /// A label with 1.0 (previous) and 2.0 (current) kept, no Team ID so the check is skipped.
    private func keptLabel() throws -> String {
        let label = "test-\(UUID().uuidString)"
        let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for version in ["1.0", "2.0"] {
            let url = dir.appendingPathComponent("App.dmg")
            try Data("v\(version)".utf8).write(to: url)
            try RollbackStore.capture(label: label, installer: url, version: version, type: "dmg",
                                      teamID: "", source: .applied)
        }
        return label
    }

    private func cleanUp(_ label: String) {
        try? RollbackStore.purge(label: label)
        try? fm.removeItem(at: StagedCache.labelDirectory(for: label))
    }

    private func plist(latest: String, type: String = "dmg", status: String = "updateRequired") -> [String: Any] {
        ["appNewVersion": latest, "downloadURL": "https://example.com/App-\(latest).dmg",
         "type": type, "updateStatus": status, "installedVersion": "1.0"]
    }

    @Test func latestIsTheKeptVersionSoItIsStagedWithoutADownload() throws {
        let label = try keptLabel()
        defer { cleanUp(label) }

        restageKeptVersionOnRelease(label: label, plist: plist(latest: "2.0"))

        #expect(StagedCache.isStaged(label: label, appNewVersion: "2.0",
                                     downloadURL: "https://example.com/App-2.0.dmg"))
        let staged = try #require(StagedCache.entry(for: label))
        #expect(try String(contentsOf: staged.file, encoding: .utf8) == "v2.0")
        // Cloned, not moved: the store still keeps 2.0.
        let entry = try #require(RollbackStore.manifest(for: label)?.currentEntry)
        #expect(fm.fileExists(atPath: RollbackStore.fileURL(of: entry, label: label).path))
    }

    @Test func aNewerLatestIsLeftForStage() throws {
        let label = try keptLabel()
        defer { cleanUp(label) }
        restageKeptVersionOnRelease(label: label, plist: plist(latest: "3.0"))
        #expect(StagedCache.entry(for: label) == nil)
    }

    @Test func aKeptFileOfAnotherTypeIsNotStaged() throws {
        let label = try keptLabel()
        defer { cleanUp(label) }
        restageKeptVersionOnRelease(label: label, plist: plist(latest: "2.0", type: "zip"))
        #expect(StagedCache.entry(for: label) == nil)
    }

    @Test func nothingIsStagedWhenNoUpdateIsNeeded() throws {
        let label = try keptLabel()
        defer { cleanUp(label) }
        restageKeptVersionOnRelease(label: label, plist: plist(latest: "2.0", status: "upToDate"))
        #expect(StagedCache.entry(for: label) == nil)
    }
}

// MARK: - Rollback status rows (reporting)

struct RollbackStatusRowTests {

    private func entry(_ version: String, source: RollbackSource = .applied) -> RollbackEntry {
        RollbackEntry(version: version, file: "\(version)/App.dmg", type: "dmg", teamID: "ABCDE12345",
                      sizeBytes: 100, sha256: "x", capturedDate: Date(timeIntervalSince1970: 0), source: source)
    }

    private func twoSlots() -> RollbackManifest {
        var m = RollbackManifest()
        _ = m.recordForwardInstall(entry("1.0", source: .bundle))
        _ = m.recordForwardInstall(entry("2.0"))
        return m
    }

    private func plist(installed: String = "2.0", latest: String = "2.0", type: String = "dmg") -> [String: Any] {
        ["installedVersion": installed, "appNewVersion": latest, "type": type]
    }

    private func make(plist: [String: Any]? = nil, manifest: RollbackManifest?,
                      enrolled: Bool = true, inHoldList: Bool = false) -> RollbackStatusRow {
        RollbackStatusRow.make(label: "app", plist: plist, manifest: manifest,
                               enrolled: enrolled, inHoldList: inHoldList)
    }

    @Test func atCurrentWithAPreviousIsReady() {
        let row = make(plist: plist(), manifest: twoSlots())
        #expect(row.state == .ready)
        #expect(row.note == "rolls back to 1.0")
        #expect(row.storeBytes == 200)
        #expect(row.previous?.source == .bundle)
    }

    @Test func inTheHoldListSaysItRollsBackNextCycle() {
        let row = make(plist: plist(), manifest: twoSlots(), inHoldList: true)
        #expect(row.state == .ready)
        #expect(row.note.contains("on the next cycle"))
    }

    @Test func seededOnlyIsNotReady() {
        var m = RollbackManifest()
        _ = m.recordForwardInstall(entry("2.0", source: .seeded))
        let row = make(plist: plist(), manifest: m)
        #expect(row.state == .notReady)
        #expect(row.note == "no previous version is kept yet")
    }

    @Test func noStoreOrNotInstalledIsNotReady() {
        #expect(make(plist: plist(), manifest: nil).note == "no installer is kept yet")
        #expect(make(plist: nil, manifest: twoSlots()).note == "not installed")
        #expect(make(plist: nil, manifest: nil, inHoldList: true).note == "in RollbackHold but not installed")
    }

    @Test func heldShowsTheHoldAndNotesDriftAndRelease() {
        var m = twoSlots()
        m.hold = RollbackHoldState(version: "1.0", since: Date())
        let held = make(plist: plist(installed: "1.0", latest: "3.0"), manifest: m, inHoldList: true)
        #expect(held.state == .held)
        #expect(held.hold?.version == "1.0")
        #expect(held.latestVersion == "3.0")
        #expect(held.note.isEmpty)

        let drifted = make(plist: plist(installed: "3.0"), manifest: m, inHoldList: true)
        #expect(drifted.note.contains("not the held version"))

        let leaving = make(plist: plist(installed: "1.0"), manifest: m, inHoldList: false)
        #expect(leaving.state == .held)
        #expect(leaving.note.contains("released on the next cycle"))
    }

    @Test func gaveUpIsFailed() {
        var m = twoSlots()
        m.rollbackAttempt = RollbackAttempt(version: "1.0", failures: 3, lastDate: Date(), gaveUp: true)
        let row = make(plist: plist(), manifest: m, inHoldList: true)
        #expect(row.state == .failed)
        #expect(row.note.contains("failed 3 time(s)"))
    }

    @Test func pkgLabelsAreIneligible() {
        let row = make(plist: plist(type: "pkg"), manifest: nil)
        #expect(row.state == .ineligible)
        #expect(!row.note.isEmpty)
    }

    @Test func noLongerEnrolledIsNotReady() {
        let row = make(plist: plist(), manifest: twoSlots(), enrolled: false)
        #expect(row.state == .notReady)
        #expect(row.note.contains("no longer in RollbackLabels"))
    }

    @Test func totalsCountEachState() {
        var held = twoSlots()
        held.hold = RollbackHoldState(version: "1.0", since: Date())
        let report = RollbackStatusReport(rows: [
            make(plist: plist(), manifest: twoSlots()),
            make(plist: plist(installed: "1.0"), manifest: held, inHoldList: true),
            make(plist: plist(), manifest: nil),
        ], storeBytes: 400, capMB: 1000)
        #expect(report.enrolledCount == 3)
        #expect(report.readyLabels == ["app"])
        #expect(report.heldLabels == ["app"])
        let totals = report.totalsObject()
        #expect(totals["storeBytes"] as? Int64 == 400)
        #expect(totals["maxCacheMB"] as? Int == 1000)
    }
}

// MARK: - Rollback history events (requires PATCHER_DATA_DIR)

struct RollbackHistoryTests {

    @Test func repeatsAreSkippedOnlyWhenAsked() throws {
        let label = "test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: StagedCache.labelDirectory(for: label)) }
        let type = LabelHistoryEvent.EventType.rollbackSeedFailed
        recordRollbackEvent(label: label, type: type, version: "2.0", detail: "download failed", skipIfRepeat: true)
        recordRollbackEvent(label: label, type: type, version: "2.0", detail: "download failed", skipIfRepeat: true)
        recordRollbackEvent(label: label, type: type, version: "2.0", detail: "Team ID verification failed", skipIfRepeat: true)
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.heldVersionDrift,
                            version: "1.0", fromVersion: "1.0", toVersion: "2.0")
        recordRollbackEvent(label: label, type: LabelHistoryEvent.EventType.heldVersionDrift,
                            version: "1.0", fromVersion: "1.0", toVersion: "2.0")
        let events = try #require(LabelHistory.load(label: label)).events
        #expect(events.filter { $0.type == type }.map(\.detail) == ["download failed", "Team ID verification failed"])
        #expect(events.filter { $0.type == LabelHistoryEvent.EventType.heldVersionDrift }.count == 2)
    }

    @Test func historyWrittenBeforeDetailStillDecodes() throws {
        let json = #"{"type":"applied","date":"2026-01-01T00:00:00Z","fromVersion":"1.0","toVersion":"2.0"}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let event = try d.decode(LabelHistoryEvent.self, from: Data(json.utf8))
        #expect(event.detail == nil)
        #expect(event.toVersion == "2.0")
    }

    @Test func webhookLogWrittenBeforeRollbacksStillDecodes() throws {
        let json = #"{"logVersion":1,"periodStart":"x","lastUpdated":"x","stageFailures":[],"applyResults":[]}"#
        let log = try JSONDecoder().decode(WebhookReportLog.self, from: Data(json.utf8))
        #expect(log.rollbacks == nil)
        #expect(log.isEmpty)
    }
}
