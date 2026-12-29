//
//  LabelManifestTests.swift
//  patcherTests
//

import Foundation
import Testing

struct LabelManifestTests {

    private func manifest(_ labels: [String: String], managed: String = "", enabled: Bool = true,
                          version: String = "v1") -> LabelManifest {
        LabelManifest(managedVersion: managed, installomatorLabelsEnabled: enabled,
                      labelsVersion: version, labels: labels)
    }

    private func plan(_ previous: LabelManifest?, _ current: [String: String], managed: String = "",
                      enabled: Bool = true, brokenListVersion: String = "v1") -> LabelManifest.Plan {
        LabelManifest.plan(previous: previous, current: current, managedVersion: managed,
                           installomatorLabelsEnabled: enabled, brokenListVersion: brokenListVersion)
    }

    @Test func findsAddedChangedAndRemovedLabels() {
        let previous = manifest(["kept": "1", "edited": "2", "gone": "3"])
        #expect(plan(previous, ["kept": "1", "edited": "9", "new": "4"])
                == .changes(added: ["new"], changed: ["edited"], removed: ["gone"]))
    }

    @Test func nothingChanged() {
        #expect(plan(manifest(["a": "1"]), ["a": "1"]) == .changes(added: [], changed: [], removed: []))
    }

    @Test func fullScanWithoutAPreviousManifest() {
        guard case .fullScan = plan(nil, ["a": "1"]) else { Issue.record("expected a full scan"); return }
    }

    @Test func fullScanWhenManagedLabelsVersionChanges() {
        guard case .fullScan = plan(manifest(["a": "1"], managed: "1"), ["a": "1"], managed: "2") else {
            Issue.record("expected a full scan"); return
        }
    }

    @Test func fullScanWhenInstallomatorLabelsAreToggled() {
        guard case .fullScan = plan(manifest(["a": "1"]), ["a": "1"], enabled: false) else {
            Issue.record("expected a full scan"); return
        }
    }

    @Test func fullScanWhenTheBrokenListBelongsToOtherLabels() {
        guard case .fullScan = plan(manifest(["a": "1"]), ["a": "1"], brokenListVersion: "v0") else {
            Issue.record("expected a full scan"); return
        }
    }

    // MARK: - Carrying broken labels over

    private func carried(version: String = "v2", manifest m: LabelManifest?, current: [String: String],
                         managed: String = "", enabled: Bool = true) -> Set<String> {
        LabelManifest.carriedBrokenLabels(["broken", "fixed"], brokenListVersion: "v1", currentVersion: version,
                                          manifest: m, managedVersion: managed,
                                          installomatorLabelsEnabled: enabled, currentHash: { current[$0] })
    }

    @Test func sameVersionCarriesEveryBrokenLabel() {
        #expect(carried(version: "v1", manifest: nil, current: [:]) == ["broken", "fixed"])
    }

    @Test func newVersionCarriesOnlyUnchangedLabels() {
        let m = manifest(["broken": "1", "fixed": "2"])
        #expect(carried(manifest: m, current: ["broken": "1", "fixed": "9"]) == ["broken"])
    }

    @Test func newVersionWithoutAUsableManifestCarriesNothing() {
        let current = ["broken": "1", "fixed": "2"]
        #expect(carried(manifest: nil, current: current).isEmpty)
        #expect(carried(manifest: manifest(current, version: "v0"), current: current).isEmpty)
        #expect(carried(manifest: manifest(current, managed: "1"), current: current, managed: "2").isEmpty)
        #expect(carried(manifest: manifest(current), current: current, enabled: false).isEmpty)
    }

    @Test func labelsMissingFromTheManifestOrDiskAreNotCarried() {
        #expect(carried(manifest: manifest(["broken": "1"]), current: ["fixed": "2"]).isEmpty)
    }

    @Test func hashesLabelFiles() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LabelManifestTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("foo.sh")
        try Data("foo\n".utf8).write(to: file)
        let missing = folder.appendingPathComponent("missing.sh")
        #expect(LabelManifest.hashes(of: [file, missing])
                == ["foo": "b5bb9d8014a0f9b1d61e21e796d78dccdf1352f23cd32812f4850b878ae4944c"])
    }

    @Test func roundTripsThroughJSON() throws {
        let original = manifest(["a": "1", "b": "2"], managed: "m", version: "2026-12-20 (1a79e62)")
        let decoded = try JSONDecoder().decode(LabelManifest.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }
}
