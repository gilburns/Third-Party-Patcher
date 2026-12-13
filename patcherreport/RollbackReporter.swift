//
//  RollbackReporter.swift
//  patcherreport
//
//  patcherreport rollback
//
//  One row per enrolled label: the installed version, the kept installers (current and
//  previous slots), whether it is rollback-ready, held or failed, and why. A footer gives
//  the store total and the RollbackMaxCacheMB cap.
//

import Foundation

struct RollbackReporter {
    let format: OutputFormat

    func run(to path: String?) {
        let ctx = ReportContext()
        switch format {
        case .table: emit(buildTable(ctx), to: path)
        case .json:  emit(buildJSON(ctx),  to: path)
        case .csv:   emit(buildCSV(ctx),   to: path)
        }
    }

    private func report(_ ctx: ReportContext) -> RollbackStatusReport {
        ctx.prefs.rollbackStatusReport(discoveredPlists: ctx.discoveredPlists)
    }

    private func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    private func slot(_ e: RollbackEntry?) -> String {
        guard let e else { return "—" }
        return "\(e.version), \(e.source.rawValue), \(bytes(e.sizeBytes))"
    }

    private func capText(_ mb: Int) -> String { mb > 0 ? "\(mb) MB" : "no limit" }

    // MARK: - Table

    private func buildTable(_ ctx: ReportContext) -> String {
        let w = 80
        let r = report(ctx)
        var lines: [String] = []
        lines.append(String(repeating: "═", count: w))
        lines.append(" Rollback Report  —  \(shortDateTime(ctx.now))")
        lines.append(String(repeating: "═", count: w))
        let labels = ctx.prefs.rollbackLabelsConfigured
        let hold = ctx.prefs.rollbackHoldConfigured
        lines.append(" RollbackLabels:  \(labels.isEmpty ? "(none)" : labels.joined(separator: " "))")
        lines.append(" RollbackHold:    \(hold.isEmpty ? "(none)" : hold.joined(separator: " "))")

        if r.rows.isEmpty {
            lines.append(String(repeating: "─", count: w))
            lines.append(" No enrolled labels.")
        }
        for row in r.rows {
            lines.append(String(repeating: "─", count: w))
            lines.append(" \(col(row.label, 30))  \(row.state.rawValue)")
            lines.append("   Installed:  \(row.installedVersion.isEmpty ? "—" : row.installedVersion)")
            lines.append("   Current:    \(slot(row.current))")
            lines.append("   Previous:   \(slot(row.previous))")
            if let h = row.hold {
                let latest = row.latestVersion.isEmpty ? "" : "  (latest \(row.latestVersion))"
                lines.append("   Held at:    \(h.version) since \(shortDate(h.since))\(latest)")
            }
            if !row.note.isEmpty { lines.append("   Note:       \(row.note)") }
        }

        lines.append(String(repeating: "═", count: w))
        lines.append(" \(r.enrolledCount) enrolled, \(r.readyLabels.count) ready, \(r.heldLabels.count) held, \(r.failedLabels.count) failed")
        lines.append(" Store: \(bytes(r.storeBytes)) of \(capText(r.capMB)) (RollbackMaxCacheMB)")
        lines.append(String(repeating: "═", count: w))
        return lines.joined(separator: "\n")
    }

    // MARK: - JSON

    private func buildJSON(_ ctx: ReportContext) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonObject(ctx),
                                                     options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// The `rollback --json` payload. Also consumed by `get --from rollback`.
    func jsonObject(_ ctx: ReportContext) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let r = report(ctx)
        func slotObject(_ e: RollbackEntry?) -> Any {
            guard let e else { return NSNull() }
            return ["version": e.version, "source": e.source.rawValue, "type": e.type,
                    "sizeBytes": e.sizeBytes, "capturedDate": iso.string(from: e.capturedDate)] as [String: Any]
        }
        var out = r.totalsObject()
        out["generatedAt"]    = iso.string(from: ctx.now)
        out["rollbackLabels"] = ctx.prefs.rollbackLabelsConfigured
        out["rollbackHold"]   = ctx.prefs.rollbackHoldConfigured
        out["labels"] = r.rows.map { row -> [String: Any] in
            var d: [String: Any] = [
                "label":            row.label,
                "installedVersion": row.installedVersion,
                "state":            row.state.rawValue,
                "current":          slotObject(row.current),
                "previous":         slotObject(row.previous),
                "storeBytes":       row.storeBytes,
            ]
            if let h = row.hold {
                d["heldVersion"] = h.version
                d["heldSince"]   = iso.string(from: h.since)
            }
            if !row.latestVersion.isEmpty { d["latestVersion"] = row.latestVersion }
            if !row.note.isEmpty { d["note"] = row.note }
            return d
        }
        return out
    }

    // MARK: - CSV

    private func buildCSV(_ ctx: ReportContext) -> String {
        var rows = [csvRow(["label", "installedVersion", "state",
                            "currentVersion", "currentSource", "currentSizeBytes",
                            "previousVersion", "previousSource", "previousSizeBytes",
                            "heldVersion", "heldSince", "latestVersion", "note"])]
        for row in report(ctx).rows {
            rows.append(csvRow([
                row.label, row.installedVersion, row.state.rawValue,
                row.current?.version ?? "", row.current?.source.rawValue ?? "",
                row.current.map { "\($0.sizeBytes)" } ?? "",
                row.previous?.version ?? "", row.previous?.source.rawValue ?? "",
                row.previous.map { "\($0.sizeBytes)" } ?? "",
                row.hold?.version ?? "", row.hold.map { shortDate($0.since) } ?? "",
                row.latestVersion, row.note,
            ]))
        }
        return rows.joined(separator: "\n")
    }
}
