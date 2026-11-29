//
//  PatcherMenuApp.swift
//  PatcherMenu
//
//  Created by Gil Burns on 4/22/26.
//

import SwiftUI
import AppKit

@main
struct PatcherMenuApp: App {
    @StateObject private var viewModel = PatcherMenuViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuStatusView()
                .environmentObject(viewModel)
        } label: {
            // MenuBarIconView is a proper View with @ObservedObject so it re-renders
            // whenever stagedPatches or preferences change — unlike a @ViewBuilder on
            // the App struct, which does not react to @StateObject updates.
            MenuBarIconView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .appTermination) { }
        }
    }
}


/// Reactive menu bar icon.
///
/// Icon behaviour (controlled by the MenuBarIcon and MenuBarIconTemplate preferences):
///   - Empty      → built-in SF Symbol; switches between two symbols to signal pending state.
///   - Path       → PNG scaled to fit 16×16; pending state shown as an orange dot badge.
///                  Drawn as a template (shape only) unless MenuBarIconTemplate is false.
///   - SF Symbol  → named symbol; pending state shown as an orange dot badge.
///
/// The label always receives a single pre-composited NSImage; ZStack and Shape views are
/// unreliable when used directly inside MenuBarExtra labels. See MenuBarIconRenderer.
private struct MenuBarIconView: View {
    @ObservedObject var viewModel: PatcherMenuViewModel
    // Read so the label re-renders when the menu bar appearance flips; the badged
    // image resolves its tint color at draw time, and a fresh NSImage forces a redraw.
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = colorScheme
        Image(nsImage: MenuBarIconRenderer.image(
            icon: viewModel.preferences.menuBarIcon,
            templatePNG: viewModel.preferences.menuBarIconTemplate,
            hasPending: viewModel.hasPendingPatches))
            .help(viewModel.preferences.appTitle)
    }
}

/// Builds the menu bar status item image.
///
/// A template image adapts to every menu bar appearance (light, dark, wallpaper tint,
/// inactive display), but AppKit keeps only its alpha channel, so it cannot carry the
/// orange pending badge. So:
///   - No badge → a true template image.
///   - Badge    → a non-template image whose drawing handler tints the glyph with
///                `labelColor`, resolved against the appearance AppKit is drawing in,
///                then draws the orange dot on top.
///   - Full-color PNG (MenuBarIconTemplate = false) → drawn as-is, plus the badge.
enum MenuBarIconRenderer {
    static let size = NSSize(width: 16, height: 16)
    private static let badgeDiameter: CGFloat = 5
    /// Clear ring cut out of the glyph around the badge so the dot stays legible.
    private static let badgeGap: CGFloat = 1

    static func image(icon: String, templatePNG: Bool, hasPending: Bool) -> NSImage {
        let glyph: NSImage
        var tinted = true
        var badge = hasPending

        if icon.isEmpty {
            // Built-in icon signals pending state by switching symbols — no badge.
            glyph = symbol(statusSymbolName(hasPending: hasPending))
            badge = false
        } else if icon.hasPrefix("/") || icon.hasPrefix("~") {
            let path = (icon as NSString).expandingTildeInPath
            if let png = NSImage(contentsOfFile: path) {
                glyph = png
                tinted = templatePNG
            } else {
                glyph = symbol("questionmark.square")
            }
        } else {
            glyph = symbol(icon)
        }

        let result = compose(glyph: glyph, tinted: tinted, badge: badge)
        result.isTemplate = tinted && !badge
        return result
    }

    static func statusSymbolName(hasPending: Bool) -> String {
        // The trianglehead symbols don't render on macOS 15 and earlier.
        if #available(macOS 26, *) {
            return hasPending ? "plus.arrow.trianglehead.clockwise"
                              : "checkmark.arrow.trianglehead.clockwise"
        }
        return hasPending ? "plus.rectangle" : "checkmark.rectangle"
    }

    private static func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "questionmark.square", accessibilityDescription: nil)
            ?? NSImage(size: size)
    }

    private static func compose(glyph: NSImage, tinted: Bool, badge: Bool) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // Isolate compositing so .sourceIn / .clear only affect this icon,
            // not whatever is already in the destination.
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)

            glyph.draw(in: aspectFit(glyph.size, in: rect),
                       from: .zero, operation: .sourceOver, fraction: 1)

            if tinted {
                // Keep the glyph's alpha, replace its color. labelColor resolves
                // against NSAppearance.currentDrawing() — the menu bar's appearance.
                NSColor.labelColor.setFill()
                rect.fill(using: .sourceIn)
            }

            if badge {
                let dot = NSRect(x: rect.maxX - badgeDiameter, y: rect.maxY - badgeDiameter,
                                 width: badgeDiameter, height: badgeDiameter)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: dot.insetBy(dx: -badgeGap, dy: -badgeGap))
                ctx.setBlendMode(.normal)
                ctx.setFillColor(NSColor.systemOrange.cgColor)
                ctx.fillEllipse(in: dot)
            }

            ctx.endTransparencyLayer()
            return true
        }
    }

    private static func aspectFit(_ content: NSSize, in rect: NSRect) -> NSRect {
        guard content.width > 0, content.height > 0 else { return rect }
        let scale = min(rect.width / content.width, rect.height / content.height)
        let w = content.width * scale, h = content.height * scale
        return NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
    }
}
