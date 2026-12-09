//
//  ApplyPresenter.swift
//  patcher
//
//  The user-facing side of patcher. Callers drive these protocols without knowing
//  how the UI is drawn: a window drawn by PatcherNotifier (NativeApplyWindow) or macOS
//  notifications (NotificationApplyPresenter). `Presenters` is the one place that
//  creates the windows.
//

import Foundation

/// The apply phase: progress for each item, blocking-process handling, completion.
protocol ApplyPresenter {
    /// The user this presenter shows prompts to, fixed when the run starts. nil when
    /// prompts aren't shown to anyone.
    var promptUID: uid_t? { get }
    /// Called once with every item about to be applied, before the first install.
    mutating func launchProgressDialog(items: [ApplyItem])
    func setProgressText(_ text: DialogText)
    func setInProgress(item: ApplyItem, current: Int, total: Int)
    /// Progress of the item now installing, such as installing at 45% (`detail.fraction`
    /// is nil when it can't be measured). Called often, already throttled.
    func setItemProgress(item: ApplyItem, detail: ProgressDetail)
    func setSuccess(item: ApplyItem, toVersion: String)
    func setFailed(item: ApplyItem)
    func setSkipped(item: ApplyItem, reason: SkipReason)
    /// Resolves a running blocking process for `item`; may block while waiting for the user.
    /// When `deferIfScreenLocks` is true, a prompt that is still waiting when the screen
    /// locks is withdrawn and the item skipped, rather than timing out and force-quitting
    /// an app nobody is there to save. (False once the hard deadline is reached.)
    func handleBlockingProcess(processName: String, item: ApplyItem,
                               action: BlockingProcessAction, countdownSeconds: Int,
                               deferIfScreenLocks: Bool) -> BlockingActionResponse
    func complete(applied: Int, skipped: Int, failed: Int)
    func waitForDialog(timeout: TimeInterval?)
    func dismiss()
}

/// The pre-install prompt that lets the user continue now or defer.
protocol DeferralPresenter {
    /// Blocks until the user answers, the countdown expires, or the prompt fails.
    /// Returns `.deadlineForced` when `hardDeadlineReached` is true, whatever the user did.
    /// `hardDeadline` is when deferrals end (nil: no hard deadline, or not known); the
    /// prompt shows it and warns as it nears.
    func showDeferralPrompt(
        items:                  [ApplyItem],
        daysPending:            Int,
        hardDeadlineReached:    Bool,
        hardDeadline:           Date?,
        allowedDeferralMinutes: [Int],
        prefs:                  Preferences
    ) -> DeferralPromptResult

    /// The rollback announcement (RollbackHold): the apps being rolled back, the admin's
    /// RollbackMessage, a countdown and a single button. Nothing can be deferred. Returns
    /// when the user clicks the button, closes the window, or the countdown ends; the
    /// rollback then proceeds either way.
    func showRollbackPrompt(items: [ApplyItem], prefs: Preferences)
}

/// A window-based presenter handles both the deferral prompt and the apply phase.
typealias ApplyWindowPresenter = ApplyPresenter & DeferralPresenter

/// The small "please wait" window for user-initiated scan / check / stage runs.
protocol ProgressWindowPresenter {
    func update(message: DialogText)
    func updateProgress(_ text: DialogText)
    func setProgress(_ current: Int, of total: Int, label: DialogText, icon: String?)
    /// Starts a long item (e.g. a download): shows its label and icon, and switches the
    /// bar to indeterminate.
    func beginItem(current: Int, of total: Int, label: DialogText, icon: String?)
    /// Progress within the long item started by `beginItem`, such as downloading at 45%
    /// of 98 MB (`detail.fraction` nil spins the bar).
    func setItemProgress(_ detail: ProgressDetail)
    /// Ends a long item: restores the determinate bar advanced to `current`.
    func completeItem(current: Int, of total: Int)
    /// Restores the icons shown when the window first opened.
    func resetIcons()
    func close()
}

enum Presenters {

    /// The window presenter for the apply phase, or nil when no window can be shown
    /// (UI disabled, no console user, or the UI is unavailable). nil means apply silently.
    ///
    /// The windows are drawn by PatcherNotifier, so it must be loaded for the console user.
    static func makeApplyWindow() -> (any ApplyWindowPresenter)? {
        guard Preferences().dialogsEnabled else { return nil }
        guard let uid = PatcherNotifierAgent.windowTargetUID() else {
            Logger.log("⚠️ Windows are enabled but PatcherNotifier isn't available — applying without windows.")
            return nil
        }
        return NativeApplyWindow(uid: uid)
    }

    /// Opens a progress window for a user-initiated run, or returns nil when none can be shown.
    static func makeProgressWindow(title: String, message: DialogText, total: Int = 0) -> (any ProgressWindowPresenter)? {
        guard let uid = PatcherNotifierAgent.windowTargetUID() else { return nil }
        return NativeProgressWindow(uid: uid, title: .verbatim(title), message: message, total: total)
    }
}
