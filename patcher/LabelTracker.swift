//
//  LabelTracker.swift
//  patcher
//
//  Installomator-Tracker data: used in place of running a label during scans, and as a
//  fallback for labels that fail to resolve locally.
//

import CryptoKit
import Foundation

/// Reads Installomator-Tracker's `label_status.json` — the values its hourly GitHub Actions
/// run resolved for every Installomator label — and uses them two ways:
///
/// - Scans use them instead of running a label when the tracker resolved the very same label
///   file (matching `labelSHA256`) within the last few hours, and nothing about the label
///   depends on this Mac (see `scanOutput`).
/// - A label that fails to resolve locally falls back to them (see `fallbackOutput`).
///
/// Tracker values are a hint, not a trust decision: staging still verifies every download
/// against the label's Team ID and extracts the real version from it.
enum LabelTracker {

    struct Entry {
        let label: String
        let name: String
        let type: String
        let expectedTeamID: String
        let appNewVersion: String
        let downloadURL: String
        let downloadURLi386: String
        let status: String
        let timeStamp: String
        // schemaVersion 2 fields; empty, nil or false in older tracker files.
        let checkedAt: Date?
        let labelSHA256: String
        let appNameI386: String?
        let appNewVersionI386: String
        let i386Error: String
        let signedURL: Bool
        let osVersionDependent: Bool
        /// The label's full record, for building script output from it.
        let raw: [String: Any]

        /// The tracker resolved this label to a version and an absolute http(s) URL.
        /// http is fine here: every download is upgraded to https (see httpsUpgraded).
        var resolved: Bool {
            guard status == "success", !appNewVersion.isEmpty else { return false }
            return LabelTracker.isDownloadURL(downloadURL)
        }
    }

    /// True for an absolute http(s) URL that names something on its host. A bare host
    /// ("https://github.com/") is never a download: older tracker files carry them for
    /// labels whose downloadURLFromGit lookup came back empty.
    static func isDownloadURL(_ string: String) -> Bool {
        guard let components = URLComponents(string: string),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              !(components.host ?? "").isEmpty else { return false }
        return !["", "/"].contains(components.path) || components.query != nil
    }

    /// Keys every label run outputs and processScriptData requires.
    static let scriptOutputKeys = [
        "appCustomVersion", "appName", "appNewVersion", "archiveName", "blockingProcesses",
        "CLIArguments", "CLIInstaller", "curlOptions", "downloadURL", "expectedTeamID",
        "installerTool", "label", "name", "packageID", "pkgName", "targetDir", "timeStamp",
        "type", "updateTool", "updateToolArguments", "updateToolRunAsCurrentUser", "versionKey"
    ]

    /// Tracker files whose `generatedAt` is older than this are ignored as stale.
    private static let maxGeneratedAge: TimeInterval = 48 * 3600
    /// Scans use a label's tracker values only if the tracker resolved it this recently.
    /// The tracker runs hourly, so this allows for a few missed runs.
    private static let maxCheckedAge: TimeInterval = 6 * 3600
    /// A cached copy is used when the tracker can't be reached, if fetched within this window.
    private static let maxCacheAge: TimeInterval = 24 * 3600

    private static let download = CachedDownload(
        what: "Installomator-Tracker data",
        cacheURL: AppConstants.labelTrackerCacheFileURL,
        cacheMetaURL: AppConstants.patcherConfigFolderURL.appendingPathComponent("label_tracker_meta.plist"),
        maxCacheAge: maxCacheAge)

    /// Entries keyed by label, loaded on first use (once per process). Nil when both the
    /// fallback and scan use are disabled, or no usable tracker data could be loaded.
    private static let entries: [String: Entry]? = load()

    private static let fallbackEnabled = Preferences().labelTrackerFallbackEnabled
    private static let scanEnabled = Preferences().labelTrackerScanEnabled

    // MARK: - Queries

    /// Loads (downloads or revalidates) the tracker data now rather than at the first
    /// failing label, so every full scan leaves a fresh cached copy for Available
    /// Software's default catalog on Macs with no preferences configured.
    static func preload() {
        _ = entries
    }

    /// The tracker's entry for a label, when the tracker currently resolves it.
    static func resolvedEntry(for label: String) -> Entry? {
        guard let entry = entries?[label], entry.resolved else { return nil }
        return entry
    }

    /// True when a label on the broken list should be retried instead of skipped: the
    /// tracker currently resolves it, so its local failure may have been transient.
    /// Never true for managed labels or when the fallback is disabled.
    static func shouldRetryBrokenLabel(_ label: String) -> Bool {
        guard fallbackEnabled else { return false }
        let managed = AppConstants.managedLabelsFolderURL.appendingPathComponent("\(label).sh")
        guard !FileManager.default.fileExists(atPath: managed.path) else { return false }
        return resolvedEntry(for: label) != nil
    }

    // MARK: - Scans

    /// Returns label output built from tracker values, to use instead of running the label,
    /// or nil when the label must run locally. Logs why when it must.
    ///
    /// Used only when the tracker resolved this exact label file — its SHA-256 matches the
    /// local file, which also covers managed labels and labels from another GitHub repo —
    /// successfully, within `maxCheckedAge`, and the values can't depend on this Mac:
    /// - no appCustomVersion: it detects the installed version, so it must run here
    /// - no macOS version check: the tracker resolves as the newest macOS
    /// - no expiring signed download URL
    /// - on Intel, the tracker's Intel pass succeeded
    static func scanOutput(label: String, labelFileURL: URL) -> [String: Any]? {
        guard scanEnabled, let entries else { return nil }
        return scanOutput(label: label, labelFileURL: labelFileURL, entry: entries[label])
    }

    /// The decision behind scanOutput(label:labelFileURL:), for a given entry and time.
    static func scanOutput(label: String, labelFileURL: URL, entry: Entry?,
                           now: Date = Date()) -> [String: Any]? {
        func runLocally(_ reason: String) -> [String: Any]? {
            Logger.log("ℹ️ \(label): running the label locally — \(reason)")
            return nil
        }

        guard let entry else { return runLocally("not in Installomator-Tracker data") }
        guard entry.status == "success" else { return runLocally("Installomator-Tracker status: \(entry.status)") }
        guard !entry.labelSHA256.isEmpty else { return runLocally("Installomator-Tracker data has no label hash") }
        guard let localHash = sha256(of: labelFileURL) else { return runLocally("could not read the label file") }
        guard localHash == entry.labelSHA256 else { return runLocally("label file differs from Installomator-Tracker's copy") }
        guard let checkedAt = entry.checkedAt else { return runLocally("Installomator-Tracker has no recent check") }
        let age = now.timeIntervalSince(checkedAt)
        guard age < maxCheckedAge else {
            return runLocally("Installomator-Tracker last resolved it \(ISO8601DateFormatter().string(from: checkedAt))")
        }
        guard ((entry.raw["appCustomVersion"] as? String) ?? "").isEmpty else {
            return runLocally("uses appCustomVersion to detect the installed version")
        }
        guard !entry.osVersionDependent else { return runLocally("checks the macOS version") }
        guard !entry.signedURL else { return runLocally("download URL is signed and expires") }

        var appName = entry.raw["appName"] as? String
        var appNewVersion = entry.appNewVersion
        var downloadURL = entry.downloadURL
        #if arch(x86_64)
        guard entry.i386Error.isEmpty else {
            return runLocally("Installomator-Tracker could not resolve it for Intel (\(entry.i386Error))")
        }
        if let i386 = entry.appNameI386 { appName = i386 }
        if !entry.appNewVersionI386.isEmpty { appNewVersion = entry.appNewVersionI386 }
        if !entry.downloadURLi386.isEmpty { downloadURL = entry.downloadURLi386 }
        #endif
        guard !appNewVersion.isEmpty, isDownloadURL(downloadURL) else {
            return runLocally("Installomator-Tracker values are incomplete")
        }

        // Build the same dictionary process_label.sh outputs. The tracker keeps CLIArguments
        // as an array; the local script passes "$CLIArguments", which zsh joins with spaces.
        var output: [String: Any] = [:]
        for key in scriptOutputKeys {
            switch (key, entry.raw[key]) {
            case ("blockingProcesses", let value as [String]):
                output[key] = value
            case ("blockingProcesses", let value as String):
                output[key] = value.isEmpty ? [] : [value]
            case (_, let value as [String]):
                output[key] = value.joined(separator: " ")
            case (_, let value as String):
                output[key] = value
            default:
                return runLocally("Installomator-Tracker entry has no \(key)")
            }
        }
        output["appName"] = appName ?? ""
        output["appNewVersion"] = appNewVersion
        output["downloadURL"] = downloadURL
        output["timeStamp"] = ISO8601DateFormatter().string(from: now)
        output["resolvedVia"] = "tracker"
        output["trackerTimeStamp"] = ISO8601DateFormatter().string(from: checkedAt)

        Logger.log("🛰️ \(label): using Installomator-Tracker values checked \(Int(age / 60)) min ago — \(appNewVersion) (\(downloadURL))")
        return output
    }

    /// Hex SHA-256 of a file's contents, or nil if it can't be read.
    private static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Fallback

    /// Returns label output built from tracker values for a label that failed locally,
    /// or nil when the fallback doesn't apply.
    ///
    /// Applies only when the failure looks transient or external:
    /// - the run timed out (base values come from the label's last Discovered/Scanned plist), or
    /// - the run produced JSON with name, type and expectedTeamID but no downloadURL.
    ///
    /// A label that exited without output (e.g. cleanupAndExit for an unsupported OS) stopped
    /// on purpose and never falls back. Neither do managed labels, which may pin a version.
    static func fallbackOutput(label: String, labelFileURL: URL,
                               result: ZshScriptRunner.ScriptResult,
                               localOutput: [String: Any]?) -> [String: Any]? {
        guard fallbackEnabled else { return nil }

        if labelFileURL.path.hasPrefix(AppConstants.managedLabelsFolderURL.path) {
            Logger.log("ℹ️ \(label) is a managed label — Installomator-Tracker fallback not used")
            return nil
        }

        var base: [String: Any]
        if let localOutput {
            let identity = ["name", "type", "expectedTeamID"]
            guard identity.allSatisfy({ !((localOutput[$0] as? String) ?? "").isEmpty }),
                  ((localOutput["downloadURL"] as? String) ?? "").isEmpty else { return nil }
            base = localOutput
        } else if result.timedOut {
            guard let previous = previousScriptOutput(label: label) else {
                Logger.log("ℹ️ \(label) timed out with no earlier scan data — Installomator-Tracker fallback not possible")
                return nil
            }
            // appCustomVersion holds the *installed* version the label's function resolved;
            // a stale copy could misreport what's installed, so don't guess.
            guard ((previous["appCustomVersion"] as? String) ?? "").isEmpty else {
                Logger.log("ℹ️ \(label) timed out and detects its installed version with appCustomVersion — Installomator-Tracker fallback not used")
                return nil
            }
            base = previous
        } else {
            return nil
        }

        guard let entry = resolvedEntry(for: label) else {
            Logger.log("ℹ️ Installomator-Tracker has no resolved values for \(label)")
            return nil
        }

        for key in ["name", "type", "expectedTeamID"] {
            let local = (base[key] as? String) ?? ""
            let tracker: String
            switch key {
            case "name": tracker = entry.name
            case "type": tracker = entry.type
            default:     tracker = entry.expectedTeamID
            }
            guard local == tracker else {
                Logger.log("⚠️ Installomator-Tracker \(key) for \(label) is '\(tracker)', local label has '\(local)' — fallback not used")
                return nil
            }
        }

        var url = entry.downloadURL
        #if arch(x86_64)
        if !entry.downloadURLi386.isEmpty { url = entry.downloadURLi386 }
        #endif

        base["appNewVersion"] = entry.appNewVersion
        base["downloadURL"] = url
        base["timeStamp"] = ISO8601DateFormatter().string(from: Date())
        base["resolvedVia"] = "tracker"
        base["trackerTimeStamp"] = entry.timeStamp

        Logger.log("🛰️ \(label): using Installomator-Tracker values — \(entry.appNewVersion) (\(url))")
        return base
    }

    /// The label's script output as recorded by its last successful run, from the
    /// Discovered plist (installed) or Scanned plist (not installed).
    private static func previousScriptOutput(label: String) -> [String: Any]? {
        for folder in [AppConstants.patcherDiscoveredFolderURL, AppConstants.patcherScannedFolderURL] {
            let url = folder.appendingPathComponent("\(label).plist")
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            var output: [String: Any] = [:]
            for key in scriptOutputKeys {
                guard let value = plist[key] else { return nil }   // older plist missing keys
                output[key] = value
            }
            return output
        }
        return nil
    }

    // MARK: - Loading

    private static func load() -> [String: Entry]? {
        let prefs = Preferences()
        guard prefs.labelTrackerFallbackEnabled || prefs.labelTrackerScanEnabled else {
            Logger.log("ℹ️ Installomator-Tracker disabled (LabelTrackerFallbackEnabled and LabelTrackerScanEnabled = false)")
            return nil
        }
        let urlString = prefs.labelTrackerURL
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            Logger.log("⚠️ LabelTrackerURL is not a valid https URL — Installomator-Tracker disabled")
            return nil
        }

        guard let data = download.fetch(url: url) else {
            Logger.log("⚠️ Installomator-Tracker data unavailable for this run")
            return nil
        }
        guard let entries = parse(data) else {
            Logger.log("⚠️ Installomator-Tracker data could not be parsed — not used this run")
            return nil
        }
        let resolvedCount = entries.values.filter(\.resolved).count
        Logger.log("🛰️ Installomator-Tracker data loaded: \(entries.count) labels, \(resolvedCount) resolved")
        return entries
    }

    /// Accepts either a top-level array of label objects, or
    /// `{"generatedAt": "<ISO 8601>", "labels": [...]}` — in which case data older than
    /// 48 hours is treated as stale (the tracker has stopped updating).
    static func parse(_ data: Data) -> [String: Entry]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }

        let items: [[String: Any]]
        if let array = json as? [[String: Any]] {
            items = array
        } else if let object = json as? [String: Any], let array = object["labels"] as? [[String: Any]] {
            if let generated = object["generatedAt"] as? String,
               let date = ISO8601DateFormatter().date(from: generated),
               Date().timeIntervalSince(date) > maxGeneratedAge {
                Logger.log("⚠️ Installomator-Tracker data was generated \(generated) — too old, not used")
                return [:]
            }
            items = array
        } else {
            return nil
        }

        let iso = ISO8601DateFormatter()
        var entries: [String: Entry] = [:]
        for item in items {
            func string(_ key: String) -> String { (item[key] as? String) ?? "" }
            let label = string("label")
            guard !label.isEmpty else { continue }
            entries[label] = Entry(label: label, name: string("name"), type: string("type"),
                                   expectedTeamID: string("expectedTeamID"),
                                   appNewVersion: string("appNewVersion"),
                                   downloadURL: string("downloadURL"),
                                   downloadURLi386: string("downloadURLi386"),
                                   status: string("status"), timeStamp: string("timeStamp"),
                                   checkedAt: iso.date(from: string("checkedAt")),
                                   labelSHA256: string("labelSHA256").lowercased(),
                                   appNameI386: item["appNameI386"] as? String,
                                   appNewVersionI386: string("appNewVersionI386"),
                                   i386Error: string("i386Error"),
                                   signedURL: item["signedURL"] as? Bool ?? false,
                                   osVersionDependent: item["osVersionDependent"] as? Bool ?? false,
                                   raw: item)
        }
        return entries
    }
}
