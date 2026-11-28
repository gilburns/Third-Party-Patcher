//
//  Common.swift
//  Third Party Patcher
//
//  Created by Gil Burns on 6/14/26.
//

import Foundation
import SwiftUI


/// Returns the local icon path for a given Installomator label.
/// Checks the synced metadata Icons folder first; falls back to the system
/// package icon when no label-specific icon exists on disk.
func resolveLabelIcon(label: String) -> String {
    // 1. Admin-managed icons (highest priority — intentional overrides).
    let managed = AppConstants.managedIconsFolderURL
        .appendingPathComponent("\(label).png")
    if FileManager.default.fileExists(atPath: managed.path) {
        return managed.path
    }
    // 2. Locally synced metadata repo.
    let iconURL = AppConstants.installomatorMetadataFolderURL
        .appendingPathComponent("Icons")
        .appendingPathComponent("\(label).png")
    if FileManager.default.fileExists(atPath: iconURL.path) {
        return iconURL.path
    }
    return "/System/Library/CoreServices/Installer.app/Contents/Resources/package.icns"
}


func resolveDisplayName(for label: String) -> String {
    let url = AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(label).plist")
    if let data = try? Data(contentsOf: url),
       let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
       let name = dict["name"] as? String, !name.isEmpty {
        return name
    }
    return label.prefix(1).uppercased() + label.dropFirst()
}

/// True when at least one full scan has recorded a discovered app. The check phase
/// only revisits discovered plists, so it has nothing to do until this is true.
/// (scheduler_state's lastScanDate isn't enough — it's recorded even when a scan fails.)
func discoveredAppsExist() -> Bool {
    let plists = (try? FileManager.default.contentsOfDirectory(
        at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil
    )) ?? []
    return plists.contains { $0.pathExtension == "plist" }
}

/// Describes a failed GitHub HTTP response for logging: status code, GitHub's JSON
/// `message` when present, and API rate-limit state when the headers are present.
/// Returns nil for 2xx responses.
func gitHubFailureDescription(response: URLResponse?, data: Data?) -> String? {
    guard let http = response as? HTTPURLResponse else { return "no HTTP response" }
    guard !(200..<300).contains(http.statusCode) else { return nil }

    var parts = ["HTTP \(http.statusCode)"]
    if let data,
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let message = json["message"] as? String {
        parts.append(message)
    }
    if let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") {
        var rateLimit = "rate limit remaining \(remaining)"
        if let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let epoch = TimeInterval(reset) {
            let resetTime = DateFormatter.localizedString(
                from: Date(timeIntervalSince1970: epoch), dateStyle: .none, timeStyle: .short)
            rateLimit += ", resets \(resetTime)"
        }
        parts.append(rateLimit)
    }
    return parts.joined(separator: " — ")
}

/// GitHub API rate-limit state shared by label runs, patcher and the scheduler.
///
/// The label `curl` wrapper (see AppConstants.processLabelZsh) writes `markerFileURL`
/// as "<reset epoch> <token|anon>" when an api.github.com response says the limit is
/// used up. Labels whose results came back incomplete because of it are deferred —
/// not marked broken — and listed in config.json under `deferredLabelsKey`, with
/// `deferredUntilKey` saying when the scheduler may retry them.
enum GitHubRateLimit {
    static let markerFileURL = AppConstants.patcherConfigFolderURL
        .appendingPathComponent("github_ratelimit")

    static let deferredLabelsKey = "gitHubRateLimitDeferredLabels"
    static let deferredUntilKey  = "gitHubRateLimitDeferredUntil"

    /// When the recorded rate limit resets, or nil if none is recorded or it has passed.
    static func resetDate(now: Date = Date()) -> Date? {
        guard let text = try? String(contentsOf: markerFileURL, encoding: .utf8),
              let epoch = text.split(separator: " ").first.flatMap({ TimeInterval($0) }) else {
            return nil
        }
        let date = Date(timeIntervalSince1970: epoch)
        return date > now ? date : nil
    }

    /// Labels deferred by the rate limit and the earliest time to retry them
    /// (nil when no time was recorded — retry whenever).
    static func loadDeferral() -> (labels: [String], until: Date?) {
        guard let data = try? Data(contentsOf: AppConstants.patcherConfigFileURL),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], nil)
        }
        let labels = config[deferredLabelsKey] as? [String] ?? []
        let until = (config[deferredUntilKey] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return (labels, until)
    }

    /// True when deferred labels are waiting and their retry time has come.
    static func retryDue(now: Date = Date()) -> Bool {
        let deferral = loadDeferral()
        guard !deferral.labels.isEmpty else { return false }
        return deferral.until.map { $0 <= now } ?? true
    }
}

func resolveIconURL(for label: String) -> URL? {
    let preferences = Preferences.init()
    // 1. Admin-managed icons (highest priority — intentional overrides).
    let managed = AppConstants.managedIconsFolderURL.appendingPathComponent("\(label).png")
    if FileManager.default.fileExists(atPath: managed.path) { return managed }
    // 2. Locally synced metadata repo (fast, works offline after first sync).
    let synced = AppConstants.installomatorMetadataFolderURL
        .appendingPathComponent("Icons")
        .appendingPathComponent("\(label).png")
    if FileManager.default.fileExists(atPath: synced.path) { return synced }
    // 3. Remote fallback (used before first sync or for labels with no local icon).
    let base = "https://raw.githubusercontent.com/"
        + "\(preferences.installomatorGitHubMetadataAccount)/"
        + "\(preferences.installomatorGitHubMetadataRepo)/"
        + "refs/heads/\(preferences.installomatorGitHubMetadataBranch)/Icons/"
    return URL(string: base + "\(label).png")
}


// MARK: - Color from brand string

/// Converts a brand color string to a 6-digit uppercase hex string (no "#") for
/// use in window branding.
/// - Named colors map to their approximate macOS system color values (light mode).
/// - Hex input ("RRGGBB" or "#RRGGBB", or 3-digit shorthand) is normalised to 6 digits.
/// - Unrecognised values fall back to "007AFF" (system blue).
func brandColorHex(_ brandString: String) -> String {
    let s = brandString.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") {
        var hex = String(s.dropFirst())
        if hex.count == 3 {
            hex = hex.flatMap { ["\($0)", "\($0)"] }.joined()
        }
        if hex.count == 6 { return hex.uppercased() }
        return "007AFF"
    }
    // 6-digit hex supplied without "#"
    if s.count == 6, let _ = UInt64(s, radix: 16) {
        return s.uppercased()
    }
    switch s.lowercased() {
    case "black":        return "000000"
    case "blue":         return "007AFF"
    case "brown":        return "A2845E"
    case "cyan":         return "32ADE6"
    case "gray", "grey": return "8E8E93"
    case "green":        return "34C759"
    case "indigo":       return "5856D6"
    case "mint":         return "00C7BE"
    case "orange":       return "FF9500"
    case "pink":         return "FF2D55"
    case "purple":       return "AF52DE"
    case "red":          return "FF3B30"
    case "teal":         return "30B0C7"
    case "white":        return "FFFFFF"
    case "yellow":       return "FFCC00"
    default:             return "007AFF"
    }
}

extension NSColor {
    /// A color that resolves to `dark` in dark appearances and `light` otherwise,
    /// following the system setting live.
    static func appearanceAware(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

extension Color {
    /// A brand color that switches to `dark` in dark mode. With no `dark` value,
    /// `light` is used in both appearances.
    init(brandString light: String, dark: String?) {
        guard let dark else {
            self.init(brandString: light)
            return
        }
        self = Color(nsColor: .appearanceAware(light: NSColor(Color(brandString: light)),
                                               dark:  NSColor(Color(brandString: dark))))
    }
}

extension Preferences {
    /// BrandColorFont, or BrandColorFontDark in dark mode when set.
    var brandFontColor: Color { Color(brandString: brandColorFont, dark: brandColorFontDark) }

    /// BrandColorBackground, or BrandColorBackgroundDark in dark mode when set.
    var brandBackgroundColor: Color { Color(brandString: brandColorBackground, dark: brandColorBackgroundDark) }
}

extension Color {
    /// Resolves a brand color string to a SwiftUI Color.
    /// Accepts named system colors ("blue", "white", etc.) or hex strings ("#00A4C7").
    /// Falls back to .accentColor for unrecognised values.
    init(brandString: String) {
        let s = brandString.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") {
            var hex = String(s.dropFirst())
            if hex.count == 3 {
                hex = hex.flatMap { ["\($0)", "\($0)"] }.joined()
            }
            if hex.count == 6, let value = UInt64(hex, radix: 16) {
                self = Color(
                    red:   Double((value >> 16) & 0xFF) / 255,
                    green: Double((value >>  8) & 0xFF) / 255,
                    blue:  Double( value        & 0xFF) / 255
                )
                return
            }
            self = .accentColor
            return
        }
        switch s.lowercased() {
        case "black":        self = .black
        case "blue":         self = .blue
        case "brown":        self = .brown
        case "cyan":         self = .cyan
        case "gray", "grey": self = .gray
        case "green":        self = .green
        case "indigo":       self = .indigo
        case "mint":         self = .mint
        case "orange":       self = .orange
        case "pink":         self = .pink
        case "purple":       self = .purple
        case "red":          self = .red
        case "teal":         self = .teal
        case "white":        self = .white
        case "yellow":       self = .yellow
        default:             self = .accentColor
        }
    }
}
