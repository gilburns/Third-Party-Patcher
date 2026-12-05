//
//  AppRemoval.swift
//
//  Shared types and pure policy for app removal (RemovalLabels): which paths may be
//  removed, which labels are eligible, and the state/history files patcher writes.
//  The removal pass itself (signature checks, quitting, deleting) lives in
//  patcher/AppRemover.swift.
//
//  Phase 1 removes drag-installed app bundles. Active launchd helpers and login items are
//  unloaded with the last copy, and blessed helpers deleted; a kept /Applications copy keeps
//  them instead. Anything a pkg installed, an active system extension, and anything whose
//  signature doesn't match the label's Team ID is refused and reported instead.
//

import Foundation

// MARK: - Preferences

enum RemovalMode: String, Codable {
    /// Log and record what would be removed; remove nothing.
    case report
    /// Remove the apps.
    case remove

    init(preference: String?) {
        switch preference?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "remove": self = .remove
        default:       self = .report
        }
    }
}

enum RemovalScope: String, Codable {
    /// Only copies under /Users/<name>/.
    case homeFolder
    /// Home folders and /Applications.
    case all

    init(preference: String?) {
        switch preference?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "all": self = .all
        default:    self = .homeFolder
        }
    }
}

enum RemovalRunningAppAction: String, Codable {
    /// Force-quit every running copy, then remove.
    case quit
    /// Leave a running app alone and try again next cycle.
    case wait

    init(preference: String?) {
        switch preference?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "wait": self = .wait
        default:     self = .quit
        }
    }
}

// MARK: - Path policy

/// Decides whether an app bundle at a given path may be removed. Pure: the caller
/// supplies the symlink-resolved path, so this can be unit-tested without a disk.
enum RemovalPathPolicy {

    enum Decision: Equatable {
        /// Removable. `homeOwner` is the short name of the home folder it lives in, or
        /// nil for /Applications.
        case allowed(homeOwner: String?)
        case rejected(Rejection)
    }

    enum Rejection: String, Equatable {
        /// Not a `.app` bundle named as the label expects.
        case notExpectedBundle
        /// Inside another bundle (e.g. a helper app within an app).
        case nestedBundle
        /// /Applications while RemovalScope is homeFolder.
        case outsideScope
        /// Somewhere removal never touches: /Volumes, /Users/Shared, ~/Library (iCloud
        /// Drive, CloudStorage, Containers), system locations, …
        case protectedLocation
        /// The bundle (or a folder above it) is a symlink that resolves elsewhere.
        case symlinked
        /// In a folder listed in RemovalExcludedHomeFolders.
        case excludedFolder
        /// Inside a git working tree in a home folder: almost certainly build output.
        case gitWorkTree
    }

    /// - Parameters:
    ///   - excludedHomeFolders: RemovalExcludedHomeFolders, already normalized (see
    ///     `normalizedExcludedFolder`): paths relative to each home folder, or absolute.
    ///   - hasGit: whether a folder directly contains `.git` (a folder, or a file in a
    ///     linked worktree or submodule). Injected so tests don't need a file system.
    static func evaluate(path: String, resolvedPath: String, expectedBundleName: String,
                         scope: RemovalScope, excludedHomeFolders: [String] = [],
                         hasGit: (String) -> Bool = folderHasGit) -> Decision {
        let name = (path as NSString).lastPathComponent
        guard name.lowercased().hasSuffix(".app"),
              name.caseInsensitiveCompare(expectedBundleName) == .orderedSame
        else { return .rejected(.notExpectedBundle) }

        // Any ".app" component above the bundle itself means it's nested in another bundle.
        let parents = (path as NSString).deletingLastPathComponent
        if (parents as NSString).pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) {
            return .rejected(.nestedBundle)
        }

        let raw = location(of: path)
        guard case .removable = raw.kind else { return .rejected(.protectedLocation) }

        // The real location must be the same kind of place, so a symlink can't point
        // removal somewhere it would never go.
        if standardized(path) != standardized(resolvedPath) {
            let real = location(of: resolvedPath)
            guard case .removable = real.kind, real.homeOwner == raw.homeOwner else {
                return .rejected(.symlinked)
            }
        }

        if let owner = raw.homeOwner {
            // Checked on the path as found and as resolved: either one being in an
            // excluded folder or a git working tree is enough to leave it alone.
            for candidate in Set([standardized(path), standardized(resolvedPath)]) {
                if isExcluded(candidate, owner: owner, excludedHomeFolders: excludedHomeFolders) {
                    return .rejected(.excludedFolder)
                }
                if isInGitWorkTree(candidate, owner: owner, hasGit: hasGit) {
                    return .rejected(.gitWorkTree)
                }
            }
        }

        if raw.homeOwner == nil && scope == .homeFolder {
            return .rejected(.outsideScope)
        }
        return .allowed(homeOwner: raw.homeOwner)
    }

    /// A RemovalExcludedHomeFolders entry as a clean path: relative to the home folder
    /// ("GitHub", "Projects/Builds"; a leading "~/" is dropped) or absolute ("/Users/jo/x").
    /// Nil for an empty entry, the home folder itself, or one that uses "..".
    static func normalizedExcludedFolder(_ entry: String) -> String? {
        var value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "~" { return nil }
        if value.hasPrefix("~/") { value.removeFirst(2) }
        let isAbsolute = value.hasPrefix("/")
        let parts = value.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return (isAbsolute ? "/" : "") + parts.joined(separator: "/")
    }

    /// At or below an excluded folder. Case-insensitive, like the default APFS volume.
    private static func isExcluded(_ path: String, owner: String, excludedHomeFolders: [String]) -> Bool {
        let lowered = path.lowercased()
        return excludedHomeFolders.contains { entry in
            let base = (entry.hasPrefix("/") ? entry : "/Users/\(owner)/\(entry)").lowercased()
            return lowered.hasPrefix(base + "/")
        }
    }

    /// Any folder between the home folder and the bundle contains `.git`. The home folder
    /// itself isn't checked: a dotfiles repo there would otherwise protect everything.
    private static func isInGitWorkTree(_ path: String, owner: String, hasGit: (String) -> Bool) -> Bool {
        let home = "/Users/\(owner)"
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > home.count, folder.hasPrefix(home + "/") {
            if hasGit(folder) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    static func folderHasGit(_ folder: String) -> Bool {
        FileManager.default.fileExists(atPath: folder + "/.git")
    }

    private enum Kind { case removable, protected }

    private static func location(of path: String) -> (kind: Kind, homeOwner: String?) {
        let parts = (standardized(path) as NSString).pathComponents   // ["/", "Users", "jo", …]
        guard parts.count >= 3, parts[0] == "/" else { return (.protected, nil) }

        switch parts[1] {
        case "Applications":
            return (.removable, nil)
        case "Users":
            // /Users/<name>/<something>/…/X.app — at least one folder below the home.
            guard parts.count >= 4 else { return (.protected, nil) }
            let owner = parts[2]
            if owner == "Shared" || owner.hasPrefix(".") { return (.protected, nil) }
            let first = parts[3]
            // ~/Library holds iCloud Drive, CloudStorage (OneDrive, Dropbox, …) and app
            // containers: deleting there can sync the deletion to other devices.
            if first == "Library" || first == ".Trash" { return (.protected, nil) }
            return (.removable, owner)
        default:
            return (.protected, nil)
        }
    }

    private static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}

// MARK: - Label identity

/// What removal needs to know about a label: enough to find its app and check that a
/// bundle really is that app. Cached in Removal/Identities/<label>.plist so the removal
/// pass doesn't run label scripts every cycle.
struct RemovalIdentity: Codable, Equatable {
    let label: String
    let name: String
    let appName: String
    let expectedTeamID: String
    let packageID: String
    let type: String
    /// Effective labels version the identity was read from; refreshed when it changes.
    let labelsVersion: String
    let resolvedAt: Date

    /// "Foo.app": appName when the label sets one, else name + ".app".
    var bundleName: String {
        let base = appName.isEmpty ? name : appName
        return base.lowercased().hasSuffix(".app") ? base : base + ".app"
    }

    /// Name shown to the user and in reports.
    var displayName: String {
        if !name.isEmpty { return name }
        return (bundleName as NSString).deletingPathExtension
    }

    enum Refusal: String {
        /// Installed by a pkg: other payloads may live outside the bundle.
        case pkgDelivered
        /// No Team ID to verify bundles against.
        case noTeamID
        /// The label names no app bundle.
        case noAppName
    }

    /// Why phase 1 won't remove this label's app at all, or nil when it may.
    var refusal: Refusal? {
        if name.isEmpty && appName.isEmpty { return .noAppName }
        if !packageID.isEmpty || type.lowercased().contains("pkg") { return .pkgDelivered }
        if expectedTeamID.isEmpty { return .noTeamID }
        return nil
    }

    init(label: String, name: String, appName: String, expectedTeamID: String,
         packageID: String, type: String, labelsVersion: String, resolvedAt: Date = Date()) {
        self.label = label
        self.name = name
        self.appName = appName
        self.expectedTeamID = expectedTeamID
        self.packageID = packageID
        self.type = type
        self.labelsVersion = labelsVersion
        self.resolvedAt = resolvedAt
    }

    /// Builds an identity from label script output (or a Discovered/Scanned plist).
    /// nil when it names neither an app nor a type.
    init?(label: String, output: [String: Any], labelsVersion: String) {
        func string(_ key: String) -> String {
            ((output[key] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        }
        let name = string("name"), appName = string("appName"), type = string("type")
        guard !(name.isEmpty && appName.isEmpty), !type.isEmpty else { return nil }
        self.init(label: label, name: name, appName: appName,
                  expectedTeamID: string("expectedTeamID"), packageID: string("packageID"),
                  type: type, labelsVersion: labelsVersion)
    }

    static func url(for label: String) -> URL {
        AppConstants.removalIdentitiesFolderURL.appendingPathComponent("\(label).plist")
    }

    static func load(label: String) -> RemovalIdentity? {
        guard let data = try? Data(contentsOf: url(for: label)) else { return nil }
        return try? PropertyListDecoder().decode(RemovalIdentity.self, from: data)
    }

    func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        do {
            try FileManager.default.createDirectory(at: AppConstants.removalIdentitiesFolderURL,
                                                    withIntermediateDirectories: true)
            try encoder.encode(self).write(to: Self.url(for: label), options: .atomic)
        } catch {
            Logger.log("⚠️ Removal: failed to save identity for \(label): \(error)")
        }
    }
}

// MARK: - Embedded components

/// Something an app keeps in Contents/Library that the system can run apart from the app.
/// Shipping one isn't a reason to refuse removal; one that is active outside the bundle is.
struct EmbeddedComponent: Hashable {
    enum Kind: String {
        /// Contents/Library/SystemExtensions/*.systemextension
        case systemExtension = "system extension"
        /// Contents/Library/LaunchServices/<label> (SMJobBless), installed into
        /// /Library/PrivilegedHelperTools with a plist in /Library/LaunchDaemons.
        case privilegedHelper = "privileged helper"
        /// Contents/Library/LaunchDaemons/*.plist (SMAppService.daemon)
        case launchDaemon = "launch daemon"
        /// Contents/Library/LaunchAgents/*.plist (SMAppService.agent)
        case launchAgent = "launch agent"
        /// Contents/Library/LoginItems/*.app (SMLoginItemSetEnabled / SMAppService.loginItem)
        case loginItem = "login item"
        /// An item whose label or bundle ID couldn't be read: always treated as active.
        case unrecognized = "unrecognized item"
    }

    let kind: Kind
    /// Bundle ID (system extension, login item), launchd label (helper, daemon, agent), or
    /// the item's path inside Contents/Library (unrecognized).
    let identifier: String

    var description: String { "\(kind.rawValue) \(identifier)" }

    static let folders = ["SystemExtensions", "LaunchServices", "LoginItems", "LaunchDaemons", "LaunchAgents"]

    /// The components in a bundle's Contents/Library. Reads files only; whether each one
    /// is active is a separate question (see `EmbeddedComponentPolicy`).
    static func inventory(bundlePath: String, fileManager fm: FileManager = .default) -> [EmbeddedComponent] {
        let library = "\(bundlePath)/Contents/Library"
        func items(_ folder: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: "\(library)/\(folder)")) ?? [])
                .filter { !$0.hasPrefix(".") }.sorted()
        }
        func plist(_ path: String) -> [String: Any]? {
            NSDictionary(contentsOfFile: path) as? [String: Any]
        }
        func bundleID(_ bundle: String) -> String? {
            let id = plist("\(bundle)/Contents/Info.plist")?["CFBundleIdentifier"] as? String
            return (id?.isEmpty ?? true) ? nil : id
        }
        func unrecognized(_ folder: String, _ name: String) -> EmbeddedComponent {
            EmbeddedComponent(kind: .unrecognized, identifier: "\(folder)/\(name)")
        }

        var found: [EmbeddedComponent] = []

        for name in items("SystemExtensions") {
            if name.hasSuffix(".systemextension"), let id = bundleID("\(library)/SystemExtensions/\(name)") {
                found.append(EmbeddedComponent(kind: .systemExtension, identifier: id))
            } else {
                found.append(unrecognized("SystemExtensions", name))
            }
        }

        // A blessed helper's file name is its launchd label. SMPrivilegedExecutables names
        // the same labels; any it adds are checked too.
        var helpers = items("LaunchServices")
        if !helpers.isEmpty,
           let declared = plist("\(bundlePath)/Contents/Info.plist")?["SMPrivilegedExecutables"] as? [String: Any] {
            helpers += declared.keys.sorted().filter { !helpers.contains($0) }
        }
        found += helpers.map { EmbeddedComponent(kind: .privilegedHelper, identifier: $0) }

        // Plists name the jobs; anything else in these folders is a program a plist runs.
        // A folder with no readable plist at all can't be identified, so it counts as active.
        for (folder, kind) in [("LaunchDaemons", Kind.launchDaemon), ("LaunchAgents", Kind.launchAgent)] {
            let names = items(folder)
            let plists = names.filter { $0.lowercased().hasSuffix(".plist") }
            for name in plists {
                if let label = plist("\(library)/\(folder)/\(name)")?["Label"] as? String, !label.isEmpty {
                    found.append(EmbeddedComponent(kind: kind, identifier: label))
                } else {
                    found.append(unrecognized(folder, name))
                }
            }
            if plists.isEmpty { found += names.map { unrecognized(folder, $0) } }
        }

        for name in items("LoginItems") {
            if name.hasSuffix(".app"), let id = bundleID("\(library)/LoginItems/\(name)") {
                found.append(EmbeddedComponent(kind: .loginItem, identifier: id))
            } else {
                found.append(unrecognized("LoginItems", name))
            }
        }
        return found
    }
}

/// Whether a component is running or registered outside the bundle right now.
enum ComponentActivity: Equatable {
    /// Not installed, loaded or activated: removing the bundle leaves nothing behind.
    case dormant
    case active
    /// An activated system extension, with the paths of the app copies that activated it
    /// (`originPath` in /Library/SystemExtensions/db.plist). Empty when unknown.
    case activatedSystemExtension(origins: [String])
}

/// Decides what embedded components mean for removing one copy of an app. Pure: the
/// caller supplies each component's activity and which other copies are kept.
enum EmbeddedComponentPolicy {

    enum Decision: Equatable {
        /// The bundle ships no components.
        case none
        /// It ships components, but none is active: removable as a plain app.
        case dormant([EmbeddedComponent])
        /// Some are active, but a kept /Applications copy of the same app uses them: remove
        /// only this copy and leave them registered.
        case siblingSurvives(active: [EmbeddedComponent])
        /// Some are active and this is the last copy: unload and delete them along with the
        /// app (see `ComponentCleanupPlanner`).
        case cleanup(active: [EmbeddedComponent])
        /// Some are active and another copy that removal leaves alone (an excluded folder, a
        /// git working tree, ~/Library…) may still use them: refused.
        case keptElsewhere(active: [EmbeddedComponent], keptCopy: String)
        /// Some can't be cleaned up (an activated system extension, an unrecognized item):
        /// refused.
        case refused(active: [EmbeddedComponent])
    }

    /// - Parameters:
    ///   - bundlePaths: the copy's path as found and as resolved, to match a system
    ///     extension's origin against.
    ///   - hasSurvivor: whether a verified /Applications copy of the same app is being kept.
    ///     Only asked when something is active, since checking it can mean a signature check.
    ///   - keptCopy: another copy of the same app that removal leaves in place, if any.
    ///     Only asked before cleaning up.
    static func decide(components: [EmbeddedComponent],
                       activity: (EmbeddedComponent) -> ComponentActivity,
                       bundlePaths: [String],
                       hasSurvivor: () -> Bool,
                       keptCopy: () -> String? = { nil }) -> Decision {
        guard !components.isEmpty else { return .none }
        let observed = components.map { ($0, activity($0)) }
        let active = observed.filter { $0.1 != .dormant }
        guard !active.isEmpty else { return .dormant(components) }

        // An activated system extension keeps running from its copy in /Library/SystemExtensions,
        // and only the app that activated it can deactivate it. If that's this copy — or it
        // can't be told — removing this copy would orphan it, survivor or not.
        let ownsActiveExtension = active.contains { component, state in
            guard component.kind == .systemExtension else { return false }
            guard case .activatedSystemExtension(let origins) = state, !origins.isEmpty else { return true }
            return origins.contains { origin in
                bundlePaths.contains { origin.hasPrefix(($0.hasSuffix("/") ? $0 : $0 + "/")) }
            }
        }
        let activeComponents = active.map(\.0)
        if !ownsActiveExtension && hasSurvivor() { return .siblingSurvives(active: activeComponents) }
        guard activeComponents.allSatisfy(\.kind.isCleanable) else { return .refused(active: activeComponents) }
        if let kept = keptCopy() { return .keptElsewhere(active: activeComponents, keptCopy: kept) }
        return .cleanup(active: activeComponents)
    }
}

extension EmbeddedComponent.Kind {
    /// Whether removal can take it down along with the app: a launchd job it can boot out,
    /// and for a blessed helper, files it can delete. A system extension can only be
    /// deactivated by its own app; an unrecognized item can't be identified.
    var isCleanable: Bool {
        switch self {
        case .privilegedHelper, .launchDaemon, .launchAgent, .loginItem: return true
        case .systemExtension, .unrecognized: return false
        }
    }
}

// MARK: - Component cleanup

/// What's installed for a blessed (SMJobBless) helper label.
struct PrivilegedHelperInstall: Equatable {
    var plistExists: Bool
    /// `Program`, else `ProgramArguments[0]`, from /Library/LaunchDaemons/<label>.plist.
    var plistProgram: String?
    var toolExists: Bool
    /// Team ID of /Library/PrivilegedHelperTools/<label> when its signature is valid; nil
    /// when it's unsigned, invalid or missing.
    var toolTeamID: String?

    static func plistPath(_ label: String) -> String { "/Library/LaunchDaemons/\(label).plist" }
    static func toolPath(_ label: String) -> String { "/Library/PrivilegedHelperTools/\(label)" }
}

/// The steps that take an app's active components down with its last copy.
struct ComponentCleanupPlan: Equatable {
    /// launchctl service targets to boot out before the app is quit, so nothing relaunches
    /// it: "system/<label>", "gui/<uid>/<label>".
    var bootouts: [String] = []
    /// Files to delete once the bundle is gone: a blessed helper's tool and plist.
    var deletions: [String] = []
    /// Helpers left in place because another installed app ships the same label.
    var sharedHelpers: [String] = []

    var isEmpty: Bool { bootouts.isEmpty && deletions.isEmpty && sharedHelpers.isEmpty }

    /// One clause per kind of step, for the log.
    func describe(done: Bool) -> String {
        var parts: [String] = []
        if !bootouts.isEmpty {
            parts.append("\(done ? "unloaded" : "would unload") \(bootouts.joined(separator: ", "))")
        }
        if !deletions.isEmpty {
            parts.append("\(done ? "deleted" : "would delete") \(deletions.joined(separator: ", "))")
        }
        if !sharedHelpers.isEmpty {
            parts.append("left shared \(sharedHelpers.joined(separator: ", "))")
        }
        return parts.joined(separator: "; ")
    }
}

/// Builds the cleanup for a copy whose active components are all cleanable. Pure: the
/// caller supplies what is loaded and installed.
enum ComponentCleanupPlanner {

    enum Result: Equatable {
        case plan(ComponentCleanupPlan)
        /// Something installed under the app's labels isn't verifiably the app's: the copy is
        /// refused and nothing is touched.
        case refused(String)
    }

    /// - Parameters:
    ///   - loadedServices: the launchctl targets where a component is loaded right now.
    ///   - helperInstall: what's installed for a blessed helper label.
    ///   - otherAppsShipping: other installed apps that ship a helper label (not this copy).
    static func plan(active: [EmbeddedComponent], expectedTeamID: String,
                     loadedServices: (EmbeddedComponent) -> [String],
                     helperInstall: (String) -> PrivilegedHelperInstall,
                     otherAppsShipping: (String) -> [String]) -> Result {
        var plan = ComponentCleanupPlan()
        for component in active {
            switch component.kind {
            case .launchDaemon, .launchAgent, .loginItem:
                plan.bootouts += loadedServices(component)

            case .privilegedHelper:
                let label = component.identifier
                // Firefox and Thunderbird both ship org.mozilla.updater: the other app still needs it.
                let others = otherAppsShipping(label)
                if !others.isEmpty {
                    plan.sharedHelpers.append("\(component.description) (also in \(others.joined(separator: ", ")))")
                    continue
                }
                let install = helperInstall(label)
                let toolPath = PrivilegedHelperInstall.toolPath(label)
                if install.plistExists, install.plistProgram != toolPath {
                    return .refused("\(PrivilegedHelperInstall.plistPath(label)) runs \(install.plistProgram ?? "nothing readable"), not \(toolPath)")
                }
                if install.toolExists, install.toolTeamID != expectedTeamID {
                    return .refused("\(toolPath) is not validly signed by Team ID \(expectedTeamID)")
                }
                plan.bootouts += loadedServices(component)
                if install.toolExists { plan.deletions.append(toolPath) }
                if install.plistExists { plan.deletions.append(PrivilegedHelperInstall.plistPath(label)) }

            case .systemExtension, .unrecognized:
                return .refused("\(component.description) can't be cleaned up")
            }
        }
        return .plan(plan)
    }
}

// MARK: - Outcomes

/// What happened to one app bundle on one removal pass. Recorded in Removal/history.json
/// and the log whenever it differs from the last outcome for that path.
enum RemovalOutcome: String, Codable {
    /// Report mode: would be removed.
    case candidate
    /// Removed.
    case removed
    /// Not removed, and won't be until something changes (signature, scope, label type…).
    case refused
    /// Not removed this time; tried again next cycle (app running with RemovalRunningAppAction = wait).
    case skipped
    /// Removal was attempted and failed.
    case failed
    /// A path reported earlier is no longer there (removed by someone else).
    case gone
}

/// Short, stable reason codes for logs, history and reports.
enum RemovalReason: String, Codable {
    case pkgDelivered, noTeamID, noAppName
    case requiredLabel
    case identityUnavailable
    case notExpectedBundle, nestedBundle, outsideScope, protectedLocation, symlinked
    case excludedFolder, gitWorkTree
    case appStore
    case unsigned, signatureInvalid, teamIDMismatch
    case embeddedComponents
    case keptCopyUsesComponents, componentNotVerified, componentUnloadFailed
    case appRunning
    case permissionDenied
    case deleteFailed
    case quitFailed

    init(_ refusal: RemovalIdentity.Refusal) {
        switch refusal {
        case .pkgDelivered: self = .pkgDelivered
        case .noTeamID:     self = .noTeamID
        case .noAppName:    self = .noAppName
        }
    }

    init(_ rejection: RemovalPathPolicy.Rejection) {
        switch rejection {
        case .notExpectedBundle: self = .notExpectedBundle
        case .nestedBundle:      self = .nestedBundle
        case .outsideScope:      self = .outsideScope
        case .protectedLocation: self = .protectedLocation
        case .symlinked:         self = .symlinked
        case .excludedFolder:    self = .excludedFolder
        case .gitWorkTree:       self = .gitWorkTree
        }
    }

    /// One line an admin can act on.
    var explanation: String {
        switch self {
        case .pkgDelivered:       return "installed by a pkg — app-only removal can't remove everything it installed"
        case .noTeamID:           return "the label has no expectedTeamID to verify the app against"
        case .noAppName:          return "the label names no app bundle"
        case .requiredLabel:      return "also listed in RequiredLabels — RequiredLabels wins, so it is not removed"
        case .identityUnavailable: return "the label's name and Team ID could not be read (label missing or failed to run) — will retry"
        case .notExpectedBundle:  return "not the app bundle the label expects"
        case .nestedBundle:       return "inside another app bundle"
        case .outsideScope:       return "outside RemovalScope (homeFolder) — set RemovalScope to 'all' to remove copies in /Applications"
        case .protectedLocation:  return "in a location removal never touches"
        case .symlinked:          return "reached through a symlink that points elsewhere"
        case .excludedFolder:     return "in a folder listed in RemovalExcludedHomeFolders"
        case .gitWorkTree:        return "inside a git working tree — likely build output, so it is left alone"
        case .appStore:           return "an App Store install"
        case .unsigned:           return "not signed with a Team ID"
        case .signatureInvalid:   return "its code signature is invalid"
        case .teamIDMismatch:     return "signed by a different Team ID than the label expects"
        case .embeddedComponents: return "has a system extension or unrecognized item active outside the app that removal can't take down with it"
        case .keptCopyUsesComponents: return "its helpers or login items are active, and another copy that removal leaves alone may still use them"
        case .componentNotVerified: return "a helper installed under its label isn't verifiably this app's, so it is left alone"
        case .componentUnloadFailed: return "its helpers or login items could not be unloaded"
        case .appRunning:         return "running (RemovalRunningAppAction = wait)"
        case .permissionDenied:   return "permission denied — grant patcher Full Disk Access with a PPPC profile"
        case .deleteFailed:       return "could not be deleted"
        case .quitFailed:         return "could not be quit"
        }
    }
}

// MARK: - History

/// One recorded removal decision. Kept apart from the per-label patch history so removal
/// labels don't show up in patching reports.
struct RemovalRecord: Codable, Equatable {
    let date: Date
    let label: String
    let name: String
    let path: String
    let outcome: RemovalOutcome
    let reason: RemovalReason?
    let mode: RemovalMode
    var bundleID: String?
    var version: String?
    var teamID: String?
    /// Short name of the home folder the app was in; nil for /Applications.
    var homeOwner: String?
    /// Processes quit to remove it.
    var quitProcesses: [String]?
    /// Embedded components that decided the outcome: the dormant ones of a removed copy,
    /// the ones a kept copy still uses, or the active ones that refused it.
    var components: [String]?
    /// What was done to those components with the app: launchd jobs unloaded, helper files
    /// deleted, shared helpers left in place.
    var cleanup: [String]?
}

enum RemovalHistory {
    /// Oldest records are dropped beyond this.
    static let maxRecords = 1000

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func load() -> [RemovalRecord] {
        guard let data = try? Data(contentsOf: AppConstants.removalHistoryFileURL) else { return [] }
        return (try? decoder.decode([RemovalRecord].self, from: data)) ?? []
    }

    static func append(_ records: [RemovalRecord]) {
        guard !records.isEmpty else { return }
        let all = Array((load() + records).suffix(maxRecords))
        do {
            try FileManager.default.createDirectory(at: AppConstants.removalFolderURL,
                                                    withIntermediateDirectories: true)
            try encoder.encode(all).write(to: AppConstants.removalHistoryFileURL, options: .atomic)
        } catch {
            Logger.log("⚠️ Removal: failed to save history: \(error)")
        }
    }
}

// MARK: - State

/// What the last removal pass saw at each path, so unchanged findings aren't logged,
/// recorded or re-verified every cycle.
struct RemovalState: Codable, Equatable {

    struct PathState: Codable, Equatable {
        /// Version + modification date of the bundle: a change means it was replaced.
        var fingerprint: String
        /// Result of the signature / contents checks for this fingerprint (nil = passed).
        var verdict: RemovalReason?
        var outcome: RemovalOutcome
        var reason: RemovalReason?
        var mode: RemovalMode
    }

    /// label → path → state.
    var labels: [String: [String: PathState]] = [:]
    /// label → refusal last logged for the label as a whole (pkg label, no Team ID…).
    var labelRefusals: [String: RemovalReason] = [:]
    /// Bundles renamed aside for deletion whose delete didn't finish; retried each pass.
    var pendingDeletes: [String] = []
    /// label → last attempt to read its identity by running the label script.
    var identityAttempts: [String: IdentityAttempt] = [:]

    struct IdentityAttempt: Codable, Equatable {
        var labelsVersion: String
        var date: Date
    }

    /// How long a failed identity lookup waits before running the label script again,
    /// unless the labels version changes first.
    static let identityRetryInterval: TimeInterval = 6 * 60 * 60

    init() {}

    // Missing keys decode as empty, so a field added later doesn't reset the whole state.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        labels           = try c.decodeIfPresent([String: [String: PathState]].self, forKey: .labels) ?? [:]
        labelRefusals    = try c.decodeIfPresent([String: RemovalReason].self, forKey: .labelRefusals) ?? [:]
        pendingDeletes   = try c.decodeIfPresent([String].self, forKey: .pendingDeletes) ?? []
        identityAttempts = try c.decodeIfPresent([String: IdentityAttempt].self, forKey: .identityAttempts) ?? [:]
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    static func load() -> RemovalState {
        guard let data = try? Data(contentsOf: AppConstants.removalStateFileURL),
              let state = try? JSONDecoder().decode(RemovalState.self, from: data)
        else { return RemovalState() }
        return state
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: AppConstants.removalFolderURL,
                                                    withIntermediateDirectories: true)
            try Self.encoder.encode(self).write(to: AppConstants.removalStateFileURL, options: .atomic)
        } catch {
            Logger.log("⚠️ Removal: failed to save state: \(error)")
        }
    }

    /// Whether this outcome for `path` is news: a different outcome or reason than last
    /// time, or a different mode. Unchanged findings are not logged or recorded again.
    func isNews(label: String, path: String, outcome: RemovalOutcome,
                reason: RemovalReason?, mode: RemovalMode) -> Bool {
        guard let last = labels[label]?[path] else { return true }
        return last.outcome != outcome || last.reason != reason || last.mode != mode
    }
}
