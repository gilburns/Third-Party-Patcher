//
//  InstallomatorLabels.swift
//  patcher
//
//  Created by Gil Burns on 1/5/25.
//

import CryptoKit
import Foundation

/// Downloads Installomator's `fragments/labels` and decides when to download them again.
///
/// Labels change upstream far more often than `Installomator.sh` is rebuilt, so the
/// script's VERSIONDATE isn't used to detect changes. The label set is identified by a
/// fingerprint of its files instead (see `fingerprint`), which Installomator-Tracker also
/// publishes for upstream `main` every hour:
///
/// - Upstream source with tracker data: download when the tracker's fingerprint differs
///   from the local one, at most once per tracker fingerprint.
/// - A fork or another branch, or no tracker data: download once every
///   `fallbackInterval` and keep the result only if the labels changed.
///
/// `Version.txt` changes only when the labels do: `<VERSIONDATE> (<fingerprint prefix>)`.
enum InstallomatorLabels {

    /// The repository Installomator-Tracker follows. Its fingerprint only describes this.
    static let upstreamSource = "Installomator/Installomator/main"

    /// How often labels from a source the tracker doesn't cover are downloaded to compare.
    static let fallbackInterval: TimeInterval = 24 * 3600

    /// What the last download recorded.
    struct State: Codable, Equatable {
        /// `account/repo/branch` the labels came from.
        var source: String
        /// Fingerprint of the labels on disk after the download.
        var labelsSHA256: String
        /// When labels were last downloaded, changed or not.
        var downloadedAt: Date
        /// The tracker fingerprint that prompted the download, when it changed the labels.
        /// Not downloaded for again, so a tracker run that lags behind upstream causes no
        /// repeat downloads.
        var trackerSHA256: String?
    }

    enum Decision: Equatable {
        case upToDate(String)
        case download(String)
    }

    // MARK: - Fingerprint

    /// Fingerprint of a labels folder, defined as Installomator-Tracker's `labelsSHA256`:
    /// the SHA-256 of one `<label>\t<SHA-256 of the file>\n` line for every `*.sh` file,
    /// sorted bytewise by label. Nil when the folder holds no labels or one can't be read.
    static func fingerprint(of folder: URL) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        let labels = names
            .filter { $0.hasSuffix(".sh") && !$0.hasPrefix(".") }
            .map { String($0.dropLast(3)) }
            .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        guard !labels.isEmpty else { return nil }

        var lines = ""
        for label in labels {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("\(label).sh")) else { return nil }
            lines += "\(label)\t\(hex(SHA256.hash(data: data)))\n"
        }
        return hex(SHA256.hash(data: Data(lines.utf8)))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Deciding

    /// Whether labels should be downloaded now.
    /// - Parameters:
    ///   - local: fingerprint of the labels on disk; nil when there are none.
    ///   - tracker: the tracker's fingerprint of upstream; nil when unavailable.
    static func decision(source: String, local: String?, state: State?, tracker: String?,
                         now: Date = Date(), fallbackInterval: TimeInterval = fallbackInterval) -> Decision {
        guard let local else { return .download("no Installomator labels on disk") }
        if let state, state.source != source {
            return .download("label source changed from \(state.source) to \(source)")
        }

        if source == upstreamSource, let tracker {
            if tracker == local {
                return .upToDate("labels match Installomator-Tracker (\(local.prefix(7)))")
            }
            if tracker == state?.trackerSHA256 {
                return .upToDate("labels (\(local.prefix(7))) already updated for Installomator-Tracker \(tracker.prefix(7)); waiting for its next run")
            }
            return .download("Installomator-Tracker reports changed labels (\(local.prefix(7)) → \(tracker.prefix(7)))")
        }

        let why = source == upstreamSource ? "no Installomator-Tracker label fingerprint" : "\(source) isn't covered by Installomator-Tracker"
        guard let downloadedAt = state?.downloadedAt else {
            return .download("\(why), and labels were never compared")
        }
        let age = now.timeIntervalSince(downloadedAt)
        if age >= fallbackInterval {
            return .download("\(why); last compared \(Int(age / 3600))h ago")
        }
        return .upToDate("\(why); last compared \(Int(age / 3600))h ago, every \(Int(fallbackInterval / 3600))h")
    }

    /// The decision for this Mac's preferences, labels and tracker data.
    static func currentDecision() -> Decision {
        decision(source: configuredSource(),
                 local: fingerprint(of: AppConstants.installomatorLabelsFolderURL),
                 state: loadState(),
                 tracker: LabelTracker.upstreamLabelsSHA256)
    }

    static func configuredSource() -> String {
        let prefs = Preferences()
        return "\(prefs.installomatorGitHubAccount)/\(prefs.installomatorGitHubRepo)/\(prefs.installomatorGitHubBranch)"
    }

    // MARK: - State

    static func loadState() -> State? {
        guard let data = try? Data(contentsOf: AppConstants.installomatorLabelsStateFileURL) else { return nil }
        return try? PropertyListDecoder().decode(State.self, from: data)
    }

    private static func saveState(_ state: State) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(state).write(to: AppConstants.installomatorLabelsStateFileURL, options: .atomic)
    }

    // MARK: - Downloading

    /// Downloads the configured branch and installs its labels if they differ from the
    /// labels on disk. `trackerSHA256` is the tracker fingerprint that prompted the download.
    static func installInstallomatorLabels(trackerSHA256: String?, completion: @escaping (Bool, String) -> Void) {
        let prefs = Preferences()
        let account = prefs.installomatorGitHubAccount
        let repo    = prefs.installomatorGitHubRepo
        let branch  = prefs.installomatorGitHubBranch
        let source  = configuredSource()

        let tempDir = AppConstants.patcherTempFolderURL
            .appendingPathComponent("\(UUID().uuidString)")
        let extractDir = tempDir.appendingPathComponent("extract")

        // Branch archive from github.com (redirects to codeload). Avoids the
        // api.github.com branch lookup, whose unauthenticated limit of 60 requests/hour
        // is shared by every device behind the same public IP.
        let archiveString = "https://github.com/\(account)/\(repo)/archive/refs/heads/\(branch).tar.gz"
        guard let archiveURL = URL(string: archiveString) else {
            completion(false, "Invalid Installomator archive URL: \(archiveString)")
            return
        }

        do {
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        } catch {
            Logger.log("Failed to create temp directory: \(error.localizedDescription)", logType: "Updates")
            completion(false, "Error: \(error.localizedDescription)")
            return
        }

        Task {
            defer { try? FileManager.default.removeItem(at: tempDir) }
            do {
                // Download the tar.gz
                let (tarGzData, response) = try await URLSession.shared.data(from: archiveURL)
                if let failure = gitHubFailureDescription(response: response, data: tarGzData) {
                    Logger.log("Failed to download \(archiveString): \(failure)", logType: "Updates")
                    completion(false, "Failed to download Installomator labels: \(failure)")
                    return
                }
                let installomatorTarGz = tempDir.appendingPathComponent("Installomator.tar.gz")
                try tarGzData.write(to: installomatorTarGz)

                // Extract the tar.gz. --strip-components=1 removes the top-level
                // "{repo}-{branch}/" wrapper so fragments/ lands directly in extractDir.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-xzf", installomatorTarGz.path, "-C", extractDir.path, "--strip-components=1"]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    completion(false, "Failed to extract Installomator archive (tar exit \(process.terminationStatus))")
                    return
                }

                let sourceDirectory = extractDir
                    .appendingPathComponent("fragments")
                    .appendingPathComponent("labels")
                guard let downloaded = fingerprint(of: sourceDirectory) else {
                    completion(false, "Installomator archive has no labels in fragments/labels")
                    return
                }

                let destination = AppConstants.installomatorLabelsFolderURL
                let previous = fingerprint(of: destination)
                guard downloaded != previous else {
                    // Nothing new, so don't record the tracker fingerprint: an archive that
                    // lags behind the tracker gets downloaded again next time.
                    try saveState(State(source: source, labelsSHA256: downloaded, downloadedAt: Date(),
                                        trackerSHA256: loadState()?.trackerSHA256))
                    completion(true, "Installomator labels unchanged (\(downloaded.prefix(7)))")
                    return
                }

                // Copy the labels to destination
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: sourceDirectory, to: destination)

                let versionDate = scriptVersionDate(in: extractDir.appendingPathComponent("Installomator.sh"))
                let version = "\(versionDate) (\(downloaded.prefix(7)))"
                try version.write(to: AppConstants.installomatorVersionFileURL, atomically: true, encoding: .utf8)
                try saveState(State(source: source, labelsSHA256: downloaded, downloadedAt: Date(),
                                    trackerSHA256: trackerSHA256))

                completion(true, "Labels successfully updated to version \(version)")
            } catch {
                Logger.log("Error installing labels: \(error.localizedDescription)", logType: "Updates")
                completion(false, "Error: \(error.localizedDescription)")
            }
        }
    }

    /// The VERSIONDATE of an Installomator.sh, for display; "unknown" without one.
    private static func scriptVersionDate(in script: URL) -> String {
        guard let content = try? String(contentsOf: script, encoding: .utf8),
              let regex = try? NSRegularExpression(pattern: #"VERSIONDATE="([^"]*)""#),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let range = Range(match.range(at: 1), in: content),
              !content[range].isEmpty
        else { return "unknown" }
        return String(content[range])
    }
}
