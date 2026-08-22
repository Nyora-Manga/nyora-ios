import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup file and restore flow", .serialized)
struct NyoraBackupFileFlowTests {
    @Test("The file boundary accepts only nyorabk and preserves the exact buffered bytes")
    func rawArchiveOnly() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let bytes = try NyoraBackupCodec.encode(try snapshot(archiveID: firstArchiveID))
        let input = harness.root.appendingPathComponent("picked.nyorabk")
        try bytes.write(to: input)
        let manager = BackupManager(
            directory: harness.backups,
            operations: harness.operations,
            now: { fixedDate },
            archiveID: { firstArchiveID }
        )

        let imported = try await manager.bufferImport(from: input)

        #expect(imported.bytes == bytes)
        #expect(try Data(contentsOf: imported.url) == bytes)
        #expect(imported.url.pathExtension == "nyorabk")

        let retired = harness.root.appendingPathComponent("retired.aib")
        try bytes.write(to: retired)
        await #expect(throws: BackupManager.FileError.unsupportedExtension) {
            try await manager.bufferImport(from: retired)
        }
    }

    @Test("Preview defaults to merge and apply cannot run before that preview")
    func mergePreviewBeforeApply() async throws {
        let recorder = Recorder()
        let session = NyoraBackupRestoreSession(
            operations: operations(recorder: recorder),
            observedAt: { timestamp }
        )
        let bytes = Data([0x50, 0x4b, 0x03, 0x04])

        await #expect(throws: NyoraBackupRestoreSession.FlowError.previewRequired) {
            try await session.apply(confirmReplace: false)
        }
        let preview = try await session.preview(bytes: bytes)
        let applied = try await session.apply(confirmReplace: false)

        #expect(preview.mode == .merge)
        #expect(applied.mode == .merge)
        #expect(await recorder.events == ["plan:merge", "apply:merge"])
        #expect(await recorder.plannedBytes.single == bytes)
        #expect(await recorder.appliedBytes.single == bytes)
    }

    @Test("Replace re-plans the immutable archive and requires explicit confirmation")
    func replaceConfirmationAndReplan() async throws {
        let recorder = Recorder()
        let session = NyoraBackupRestoreSession(
            operations: operations(recorder: recorder),
            observedAt: { timestamp }
        )
        let bytes = Data([1, 2, 3, 4])
        _ = try await session.preview(bytes: bytes)

        let replacement = try await session.select(mode: .replace)
        await #expect(throws: NyoraBackupRestoreSession.FlowError.replaceConfirmationRequired) {
            try await session.apply(confirmReplace: false)
        }
        let applied = try await session.apply(confirmReplace: true)

        #expect(replacement.mode == .replace)
        #expect(applied.mode == .replace)
        #expect(await recorder.events == ["plan:merge", "plan:replace", "apply:replace"])
        #expect(await recorder.plannedBytes == [bytes, bytes])
        #expect(await recorder.appliedBytes == [bytes])
    }

    @Test("A stale preview response cannot replace the newest buffered archive")
    func stalePreviewIsDiscarded() async throws {
        let gate = Gate()
        let first = Data([1])
        let second = Data([2])
        let operations = NyoraBackupOperations(
            export: { _, _ in throw TestError.unused },
            plan: { bytes, mode, _ in
                if bytes == first { await gate.park() }
                return plan(archiveID: bytes == first ? firstArchiveID : secondArchiveID, mode: mode)
            },
            apply: { _, _, _ in throw TestError.unused }
        )
        let session = NyoraBackupRestoreSession(operations: operations, observedAt: { timestamp })

        let staleTask = Task { try await session.preview(bytes: first) }
        await gate.waitUntilParked()
        let newest = try await session.preview(bytes: second)
        await gate.release()
        await #expect(throws: NyoraBackupRestoreSession.FlowError.staleOperation) {
            try await staleTask.value
        }

        let state = await session.state
        #expect(newest.archiveID == secondArchiveID)
        #expect(state.bufferedBytes == second)
        #expect(state.plan?.archiveID == secondArchiveID)
    }

    @Test("Automatic backup always exports one full portable snapshot")
    func automaticBackupIsFullSnapshot() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        let manager = BackupManager(
            directory: harness.backups,
            operations: harness.operations,
            now: { fixedDate },
            archiveID: { firstArchiveID }
        )

        let file = try await manager.createBackup(automatic: true)

        #expect(file.url.pathExtension == "nyorabk")
        #expect(file.url.lastPathComponent.hasPrefix("nyora_auto_"))
        #expect(await harness.recorder.events == ["export"])
        #expect(try NyoraBackupCodec.decode(file.bytes).archiveID == firstArchiveID)
    }

    @Test("Bookmark portable identities survive publication and absent locals are pruned")
    func bookmarkIdentityRoundTrip() {
        var identities = NyoraBookmarkPortableIdentityMap()
        identities.bind(portableID: secondArchiveID, localID: "data:mangadex|manga|chapter|4")

        #expect(identities.identifier(for: "data:mangadex|manga|chapter|4") == secondArchiveID)
        let allocated = identities.identifier(for: "data:mangadex|manga|chapter|5")
        #expect(UUID(uuidString: allocated) != nil)
        #expect(identities.identifier(for: "data:mangadex|manga|chapter|5") == allocated)

        identities.retain(localIDs: ["data:mangadex|manga|chapter|5"])
        #expect(identities.portableID(for: "data:mangadex|manga|chapter|4") == nil)
        #expect(identities.portableID(for: "data:mangadex|manga|chapter|5") == allocated)
    }

    @Test("Publishing portable bookmarks never removes local-only bookmarks")
    func bookmarkPublicationBoundary() {
        let portable = NyoraBookmark(
            sourceId: "data:mangadex",
            mangaId: "manga",
            mangaTitle: "Portable",
            mangaCover: nil,
            chapterId: "chapter",
            chapterTitle: "Chapter",
            page: 3,
            note: nil,
            imageUrl: nil,
            createdAt: fixedDate
        )
        let local = NyoraBookmark(
            sourceId: "LOCAL",
            mangaId: "local",
            mangaTitle: "Local",
            mangaCover: nil,
            chapterId: "chapter",
            chapterTitle: "Chapter",
            page: 1,
            note: nil,
            imageUrl: nil,
            createdAt: fixedDate
        )

        #expect(NyoraApplicationBookmarkSink.portableIDsToReplace(in: [portable, local]) == [portable.id])
    }
}

private enum TestError: Error { case unused }

private actor Recorder {
    var events: [String] = []
    var plannedBytes: [Data] = []
    var appliedBytes: [Data] = []

    func recordPlan(_ bytes: Data, mode: NyoraRestoreMode) {
        events.append("plan:\(mode.rawValue)")
        plannedBytes.append(bytes)
    }

    func recordApply(_ bytes: Data, mode: NyoraRestoreMode) {
        events.append("apply:\(mode.rawValue)")
        appliedBytes.append(bytes)
    }

    func recordExport() { events.append("export") }
}

private actor Gate {
    private var parked = false
    private var parkingWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func park() async {
        parked = true
        let waiters = parkingWaiters
        parkingWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilParked() async {
        if parked { return }
        await withCheckedContinuation { continuation in
            parkingWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private final class Harness: @unchecked Sendable {
    let root: URL
    let backups: URL
    let recorder = Recorder()
    let operations: NyoraBackupOperations

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nyora-backup-flow-\(UUID().uuidString)", isDirectory: true)
        backups = root.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recorder = recorder
        operations = NyoraBackupOperations(
            export: { archiveID, _ in
                await recorder.recordExport()
                let snapshot = try snapshot(archiveID: archiveID)
                return .init(bytes: try NyoraBackupCodec.encode(snapshot), snapshot: snapshot)
            },
            plan: { bytes, mode, _ in
                await recorder.recordPlan(bytes, mode: mode)
                return plan(archiveID: firstArchiveID, mode: mode)
            },
            apply: { bytes, mode, _ in
                await recorder.recordApply(bytes, mode: mode)
                return plan(archiveID: firstArchiveID, mode: mode)
            }
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func operations(recorder: Recorder) -> NyoraBackupOperations {
    NyoraBackupOperations(
        export: { _, _ in throw TestError.unused },
        plan: { bytes, mode, _ in
            await recorder.recordPlan(bytes, mode: mode)
            return plan(archiveID: firstArchiveID, mode: mode)
        },
        apply: { bytes, mode, _ in
            await recorder.recordApply(bytes, mode: mode)
            return plan(archiveID: firstArchiveID, mode: mode)
        }
    )
}

private func plan(archiveID: String, mode: NyoraRestoreMode) -> NyoraRestorePlan {
    .init(
        mode: mode,
        archiveID: archiveID,
        createdAt: timestamp,
        platform: "ios",
        sections: ["manga": .init(additions: 1)],
        unresolvedSources: [],
        omissions: ["localManga": 0],
        warnings: [],
        preview: try! snapshot(archiveID: archiveID)
    )
}

private func snapshot(archiveID: String) throws -> NyoraBackupSnapshot {
    .init(
        archiveID: archiveID,
        createdAt: timestamp,
        appVersion: "1.0",
        platform: "ios"
    )
}

private let firstArchiveID = "11111111-1111-4111-8111-111111111111"
private let secondArchiveID = "22222222-2222-4222-8222-222222222222"
private let timestamp = "2026-08-22T00:00:00.000Z"
private let fixedDate = Date(timeIntervalSince1970: 1_776_988_800)

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}
