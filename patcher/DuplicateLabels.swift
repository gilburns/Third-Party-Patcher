//
//  DuplicateLabels.swift
//  patcher
//
//  The hosted list of duplicate Installomator labels (IgnoreDuplicateLabels).
//

import Foundation

/// Downloading the duplicate label list (types, parsing and selection are in
/// Shared/DuplicateLabelGroups.swift).
///
/// The list is downloaded from `DuplicateLabelsURL`; when that fails, the last
/// downloaded copy is used, and failing that the copy built into patcher. So a Mac that
/// has never reached the server still starts with the same groups.
extension DuplicateLabels {

    /// Loaded on first use (once per process).
    static let groups: [Group] = load()

    // MARK: - Loading

    private static let download = CachedDownload(
        what: "the duplicate label list",
        cacheURL: AppConstants.duplicateLabelsCacheFileURL,
        cacheMetaURL: AppConstants.patcherConfigFolderURL.appendingPathComponent("duplicate_labels_meta.plist"),
        maxCacheAge: nil)   // the list changes slowly; an old copy beats none

    private static func load() -> [Group] {
        let urlString = Preferences().duplicateLabelsURL
        if let url = URL(string: urlString), url.scheme?.lowercased() == "https" {
            if let data = download.fetch(url: url) {
                if let groups = parse(data) {
                    Logger.log("🧩 Duplicate label list loaded: \(groups.count) groups")
                    return groups
                }
                Logger.log("⚠️ The duplicate label list at \(urlString) could not be parsed")
                download.discardCache()
            }
        } else {
            Logger.log("⚠️ DuplicateLabelsURL is not a valid https URL")
        }
        let groups = parse(Data(DuplicateLabelsSnapshot.json.utf8)) ?? []
        Logger.log("🧩 Using the built-in duplicate label list: \(groups.count) groups")
        return groups
    }
}
