//
//  DeepLinkTests.swift
//  patcherTests
//
//  tpp:// link parsing and building for Available Software.
//

import Testing
import Foundation

struct DeepLinkTests {

    private func parse(_ string: String) -> DeepLink? {
        URL(string: string).flatMap(DeepLink.init(url:))
    }

    @Test func panesWithoutArguments() {
        #expect(parse("tpp://all") == .all)
        #expect(parse("tpp://installed") == .installed)
        #expect(parse("tpp://not-installed") == .notInstalled)
        #expect(parse("tpp://activity") == .activity)
        #expect(parse("tpp://logs") == .logs)
        #expect(parse("tpp://about") == .about)
        #expect(parse("tpp://pending-updates") == .pendingUpdates(label: nil))
        #expect(parse("tpp://pending-downloads") == .pendingDownloads(label: nil))
        #expect(parse("tpp://details") == .details(label: nil))
        #expect(parse("tpp://history") == .history(label: nil))
    }

    @Test func panesWithLabels() {
        #expect(parse("tpp://history/firefoxpkg") == .history(label: "firefoxpkg"))
        #expect(parse("tpp://details/googlechrome") == .details(label: "googlechrome"))
        #expect(parse("tpp://pending-updates/zoom") == .pendingUpdates(label: "zoom"))
        #expect(parse("tpp://pending-downloads/slack") == .pendingDownloads(label: "slack"))
        #expect(parse("tpp://app/firefoxpkg") == .app("firefoxpkg"))
    }

    @Test func trailingSlashAndCaseAreTolerated() {
        #expect(parse("tpp://history/") == .history(label: nil))
        #expect(parse("TPP://History/FirefoxPKG") == .history(label: "firefoxpkg"))
        #expect(parse("tpp://pending-updates/") == .pendingUpdates(label: nil))
    }

    @Test func categoryKeepsItsNameAndDecodesSpaces() {
        #expect(parse("tpp://category/Web%20Browsers") == .category("Web Browsers"))
    }

    @Test func rejectsUnknownOrIncompleteLinks() {
        #expect(parse("https://pending-updates") == nil)
        #expect(parse("tpp://install/firefoxpkg") == nil)
        #expect(parse("tpp://app") == nil)
        #expect(parse("tpp://category") == nil)
        #expect(parse("tpp://") == nil)
    }

    @Test func buildsLinksThatParseBack() {
        let links: [DeepLink] = [
            .all, .installed, .notInstalled, .category("Web Browsers"), .app("firefoxpkg"),
            .details(label: nil), .details(label: "zoom"), .pendingUpdates(label: nil),
            .pendingUpdates(label: "zoom"), .pendingDownloads(label: "slack"),
            .history(label: nil), .history(label: "firefoxpkg"), .activity, .logs, .about,
        ]
        for link in links {
            #expect(DeepLink(url: link.url) == link)
        }
        #expect(DeepLink.history(label: "firefoxpkg").url.absoluteString == "tpp://history/firefoxpkg")
        #expect(DeepLink.category("Web Browsers").url.absoluteString == "tpp://category/Web%20Browsers")
    }

    @Test func notificationClicksOpenTheMatchingScreen() {
        #expect(DeepLink.forNotification(kind: "applyInstalled", label: "zoom") == .history(label: "zoom"))
        #expect(DeepLink.forNotification(kind: "quietApplyInstalled", label: "zoom") == .history(label: "zoom"))
        #expect(DeepLink.forNotification(kind: "appRemoved", label: "zoom") == .history(label: "zoom"))
        #expect(DeepLink.forNotification(kind: "applyInProgress", label: "zoom") == .activity)
        #expect(DeepLink.forNotification(kind: "applyFailed", label: "zoom") == .pendingUpdates(label: "zoom"))
        #expect(DeepLink.forNotification(kind: "blockingNotify", label: "zoom") == .pendingUpdates(label: "zoom"))
    }

    @Test func notificationSummariesWithoutALabelOpenTheList() {
        // The "N apps updated" summary carries no label; userInfo stores it as "".
        #expect(DeepLink.forNotification(kind: "applyInstalled", label: "") == .history(label: nil))
        #expect(DeepLink.forNotification(kind: "applyInstalled", label: nil) == .history(label: nil))
    }

    @Test func notificationKindsThatKeepTheirOwnClickBehavior() {
        #expect(DeepLink.forNotification(kind: "blockingPrompt", label: "zoom") == nil)
        #expect(DeepLink.forNotification(kind: "withdraw", label: "zoom") == nil)
        #expect(DeepLink.forNotification(kind: "somethingNew", label: "zoom") == nil)
    }

    @Test func notificationMappingCoversEveryKind() {
        // A new Kind should be given a destination (or nil) here on purpose.
        let kinds: [PatcherNotificationEvent.Kind] = [
            .quietApplyInstalled, .applyInProgress, .applyInstalled, .applyFailed,
            .blockingNotify, .blockingPrompt, .appRemoved, .withdraw,
        ]
        let linked = kinds.filter { DeepLink.forNotification(kind: $0.rawValue, label: "x") != nil }
        #expect(linked == [.quietApplyInstalled, .applyInProgress, .applyInstalled, .applyFailed,
                           .blockingNotify, .appRemoved])
    }
}
