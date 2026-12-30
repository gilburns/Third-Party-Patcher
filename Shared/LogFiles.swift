//
//  LogFiles.swift
//  Shared
//
//  The log files in /Library/Logs/Patcher, and the search the Available Software log
//  viewer runs over them. Kept free of UI so the tests can reach it.
//

import Foundation

/// One log file in /Library/Logs/Patcher.
nonisolated struct LogFile: Identifiable, Hashable, Sendable {
    let url: URL
    /// The log type from a `Patcher_<Type>_<yyyy-MM-dd>.log` name ("General", "Updates"),
    /// or nil for any other file (the launchd stderr logs).
    let kind: String?
    /// The day from the file name, at midnight local time.
    let day: Date?
    let size: Int
    let modified: Date?

    var id: URL { url }
    var name: String { url.lastPathComponent }

    /// Where Logger writes. Read-only here: the folder belongs to root.
    static let directory = URL(fileURLWithPath: "/Library/Logs/Patcher", isDirectory: true)

    /// Splits `Patcher_<Type>_<yyyy-MM-dd>.log` into its type and day.
    static func parse(fileName: String) -> (kind: String, day: Date)? {
        guard fileName.hasPrefix("Patcher_"), fileName.hasSuffix(".log") else { return nil }
        let stem = fileName.dropFirst("Patcher_".count).dropLast(".log".count)
        guard let split = stem.lastIndex(of: "_") else { return nil }
        let kind = String(stem[..<split])
        let dateText = String(stem[stem.index(after: split)...])
        guard !kind.isEmpty else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        guard let day = formatter.date(from: dateText) else { return nil }
        return (kind, day)
    }

    /// The `.log` files in `directory` that have something in them, newest day first;
    /// on the same day General comes before the other types. Files without a dated name
    /// follow, by name. An unreadable or missing folder gives an empty list.
    static func list(in directory: URL = directory) -> [LogFile] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: .skipsHiddenFiles
        ) else { return [] }

        let files: [LogFile] = urls.compactMap { url in
            guard url.pathExtension == "log",
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 0
            else { return nil }
            let parsed = parse(fileName: url.lastPathComponent)
            return LogFile(url: url, kind: parsed?.kind, day: parsed?.day,
                           size: size, modified: values.contentModificationDate)
        }
        return files.sorted(by: Self.displayOrder)
    }

    static func displayOrder(_ a: LogFile, _ b: LogFile) -> Bool {
        switch (a.day, b.day) {
        case let (da?, db?) where da != db:
            return da > db
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            let ka = a.kind ?? "", kb = b.kind ?? ""
            if ka != kb {
                if ka == "General" { return true }
                if kb == "General" { return false }
                return ka < kb
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// The file to show first: the newest General log, else the newest of any kind.
    static func defaultSelection(in files: [LogFile]) -> LogFile? {
        files.first { $0.kind == "General" } ?? files.first
    }
}

/// Case-insensitive search over a log's text.
nonisolated enum LogSearch {
    /// Past this many matches only the first ones are highlighted and counted.
    static let matchLimit = 10_000

    /// Ranges (UTF-16, as NSTextView counts) of each match of `query` in `text`,
    /// in order, at most `limit` of them. An empty query matches nothing.
    static func matches(of query: String, in text: String, limit: Int = matchLimit) -> [NSRange] {
        guard !query.isEmpty, limit > 0 else { return [] }
        let haystack = text as NSString
        var results: [NSRange] = []
        var searchRange = NSRange(location: 0, length: haystack.length)
        while searchRange.length > 0 {
            let found = haystack.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            results.append(found)
            if results.count >= limit { break }
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: haystack.length - next)
        }
        return results
    }

    /// The lines of `text` that contain `query`, joined with newlines. An empty query
    /// returns `text` unchanged.
    static func matchingLines(of query: String, in text: String) -> String {
        guard !query.isEmpty else { return text }
        var kept: [Substring] = []
        // Logger writes one entry per "\n"-terminated line.
        for line in text.split(separator: "\n", omittingEmptySubsequences: true)
        where line.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }
}
