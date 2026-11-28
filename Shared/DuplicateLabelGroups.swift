//
//  DuplicateLabelGroups.swift
//  Shared
//
//  Duplicate Installomator label groups: parsing and selection. Shared so patcher
//  (IgnoreDuplicateLabels) and Available Software (default catalog) pick the same label.
//

import Foundation

/// Groups of Installomator labels that manage the same app, from the hosted
/// `LabelLists/duplicate-labels.json`. With `IgnoreDuplicateLabels` on, each group keeps
/// one label (its preferred label, or the members listed in `RequiredLabels`) and the
/// other members are ignored. Downloading and caching the list lives in patcher.
nonisolated enum DuplicateLabels {

    struct Group: Equatable {
        let id:        String
        let preferred: String
        let members:   [String]
    }

    struct Selection: Equatable {
        /// Labels to add to the ignored patterns.
        var ignored: [String] = []
        /// One log line per group that didn't simply keep its preferred label.
        var notes:   [String] = []
    }

    // MARK: - Selection

    /// The labels to ignore so that each group keeps one label.
    ///
    /// - Only members present in `allLabels` count; a group with fewer than two of them
    ///   has nothing to collapse.
    /// - Required members replace the preferred label. Every required member is kept:
    ///   requiring two members of a group is an explicit choice.
    /// - The preferred label follows `PreferPkgLabels` when the group also has its pkg
    ///   or non-pkg counterpart (e.g. `firefoxpkg` becomes `firefox` when it's false).
    /// - A group whose preferred label isn't available is left alone rather than ignoring
    ///   every member.
    static func selection(groups: [Group], allLabels: Set<String>, required: Set<String>,
                          preferPkgLabels: Bool) -> Selection {
        var result = Selection()
        for group in groups {
            let present = group.members.filter(allLabels.contains)
            guard present.count > 1 else { continue }

            let keep: [String]
            let requiredMembers = present.filter(required.contains)
            if !requiredMembers.isEmpty {
                keep = requiredMembers
                if !requiredMembers.contains(group.preferred) {
                    result.notes.append("⭐ \(group.id): required \(requiredMembers.joined(separator: ", ")) replaces preferred \(group.preferred)")
                }
            } else {
                let preferred = pkgAdjusted(group.preferred, present: Set(present), preferPkgLabels: preferPkgLabels)
                guard present.contains(preferred) else {
                    result.notes.append("⚠️ \(group.id): preferred label \(preferred) isn't available — group left as is")
                    continue
                }
                if preferred != group.preferred {
                    result.notes.append("📦 \(group.id): keeping \(preferred) instead of \(group.preferred) (PreferPkgLabels)")
                }
                keep = [preferred]
            }
            result.ignored.append(contentsOf: present.filter { !keep.contains($0) })
        }
        return result
    }

    private static func pkgAdjusted(_ label: String, present: Set<String>, preferPkgLabels: Bool) -> String {
        let suffix = "pkg"
        if preferPkgLabels {
            let pkg = label + suffix
            return present.contains(pkg) ? pkg : label
        }
        guard label.count > suffix.count, label.hasSuffix(suffix) else { return label }
        let base = String(label.dropLast(suffix.count))
        return present.contains(base) ? base : label
    }

    // MARK: - Parsing

    /// Groups from a `duplicate-labels.json` document, or nil when it isn't a schema 1
    /// document. Malformed groups (no id, preferred not a member) are skipped.
    static func parse(_ data: Data) -> [Group]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["schemaVersion"] as? Int == 1,
              let items = object["groups"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let preferred = item["preferred"] as? String,
                  let members = item["members"] as? [String],
                  members.contains(preferred) else { return nil }
            return Group(id: id, preferred: preferred, members: members)
        }
    }

    /// Groups from patcher's cached download of the list, or from the built-in copy when
    /// no usable cache exists. Reads only — never downloads.
    static func cachedOrBuiltInGroups() -> [Group] {
        if let data = try? Data(contentsOf: AppConstants.duplicateLabelsCacheFileURL),
           let groups = parse(data) {
            return groups
        }
        return parse(Data(DuplicateLabelsSnapshot.json.utf8)) ?? []
    }
}
