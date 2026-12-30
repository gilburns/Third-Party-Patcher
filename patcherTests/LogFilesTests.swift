//
//  LogFilesTests.swift
//  patcherTests
//
//  The log list and search behind Available Software's Logs pane.
//

import Testing
import Foundation

struct LogFilesTests {

    private func day(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)!
    }

    @Test func parsesDailyLogNames() {
        let general = LogFile.parse(fileName: "Patcher_General_2026-12-29.log")
        #expect(general?.kind == "General")
        #expect(general?.day == day("2026-12-29"))
        #expect(LogFile.parse(fileName: "Patcher_Updates_2026-01-02.log")?.kind == "Updates")
    }

    @Test func otherNamesAreUndated() {
        #expect(LogFile.parse(fileName: "scheduler_stderr.log") == nil)
        #expect(LogFile.parse(fileName: "Patcher_General.log") == nil)
        #expect(LogFile.parse(fileName: "Patcher__2026-12-29.log") == nil)
        #expect(LogFile.parse(fileName: "Patcher_General_yesterday.log") == nil)
    }

    @Test func listsNewestFirstGeneralFirstAndSkipsEmptyFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogFilesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for name in ["Patcher_Updates_2026-12-29.log", "Patcher_General_2026-12-28.log",
                     "Patcher_General_2026-12-29.log", "selfupdate_stderr.log", "notes.txt"] {
            try Data("entry\n".utf8).write(to: dir.appendingPathComponent(name))
        }
        try Data().write(to: dir.appendingPathComponent("scheduler_stderr.log"))

        let names = LogFile.list(in: dir).map(\.name)
        #expect(names == ["Patcher_General_2026-12-29.log", "Patcher_Updates_2026-12-29.log",
                          "Patcher_General_2026-12-28.log", "selfupdate_stderr.log"])
        #expect(LogFile.defaultSelection(in: LogFile.list(in: dir))?.name == "Patcher_General_2026-12-29.log")
    }

    @Test func missingFolderListsNothing() {
        #expect(LogFile.list(in: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)")).isEmpty)
    }

    @Test func matchesAreCaseInsensitiveAndInOrder() {
        let text = "Zoom ok\nzoom failed\nslack ok\nZOOM done"
        let found = LogSearch.matches(of: "zoom", in: text)
        #expect(found.map { (text as NSString).substring(with: $0) } == ["Zoom", "zoom", "ZOOM"])
        #expect(LogSearch.matches(of: "", in: text).isEmpty)
        #expect(LogSearch.matches(of: "zoom", in: text, limit: 2).count == 2)
    }

    @Test func matchingLinesKeepsOnlyLinesWithTheQuery() {
        let text = "Zoom ok\nzoom failed\nslack ok\nZOOM done\n"
        #expect(LogSearch.matchingLines(of: "zoom", in: text) == "Zoom ok\nzoom failed\nZOOM done")
        #expect(LogSearch.matchingLines(of: "", in: text) == text)
        #expect(LogSearch.matchingLines(of: "nothing", in: text) == "")
    }

    @Test func logViewerShownUnlessTurnedOff() {
        #expect(Preferences(testPrefs: [:], usingBuiltInDefaults: true).showLogViewer)
        #expect(Preferences(testPrefs: ["LogVerbose": true]).showLogViewer)
        #expect(!Preferences(testPrefs: ["ShowLogViewer": false]).showLogViewer)
    }
}
