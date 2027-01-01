//
//  MenuStatusView.swift
//  PatcherMenu
//
//  Created by Gil Burns on 4/22/26.
//

import AppKit
import SwiftUI

// Makes the MenuBarExtra window opaque so colors render identically to how they
// appear in regular NSWindow toolbars. Without this, NSVisualEffectView's
// behind-window blending subtly shifts all colors relative to what's on screen
// behind the popover. Side effect: the popover has a flat, non-translucent look.
private struct OpaqueWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.isOpaque = true
            window.backgroundColor = NSColor.windowBackgroundColor
        }
    }
}

struct MenuStatusView: View {
    @EnvironmentObject private var vm: PatcherMenuViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var showingHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            Divider()
            actionSection
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let pause = vm.powerPause {
                    PowerPauseNotice(pause: pause)
                } else if let pause = vm.diskPause {
                    DiskPauseNotice(pause: pause, heldApps: vm.displayNames(forLabels: pause.heldLabels))
                } else if let pause = vm.meteredPause {
                    MeteredPauseNotice(pause: pause)
                }
                patchSection
                if !vm.detectedPatches.isEmpty {
                    Divider()
                    pendingDownloadsSection
                }
                if !vm.heldApps.isEmpty {
                    Divider()
                    heldSection
                }
                
                deadlineSection
                
                if vm.preferences.showActivitySection {
                    Divider()
                    activitySection
                }
            }
            .padding(12)
            Divider()
            footerSection
        }
        .frame(width: 360)
        .background(OpaqueWindowBackground())
    }
    

    // MARK: - Header

    private var headerSection: some View {
        let prefs = Preferences()
        let bgColor   = prefs.brandBackgroundColor
        let fontColor = prefs.brandFontColor

        return HStack(alignment: .center) {
            
            HStack(spacing: 5) {
                HeaderIcon(preferences: vm.preferences, size: 48)
                    .padding(.top, -5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.preferences.appTitle)
                        .font(.title3)
                        .foregroundColor(fontColor)
                    Text(vm.refreshedText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .foregroundColor(fontColor)
                        .padding(.leading, 5)
                }
            }
            Spacer()
            if vm.isBusy {
                ProgressView().scaleEffect(0.7).padding(.trailing, 4)
            }
            if vm.preferences.showHelpButton {
                Button {
                    showingHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.plain)
//                .foregroundStyle(.secondary)
                .foregroundColor(fontColor)
                .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                    SupportInfoView(preferences: vm.preferences)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(bgColor)
    }

    
    private struct HeaderIcon: View {
        let preferences: Preferences
        let size: CGFloat

        init(preferences: Preferences, size: CGFloat = 48) {
            self.preferences = preferences
            self.size = size
        }

        var body: some View {
            ZStack(alignment: .bottomTrailing) {
                mainImage
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)

                if preferences.useOverlayIcon, let overlay = Self.overlayImage(for: preferences) {
                    overlay
                        .resizable()
                        .scaledToFit()
                        .frame(width: size * 0.40, height: size * 0.40)
                        .offset(x: 4, y: 4)
                }
            }
            .frame(width: size + 4, height: size + 4)
        }

        private var mainImage: Image {
            let iconStr = preferences.dialogIcon

            if iconStr.isEmpty {
                let cached = AppConstants.composedDialogIconURL
                if let img = NSImage(contentsOf: cached) { return Image(nsImage: img) }
                if let img = NSImage(named: NSImage.computerName) { return Image(nsImage: img) }
                return Image(systemName: "desktopcomputer")
            }
            if iconStr.hasPrefix("/") || iconStr.hasPrefix("~") {
                let path = (iconStr as NSString).expandingTildeInPath
                if let img = NSImage(contentsOfFile: path) { return Image(nsImage: img) }
                return Image(systemName: "desktopcomputer")
            }
            if iconStr.hasPrefix("SF=") {
                let symbolName = String(iconStr.dropFirst(3).split(separator: ",").first ?? "desktopcomputer")
                return Image(systemName: symbolName)
            }
            return Image(systemName: iconStr)
        }

        static func overlayImage(for preferences: Preferences) -> Image? {
            let explicit = preferences.overlayIcon
            if !explicit.isEmpty {
                let path = (explicit as NSString).expandingTildeInPath
                if let img = NSImage(contentsOfFile: path) { return Image(nsImage: img) }
            }
            let candidates = [
                "/Library/Application Support/JAMF/Jamf.app/Contents/Resources/AppIcon.icns",
                "/Applications/Self Service.app/Contents/Resources/AppIcon.icns",
                "/Applications/Self-Service.app/Contents/Resources/AppIcon.icns",
                "/Applications/Manager.app/Contents/Resources/AppIcon.icns",
                "/Library/Addigy/macmanage/MacManage.app/Contents/Resources/atom.icns",
                "/Library/Intune/Microsoft Intune Agent.app/Contents/Resources/AppIcon.icns",
                "/Applications/Company Portal.app/Contents/Resources/AppIcon.icns",
                "/Applications/Workspace ONE Intelligent Hub.app/Contents/Resources/AppIcon.icns",
                "/Applications/Kandji Self Service.app/Contents/Resources/AppIcon.icns",
                "/usr/local/sbin/FileWave.app/Contents/Resources/fwGUI.app/Contents/Resources/kiosk.icns",
                "/System/Applications/App Store.app/Contents/Resources/AppIcon.icns",
                "/Applications/App Store.app/Contents/Resources/AppIcon.icns",
            ]
            return candidates.first(where: { FileManager.default.fileExists(atPath: $0) })
                .flatMap { NSImage(contentsOfFile: $0) }
                .map { Image(nsImage: $0) }
        }
    }


    // MARK: - Action section
    
    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            MenuSectionHeader("Actions")
            
            HStack {
                Menu {
                    Button("Apply pending updates") {
                        vm.triggerPhase("apply")
                        dismissWindow()
                    }
                        .disabled(!vm.hasPendingPatches || vm.installsBlockedByDisk)
                        .help(!vm.hasPendingPatches
                              ? Text("No staged updates — run Download first")
                              : vm.installsBlockedByDisk
                                ? Text("Not enough storage to install updates — free up space first",
                                   comment: "Tooltip on a disabled Apply item or button while the Mac is too low on storage to install updates.")
                                : Text("Apply any staged pending updates"))
                    if vm.preferences.showMenuDownloadAction
                        || vm.preferences.showMenuCheckAction
                        || vm.preferences.showMenuScanAction {
                        Divider()
                    }
                    if vm.preferences.showMenuDownloadAction {
                        Button("Download new Updates") { vm.triggerPhase("stage") }
                            .disabled(!vm.hasDetectedUpdates || vm.downloadsBlockedByDisk)
                            .help(!vm.hasDetectedUpdates
                                  ? Text("No new updates detected — run Check or Scan first")
                                  : vm.downloadsBlockedByDisk
                                    ? Text("Not enough storage to download updates — free up space first",
                                           comment: "Tooltip on the disabled Download new Updates item in the Run Now menu while the Mac is too low on storage to download.")
                                    : Text("Download and verify any available updates"))
                    }
                    if vm.preferences.showMenuCheckAction {
                        Button("Check for Updates") {
                            vm.triggerPhase("check")
                            dismissWindow()
                        }
                            .disabled(!vm.hasDiscoveredApps)
                            .help(vm.hasDiscoveredApps
                                  ? Text("Check for any available updates for previously discovered apps")
                                  : Text("No apps discovered yet — run Full Discovery Scan first"))
                    }
                    if vm.preferences.showMenuScanAction {
                        Button("Full Discovery Scan") { vm.triggerPhase("scan") }
                            .help("Runs a full discovery scan for installed applications. This can take a while.")
                    }
                } label: {
                    Label("Run Now", systemImage: "play.circle")
                        .font(.caption)
                }
                .menuStyle(.button)
                .buttonStyle(.accessoryBar)
                .foregroundStyle(.foreground)
                .controlSize(.small)
                .help("Run actions…")

                Spacer()

                if vm.preferences.showAvailableSoftwareButton {
                    AvailableSoftwareButton(open: openInAvailableSoftware)
                } else {
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }


    // MARK: - Patch status

    private var patchSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                MenuSectionHeader("Pending Updates")
                Spacer()
                Text("Count: \(vm.stagedPatches.count)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 2)
            }

            if vm.stagedPatches.isEmpty, let status = vm.firstRunStatus {
                // Fresh install — nothing has been scanned yet, so
                // "All apps up to date" would be misleading.
                FirstRunNotice(status: status)
            } else if vm.stagedPatches.isEmpty, let startText = vm.initialDelayText {
                // Initial deployment delay — nothing has been scanned yet, so
                // "All apps up to date" would be misleading.
                Label(startText, systemImage: "hourglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let end = vm.initialDelayEndDate, end > Date() {
                    Text("Initial setup delay ends around \(formatDate(end))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                }
            } else if vm.stagedPatches.isEmpty, !vm.detectedPatches.isEmpty {
                // Updates found but not downloaded yet — not "up to date". The
                // Pending Downloads section below lists them.
                if vm.activePhase == "stage" {
                    Label("Downloading \(vm.detectedPatches.count) updates…",
                          systemImage: "arrow.down.circle")
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                } else {
                    Label("\(vm.detectedPatches.count) updates found",
                          systemImage: "arrow.down.circle")
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                    Text("They will download automatically, then be ready to install.",
                         comment: "Pending Updates: shown under “N updates found” when updates were detected but not downloaded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                        .wrapsInPopover()
                }
            } else if vm.stagedPatches.isEmpty {
                Label("All apps up to date", systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)

                // Monthly mode: show upcoming patch day even when nothing is pending
                if vm.preferences.monthlyPatchingCadenceEnabled, let next = vm.nextPatchDay {
                    Text("Next patch cycle: \(next, format: .dateTime.weekday(.wide).month(.abbreviated).day())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            } else {
                ForEach(vm.stagedPatches) { patch in
                    PendingUpdateRow(color: .orange, name: patch.displayName,
                                     installedVersion: patch.installedVersion,
                                     newVersion: patch.newVersion)
                    .revealOnModifierClick(
                        app: { revealInFinder(patch.installPaths) },
                        cache: { openCacheFolder(patch.id) }
                    )
                    .installNowButton(enabled: vm.preferences.showMenuInstallItemAction,
                                      busy: vm.isUpdatingNow(patch.id),
                                      blockedHelp: vm.updateBlockedByDisk(patch.id) ? Text("Not enough storage for this update — free up space first",
                                                       comment: "Tooltip on a disabled install button while the Mac is too low on storage for that update.") : nil,
                                      help: Text("Install this update now",
                                                 comment: "Tooltip on the install button next to an app in the menu bar window's Pending Updates list.")) {
                        vm.updateNow(patch.id)
                    }
                    .detailsButton(enabled: vm.preferences.showAvailableSoftwareButton) {
                        openInAvailableSoftware(.pendingUpdates(label: patch.id))
                    }
                }
            }
        }
    }

    /// An app in the Pending Updates or Pending Downloads list: “1.0.0 → 1.0.1” after the
    /// name, or only the new version when the installed one is unknown or the pair doesn't
    /// fit on one line. The tooltip then still shows both.
    private struct PendingUpdateRow: View {
        let color: Color
        let name: String
        let installedVersion: String?
        let newVersion: String

        private var versionChange: String? {
            guard let installedVersion, !installedVersion.isEmpty,
                  !newVersion.isEmpty, installedVersion != newVersion else { return nil }
            return "\(installedVersion) → \(newVersion)"
        }

        var body: some View {
            if let versionChange {
                ViewThatFits(in: .horizontal) {
                    row(version: versionChange)
                    row(version: newVersion)
                        .help(Text(verbatim: versionChange))
                }
            } else {
                row(version: newVersion)
            }
        }

        private func row(version: String) -> some View {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(verbatim: name)
                    .font(.subheadline)
                Spacer()
                if !version.isEmpty {
                    Text(verbatim: version)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - First run

    /// Shown until the first scan lands, so a new install explains the minutes it spends
    /// downloading app information and labels instead of looking idle.
    private struct FirstRunNotice: View {
        let status: PatcherMenuViewModel.FirstRunStatus

        var body: some View {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if status == .waiting {
                        Image(systemName: "hourglass")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    title
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    detail
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .combine)
        }

        private var title: Text {
            switch status {
            case .waiting:
                return Text("Getting ready",
                            comment: "Menu notice title on a new install, before the first update check has started.")
            case .downloadingAppInfo, .scanning:
                return Text("Setting up for the first time",
                            comment: "Menu notice title on a new install while the first update check is being prepared or run.")
            }
        }

        private var detail: Text {
            switch status {
            case .waiting:
                return Text("The first check for installed apps and updates will start shortly.",
                            comment: "Menu notice detail on a new install: the first scan has not started yet.")
            case .downloadingAppInfo:
                return Text("Downloading information about supported apps. This can take a few minutes.",
                            comment: "Menu notice detail on a new install: the catalog of supported apps is downloading before the first scan.")
            case .scanning:
                return Text("Looking for installed apps and checking for updates. This can take a few minutes.",
                            comment: "Menu notice detail on a new install: the first full scan of installed apps is running.")
            }
        }
    }

    // MARK: - Paused by power state

    /// Explains that the scheduler is holding back downloads and/or installs because
    /// the Mac is on battery (BatteryAllowedPhases) or its charge is low
    /// (BatteryMinimumPercent), and what the user can do about it.
    private struct PowerPauseNotice: View {
        let pause: PowerPause

        var body: some View {
            PauseNoticeBox(symbolName: symbolName, title: title, detail: detail)
        }

        private var symbolName: String {
            if pause.onUPS { return "bolt.slash" }
            if pause.lowBatteryPercent != nil { return "battery.25percent" }
            return "powerplug"
        }

        private var title: Text {
            MenuStatusView.pauseNoticeTitle(downloads: pause.downloadsPaused, installs: pause.installsPaused)
        }

        private var detail: Text {
            if pause.onUPS {
                return Text("This Mac is running on backup power. Updates will continue when power is restored.",
                            comment: "Menu notice detail: the Mac is powered by a UPS during a power outage.")
            }
            if let pct = pause.lowBatteryPercent {
                return Text("The battery is low (\(Double(pct) / 100, format: .percent)). Connect to power to continue.",
                            comment: "Menu notice detail. %@ = the battery charge, already formatted as a percentage such as “14%”.")
            }
            return Text("This Mac is on battery power. Connect to power to continue.",
                        comment: "Menu notice detail: updates wait until the laptop is plugged in.")
        }
    }

    // MARK: - Paused by metered network

    /// Explains that the scheduler is holding back downloads and/or installs because the
    /// Mac is on a personal hotspot, cellular, or Low Data Mode network (MeteredAllowedPhases).
    private struct MeteredPauseNotice: View {
        let pause: MeteredPause

        var body: some View {
            PauseNoticeBox(symbolName: "personalhotspot", title: title, detail: detail)
        }

        private var title: Text {
            MenuStatusView.pauseNoticeTitle(downloads: pause.downloadsPaused, installs: pause.installsPaused)
        }

        private var detail: Text {
            if pause.lowDataModeOnly {
                return Text("This network uses Low Data Mode. Updates will continue on another network, or when Low Data Mode is turned off.",
                            comment: "Menu notice detail: updates wait because the current Wi-Fi network has Low Data Mode turned on.")
            }
            return Text("This Mac is on a personal hotspot or cellular connection. Updates will continue on a regular network.",
                        comment: "Menu notice detail: updates wait to save mobile data while the Mac is connected through a phone's hotspot.")
        }
    }

    // MARK: - Paused by low disk space

    /// Explains that the scheduler is holding back downloads and/or installs because the
    /// disk is nearly full (DiskMinimumFreeGBStage / DiskMinimumFreeGBApply), with a button
    /// to the Storage pane of System Settings.
    private struct DiskPauseNotice: View {
        let pause: DiskPause
        /// Names of the apps held back on their own, when the floors don't pause everything.
        let heldApps: [String]

        var body: some View {
            PauseNoticeBox(symbolName: "internaldrive", title: title, detail: detail,
                           action: (Text("Open Storage Settings",
                                         comment: "Menu notice button: opens the Storage pane of System Settings, where the user can free up disk space."),
                                    openStorageSettings))
        }

        private var title: Text {
            if !pause.downloadsPaused && !pause.installsPaused {
                return Text("Some updates paused",
                            comment: "Menu notice title: a few updates are too big for the disk space left; the rest still download and install.")
            }
            return MenuStatusView.pauseNoticeTitle(downloads: pause.downloadsPaused, installs: pause.installsPaused)
        }

        private var detail: Text {
            if !pause.downloadsPaused && !pause.installsPaused, !heldApps.isEmpty {
                return Text("There isn't enough storage to update \(heldApps.formatted(.list(type: .and))) (\(pause.availableBytes.formatted(.byteCount(style: .decimal))) available). Free up space to continue.",
                            comment: "Menu notice detail. First %@ = the apps whose updates don't fit, such as “Xcode and Photoshop”; second %@ = the free disk space, such as “8.2 GB”.")
            }
            return Text("This Mac is low on storage (\(pause.availableBytes.formatted(.byteCount(style: .decimal))) available). Free up space to continue.",
                 comment: "Menu notice detail. %@ = the free disk space, already formatted such as “8.2 GB”.")
        }

        private func openStorageSettings() {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") else { return }
            NSWorkspace.shared.open(url)
        }
    }

    /// Title for the paused-updates notices, whether power, disk space or a metered network is the cause.
    private static func pauseNoticeTitle(downloads: Bool, installs: Bool) -> Text {
        switch (downloads, installs) {
        case (true, true):
            return Text("Downloads and installs paused",
                        comment: "Menu notice title: updates are neither downloaded nor installed for now — the Mac is on battery, its battery is low, its disk is nearly full, or it is on a metered network such as a personal hotspot.")
        case (false, true):
            return Text("Installs paused",
                        comment: "Menu notice title: downloaded updates are not installed for now — the Mac is on battery, its battery is low, its disk is nearly full, or it is on a metered network such as a personal hotspot.")
        default:
            return Text("Downloads paused",
                        comment: "Menu notice title: updates are not downloaded for now — the Mac is on battery, its battery is low, its disk is nearly full, or it is on a metered network such as a personal hotspot.")
        }
    }

    /// Shared layout for the paused-updates notices.
    private struct PauseNoticeBox: View {
        let symbolName: String
        let title: Text
        let detail: Text
        /// A button under the detail text, for a notice the user can act on from here.
        var action: (label: Text, perform: () -> Void)? = nil

        var body: some View {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbolName)
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    title
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    detail
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let action {
                        Button(action: action.perform) { action.label }
                            .buttonStyle(.link)
                            .font(.caption)
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            // Keep a button reachable on its own; otherwise read the notice as one element.
            .accessibilityElement(children: action == nil ? .combine : .contain)
        }
    }

    // MARK: - Pending downloads

    private var pendingDownloadsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                MenuSectionHeader("Pending Downloads")
                Spacer()
                Text("Count: \(vm.detectedPatches.count)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 2)
            }
            ForEach(vm.detectedPatches) { patch in
                PendingUpdateRow(color: .blue, name: patch.displayName,
                                 installedVersion: patch.installedVersion,
                                 newVersion: patch.availableVersion ?? "")
                .revealOnModifierClick(
                    app: { revealInFinder(patch.installPaths) },
                    cache: { openCacheFolder(patch.id) }
                )
                .installNowButton(enabled: vm.preferences.showMenuInstallItemAction,
                                  busy: vm.isUpdatingNow(patch.id),
                                  blockedHelp: vm.updateBlockedByDisk(patch.id) ? Text("Not enough storage for this update — free up space first",
                                                       comment: "Tooltip on a disabled install button while the Mac is too low on storage for that update.") : nil,
                                  help: Text("Download and install this update now",
                                             comment: "Tooltip on the install button next to an app in the menu bar window's Pending Downloads list.")) {
                    vm.updateNow(patch.id)
                }
                .detailsButton(enabled: vm.preferences.showAvailableSoftwareButton) {
                    openInAvailableSoftware(.pendingDownloads(label: patch.id))
                }
            }
        }
    }

    // MARK: - Held by IT

    private var heldSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                MenuSectionHeader("Held by Your IT Team")
                Spacer()
                Text("Count: \(vm.heldApps.count)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 2)
            }
            ForEach(vm.heldApps) { app in
                HStack(spacing: 6) {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.indigo)
                    Text(app.displayName)
                        .font(.subheadline)
                    Spacer()
                    if !app.version.isEmpty {
                        Text(app.version)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .help(Text("Your IT team is keeping this app at this version. It won't be updated until they release it.",
                           comment: "Tooltip on an app in the Held by Your IT Team list of the menu bar window."))
                .revealOnModifierClick(
                    app: { revealInFinder(app.installPaths) },
                    cache: { openCacheFolder(app.id) }
                )
                .detailsButton(enabled: vm.preferences.showAvailableSoftwareButton) {
                    openInAvailableSoftware(.details(label: app.id))
                }
            }
        }
    }

    /// Hidden admin diagnostics on pending items: Command-Option-click reveals the installed
    /// copies apply would patch; Command-Option-Shift-click opens the label's cache folder.
    private func revealInFinder(_ paths: [String]) {
        if vm.revealInFinder(paths) {
            dismissWindow()
        }
    }

    private func openCacheFolder(_ label: String) {
        if vm.openCacheFolder(for: label) {
            dismissWindow()
        }
    }

    private func openInAvailableSoftware(_ link: DeepLink) {
        vm.openInAvailableSoftware(link)
        dismissWindow()
    }

    // MARK: - Deadline detail

    @ViewBuilder
    private var deadlineSection: some View {
        if vm.deadlineReference != nil {
            Divider().padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 4) {
                MenuSectionHeader("Deadline details")

                // Hard deadline
                if let deadline = vm.hardDeadlineDate, let days = vm.daysUntilHardDeadline {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "calendar.badge.exclamationmark")
                            .frame(width: 14)
                        if days <= 0 {
                            Text("Hard deadline: TODAY")
                                .font(.caption).fontWeight(.semibold)
                                .foregroundStyle(.red)
                                .wrapsInPopover()
                        } else {
                            Text("Hard deadline: \(shortDate(deadline)) (in \(shortDays(days)))",
                                 comment: "First %@ = a short date such as “Dec 3”; second = days left, such as “5d”.")
                                .font(.caption)
                                .wrapsInPopover()
                        }
                    }
                    .foregroundStyle(deadlineColor(days: days))
                }

                // Focus deadline
                if let focus = vm.focusDeadlineDate {
                    let focusDays = Calendar.current.dateComponents([.day], from: Date(), to: focus).day ?? 0
                    if focusDays > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Image(systemName: "moon.fill")
                                .frame(width: 14)
                            Text("Focus ignored after: \(shortDate(focus)) (in \(shortDays(focusDays)))",
                                 comment: "After this date, Focus / Do Not Disturb no longer postpones update prompts. First %@ = a short date such as “Dec 3”; second = days left, such as “5d”.")
                                .font(.caption)
                                .wrapsInPopover()
                        }
                        .foregroundStyle(.secondary)
                    }
                }

                // Deferral count
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 14)
                    Text(vm.deferralCountText)
                        .font(.caption)
                        .wrapsInPopover()
                }
                .foregroundStyle(.secondary)

                // Next prompt
                if let nextPrompt = vm.nextPromptText {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "clock")
                            .frame(width: 14)
                        Text(nextPrompt)
                            .font(.caption)
                            .wrapsInPopover()
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Activity

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            MenuSectionHeader("Last Activity")
            // A Grid rather than a fixed-width label column, so longer translations of
            // "Apply" / "Stage" widen the column instead of clipping.
            Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 4) {
                activityRow("Apply", phase: "apply", date: vm.schedulerState?.lastApplyDate)
                activityRow("Stage", phase: "stage", date: vm.schedulerState?.lastStageDate)
                activityRow("Check", phase: "check", date: vm.schedulerState?.lastCheckDate)
                activityRow("Scan",  phase: "scan",  date: vm.schedulerState?.lastScanDate)
            }
        }
    }

    private func activityRow(_ label: LocalizedStringKey, phase: String, date: Date?) -> some View {
        let isRunning = vm.activePhase == phase
        return GridRow {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .leading)
            HStack(spacing: 4) {
                if isRunning {
                    Text("Running")
                        .font(.caption)
                        .foregroundStyle(.primary)
                    ProgressView()
                        .scaleEffect(0.40)
                        .frame(width: 25, height: 6)
                } else {
                    Text(date.map { formatDate($0) }
                         ?? String(localized: "Never", comment: "Last Activity: this phase has never run."))
                        .font(.caption)
                        .foregroundStyle(date == nil ? .tertiary : .primary)
                }
            }
        }
        .animation(.default, value: isRunning)
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Button {
                vm.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.accessoryBar)
            .foregroundStyle(.foreground)

            Spacer()

            if !vm.launchedByLaunchAgent {
                Spacer()
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.accessoryBar)
                .font(.caption)
                .foregroundStyle(.foreground)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Helpers

    private func deadlineColor(days: Int) -> Color {
        if days <= 0 { return .red }
        if days <= 3 { return .orange }
        if days <= 7 { return Color(red: 0.8, green: 0.6, blue: 0) }
        return .secondary
    }

    /// "Dec 3", in the user's locale.
    private func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "5d", in the user's locale.
    private func shortDays(_ days: Int) -> String {
        Duration.seconds(days * 86_400).formatted(.units(allowed: [.days], width: .narrow))
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

// MARK: - Support info panel

struct SupportInfoView: View {
    let preferences: Preferences

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Get Help")
                .font(.headline)

            Divider()

            Text(preferences.supportTeamName)
                .font(.subheadline)
                .fontWeight(.medium)

            VStack(alignment: .leading, spacing: 6) {
                contactRow(
                    icon: "envelope.fill",
                    text: preferences.supportTeamEmail,
                    url: URL(string: "mailto:\(preferences.supportTeamEmail)")
                )

                if preferences.supportTeamPhone != "None" {
                    contactRow(icon: "phone.fill", text: preferences.supportTeamPhone, url: nil)
                }

                if preferences.supportTeamWebsite != "None" {
                    let raw = preferences.supportTeamWebsite
                    let urlStr = raw.hasPrefix("http") ? raw : "https://\(raw)"
                    contactRow(icon: "globe", text: raw, url: URL(string: urlStr))
                }
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func contactRow(icon: String, text: String, url: URL?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .frame(width: 14)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            if let url {
                Link(text, destination: url)
                    .font(.subheadline)
                    .lineLimit(2)
            } else {
                Text(text)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
        }
    }
}


// MARK: - Section header

private struct MenuSectionHeader: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.caption2)
            .fontWeight(.semibold)
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .padding(.bottom, 2)
    }
}

private extension View {
    /// Lets a line wrap onto extra lines instead of truncating. The popover is a fixed
    /// 300 pt wide and MenuBarExtra sizes its height to the content's ideal height, so
    /// without this a long line (a longer translation, or the split deferral count) is cut off.
    func wrapsInPopover() -> some View {
        fixedSize(horizontal: false, vertical: true)
    }

    /// Command-Option-click runs `app`, Command-Option-Shift-click runs `cache`. The modifier set
    /// must match exactly; plain clicks and other combinations do nothing.
    /// A details button at the row's trailing edge. It sits outside the row's tap area,
    /// so the modifier clicks keep working.
    func detailsButton(enabled: Bool, action: @escaping () -> Void) -> some View {
        modifier(DetailsButton(enabled: enabled, action: action))
    }

    /// An install-now button at the row's trailing edge, replaced by a spinner while that
    /// update is queued or installing. Like the details button, it sits outside the row's
    /// tap area.
    /// `blockedHelp`, when set, disables the button and explains why.
    func installNowButton(enabled: Bool, busy: Bool, blockedHelp: Text? = nil, help: Text,
                          action: @escaping () -> Void) -> some View {
        modifier(InstallNowButton(enabled: enabled, busy: busy, blockedHelp: blockedHelp,
                                  help: help, action: action))
    }

    /// The row buttons (install now, details): a square version of the hover highlight the
    /// Run Now button gets from `.accessoryBar`, whose side padding would leave wide gaps between these icons.
    func rowActionButtonStyle() -> some View {
        buttonStyle(RowIconButtonStyle())
    }

    func revealOnModifierClick(app: @escaping () -> Void, cache: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .onTapGesture {
                let flags = NSEvent.modifierFlags.intersection([.command, .option, .shift, .control])
                switch flags {
                case [.command, .option]:         app()
                case [.command, .option, .shift]: cache()
                default:                          break
                }
            }
    }
}

/// A split button: clicking the title opens Available Software at Pending Updates, and the
/// chevron on its right offers other panes to open directly.
///
/// `.accessoryBar`, which Run Now uses, gives a split button a permanent gray bezel. So this
/// is borderless, with one hover highlight behind both halves to look like a single button.
private struct AvailableSoftwareButton: View {
    let open: (DeepLink) -> Void
    @State private var hovering = false

    var body: some View {
        Menu {
            // Same names as the panes in Available Software's sidebar.
            Button("All Applications") { open(.all) }
            Button("Software History") { open(.history(label: nil)) }
            Divider()
            Button("About") { open(.about) }
        } label: {
            Label("Available Software", systemImage: "app.gift")
                .font(.caption)
        } primaryAction: {
            open(.pendingUpdates(label: nil))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .foregroundStyle(.foreground)
        .controlSize(.small)
        .fixedSize()
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(hovering ? 0.1 : 0))
        )
        .onHover { hovering = $0 }
        .help("Open Available Software…")
    }
}

private struct DetailsButton: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            HStack(spacing: 4) {
                content
                Button(action: action) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                }
                .rowActionButtonStyle()
                .help(Text("Show details in Available Software",
                           comment: "Tooltip on the info button next to an app in the menu bar window's lists."))
                .accessibilityLabel(Text("Show details in Available Software"))
            }
        } else {
            content
        }
    }
}

private struct InstallNowButton: ViewModifier {
    let enabled: Bool
    let busy: Bool
    let blockedHelp: Text?
    let help: Text
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            HStack(spacing: 4) {
                content
                if busy {
                    // Same footprint as the button it replaces, so the row doesn't shift.
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 16, height: 16)
                        .help(Text("Installing…",
                                   comment: "Tooltip on the spinner that replaces an app's install button in the menu bar window while its update is waiting or installing."))
                } else {
                    Button(action: action) {
                        Image(systemName: "arrow.down.circle")
                            .font(.caption)
                    }
                    .rowActionButtonStyle()
                    .disabled(blockedHelp != nil)
                    .help(blockedHelp ?? help)
                    .accessibilityLabel(help)
                    .accessibilityHint(blockedHelp ?? Text(verbatim: ""))
                }
            }
        } else {
            content
        }
    }
}

/// A square icon button that highlights on hover and darkens while pressed.
private struct RowIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowIconButton(configuration: configuration)
    }

    private struct RowIconButton: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 16, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.2 : hovering ? 0.1 : 0))
                )
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
