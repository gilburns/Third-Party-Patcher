//
//  DiskSpaceBanner.swift
//  Available Software
//
//  The low-storage notice across the top of the detail column: the same message as
//  PatcherMenu's, laid out as a bar for the wider window.
//

import SwiftUI

struct DiskSpaceBanner: View {
    let pause: DiskPause
    /// Names of the apps held back on their own, when the floors don't pause everything.
    let heldApps: [String]

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "internaldrive")
                .font(.title2)
                .foregroundStyle(.orange)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.subheadline)
                    .fontWeight(.semibold)
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(action: openStorageSettings) {
                Text("Open Storage Settings",
                     comment: "Low-storage banner button: opens the Storage pane of System Settings, where the user can free up disk space.")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
    }

    private var title: Text {
        switch (pause.downloadsPaused, pause.installsPaused) {
        case (true, true):
            return Text("Downloads and installs paused",
                        comment: "Low-storage banner title: updates are neither downloaded nor installed because the disk is nearly full.")
        case (false, true):
            return Text("Installs paused",
                        comment: "Low-storage banner title: downloaded updates are not installed because the disk is nearly full.")
        case (true, false):
            return Text("Downloads paused",
                        comment: "Low-storage banner title: updates are not downloaded because the disk is nearly full.")
        case (false, false):
            return Text("Some updates paused",
                        comment: "Low-storage banner title: a few updates are too big for the disk space left; the rest still download and install.")
        }
    }

    private var available: String { pause.availableBytes.formatted(.byteCount(style: .decimal)) }

    private var detail: Text {
        if !pause.downloadsPaused && !pause.installsPaused, !heldApps.isEmpty {
            return Text("There isn't enough storage to update \(heldApps.formatted(.list(type: .and))) (\(available) available). Free up space to continue.",
                        comment: "Low-storage banner detail. First %@ = the apps whose updates don't fit, such as “Xcode and Photoshop”; second %@ = the free disk space, such as “8.2 GB”.")
        }
        return Text("This Mac is low on storage (\(available) available). Free up space to continue.",
                    comment: "Low-storage banner detail. %@ = the free disk space, already formatted such as “8.2 GB”.")
    }

    private func openStorageSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") else { return }
        NSWorkspace.shared.open(url)
    }
}
