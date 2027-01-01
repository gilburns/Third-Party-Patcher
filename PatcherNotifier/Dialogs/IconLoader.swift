//
//  IconLoader.swift
//  PatcherNotifier
//
//  Turns a dialog icon spec into an image. Specs use swiftDialog's syntax so the
//  DialogIcon / OverlayIcon values in deployed profiles keep working:
//
//    /path/to/App.app          the app's Finder icon (see appIcon for the fallbacks)
//    /path/to/image.png|icns   the image file
//    https://…                 downloaded once and cached
//    caution | info | stop | computer
//    SF=symbol.name,weight=bold,colour=#hex      single-colour SF Symbol
//    SF=symbol.name,palette=gray,red             palette SF Symbol (colours follow palette=)
//

import AppKit
import OSLog
import UniformTypeIdentifiers

final class IconLoader {

    static let shared = IconLoader()

    private var cache: [String: NSImage] = [:]
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    /// The image for `spec`, or nil when it can't be resolved. `label` is the
    /// Installomator label the icon belongs to, when known: its metadata icon stands in
    /// for an app whose Finder icon comes back generic.
    func image(for spec: String, label: String? = nil) async -> NSImage? {
        let spec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { return nil }
        let key = label.map { "\(spec)|\($0)" } ?? spec
        if let cached = cache[key] { return cached }

        if let url = URL(string: spec), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            if let task = inFlight[spec] { return await task.value }
            let task = Task<NSImage?, Never> {
                do {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    return NSImage(data: data)
                } catch {
                    notifierLog.error("Icon download failed for \(spec, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
            inFlight[spec] = task
            let image = await task.value
            inFlight[spec] = nil
            if let image { cache[spec] = image }
            return image
        }

        let image = Self.localImage(for: spec, label: label)
        if let image { cache[key] = image }
        return image
    }

    private static func localImage(for spec: String, label: String?) -> NSImage? {
        if spec.lowercased().hasPrefix("sf=") { return symbolImage(spec) }

        let coreTypes = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
        switch spec.lowercased() {
        // AlertCautionIcon.icns is gone from recent macOS; the named image is the same icon.
        case "caution", "warning": return NSImage(contentsOfFile: coreTypes + "AlertCautionIcon.icns")
                                       ?? NSImage(named: NSImage.cautionName)
        case "info":               return NSImage(contentsOfFile: coreTypes + "AlertNoteIcon.icns")
        case "stop", "error":      return NSImage(contentsOfFile: coreTypes + "AlertStopIcon.icns")
        case "computer":           return NSImage(named: NSImage.computerName)
        default: break
        }

        let path = (spec as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        if path.hasSuffix(".app") || path.hasSuffix(".app/") {
            return appIcon(atPath: path, label: label)
        }
        return NSImage(contentsOfFile: path)
    }

    // MARK: App icons

    /// The app's Finder icon. LaunchServices sometimes hands back the generic app icon
    /// for an app that has its own (stale records for the same bundle ID are one cause),
    /// so a generic result falls back to the label's metadata icon, then to the icon file
    /// the app's Info.plist names, and only then stays generic.
    static func appIcon(atPath path: String, label: String?) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        guard isGenericAppIcon(icon) else { return icon }

        if let label, let png = localLabelIconPath(label: label), let image = NSImage(contentsOfFile: png) {
            notifierLog.info("Generic icon for \(path, privacy: .public) — using the \(label, privacy: .public) metadata icon")
            return image
        }
        if let image = bundleIconFile(atPath: path) {
            notifierLog.info("Generic icon for \(path, privacy: .public) — using its CFBundleIconFile")
            return image
        }
        return icon
    }

    /// The generic app icon drawn small, to compare other icons against.
    private static let genericAppIconPixels = pixels(of: NSWorkspace.shared.icon(for: .applicationBundle))

    /// True when `icon` draws exactly as the generic app icon does.
    private static func isGenericAppIcon(_ icon: NSImage) -> Bool {
        guard let generic = genericAppIconPixels else { return false }
        return pixels(of: icon) == generic
    }

    /// `image` drawn into a 32×32 RGBA bitmap.
    private static func pixels(of image: NSImage) -> Data? {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.bitmapData.map { Data(bytes: $0, count: rep.bytesPerRow * side) }
    }

    /// The .icns the bundle's CFBundleIconFile names. nil for apps that only ship an
    /// asset catalog icon (CFBundleIconName).
    private static func bundleIconFile(atPath path: String) -> NSImage? {
        guard let bundle = Bundle(path: path),
              let name = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              !name.isEmpty else { return nil }
        let file = (name as NSString).pathExtension.isEmpty ? name + ".icns" : name
        guard let url = bundle.resourceURL?.appendingPathComponent(file) else { return nil }
        return NSImage(contentsOf: url)
    }

    /// Parses "SF=name,key=value,…". A bare value after `palette=` adds another palette colour.
    private static func symbolImage(_ spec: String) -> NSImage? {
        var parts = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        let name = String(parts.removeFirst().dropFirst(3))

        var weight: NSFont.Weight = .regular
        var palette: [NSColor] = []
        var single: NSColor?
        var lastKey = ""
        for part in parts {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                lastKey = pair[0].lowercased()
                switch lastKey {
                case "weight":                       weight = fontWeight(pair[1])
                case "palette":                      palette.append(color(pair[1]))
                case "colour", "color", "colour1", "color1": single = color(pair[1])
                case "colour2", "color2":            palette = [single ?? .labelColor, color(pair[1])]
                default: break
                }
            } else if lastKey == "palette" {
                palette.append(color(part))
            }
        }

        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        var config = NSImage.SymbolConfiguration(pointSize: 256, weight: weight)
        if palette.count >= 2 {
            config = config.applying(NSImage.SymbolConfiguration(paletteColors: palette))
        } else if let colour = single ?? palette.first {
            config = config.applying(NSImage.SymbolConfiguration(hierarchicalColor: colour))
        }
        return base.withSymbolConfiguration(config)
    }

    private static func fontWeight(_ value: String) -> NSFont.Weight {
        switch value.lowercased() {
        case "ultralight": return .ultraLight
        case "thin":       return .thin
        case "light":      return .light
        case "medium":     return .medium
        case "semibold":   return .semibold
        case "bold":       return .bold
        case "heavy":      return .heavy
        case "black":      return .black
        default:           return .regular
        }
    }

    /// Colour names and hex values, matching the brand colour preferences.
    static func color(_ value: String) -> NSColor {
        NSColor(hex: brandColorHex(value)) ?? .labelColor
    }
}

extension NSColor {
    /// "RRGGBB", with or without a leading "#".
    convenience init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt64(digits, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                  green:   CGFloat((value >> 8) & 0xFF) / 255,
                  blue:    CGFloat(value & 0xFF) / 255,
                  alpha:   1)
    }
}
