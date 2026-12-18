//
//  PatcherXPCProtocol.swift
//
//  Shared XPC protocol between patcherscheduler (server) and PatcherMenu (client).
//  Add to both targets via target membership in Xcode.
//

import Foundation

@objc protocol PatcherXPCProtocol {
    /// Trigger a scheduler phase immediately, bypassing normal cadence.
    /// - Parameters:
    ///   - phase: One of "scan", "check", "stage", "apply"
    ///   - reply: Called with (true, "queued") on success, or (false, reason) on failure.
    ///            Called before the phase runs — use the ViewModel refresh to observe results.
    func triggerPhase(_ phase: String, reply: @escaping (Bool, String) -> Void)

    /// Install a single Installomator label via `patcher ensure <label>`.
    /// - Parameters:
    ///   - label: A valid Installomator label name (e.g. "microsoftword")
    ///   - reply: Called with (true, "queued") once the label is in install_queue.json (or
    ///            was already there); watch install_queue.json and active_phase.json via
    ///            the Config folder watcher for queue position and live progress.
    func installLabel(_ label: String, reply: @escaping (Bool, String) -> Void)

    /// Update one pending app now (PatcherMenu's per-item install button) via
    /// `patcher ensure <label> --user-initiated`. Shares the install queue with
    /// `installLabel`; an installer already staged for this version is reused. Unlike a
    /// catalog install it is recorded as an ordinary update, and an open app gets the
    /// quit prompt.
    /// - Parameters:
    ///   - label: A valid Installomator label name.
    ///   - reply: Called with (true, "queued") once the label is in install_queue.json.
    func updateLabelNow(_ label: String, reply: @escaping (Bool, String) -> Void)

    /// Remove a label from the install queue before it starts. An install that is
    /// already running can't be cancelled.
    /// - Parameters:
    ///   - label: A label previously passed to `installLabel`.
    ///   - reply: Called with (true, "removed"), or (false, reason) if it wasn't queued.
    func cancelQueuedInstall(_ label: String, reply: @escaping (Bool, String) -> Void)

    /// Apply or remove a custom Finder icon on an app bundle (requires root — handled by daemon).
    /// - Parameters:
    ///   - iconPath: Absolute path to a PNG or ICNS file, or nil to restore the built-in icon.
    ///   - bundlePath: Absolute path to the .app bundle to modify.
    ///   - reply: Called with (true, "ok") on success, or (false, reason) on failure.
    func setAppIcon(iconPath: String?, bundlePath: String, reply: @escaping (Bool, String) -> Void)

    /// Relay a user's response to an actionable notification (sent by PatcherNotifier).
    /// The daemon records it for the patcher process waiting on that event.
    /// - Parameters:
    ///   - eventID: The PatcherNotificationEvent id the user responded to.
    ///   - action: A NotificationResponseAction raw value ("quitAndUpdate" or "skip").
    ///   - reply: Called with (true, "recorded") on success, or (false, reason) on failure.
    func respondToNotification(_ eventID: String, action: String, reply: @escaping (Bool, String) -> Void)

    /// Relay a response to a window PatcherNotifier is showing for patcher (sent by
    /// PatcherNotifier). The daemon records it for the patcher process waiting on it.
    /// - Parameters:
    ///   - sessionID: The DialogSession id.
    ///   - response: A DialogResponse raw value ("displayed", "primary", "secondary", "dismissed").
    ///   - value: The menu choice sent with "primary", if the window has a menu.
    ///   - reply: Called with (true, "recorded") on success, or (false, reason) on failure.
    func respondToDialog(_ sessionID: String, response: String, value: String?,
                         reply: @escaping (Bool, String) -> Void)
}
