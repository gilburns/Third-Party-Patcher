//
//  CatalogViewModel.swift
//  Available Software
//
//  Created by Gil Burns on 4/24/26.
//

import Foundation
import Combine

@MainActor
final class CatalogViewModel: ObservableObject {

    @Published var items: [CatalogItem] = []
    /// True until the first load finishes, so the view can show a spinner rather than
    /// the empty state while the catalog is being built.
    @Published private(set) var isLoading = true

    private var loadTask: Task<Void, Never>?

    private var metadataBase    = ""
    private var iconBase        = ""
    private var detectedLangCode = "en"

    // In-memory cache so reopening the window doesn't re-fetch everything
    private var metadataCache: [String: RemoteMetadata] = [:]

    nonisolated struct CatalogItem: Identifiable {
        let id: String              // Installomator label key
        var displayName: String
        var installedVersion: String?
        var description: String?
        var publisher: String?
        var homepage: String?
        var documentation: String?
        var privacy: String?
        var iconURL: URL?
        var keywords: [String] = []
        var category: String?
    }

    nonisolated private struct RemoteMetadata {
        var appName: String?
        var description: String?
        var publisher: String?
        var homepage: String?
        var documentation: String?
        var privacy: String?
        var keywords: String?
        var category: String?
    }

    /// Rebuilds the catalog in the background and publishes it when done. The returned
    /// task completes once `items` holds the new list (or the load was superseded).
    @discardableResult
    func loadItems(preferences: Preferences) -> Task<Void, Never> {
        let preferred = Locale.preferredLanguages.first ?? "en"
        detectedLangCode = preferred.components(separatedBy: "-").first ?? "en"

        let rawBase = "https://raw.githubusercontent.com/"
            + "\(preferences.installomatorGitHubMetadataAccount)/"
            + "\(preferences.installomatorGitHubMetadataRepo)/"
            + "refs/heads/"
            + "\(preferences.installomatorGitHubMetadataBranch)/"

        metadataBase = rawBase + "Metadata/"
        iconBase     = rawBase + "Icons/"

        let request = LoadRequest(
            usingBuiltInDefaults: preferences.usingBuiltInDefaults,
            optionalLabels:       preferences.optionalLabels,
            collapseDuplicates:   preferences.usingBuiltInDefaults && preferences.ignoreDuplicateLabels,
            preferPkgLabels:      preferences.preferPkgLabels,
            iconBase:             iconBase,
            langCode:             detectedLangCode,
            cachedLabels:         Set(metadataCache.keys)
        )

        loadTask?.cancel()
        let task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.build(request)
            }.value
            guard !Task.isCancelled else { return }

            metadataCache.merge(result.metadata) { _, new in new }
            items = result.items.map { item in
                var item = item
                // Apply already-cached metadata immediately (no flicker on reload)
                if let cached = metadataCache[item.id] { Self.apply(cached, to: &item) }
                return item
            }
            isLoading = false

            // Remote fetch only for labels with no admin-managed or synced metadata
            for label in result.items.map(\.id) where metadataCache[label] == nil {
                Task { await fetchMetadata(for: label) }
            }
        }
        loadTask = task
        return task
    }

    // MARK: - Background build

    nonisolated private struct LoadRequest: Sendable {
        let usingBuiltInDefaults: Bool
        let optionalLabels: [String]
        let collapseDuplicates: Bool
        let preferPkgLabels: Bool
        let iconBase: String
        let langCode: String
        let cachedLabels: Set<String>
    }

    nonisolated private struct LoadResult: Sendable {
        var items: [CatalogItem] = []
        /// Admin-managed or locally synced metadata read for labels not already cached.
        var metadata: [String: RemoteMetadata] = [:]
    }

    /// Builds the catalog off the main thread: chooses the labels, drops broken and
    /// missing ones, collapses duplicates, and reads each label's local files.
    nonisolated private static func build(_ request: LoadRequest) -> LoadResult {
        // Load broken-label sets from config.json to exclude from the grid.
        let brokenLabels: Set<String> = {
            guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [] }
            let scan    = config["lastScanBrokenLabels"] as? [String] ?? []
            let stage   = config["stageBrokenLabels"]    as? [String] ?? []
            let invalid = (config["invalidLabels"] as? [String: String] ?? [:]).keys
            return Set(scan + stage + invalid)
        }()

        // With no managed or local preferences at all, offer every label that is likely to
        // install (see trackerInstallableLabels), one per app. Otherwise the catalog is
        // exactly what OptionalLabels lists.
        let candidateLabels = request.usingBuiltInDefaults
            ? trackerInstallableLabels()
            : request.optionalLabels

        // Discard any label names that have no corresponding label file on disk,
        // or that are flagged as broken in config.json (scan or stage failures).
        // This prevents stale, mistyped, or broken OptionalLabels entries from appearing in the grid.
        var validLabels = candidateLabels.filter { label in
            guard labelFileExists(label) else {
                NSLog("Available Software: label '%@' not found in label folders — skipping.", label)
                return false
            }
            if brokenLabels.contains(label) {
                NSLog("Available Software: label '%@' is broken (scan/stage) — skipping.", label)
                return false
            }
            return true
        }

        // Collapse labels that install the same app to the group's preferred label, the way
        // patcher's IgnoreDuplicateLabels does. Runs after the broken-label filter, so a
        // group whose preferred label is broken still offers its other members.
        if request.collapseDuplicates {
            let duplicates = Set(DuplicateLabels.selection(
                groups: DuplicateLabels.cachedOrBuiltInGroups(),
                allLabels: Set(validLabels),
                required: [],
                preferPkgLabels: request.preferPkgLabels
            ).ignored)
            validLabels.removeAll { duplicates.contains($0) }
        }

        var result = LoadResult()
        let fm = FileManager.default
        for label in validLabels {
            // Priority: admin-managed icon → locally synced repo icon → remote URL
            let managedIcon = AppConstants.managedIconsFolderURL.appendingPathComponent("\(label).png")
            let syncedIcon  = AppConstants.installomatorMetadataFolderURL
                .appendingPathComponent("Icons")
                .appendingPathComponent("\(label).png")
            let iconURL: URL?
            if fm.fileExists(atPath: managedIcon.path)     { iconURL = managedIcon }
            else if fm.fileExists(atPath: syncedIcon.path) { iconURL = syncedIcon }
            else { iconURL = URL(string: request.iconBase + "\(label).png") }

            result.items.append(CatalogItem(
                id: label,
                displayName: resolveDisplayName(for: label),
                installedVersion: installedVersion(for: label),
                iconURL: iconURL
            ))

            // Read local metadata here too, so names and categories arrive with the list.
            if !request.cachedLabels.contains(label),
               let meta = loadLocalMetadata(for: label, langCode: request.langCode)
                       ?? loadSyncedMetadata(for: label, langCode: request.langCode) {
                result.metadata[label] = meta
            }
        }
        return result
    }

    // MARK: - Remote metadata fetch

    private func fetchMetadata(for label: String) async {
        // 1. Admin-managed metadata overrides everything
        if let localMeta = Self.loadLocalMetadata(for: label, langCode: detectedLangCode) {
            metadataCache[label] = localMeta
            guard let idx = items.firstIndex(where: { $0.id == label }) else { return }
            Self.apply(localMeta, to: &items[idx])
            return
        }

        // 2. Locally synced metadata repo (fast, works offline)
        if let syncedMeta = Self.loadSyncedMetadata(for: label, langCode: detectedLangCode) {
            metadataCache[label] = syncedMeta
            guard let idx = items.firstIndex(where: { $0.id == label }) else { return }
            Self.apply(syncedMeta, to: &items[idx])
            return
        }

        // 3. Remote fetch — used before first sync or when label has no local metadata
        var meta: RemoteMetadata?
        if detectedLangCode != "en" {
            meta = await fetchRemoteMetadata(metadataBase + "\(detectedLangCode)/\(label).plist")
        }
        if meta == nil {
            meta = await fetchRemoteMetadata(metadataBase + "\(label).plist")
        }
        guard let meta else { return }

        metadataCache[label] = meta
        guard let idx = items.firstIndex(where: { $0.id == label }) else { return }
        Self.apply(meta, to: &items[idx])
    }

    nonisolated private static func loadLocalMetadata(for label: String, langCode: String) -> RemoteMetadata? {
        let base = AppConstants.managedMetadataFolderURL
        let candidates: [URL] = langCode == "en"
            ? [base.appendingPathComponent("\(label).plist")]
            : [base.appendingPathComponent("\(langCode)/\(label).plist"),
               base.appendingPathComponent("\(label).plist")]

        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            return Self.remoteMetadata(from: dict)
        }
        return nil
    }

    nonisolated private static func loadSyncedMetadata(for label: String, langCode: String) -> RemoteMetadata? {
        let base = AppConstants.installomatorMetadataFolderURL.appendingPathComponent("Metadata")
        let candidates: [URL] = langCode == "en"
            ? [base.appendingPathComponent("\(label).plist")]
            : [base.appendingPathComponent("\(langCode)/\(label).plist"),
               base.appendingPathComponent("\(label).plist")]

        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            return Self.remoteMetadata(from: dict)
        }
        return nil
    }

    private func fetchRemoteMetadata(_ urlString: String) async -> RemoteMetadata? {
        guard let url = URL(string: urlString),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return Self.remoteMetadata(from: dict)
    }

    nonisolated private static func remoteMetadata(from dict: [String: Any]) -> RemoteMetadata {
        RemoteMetadata(
            appName:       dict["AppName"]       as? String,
            description:   dict["Description"]   as? String,
            publisher:     dict["Publisher"]      as? String,
            homepage:      dict["Homepage"]       as? String,
            documentation: dict["Documentation"]  as? String,
            privacy:       dict["Privacy"]        as? String,
            keywords:      dict["Keywords"]       as? String,
            category:      dict["Category"]       as? String
        )
    }

    nonisolated private static func apply(_ meta: RemoteMetadata, to item: inout CatalogItem) {
        if let name = meta.appName, !name.isEmpty { item.displayName = name }
        item.description   = meta.description.flatMap    { $0.isEmpty ? nil : $0 }
        item.publisher     = meta.publisher.flatMap       { $0.isEmpty ? nil : $0 }
        item.homepage      = meta.homepage.flatMap        { $0.isEmpty ? nil : $0 }
        item.documentation = meta.documentation.flatMap   { $0.isEmpty ? nil : $0 }
        item.privacy       = meta.privacy.flatMap         { $0.isEmpty ? nil : $0 }
        item.keywords      = meta.keywords.map {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } ?? []
        item.category      = meta.category.flatMap      { $0.isEmpty ? nil : $0 }
    }

    // MARK: - Local metadata resolution (displayName fallback)

    nonisolated private static func resolveDisplayName(for label: String) -> String {
        if let name = discoveredName(for: label)        { return name }
        if let name = parsedLabelName(for: label,
            in: AppConstants.installomatorLabelsFolderURL) { return name }
        if let name = parsedLabelName(for: label,
            in: AppConstants.managedLabelsFolderURL) { return name }
        return label.prefix(1).uppercased() + label.dropFirst()
    }

    nonisolated private static func discoveredName(for label: String) -> String? {
        plistValue("name", label: label) as? String
    }

    nonisolated private static func installedVersion(for label: String) -> String? {
        let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }

        // Package receipt check takes priority
        if let packageID = dict["packageID"] as? String, !packageID.isEmpty {
            return livePackageVersion(packageID: packageID)
        }

        // App bundle check in standard managed locations only (no mdfind)
        let appName: String
        if let name = dict["appName"] as? String, !name.isEmpty {
            appName = name
        } else if let name = dict["name"] as? String, !name.isEmpty {
            appName = name + ".app"
        } else {
            return nil
        }

        let versionKey = (dict["versionKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "CFBundleShortVersionString"

        return liveApplicationVersion(appName: appName, versionKey: versionKey)
    }

    nonisolated private static func livePackageVersion(packageID: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        process.arguments = ["--pkg-info-plist", packageID]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let version = plist["pkg-version"] as? String,
              !version.isEmpty,
              !version.split(separator: ".").allSatisfy({ $0 == "0" })
        else { return nil }

        return version
    }

    nonisolated private static func liveApplicationVersion(appName: String, versionKey: String) -> String? {
        let fm = FileManager.default
        let searchPaths = ["/Applications/\(appName)", "/Applications/Utilities/\(appName)"]

        for appPath in searchPaths {
            guard fm.fileExists(atPath: appPath) else { continue }
            guard !fm.fileExists(atPath: "\(appPath)/Contents/_MASReceipt") else { continue }

            if let plistData = NSDictionary(contentsOfFile: "\(appPath)/Contents/Info.plist"),
               let version = plistData[versionKey] as? String, !version.isEmpty {
                return version
            }
        }
        return nil
    }

    nonisolated private static func plistValue(_ key: String, label: String) -> Any? {
        let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dict[key]
    }

    /// Labels the cached Installomator-Tracker data says are likely to install, sorted by
    /// label name: those it resolved (status "success"), plus those that returned a
    /// downloadURL but no appNewVersion — Installomator installs those without comparing
    /// versions. Empty when patcher hasn't cached the tracker data yet.
    /// Accepts a top-level array or `{"labels": [...]}`, matching LabelTracker.parse.
    nonisolated private static func trackerInstallableLabels() -> [String] {
        guard let data = try? Data(contentsOf: AppConstants.labelTrackerCacheFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            NSLog("Available Software: no Installomator-Tracker data cached — default catalog is empty.")
            return []
        }
        let entries = (json as? [[String: Any]])
            ?? ((json as? [String: Any])?["labels"] as? [[String: Any]])
            ?? []
        let labels = entries.compactMap { entry -> String? in
            guard let label = entry["label"] as? String, !label.isEmpty else { return nil }
            switch entry["status"] as? String {
            case "success":
                return label
            case "missing appNewVersion":
                let url = (entry["downloadURL"] as? String).flatMap(URL.init(string:))
                let isWeb = ["http", "https"].contains(url?.scheme?.lowercased() ?? "")
                return isWeb && !(url?.host ?? "").isEmpty ? label : nil
            default:
                return nil
            }
        }
        return Array(Set(labels)).sorted()
    }

    /// Returns true if a label file exists in either the Installomator or managed labels folder.
    nonisolated private static func labelFileExists(_ label: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: AppConstants.installomatorLabelsFolderURL.appendingPathComponent("\(label).sh").path)
            || fm.fileExists(atPath: AppConstants.managedLabelsFolderURL.appendingPathComponent("\(label).sh").path)
    }

    nonisolated private static func parsedLabelName(for label: String, in folder: URL) -> String? {
        let url = folder.appendingPathComponent(label)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let pattern = #"(?m)^\s*name\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: content,
                                           range: NSRange(content.startIndex..., in: content)),
              let range = Range(match.range(at: 1), in: content)
        else { return nil }
        return String(content[range])
    }
}
