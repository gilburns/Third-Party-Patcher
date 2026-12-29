//
//  LabelManifest.swift
//  patcher
//
//  The label files a scan ran against, so a later scan can run only what changed.
//

import CryptoKit
import Foundation

/// Every label file a scan saw — Installomator labels with managed labels laid over
/// them, as `buildLabelFileList` returns them — keyed by label, with each file's SHA-256.
///
/// Each scan saves one. `patcher scan --changed-labels` compares the saved manifest with
/// the label files now on disk and runs only the labels that were added or changed.
struct LabelManifest: Codable, Equatable {
    /// Managed labels Version.txt at the time: a new one asks for every broken label to be
    /// retried (see Managed Labels), which takes a full scan.
    var managedVersion: String
    var installomatorLabelsEnabled: Bool
    /// `lastScanFullInstallomatorVersion` written by the same scan: the version its broken
    /// list belongs to.
    var labelsVersion: String
    var labels: [String: String]

    /// What a changed-labels scan has to do, or why it can't.
    enum Plan: Equatable {
        case changes(added: Set<String>, changed: Set<String>, removed: Set<String>)
        case fullScan(String)
    }

    /// Label → SHA-256 of each file. Unreadable files are left out, so they count as added
    /// next time and get scanned.
    static func hashes(of files: [URL]) -> [String: String] {
        var labels: [String: String] = [:]
        for url in files {
            guard let data = try? Data(contentsOf: url) else { continue }
            labels[url.deletingPathExtension().lastPathComponent] =
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return labels
    }

    /// The plan for scanning only what changed since `previous` was saved.
    /// - Parameter brokenListVersion: `lastScanFullInstallomatorVersion` now. When another
    ///   scan has written it since `previous`, the broken list doesn't match `previous`.
    static func plan(previous: LabelManifest?, current: [String: String], managedVersion: String,
                     installomatorLabelsEnabled: Bool, brokenListVersion: String) -> Plan {
        guard let previous else { return .fullScan("no record of the labels the last scan used") }
        guard previous.installomatorLabelsEnabled == installomatorLabelsEnabled else {
            return .fullScan("InstallomatorLabelsDisable changed")
        }
        guard previous.managedVersion == managedVersion else {
            return .fullScan("managed labels version changed (\(previous.managedVersion.isEmpty ? "none" : previous.managedVersion) → \(managedVersion.isEmpty ? "none" : managedVersion))")
        }
        guard previous.labelsVersion == brokenListVersion else {
            return .fullScan("the broken label list doesn't match the last scan's labels")
        }
        let before = Set(previous.labels.keys), now = Set(current.keys)
        let changed = before.intersection(now).filter { previous.labels[$0] != current[$0] }
        return .changes(added: now.subtracting(before), changed: changed, removed: before.subtracting(now))
    }

    static func load() -> LabelManifest? {
        guard let data = try? Data(contentsOf: AppConstants.scanLabelManifestFileURL) else { return nil }
        return try? JSONDecoder().decode(LabelManifest.self, from: data)
    }

    func save() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(self).write(to: AppConstants.scanLabelManifestFileURL, options: .atomic)
        } catch {
            Logger.log("⚠️ Couldn't save the scan's label manifest: \(error.localizedDescription) — the next label update scans every label")
        }
    }
}
