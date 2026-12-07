//
//  AppRemovalTests.swift
//  patcherTests
//
//  App removal (RemovalLabels): preference parsing, the path policy, label eligibility,
//  state bookkeeping and backward-compatible decoding. Pure logic only — nothing is
//  removed or signed here.
//

import Testing
import Foundation

// MARK: - Preferences

struct RemovalPreferenceTests {

    @Test func defaultsAreReportHomeFolderQuitNotify() {
        let prefs = Preferences(testPrefs: [:])
        #expect(prefs.removalLabels.isEmpty)
        #expect(prefs.removalMode == .report)
        #expect(prefs.removalScope == .homeFolder)
        #expect(prefs.removalRunningAppAction == .quit)
        #expect(prefs.removalNotifyUser)
    }

    @Test func parsesValuesCaseInsensitively() {
        let prefs = Preferences(testPrefs: ["RemovalMode": "Remove", "RemovalScope": " ALL ",
                                            "RemovalRunningAppAction": "wait", "RemovalNotifyUser": false])
        #expect(prefs.removalMode == .remove)
        #expect(prefs.removalScope == .all)
        #expect(prefs.removalRunningAppAction == .wait)
        #expect(!prefs.removalNotifyUser)
    }

    @Test func unknownValuesFallBackToSafeDefaults() {
        let prefs = Preferences(testPrefs: ["RemovalMode": "delete", "RemovalScope": "everywhere",
                                            "RemovalRunningAppAction": "prompt"])
        #expect(prefs.removalMode == .report)
        #expect(prefs.removalScope == .homeFolder)
        #expect(prefs.removalRunningAppAction == .quit)
    }

    @Test func removalLabelsAreSpaceSeparatedAndDeduplicated() {
        let prefs = Preferences(testPrefs: ["RemovalLabels": "  zoom  slack zoom "])
        #expect(prefs.removalLabels == ["zoom", "slack"])
    }

    @Test func requiredLabelsWinOverRemovalLabels() {
        let prefs = Preferences(testPrefs: ["RemovalLabels": "zoom slack", "RequiredLabels": "slack"])
        #expect(prefs.removalLabelsConfigured == ["zoom", "slack"])
        #expect(prefs.removalLabels == ["zoom"])
    }

    @Test func patchersOwnLabelIsNeverRemoved() {
        let prefs = Preferences(testPrefs: ["RemovalLabels": "\(SelfUpdate.label) zoom"])
        #expect(prefs.removalLabels == ["zoom"])
    }

    @Test func removeModeTakesRemovalLabelsOutOfPatching() {
        let prefs = Preferences(testPrefs: ["RemovalLabels": "zoom", "RemovalMode": "remove",
                                            "OptionalLabels": "slack zoom firefox"])
        #expect(prefs.removalLabelsExcludedFromPatching == ["zoom"])
        #expect(prefs.optionalLabels == ["slack", "firefox"])
    }

    @Test func reportModeLeavesPatchingAlone() {
        let prefs = Preferences(testPrefs: ["RemovalLabels": "zoom", "OptionalLabels": "slack zoom firefox"])
        #expect(prefs.removalLabels == ["zoom"])
        #expect(prefs.removalLabelsExcludedFromPatching.isEmpty)
        #expect(prefs.optionalLabels == ["slack", "zoom", "firefox"])
    }
}

// MARK: - Path policy

struct RemovalPathPolicyTests {

    private func decide(_ path: String, resolved: String? = nil, bundle: String = "Zoom.app",
                        scope: RemovalScope = .homeFolder) -> RemovalPathPolicy.Decision {
        RemovalPathPolicy.evaluate(path: path, resolvedPath: resolved ?? path,
                                   expectedBundleName: bundle, scope: scope)
    }

    @Test func homeFolderLocationsAreAllowedWithTheirOwner() {
        #expect(decide("/Users/jo/Applications/Zoom.app") == .allowed(homeOwner: "jo"))
        #expect(decide("/Users/jo/Downloads/Zoom.app") == .allowed(homeOwner: "jo"))
        #expect(decide("/Users/jo/Desktop/stuff/Zoom.app") == .allowed(homeOwner: "jo"))
    }

    @Test func applicationsNeedScopeAll() {
        #expect(decide("/Applications/Zoom.app") == .rejected(.outsideScope))
        #expect(decide("/Applications/Zoom.app", scope: .all) == .allowed(homeOwner: nil))
        #expect(decide("/Applications/Utilities/Zoom.app", scope: .all) == .allowed(homeOwner: nil))
    }

    @Test func protectedLocationsAreRejectedInEveryScope() {
        for scope in [RemovalScope.homeFolder, .all] {
            for path in ["/Users/jo/Library/Mobile Documents/com~apple~CloudDocs/Zoom.app",
                         "/Users/jo/Library/CloudStorage/OneDrive-Contoso/Zoom.app",
                         "/Users/jo/.Trash/Zoom.app",
                         "/Users/Shared/Zoom.app",
                         "/Volumes/USB/Zoom.app",
                         "/System/Applications/Zoom.app",
                         "/Library/Zoom.app",
                         "/opt/Zoom.app",
                         "/Users/Zoom.app"] {
                #expect(decide(path, scope: scope) == .rejected(.protectedLocation), "\(path)")
            }
        }
    }

    @Test func bundleDirectlyInHomeRootIsAllowed() {
        #expect(decide("/Users/jo/Zoom.app") == .allowed(homeOwner: "jo"))
    }

    @Test func nestedBundlesAreRejected() {
        #expect(decide("/Applications/Other.app/Contents/Helpers/Zoom.app", scope: .all) == .rejected(.nestedBundle))
        #expect(decide("/Users/jo/Applications/Suite.app/Contents/Zoom.app") == .rejected(.nestedBundle))
    }

    @Test func onlyTheExpectedBundleNameMatches() {
        #expect(decide("/Users/jo/Applications/Zoom Beta.app") == .rejected(.notExpectedBundle))
        #expect(decide("/Users/jo/Applications/Zoom") == .rejected(.notExpectedBundle))
        #expect(decide("/Users/jo/Applications/zoom.app") == .allowed(homeOwner: "jo"))
    }

    @Test func symlinksMustStayInTheSameKindOfPlace() {
        // A folder in the path symlinks into ~/Library (e.g. iCloud Drive's Desktop & Documents).
        #expect(decide("/Users/jo/Desktop/Zoom.app",
                       resolved: "/Users/jo/Library/Mobile Documents/com~apple~CloudDocs/Desktop/Zoom.app")
                == .rejected(.symlinked))
        // Points into another user's home.
        #expect(decide("/Users/jo/Applications/Zoom.app", resolved: "/Users/sam/Applications/Zoom.app")
                == .rejected(.symlinked))
        // Points into the system.
        #expect(decide("/Applications/Zoom.app", resolved: "/System/Applications/Zoom.app", scope: .all)
                == .rejected(.symlinked))
        // Resolves within the same home: fine.
        #expect(decide("/Users/jo/Applications/Zoom.app", resolved: "/Users/jo/Apps/Zoom.app")
                == .allowed(homeOwner: "jo"))
    }

    @Test func dotDotCannotEscape() {
        #expect(decide("/Users/jo/../../System/Applications/Zoom.app", scope: .all) == .rejected(.protectedLocation))
    }

    // MARK: Excluded home folders

    private func decideExcluding(_ path: String, _ excluded: [String], resolved: String? = nil,
                                 gitFolders: Set<String> = []) -> RemovalPathPolicy.Decision {
        RemovalPathPolicy.evaluate(path: path, resolvedPath: resolved ?? path, expectedBundleName: "Zoom.app",
                                   scope: .all, excludedHomeFolders: excluded,
                                   hasGit: { gitFolders.contains($0) })
    }

    @Test func excludedFoldersApplyToEveryHome() {
        let excluded = ["GitHub", "Projects/Builds"]
        #expect(decideExcluding("/Users/jo/GitHub/repo/build/Zoom.app", excluded) == .rejected(.excludedFolder))
        #expect(decideExcluding("/Users/sam/GitHub/Zoom.app", excluded) == .rejected(.excludedFolder))
        #expect(decideExcluding("/Users/jo/Projects/Builds/Zoom.app", excluded) == .rejected(.excludedFolder))
        #expect(decideExcluding("/Users/jo/Projects/Zoom.app", excluded) == .allowed(homeOwner: "jo"))
        #expect(decideExcluding("/Users/jo/Downloads/Zoom.app", excluded) == .allowed(homeOwner: "jo"))
    }

    @Test func excludedFolderMatchesWholeNamesCaseInsensitively() {
        #expect(decideExcluding("/Users/jo/github/Zoom.app", ["GitHub"]) == .rejected(.excludedFolder))
        #expect(decideExcluding("/Users/jo/GitHubStuff/Zoom.app", ["GitHub"]) == .allowed(homeOwner: "jo"))
    }

    @Test func absoluteExcludedFolderAppliesToThatPathOnly() {
        let excluded = ["/Users/jo/Tools"]
        #expect(decideExcluding("/Users/jo/Tools/Zoom.app", excluded) == .rejected(.excludedFolder))
        #expect(decideExcluding("/Users/sam/Tools/Zoom.app", excluded) == .allowed(homeOwner: "sam"))
    }

    @Test func excludedFolderReachedThroughSymlinkIsExcluded() {
        #expect(decideExcluding("/Users/jo/Apps/Zoom.app", ["GitHub"], resolved: "/Users/jo/GitHub/x/Zoom.app")
                == .rejected(.excludedFolder))
    }

    @Test func excludedFoldersDontAffectApplications() {
        #expect(decideExcluding("/Applications/Zoom.app", ["GitHub"]) == .allowed(homeOwner: nil))
    }

    @Test func entriesAreNormalized() {
        #expect(RemovalPathPolicy.normalizedExcludedFolder(" GitHub/ ") == "GitHub")
        #expect(RemovalPathPolicy.normalizedExcludedFolder("~/Projects//Builds") == "Projects/Builds")
        #expect(RemovalPathPolicy.normalizedExcludedFolder("/Users/jo/Tools/") == "/Users/jo/Tools")
        #expect(RemovalPathPolicy.normalizedExcludedFolder("Intune PPPC Utility") == "Intune PPPC Utility")
        for bad in ["", "  ", "~", "~/", "/", ".", "../Shared", "GitHub/../Downloads"] {
            #expect(RemovalPathPolicy.normalizedExcludedFolder(bad) == nil, "\(bad)")
        }
    }

    @Test func excludedHomeFoldersPreference() {
        #expect(Preferences(testPrefs: [:]).removalExcludedHomeFolders.isEmpty)
        let list = Preferences(testPrefs: ["RemovalExcludedHomeFolders": ["GitHub", "~/github", "", "My Builds"]])
        #expect(list.removalExcludedHomeFolders == ["GitHub", "My Builds"])
        let single = Preferences(testPrefs: ["RemovalExcludedHomeFolders": "Intune PPPC Utility"])
        #expect(single.removalExcludedHomeFolders == ["Intune PPPC Utility"])
    }

    // MARK: Git working trees

    @Test func copiesInsideAGitWorkTreeAreRejected() {
        let git: Set<String> = ["/Users/jo/Code/repo"]
        #expect(decideExcluding("/Users/jo/Code/repo/build/Release/Zoom.app", [], gitFolders: git)
                == .rejected(.gitWorkTree))
        #expect(decideExcluding("/Users/jo/Code/repo/Zoom.app", [], gitFolders: git) == .rejected(.gitWorkTree))
        #expect(decideExcluding("/Users/jo/Code/Zoom.app", [], gitFolders: git) == .allowed(homeOwner: "jo"))
    }

    @Test func aGitRepoInTheHomeFolderItselfDoesNotProtectEverything() {
        #expect(decideExcluding("/Users/jo/Downloads/Zoom.app", [], gitFolders: ["/Users/jo"])
                == .allowed(homeOwner: "jo"))
    }

    @Test func gitGuardDoesNotApplyToApplications() {
        #expect(decideExcluding("/Applications/Zoom.app", [], gitFolders: ["/Applications"]) == .allowed(homeOwner: nil))
    }

    @Test func realGitCheckFindsAFolderOrAFile() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("gitcheck-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo"), worktree = base.appendingPathComponent("wt")
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: x".utf8).write(to: worktree.appendingPathComponent(".git"))
        #expect(RemovalPathPolicy.folderHasGit(repo.path))
        #expect(RemovalPathPolicy.folderHasGit(worktree.path))
        #expect(!RemovalPathPolicy.folderHasGit(base.path))
    }
}

// MARK: - Label identity

struct RemovalIdentityTests {

    private func identity(name: String = "Zoom", appName: String = "", teamID: String = "BJ4HAAB9B3",
                          packageID: String = "", type: String = "dmg") -> RemovalIdentity {
        RemovalIdentity(label: "zoom", name: name, appName: appName, expectedTeamID: teamID,
                        packageID: packageID, type: type, labelsVersion: "v1")
    }

    @Test func bundleNameComesFromAppNameThenName() {
        #expect(identity().bundleName == "Zoom.app")
        #expect(identity(appName: "zoom.us.app").bundleName == "zoom.us.app")
        #expect(identity(appName: "zoom.us").bundleName == "zoom.us.app")
    }

    @Test func dragInstalledAppIsEligible() {
        for type in ["dmg", "zip", "tbz", "appInDmgInZip"] {
            #expect(identity(type: type).refusal == nil, "\(type)")
        }
    }

    @Test func pkgDeliveredLabelsAreRefused() {
        #expect(identity(packageID: "us.zoom.pkg.videomeeting").refusal == .pkgDelivered)
        for type in ["pkg", "pkgInDmg", "pkgInZip"] {
            #expect(identity(type: type).refusal == .pkgDelivered, "\(type)")
        }
    }

    @Test func missingTeamIDIsRefused() {
        #expect(identity(teamID: "").refusal == .noTeamID)
    }

    @Test func buildsFromLabelOutput() {
        let output: [String: Any] = ["name": "Zoom", "appName": "zoom.us.app", "expectedTeamID": "BJ4HAAB9B3",
                                     "packageID": "", "type": "dmg", "downloadURL": ""]
        let id = RemovalIdentity(label: "zoom", output: output, labelsVersion: "v2")
        #expect(id?.bundleName == "zoom.us.app")
        #expect(id?.expectedTeamID == "BJ4HAAB9B3")
        #expect(id?.labelsVersion == "v2")
        #expect(RemovalIdentity(label: "x", output: ["type": "dmg"], labelsVersion: "") == nil)
        #expect(RemovalIdentity(label: "x", output: ["name": "X"], labelsVersion: "") == nil)
    }
}

// MARK: - State and history

struct RemovalStateTests {

    @Test func onlyChangedOutcomesAreNews() {
        var state = RemovalState()
        #expect(state.isNews(label: "zoom", path: "/p", outcome: .candidate, reason: nil, mode: .report))
        state.labels["zoom"] = ["/p": .init(fingerprint: "1", verdict: nil, outcome: .candidate, reason: nil, mode: .report)]
        #expect(!state.isNews(label: "zoom", path: "/p", outcome: .candidate, reason: nil, mode: .report))
        #expect(state.isNews(label: "zoom", path: "/p", outcome: .candidate, reason: nil, mode: .remove))
        #expect(state.isNews(label: "zoom", path: "/p", outcome: .skipped, reason: .appRunning, mode: .report))
        #expect(state.isNews(label: "zoom", path: "/other", outcome: .candidate, reason: nil, mode: .report))
    }

    @Test func stateDecodesWithMissingKeys() throws {
        let state = try JSONDecoder().decode(RemovalState.self, from: Data(#"{"labels":{}}"#.utf8))
        #expect(state.pendingDeletes.isEmpty)
        #expect(state.identityAttempts.isEmpty)
        #expect(state.labelRefusals.isEmpty)
    }

    @Test func webhookLogWrittenBeforeRemovalStillDecodes() throws {
        let json = #"{"logVersion":1,"periodStart":"x","lastUpdated":"y","stageFailures":[],"applyResults":[]}"#
        let log = try JSONDecoder().decode(WebhookReportLog.self, from: Data(json.utf8))
        #expect(log.removals == nil)
        #expect(log.isEmpty)
    }

    @Test func reasonsMapFromRefusalsAndRejections() {
        #expect(RemovalReason(RemovalIdentity.Refusal.pkgDelivered) == .pkgDelivered)
        #expect(RemovalReason(RemovalPathPolicy.Rejection.outsideScope) == .outsideScope)
        #expect(!RemovalReason.permissionDenied.explanation.isEmpty)
    }
}

// MARK: - Signature verification (system apps, read-only)

struct RemovalVerifyBundleTests {

    @Test func appleSignedAppHasNoTeamIDAndIsRefused() {
        // Apple's own apps are signed without a Team ID, so they never match a label's.
        let result = verifyBundle(path: "/System/Applications/Calculator.app", expectedTeamID: "BJ4HAAB9B3")
        #expect(result.reason == .unsigned)
    }

    @Test func nothingInBundleMeansNoProcesses() {
        #expect(processesInBundle(resolvedBundlePath: "/nonexistent/Nothing.app").isEmpty)
    }
}

// MARK: - Embedded components

struct EmbeddedComponentInventoryTests {

    /// Builds a fake bundle in a temp folder. `files` maps a path inside Contents/Library to
    /// a plist dictionary (written as a plist) or nil (an empty folder or plain file).
    private func makeBundle(_ files: [String: [String: Any]?], infoPlist: [String: Any] = [:]) throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbeddedComponentTests-\(UUID().uuidString)/Foo.app")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Contents/Library"), withIntermediateDirectories: true)
        (infoPlist as NSDictionary).write(to: root.appendingPathComponent("Contents/Info.plist"), atomically: true)
        for (relative, contents) in files {
            let url = root.appendingPathComponent("Contents/Library/\(relative)")
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let contents {
                (contents as NSDictionary).write(to: url, atomically: true)
            } else if relative.hasSuffix(".app") || relative.hasSuffix(".systemextension") {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                fm.createFile(atPath: url.path, contents: Data())
            }
        }
        return root.path
    }

    @Test func noLibraryFoldersMeansNoComponents() throws {
        let bundle = try makeBundle([:])
        #expect(EmbeddedComponent.inventory(bundlePath: bundle).isEmpty)
    }

    @Test func identifiesEachKind() throws {
        let bundle = try makeBundle([
            "SystemExtensions/x.systemextension/Contents/Info.plist": ["CFBundleIdentifier": "com.foo.ext"],
            "LaunchServices/com.foo.helper": nil,
            "LaunchDaemons/d.plist": ["Label": "com.foo.daemon"],
            "LaunchAgents/a.plist": ["Label": "com.foo.agent"],
            "LoginItems/Helper.app/Contents/Info.plist": ["CFBundleIdentifier": "com.foo.login"],
        ])
        let found = Set(EmbeddedComponent.inventory(bundlePath: bundle))
        #expect(found == [
            EmbeddedComponent(kind: .systemExtension, identifier: "com.foo.ext"),
            EmbeddedComponent(kind: .privilegedHelper, identifier: "com.foo.helper"),
            EmbeddedComponent(kind: .launchDaemon, identifier: "com.foo.daemon"),
            EmbeddedComponent(kind: .launchAgent, identifier: "com.foo.agent"),
            EmbeddedComponent(kind: .loginItem, identifier: "com.foo.login"),
        ])
    }

    @Test func programsNextToPlistsAreNotSeparateComponents() throws {
        // Teams keeps the agent's executable beside its plist.
        let bundle = try makeBundle([
            "LaunchAgents/com.foo.agent": nil,
            "LaunchAgents/com.foo.agent.plist": ["Label": "com.foo.agent"],
        ])
        #expect(EmbeddedComponent.inventory(bundlePath: bundle)
                == [EmbeddedComponent(kind: .launchAgent, identifier: "com.foo.agent")])
    }

    @Test func unreadableItemsAreUnrecognized() throws {
        // Zoom ships an app (no plist) in LaunchAgents; a plist without a Label can't be checked either.
        let bundle = try makeBundle([
            "LaunchAgents/ZoomUpdater.app": nil,
            "LaunchDaemons/broken.plist": ["Program": "/x"],
            "LoginItems/Nameless.app": nil,
        ])
        let kinds = EmbeddedComponent.inventory(bundlePath: bundle).map(\.kind)
        #expect(kinds == [.unrecognized, .unrecognized, .unrecognized])
    }

    @Test func declaredPrivilegedExecutablesAreAdded() throws {
        let bundle = try makeBundle(["LaunchServices/com.foo.helper": nil],
                                    infoPlist: ["SMPrivilegedExecutables": ["com.foo.helper": "x", "com.foo.other": "y"]])
        #expect(EmbeddedComponent.inventory(bundlePath: bundle).map(\.identifier) == ["com.foo.helper", "com.foo.other"])
    }

    @Test func dotFilesAreIgnored() throws {
        let bundle = try makeBundle(["LoginItems/.DS_Store": nil])
        #expect(EmbeddedComponent.inventory(bundlePath: bundle).isEmpty)
    }
}

struct EmbeddedComponentPolicyTests {

    let path = "/Users/jo/Applications/Foo.app"
    let helper = EmbeddedComponent(kind: .privilegedHelper, identifier: "com.foo.helper")
    let login = EmbeddedComponent(kind: .loginItem, identifier: "com.foo.login")
    let ext = EmbeddedComponent(kind: .systemExtension, identifier: "com.foo.ext")

    private func decide(_ components: [EmbeddedComponent],
                        _ activity: [EmbeddedComponent: ComponentActivity],
                        survivor: Bool) -> EmbeddedComponentPolicy.Decision {
        EmbeddedComponentPolicy.decide(components: components,
                                       activity: { activity[$0] ?? .dormant },
                                       bundlePaths: [path], hasSurvivor: { survivor })
    }

    @Test func noComponents() {
        #expect(decide([], [:], survivor: false) == .none)
    }

    @Test func dormantComponentsDontBlockRemoval() {
        #expect(decide([helper, login], [:], survivor: false) == .dormant([helper, login]))
    }

    @Test func activeCleanableComponentOnTheLastCopyIsCleanedUp() {
        #expect(decide([helper, login], [login: .active], survivor: false) == .cleanup(active: [login]))
    }

    @Test func aKeptCopyElsewhereBlocksCleanup() {
        let decision = EmbeddedComponentPolicy.decide(
            components: [login], activity: { _ in .active }, bundlePaths: [path],
            hasSurvivor: { false }, keptCopy: { "/Users/jo/GitHub/build/Foo.app" })
        #expect(decision == .keptElsewhere(active: [login], keptCopy: "/Users/jo/GitHub/build/Foo.app"))
    }

    @Test func aSurvivorWinsOverCleanup() {
        // The /Applications copy keeps using the helper: leave it, don't clean it up.
        #expect(decide([helper], [helper: .active], survivor: true) == .siblingSurvives(active: [helper]))
    }

    @Test func unrecognizedActiveItemIsRefused() {
        let odd = EmbeddedComponent(kind: .unrecognized, identifier: "LaunchAgents/ZoomUpdater.app")
        #expect(decide([odd, login], [odd: .active, login: .active], survivor: false) == .refused(active: [odd, login]))
    }

    @Test func activeComponentWithASurvivorIsAllowed() {
        #expect(decide([helper, login], [helper: .active], survivor: true) == .siblingSurvives(active: [helper]))
    }

    @Test func survivorIsOnlyAskedWhenSomethingIsActive() {
        var asked = false
        _ = EmbeddedComponentPolicy.decide(components: [helper], activity: { _ in .dormant },
                                           bundlePaths: [path], hasSurvivor: { asked = true; return true })
        #expect(!asked)
    }

    @Test func extensionActivatedFromThisCopyBlocksTheSiblingRule() {
        let activity: [EmbeddedComponent: ComponentActivity] =
            [ext: .activatedSystemExtension(origins: ["\(path)/Contents/Library/SystemExtensions/x.systemextension"])]
        #expect(decide([ext], activity, survivor: true) == .refused(active: [ext]))
    }

    @Test func extensionActivatedFromAnotherCopyAllowsTheSiblingRule() {
        let activity: [EmbeddedComponent: ComponentActivity] =
            [ext: .activatedSystemExtension(origins: ["/Applications/Foo.app/Contents/Library/SystemExtensions/x.systemextension"])]
        #expect(decide([ext], activity, survivor: true) == .siblingSurvives(active: [ext]))
        #expect(decide([ext], activity, survivor: false) == .refused(active: [ext]))
    }

    @Test func extensionWithUnknownOriginBlocksTheSiblingRule() {
        #expect(decide([ext], [ext: .activatedSystemExtension(origins: [])], survivor: true) == .refused(active: [ext]))
    }

    @Test func originMatchIsByWholePathComponent() {
        // /Users/jo/Applications/Foo.app must not match /Users/jo/Applications/Foo.app2/…
        let activity: [EmbeddedComponent: ComponentActivity] =
            [ext: .activatedSystemExtension(origins: ["\(path)2/Contents/Library/SystemExtensions/x.systemextension"])]
        #expect(decide([ext], activity, survivor: true) == .siblingSurvives(active: [ext]))
    }

    @Test func recordWithoutComponentsStillDecodes() throws {
        let json = #"{"date":"2026-12-01T00:00:00Z","label":"foo","name":"Foo","path":"/Applications/Foo.app","outcome":"removed","mode":"remove"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(RemovalRecord.self, from: Data(json.utf8))
        #expect(record.components == nil)
    }
}

struct ComponentCleanupPlannerTests {

    let team = "ABCDE12345"
    let helper = EmbeddedComponent(kind: .privilegedHelper, identifier: "com.foo.helper")
    let daemon = EmbeddedComponent(kind: .launchDaemon, identifier: "com.foo.daemon")
    let agent = EmbeddedComponent(kind: .launchAgent, identifier: "com.foo.agent")
    let login = EmbeddedComponent(kind: .loginItem, identifier: "com.foo.login")

    private let blessed = PrivilegedHelperInstall(
        plistExists: true, plistProgram: "/Library/PrivilegedHelperTools/com.foo.helper",
        toolExists: true, toolTeamID: "ABCDE12345")

    private func plan(_ active: [EmbeddedComponent],
                      helper install: PrivilegedHelperInstall? = nil,
                      shippedBy others: [String] = []) -> ComponentCleanupPlanner.Result {
        ComponentCleanupPlanner.plan(
            active: active, expectedTeamID: team,
            loadedServices: { component in
                switch component.kind {
                case .launchAgent, .loginItem: return ["gui/501/\(component.identifier)", "gui/502/\(component.identifier)"]
                default: return ["system/\(component.identifier)"]
                }
            },
            helperInstall: { _ in install ?? blessed },
            otherAppsShipping: { _ in others })
    }

    @Test func unloadsJobsInEverySessionWhereLoaded() {
        guard case .plan(let p) = plan([daemon, agent, login]) else { Issue.record("refused"); return }
        #expect(p.bootouts == ["system/com.foo.daemon",
                               "gui/501/com.foo.agent", "gui/502/com.foo.agent",
                               "gui/501/com.foo.login", "gui/502/com.foo.login"])
        #expect(p.deletions.isEmpty)
    }

    @Test func blessedHelperIsUnloadedAndDeleted() {
        guard case .plan(let p) = plan([helper]) else { Issue.record("refused"); return }
        #expect(p.bootouts == ["system/com.foo.helper"])
        #expect(p.deletions == ["/Library/PrivilegedHelperTools/com.foo.helper",
                                "/Library/LaunchDaemons/com.foo.helper.plist"])
    }

    @Test func sharedHelperIsLeftInPlace() {
        guard case .plan(let p) = plan([helper], shippedBy: ["Firefox.app"]) else { Issue.record("refused"); return }
        #expect(p.bootouts.isEmpty)
        #expect(p.deletions.isEmpty)
        #expect(p.sharedHelpers == ["privileged helper com.foo.helper (also in Firefox.app)"])
    }

    @Test func helperWithAnotherTeamIDIsRefused() {
        var other = blessed
        other.toolTeamID = "ZZZZZ99999"
        #expect(plan([helper], helper: other) == .refused("/Library/PrivilegedHelperTools/com.foo.helper is not validly signed by Team ID ABCDE12345"))
    }

    @Test func unsignedHelperIsRefused() {
        var unsigned = blessed
        unsigned.toolTeamID = nil
        guard case .refused = plan([helper], helper: unsigned) else { Issue.record("not refused"); return }
    }

    @Test func plistRunningSomethingElseIsRefused() {
        var elsewhere = blessed
        elsewhere.plistProgram = "/usr/local/bin/foo"
        guard case .refused = plan([helper], helper: elsewhere) else { Issue.record("not refused"); return }
    }

    @Test func onlyWhatExistsIsDeleted() {
        let plistOnly = PrivilegedHelperInstall(plistExists: true,
                                                plistProgram: "/Library/PrivilegedHelperTools/com.foo.helper",
                                                toolExists: false, toolTeamID: nil)
        guard case .plan(let p) = plan([helper], helper: plistOnly) else { Issue.record("refused"); return }
        #expect(p.deletions == ["/Library/LaunchDaemons/com.foo.helper.plist"])
    }

    @Test func refusesComponentsItCantClean() {
        let ext = EmbeddedComponent(kind: .systemExtension, identifier: "com.foo.ext")
        guard case .refused = plan([login, ext]) else { Issue.record("not refused"); return }
    }

    @Test func describesPlannedAndDoneSteps() {
        let p = ComponentCleanupPlan(bootouts: ["system/x"], deletions: ["/Library/LaunchDaemons/x.plist"])
        #expect(p.describe(done: false) == "would unload system/x; would delete /Library/LaunchDaemons/x.plist")
        #expect(p.describe(done: true) == "unloaded system/x; deleted /Library/LaunchDaemons/x.plist")
    }
}

// MARK: - App data

struct AppDataTierTests {

    @Test func parsesTiersAndDefaultsToNone() {
        #expect(RemovalAppDataTier(preference: nil) == .none)
        #expect(RemovalAppDataTier(preference: " Disposable ") == .disposable)
        #expect(RemovalAppDataTier(preference: "ALL") == .all)
        #expect(RemovalAppDataTier(preference: "everything") == .none)
        #expect(Preferences(testPrefs: [:]).removalAppData == .none)
        #expect(Preferences(testPrefs: ["RemovalAppData": "all"]).removalAppData == .all)
    }

    @Test func locationsGrowWithTheTier() {
        #expect(AppDataLocation.locations(for: .none).isEmpty)
        let disposable = AppDataLocation.locations(for: .disposable).map(\.folder)
        #expect(disposable.contains("Library/Caches"))
        #expect(!disposable.contains("Library/Preferences"))
        #expect(!disposable.contains("Library/Application Support"))
        let all = AppDataLocation.locations(for: .all).map(\.folder)
        #expect(all.contains("Library/Preferences"))
        #expect(all.contains("Library/Containers"))
    }

    @Test func groupContainersAndManagedPreferencesAreNeverLookedAt() {
        let folders = AppDataLocation.all.map(\.folder)
        #expect(!folders.contains { $0.contains("Group Containers") })
        #expect(!folders.contains { $0.contains("Managed Preferences") })
        #expect(!folders.contains { $0.contains("Mobile Documents") || $0.contains("CloudStorage") })
    }
}

struct AppDataMatcherTests {

    let support = AppDataLocation(folder: "Library/Application Support", tier: .all, matchesName: true)
    let prefs = AppDataLocation(folder: "Library/Preferences", tier: .all, matchesName: false)

    private func match(_ entries: [String], in location: AppDataLocation, id: String = "com.google.Chrome",
                       names: [String] = ["Google Chrome"], otherIDs: Set<String> = [],
                       otherNames: Set<String> = []) -> [String] {
        AppDataMatcher.matches(entries: entries, location: location, bundleID: id, names: names,
                               otherBundleIDs: otherIDs, otherNames: otherNames)
    }

    @Test func matchesTheBundleIDAndItsSuffixesCaseInsensitively() {
        let entries = ["com.google.Chrome.plist", "com.google.chrome.ShipIt", "com.google.Chrome",
                       "com.google.ChromeOther", "com.google.Keystone.plist"]
        #expect(match(entries, in: prefs) == ["com.google.Chrome", "com.google.Chrome.plist", "com.google.chrome.ShipIt"])
    }

    @Test func aLongerInstalledBundleIDKeepsItsData() {
        let entries = ["com.google.Chrome.plist", "com.google.Chrome.canary.plist", "com.google.Chrome.canary"]
        #expect(match(entries, in: prefs, otherIDs: ["com.google.Chrome.canary"]) == ["com.google.Chrome.plist"])
    }

    @Test func matchesTheExactNameOnlyWhereNamesCount() {
        let entries = ["Google Chrome", "Google Chrome Canary", "Google"]
        #expect(match(entries, in: support) == ["Google Chrome"])
        #expect(match(entries, in: prefs).isEmpty)
    }

    @Test func aNameAnotherInstalledAppUsesIsNotMatched() {
        #expect(match(["Obsidian"], in: support, id: "md.obsidian", names: ["Obsidian"],
                      otherNames: ["obsidian"]).isEmpty)
    }

    @Test func genericAndVendorNamesAreNeverMatched() {
        #expect(match(["Support"], in: support, id: "nl.root3.support", names: ["Support"]).isEmpty)
        #expect(match(["Microsoft"], in: support, id: "com.microsoft.x", names: ["Microsoft"]).isEmpty)
        #expect(match(["Go"], in: support, id: "com.example.go", names: ["Go"]).isEmpty)
        #expect(AppDataMatcher.isMatchableName("GitHub Desktop"))
    }

    @Test func anEmptyBundleIDMatchesNothing() {
        #expect(match(["Google Chrome", ".plist"], in: support, id: "").isEmpty)
    }
}

struct AppDataStateTests {

    @Test func removedBundlesAreRecordedOncePerIDAndPath() {
        var state = RemovalState()
        let date = Date(timeIntervalSince1970: 0)
        state.recordRemovedBundle(label: "foo", .init(bundleID: "com.foo", names: ["Foo"], path: "/Applications/Foo.app", date: date))
        state.recordRemovedBundle(label: "foo", .init(bundleID: "com.foo", names: ["Foo App"], path: "/Applications/Foo.app", date: date))
        state.recordRemovedBundle(label: "foo", .init(bundleID: "com.foo", names: ["Foo"], path: "/Users/jo/Applications/Foo.app", date: date))
        #expect(state.removedBundles["foo"]?.count == 2)
        #expect(state.removedBundles["foo"]?.first?.names == ["Foo", "Foo App"])
    }

    @Test func stateWithoutAppDataFieldsStillDecodes() throws {
        let state = try JSONDecoder().decode(RemovalState.self, from: Data(#"{"labels":{}}"#.utf8))
        #expect(state.removedBundles.isEmpty)
        #expect(state.appDataReported.isEmpty)
    }
}

struct SafePlistTests {

    @Test func cloudStorageAndICloudDriveAreNeverRead() {
        #expect(SafePlist.isCloudPath("/Users/jo/Library/CloudStorage/OneDrive-x/Foo.app/Contents/Info.plist"))
        #expect(SafePlist.isCloudPath("/Users/jo/Library/Mobile Documents/com~apple~CloudDocs/Foo.app"))
        #expect(!SafePlist.isCloudPath("/Users/jo/Applications/Foo.app/Contents/Info.plist"))
        #expect(!SafePlist.isCloudPath("/Applications/Foo.app/Contents/Info.plist"))
        #expect(SafePlist.read("/Users/jo/Library/CloudStorage/OneDrive-x/Foo.app/Contents/Info.plist") == nil)
    }

    @Test func readsALocalPlist() {
        #expect(SafePlist.info(ofBundle: "/System/Applications/Calculator.app")?["CFBundleIdentifier"] as? String
                == "com.apple.calculator")
        #expect(!SafePlist.isDataless("/System/Applications/Calculator.app/Contents/Info.plist"))
    }

    @Test func appsInsideLibraryFoldersAreNotInstalledApps() {
        #expect(InstalledAppsInventory.isInLibrary("/Users/jo/Library/Application Support/Claude/x/claude.app"))
        #expect(InstalledAppsInventory.isInLibrary("/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app"))
        #expect(!InstalledAppsInventory.isInLibrary("/Applications/Claude.app"))
        #expect(!InstalledAppsInventory.isInLibrary("/Users/jo/Applications/Claude.app"))
    }
}

@Suite("Removal notifications")
struct RemovalNotificationPlannerTests {
    typealias P = RemovalNotificationPlanner

    @Test func homeCopyRemovedApplicationsCopyKeptIsSilent() {
        #expect(P.plan(removed: ["/Users/jo/Applications/Cyberduck.app", "/Users/jo/Downloads/Cyberduck.app"],
                       remaining: ["/Applications/Cyberduck.app"]).isEmpty)
    }

    @Test func severalHomeCopiesOneNotice() {
        let notices = P.plan(removed: ["/Users/jo/Applications/Cyberduck.app", "/Users/jo/Downloads/Cyberduck.app"],
                             remaining: [])
        #expect(notices == [.init(owner: "jo", message: .removed)])
    }

    @Test func applicationsAndHomeCopiesOneNoticeForEveryone() {
        let notices = P.plan(removed: ["/Applications/Cyberduck.app", "/Users/jo/Applications/Cyberduck.app"],
                             remaining: [])
        #expect(notices == [.init(owner: nil, message: .removed)])
    }

    @Test func keptCopyCountsOnlyForItsOwner() {
        let notices = P.plan(removed: ["/Users/jo/Applications/Cyberduck.app", "/Users/sam/Applications/Cyberduck.app"],
                             remaining: ["/Users/jo/Projects/Cyberduck.app"])
        #expect(notices == [.init(owner: "jo", message: .extraCopy), .init(owner: "sam", message: .removed)])
    }

    @Test func homeCopyDoesNotKeepApplicationsCopyForEveryone() {
        let notices = P.plan(removed: ["/Applications/Cyberduck.app"],
                             remaining: ["/Users/jo/Projects/Cyberduck.app"])
        #expect(notices == [.init(owner: nil, message: .removed)])
    }

    @Test func nothingRemovedNoNotice() {
        #expect(P.plan(removed: [], remaining: ["/Applications/Cyberduck.app"]).isEmpty)
    }

    @Test func ownerOfPath() {
        #expect(P.owner(of: "/Users/jo/Applications/X.app") == "jo")
        #expect(P.owner(of: "/Applications/X.app") == nil)
    }
}

struct DockTileEditorTests {
    typealias E = DockTileEditor

    static func tile(_ path: String, label: String = "Cyberduck") -> [String: Any] {
        ["GUID": 1, "tile-type": "file-tile",
         "tile-data": ["file-data": ["_CFURLString": URL(fileURLWithPath: path, isDirectory: true).absoluteString,
                                     "_CFURLStringType": 15],
                       "file-label": label, "book": Data([1, 2]), "file-mod-date": 5, "bundle-identifier": "ch.sudo.cyberduck"]]
    }

    static func paths(_ dock: [String: Any], _ section: String = "persistent-apps") -> [String?] {
        (dock[section] as? [[String: Any]] ?? []).map(E.path(of:))
    }

    @Test func homeTileRepointedAtApplicationsCopy() {
        var dock: [String: Any] = ["persistent-apps": [Self.tile("/Applications/Safari.app"),
                                                       Self.tile("/Users/jo/Applications/Cyberduck.app")]]
        let changes = E.update(&dock, removed: ["/Users/jo/Applications/Cyberduck.app"],
                               replacements: ["/Users/jo/Applications/Cyberduck.app": "/Applications/Cyberduck.app"])
        #expect(changes == [.replaced(path: "/Users/jo/Applications/Cyberduck.app", with: "/Applications/Cyberduck.app")])
        #expect(Self.paths(dock) == ["/Applications/Safari.app", "/Applications/Cyberduck.app"])
        let data = (dock["persistent-apps"] as? [[String: Any]])?[1]["tile-data"] as? [String: Any]
        #expect(data?["book"] == nil && data?["file-mod-date"] == nil)
        #expect(data?["file-label"] as? String == "Cyberduck")
    }

    @Test func tileRemovedWithoutReplacement() {
        var dock: [String: Any] = ["persistent-apps": [Self.tile("/Applications/Cyberduck.app")]]
        let changes = E.update(&dock, removed: ["/Applications/Cyberduck.app"], replacements: [:])
        #expect(changes == [.removed(path: "/Applications/Cyberduck.app")])
        #expect(Self.paths(dock).isEmpty)
    }

    @Test func noDuplicateWhenReplacementAlreadyInDock() {
        var dock: [String: Any] = ["persistent-apps": [Self.tile("/Applications/Cyberduck.app"),
                                                       Self.tile("/Users/jo/Applications/Cyberduck.app")]]
        let changes = E.update(&dock, removed: ["/Users/jo/Applications/Cyberduck.app"],
                               replacements: ["/Users/jo/Applications/Cyberduck.app": "/Applications/Cyberduck.app"])
        #expect(changes == [.removed(path: "/Users/jo/Applications/Cyberduck.app")])
        #expect(Self.paths(dock) == ["/Applications/Cyberduck.app"])
    }

    @Test func recentAppsTileRemovedNotReplaced() {
        var dock: [String: Any] = ["recent-apps": [Self.tile("/Users/jo/Downloads/Cyberduck.app")]]
        let changes = E.update(&dock, removed: ["/Users/jo/Downloads/Cyberduck.app"],
                               replacements: ["/Users/jo/Downloads/Cyberduck.app": "/Applications/Cyberduck.app"])
        #expect(changes == [.removed(path: "/Users/jo/Downloads/Cyberduck.app")])
        #expect(Self.paths(dock, "recent-apps").isEmpty)
    }

    @Test func untouchedDockHasNoChanges() {
        var dock: [String: Any] = ["persistent-apps": [Self.tile("/Applications/Safari.app")], "mod-count": 3]
        #expect(E.update(&dock, removed: ["/Users/jo/Applications/Cyberduck.app"], replacements: [:]).isEmpty)
        #expect(Self.paths(dock) == ["/Applications/Safari.app"])
    }

    @Test func pathsWithSpacesAndPosixType() {
        #expect(E.path(of: Self.tile("/Users/jo/Applications/GitHub Desktop.app")) == "/Users/jo/Applications/GitHub Desktop.app")
        let posix: [String: Any] = ["tile-data": ["file-data": ["_CFURLString": "/Applications/X.app/", "_CFURLStringType": 0]]]
        #expect(E.path(of: posix) == "/Applications/X.app")
    }
}

struct PrivacyDatabaseTests {

    @Test func appAndItsHelpersBelong() {
        #expect(PrivacyDatabase.belongs("ch.sudo.cyberduck", to: "ch.sudo.cyberduck", otherBundleIDs: []))
        #expect(PrivacyDatabase.belongs("com.1Password.1password.browser-support", to: "com.1password.1password", otherBundleIDs: []))
        #expect(!PrivacyDatabase.belongs("ch.sudo.cyberduckx", to: "ch.sudo.cyberduck", otherBundleIDs: []))
        #expect(!PrivacyDatabase.belongs("ch.sudo", to: "ch.sudo.cyberduck", otherBundleIDs: []))
    }

    @Test func installedLongerBundleIDIsLeftAlone() {
        let others: Set<String> = ["com.google.Chrome.canary"]
        #expect(PrivacyDatabase.belongs("com.google.Chrome", to: "com.google.Chrome", otherBundleIDs: others))
        #expect(!PrivacyDatabase.belongs("com.google.Chrome.canary", to: "com.google.Chrome", otherBundleIDs: others))
        #expect(!PrivacyDatabase.belongs("com.google.Chrome.canary.helper", to: "com.google.Chrome", otherBundleIDs: others))
    }

    @Test func describesServicesWithoutPrefix() {
        let text = PrivacyDatabase.describe(["com.example.app": ["kTCCServiceCamera", "kTCCServiceMicrophone"]])
        #expect(text == "Camera, Microphone (com.example.app)")
    }

    @Test func readsAccessTable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("TCC.db").path
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [path, """
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.example.app', 0),
              ('kTCCServiceMicrophone', 'com.example.app', 0), ('kTCCServiceCamera', 'com.example.app', 0),
              ('kTCCServiceAccessibility', '/usr/local/bin/tool', 1);
            """]
        try sqlite.run()
        sqlite.waitUntilExit()
        #expect(PrivacyDatabase.grants(at: path) == ["com.example.app": ["kTCCServiceCamera", "kTCCServiceMicrophone"]])
        #expect(PrivacyDatabase.grants(at: dir.appendingPathComponent("missing.db").path).isEmpty)
    }
}
