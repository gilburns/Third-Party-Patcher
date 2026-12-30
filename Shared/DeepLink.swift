//
//  DeepLink.swift
//  Shared
//
//  tpp:// links that open Available Software at a given pane or item, for sharing in
//  email, Jamf Self Service descriptions, notifications and the menu bar app.
//
//    tpp://all                     All Applications
//    tpp://installed               Installed
//    tpp://not-installed           Not Installed
//    tpp://category/<name>         one catalog category (name is percent-encoded)
//    tpp://app/<label>             catalog item detail
//    tpp://details[/<label>]       Software Details, or one app's details
//    tpp://pending-updates[/<label>]
//    tpp://pending-downloads[/<label>]
//    tpp://history[/<label>]       Software History, or one app's history
//    tpp://activity                Installs & Tasks
//    tpp://logs                    Logs (Installs & Tasks when ShowLogViewer is false)
//    tpp://about                   About
//
//  Links only change what is on screen. They never install, defer or roll back.
//

import Foundation

nonisolated enum DeepLink: Equatable, Sendable {
    case all
    case installed
    case notInstalled
    case category(String)
    case app(String)
    case details(label: String?)
    case pendingUpdates(label: String?)
    case pendingDownloads(label: String?)
    case history(label: String?)
    case activity
    case logs
    case about

    static let scheme = "tpp"

    /// Parses a tpp:// URL. Returns nil for another scheme, an unknown pane, or a pane
    /// that needs a name and has none (`tpp://app`, `tpp://category`).
    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty
        else { return nil }

        // pathComponents decodes percent escapes and starts with "/" when a path exists.
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let name = parts.first?.trimmingCharacters(in: .whitespaces)
        let argument = (name?.isEmpty == false) ? name : nil
        // Installomator labels are lowercase; accept any case in a typed link.
        let label = argument?.lowercased()

        switch host {
        case "all":                     self = .all
        case "installed":               self = .installed
        case "not-installed":           self = .notInstalled
        case "category":
            guard let argument else { return nil }
            self = .category(argument)
        case "app":
            guard let label else { return nil }
            self = .app(label)
        case "details":                 self = .details(label: label)
        case "pending-updates":         self = .pendingUpdates(label: label)
        case "pending-downloads":       self = .pendingDownloads(label: label)
        case "history":                 self = .history(label: label)
        case "activity":                self = .activity
        case "logs":                    self = .logs
        case "about":                   self = .about
        default:                        return nil
        }
    }

    /// Where clicking a delivered notification takes the user, from the `kind` raw value
    /// and label PatcherNotifier stores in the notification. nil leaves the click alone:
    /// blocking prompts treat a click as "skip", and withdraw events are never shown.
    static func forNotification(kind: String, label: String?) -> DeepLink? {
        let label = (label?.isEmpty == false) ? label : nil
        switch kind {
        case "applyInstalled", "quietApplyInstalled", "appRemoved":
            return .history(label: label)
        case "applyInProgress":
            return .activity
        case "applyFailed", "blockingNotify":
            return .pendingUpdates(label: label)
        default:
            return nil
        }
    }

    /// The link for this destination, for building links elsewhere in the suite.
    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        let (host, argument): (String, String?) = switch self {
        case .all:                          ("all", nil)
        case .installed:                    ("installed", nil)
        case .notInstalled:                 ("not-installed", nil)
        case .category(let name):           ("category", name)
        case .app(let label):               ("app", label)
        case .details(let label):           ("details", label)
        case .pendingUpdates(let label):    ("pending-updates", label)
        case .pendingDownloads(let label):  ("pending-downloads", label)
        case .history(let label):           ("history", label)
        case .activity:                     ("activity", nil)
        case .logs:                         ("logs", nil)
        case .about:                        ("about", nil)
        }
        components.host = host
        if let argument { components.path = "/" + argument }
        // URLComponents percent-encodes the path; a valid scheme and host always build.
        return components.url!
    }
}
