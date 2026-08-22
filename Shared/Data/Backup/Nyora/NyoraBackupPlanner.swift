import Foundation

enum NyoraRestoreMode: String, Codable, Equatable, Sendable {
    case merge
    case replace
}

struct NyoraRestoreSectionPlan: Codable, Equatable, Sendable {
    var additions: Int = 0
    var updates: Int = 0
    var deletions: Int = 0
    var unchanged: Int = 0
}

struct NyoraRestorePlan: Equatable, Sendable {
    var mode: NyoraRestoreMode
    var archiveID: String
    var createdAt: String
    var platform: String
    var sections: [String: NyoraRestoreSectionPlan]
    var unresolvedSources: [String]
    var omissions: [String: Int]
    var warnings: [String]
    var preview: NyoraBackupSnapshot
}

enum NyoraBackupPlanner {
    static func plan(
        current: NyoraBackupSnapshot,
        incoming: NyoraBackupSnapshot,
        mode: NyoraRestoreMode = .merge,
        availableSourceIDs: Set<String>
    ) throws -> NyoraRestorePlan {
        let target: NyoraBackupSnapshot
        switch mode {
            case .merge:
                target = merge(current: current, incoming: incoming)
            case .replace:
                target = incoming
        }
        _ = try NyoraBackupCodec.encode(target)
        let sections: [String: NyoraRestoreSectionPlan] = [
            "sources": counts(current.sources, target.sources, id: \.id, deletedAt: \.deletedAt),
            "categories": counts(current.categories, target.categories, id: \.id, deletedAt: \.deletedAt),
            "preferences": counts(current.preferences, target.preferences, id: \.id, deletedAt: \.deletedAt),
            "manga": counts(current.manga, target.manga, id: \.id, deletedAt: \.deletedAt),
            "chapters": counts(current.chapters, target.chapters, id: \.id, deletedAt: \.deletedAt),
            "library": counts(current.library, target.library, id: \.id, deletedAt: \.deletedAt),
            "history": counts(current.history, target.history, id: \.id, deletedAt: \.deletedAt),
            "bookmarks": counts(current.bookmarks, target.bookmarks, id: \.id, deletedAt: \.deletedAt),
            "tracking": counts(current.tracking, target.tracking, id: \.id, deletedAt: \.deletedAt),
        ]
        let unresolved = target.sources
            .filter { $0.deletedAt == nil && !availableSourceIDs.contains($0.id) }
            .map(\.id)
            .sorted()
        return .init(
            mode: mode,
            archiveID: incoming.archiveID,
            createdAt: incoming.createdAt,
            platform: incoming.platform,
            sections: sections,
            unresolvedSources: unresolved,
            omissions: incoming.omissions,
            warnings: unresolved.isEmpty ? [] : [
                "Some sources are valid but unavailable in the current catalogue; their data will be retained.",
            ],
            preview: target
        )
    }

    private static func merge(
        current: NyoraBackupSnapshot,
        incoming: NyoraBackupSnapshot
    ) -> NyoraBackupSnapshot {
        var result = incoming
        result.sources = mergeRows(current.sources, incoming.sources, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.categories = mergeRows(current.categories, incoming.categories, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.preferences = mergeRows(current.preferences, incoming.preferences, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.manga = mergeRows(current.manga, incoming.manga, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.chapters = mergeRows(current.chapters, incoming.chapters, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.library = mergeRows(current.library, incoming.library, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.history = mergeRows(current.history, incoming.history, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.bookmarks = mergeRows(current.bookmarks, incoming.bookmarks, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        result.tracking = mergeRows(current.tracking, incoming.tracking, currentArchiveID: current.archiveID, incomingArchiveID: incoming.archiveID, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt)
        return result
    }

    private static func mergeRows<T>(
        _ current: [T],
        _ incoming: [T],
        currentArchiveID: String,
        incomingArchiveID: String,
        id: KeyPath<T, String>,
        updatedAt: KeyPath<T, String>,
        deletedAt: KeyPath<T, String?>
    ) -> [T] {
        let local = Dictionary(uniqueKeysWithValues: current.map { ($0[keyPath: id], $0) })
        let remote = Dictionary(uniqueKeysWithValues: incoming.map { ($0[keyPath: id], $0) })
        return Set(local.keys).union(remote.keys).sorted().map { key in
            guard let left = local[key] else { return remote[key]! }
            guard let right = remote[key] else { return left }
            let leftClock = effectiveClock(left[keyPath: updatedAt], left[keyPath: deletedAt])
            let rightClock = effectiveClock(right[keyPath: updatedAt], right[keyPath: deletedAt])
            if rightClock > leftClock { return right }
            if rightClock < leftClock { return left }
            return incomingArchiveID > currentArchiveID ? right : left
        }
    }

    private static func counts<T: Equatable>(
        _ before: [T],
        _ after: [T],
        id: KeyPath<T, String>,
        deletedAt: KeyPath<T, String?>
    ) -> NyoraRestoreSectionPlan {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0[keyPath: id], $0) })
        let new = Dictionary(uniqueKeysWithValues: after.map { ($0[keyPath: id], $0) })
        var result = NyoraRestoreSectionPlan()
        for key in Set(old.keys).union(new.keys) {
            let left = old[key]
            let right = new[key]
            if right == nil {
                result.deletions += 1
            } else if left == nil, right![keyPath: deletedAt] != nil {
                result.deletions += 1
            } else if left == nil {
                result.additions += 1
            } else if left == right {
                result.unchanged += 1
            } else if right![keyPath: deletedAt] != nil, left![keyPath: deletedAt] == nil {
                result.deletions += 1
            } else {
                result.updates += 1
            }
        }
        return result
    }

    private static func effectiveClock(_ updatedAt: String, _ deletedAt: String?) -> String {
        max(updatedAt, deletedAt ?? "")
    }
}
