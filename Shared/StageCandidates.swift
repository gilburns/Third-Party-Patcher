//
//  StageCandidates.swift
//  Third Party Patcher
//
//  Discovered updates the stage phase would actually try to download. PatcherMenu
//  counts these as "updates found", and the scheduler uses them to decide whether
//  anything is waiting to download (catch-up stage runs, the metered clock and the
//  low-disk-space notice), so the two agree.
//

import Foundation

nonisolated enum StageCandidates {

    /// Labels that need updating with no staged file yet, minus those stage skips:
    /// stage-broken labels, versions that failed to install too many times, apps found
    /// only in home folders when IgnoreAppsInHomeFolder is on, and labels in the
    /// version-mismatch throttle window. Each comes with its discovered plist.
    static func load(prefs: Preferences, staged: Set<String>,
                     now: Date = Date()) -> [(label: String, plist: [String: Any])] {
        let fm = FileManager.default
        guard let plists = try? fm.contentsOfDirectory(
            at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil
        ) else { return [] }

        let exclusions = Exclusions.load()
        let ignoreHomeFolder = prefs.ignoreAppsInHomeFolder
        let throttleDays = prefs.versionMismatchThrottleDays

        var result: [(label: String, plist: [String: Any])] = []
        for url in plists where url.pathExtension == "plist" {
            let label = url.deletingPathExtension().lastPathComponent
            guard !staged.contains(label), !exclusions.stageBroken.contains(label),
                  let data = try? Data(contentsOf: url),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  dict["updateStatus"] as? String == "updateRequired"
            else { continue }

            if ignoreHomeFolder,
               let foundInstalls = dict["foundInstalls"] as? [[String: Any]],
               !foundInstalls.isEmpty,
               foundInstalls.allSatisfy({ ($0["path"] as? String ?? "").hasPrefix("/Users/") }) {
                continue
            }

            let available = dict["appNewVersion"] as? String ?? ""
            if isVersionMismatchThrottled(label: label, appNewVersion: available,
                                          intervalDays: throttleDays, now: now) {
                continue
            }
            if let broken = exclusions.applyBroken[label], available == broken || available.isEmpty {
                continue
            }
            result.append((label, dict))
        }
        return result
    }

    /// The labels from `load`.
    static func labels(prefs: Preferences, staged: Set<String>) -> Set<String> {
        Set(load(prefs: prefs, staged: staged).map(\.label))
    }

    /// True while the label is in its version-mismatch throttle window: checked up to
    /// date within `intervalDays`, at the same appNewVersion.
    static func isVersionMismatchThrottled(label: String, appNewVersion: String,
                                           intervalDays: Int, now: Date = Date()) -> Bool {
        let metadataURL = AppConstants.patcherCacheFolderURL
            .appendingPathComponent(label)
            .appendingPathComponent("metadata.json")
        guard let data = try? Data(contentsOf: metadataURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = json["lastCheckedUpToDateTimestamp"] as? String
        else { return false }
        if !appNewVersion.isEmpty,
           let throttledAt = json["throttledAtAppNewVersion"] as? String,
           throttledAt != appNewVersion {
            return false
        }
        guard let lastChecked = ISO8601DateFormatter().date(from: timestamp) else { return false }
        let days = Calendar.current.dateComponents([.day], from: lastChecked, to: now).day ?? Int.max
        return days < intervalDays
    }

    /// Stage exclusions recorded in config.json.
    private struct Exclusions {
        let stageBroken: Set<String>
        let applyBroken: [String: String]

        static func load() -> Exclusions {
            guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return Exclusions(stageBroken: [], applyBroken: [:]) }
            return Exclusions(stageBroken: Set(config["stageBrokenLabels"] as? [String] ?? []),
                              applyBroken: config["applyBrokenVersions"] as? [String: String] ?? [:])
        }
    }
}
