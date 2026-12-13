//
//  RollbackStatus.swift
//  patcher
//
//  What the rollback store holds for each enrolled label, and whether the label can be
//  rolled back right now. Read-only: built from the preferences, the discovered plists
//  and the rollback manifests. Used by `patcherreport rollback`, the summary and `get`
//  keys, and the scheduler's status output.
//

import Foundation

nonisolated struct RollbackStatusRow: Equatable {

    enum State: String {
        case ready
        case notReady   = "not ready"
        case held
        case failed     = "rollback failed"
        case ineligible
    }

    let label: String
    let installedVersion: String
    let current: RollbackEntry?
    let previous: RollbackEntry?
    let state: State
    let hold: RollbackHoldState?
    /// The latest version available, from the last check. Shown for held labels, so a
    /// fixed release is easy to spot.
    let latestVersion: String
    /// Why the label is not ready, ineligible or failed, or what happens next.
    let note: String
    /// Bytes this label's kept installers use.
    let storeBytes: Int64

    /// Works out one label's row. Pure, so it can be tested: `plist` is the label's
    /// discovered plist (nil when the app isn't installed), `enrolled` whether
    /// RollbackLabels covers it, `inHoldList` whether RollbackHold lists it.
    static func make(label: String, plist: [String: Any]?, manifest: RollbackManifest?,
                     enrolled: Bool, inHoldList: Bool) -> RollbackStatusRow {
        let installed = plist?["installedVersion"] as? String ?? ""
        let latest = plist?["appNewVersion"] as? String ?? ""
        let bytes = manifest?.entries.reduce(Int64(0)) { $0 + $1.sizeBytes } ?? 0

        func row(_ state: State, _ note: String) -> RollbackStatusRow {
            RollbackStatusRow(label: label, installedVersion: installed,
                              current: manifest?.currentEntry, previous: manifest?.previousEntry,
                              state: state, hold: manifest?.hold, latestVersion: latest,
                              note: note, storeBytes: bytes)
        }

        if let plist, let problem = RollbackStore.eligibilityProblem(
            type: plist["type"] as? String ?? "",
            cliInstaller: plist["CLIInstaller"] as? String,
            updateTool: plist["updateTool"] as? String) {
            return row(.ineligible, problem)
        }

        if let hold = manifest?.hold {
            var notes: [String] = []
            if !inHoldList { notes.append("no longer in RollbackHold — released on the next cycle") }
            if plist == nil {
                notes.append("not found on this Mac")
            } else if !installed.isEmpty, installed != hold.version {
                notes.append("installed \(installed) is not the held version — rolled back again on the next cycle")
            }
            if !enrolled { notes.append("no longer in RollbackLabels") }
            return row(.held, notes.joined(separator: "; "))
        }

        if let attempt = manifest?.rollbackAttempt {
            if attempt.gaveUp {
                return row(.failed, "rolling back to \(attempt.version) failed \(attempt.failures) time(s) — not retried until it is taken out of RollbackHold")
            }
        }

        guard enrolled else {
            return row(.notReady, "no longer in RollbackLabels — the store is removed at the next stage")
        }
        guard plist != nil else {
            return row(.notReady, inHoldList ? "in RollbackHold but not installed" : "not installed")
        }
        guard !installed.isEmpty else { return row(.notReady, "installed version unknown") }
        guard let manifest else { return row(.notReady, "no installer is kept yet") }

        let retrying = manifest.rollbackAttempt.map {
            "; rolling back to \($0.version) failed \($0.failures) time(s), retrying"
        } ?? ""
        switch manifest.rollbackDecision(installedVersion: installed) {
        case .rollBack(let target, _):
            let next = inHoldList ? "in RollbackHold — rolls back to \(target.version) on the next cycle"
                                  : "rolls back to \(target.version)"
            return row(.ready, next + retrying)
        case .alreadyAtPrevious(let version):
            return row(.notReady, "already at the previous version \(version)")
        case .notReady(let why):
            return row(.notReady, why)
        case .gaveUp(let version, let failures):
            return row(.failed, "rolling back to \(version) failed \(failures) time(s) — not retried until it is taken out of RollbackHold")
        case .holding:
            return row(.held, "")
        }
    }
}

nonisolated struct RollbackStatusReport {
    let rows: [RollbackStatusRow]
    let storeBytes: Int64
    /// RollbackMaxCacheMB; 0 means no limit.
    let capMB: Int

    var enrolledCount: Int { rows.count }
    var readyLabels: [String] { rows.filter { $0.state == .ready }.map(\.label) }
    var heldLabels: [String] { rows.filter { $0.state == .held }.map(\.label) }
    var failedLabels: [String] { rows.filter { $0.state == .failed }.map(\.label) }

    /// One row per label that is enrolled and installed, has a store, or is listed in
    /// RollbackHold, sorted by label. Takes plain values rather than Preferences, which
    /// is main-actor isolated in the app targets; see `Preferences.rollbackStatusReport`.
    static func build(holdList: [String], capMB: Int, isEnrolled: (String) -> Bool,
                      discoveredPlists: [String: [String: Any]]) -> RollbackStatusReport {
        let holdSet = Set(holdList)
        var labels = Set(discoveredPlists.keys.filter(isEnrolled))
        labels.formUnion(RollbackStore.labels())
        labels.formUnion(holdSet)
        let rows = labels.sorted().map { label in
            RollbackStatusRow.make(label: label, plist: discoveredPlists[label],
                                   manifest: RollbackStore.manifest(for: label),
                                   enrolled: isEnrolled(label),
                                   inHoldList: holdSet.contains(label))
        }
        return RollbackStatusReport(rows: rows,
                                    storeBytes: rows.reduce(0) { $0 + $1.storeBytes },
                                    capMB: capMB)
    }

    /// Every discovered plist, keyed by label, for callers without them at hand.
    static func loadDiscoveredPlists() -> [String: [String: Any]] {
        var plists: [String: [String: Any]] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: AppConstants.patcherDiscoveredFolderURL, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "plist" {
            if let data = try? Data(contentsOf: file),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                plists[file.deletingPathExtension().lastPathComponent] = dict
            }
        }
        return plists
    }

    /// Totals for summaries and status output.
    func totalsObject() -> [String: Any] {
        [
            "enrolled":     enrolledCount,
            "ready":        readyLabels.count,
            "held":         heldLabels.count,
            "failed":       failedLabels.count,
            "storeBytes":   storeBytes,
            "maxCacheMB":   capMB,
            "heldLabels":   heldLabels,
            "readyLabels":  readyLabels,
        ]
    }
}

extension Preferences {
    /// The rollback status report for these preferences. Reads the discovered plists
    /// when none are given.
    func rollbackStatusReport(discoveredPlists: [String: [String: Any]]? = nil) -> RollbackStatusReport {
        RollbackStatusReport.build(holdList: rollbackHoldConfigured, capMB: rollbackMaxCacheMB,
                                   isEnrolled: { isRollbackEnrolled($0) },
                                   discoveredPlists: discoveredPlists ?? RollbackStatusReport.loadDiscoveredPlists())
    }
}
