//
//  patcherschedulerTests.swift
//  patcherschedulerTests
//
//  Tests for pure scheduling logic — no process launching, no disk I/O.
//

import Testing
import Foundation

// MARK: - Test environment sanity check

struct EnvironmentSanityTests {

    @Test func requiredEnvironmentVariablesAreSet() {
        let env = ProcessInfo.processInfo.environment
        let dataDir = env["PATCHER_DATA_DIR"]
        let logDir  = env["PATCHER_LOG_DIR"]

        // Print the full environment so it appears in the test log on failure
        let relevant = env.filter { $0.key.hasPrefix("PATCHER") }
        print("PATCHER_* environment variables visible to this test process:")
        if relevant.isEmpty {
            print("  (none found)")
        } else {
            relevant.sorted(by: { $0.key < $1.key }).forEach { print("  \($0.key) = \($0.value)") }
        }

        #expect(dataDir != nil, "PATCHER_DATA_DIR is not set — add it to the test scheme environment variables")
        #expect(logDir  != nil, "PATCHER_LOG_DIR is not set — add it to the test scheme environment variables")
    }
}


// MARK: - DeferralState

struct DeferralStateTests {

    @Test func notActiveWhenFresh() {
        #expect(!DeferralState().isActive())
    }

    @Test func activeWhenExpiryInFuture() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 60, now: now)
        #expect(state.isActive(now: now.addingTimeInterval(30 * 60)))
    }

    @Test func notActiveAtExactExpiry() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 60, now: now)
        let expiry = now.addingTimeInterval(60 * 60)
        // isActive uses `now < expiry`, so at the exact expiry second it is no longer active
        #expect(!state.isActive(now: expiry))
    }

    @Test func notActiveAfterExpiry() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 60, now: now)
        #expect(!state.isActive(now: now.addingTimeInterval(90 * 60)))
    }

    @Test func remainingMinutesCorrect() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 120, now: now)
        #expect(state.remainingMinutes(now: now.addingTimeInterval(30 * 60)) == 90)
    }

    @Test func remainingMinutesZeroWhenExpired() {
        var state = DeferralState()
        state.recordDeferral(minutes: 30, now: Date.distantPast)
        #expect(state.remainingMinutes() == 0)
    }

    @Test func remainingMinutesZeroWhenFresh() {
        #expect(DeferralState().remainingMinutes() == 0)
    }

    @Test func remainingMinutesAtLeastOneWhenSecondsLeft() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 1, now: now)
        // 30 seconds in — function clamps to min 1
        #expect(state.remainingMinutes(now: now.addingTimeInterval(30)) == 1)
    }

    @Test func recordDeferralIncrementsCount() {
        var state = DeferralState()
        state.recordDeferral(minutes: 60)
        #expect(state.count == 1)
        state.recordDeferral(minutes: 60)
        #expect(state.count == 2)
    }

    @Test func recordDeferralSetsExpiry() {
        var state = DeferralState()
        let now = Date()
        state.recordDeferral(minutes: 90, now: now)
        let expected = now.addingTimeInterval(90 * 60)
        #expect(abs(state.expiryDate!.timeIntervalSince(expected)) < 1.0)
    }

    @Test func resetClearsExpiryAndCount() {
        var state = DeferralState()
        state.recordDeferral(minutes: 120)
        state.recordDeferral(minutes: 60)
        state.reset()
        #expect(state.expiryDate == nil)
        #expect(state.count == 0)
    }

    @Test func resetOnFreshStateIsIdempotent() {
        var state = DeferralState()
        state.reset()
        #expect(state.expiryDate == nil)
        #expect(state.count == 0)
    }

    @Test func countNotResetBySecondDeferral() {
        // count should keep accumulating — only reset() zeroes it
        var state = DeferralState()
        state.recordDeferral(minutes: 30)
        state.recordDeferral(minutes: 30)
        state.recordDeferral(minutes: 30)
        #expect(state.count == 3)
    }

    @Test func splitCountersTrackKindSeparately() {
        var state = DeferralState()
        state.recordDeferral(minutes: 30, kind: .user)
        state.recordDeferral(minutes: 30, kind: .timedOut)
        state.recordDeferral(minutes: 30, kind: .user)
        state.recordBlockingProcessSkip()
        #expect(state.count == 4)
        #expect(state.userDeferralCount == 2)
        #expect(state.timedOutDeferralCount == 1)
        #expect(state.blockingProcessDeferralCount == 1)
    }

    @Test func blockingProcessSkipDoesNotSetExpiry() {
        var state = DeferralState()
        state.recordBlockingProcessSkip()
        #expect(state.expiryDate == nil)
        #expect(!state.isActive())
        #expect(state.count == 1)
        #expect(state.blockingProcessDeferralCount == 1)
    }

    @Test func resetClearsSplitCounters() {
        var state = DeferralState()
        state.recordDeferral(minutes: 30, kind: .user)
        state.recordDeferral(minutes: 30, kind: .timedOut)
        state.recordBlockingProcessSkip()
        state.reset()
        #expect(state.userDeferralCount == 0)
        #expect(state.timedOutDeferralCount == 0)
        #expect(state.blockingProcessDeferralCount == 0)
    }

    @Test func decodesLegacyStateWithoutSplitCounters() throws {
        let json = #"{"count":2}"#.data(using: .utf8)!
        let state = try JSONDecoder().decode(DeferralState.self, from: json)
        #expect(state.count == 2)
        #expect(state.userDeferralCount == 0)
        #expect(state.timedOutDeferralCount == 0)
        #expect(state.blockingProcessDeferralCount == 0)
    }

    @Test func splitCountersRoundTripThroughJSON() throws {
        var state = DeferralState()
        state.recordDeferral(minutes: 60, kind: .user)
        state.recordDeferral(minutes: 60, kind: .timedOut)
        state.recordBlockingProcessSkip()
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DeferralState.self, from: try encoder.encode(state))
        #expect(decoded.count == 3)
        #expect(decoded.userDeferralCount == 1)
        #expect(decoded.timedOutDeferralCount == 1)
        #expect(decoded.blockingProcessDeferralCount == 1)
    }
}


// MARK: - formatDeferralDuration

struct FormatDeferralDurationTests {

    @Test func zeroMinutes() {
        #expect(formatDeferralDuration(0) == "0 minutes")
    }

    @Test func oneMinute() {
        #expect(formatDeferralDuration(1) == "1 minute")
    }

    @Test func thirtyMinutes() {
        #expect(formatDeferralDuration(30) == "30 minutes")
    }

    @Test func fiftyNineMinutes() {
        #expect(formatDeferralDuration(59) == "59 minutes")
    }

    @Test func exactlyOneHour() {
        #expect(formatDeferralDuration(60) == "1 hour")
    }

    @Test func exactlyTwoHours() {
        #expect(formatDeferralDuration(120) == "2 hours")
    }

    @Test func oneHourThirtyMinutes() {
        #expect(formatDeferralDuration(90) == "1 hour 30 minutes")
    }

    @Test func twoHoursOneMinute() {
        #expect(formatDeferralDuration(121) == "2 hours 1 minute")
    }

    @Test func twentyFourHours() {
        #expect(formatDeferralDuration(1440) == "24 hours")
    }

    @Test func negativeMinutes() {
        // Negative input: guard minutes > 0 catches this — same as 0
        #expect(formatDeferralDuration(-1) == "0 minutes")
    }
}


// MARK: - PatcherScheduler: deadline-based apply schedule

struct DeadlineApplyScheduleTests {

    // Preferences() falls back to all defaults when no plist is present — safe in tests.
    let scheduler = PatcherScheduler(prefs: Preferences())

    @Test func returnsNilWhenNoPendingDate() {
        let state = SchedulerState()
        #expect(scheduler.resolveDeadlineApplySchedule(state: state, now: Date()) == nil)
    }

    @Test func returnsDueWhenNeverApplied() {
        var state = SchedulerState()
        state.firstPendingDate = Date().addingTimeInterval(-48 * 3600)
        let result = scheduler.resolveDeadlineApplySchedule(state: state, now: Date())
        #expect(result != nil)
        #expect(result?.hardDeadlineReached == false)
    }

    @Test func returnsNilWhenIntervalNotElapsed() {
        let now = Date()
        var state = SchedulerState()
        state.firstPendingDate = now.addingTimeInterval(-48 * 3600)
        state.lastApplyDate    = now.addingTimeInterval(-1 * 3600)   // 1 h ago; default interval 24 h
        #expect(scheduler.resolveDeadlineApplySchedule(state: state, now: now) == nil)
    }

    @Test func returnsDueWhenIntervalElapsed() {
        let now = Date()
        var state = SchedulerState()
        state.firstPendingDate = now.addingTimeInterval(-48 * 3600)
        state.lastApplyDate    = now.addingTimeInterval(-25 * 3600)  // 25 h ago; interval 24 h
        #expect(scheduler.resolveDeadlineApplySchedule(state: state, now: now) != nil)
    }

    @Test func hardDeadlineSetWhenExceeded() {
        let now = Date()
        var state = SchedulerState()
        // Default deadlineDaysHard = 14; use 15 days
        state.firstPendingDate = now.addingTimeInterval(-15 * 24 * 3600)
        state.lastApplyDate    = now.addingTimeInterval(-25 * 3600)
        #expect(scheduler.resolveDeadlineApplySchedule(state: state, now: now)?.hardDeadlineReached == true)
    }

    @Test func hardDeadlineNotSetBeforeLimit() {
        let now = Date()
        var state = SchedulerState()
        state.firstPendingDate = now.addingTimeInterval(-5 * 24 * 3600)
        state.lastApplyDate    = now.addingTimeInterval(-25 * 3600)
        #expect(scheduler.resolveDeadlineApplySchedule(state: state, now: now)?.hardDeadlineReached == false)
    }
}


// MARK: - PatcherScheduler: monthly apply schedule
//
// Default prefs: second Tuesday (weekday=3, weekOfMonth=2), no time window.
// April 2026 patch day: April 14 (second Tuesday).

struct MonthlyApplyScheduleTests {

    let scheduler = PatcherScheduler(prefs: Preferences())

    // Convenience: build a Date in April 2026 at a given day/hour
    private func april2026(_ day: Int, hour: Int = 12) -> Date {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 4; comps.day = day
        comps.hour = hour; comps.minute = 0; comps.second = 0
        return Calendar.current.date(from: comps)!
    }

    @Test func returnsNilBeforePatchDay() {
        // April 13 is before the second Tuesday (April 14) — no apply yet
        var state = SchedulerState()
        state.firstPendingDate = april2026(10)
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(13)) == nil)
    }

    @Test func returnsNonNilDayAfterPatchDay() {
        // April 15 is after the patch day and no prior apply — still due
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(15)) != nil)
    }

    @Test func returnsNonNilOnPatchDay() {
        // April 14 is the second Tuesday — patch day
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(14)) != nil)
    }

    @Test func returnsNilIfAlreadyAppliedToday() {
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        state.lastApplyDate    = april2026(14, hour: 10)  // ran at 10 am same day
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(14, hour: 14)) == nil)
    }

    @Test func returnsNonNilIfAppliedYesterday() {
        // lastApplyDate is April 13 — different day, so today's run is allowed
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        state.lastApplyDate    = april2026(13)
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(14)) != nil)
    }

    @Test func hardDeadlineSetWhenExceeded() {
        // Monthly mode counts from the patch day (April 14).
        // April 29 is 15 days after the patch day — exceeds default deadlineDaysHard = 14.
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        state.lastApplyDate    = april2026(14)  // applied on patch day; interval long since elapsed
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(29))?.hardDeadlineReached == true)
    }

    @Test func hardDeadlineNotSetBeforeLimit() {
        // April 14 is the patch day itself — 0 days since patch day, well under limit
        var state = SchedulerState()
        state.firstPendingDate = april2026(9)
        #expect(scheduler.resolveMonthlyApplySchedule(state: state, now: april2026(14))?.hardDeadlineReached == false)
    }
}


// MARK: - PatcherScheduler: isHardDeadlineReached
// Uses empty testPrefs so all values come from defaults (monthly mode off, deadlineDaysHard = 14).
// Avoids loading the real plist which may have MonthlyPatchingCadenceEnabled = true, which would
// cause daysPendingForDeadline to measure from the patch day rather than firstPendingDate.

struct HardDeadlineTests {

    let scheduler = PatcherScheduler(prefs: Preferences(testPrefs: [:]))

    @Test func falseWhenNoPendingDate() {
        #expect(!scheduler.isHardDeadlineReached(state: SchedulerState(), now: Date()))
    }

    @Test func falseWhenUnderLimit() {
        var state = SchedulerState()
        state.firstPendingDate = Date().addingTimeInterval(-5 * 24 * 3600)
        #expect(!scheduler.isHardDeadlineReached(state: state, now: Date()))
    }

    @Test func trueWhenExceeded() {
        var state = SchedulerState()
        state.firstPendingDate = Date().addingTimeInterval(-15 * 24 * 3600)
        #expect(scheduler.isHardDeadlineReached(state: state, now: Date()))
    }

    @Test func trueAtExactDeadlineDay() {
        let now = Date()
        var state = SchedulerState()
        // Exactly 14 days (default deadlineDaysHard) — should be at or past deadline
        state.firstPendingDate = now.addingTimeInterval(-14 * 24 * 3600)
        #expect(scheduler.isHardDeadlineReached(state: state, now: now))
    }
}


// MARK: - PatcherScheduler: shouldRun checks

struct ShouldRunTests {

    let scheduler = PatcherScheduler(prefs: Preferences())

    // MARK: Scan

    @Test func shouldScanWhenNeverRun() {
        #expect(scheduler.shouldRunScan(state: SchedulerState(), now: Date()))
    }

    @Test func shouldNotScanWhenRecentlyRun() {
        var state = SchedulerState()
        state.lastScanDate = Date().addingTimeInterval(-1 * 24 * 3600)   // 1 day; default interval 30 days
        // Set installomatorVersionAtLastScan to match what loadInstallomatorVersion() returns
        // in the test environment (empty string when PATCHER_DATA_DIR redirects to a temp dir
        // that has no Installomator version file). This prevents the scanOnLabelUpdate path
        // from firing and triggering an unexpected scan.
        state.installomatorVersionAtLastScan = ""
        #expect(!scheduler.shouldRunScan(state: state, now: Date()))
    }

    @Test func shouldScanWhenIntervalElapsed() {
        var state = SchedulerState()
        state.lastScanDate = Date().addingTimeInterval(-31 * 24 * 3600)  // 31 days; interval 30
        #expect(scheduler.shouldRunScan(state: state, now: Date()))
    }

    @Test func neverRunAndElapsedScansAreFull() {
        #expect(scheduler.scanKind(state: SchedulerState(), now: Date()) == .full)
        var state = SchedulerState()
        state.lastScanDate = Date().addingTimeInterval(-31 * 24 * 3600)
        #expect(scheduler.scanKind(state: state, now: Date()) == .full)
    }

    // MARK: Check

    @Test func shouldCheckWhenNeverRun() {
        #expect(scheduler.shouldRunCheck(state: SchedulerState(), now: Date()))
    }

    @Test func shouldNotCheckWhenRecentlyRun() {
        var state = SchedulerState()
        state.lastCheckDate = Date().addingTimeInterval(-1 * 3600)   // 1 h; default interval 24 h
        #expect(!scheduler.shouldRunCheck(state: state, now: Date()))
    }

    @Test func shouldCheckWhenIntervalElapsed() {
        var state = SchedulerState()
        state.lastCheckDate = Date().addingTimeInterval(-25 * 3600)  // 25 h; interval 24 h
        #expect(scheduler.shouldRunCheck(state: state, now: Date()))
    }

    // MARK: Stage

    @Test func shouldStageWhenNeverRun() {
        #expect(scheduler.shouldRunStage(state: SchedulerState(), now: Date()))
    }

    @Test func shouldNotStageWhenRecentlyRun() {
        var state = SchedulerState()
        state.lastStageDate = Date().addingTimeInterval(-1 * 3600)   // 1 h; default interval 24 h
        #expect(!scheduler.shouldRunStage(state: state, now: Date()))
    }

    @Test func shouldStageWhenIntervalElapsed() {
        var state = SchedulerState()
        state.lastStageDate = Date().addingTimeInterval(-25 * 3600)  // 25 h; interval 24 h
        #expect(scheduler.shouldRunStage(state: state, now: Date()))
    }
}


// MARK: - nextApplyDate

struct NextApplyDateTests {

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
    }

    private func next(_ prefs: [String: Any] = [:], last: Date?, expiry: Date? = nil,
                      labels: [String: Date] = [:], staged: Set<String> = ["a", "b"],
                      pending: Date? = nil, now: Date) -> Date? {
        var all: [String: Any] = ["ApplyIntervalHours": 4, "MonthlyPatchingCadenceEnabled": false, "DeadlineDaysHard": 0]
        all.merge(prefs) { $1 }
        return PatchSchedule(prefs: Preferences(testPrefs: all)).nextApplyDate(
            firstPendingDate: pending ?? date(1, 8), lastApplyDate: last, deferralExpiry: expiry,
            labelExpiries: labels, stagedLabels: staged, now: now)
    }

    @Test func blockingSkipWithoutExpiryUsesApplyInterval() {
        #expect(next(last: date(14, 9), now: date(14, 10)) == date(14, 13))
        // An expiry consumed by the last apply changes nothing.
        #expect(next(last: date(14, 9), expiry: date(14, 8), now: date(14, 10)) == date(14, 13))
    }

    @Test func activeDeferralWinsOverInterval() {
        #expect(next(last: date(14, 9), expiry: date(14, 11), now: date(14, 10)) == date(14, 11))
        #expect(next(last: date(14, 9), expiry: date(14, 20), now: date(14, 10)) == date(14, 20))
    }

    @Test func appDeferrals() {
        #expect(next(last: date(14, 9), labels: ["a": date(14, 11)], now: date(14, 10)) == date(14, 11))
        #expect(next(last: date(14, 9), labels: ["a": date(14, 18)], now: date(14, 10)) == date(14, 13))
        // Every pending app deferred: wait for the first to end.
        #expect(next(last: date(14, 9), labels: ["a": date(14, 18), "b": date(14, 20)], now: date(14, 10)) == date(14, 18))
    }

    @Test func neverAppliedIsDueSincePending() {
        #expect(next(last: nil, pending: date(14, 9), now: date(14, 10)) == date(14, 9))
    }

    // The second Tuesday of September 2026 is the 8th.
    private let monthly: [String: Any] = [
        "MonthlyPatchingCadenceEnabled": true, "PatchingWeekday": 3, "PatchingWeekOfMonth": 2,
        "PatchingStartTime": "09:00", "PatchingEndTime": "17:00",
    ]

    @Test func monthlyCadence() {
        #expect(next(monthly, last: nil, now: date(7, 10)) == nil)                          // before patch day
        #expect(next(monthly, last: date(1, 9), now: date(8, 7)) == date(8, 9))             // window not open yet
        #expect(next(monthly, last: date(8, 10), now: date(8, 11)) == date(9, 0))           // already ran today
        #expect(next(monthly, last: date(8, 10), expiry: date(8, 12), now: date(8, 11)) == date(8, 12))
        #expect(next(monthly, last: date(8, 16), expiry: date(8, 18), now: date(8, 17)) == date(9, 0)) // ends after window
        #expect(next(monthly, last: date(9, 9), now: date(9, 10)) == date(9, 13))           // after patch day
    }
}


// MARK: - isWithinPatchingWindow

struct PatchingWindowTests {

    // Builds a scheduler with specific start/end time strings (HH:MM 24-hour format).
    private func scheduler(start: String, end: String) -> PatcherScheduler {
        PatcherScheduler(prefs: Preferences(testPrefs: [
            "PatchingStartTime": start,
            "PatchingEndTime":   end,
        ]))
    }

    // Builds a Date for today at a specific hour and minute.
    private func today(hour: Int, minute: Int) -> Date {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour; comps.minute = minute; comps.second = 0
        return Calendar.current.date(from: comps)!
    }

    @Test func alwaysTrueWhenNoWindowConfigured() {
        // Both keys absent → defaults to "" → guard fires → always true
        let s = PatcherScheduler(prefs: Preferences(testPrefs: [:]))
        #expect(s.isWithinPatchingWindow(now: today(hour: 3, minute: 0)))
        #expect(s.isWithinPatchingWindow(now: today(hour: 23, minute: 59)))
    }

    @Test func alwaysTrueWhenOnlyStartConfigured() {
        // Only start set — end is empty → guard fires → always true
        let s = PatcherScheduler(prefs: Preferences(testPrefs: ["PatchingStartTime": "09:00"]))
        #expect(s.isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
    }

    @Test func alwaysTrueWhenOnlyEndConfigured() {
        let s = PatcherScheduler(prefs: Preferences(testPrefs: ["PatchingEndTime": "17:00"]))
        #expect(s.isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
    }

    @Test func trueWhenInsideWindow() {
        #expect(scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
    }

    @Test func trueAtWindowStartBoundary() {
        #expect(scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 9, minute: 0)))
    }

    @Test func trueAtWindowEndBoundary() {
        #expect(scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 17, minute: 0)))
    }

    @Test func falseOneMinuteBeforeStart() {
        #expect(!scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 8, minute: 59)))
    }

    @Test func falseOneMinuteAfterEnd() {
        #expect(!scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 17, minute: 1)))
    }

    @Test func falseMidnightOutsideWindow() {
        #expect(!scheduler(start: "09:00", end: "17:00").isWithinPatchingWindow(now: today(hour: 0, minute: 0)))
    }

    @Test func trueForMalformedStartTime() {
        // Malformed → toMin returns nil → guard fires → safe fallback true
        #expect(scheduler(start: "9am", end: "17:00").isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
    }

    @Test func trueForMalformedEndTime() {
        #expect(scheduler(start: "09:00", end: "5pm").isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
    }

    @Test func narrowWindowOneMinute() {
        // Window is exactly 12:00–12:00 (single minute)
        #expect(scheduler(start: "12:00", end: "12:00").isWithinPatchingWindow(now: today(hour: 12, minute: 0)))
        #expect(!scheduler(start: "12:00", end: "12:00").isWithinPatchingWindow(now: today(hour: 12, minute: 1)))
    }
}


// MARK: - monthlyTargetDate
//
// Calendar weekday numbers: 1=Sun 2=Mon 3=Tue 4=Wed 5=Thu 6=Fri 7=Sat
//
// Verified dates:
//   April 2026:  April 1 = Wed → 2nd Tue = April 14
//   May   2026:  May   1 = Fri → 1st Mon = May 4
//   June  2026:  June  1 = Mon → 3rd Wed = June 17

struct MonthlyTargetDateTests {

    private func scheduler(weekday: Int, weekOfMonth: Int) -> PatcherScheduler {
        PatcherScheduler(prefs: Preferences(testPrefs: [
            "PatchingWeekday":    weekday,
            "PatchingWeekOfMonth": weekOfMonth,
        ]))
    }

    private func date(year: Int, month: Int, day: Int) -> Date {
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = 12; comps.minute = 0; comps.second = 0
        return Calendar.current.date(from: comps)!
    }

    @Test func secondTuesdayApril2026() {
        let target = scheduler(weekday: 3, weekOfMonth: 2).monthlyTargetDate(for: date(year: 2026, month: 4, day: 1))
        #expect(target != nil)
        #expect(Calendar.current.isDate(target!, inSameDayAs: date(year: 2026, month: 4, day: 14)))
    }

    @Test func firstMondayMay2026() {
        let target = scheduler(weekday: 2, weekOfMonth: 1).monthlyTargetDate(for: date(year: 2026, month: 5, day: 1))
        #expect(target != nil)
        #expect(Calendar.current.isDate(target!, inSameDayAs: date(year: 2026, month: 5, day: 4)))
    }

    @Test func thirdWednesdayJune2026() {
        let target = scheduler(weekday: 4, weekOfMonth: 3).monthlyTargetDate(for: date(year: 2026, month: 6, day: 1))
        #expect(target != nil)
        #expect(Calendar.current.isDate(target!, inSameDayAs: date(year: 2026, month: 6, day: 17)))
    }

    @Test func targetIsAlwaysInSameMonthAndYearAsInput() {
        let s = scheduler(weekday: 3, weekOfMonth: 2)
        for month in 1...12 {
            let input  = date(year: 2026, month: month, day: 15)
            guard let target = s.monthlyTargetDate(for: input) else { continue }
            let cal = Calendar.current
            #expect(cal.component(.year,  from: target) == 2026)
            #expect(cal.component(.month, from: target) == month)
        }
    }

    @Test func targetWeekdayMatchesConfig() {
        // Whatever weekday we configure, the result should land on that weekday
        let cal = Calendar.current
        for weekday in 1...7 {
            let s = scheduler(weekday: weekday, weekOfMonth: 2)
            guard let target = s.monthlyTargetDate(for: date(year: 2026, month: 6, day: 1)) else { continue }
            #expect(cal.component(.weekday, from: target) == weekday)
        }
    }

    @Test func targetOrdinalMatchesConfig() {
        // The result should be in the Nth occurrence of that weekday
        let cal = Calendar.current
        for week in 1...4 {
            let s = scheduler(weekday: 3, weekOfMonth: week)  // Nth Tuesday
            guard let target = s.monthlyTargetDate(for: date(year: 2026, month: 4, day: 1)) else { continue }
            #expect(cal.component(.weekdayOrdinal, from: target) == week)
        }
    }
}


// MARK: - SchedulerState Codable round-trip

struct SchedulerStateCodableTests {

    @Test func roundTripPreservesAllDates() throws {
        let now = Date()
        var state = SchedulerState()
        state.firstLaunchDate            = now.addingTimeInterval(-30 * 24 * 3600)
        state.initialScanDelaySeconds    = 3600
        state.initialScanDelayEndedByUserDate = now.addingTimeInterval(-29 * 24 * 3600)
        state.lastScanDate               = now.addingTimeInterval(-2 * 24 * 3600)
        state.lastCheckDate              = now.addingTimeInterval(-12 * 3600)
        state.lastStageDate              = now.addingTimeInterval(-6 * 3600)
        state.lastApplyDate              = now.addingTimeInterval(-1 * 3600)
        state.firstPendingDate           = now.addingTimeInterval(-5 * 24 * 3600)
        state.installomatorVersionAtLastScan = "2024-12-01"
        state.deferralCount              = 3

        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SchedulerState.self, from: try encoder.encode(state))

        #expect(decoded.initialScanDelaySeconds    == 3600)
        #expect(decoded.installomatorVersionAtLastScan == "2024-12-01")
        #expect(decoded.deferralCount              == 3)

        // Dates survive ISO8601 round-trip within 1-second tolerance
        let pairs: [(Date?, Date?)] = [
            (decoded.firstLaunchDate,  state.firstLaunchDate),
            (decoded.initialScanDelayEndedByUserDate, state.initialScanDelayEndedByUserDate),
            (decoded.lastScanDate,     state.lastScanDate),
            (decoded.lastCheckDate,    state.lastCheckDate),
            (decoded.lastStageDate,    state.lastStageDate),
            (decoded.lastApplyDate,    state.lastApplyDate),
            (decoded.firstPendingDate, state.firstPendingDate),
        ]
        for (a, b) in pairs {
            #expect(abs(a!.timeIntervalSince(b!)) < 1.0)
        }
    }

    @Test func roundTripWithNilDates() throws {
        let state   = SchedulerState()   // all dates nil
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SchedulerState.self, from: try encoder.encode(state))

        #expect(decoded.firstLaunchDate   == nil)
        #expect(decoded.lastScanDate      == nil)
        #expect(decoded.firstPendingDate  == nil)
        #expect(decoded.deferralCount     == 0)
    }

    @Test func decodesStateWrittenBeforeEndedByUserField() throws {
        // State files from earlier releases lack initialScanDelayEndedByUserDate.
        let legacy = #"{"firstLaunchDate":"2026-09-01T12:00:00Z","initialScanDelaySeconds":3600,"deferralCount":0}"#
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SchedulerState.self, from: Data(legacy.utf8))

        #expect(decoded.initialScanDelaySeconds == 3600)
        #expect(decoded.initialScanDelayEndedByUserDate == nil)
    }
}


// MARK: - Deferral minimum

struct DeferralFloorTests {

    // Aggressive patch-day capping is off so results don't depend on today's date.
    private func menu(_ value: String?) -> [Int] {
        var prefs: [String: Any] = ["AggressivePatchDayDeferral": false]
        if let value { prefs["DeferralTimerMenu"] = value }
        return PatchSchedule(prefs: Preferences(testPrefs: prefs)).allowedDeferralMinutes(daysPending: 0)
    }

    @Test func defaultMenuHasNothingBelowMinimum() {
        #expect(menu(nil) == [30, 60, 120, 240, 480, 1440])
    }

    @Test func discardsConfiguredValuesBelowMinimum() {
        #expect(menu("5,15,30,90,480") == [30, 90, 480])
    }

    @Test func fallsBackToDefaultMenuWhenAllValuesTooShort() {
        #expect(menu("1,5,15") == [30, 60, 120, 240, 480, 1440])
    }

    @Test func emptyMenuUsesDefault() {
        #expect(menu("") == [30, 60, 120, 240, 480, 1440])
    }

    @Test func defaultTimerRaisedToMinimum() {
        #expect(Preferences(testPrefs: ["DeferralTimerDefault": 5]).deferralTimerDefault == 30)
        #expect(Preferences(testPrefs: ["DeferralTimerDefault": 240]).deferralTimerDefault == 240)
    }
}


// MARK: - Battery power gating

struct PowerStatusTests {

    private let all = Set(GatedPhase.allCases)

    private func status(_ source: PowerStatus.Source, _ pct: Int?) -> PowerStatus {
        PowerStatus(hasInternalBattery: true, source: source, batteryPercent: pct)
    }

    @Test func acPowerNeverBlocks() {
        let s = status(.ac, 5)
        for phase in GatedPhase.allCases {
            #expect(s.blockReason(for: phase, allowedOnBattery: [], minimumPercent: 100) == nil)
        }
    }

    @Test func batteryBlocksPhaseNotAllowed() {
        let s = status(.battery, 90)
        #expect(s.blockReason(for: .apply, allowedOnBattery: [.scan, .check], minimumPercent: 0) != nil)
        #expect(s.blockReason(for: .check, allowedOnBattery: [.scan, .check], minimumPercent: 0) == nil)
    }

    @Test func batteryBelowMinimumBlocksAllowedPhase() {
        #expect(status(.battery, 19).blockReason(for: .scan, allowedOnBattery: all, minimumPercent: 20) != nil)
        #expect(status(.battery, 20).blockReason(for: .scan, allowedOnBattery: all, minimumPercent: 20) == nil)
    }

    @Test func zeroMinimumDisablesFloor() {
        #expect(status(.battery, 1).blockReason(for: .apply, allowedOnBattery: all, minimumPercent: 0) == nil)
    }

    @Test func unknownChargeDoesNotBlock() {
        #expect(status(.battery, nil).blockReason(for: .apply, allowedOnBattery: all, minimumPercent: 50) == nil)
    }

    @Test func upsCountsAsBattery() {
        let s = PowerStatus(hasInternalBattery: false, source: .ups, batteryPercent: 80)
        #expect(s.isOnBattery)
        #expect(s.blockReason(for: .apply, allowedOnBattery: [.scan], minimumPercent: 0) != nil)
    }

    @Test func parsesLaptopOnBattery() {
        let s = PowerStatus.from(descriptions: [
            ["Type": "InternalBattery", "Is Present": true, "Current Capacity": 42, "Max Capacity": 100]
        ], providingType: "Battery Power")
        #expect(s == PowerStatus(hasInternalBattery: true, source: .battery, batteryPercent: 42))
        #expect(s.formFactor == "laptop")
    }

    @Test func parsesIntelCapacityInMilliampHours() {
        let s = PowerStatus.from(descriptions: [
            ["Type": "InternalBattery", "Current Capacity": 2500, "Max Capacity": 5000]
        ], providingType: "AC Power")
        #expect(s.source == .ac)
        #expect(s.batteryPercent == 50)
    }

    @Test func parsesDesktop() {
        let s = PowerStatus.from(descriptions: [], providingType: "AC Power")
        #expect(s == PowerStatus(hasInternalBattery: false, source: .ac, batteryPercent: nil))
        #expect(s.formFactor == "desktop")
    }

    @Test func parsesDesktopOnUPS() {
        let s = PowerStatus.from(descriptions: [
            ["Type": "UPS", "Is Present": true, "Current Capacity": 70, "Max Capacity": 100]
        ], providingType: "UPS Power")
        #expect(s == PowerStatus(hasInternalBattery: false, source: .ups, batteryPercent: 70))
    }

    @Test func absentBatteryIsIgnored() {
        let s = PowerStatus.from(descriptions: [
            ["Type": "InternalBattery", "Is Present": false, "Current Capacity": 0, "Max Capacity": 100]
        ], providingType: "AC Power")
        #expect(!s.hasInternalBattery)
    }
}

struct BatteryPreferenceTests {

    @Test func defaultsAllowAllPhasesWithTwentyPercentFloor() {
        let p = Preferences(testPrefs: [:])
        #expect(p.batteryAllowedPhases == Set(GatedPhase.allCases))
        #expect(p.batteryMinimumPercent == 20)
    }

    @Test func parsesTokensCaseInsensitivelyWithCommasAndUnknowns() {
        let p = Preferences(testPrefs: ["BatteryAllowedPhases": "Scan, CHECK bogus"])
        #expect(p.batteryAllowedPhases == [.scan, .check])
    }

    @Test func emptyStringAllowsNothing() {
        #expect(Preferences(testPrefs: ["BatteryAllowedPhases": ""]).batteryAllowedPhases.isEmpty)
    }

    @Test func allTokenAllowsEverything() {
        let p = Preferences(testPrefs: ["BatteryAllowedPhases": "all"])
        #expect(p.batteryAllowedPhases == Set(GatedPhase.allCases))
    }

    @Test func minimumPercentIsClamped() {
        #expect(Preferences(testPrefs: ["BatteryMinimumPercent": 150]).batteryMinimumPercent == 100)
        #expect(Preferences(testPrefs: ["BatteryMinimumPercent": -5]).batteryMinimumPercent == 0)
    }
}

struct DiskSpaceTests {

    private func gb(_ n: Double) -> DiskSpace { DiskSpace(availableBytes: Int64(n * 1_000_000_000)) }

    @Test func belowFloorIsStrictAndZeroDisables() {
        #expect(gb(14.9).isBelow(floorGB: 15))
        #expect(!gb(15).isBelow(floorGB: 15))
        #expect(!gb(0.1).isBelow(floorGB: 0))
    }

    @Test func onlyStageAndApplyAreGatedEachByItsOwnFloor() {
        let disk = gb(10)
        #expect(disk.blocks(.stage, stageFloorGB: 15, applyFloorGB: 5))
        #expect(!disk.blocks(.apply, stageFloorGB: 15, applyFloorGB: 5))
        #expect(disk.blocks(.apply, stageFloorGB: 15, applyFloorGB: 12))
        #expect(!disk.blocks(.scan, stageFloorGB: 15, applyFloorGB: 12))
        #expect(!disk.blocks(.check, stageFloorGB: 15, applyFloorGB: 12))
    }

    @Test func blockReasonNamesThePreference() {
        let reason = gb(10).blockReason(for: .stage, stageFloorGB: 15, applyFloorGB: 5)
        #expect(reason?.contains("DiskMinimumFreeGBStage (15 GB)") == true)
        #expect(gb(10).blockReason(for: .apply, stageFloorGB: 15, applyFloorGB: 5) == nil)
    }

    @Test func failuresUnderTwoGigabytesAreExplainedEvenWithTheFloorOff() {
        #expect(gb(1.5).explainsFailure(floorGB: 0))
        #expect(!gb(3).explainsFailure(floorGB: 0))
        #expect(gb(3).explainsFailure(floorGB: 5))
    }

    @Test func importantUsageFigureIsPreferredWithPlainFallback() {
        #expect(DiskSpace.from(importantUsage: 40, available: 3) == DiskSpace(availableBytes: 40))
        #expect(DiskSpace.from(importantUsage: 0, available: 3) == DiskSpace(availableBytes: 3))
        #expect(DiskSpace.from(importantUsage: nil, available: 3) == DiskSpace(availableBytes: 3))
        #expect(DiskSpace.from(importantUsage: nil, available: nil) == nil)
    }

    @Test func currentReadsFromAMissingFolderViaItsParent() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-such-\(UUID().uuidString)/deeper")
        #expect(DiskSpace.current(at: missing) != nil)
    }
}

@Suite(.serialized) struct DiskPerItemTests {

    private let gb: Int64 = 1_000_000_000
    private func item(_ needGB: Int64) -> DiskHeldItems.Item { DiskHeldItems.Item(needBytes: needGB * gb, date: Date()) }

    @Test func diskImagesNeedTheDownloadOthersThreeTimes() {
        #expect(DiskSpace.stageNeed(downloadBytes: gb, type: "dmg") == gb)
        for type in ["zip", "tbz", "pkg", "pkgInDmg", "pkgInZip", "pkgInDmgInZip", "appInDmgInZip"] {
            #expect(DiskSpace.stageNeed(downloadBytes: gb, type: type) == 3 * gb)
        }
        #expect(DiskSpace.applyNeed(stagedBytes: gb) == 2 * gb)
    }

    @Test func stageReserveIsTheApplyFloorButNeverUnderTwoGigabytes() {
        #expect(DiskSpace.stageReserveBytes(applyFloorGB: 5) == 5 * gb)
        #expect(DiskSpace.stageReserveBytes(applyFloorGB: 0) == 2 * gb)
    }

    @Test func fitsLeavesTheReserve() {
        let disk = DiskSpace(availableBytes: 15 * gb)
        #expect(disk.fits(needBytes: 10 * gb, reserveBytes: 5 * gb))
        #expect(!disk.fits(needBytes: 12 * gb, reserveBytes: 5 * gb))
    }

    @Test func selfUpdateOnlyNeedsTwoGigabytesLeftFree() {
        let mb: Int64 = 1_000_000
        // Well under both admin floors, still fine for a 40 MB package.
        let low = DiskSpace(availableBytes: 3 * gb)
        #expect(low.selfUpdateBlockReason(pkgBytes: nil) == nil)
        #expect(low.selfUpdateBlockReason(pkgBytes: 40 * mb) == nil)
        // Before the download only the 2 GB reserve counts.
        #expect(DiskSpace(availableBytes: 2 * gb).selfUpdateBlockReason(pkgBytes: nil) == nil)
        #expect(DiskSpace(availableBytes: 2 * gb - 1).selfUpdateBlockReason(pkgBytes: nil) != nil)
        // After it, installing (twice the package) must still leave 2 GB.
        #expect(DiskSpace(availableBytes: 2 * gb + 80 * mb).selfUpdateBlockReason(pkgBytes: 40 * mb) == nil)
        #expect(DiskSpace(availableBytes: 2 * gb + 50 * mb).selfUpdateBlockReason(pkgBytes: 40 * mb) != nil)
    }

    @Test func otherDriveCopyNeedsTwiceTheAppFreeThere() {
        #expect(DiskSpace.otherDriveCopyNeed(appBytes: gb) == 2 * gb)
        // Far below both floors, but the floors don't apply to another drive.
        #expect(DiskSpace(availableBytes: 2 * gb).fitsOtherDriveCopy(appBytes: gb))
        #expect(!DiskSpace(availableBytes: 2 * gb - 1).fitsOtherDriveCopy(appBytes: gb))
        #expect(DiskSpace.isOnOtherDrive("/Volumes/Work/Applications/Foo.app"))
        #expect(!DiskSpace.isOnOtherDrive("/Applications/Foo.app"))
        #expect(!DiskSpace.isOnOtherDrive("/Users/gil/Applications/Foo.app"))
    }

    @Test func onlyItemsThatStillDontFitAreHeld() {
        let held = DiskHeldItems(stage: ["xcode": item(12), "zoom": item(1)], apply: ["photoshop": item(12)])
        let disk = DiskSpace(availableBytes: 15 * gb)
        #expect(held.stillHeldForStage(disk: disk, applyFloorGB: 5) == ["xcode"])
        #expect(held.stillHeldForApply(disk: disk) == [])
        #expect(held.stillHeldForApply(disk: DiskSpace(availableBytes: 10 * gb)) == ["photoshop"])
    }

    @Test func menuNamesHeldItemsThatAreStillWaiting() {
        let held = DiskHeldItems(stage: ["xcode": item(18), "gone": item(18)])
        let pause = DiskPause.evaluate(disk: DiskSpace(availableBytes: 20 * gb), stageFloorGB: 15, applyFloorGB: 5,
                                       hasUpdatesToDownload: true, hasUpdatesToInstall: false,
                                       held: held, pendingDownloads: ["xcode", "zoom"])
        #expect(pause == DiskPause(downloadsPaused: false, installsPaused: false,
                                   availableBytes: 20 * gb, heldLabels: ["xcode"]))
    }

    @Test func aFloorPauseDoesNotAlsoListHeldDownloads() {
        let held = DiskHeldItems(stage: ["xcode": item(12)])
        let pause = DiskPause.evaluate(disk: DiskSpace(availableBytes: 10 * gb), stageFloorGB: 15, applyFloorGB: 5,
                                       hasUpdatesToDownload: true, hasUpdatesToInstall: false,
                                       held: held, pendingDownloads: ["xcode"])
        #expect(pause?.downloadsPaused == true)
        #expect(pause?.heldLabels == [])
    }

    @Test func heldRollbacksAreListedEvenWhenTheApplyFloorPausesInstalls() {
        let held = DiskHeldItems(rollback: ["slack": item(6), "notHeldAnyMore": item(6)])
        let pause = DiskPause.evaluate(disk: DiskSpace(availableBytes: 4 * gb), stageFloorGB: 15, applyFloorGB: 5,
                                       hasUpdatesToDownload: false, hasUpdatesToInstall: true,
                                       held: held, pendingInstalls: ["slack"], pendingRollbacks: ["slack"])
        #expect(pause?.installsPaused == true)
        #expect(pause?.heldLabels == ["slack"])
        #expect(held.stillHeldForRollback(disk: DiskSpace(availableBytes: 10 * gb)) == [])
    }

    @Test func aFileWithoutTheRollbackSectionStillLoads() throws {
        try FileManager.default.createDirectory(at: DiskHeldItems.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(#"{"stage":{"xcode":{"needBytes":12,"date":"2026-12-31T00:00:00Z"}}}"#.utf8)
            .write(to: DiskHeldItems.url)
        let held = DiskHeldItems.load()
        #expect(held.stage["xcode"]?.needBytes == 12)
        #expect(held.apply.isEmpty && held.rollback.isEmpty)
        try DiskHeldItems().save()
    }

    @Test func onDemandButtonsFollowWhatPatcherWouldDo() {
        let held = DiskHeldItems(stage: ["xcode": item(12)], apply: ["photoshop": item(12)])
        let ok = DiskSpace(availableBytes: 20 * gb), low = DiskSpace(availableBytes: 11 * gb)
        #expect(DiskOnDemand.blocksDownloads(disk: low, stageFloorGB: 15))
        #expect(!DiskOnDemand.blocksDownloads(disk: ok, stageFloorGB: 15))
        #expect(!DiskOnDemand.blocksDownloads(disk: nil, stageFloorGB: 15))
        func blocks(_ label: String, staged: Bool, _ disk: DiskSpace) -> Bool {
            DiskOnDemand.blocksUpdate(label: label, staged: staged, disk: disk, held: held,
                                      stageFloorGB: 15, applyFloorGB: 5)
        }
        #expect(blocks("zoom", staged: false, low))           // below the stage floor
        #expect(!blocks("zoom", staged: false, ok))
        #expect(!blocks("xcode", staged: false, ok))          // 12 + 5 reserve fits in 20
        #expect(blocks("xcode", staged: false, DiskSpace(availableBytes: 16 * gb)))
        #expect(!blocks("zoom", staged: true, low))           // above the apply floor
        #expect(blocks("zoom", staged: true, DiskSpace(availableBytes: 4 * gb)))    // below it
        #expect(DiskOnDemand.blocksInstalls(disk: DiskSpace(availableBytes: 4 * gb), applyFloorGB: 5))
        #expect(!DiskOnDemand.blocksInstalls(disk: low, applyFloorGB: 5))
        #expect(blocks("photoshop", staged: true, low))       // 12 + 2 reserve doesn't fit in 11
    }

    @Test func heldItemsRoundTripAndAnEmptyListRemovesTheFile() throws {
        let held = DiskHeldItems(stage: ["xcode": item(12)])
        try held.save()
        #expect(DiskHeldItems.load().stage["xcode"]?.needBytes == 12 * gb)
        try DiskHeldItems().save()
        #expect(!FileManager.default.fileExists(atPath: DiskHeldItems.url.path))
    }
}

struct DiskPreferenceTests {

    @Test func defaults() {
        let p = Preferences(testPrefs: [:])
        #expect(p.diskMinimumFreeGBStage == 10)
        #expect(p.diskMinimumFreeGBApply == 5)
        #expect(p.diskLowSpaceNotifyUser)
        #expect(p.diskLowSpaceNotifyIntervalDays == 3)
    }

    @Test func valuesAreClamped() {
        let p = Preferences(testPrefs: ["DiskMinimumFreeGBStage": -1, "DiskMinimumFreeGBApply": 5000,
                                        "DiskLowSpaceNotifyIntervalDays": 0])
        #expect(p.diskMinimumFreeGBStage == 0)
        #expect(p.diskMinimumFreeGBApply == 1000)
        #expect(p.diskLowSpaceNotifyIntervalDays == 1)
    }
}

struct DiskPauseTests {

    private let low = DiskSpace(availableBytes: 8_000_000_000)

    @Test func lowSpacePausesDownloadsButNotInstallsAboveTheApplyFloor() {
        #expect(DiskPause.evaluate(disk: low, stageFloorGB: 15, applyFloorGB: 5,
                                   hasUpdatesToDownload: true, hasUpdatesToInstall: true)
                == DiskPause(downloadsPaused: true, installsPaused: false, availableBytes: 8_000_000_000))
    }

    @Test func nothingWaitingOrUnreadableMeansNoNotice() {
        #expect(DiskPause.evaluate(disk: low, stageFloorGB: 15, applyFloorGB: 5,
                                   hasUpdatesToDownload: false, hasUpdatesToInstall: true) == nil)
        #expect(DiskPause.evaluate(disk: nil, stageFloorGB: 15, applyFloorGB: 5,
                                   hasUpdatesToDownload: true, hasUpdatesToInstall: true) == nil)
    }

    @Test func belowBothFloorsPausesBoth() {
        let pause = DiskPause.evaluate(disk: DiskSpace(availableBytes: 1_000_000_000), stageFloorGB: 15,
                                       applyFloorGB: 5, hasUpdatesToDownload: true, hasUpdatesToInstall: true)
        #expect(pause?.downloadsPaused == true && pause?.installsPaused == true)
    }
}

struct PowerPauseTests {

    private let all = Set(GatedPhase.allCases)
    private func battery(_ pct: Int?) -> PowerStatus {
        PowerStatus(hasInternalBattery: true, source: .battery, batteryPercent: pct)
    }

    @Test func noPauseOnAC() {
        let ac = PowerStatus(hasInternalBattery: true, source: .ac, batteryPercent: 5)
        #expect(PowerPause.evaluate(power: ac, allowedOnBattery: [], minimumPercent: 100,
                                    hasUpdatesToDownload: true, hasUpdatesToInstall: true) == nil)
    }

    @Test func noPauseWhenNothingWaiting() {
        #expect(PowerPause.evaluate(power: battery(50), allowedOnBattery: [], minimumPercent: 0,
                                    hasUpdatesToDownload: false, hasUpdatesToInstall: false) == nil)
    }

    @Test func installsPausedWhenApplyNotAllowed() {
        let p = PowerPause.evaluate(power: battery(80), allowedOnBattery: [.scan, .check, .stage],
                                    minimumPercent: 20, hasUpdatesToDownload: true, hasUpdatesToInstall: true)
        #expect(p == PowerPause(downloadsPaused: false, installsPaused: true, lowBatteryPercent: nil, onUPS: false))
    }

    @Test func lowBatteryPausesBothAndReportsCharge() {
        let p = PowerPause.evaluate(power: battery(12), allowedOnBattery: all, minimumPercent: 20,
                                    hasUpdatesToDownload: true, hasUpdatesToInstall: true)
        #expect(p == PowerPause(downloadsPaused: true, installsPaused: true, lowBatteryPercent: 12, onUPS: false))
    }

    @Test func lowBatteryNotReportedWhenAPhaseIsDisallowed() {
        // Stage is blocked by the charge, apply isn't allowed at all — charging won't help apply.
        let p = PowerPause.evaluate(power: battery(12), allowedOnBattery: [.stage], minimumPercent: 20,
                                    hasUpdatesToDownload: true, hasUpdatesToInstall: true)
        #expect(p?.lowBatteryPercent == nil)
        #expect(p?.downloadsPaused == true && p?.installsPaused == true)
    }

    @Test func upsIsFlagged() {
        let ups = PowerStatus(hasInternalBattery: false, source: .ups, batteryPercent: 60)
        let p = PowerPause.evaluate(power: ups, allowedOnBattery: [], minimumPercent: 0,
                                    hasUpdatesToDownload: true, hasUpdatesToInstall: false)
        #expect(p == PowerPause(downloadsPaused: true, installsPaused: false, lowBatteryPercent: nil, onUPS: true))
    }
}


// MARK: - Metered network gating

struct MeteredPreferenceTests {

    @Test func defaultsBlockOnlyStageWithThirtyDayOverride() {
        let p = Preferences(testPrefs: [:])
        #expect(p.meteredAllowedPhases == [.scan, .check, .apply])
        #expect(p.meteredIncludeLowDataMode)
        #expect(p.meteredMaxBlockedDays == 30)
    }

    @Test func allTokenDisablesGating() {
        #expect(Preferences(testPrefs: ["MeteredAllowedPhases": "all"]).meteredAllowedPhases == Set(GatedPhase.allCases))
    }

    @Test func emptyStringAllowsNothing() {
        #expect(Preferences(testPrefs: ["MeteredAllowedPhases": ""]).meteredAllowedPhases.isEmpty)
    }

    @Test func maxBlockedDaysIsClamped() {
        #expect(Preferences(testPrefs: ["MeteredMaxBlockedDays": 999]).meteredMaxBlockedDays == 365)
        #expect(Preferences(testPrefs: ["MeteredMaxBlockedDays": -1]).meteredMaxBlockedDays == 0)
    }
}

struct NetworkCostTests {

    @Test func hotspotIsMetered() {
        let n = NetworkCost(isExpensive: true, isConstrained: false, interface: .wifi)
        #expect(n.isMetered(includeLowDataMode: false))
        #expect(n.summary == "Wi-Fi, personal hotspot")
    }

    @Test func lowDataModeFollowsPreference() {
        let n = NetworkCost(isExpensive: false, isConstrained: true, interface: .wifi)
        #expect(n.isMetered(includeLowDataMode: true))
        #expect(!n.isMetered(includeLowDataMode: false))
        #expect(n.summary == "Wi-Fi, Low Data Mode")
    }

    @Test func unknownIsUnmetered() {
        #expect(!NetworkCost.unknown.isMetered(includeLowDataMode: true))
    }
}

struct MeteredGateTests {

    private let defaults: Set<GatedPhase> = [.scan, .check, .apply]

    /// Calendar days back from `now`, so DST changes don't shift the count.
    private func daysAgo(_ days: Int, from now: Date) -> Date {
        Calendar.current.date(byAdding: .day, value: -days, to: now)!
    }

    @Test func unmeteredNeverBlocksOrStartsClock() {
        var since: Date?
        #expect(MeteredGate.decide(phase: .stage, metered: false, allowed: [], maxBlockedDays: 30,
                                   blockedSince: &since, now: Date()) == .run)
        #expect(since == nil)
    }

    @Test func allowedPhaseRunsOnMetered() {
        var since: Date?
        #expect(MeteredGate.decide(phase: .check, metered: true, allowed: defaults, maxBlockedDays: 30,
                                   blockedSince: &since, now: Date()) == .run)
        #expect(since == nil)
    }

    @Test func firstBlockStartsClock() {
        var since: Date?
        let now = Date()
        #expect(MeteredGate.decide(phase: .stage, metered: true, allowed: defaults, maxBlockedDays: 30,
                                   blockedSince: &since, now: now) == .blocked(daysBlocked: 0))
        #expect(since == now)
    }

    @Test func overrideAfterMaxDays() {
        let now = Date()
        var since: Date? = daysAgo(30, from: now)
        #expect(MeteredGate.decide(phase: .stage, metered: true, allowed: defaults, maxBlockedDays: 30,
                                   blockedSince: &since, now: now) == .override(daysBlocked: 30))
        since = daysAgo(29, from: now)
        #expect(MeteredGate.decide(phase: .stage, metered: true, allowed: defaults, maxBlockedDays: 30,
                                   blockedSince: &since, now: now) == .blocked(daysBlocked: 29))
    }

    @Test func zeroMaxDaysNeverOverrides() {
        let now = Date()
        var since: Date? = daysAgo(400, from: now)
        #expect(MeteredGate.decide(phase: .stage, metered: true, allowed: defaults, maxBlockedDays: 0,
                                   blockedSince: &since, now: now) == .blocked(daysBlocked: 400))
    }
}

struct MeteredPauseTests {

    private let hotspot = NetworkCost(isExpensive: true, isConstrained: false, interface: .wifi)
    private let lowData = NetworkCost(isExpensive: false, isConstrained: true, interface: .wifi)
    private let defaults: Set<GatedPhase> = [.scan, .check, .apply]

    private func pause(_ network: NetworkCost, since: Date? = nil, download: Bool = true,
                       install: Bool = true, includeLowDataMode: Bool = true) -> MeteredPause? {
        MeteredPause.evaluate(network: network, includeLowDataMode: includeLowDataMode,
                              allowed: defaults, maxBlockedDays: 30, blockedSince: since, now: Date(),
                              hasUpdatesToDownload: download, hasUpdatesToInstall: install)
    }

    @Test func hotspotPausesDownloadsOnly() {
        #expect(pause(hotspot) == MeteredPause(downloadsPaused: true, installsPaused: false, lowDataModeOnly: false))
    }

    @Test func nothingToDownloadMeansNoNotice() {
        #expect(pause(hotspot, download: false) == nil)
    }

    @Test func lowDataModeIsFlaggedAndFollowsPreference() {
        #expect(pause(lowData)?.lowDataModeOnly == true)
        #expect(pause(lowData, includeLowDataMode: false) == nil)
    }

    @Test func noNoticeOnceOverrideReached() {
        #expect(pause(hotspot, since: Calendar.current.date(byAdding: .day, value: -31, to: Date())!) == nil)
    }
}

struct StageCandidatesTests {

    private let fm = FileManager.default

    private func discover(_ label: String, version: String, paths: [String] = ["/Applications/X.app"]) throws {
        let dir = AppConstants.patcherDiscoveredFolderURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let plist: [String: Any] = ["updateStatus": "updateRequired", "appNewVersion": version, "name": label,
                                    "foundInstalls": paths.map { ["path": $0] }]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("\(label).plist"))
    }

    private func throttle(_ label: String, atVersion version: String) throws {
        let dir = AppConstants.patcherCacheFolderURL.appendingPathComponent(label)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: [String: Any] = ["lastCheckedUpToDateTimestamp": ISO8601DateFormatter().string(from: Date()),
                                   "throttledAtAppNewVersion": version]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("metadata.json"))
    }

    @Test func leavesOutWhatStageWouldSkip() throws {
        let id = UUID().uuidString.prefix(8)
        let plain = "plain-\(id)", staged = "staged-\(id)", throttled = "throttled-\(id)"
        let newer = "newer-\(id)", home = "home-\(id)"
        let mine: Set<String> = [plain, staged, throttled, newer, home]
        defer {
            for l in mine {
                try? fm.removeItem(at: AppConstants.patcherDiscoveredFolderURL.appendingPathComponent("\(l).plist"))
                try? fm.removeItem(at: AppConstants.patcherCacheFolderURL.appendingPathComponent(l))
            }
        }
        for l in [plain, staged, throttled] { try discover(l, version: "2.0") }
        try discover(newer, version: "3.0")
        try discover(home, version: "2.0", paths: ["/Users/someone/Applications/X.app"])
        try throttle(throttled, atVersion: "2.0")
        try throttle(newer, atVersion: "2.0")        // a newer version ends the throttle

        let prefs = Preferences(testPrefs: ["IgnoreAppsInHomeFolder": true])
        let labels = StageCandidates.labels(prefs: prefs, staged: [staged]).intersection(mine)
        #expect(labels == [plain, newer])
    }
}

struct InstallOutcomeTests {

    @Test func lowDiskSpaceIsRecordedAndOlderOutcomesStillDecode() throws {
        let label = "test-\(UUID().uuidString)"
        InstallQueue.recordOutcome(label: label, succeeded: false, lowDiskSpace: true)
        let outcome = try #require(InstallQueue.load().finished.last { $0.label == label })
        #expect(outcome.lowDiskSpace == true && outcome.skipped == nil && !outcome.succeeded)

        let old = Data(#"{"label":"x","succeeded":false,"finishedAt":"2026-12-31T00:00:00Z"}"#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(InstallQueue.Outcome.self, from: old).lowDiskSpace == nil)
    }
}
