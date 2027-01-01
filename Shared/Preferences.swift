//
//  Preferences.swift
//  patcher
//
//  Created by Gil Burns on 4/4/26.
//

import Foundation

struct Preferences {
    
    private static let managedPrefsDomain = "com.gilburns.patcher.plist"
    
    private static let managedPrefsURL = FileManager.default
        .urls(for: .libraryDirectory, in: .localDomainMask).first!
        .appendingPathComponent("Managed Preferences")
        .appendingPathComponent(managedPrefsDomain)
    
    private static let localPrefsURL = FileManager.default
        .urls(for: .libraryDirectory, in: .localDomainMask).first!
        .appendingPathComponent("Preferences")
        .appending(component: managedPrefsDomain, directoryHint: .inferFromPath)

    private let prefs: [String: Any]

    /// Describes where the preferences were loaded from, for logging.
    let source: String

    /// True when neither the managed nor the local preferences file exists, so every
    /// setting is running on its built-in default.
    let usingBuiltInDefaults: Bool

    /// For testing only — initialises directly from a dictionary without reading any plist.
    init(testPrefs: [String: Any], usingBuiltInDefaults: Bool = false) {
        prefs  = testPrefs
        source = "test"
        self.usingBuiltInDefaults = usingBuiltInDefaults
    }

    init() {
        let managed = NSDictionary(contentsOf: Preferences.managedPrefsURL) as? [String: Any]
        let local   = NSDictionary(contentsOf: Preferences.localPrefsURL)   as? [String: Any]

        switch (managed, local) {
        case (let m?, let l?):
            // Both present — merge with managed taking precedence on any shared key
            prefs  = l.merging(m) { _, managed in managed }
            source = "managed + local (managed takes precedence)"
        case (let m?, nil):
            prefs  = m
            source = "managed (\(Preferences.managedPrefsURL.path().removingPercentEncoding ?? ""))"
        case (nil, let l?):
            prefs  = l
            source = "local (\(Preferences.localPrefsURL.path().removingPercentEncoding ?? ""))"
        case (nil, nil):
            prefs  = [:]
            source = "none (using defaults)"
        }
        usingBuiltInDefaults = (managed == nil && local == nil)
    }

    // MARK: - Logging

    /// When true, low-signal verbose output is included in the log (per-label key dumps, etc.).
    /// Defaults to false.
    var logVerbose: Bool {
        prefs["LogVerbose"] as? Bool ?? false
    }

    // MARK: - App Handling

    /// Applications discovered in /Users/* are never updated and ignored if true.
    /// Applications discovered in /Users/* are always updated if false
    var ignoreAppsInHomeFolder: Bool {
        prefs["IgnoreAppsInHomeFolder"] as? Bool ?? false
    }

    /// Applications discovered only on external volumes (/Volumes/*) are ignored if true.
    /// Defaults to true.
    var ignoreAppsOnExternalVolumes: Bool {
        prefs["IgnoreAppsOnExternalVolumes"] as? Bool ?? true
    }

    /// When true, applications discovered in /Users/* locations are relocated to /Applications.
    /// Items relocated to the /Applications are managed and the previous user managed app is deleted.
    /// If 'IgnoreAppsInHomeFolder' is set to 'true' this setting is also ignored.
    var convertAppsInHomeFolder: Bool {
        prefs["ConvertAppsInHomeFolder"] as? Bool ?? false
    }

    // MARK: - Installomator Repo Connections
    
    /// GitHub account hosting the Installomator repository. Defaults to "Installomator".
    var installomatorGitHubAccount: String {
        pref("InstallomatorGitHubAccount", default: "Installomator")
    }

    /// GitHub repository name for Installomator. Defaults to "Installomator".
    var installomatorGitHubRepo: String {
        pref("InstallomatorGitHubRepo", default: "Installomator")
    }

    /// Branch to pull Installomator labels from. Defaults to "main".
    var installomatorGitHubBranch: String {
        pref("InstallomatorGitHubBranch", default: "main")
    }

    // MARK: - Installomator Metadata Repo Connections

    /// GitHub account hosting the Installomator Metadata repository. Defaults to "Installomator".
    var installomatorGitHubMetadataAccount: String {
        pref("InstallomatorGitHubMetadataAccount", default: "gilburns")
    }

    /// GitHub repository name for Installomator Metadata. Defaults to "Installomator".
    var installomatorGitHubMetadataRepo: String {
        pref("InstallomatorGitHubMetadataRepo", default: "Installomator-Metadata")
    }

    /// Branch to pull Installomator Metadata from. Defaults to "main".
    var installomatorGitHubMetadataBranch: String {
        pref("InstallomatorGitHubMetadataBranch", default: "main")
    }

    // MARK: - Installomator Metadata Sync

    /// When true, patcherscheduler periodically checks the metadata repo for updates
    /// and syncs icons and metadata to a local cache. Defaults to true.
    var metadataSyncEnabled: Bool {
        prefs["MetadataSyncEnabled"] as? Bool ?? true
    }

    /// Days between checks for metadata repo updates. Defaults to 10.
    var metadataSyncIntervalDays: Int {
        prefs["MetadataSyncIntervalDays"] as? Int ?? 10
    }

    // MARK: - Installomator Handling
    /// When true, disables all Installomator label management: no initial download, no update checks,
    /// and Installomator labels are never used during scan/check/stage. Managed labels (if present)
    /// are the only source of labels. Defaults to false.
    var installomatorLabelsDisable: Bool {
        prefs["InstallomatorLabelsDisable"] as? Bool ?? false
    }

    /// When true, skips the routine Installomator label update check during a scan.
    /// Has no effect on the initial download when no labels are present locally.
    /// Ignored when InstallomatorLabelsDisable is true.
    var installomatorUpdateDisable: Bool {
        prefs["InstallomatorUpdateDisable"] as? Bool ?? false
    }
    
    
    /// Key determines if managed apps are detected and automatially added
    /// to the IgnoredLabels list
    /// Currently it looks for Microsoft Suite, Microsoft Edge, Google Suite and Google Chrome
    /// Default is true. Set to false to manage the list yourself
    var ignoreManagedApps: Bool {
        prefs["IgnoreManagedApps"] as? Bool ?? true
    }

    /// When true, the scheduler checks the `thirdpartypatcher` label on the check interval
    /// and installs a newer Third Party Patcher through the self-update handoff.
    /// Default false: deployments that push the pkg from MDM keep control of the version.
    var selfUpdateEnabled: Bool {
        prefs["SelfUpdateEnabled"] as? Bool ?? false
    }

    /// A shell command run as root after updates are installed, for example
    /// `/usr/local/bin/jamf recon` to update Jamf Pro inventory. Runs with `/bin/zsh -c`,
    /// once for everything installed by a scheduler cycle or on-demand install, with
    /// PATCHER_UPDATED_LABELS (space-separated) and PATCHER_UPDATED_COUNT in its
    /// environment. Empty (the default) turns it off.
    var postApplyCommand: String {
        (prefs["PostApplyCommand"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Minimum minutes between two PostApplyCommand runs. A run held back by this waits
    /// for a later scheduler cycle; nothing installed is left out. 0 means no minimum.
    /// Default 15.
    var postApplyCommandMinimumIntervalMinutes: Int {
        max(0, prefs["PostApplyCommandMinimumIntervalMinutes"] as? Int ?? 15)
    }
    
    /// Space-separated list of label name patterns to ignore during a scan.
    /// Supports `*` and `?` wildcards (e.g. `"google* microsoft*"`).
    var ignoredLabels: [String] {
        guard let value = prefs["IgnoredLabels"] as? String else { return [] }
        return value.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    }

    /// When true, non-production label variants (labels whose name ends with one of
    /// `NonProductionLabelSuffixes`) are automatically added to the ignored list, but only
    /// when a production label of the same base name also exists.
    /// E.g. with the default suffixes, "microsoftedgebeta" and "microsoftedgedev" are ignored
    /// because "microsoftedge" also exists as a label; a label like "figma" with no
    /// suffix is untouched, and a hypothetical "somethingbeta" is left alone if "something"
    /// does not also exist as a label.
    /// Default is true. Set to false to manage non-production labels yourself via IgnoredLabels.
    var ignoreNonProductionLabels: Bool {
        prefs["IgnoreNonProductionLabels"] as? Bool ?? true
    }

    /// Space-separated list of suffixes that mark a label as a non-production variant of a
    /// base label (e.g. "beta canary dev"). Only used when IgnoreNonProductionLabels is true.
    /// Defaults to "beta canary dev".
    var nonProductionLabelSuffixes: [String] {
        let value = prefs["NonProductionLabelSuffixes"] as? String ?? "beta canary dev"
        return value.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    }

    /// When a label and its "pkg"-suffixed counterpart both exist (e.g. "bbedit" and
    /// "bbeditpkg"), they deliver the same app via different installer mechanisms and only
    /// one should ever be active. When true (the default), the pkg-suffixed label is
    /// preferred and the non-pkg label is added to the ignored list. When false, the non-pkg
    /// label is preferred and the pkg-suffixed label is ignored instead.
    var preferPkgLabels: Bool {
        prefs["PreferPkgLabels"] as? Bool ?? true
    }

    /// When true (the default), labels that manage the same app (e.g. the six
    /// "microsoftonedrive" labels) are collapsed to one label per app, using the hosted list
    /// at `DuplicateLabelsURL`: each group's preferred label is kept and the other members
    /// are ignored. Adding a non-preferred member to RequiredLabels keeps it instead of the
    /// preferred label. Set to false to manage duplicate labels yourself via IgnoredLabels.
    var ignoreDuplicateLabels: Bool {
        prefs["IgnoreDuplicateLabels"] as? Bool ?? true
    }

    static let defaultDuplicateLabelsURL =
        "https://raw.githubusercontent.com/gilburns/Third-Party-Patcher/main/LabelLists/duplicate-labels.json"

    /// URL of the duplicate label list used by IgnoreDuplicateLabels. Override to use a
    /// fork or an internal mirror. Must be https.
    var duplicateLabelsURL: String {
        pref("DuplicateLabelsURL", default: Preferences.defaultDuplicateLabelsURL)
    }

    /// Space-separated list of label name patterns that are required.
    /// Does NOT Support `*` and `?` wildcards (e.g. `"google* microsoft*"`).
    /// Third Party Patcher's own label is dropped: requiring it would override its
    /// self-protection ignore and install it in-process (see SelfUpdate).
    var requiredLabels: [String] {
        guard let value = prefs["RequiredLabels"] as? String else { return [] }
        return value.split(separator: " ").map(String.init)
            .filter { !$0.isEmpty && $0 != SelfUpdate.label }
    }

    /// Space-separated list of Installomator label names approved for self-service
    /// installation via Available Software catalog. Does not support wildcards.
    /// The default sort order of labels in the App Catalog matches the order you supply here.
    /// This allows you to prioritize featured labels to the start of the list.
    /// Example: "microsoftword zoom slack"
    var optionalLabels: [String] {
        guard let value = prefs["OptionalLabels"] as? String else { return [] }
        let removal = Set(removalLabelsExcludedFromPatching)
        return value.split(separator: " ").map(String.init)
            .filter { !$0.isEmpty && !removal.contains($0) }
    }

    // MARK: - Rollback

    /// Space-separated RollbackLabels entries, as configured: exact label names, `*` / `?`
    /// wildcard patterns (matched like IgnoredLabels), and the tokens `@required` and
    /// `@optional`, which stand for every label in RequiredLabels / OptionalLabels. A bare
    /// `*` stands for both lists together.
    /// Use `isRollbackEnrolled(_:)` to test a label.
    var rollbackLabelsConfigured: [String] {
        guard let value = prefs["RollbackLabels"] as? String else { return [] }
        return value.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    }

    /// Upper limit on the rollback store, in megabytes. 0 (the default) means no limit.
    /// Over the limit, Patcher deletes kept installers that can be downloaded again first,
    /// then previous versions, oldest first; a held label's installers are never deleted.
    var rollbackMaxCacheMB: Int {
        max(0, prefs["RollbackMaxCacheMB"] as? Int ?? 0)
    }

    /// RollbackHold: labels to roll back to their previous version and hold there until
    /// they are taken out of the list. Exact names only (no wildcards or tokens), since a
    /// rollback is drastic. Third Party Patcher's own label is dropped.
    var rollbackHoldConfigured: [String] {
        guard let value = prefs["RollbackHold"] as? String else { return [] }
        var seen = Set<String>()
        return value.split(separator: " ").map(String.init)
            .filter { !$0.isEmpty && $0 != SelfUpdate.label && seen.insert($0).inserted }
    }

    /// RollbackMessage: the admin's own text for the rollback prompt, such as why the apps
    /// are being rolled back. Empty when not set.
    var rollbackMessage: String {
        (prefs["RollbackMessage"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when RollbackLabels enrols `label`, so its installers are kept in the rollback
    /// store. Third Party Patcher's own label is never enrolled. A bare `*` stands for
    /// every label in RequiredLabels and OptionalLabels, not every label Patcher patches.
    /// Whether the label's type can be rolled back at all is a separate question
    /// (RollbackStore.eligibilityProblem).
    func isRollbackEnrolled(_ label: String) -> Bool {
        guard label != SelfUpdate.label else { return false }
        for entry in rollbackLabelsConfigured {
            switch entry.lowercased() {
            case "@required":
                if requiredLabels.contains(label) { return true }
            case "@optional":
                if optionalLabels.contains(label) { return true }
            case "*":
                if requiredLabels.contains(label) || optionalLabels.contains(label) { return true }
            default:
                if NSPredicate(format: "self LIKE[c] %@", entry).evaluate(with: label) { return true }
            }
        }
        return false
    }

    // MARK: - App Removal

    /// Space-separated list of label names whose apps are removed from the Mac instead of
    /// patched, exactly as listed in RemovalLabels. Does not support wildcards. Use
    /// `removalLabels` for the list that is acted on.
    var removalLabelsConfigured: [String] {
        guard let value = prefs["RemovalLabels"] as? String else { return [] }
        var seen = Set<String>()
        return value.split(separator: " ").map(String.init)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// RemovalLabels minus Third Party Patcher's own label and any label also listed in
    /// RequiredLabels (a required label would be reinstalled after every removal, so
    /// RequiredLabels wins). These are the labels the removal pass evaluates.
    var removalLabels: [String] {
        let required = Set(requiredLabels)
        return removalLabelsConfigured.filter { $0 != SelfUpdate.label && !required.contains($0) }
    }

    /// The removal labels taken out of patching: never scanned, staged, installed by
    /// `ensure` or offered in Available Software. Empty in report mode, which only
    /// observes — the labels are patched as before until RemovalMode is `remove`.
    var removalLabelsExcludedFromPatching: [String] {
        removalMode == .remove ? removalLabels : []
    }

    /// `report` (default): log and record what would be removed, remove nothing.
    /// `remove`: remove the apps.
    var removalMode: RemovalMode {
        RemovalMode(preference: prefs["RemovalMode"] as? String)
    }

    /// `homeFolder` (default): only copies under /Users/<name>/ are removed.
    /// `all`: copies in /Applications are removed too.
    var removalScope: RemovalScope {
        RemovalScope(preference: prefs["RemovalScope"] as? String)
    }

    /// What happens when an app to remove is running. `quit` (default) force-quits every
    /// copy (in every user session) and removes it; `wait` leaves it and tries again on a
    /// later cycle.
    var removalRunningAppAction: RemovalRunningAppAction {
        RemovalRunningAppAction(preference: prefs["RemovalRunningAppAction"] as? String)
    }

    /// Folders in users' home folders that removal leaves alone, as an array of paths
    /// relative to each home folder ("GitHub", "Projects/Builds") or absolute. Normalized;
    /// a single string is accepted as one entry.
    var removalExcludedHomeFolders: [String] {
        let raw: [String]
        if let list = prefs["RemovalExcludedHomeFolders"] as? [String] {
            raw = list
        } else if let single = prefs["RemovalExcludedHomeFolders"] as? String {
            raw = [single]
        } else {
            raw = []
        }
        var seen = Set<String>()
        return raw.compactMap(RemovalPathPolicy.normalizedExcludedFolder)
            .filter { seen.insert($0.lowercased()).inserted }
    }

    /// Which of a removed app's data is deleted once no copy of it is left on the Mac:
    /// `none` (default), `disposable` (caches, logs, saved state…) or `all` (also
    /// preferences, Application Support and Containers).
    var removalAppData: RemovalAppDataTier {
        RemovalAppDataTier(preference: prefs["RemovalAppData"] as? String)
    }

    /// When true (the default), the user is told with a notification that an app was removed.
    var removalNotifyUser: Bool {
        prefs["RemovalNotifyUser"] as? Bool ?? true
    }

    /// GitHub personal access token used to authenticate api.github.com requests made while
    /// labels resolve. Unauthenticated requests are limited to 60 per hour per public IP —
    /// shared by every Mac behind the same NAT — and a full scan can exceed that on its own.
    /// Use a fine-grained token with public repository read-only access and no permissions:
    /// managed preferences are readable by any local user, and label code can read the value.
    /// Returns nil when unset or blank.
    var gitHubToken: String? {
        guard let value = (prefs["GitHubToken"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// When true (the default), a label that fails to resolve locally — it timed out, or
    /// returned no downloadURL — uses the latest appNewVersion and downloadURL that
    /// Installomator-Tracker resolved for it, and a label on the broken list is retried when
    /// the tracker currently resolves it. Tracker values are only used when its name, type and
    /// expectedTeamID match the local label, and every download is still verified against the
    /// local label's Team ID. Managed labels never use the tracker.
    var labelTrackerFallbackEnabled: Bool {
        prefs["LabelTrackerFallbackEnabled"] as? Bool ?? true
    }

    /// When true (the default), scans use Installomator-Tracker's values for a label instead
    /// of running it, when the tracker resolved the same label file (matching SHA-256) within
    /// the last few hours and the label doesn't depend on this Mac: no macOS version check,
    /// no expiring signed URL, and on Intel a successful Intel pass. A label with an
    /// appCustomVersion function runs only that function locally. Every other label runs
    /// locally as before. Staging still re-runs labels locally when a download needs a
    /// fresh URL.
    var labelTrackerScanEnabled: Bool {
        prefs["LabelTrackerScanEnabled"] as? Bool ?? true
    }

    static let defaultLabelTrackerURL = "https://raw.githubusercontent.com/gilburns/Installomator-Tracker/main/label_status.json"

    /// URL of the tracker's label_status.json. Override to use a fork or an internal mirror.
    var labelTrackerURL: String {
        pref("LabelTrackerURL", default: Preferences.defaultLabelTrackerURL)
    }

    /// When true, labels that produce no appNewVersion value are skipped entirely during staging.
    /// Defaults to false.
    var ignoreUnknownVersionLabels: Bool {
        prefs["IgnoreUnknownVersionLabels"] as? Bool ?? false
    }

    /// Number of days to wait before re-downloading an unknown-version label that was last
    /// checked and found up to date. Only applies when IgnoreUnknownVersionLabels is false.
    /// Defaults to 7.
    var unknownVersionCheckIntervalDays: Int {
        prefs["UnknownVersionCheckIntervalDays"] as? Int ?? 7
    }

    /// Number of days to wait before re-downloading a label whose script-reported version
    /// did not match the actual downloaded file (e.g. Spotify reporting a future version).
    /// The throttle is invalidated automatically when appNewVersion changes.
    /// Defaults to 7.
    var versionMismatchThrottleDays: Int {
        prefs["VersionMismatchThrottleDays"] as? Int ?? 7
    }

    // MARK: - Download Handling

    /// Maximum download speed for staged downloads, in curl --limit-rate format.
    /// Examples: "500K" (500 KB/s), "2M" (2 MB/s), "1G" (1 GB/s).
    /// Empty or absent means no bandwidth limit. Defaults to no limit.
    var downloadBandwidthLimit: String? {
        guard let value = prefs["DownloadBandwidthLimit"] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Number of consecutive download/verification failures before a label is marked broken for staging.
    /// Defaults to 3.
    var stageDownloadFailThreshold: Int {
        prefs["StageDownloadFailThreshold"] as? Int ?? 3
    }

    /// Number of consecutive install failures before a staged update is abandoned and that version
    /// is blocked from being re-staged. Staging resumes when a newer version becomes available.
    /// Defaults to 3.
    var applyFailThreshold: Int {
        prefs["ApplyFailThreshold"] as? Int ?? 3
    }

    // MARK: - Scan Delay Options
    
    /// When true, the scheduler waits a one-time random delay after first deployment
    /// before running its first scan. Spreads fleet-wide first-scan load across the
    /// initialScanDelayMaxSeconds window instead of all machines scanning simultaneously
    /// when a LaunchDaemon is pushed. Defaults to false so single-device trials scan
    /// right away; fleet deployments should enable it via MDM.
    var initialScanDelayEnabled: Bool {
        prefs["InitialScanDelayEnabled"] as? Bool ?? false
    }

    /// Maximum seconds for the one-time initial deployment delay.
    /// The actual delay is chosen randomly in [0, initialScanDelayMaxSeconds] on first
    /// launch and persisted — subsequent 10-minute wakes just check if it has elapsed.
    /// Defaults to 86400 (24 hours).
    var initialScanDelayMaxSeconds: Int {
        prefs["InitialScanDelayMaxSeconds"] as? Int ?? 86400
    }


    // MARK: - Scheduler: per-subcommand cycle preferences

    /// Days between full application scans. Scan rediscovers installed apps against
    /// all Installomator labels.
    /// Defaults to 30.
    var scanIntervalDays: Int {
        prefs["ScanIntervalDays"] as? Int ?? 30
    }

    /// When true, a scan is triggered immediately if the Installomator labels have
    /// been updated since the last scan (regardless of ScanIntervalDays).
    /// Defaults to true.
    var scanOnLabelUpdate: Bool {
        prefs["ScanOnLabelUpdate"] as? Bool ?? true
    }

    /// Hours between light scan runs. Light scan checks uninstalled labels for apps
    /// installed by other means, without re-running label scripts or hitting the network
    /// for non-installed labels. Defaults to 24.
    var lightScanIntervalHours: Int {
        prefs["LightScanIntervalHours"] as? Int ?? 24
    }

    /// Hours between check runs. Check is fast (~60–90s) and reads installed versions
    /// for already-discovered apps. Also the interval for the self-update check.
    /// Defaults to 4, so new releases are found and downloaded in small batches.
    var checkIntervalHours: Int {
        prefs["CheckIntervalHours"] as? Int ?? 4
    }

    /// Hours between stage runs. Stage downloads pending updates.
    /// Defaults to 4, matching check: stage downloads what the check just found.
    var stageIntervalHours: Int {
        prefs["StageIntervalHours"] as? Int ?? 4
    }

    /// Minimum hours between apply runs when using deadline-based patching.
    /// Prevents apply from running every 10-minute cycle once updates are pending.
    /// Defaults to 4. (Not used in monthly mode — the patch-day window controls timing.)
    var applyIntervalHours: Int {
        prefs["ApplyIntervalHours"] as? Int ?? 4
    }

    // MARK: - Scheduler: apply schedule keys

    /// When true, patching is restricted to the configured weekday/week-of-month window.
    /// When false, deadline-based patching is used instead.
    /// Defaults to false.
    var monthlyPatchingCadenceEnabled: Bool {
        prefs["MonthlyPatchingCadenceEnabled"] as? Bool ?? false
    }

    /// Day of the week for monthly patching. 1 = Sunday … 7 = Saturday.
    /// Defaults to 3 (Tuesday).
    var patchingWeekday: Int {
        prefs["PatchingWeekday"] as? Int ?? 3
    }

    /// Which occurrence of the weekday in the month. 1 = first, 2 = second, etc.
    /// Defaults to 2.
    var patchingWeekOfMonth: Int {
        prefs["PatchingWeekOfMonth"] as? Int ?? 2
    }

    /// Earliest time of day to begin patching, in "HH:MM" 24-hour format. Empty means no restriction.
    var patchingStartTime: String {
        pref("PatchingStartTime", default: "")
    }

    /// Latest time of day to attempt patching, in "HH:MM" 24-hour format. Empty means no restriction.
    /// Defaults to 17:00 (5:00 PM)
    var patchingEndTime: String {
        pref("PatchingEndTime", default: "17:00")
    }

    /// Number of days a pending update must be present before Focus / DND is ignored.
    /// 0 means Focus is always respected. Defaults to 4.
    var deadlineDaysFocus: Int {
        prefs["DeadlineDaysFocus"] as? Int ?? 4
    }

    /// Number of days a pending update must be present before no further deferrals are allowed.
    /// 0 means no hard deadline. Defaults to 10.
    var deadlineDaysHard: Int {
        prefs["DeadlineDaysHard"] as? Int ?? 10
    }

    /// Number of days a newly released version must remain the newest available version
    /// before it is staged and applied. A newer release during the wait restarts the clock.
    /// 0 means no delay. Defaults to 0. Per-label values can be set with `UpdateDelayOverrides`.
    var updateDelayDays: Int {
        max(0, prefs["UpdateDelayDays"] as? Int ?? 0)
    }

    /// Space-separated list of `label:days` pairs that replace `UpdateDelayDays` for matching labels
    /// (e.g. `"googlechrome:0 firefox:0 zoom*:7"`). Supports `*` and `?` wildcards in the label part.
    /// An exact label match wins over a wildcard match; otherwise the first matching pattern wins.
    /// Malformed entries are ignored.
    var updateDelayOverrides: [(pattern: String, days: Int)] {
        guard let value = prefs["UpdateDelayOverrides"] as? String else { return [] }
        return value.split(whereSeparator: \.isWhitespace).compactMap { token in
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty,
                  let days = Int(parts[1]), days >= 0 else { return nil }
            return (pattern: String(parts[0]), days: days)
        }
    }

    /// Maximum number of days an update can be held by the update delay, counted from when the
    /// installed version first became out of date. Once reached, the newest version is staged and
    /// applied even if it was only just released, so frequently-released apps still get patched.
    /// 0 means no maximum. Defaults to 0.
    var updateDelayMaxDays: Int {
        max(0, prefs["UpdateDelayMaxDays"] as? Int ?? 0)
    }

    /// When false, Focus / DND and display assertions are never checked. Defaults to true.
    var focusCheckEnabled: Bool {
        prefs["FocusCheckEnabled"] as? Bool ?? true
    }

    /// Space-separated list of process names to ignore when checking for display-sleep
    /// assertions (`pmset -g assertions`). If the process holding the assertion resolves
    /// to a name that matches an entry here (case-insensitive), the assertion is not
    /// treated as a blocker and patching may proceed.
    /// Useful for music/media apps (e.g. Spotify, Deezer, Music) that hold a display
    /// assertion during playback but shouldn't defer patching.
    /// Example: "Spotify Deezer Music"
    var focusIgnoredProcesses: [String] {
        guard let value = prefs["FocusIgnoredProcesses"] as? String else { return [] }
        return value.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    }

    // MARK: - Battery power

    /// Phases the scheduler may run while the Mac is on battery (laptop battery, or a UPS
    /// during a power outage). Space- or comma-separated tokens, case-insensitive:
    /// `scan` (full and light scan), `check`, `stage`, `apply`, or `all`.
    /// An empty string means no phase runs on battery. Unrecognised tokens are ignored.
    /// Has no effect on AC power, or on on-demand runs started from PatcherMenu.
    /// Defaults to all phases (`"scan check stage apply"`).
    var batteryAllowedPhases: Set<GatedPhase> {
        guard let value = prefs["BatteryAllowedPhases"] as? String else { return Set(GatedPhase.allCases) }
        return GatedPhase.parseList(value)
    }

    /// Minimum battery charge (percent) required for a phase allowed by
    /// `BatteryAllowedPhases` to run on battery. Below it, the phase waits for a later
    /// cycle. 0 disables the check. Clamped to 0–100. Defaults to 20.
    var batteryMinimumPercent: Int {
        min(100, max(0, prefs["BatteryMinimumPercent"] as? Int ?? 20))
    }

    // MARK: - Metered network

    /// Phases the scheduler may run while the Mac is on a metered network — an iPhone or
    /// iPad Personal Hotspot or cellular link (which macOS flags as expensive), or a network
    /// with Low Data Mode turned on (see `meteredIncludeLowDataMode`). Same tokens as
    /// `BatteryAllowedPhases`; `all` turns metered gating off. Has no effect on an unmetered
    /// network, or on on-demand runs started from PatcherMenu.
    /// Defaults to everything but stage (`"scan check apply"`) — stage is where the large
    /// downloads happen; apply installs already-staged files.
    var meteredAllowedPhases: Set<GatedPhase> {
        guard let value = prefs["MeteredAllowedPhases"] as? String else { return [.scan, .check, .apply] }
        return GatedPhase.parseList(value)
    }

    /// When true, a network with Low Data Mode turned on counts as metered. This is the
    /// only way to catch hotspots macOS doesn't flag itself (Android phones, MiFi devices,
    /// travel routers). Defaults to true.
    var meteredIncludeLowDataMode: Bool {
        prefs["MeteredIncludeLowDataMode"] as? Bool ?? true
    }

    /// Days a phase may stay blocked by `MeteredAllowedPhases` before it runs on the
    /// metered network anyway. The count starts at the first block and resets when the Mac
    /// is seen on an unmetered network, or after the overridden phase runs. 0 never
    /// overrides. Clamped to 0–365. Defaults to 30.
    var meteredMaxBlockedDays: Int {
        min(365, max(0, prefs["MeteredMaxBlockedDays"] as? Int ?? 30))
    }

    // MARK: - Disk space

    /// Minimum free space (GB, decimal) on the startup volume for stage to download.
    /// Below it, downloads wait; a stage run already under way stops before its next
    /// download. Deadlines don't override it. 0 turns the check off. Clamped to 0–1000.
    /// Defaults to 10: room for most downloads while they're unpacked and checked. A
    /// single update too big for the space left is held back on its own (DiskHeldItems).
    var diskMinimumFreeGBStage: Int {
        min(1000, max(0, prefs["DiskMinimumFreeGBStage"] as? Int ?? 10))
    }

    /// Minimum free space (GB, decimal) for apply to install already-staged updates.
    /// Lower than the stage floor: installing needs no download space, and it frees the
    /// staged file. Deadlines don't override it. 0 turns the check off. Clamped to
    /// 0–1000. Defaults to 5.
    var diskMinimumFreeGBApply: Int {
        min(1000, max(0, prefs["DiskMinimumFreeGBApply"] as? Int ?? 5))
    }

    /// When true, the user gets a notification when low disk space holds updates back,
    /// at most once every `diskLowSpaceNotifyIntervalDays`. PatcherMenu's notice and the
    /// log are shown either way. Defaults to true.
    var diskLowSpaceNotifyUser: Bool {
        prefs["DiskLowSpaceNotifyUser"] as? Bool ?? true
    }

    /// Days between low-disk-space notifications while space stays low. The clock resets
    /// once space is back above both floors. Clamped to 1–90. Defaults to 3.
    var diskLowSpaceNotifyIntervalDays: Int {
        min(90, max(1, prefs["DiskLowSpaceNotifyIntervalDays"] as? Int ?? 3))
    }

    // MARK: - Aggressive patch-day deferral

    /// When true, deferral options are progressively capped on patch day (monthly mode)
    /// or hard deadline day (deadline mode) based on how much time remains in the
    /// patching window. Caps shrink from 2 h early in the day to 5 min near window end,
    /// then no deferral is offered after the window closes.
    /// When false, the full DeferralTimerMenu list is always used. Defaults to true.
    var aggressivePatchDayDeferral: Bool {
        prefs["AggressivePatchDayDeferral"] as? Bool ?? true
    }

    // MARK: - Branding Color Palette
    
    /// Font color.
    /// Can be a standard Apple color: black, blue, gray, green, orange, pink, purple, red, white, yellow.
    /// or
    /// Specified in hex format, e.g. #00A4C7
    var brandColorFont: String {
        pref("BrandColorFont", default: "white")
    }

    /// Background color.
    /// Can be a standard Apple color: black, blue, gray, green, orange, pink, purple, red, white, yellow.
    /// or
    /// Specified in hex format, e.g. #00A4C7
    var brandColorBackground: String {
        pref("BrandColorBackground", default: "blue")
    }

    /// Font color used when the Mac is in dark mode. Same formats as BrandColorFont.
    /// Nil when unset, in which case BrandColorFont is used in both appearances.
    var brandColorFontDark: String? {
        optionalPref("BrandColorFontDark")
    }

    /// Background color used when the Mac is in dark mode. Same formats as BrandColorBackground.
    /// Nil when unset, in which case BrandColorBackground is used in both appearances.
    var brandColorBackgroundDark: String? {
        optionalPref("BrandColorBackgroundDark")
    }

    // MARK: - Windows

    /// When true, the scheduler runs a silent apply pass before the interactive apply phase.
    /// Items whose blocking process is not running are installed without prompting the user.
    /// Skipped items are not counted as deferrals. Defaults to true.
    var quietApplyEnabled: Bool {
        prefs["QuietApplyEnabled"] as? Bool ?? true
    }

    /// When true (and QuietApplyEnabled is true), each item installed by the quiet apply pass
    /// posts a macOS notification via PatcherNotifier so the user knows it was updated.
    /// Also causes patcherscheduler to install the PatcherNotifier LaunchAgent.
    /// Defaults to true.
    var quietApplyNotifications: Bool {
        prefs["QuietApplyNotifications"] as? Bool ?? true
    }

    /// When true, patcher shows its windows (drawn by PatcherNotifier) for apply progress,
    /// deferral and blocking-process prompts. The key keeps its original name,
    /// SwiftDialogEnabled, so deployed profiles still apply. Defaults to true.
    var dialogsEnabled: Bool {
        prefs["SwiftDialogEnabled"] as? Bool ?? true
    }

    static let defaultAppTitle = "Third Party Patcher"

    /// Title shown in the apply window and the prompts' banner.
    /// Defaults to "Third Party Patcher" when the key is absent.
    var appTitle: String {
        pref("AppTitle", default: Self.defaultAppTitle)
    }

    /// When true, the windows stay on top of all other windows.
    /// Defaults to true.
    var dialogOnTop: Bool {
        prefs["DialogOnTop"] as? Bool ?? true
    }

    /// Window icon.
    var dialogIcon: String {
        pref("DialogIcon", default: "")
    }

    /// When true, an overlay icon is composited onto the window icon.
    /// Defaults to true.
    var useOverlayIcon: Bool {
        prefs["UseOverlayIcon"] as? Bool ?? true
    }

    /// Window overlay icon.
    /// Defaults to "".
    var overlayIcon: String {
        pref("OverlayIcon", default: "")
    }

    /// Blur all screen content behind the apply window.
    /// Defaults to false
    var dialogBlurscreen: Bool {
        prefs["DialogBlurscreen"] as? Bool ?? false
    }

    /// Hide all other apps when the apply window opens.
    /// Defaults to false
    var dialogHideotherapps: Bool {
        prefs["DialogHideotherapps"] as? Bool ?? false
    }

    /// Allow the windows to be dragged.
    /// Defaults to true
    var dialogMoveable: Bool {
        prefs["DialogMoveable"] as? Bool ?? true
    }

    /// Window screen position.
    /// Defaults to center
    /// topleft | left | bottomleft | top | center/centre | bottom | topright | right | bottomright
    var dialogScreenPosition: String {
        pref("DialogScreenPosition", default: "center")
    }

    /// Progress window screen position.
    /// Defaults to bottomright
    /// topleft | left | bottomleft | top | center/centre | bottom | topright | right | bottomright
    var dialogScreenProgressPosition: String {
        pref("DialogScreenProgressPosition", default: "bottomright")
    }

    /// Apply window close/minimise/maximise buttons.
    /// Defaults to "",  You can enable specific buttons: close, min, max, or comma separated combos of
    var dialogShowWindowButtons: String {
        pref("DialogShowWindowButtons", default: "")
    }

    /// Controls the size/style of the apply-phase progress dialog (launchProgressDialog).
    /// A string (rather than a bool) so additional sizes can be added later without a new key.
    /// Options: large | compact | notifications
    ///   large   — the full listitem-based progress window (default; unchanged behaviour)
    ///   compact — a smaller "mini" progress window, similar in size to the window used for
    ///             the user-initiated scan/check/download progress (launchProgressWindow)
    ///   notifications — no window; results and blocking-app prompts are macOS notifications
    ///             posted by PatcherNotifier (falls back to 'large' if PatcherNotifier isn't loaded)
    /// Defaults to "large".
    var applyDialogSize: String {
        pref("ApplyDialogSize", default: "large")
    }

    /// True when ApplyDialogSize is "notifications": the apply phase uses PatcherNotifier
    /// notifications instead of windows.
    var applyNotificationsEnabled: Bool {
        applyDialogSize.lowercased() == "notifications"
    }

    /// Determines if the apply window closes automatically after completion
    /// if there is no response from the end-user.
    /// Defaults to true.
    var unattendedExit: Bool {
        prefs["UnattendedExit"] as? Bool ?? true
    }

    /// The number of seconds before the apply window closes automatically
    /// if UnattendedExit is set to TRUE
    /// Defaults to 60.
    var unattendedExitSeconds: Int {
        prefs["UnattendedExitSeconds"] as? Int ?? 60
    }
    
    // MARK: - Blocking process UI

    /// Action taken when a blocking process is running during apply.
    /// Options: ignore | kill | notify | prompt | defer
    ///   ignore — skip blocking process check entirely
    ///   kill   — force-quit the blocking process silently
    ///   notify — show a brief notice; skip label if still running
    ///   prompt — show a timed prompt; user can quit app or skip label
    ///   defer  — skip this label silently; retry on next apply cycle
    /// Defaults to "prompt".
    var blockingProcessAction: String {
        pref("BlockingProcessAction", default: "prompt")
    }

    /// Seconds shown on the countdown timer for the blocking-process prompt.
    /// When the timer expires, the blocking process is force-quit and patching proceeds.
    /// Defaults to 120 (2 minutes).
    var blockingProcessCountdownSeconds: Int {
        prefs["BlockingProcessCountdownSeconds"] as? Int ?? 120
    }

    // MARK: - Deferral prompt UI
    
    /// The number of seconds to show defer until automatic action is taken
    /// Using this option overrides the default deferral countdown seconds.
    /// Defaults to 300 seconds (5 minutes)
    var deferralCountdownSeconds: Int {
        prefs["DeferralCountdownSeconds"] as? Int ?? 300
    }

    /// Seconds after the deferral prompt appears before the user can defer: Defer All,
    /// the per-app checkboxes, the "Defer for" menu and closing the window stay locked
    /// until then. Install is available at once. Defaults to 0 (no delay).
    var deferralButtonDelaySecondsRaw: Int {
        prefs["DeferralButtonDelaySeconds"] as? Int ?? 0
    }

    /// DeferralButtonDelaySeconds as applied: never negative, and always at least
    /// `AppConstants.deferralButtonDelayMargin` seconds short of the deferral countdown,
    /// so deferring is always possible before the automatic action. 0 when the countdown
    /// is too short to leave that margin.
    var deferralButtonDelaySeconds: Int {
        let countdown = max(deferralCountdownSeconds, 1)
        let cap = max(countdown - AppConstants.deferralButtonDelayMargin, 0)
        return min(max(deferralButtonDelaySecondsRaw, 0), cap)
    }

    /// What happens when the deferral prompt's countdown (DeferralCountdownSeconds) ends
    /// without an answer. Applies to every update in the prompt, whatever is checked.
    /// Options: defer | continue
    ///   defer    — defer all updates for DeferralTimerDefault minutes
    ///   continue — install now
    /// Defaults to "defer".
    var deferralAutomaticAction: String {
        pref("DeferralAutomaticAction", default: "defer")
    }

    /// When true, the deferral prompt has a checkbox on each app so the user can defer
    /// some apps and install the rest now. When false, it's all or nothing. Defaults to true.
    var deferralPerAppEnabled: Bool {
        prefs["DeferralPerAppEnabled"] as? Bool ?? true
    }

    /// The number of minutes to defer until the next update workflow attempt if a user chooses not to install updates
    ///  Using this option overrides the default deferral time which is set to 120 minutes (2 hours)
    ///  Values below `AppConstants.minimumDeferralMinutes` are raised to that minimum.
    var deferralTimerDefault: Int {
        max(AppConstants.minimumDeferralMinutes, prefs["DeferralTimerDefault"] as? Int ?? 120)
    }

    /// Built-in `DeferralTimerMenu` list, also used when every configured value is below the minimum.
    static let defaultDeferralTimerMenu = "30,60,120,240,480,1440"

    /// Display a deferral time pop-up menu in the install update dialog that allows the user to override the 'DeferralTimerDefault' timer.
    /// If you override this with your own values, make sure the value set for `deferralTimerDefault` is included in this list
    /// Values below `AppConstants.minimumDeferralMinutes` are discarded by `PatchSchedule.allowedDeferralMinutes`.
    var deferralTimerMenu: String {
        pref("DeferralTimerMenu", default: Self.defaultDeferralTimerMenu)
    }

    /// The number of minutes to defer automatically if the user has enabled Focus/Do Not Disturb
    /// or when a process has requested that the display not go to sleep (for example, during an active meeting).
    /// Defaults to 60 (1 hours).
    var deferralTimerFocus: Int {
        prefs["DeferralTimerFocus"] as? Int ?? 60
    }

    // MARK: - Support info UI
    
    /// For the Support Team name that display in the Help Message.
    /// Defaults to "IT Support Team".
    var supportTeamName: String {
        pref("SupportTeamName", default: "IT Support Team")
    }

    /// For the Support Team email address that display in the Help Message.
    /// Defaults to "support@company.com".
    var supportTeamEmail: String {
        pref("SupportTeamEmail", default: "support@company.com")
    }

    /// For the Support Team phone number that display in the Help Message.
    /// Defaults to "None".
    var supportTeamPhone: String {
        pref("SupportTeamPhone", default: "None")
    }

    /// For the Support Team wesite that display in the Help Message.
    /// Defaults to "None".
    var supportTeamWebsite: String {
        pref("SupportTeamWebsite", default: "None")
    }
    
    // MARK: - PatcherMenu UI

    /// Icon displayed in the menu bar status item.
    /// Accepts an SF Symbol name (e.g. "gear") or an absolute path to a PNG file
    /// (starting with / or ~). PNGs are drawn as template images by default — only
    /// the alpha channel is used — so they adapt to the menu bar appearance.
    /// When empty, the built-in default symbol is used. Defaults to "".
    var menuBarIcon: String {
        pref("MenuBarIcon", default: "")
    }

    /// When true (the default), a custom MenuBarIcon PNG is drawn as a template image:
    /// its colors are ignored and its shape is tinted to match the menu bar.
    /// When false, the PNG is drawn in its own colors and does not adapt to the menu
    /// bar appearance. Has no effect on SF Symbols or the built-in icon.
    var menuBarIconTemplate: Bool {
        prefs["MenuBarIconTemplate"] as? Bool ?? true
    }

    /// When true, patcherscheduler installs and loads the PatcherMenu LaunchAgent
    /// for the current console user. When false, the LaunchAgent is unloaded and
    /// the plist removed. Managed automatically by patcherscheduler at each run.
    /// Defaults to true (opt-out).
    var showMenuBarApp: Bool {
        prefs["ShowMenuBarApp"] as? Bool ?? true
    }

    /// When true, the Last Activity section (scan / check / stage / apply dates)
    /// is shown in the menu bar popover. Defaults to true.
    var showActivitySection: Bool {
        prefs["ShowActivitySection"] as? Bool ?? true
    }

    /// Controls how the deferral count is shown in the menu bar popover.
    /// Options: combined | split | userOnly
    ///   combined — one total covering every deferral, including auto-deferrals
    ///              (timer time-outs and blocking-process skips).
    ///   split    — two figures: deferrals the user actively chose, and auto-deferrals
    ///              (timer time-outs + blocking-process skips) combined.
    ///   userOnly — only the count of deferrals the user actively chose.
    /// Defaults to "split".
    var menuDeferralCountDisplay: String {
        pref("MenuDeferralCountDisplay", default: "split")
    }

    // MARK: - Available Software UI

    /// Absolute path to a PNG or ICNS file used as the Available Software app icon,
    /// overriding the built-in icon in the Dock, Finder, and app switcher.
    /// Leave empty to use the default built-in icon. Defaults to "".
    var customAppIconPath: String? {
        guard let value = prefs["CustomAppIconPath"] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Company or organization name shown in the Available Software app sidebar.
    /// Defaults to "Patcher Corp.", except when no preferences file exists at all: the
    /// placeholder would be the only name shown, so it is empty and the sidebar hides it.
    var companyName: String {
        pref("CompanyName", default: usingBuiltInDefaults ? "" : "Patcher Corp.")
    }

    /// When true, apps installed via self-service installs are automatically added
    /// to the current user's Dock if not already present. Defaults to true.
    var addToDockOnSelfServiceInstall: Bool {
        prefs["AddToDockOnSelfServiceInstall"] as? Bool ?? true
    }

    // MARK: - Available Software & PatherMenu UI

    /// When true, a Help (?) button is shown in the PatcherMenu popover header, the
    /// Available Software toolbar, and the update dialogs. Tapping it displays support
    /// contact information.
    /// Defaults to true, except when no preferences file exists at all: the support
    /// contact would only be the placeholder values, so the button is hidden.
    var showHelpButton: Bool {
        prefs["ShowHelpButton"] as? Bool ?? !usingBuiltInDefaults
    }

    /// When true, PatcherMenu shows the Available Software button and the per-row details
    /// buttons, and clicking a notification opens Available Software. Independent of
    /// OptionalLabels: with an empty catalog the app still shows the managed software views.
    /// Defaults to true.
    var showAvailableSoftwareButton: Bool {
        prefs["ShowAvailableSoftwareButton"] as? Bool ?? true
    }

    /// When true, Available Software lists a Logs row under Activity that shows the log
    /// files in /Library/Logs/Patcher, with a file picker and search.
    /// Defaults to true.
    var showLogViewer: Bool {
        prefs["ShowLogViewer"] as? Bool ?? true
    }

    /// When true, the "Download new Updates" option is shown in the Run Now menu.
    /// Defaults to true.
    var showMenuDownloadAction: Bool {
        prefs["ShowMenuDownloadAction"] as? Bool ?? true
    }

    /// When true, each Pending Updates and Pending Downloads row in PatcherMenu has a
    /// button that installs that one update now (downloading it first if needed).
    /// Defaults to true.
    var showMenuInstallItemAction: Bool {
        prefs["ShowMenuInstallItemAction"] as? Bool ?? true
    }

    /// When true, the "Check for Updates" option is shown in the Run Now menu.
    /// Defaults to true.
    var showMenuCheckAction: Bool {
        prefs["ShowMenuCheckAction"] as? Bool ?? true
    }

    /// When true, the "Full Discovery Scan" option is shown in the Run Now menu.
    /// Defaults to true.
    var showMenuScanAction: Bool {
        prefs["ShowMenuScanAction"] as? Bool ?? true
    }

    /// When true, patcherscheduler passes --user-initiated to patcher for XPC-triggered scan/check,
    /// causing a progress window to appear. Defaults to true.
    var showScanCheckProgressDialog: Bool {
        prefs["ShowScanCheckProgressDialog"] as? Bool ?? true
    }

    // MARK: - Webhooks
    
    /// Determines if Webhooks are sent when patching is completed.
    /// Options include:
    /// FALSE = don't send anything
    /// FALURES = Notify on failures only
    /// ALL = Notify on success and failure
    ///
    /// Defaults to "FALSE".
    var webhookFeature: String {
        pref("WebhookFeature", default: "FALSE")
    }

    /// The Microsoft Teams Webhook URL to use if WebhookFeature is set to TRUE.
    /// Defaults to "".
    var webhookURLTeams: String {
        pref("WebhookURLTeams", default: "")
    }

    /// The Slack Webhook URL to use if WebhookFeature is set to TRUE.
    /// Defaults to "".
    var webhookURLSlack: String {
        pref("WebhookURLSlack", default: "")
    }

    /// Comma-separated list of device attributes to include in webhook notifications,
    /// in the order they should appear. MDM info is always appended if detected.
    /// Supported keys: deviceName, hostname, serial, osVersion, osBuild, osName,
    ///                  model, hardwareModel, user, patcherVersion, installomatorVersion
    /// Defaults to "deviceName,serial,osVersion,user".
    var webhookAttributes: [String] {
        pref("WebhookAttributes", default: "deviceName,serial,osVersion,user")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// When to send the accumulated webhook report.
    /// Options: immediate, daily, weekly, monthly, patchDay
    /// Defaults to "immediate".
    var webhookSchedule: String {
        pref("WebhookSchedule", default: "immediate")
    }

    /// For weekly schedule: day of week to send (0=Sunday … 6=Saturday). Defaults to 1 (Monday).
    var webhookScheduleWeekday: Int {
        prefs["WebhookScheduleWeekday"] as? Int ?? 1
    }

    /// For monthly schedule: day of month to send (1–31). Defaults to 1.
    var webhookScheduleMonthDay: Int {
        prefs["WebhookScheduleMonthDay"] as? Int ?? 1
    }

    /// For daily, weekly, and monthly schedules: hour of day (0–23) at which to send. Defaults to 8.
    var webhookScheduleHour: Int {
        prefs["WebhookScheduleHour"] as? Int ?? 8
    }

    /// Minimum consecutive stage failures for a label before it appears in webhook notifications.
    /// Defaults to 2.
    var webhookStageFailureThreshold: Int {
        prefs["WebhookStageFailureThreshold"] as? Int ?? 2
    }

    /// Determines whether an immediate webhook notification is sent after a user-initiated
    /// install from the Available Software catalog (regardless of WebhookSchedule).
    /// Options:
    /// FALSE    — never send (default)
    /// FAILURES — send only when the install failed
    /// ALL      — send on success and failure
    /// Defaults to "FALSE".
    var webhookSelfServiceFeature: String {
        pref("WebhookSelfServiceFeature", default: "FALSE")
    }

    // MARK: - Log maintenance

    /// Number of days to retain log files in /Library/Logs/Patcher.
    /// Log files older than this are deleted during the cleanLogs run.
    /// Set to 0 to disable automatic log cleanup.
    /// Defaults to 90.
    var logRetentionDays: Int {
        prefs["LogRetentionDays"] as? Int ?? 90
    }

    // MARK: - Diagnostic

    /// Keys whose values are secrets and must never be displayed or logged.
    static let sensitiveKeys: Set<String> = ["GitHubToken"]

    /// Raw preference entries sorted alphabetically by key. For diagnostic display only.
    /// Values of `sensitiveKeys` are replaced with a redaction marker.
    var rawEntries: [(key: String, value: Any)] {
        prefs.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { entry in
                Preferences.sensitiveKeys.contains(entry.key)
                    ? (key: entry.key, value: "•••••••• (set, hidden)" as Any)
                    : (key: entry.key, value: entry.value)
            }
    }

    // MARK: - Private helpers

    private func pref(_ key: String, default defaultValue: String) -> String {
        guard let value = prefs[key] as? String, !value.isEmpty else { return defaultValue }
        return value
    }

    /// A string pref, or nil when it is missing or blank.
    private func optionalPref(_ key: String) -> String? {
        guard let value = (prefs[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }
}
