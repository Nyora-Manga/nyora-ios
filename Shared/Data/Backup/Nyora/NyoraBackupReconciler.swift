import Foundation

enum NyoraBackupReconciler {
    enum Error: Swift.Error, Equatable {
        case invalidBaseline
    }

    static func reconcile(
        durable: NyoraBackupSnapshot,
        live: NyoraBackupSnapshot,
        baseline: NyoraBackupSnapshot,
        observedAt: String
    ) throws -> NyoraBackupSnapshot {
        var result = durable
        result.sources = try overlay(
            durable.sources, live.sources, baseline.sources,
            id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt,
            merge: { saved, live, clock in
                var row = live
                row.preferences = saved?.preferences ?? live.preferences
                row.updatedAt = clock
                return row
            },
            observe: { row, clock in var row = row; row.updatedAt = clock; return row },
            tombstone: { row, clock in var row = row; row.deletedAt = clock; return row },
            observedAt: observedAt
        )
        result.categories = try simpleOverlay(durable.categories, live.categories, baseline.categories, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt, observedAt: observedAt)
        result.preferences = try simpleOverlay(durable.preferences, live.preferences, baseline.preferences, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt, observedAt: observedAt)
        result.manga = try overlay(
            durable.manga, live.manga, baseline.manga,
            id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt,
            merge: { saved, live, clock in
                var row = live
                row.description = live.description ?? saved?.description
                row.author = live.author ?? saved?.author
                row.artist = live.artist ?? saved?.artist
                row.genres = live.genres.isEmpty ? saved?.genres ?? [] : live.genres
                row.coverURL = live.coverURL ?? saved?.coverURL
                row.updatedAt = clock
                return row
            },
            observe: { row, clock in var row = row; row.updatedAt = clock; return row },
            tombstone: { row, clock in var row = row; row.deletedAt = clock; return row },
            observedAt: observedAt
        )
        result.chapters = try overlay(
            durable.chapters, live.chapters, baseline.chapters,
            id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt,
            merge: { saved, live, clock in
                var row = live
                row.uploadedAt = live.uploadedAt ?? saved?.uploadedAt
                row.updatedAt = clock
                return row
            },
            observe: { row, clock in var row = row; row.updatedAt = clock; return row },
            tombstone: { row, clock in var row = row; row.deletedAt = clock; return row },
            observedAt: observedAt
        )
        result.library = try overlay(
            durable.library, live.library, baseline.library,
            id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt,
            merge: { saved, live, clock in
                var row = live
                row.updatePolicy = live.updatePolicy ?? saved?.updatePolicy
                row.updatedAt = clock
                return row
            },
            observe: { row, clock in var row = row; row.updatedAt = clock; return row },
            tombstone: { row, clock in var row = row; row.deletedAt = clock; return row },
            observedAt: observedAt
        )
        result.history = try overlay(
            durable.history, live.history, baseline.history,
            id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt,
            merge: { saved, live, clock in
                var row = live
                row.readDurationSeconds = live.readDurationSeconds ?? saved?.readDurationSeconds
                row.updatedAt = clock
                return row
            },
            observe: { row, clock in var row = row; row.updatedAt = clock; return row },
            tombstone: { row, clock in var row = row; row.deletedAt = clock; return row },
            observedAt: observedAt
        )
        result.bookmarks = try simpleOverlay(durable.bookmarks, live.bookmarks, baseline.bookmarks, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt, observedAt: observedAt)
        result.tracking = try simpleOverlay(durable.tracking, live.tracking, baseline.tracking, id: \.id, updatedAt: \.updatedAt, deletedAt: \.deletedAt, observedAt: observedAt)
        _ = try NyoraBackupCodec.encode(result)
        return result
    }

    private static func simpleOverlay<T: Equatable>(
        _ durable: [T],
        _ live: [T],
        _ baseline: [T],
        id: KeyPath<T, String>,
        updatedAt: WritableKeyPath<T, String>,
        deletedAt: WritableKeyPath<T, String?>,
        observedAt: String
    ) throws -> [T] {
        try overlay(
            durable, live, baseline,
            id: id, updatedAt: updatedAt, deletedAt: deletedAt,
            merge: { _, row, clock in var row = row; row[keyPath: updatedAt] = clock; return row },
            observe: { row, clock in var row = row; row[keyPath: updatedAt] = clock; return row },
            tombstone: { row, clock in var row = row; row[keyPath: deletedAt] = clock; return row },
            observedAt: observedAt
        )
    }

    private static func overlay<T: Equatable>(
        _ durable: [T],
        _ live: [T],
        _ baseline: [T],
        id: KeyPath<T, String>,
        updatedAt: KeyPath<T, String>,
        deletedAt: KeyPath<T, String?>,
        merge: (T?, T, String) -> T,
        observe: (T, String) -> T,
        tombstone: (T, String) -> T,
        observedAt: String
    ) throws -> [T] {
        let saved = Dictionary(uniqueKeysWithValues: durable.map { ($0[keyPath: id], $0) })
        let current = Dictionary(uniqueKeysWithValues: live.map { ($0[keyPath: id], $0) })
        let materialized = Dictionary(uniqueKeysWithValues: baseline.map { ($0[keyPath: id], $0) })
        return try Set(saved.keys).union(current.keys).union(materialized.keys).sorted().map { key in
            let previous = saved[key]
            let liveRow = current[key]
            let baselineRow = materialized[key]
            if previous == nil {
                guard let liveRow else { throw Error.invalidBaseline }
                return observe(liveRow, observedClock(liveRow[keyPath: updatedAt], liveRow[keyPath: deletedAt], observedAt))
            }
            if liveRow == baselineRow { return previous! }
            if liveRow == nil, baselineRow != nil {
                return tombstone(previous!, max(effectiveClock(previous![keyPath: updatedAt], previous![keyPath: deletedAt]), observedAt))
            }
            guard let liveRow else { return previous! }
            if baselineRow != nil {
                return merge(previous, liveRow, observedClock(liveRow[keyPath: updatedAt], liveRow[keyPath: deletedAt], observedAt))
            }
            if effectiveClock(liveRow[keyPath: updatedAt], liveRow[keyPath: deletedAt])
                > effectiveClock(previous![keyPath: updatedAt], previous![keyPath: deletedAt]) {
                return merge(previous, liveRow, observedClock(liveRow[keyPath: updatedAt], liveRow[keyPath: deletedAt], observedAt))
            }
            return previous!
        }
    }

    private static func effectiveClock(_ updatedAt: String, _ deletedAt: String?) -> String {
        max(updatedAt, deletedAt ?? "")
    }

    private static func observedClock(_ updatedAt: String, _ deletedAt: String?, _ observedAt: String) -> String {
        max(effectiveClock(updatedAt, deletedAt), observedAt)
    }
}
