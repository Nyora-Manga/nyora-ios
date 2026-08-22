import CoreData
import Foundation

struct NyoraBookmarkProjection: Equatable, Sendable {
    let rows: [NyoraBackupBookmark]
    let bindings: [String: String]
    let localIDs: Set<String>
}

struct NyoraBookmarkPublication: Equatable, Sendable {
    let rows: [NyoraBackupBookmark]
    let identityMap: [String: String]
    let replacingLocalIDs: Set<String>
}

protocol NyoraBackupBookmarkSink: AnyObject, Sendable {
    func snapshot(identityMap: [String: String]) -> NyoraBookmarkProjection
    func publish(_ publication: NyoraBookmarkPublication)
}

protocol NyoraBackupSyncBarrier {
    func acquireRestore() async
    func observeMutation(in context: NSManagedObjectContext)
    func exitAndScheduleReconciliation(committed: Bool)
}

enum NyoraBackupDate {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func parse(_ value: String) -> Date? {
        formatter.date(from: value)
    }

    static func string(_ date: Date) -> String {
        formatter.string(from: date)
    }
}

struct NyoraCoreDataDurableState {
    let archiveBytes: Data
    let baseline: NyoraBackupSnapshot
    let categoryMap: [String: String]
    let bookmarkMap: [String: String]
}
