//
//  PatcherXPCDelegate.swift
//  patcherscheduler
//
//  NSXPCListenerDelegate that accepts connections from PatcherMenu, Available Software,
//  and PatcherNotifier, and dispatches phase requests onto the shared serial work queue.
//
//  Only those apps may connect: each must carry its expected bundle identifier and be
//  signed by the same Apple team as this daemon. The daemon runs as root and can install
//  software and quit apps, so arbitrary local processes must not be able to drive it.
//

import AppKit
import Foundation
import Security

// MARK: - Listener delegate

final class PatcherXPCDelegate: NSObject, NSXPCListenerDelegate {

    private let workQueue: DispatchQueue

    init(workQueue: DispatchQueue) {
        self.workQueue = workQueue
    }

    private static let clientBundleIDs = [
        "com.gilburns.PatcherMenu",
        AppConstants.availableSoftwareBundleID,
        "com.gilburns.PatcherNotifier"
    ]

    /// Code-signing requirement a client must satisfy, or nil when this daemon has no
    /// team identifier (unsigned or ad-hoc build) — in which case every client is refused.
    private static let clientRequirement: String? = {
        guard let teamID = ownTeamIdentifier() else {
            Logger.log("⚠️ XPC: patcherscheduler has no signing team identifier — all XPC clients will be refused.")
            return nil
        }
        let identifiers = clientBundleIDs.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\" and (\(identifiers))"
    }()

    private static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any]
        else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Up-front check by pid so a rejected client is refused (and logged) immediately.
    /// pid lookups can race with pid reuse, so `setCodeSigningRequirement` below is what
    /// actually enforces the requirement on every message.
    private static func client(pid: pid_t, satisfies requirement: String) -> Bool {
        var code: SecCode?
        var secRequirement: SecRequirement?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &secRequirement) == errSecSuccess,
              let secRequirement
        else { return false }
        return SecCodeCheckValidity(code, [], secRequirement) == errSecSuccess
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let pid = newConnection.processIdentifier
        guard let requirement = Self.clientRequirement,
              Self.client(pid: pid, satisfies: requirement) else {
            Logger.log("⛔️ XPC: rejected connection from pid \(pid) — client does not satisfy the code-signing requirement.")
            return false
        }
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.exportedInterface = NSXPCInterface(with: PatcherXPCProtocol.self)
        newConnection.exportedObject = PatcherXPCHandler(workQueue: workQueue)
        newConnection.invalidationHandler = {
            Logger.log("ℹ️ XPC: connection from pid \(pid) invalidated.")
        }
        newConnection.resume()
        Logger.log("ℹ️ XPC: accepted connection from pid \(pid).")
        return true
    }
}

// MARK: - Protocol handler

final class PatcherXPCHandler: NSObject, PatcherXPCProtocol {

    private let workQueue: DispatchQueue

    init(workQueue: DispatchQueue) {
        self.workQueue = workQueue
    }

    func triggerPhase(_ phase: String, reply: @escaping (Bool, String) -> Void) {
        let valid = ["scan", "check", "stage", "apply", "metadata"]
        guard valid.contains(phase) else {
            reply(false, "Unknown phase '\(phase)'. Valid: \(valid.joined(separator: ", "))")
            return
        }
        Logger.log("▶️ XPC: phase '\(phase)' requested — queuing on work queue.")
        reply(true, "Phase '\(phase)' queued.")
        workQueue.async {
            PatcherScheduler(prefs: Preferences()).runOnDemand(phase: phase)
        }
    }

    /// The trimmed label when it is safe to pass to patcher, else nil.
    private func validLabel(_ label: String) -> String? {
        let safe = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty,
              safe.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }),
              !safe.contains("..")
        else { return nil }
        return safe
    }

    func updateLabelNow(_ label: String, reply: @escaping (Bool, String) -> Void) {
        guard let safe = validLabel(label) else {
            reply(false, "Invalid label name: '\(label)'")
            return
        }
        guard safe != SelfUpdate.label else {
            Logger.log("⏭️ XPC: update-now of '\(safe)' refused — Third Party Patcher updates itself through self-update.")
            reply(false, "Third Party Patcher updates itself.")
            return
        }
        guard InstallQueue.enqueue(safe) else {
            Logger.log("ℹ️ XPC: update-now for '\(safe)' is already queued — ignoring duplicate.")
            reply(true, "'\(safe)' is already queued.")
            return
        }
        Logger.log("▶️ XPC: update-now for label '\(safe)' requested — queued.")
        reply(true, "Queued '\(safe)'.")
        workQueue.async {
            guard InstallQueue.remove(safe) else {
                Logger.log("ℹ️ Update-now for '\(safe)' was cancelled before it started.")
                return
            }
            PatcherScheduler(prefs: Preferences()).updateLabelNow(safe)
        }
    }

    func installLabel(_ label: String, reply: @escaping (Bool, String) -> Void) {
        guard let safe = validLabel(label) else {
            reply(false, "Invalid label name: '\(label)'")
            return
        }
        // Installing our own pkg in-process would stop this daemon mid-install.
        guard safe != SelfUpdate.label else {
            Logger.log("⏭️ XPC: self-service install of '\(safe)' refused — Third Party Patcher updates itself through self-update.")
            reply(false, "Third Party Patcher can't be installed from the catalog.")
            return
        }
        guard InstallQueue.enqueue(safe) else {
            Logger.log("ℹ️ XPC: self-service install for '\(safe)' is already queued — ignoring duplicate.")
            reply(true, "'\(safe)' is already queued.")
            return
        }
        Logger.log("▶️ XPC: self-service install for label '\(safe)' requested — queued.")
        reply(true, "Queued '\(safe)'.")
        workQueue.async {
            // Removing the label marks it as started; if it's already gone, the
            // request was cancelled while it waited.
            guard InstallQueue.remove(safe) else {
                Logger.log("ℹ️ Self-service install for '\(safe)' was cancelled before it started.")
                return
            }
            PatcherScheduler(prefs: Preferences()).ensureLabel(safe)
        }
    }

    func cancelQueuedInstall(_ label: String, reply: @escaping (Bool, String) -> Void) {
        let safe = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if InstallQueue.remove(safe) {
            Logger.log("ℹ️ XPC: queued self-service install for '\(safe)' cancelled.")
            reply(true, "Removed '\(safe)' from the queue.")
        } else {
            reply(false, "'\(safe)' is not queued.")
        }
    }

    func setAppIcon(iconPath: String?, bundlePath: String, reply: @escaping (Bool, String) -> Void) {
        guard bundlePath.hasSuffix(".app"),
              FileManager.default.fileExists(atPath: bundlePath)
        else {
            reply(false, "Invalid bundle path: '\(bundlePath)'")
            return
        }

        if let iconPath {
            guard let image = NSImage(contentsOfFile: iconPath) else {
                reply(false, "Could not load icon from: '\(iconPath)'")
                return
            }
            NSWorkspace.shared.setIcon(image, forFile: bundlePath, options: [])
            Logger.log("ℹ️ XPC: applied custom app icon '\(iconPath)' on '\(bundlePath)'.")
        } else {
            NSWorkspace.shared.setIcon(nil, forFile: bundlePath, options: [])
            Logger.log("ℹ️ XPC: cleared custom app icon from '\(bundlePath)'.")
        }
        reply(true, "ok")
    }

    func respondToNotification(_ eventID: String, action: String, reply: @escaping (Bool, String) -> Void) {
        guard let parsed = NotificationResponseAction(rawValue: action) else {
            reply(false, "Unknown action '\(action)'.")
            return
        }
        // Only accept responses for a prompt that is still queued (and so still being
        // waited on) — this also validates the id before it is used as a filename.
        guard let event = UserNotificationQueue.event(withID: eventID), event.kind == .blockingPrompt else {
            reply(false, "No pending prompt with id '\(eventID)'.")
            return
        }
        if let target = event.targetUID, let caller = NSXPCConnection.current()?.effectiveUserIdentifier,
           caller != target {
            Logger.log("⛔️ XPC: notification response for \(event.id) from uid \(caller), expected \(target) — rejected.")
            reply(false, "Notification belongs to another user.")
            return
        }
        let recorded = UserNotificationQueue.writeResponse(
            PatcherNotificationResponse(eventID: event.id, action: parsed, date: Date())
        )
        Logger.log("🔔 XPC: notification response '\(parsed.rawValue)' for \(event.label ?? event.id)\(recorded ? "" : " — failed to record").")
        reply(recorded, recorded ? "recorded" : "Failed to record response.")
    }

    func respondToDialog(_ sessionID: String, response: String, value: String?,
                         reply: @escaping (Bool, String) -> Void) {
        guard let parsed = DialogResponse(rawValue: response) else {
            reply(false, "Unknown response '\(response)'.")
            return
        }
        // Only a prompt that is still running (and so still being waited on), shown to
        // the user sending the response. This also validates the id before it is used
        // as a filename.
        guard let session = DialogSessionStore.answerableSession(id: sessionID) else {
            reply(false, "No pending dialog with id '\(sessionID)'.")
            return
        }
        if let caller = NSXPCConnection.current()?.effectiveUserIdentifier, caller != session.consoleUID {
            Logger.log("⛔️ XPC: dialog response for \(session.id) from uid \(caller), expected \(session.consoleUID) — rejected.")
            reply(false, "Dialog belongs to another user.")
            return
        }
        // Before DeferralButtonDelaySeconds has passed, nothing that defers: Defer All,
        // closing the window, or Install with apps unchecked.
        if session.isDeferLocked() {
            let defers: Bool
            switch parsed {
            case .secondary, .dismissed: defers = true
            case .primary:               defers = !(value.flatMap(DialogChoice.decode)?.deferred.isEmpty ?? true)
            case .displayed, .toggled:   defers = false
            }
            if defers {
                Logger.log("⛔️ XPC: '\(parsed.rawValue)' for \(session.id) before deferring is allowed — rejected.")
                reply(false, "Deferring is not available yet in dialog \(session.id).")
                return
            }
        }
        // A value must be one the window offered: while choosing, the picks (Install) or a
        // menu value (Defer All); otherwise a menu value with the primary button, or a
        // checkbox state with the secondary button or a toggle.
        if let value {
            let menuValues = Set(session.menu?.options.map(\.value) ?? [])
            let checkbox   = session.checkbox == nil ? [] : DialogSession.Checkbox.values
            let valid: Bool
            switch parsed {
            case .primary where session.phase == .choosing:
                valid = DialogChoice.decode(value)?.isValid(for: session) ?? false
            case .secondary where session.phase == .choosing:
                valid = menuValues.contains(value)
            case .primary:               valid = menuValues.contains(value)
            case .secondary, .toggled:   valid = checkbox.contains(value)
            case .displayed, .dismissed: valid = false
            }
            guard valid else {
                reply(false, "Value is not valid for '\(parsed.rawValue)' in dialog \(session.id).")
                return
            }
        }
        if parsed == .toggled, value == nil {
            reply(false, "A toggle needs the checkbox state.")
            return
        }
        let recorded = DialogSessionStore.writeResponse(id: session.id, parsed, value: value)
        Logger.log("🪟 XPC: dialog response '\(parsed.rawValue)' for \(session.kind.rawValue) \(session.id)\(recorded ? "" : " — failed to record").")
        reply(recorded, recorded ? "recorded" : "Failed to record response.")
    }
}
