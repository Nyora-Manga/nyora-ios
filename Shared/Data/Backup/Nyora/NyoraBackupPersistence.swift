import CoreData
import Foundation

protocol NyoraBackupBookmarkSink {
    func snapshot() -> [NyoraBackupBookmark]
    func publish(_ rows: [NyoraBackupBookmark])
}

protocol NyoraBackupSyncBarrier {
    func enter()
    func observeMutation(in context: NSManagedObjectContext)
    func exit(committed: Bool)
    func scheduleReconciliation()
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
