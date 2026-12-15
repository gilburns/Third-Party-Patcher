//
//  LabelTrackerTests.swift
//  patcherTests
//
//  Installomator-Tracker data: parsing label_status.json (schemaVersion 2), download URL
//  checks, and when a scan uses tracker values instead of running the label.
//

import CryptoKit
import Foundation
import Testing

struct LabelTrackerTests {

    private static let labelText = """
        example)
            name="Example"
            type="dmg"
            downloadURL="https://example.com/Example.dmg"
            appNewVersion="1.2.3"
            expectedTeamID="ABCDE12345"
            ;;

        """

    /// Writes the label file to a fresh temp folder and returns its URL and SHA-256.
    private func makeLabelFile(_ text: String = labelText) throws -> (URL, String) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LabelTrackerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("example.sh")
        let data = Data(text.utf8)
        try data.write(to: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (url, hash)
    }

    /// A schemaVersion 2 record as the tracker writes it, with `overrides` applied.
    private func record(hash: String, checkedAt: Date = Date().addingTimeInterval(-1800),
                        _ overrides: [String: Any] = [:]) -> [String: Any] {
        var record: [String: Any] = [
            "label": "example", "name": "Example", "appName": "", "appNewVersion": "1.2.3",
            "timeStamp": "2026-12-01T00:00:00Z",
            "checkedAt": ISO8601DateFormatter().string(from: checkedAt),
            "status": "success", "labelSHA256": hash,
            "downloadURL": "https://example.com/Example-1.2.3.dmg",
            "expectedTeamID": "ABCDE12345", "type": "dmg",
            "appCustomVersion": "", "archiveName": "", "blockingProcesses": ["Example"],
            "CLIInstaller": "", "CLIArguments": ["--mode", "unattended"], "curlOptions": "",
            "installerTool": "", "packageID": "", "pkgName": "", "targetDir": "",
            "updateTool": "", "updateToolArguments": "", "updateToolRunAsCurrentUser": "",
            "versionKey": ""
        ]
        for (key, value) in overrides { record[key] = value }
        return record
    }

    private func entry(_ record: [String: Any]) throws -> LabelTracker.Entry {
        let file: [String: Any] = [
            "schemaVersion": 2,
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "labels": [record]
        ]
        let data = try JSONSerialization.data(withJSONObject: file)
        return try #require(LabelTracker.parse(data)?["example"])
    }

    // MARK: - Parsing

    @Test func parsesSchemaVersion2Fields() throws {
        let checked = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = try entry(record(hash: "ABC123", checkedAt: checked, [
            "appNameI386": "Example Intel.app", "appNewVersionI386": "1.2.2",
            "i386Error": "resolve failed (exit 95)", "signedURL": true, "osVersionDependent": true
        ]))
        #expect(entry.labelSHA256 == "abc123")
        #expect(entry.checkedAt == checked)
        #expect(entry.appNameI386 == "Example Intel.app")
        #expect(entry.appNewVersionI386 == "1.2.2")
        #expect(entry.i386Error == "resolve failed (exit 95)")
        #expect(entry.signedURL)
        #expect(entry.osVersionDependent)
    }

    @Test func olderBareArrayFileStillParses() throws {
        let data = try JSONSerialization.data(withJSONObject: [[
            "label": "example", "name": "Example", "appNewVersion": "1.2.3", "status": "success",
            "downloadURL": "https://example.com/Example.dmg", "type": "dmg", "expectedTeamID": "ABCDE12345"
        ]])
        let entry = try #require(LabelTracker.parse(data)?["example"])
        #expect(entry.resolved)
        #expect(entry.labelSHA256.isEmpty)
        #expect(entry.checkedAt == nil)
        #expect(entry.appNameI386 == nil)
    }

    // MARK: - Download URLs

    @Test func hostOnlyURLsAreNotDownloads() {
        #expect(!LabelTracker.isDownloadURL("https://github.com"))
        #expect(!LabelTracker.isDownloadURL("https://github.com/"))
        #expect(!LabelTracker.isDownloadURL("ftp://example.com/file.dmg"))
        #expect(!LabelTracker.isDownloadURL("/relative/path.dmg"))
        #expect(LabelTracker.isDownloadURL("https://github.com/utmapp/UTM/releases/download/v5.0/UTM.dmg"))
        #expect(LabelTracker.isDownloadURL("https://download.deon.de?action=2&product=Mac"))
    }

    @Test func hostOnlyURLIsNotResolved() throws {
        let entry = try entry(record(hash: "x", ["downloadURL": "https://github.com/"]))
        #expect(!entry.resolved)
    }

    // MARK: - Scan use

    @Test func matchingFreshEntryReplacesTheLabelRun() throws {
        let (url, hash) = try makeLabelFile()
        let output = try #require(LabelTracker.scanOutput(label: "example", labelFileURL: url,
                                                          entry: entry(record(hash: hash))))
        #expect(output["appNewVersion"] as? String == "1.2.3")
        #expect(output["downloadURL"] as? String == "https://example.com/Example-1.2.3.dmg")
        #expect(output["CLIArguments"] as? String == "--mode unattended")
        #expect(output["blockingProcesses"] as? [String] == ["Example"])
        #expect(output["resolvedVia"] as? String == "tracker")
        for key in LabelTracker.scriptOutputKeys {
            #expect(output[key] != nil, "missing \(key)")
        }
    }

    @Test func hashIsComparedCaseInsensitively() throws {
        let (url, hash) = try makeLabelFile()
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url,
                                        entry: try entry(record(hash: hash.uppercased()))) != nil)
    }

    @Test func runsLocallyWhenTheLabelFileDiffers() throws {
        let (url, _) = try makeLabelFile()
        let (_, otherHash) = try makeLabelFile(Self.labelText + "# changed\n")
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url,
                                        entry: try entry(record(hash: otherHash))) == nil)
    }

    @Test func runsLocallyWithoutAHash() throws {
        let (url, _) = try makeLabelFile()
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url,
                                        entry: try entry(record(hash: ""))) == nil)
    }

    @Test func runsLocallyWhenTheCheckIsStale() throws {
        let (url, hash) = try makeLabelFile()
        let stale = try entry(record(hash: hash, checkedAt: Date().addingTimeInterval(-7 * 3600)))
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: stale) == nil)
        let missing = try entry(record(hash: hash, ["checkedAt": ""]))
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: missing) == nil)
    }

    @Test func runsLocallyWhenTheTrackerFailed() throws {
        let (url, hash) = try makeLabelFile()
        let failed = try entry(record(hash: hash, ["status": "missing appNewVersion"]))
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: failed) == nil)
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: nil) == nil)
    }

    @Test func runsLocallyWhenValuesDependOnThisMac() throws {
        let (url, hash) = try makeLabelFile()
        let cases: [[String: Any]] = [
            ["appCustomVersion": "\t/usr/local/bin/example --version"],
            ["osVersionDependent": true],
            ["signedURL": true]
        ]
        for overrides in cases {
            let entry = try entry(record(hash: hash, overrides))
            #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: entry) == nil,
                    "\(overrides.keys.sorted())")
        }
    }

    @Test func runsLocallyWhenAnOutputKeyIsMissing() throws {
        let (url, hash) = try makeLabelFile()
        var incomplete = record(hash: hash)
        incomplete.removeValue(forKey: "packageID")
        #expect(LabelTracker.scanOutput(label: "example", labelFileURL: url,
                                        entry: try entry(incomplete)) == nil)
    }

    @Test func intelValuesApplyOnlyOnIntel() throws {
        let (url, hash) = try makeLabelFile()
        let intel = try entry(record(hash: hash, [
            "appName": "Example (Apple silicon).app", "appNameI386": "Example.app",
            "appNewVersionI386": "1.2.2", "downloadURLi386": "https://example.com/Example-1.2.2-x64.dmg"
        ]))
        let output = LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: intel)
        #if arch(x86_64)
        #expect(output?["appName"] as? String == "Example.app")
        #expect(output?["appNewVersion"] as? String == "1.2.2")
        #expect(output?["downloadURL"] as? String == "https://example.com/Example-1.2.2-x64.dmg")
        #else
        #expect(output?["appName"] as? String == "Example (Apple silicon).app")
        #expect(output?["appNewVersion"] as? String == "1.2.3")
        #expect(output?["downloadURL"] as? String == "https://example.com/Example-1.2.3.dmg")
        #endif
    }

    @Test func intelErrorBlocksOnlyIntel() throws {
        let (url, hash) = try makeLabelFile()
        let entry = try entry(record(hash: hash, ["i386Error": "resolve failed (exit 95)"]))
        let output = LabelTracker.scanOutput(label: "example", labelFileURL: url, entry: entry)
        #if arch(x86_64)
        #expect(output == nil)
        #else
        #expect(output != nil)
        #endif
    }
}
