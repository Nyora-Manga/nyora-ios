import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup restore view lifecycle", .serialized)
@MainActor
struct NyoraBackupRestoreViewModelTests {
    @Test("The owned model keeps one restore session from preview through mode changes")
    func sessionSurvivesViewUpdates() async {
        let bytes = Data([0x50, 0x4b, 0x03, 0x04])
        let recorder = PlanRecorder()
        let model = NyoraBackupRestoreViewModel(
            bytes: bytes,
            session: NyoraBackupRestoreSession(
                operations: operations(recorder: recorder),
                observedAt: { timestamp }
            )
        )

        await model.preview()
        await model.replan(mode: .replace)

        #expect(model.plan?.mode == .replace)
        #expect(model.errorMessage == nil)
        #expect(await recorder.plannedBytes == [bytes, bytes])
    }

    @Test("A stale preview always releases the busy state")
    func stalePreviewClearsBusy() async {
        let model = NyoraBackupRestoreViewModel(
            bytes: Data([1]),
            session: NyoraBackupRestoreSession(
                operations: staleOperations(staleMode: .merge),
                observedAt: { timestamp }
            )
        )

        await model.preview()

        #expect(model.busy == false)
        #expect(model.errorMessage == nil)
    }

    @Test("A stale mode re-plan always releases the busy state")
    func staleReplanClearsBusy() async {
        let model = NyoraBackupRestoreViewModel(
            bytes: Data([2]),
            session: NyoraBackupRestoreSession(
                operations: staleOperations(staleMode: .replace),
                observedAt: { timestamp }
            )
        )
        await model.preview()

        await model.replan(mode: .replace)

        #expect(model.busy == false)
        #expect(model.errorMessage == nil)
    }

    @Test("Cancellation does not surface as restore failure")
    func cancellationIsSilent() async {
        let model = NyoraBackupRestoreViewModel(
            bytes: Data([3]),
            session: NyoraBackupRestoreSession(
                operations: cancellingOperations(),
                observedAt: { timestamp }
            )
        )
        await model.preview()

        let task = Task { await model.apply(confirmReplace: false) }
        task.cancel()
        _ = await task.value
        model.cancel()

        #expect(model.busy == false)
        #expect(model.errorMessage == nil)
    }
}

private actor PlanRecorder {
    private(set) var plannedBytes: [Data] = []

    func record(_ bytes: Data) {
        plannedBytes.append(bytes)
    }
}

private func operations(recorder: PlanRecorder) -> NyoraBackupOperations {
    NyoraBackupOperations(
        export: { _, _ in throw ViewModelTestError.unused },
        plan: { bytes, mode, _ in
            await recorder.record(bytes)
            return restorePlan(mode: mode)
        },
        apply: { _, _, _ in throw ViewModelTestError.unused }
    )
}

private func staleOperations(staleMode: NyoraRestoreMode) -> NyoraBackupOperations {
    NyoraBackupOperations(
        export: { _, _ in throw ViewModelTestError.unused },
        plan: { _, mode, _ in
            if mode == staleMode { throw NyoraBackupRestoreSession.FlowError.staleOperation }
            return restorePlan(mode: mode)
        },
        apply: { _, _, _ in throw ViewModelTestError.unused }
    )
}

private func cancellingOperations() -> NyoraBackupOperations {
    NyoraBackupOperations(
        export: { _, _ in throw ViewModelTestError.unused },
        plan: { _, mode, _ in restorePlan(mode: mode) },
        apply: { _, _, _ in
            try Task.checkCancellation()
            throw CancellationError()
        }
    )
}

private func restorePlan(mode: NyoraRestoreMode) -> NyoraRestorePlan {
    .init(
        mode: mode,
        archiveID: archiveID,
        createdAt: timestamp,
        platform: "ios",
        sections: [:],
        unresolvedSources: [],
        omissions: [:],
        warnings: [],
        preview: .init(
            archiveID: archiveID,
            createdAt: timestamp,
            appVersion: "test",
            platform: "ios"
        )
    )
}

private enum ViewModelTestError: Error { case unused }

private let archiveID = "11111111-1111-4111-8111-111111111111"
private let timestamp = "2026-08-22T00:00:00.000Z"
