//
//  main.swift
//  patcherreport
//
//  Created by Gil Burns on 4/12/26.
//
//  Usage:
//    patcherreport summary                   Overall patching statistics
//    patcherreport recent [--days N]         Labels with activity in last N days (default 30)
//    patcherreport label <name>              Full chronological history for one label
//    patcherreport pending                   Labels staged but not yet applied
//    patcherreport delayed                   Updates held back by the update delay
//    patcherreport never-updated             Labels discovered but never applied
//    patcherreport broken                    Broken scan and stage labels
//    patcherreport deferrals [--days N]      Dialog interaction history (deferrals, blocking-process)
//    patcherreport removals [--days N]       App removal (RemovalLabels): findings and history
//    patcherreport rollback                  Rollback (RollbackLabels): kept installers, ready and held labels
//    patcherreport get <key> [--from src]    Print one scalar value from a report's JSON payload
//
//  Output options (apply to any subcommand):
//    --json                                  Output as JSON
//    --csv                                   Output as CSV
//    --output <path>                         Write to file instead of stdout
//

import Foundation

// MARK: - Entry point

let cliArgs = Array(CommandLine.arguments.dropFirst())

guard let subcommand = cliArgs.first, !subcommand.hasPrefix("-") else {
    printUsage(); exit(cliArgs.first == "--help" || cliArgs.first == "-h" ? 0 : 1)
}

let outputFormat: OutputFormat = cliArgs.contains("--json") ? .json
                                : cliArgs.contains("--csv")  ? .csv
                                : .table
let outputPath: String? = {
    guard let idx = cliArgs.firstIndex(of: "--output"), idx + 1 < cliArgs.count else { return nil }
    return cliArgs[idx + 1]
}()

switch subcommand {
case "summary":
    SummaryReporter(format: outputFormat).run(to: outputPath)

case "recent":
    let days = flagInt(cliArgs, flag: "--days") ?? 30
    RecentReporter(days: days, format: outputFormat).run(to: outputPath)

case "label":
    guard let name = cliArgs.dropFirst().first(where: { !$0.hasPrefix("-") }) else {
        fputs("patcherreport: 'label' requires a label name\n", stderr); exit(1)
    }
    LabelDetailReporter(label: name, format: outputFormat).run(to: outputPath)

case "pending":
    PendingReporter(format: outputFormat).run(to: outputPath)

case "delayed":
    DelayedReporter(format: outputFormat).run(to: outputPath)

case "never-updated":
    NeverUpdatedReporter(format: outputFormat).run(to: outputPath)

case "broken":
    BrokenReporter(format: outputFormat).run(to: outputPath)

case "deferrals":
    let days = flagInt(cliArgs, flag: "--days")
    DeferralsReporter(days: days, format: outputFormat).run(to: outputPath)

case "removals":
    let days = flagInt(cliArgs, flag: "--days") ?? 30
    RemovalsReporter(days: days, format: outputFormat).run(to: outputPath)

case "rollback":
    RollbackReporter(format: outputFormat).run(to: outputPath)

case "get":
    guard let key = cliArgs.dropFirst().first(where: { !$0.hasPrefix("-") }) else {
        fputs("patcherreport: 'get' requires a key, e.g. 'patcherreport get updateRequired'\n", stderr); exit(1)
    }
    let source = flagString(cliArgs, flag: "--from") ?? "summary"
    let days   = flagInt(cliArgs, flag: "--days")
    GetReporter(key: key, source: source, days: days).run(to: outputPath)

case "help":
    printUsage(); exit(0)

default:
    fputs("patcherreport: unknown subcommand '\(subcommand)'\n", stderr)
    printUsage(); exit(1)
}


// MARK: - Usage

func printUsage() {
    print("""
    Usage: patcherreport <subcommand> [options]

    Subcommands:
      summary                   Overall patching statistics
      recent [--days N]         Labels with activity in the last N days (default: 30)
      label <name>              Full chronological history for one label
      pending                   Labels staged but not yet applied
      delayed                   Updates held back by the update delay (UpdateDelayDays)
      never-updated             Labels discovered but never applied
      broken                    Broken scan and stage labels
      deferrals [--days N]      Dialog interaction history: deferrals, blocking-process outcomes
      removals [--days N]       App removal (RemovalLabels): what was found, removed or refused (default: 30 days)
      rollback                  Rollback (RollbackLabels): kept installers, and which labels are ready or held
      get <key> [--from src]    Print one scalar value from a report's JSON payload

    'get' options:
      --from <src>              summary (default), pending, delayed, deferrals, broken, deadline, removals, rollback
      --days N                  History window when --from is 'deferrals' or 'removals'

      Examples:
        patcherreport get updateRequired
        patcherreport get labelsPending
        patcherreport get labelsDelayed
        patcherreport get deadline.daysUntilHardDeadline
        patcherreport get lastApply.lastRun
        patcherreport get totals.deferrals --from deferrals --days 30
        patcherreport get candidateCount --from removals
        patcherreport get rollbackHeldLabels
        patcherreport get diskLowSpace
        patcherreport get disk.installsPaused

    Options:
      --json                    Output as JSON
      --csv                     Output as CSV
      --output <path>           Write output to a file instead of stdout
      --days N                  Days of history for 'recent' and 'deferrals' subcommands
    """)
}


// MARK: - Output

enum OutputFormat { case table, json, csv }

/// Writes output to stdout or a file. Creates parent directories as needed.
func emit(_ text: String, to path: String?) {
    guard let path else { print(text); return }
    do {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    } catch {
        fputs("patcherreport: failed to write '\(path)': \(error)\n", stderr)
        exit(1)
    }
}

// MARK: - Formatting helpers

func shortDateTime(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: date)
}

func shortDate(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
}

func formatMinutes(_ mins: Int) -> String {
    guard mins >= 60 else { return "\(mins) min" }
    let h = mins / 60, m = mins % 60
    return m == 0 ? "\(h) hr\(h == 1 ? "" : "s")" : "\(h)h \(m)m"
}

private func daysSince(_ date: Date, now: Date) -> Int {
    Calendar.current.dateComponents([.day], from: date, to: now).day ?? 0
}

/// Left-pads a string to exactly `width` characters, truncating if longer.
func col(_ s: String, _ width: Int) -> String {
    if s.count >= width { return String(s.prefix(width)) }
    return s + String(repeating: " ", count: width - s.count)
}

private func flagInt(_ args: [String], flag: String) -> Int? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return Int(args[idx + 1])
}

private func flagString(_ args: [String], flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

/// Wraps a CSV field in quotes if it contains commas, quotes, or newlines.
private func csvEscape(_ s: String) -> String {
    guard s.contains(",") || s.contains("\"") || s.contains("\n") else { return s }
    return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

func csvRow(_ fields: [String]) -> String {
    fields.map(csvEscape).joined(separator: ",")
}


// MARK: - Pending labels (shared by Summary and Pending reporters)

struct PendingItem {
    let label:            String
    let stagedVersion:    String
    let stagedDate:       Date
    let installedVersion: String
    let daysPending:      Int
}

func buildPendingItems(_ ctx: ReportContext) -> [PendingItem] {
    let items = StagedCache.entries().compactMap { entry -> PendingItem? in
        guard let staged = entry.stagedDate else { return nil }
        let installed = ctx.discoveredPlists[entry.label]?["installedVersion"] as? String ?? ""
        return PendingItem(
            label:            entry.label,
            stagedVersion:    entry.appNewVersion,
            stagedDate:       staged,
            installedVersion: installed,
            daysPending:      daysSince(staged, now: ctx.now)
        )
    }

    return items.sorted { $0.daysPending > $1.daysPending }
}
