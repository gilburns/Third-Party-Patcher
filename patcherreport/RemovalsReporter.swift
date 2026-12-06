//
//  RemovalsReporter.swift
//  patcherreport
//
//  patcherreport removals [--days N]
//
//  App removal (RemovalLabels): what the last removal pass found at each path, labels
//  that can't be removed at all, and the removal history for the last N days (default 30).
//

import Foundation

struct RemovalsReporter {
    let days: Int
    let format: OutputFormat

    func run(to path: String?) {
        let ctx = ReportContext()
        switch format {
        case .table: emit(buildTable(ctx), to: path)
        case .json:  emit(buildJSON(ctx),  to: path)
        case .csv:   emit(buildCSV(ctx),   to: path)
        }
    }

    // MARK: - Data

    private struct CurrentPath {
        let label: String
        let path: String
        let outcome: RemovalOutcome
        let reason: RemovalReason?
    }

    private func currentPaths(_ state: RemovalState) -> [CurrentPath] {
        state.labels.flatMap { label, paths in
            paths.map { CurrentPath(label: label, path: $0.key, outcome: $0.value.outcome, reason: $0.value.reason) }
        }
        .sorted { ($0.label, $0.path) < ($1.label, $1.path) }
    }

    private func history(_ ctx: ReportContext) -> [RemovalRecord] {
        let cutoff = ctx.now.addingTimeInterval(-Double(days) * 86_400)
        return RemovalHistory.load().filter { $0.date >= cutoff }
    }

    // MARK: - Table

    private func buildTable(_ ctx: ReportContext) -> String {
        let w = 72
        let prefs = ctx.prefs
        let state = RemovalState.load()
        let current = currentPaths(state)
        let records = history(ctx)
        var lines: [String] = []

        lines.append(String(repeating: "═", count: w))
        lines.append(" App Removal Report  —  \(shortDateTime(ctx.now))")
        lines.append(String(repeating: "═", count: w))
        let labels = prefs.removalLabels
        lines.append(" RemovalLabels:  \(labels.isEmpty ? "(none)" : labels.joined(separator: " "))")
        lines.append(" Mode: \(prefs.removalMode.rawValue)   Scope: \(prefs.removalScope.rawValue)   Running apps: \(prefs.removalRunningAppAction.rawValue)")

        lines.append("")
        lines.append(" Found on this Mac (\(current.count))")
        lines.append(String(repeating: "─", count: w))
        if current.isEmpty {
            lines.append("   (nothing)")
        } else {
            for item in current {
                let why = item.reason.map { " — \($0.rawValue)" } ?? ""
                lines.append("   \(col(item.outcome.rawValue, 10)) \(item.label): \(item.path)\(why)")
            }
        }

        if !state.labelRefusals.isEmpty {
            lines.append("")
            lines.append(" Labels not removable (\(state.labelRefusals.count))")
            lines.append(String(repeating: "─", count: w))
            for (label, reason) in state.labelRefusals.sorted(by: { $0.key < $1.key }) {
                lines.append("   \(label): \(reason.explanation)")
            }
        }

        lines.append("")
        lines.append(" History — last \(days) days (\(records.count))")
        lines.append(String(repeating: "─", count: w))
        if records.isEmpty {
            lines.append("   (none)")
        } else {
            for r in records {
                let why = r.reason.map { " — \($0.rawValue)" } ?? ""
                let data = r.appData.map { " — \($0.count) app data item(s)" } ?? ""
                lines.append("   \(shortDateTime(r.date))  \(col(r.outcome.rawValue, 10)) \(r.label): \(r.path)\(why)\(data)")
            }
        }
        lines.append(String(repeating: "═", count: w))
        return lines.joined(separator: "\n")
    }

    // MARK: - JSON

    private func buildJSON(_ ctx: ReportContext) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonObject(ctx),
                                                     options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// The `removals --json` payload. Also consumed by the `get` subcommand, e.g.
    /// `patcherreport get candidateCount --from removals`.
    func jsonObject(_ ctx: ReportContext) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let prefs = ctx.prefs
        let state = RemovalState.load()
        let current = currentPaths(state)
        let records = history(ctx)

        func count(_ outcome: RemovalOutcome) -> Int { current.filter { $0.outcome == outcome }.count }

        return [
            "generatedAt":      iso.string(from: ctx.now),
            "removalLabels":    prefs.removalLabels,
            "mode":             prefs.removalMode.rawValue,
            "scope":            prefs.removalScope.rawValue,
            "runningAppAction": prefs.removalRunningAppAction.rawValue,
            "candidateCount":   count(.candidate),
            "refusedCount":     count(.refused),
            "skippedCount":     count(.skipped),
            "failedCount":      count(.failed),
            "candidateLabels":  Array(Set(current.filter { $0.outcome == .candidate }.map(\.label))).sorted(),
            "current": current.map { item -> [String: Any] in
                var d: [String: Any] = ["label": item.label, "path": item.path, "outcome": item.outcome.rawValue]
                if let reason = item.reason { d["reason"] = reason.rawValue }
                return d
            },
            "labelRefusals": state.labelRefusals.mapValues(\.rawValue),
            "historyDays":   days,
            "removedCount":  records.filter { $0.outcome == .removed }.count,
            "history": records.map { r -> [String: Any] in
                var d: [String: Any] = ["date": iso.string(from: r.date), "label": r.label, "name": r.name,
                                        "path": r.path, "outcome": r.outcome.rawValue, "mode": r.mode.rawValue]
                if let v = r.reason        { d["reason"] = v.rawValue }
                if let v = r.bundleID      { d["bundleID"] = v }
                if let v = r.version       { d["version"] = v }
                if let v = r.teamID        { d["teamID"] = v }
                if let v = r.homeOwner     { d["homeOwner"] = v }
                if let v = r.quitProcesses { d["quitProcesses"] = v }
                if let v = r.components    { d["components"] = v }
                if let v = r.cleanup       { d["cleanup"] = v }
                if let v = r.appData       { d["appData"] = v }
                return d
            }
        ]
    }

    // MARK: - CSV

    private func buildCSV(_ ctx: ReportContext) -> String {
        let iso = ISO8601DateFormatter()
        var rows = [csvRow(["date", "label", "name", "path", "outcome", "reason", "mode", "bundleID", "version", "homeOwner"])]
        for r in history(ctx) {
            rows.append(csvRow([iso.string(from: r.date), r.label, r.name, r.path, r.outcome.rawValue,
                                r.reason?.rawValue ?? "", r.mode.rawValue, r.bundleID ?? "",
                                r.version ?? "", r.homeOwner ?? ""]))
        }
        return rows.joined(separator: "\n")
    }
}
