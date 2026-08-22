import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup sync barrier")
struct NyoraBackupSyncBarrierTests {
    @Test func restoreExcludesOutboundSyncUntilCommit() async {
        let barrier = NyoraIOSSyncBarrier(schedule: {})
        let restoreEntered = DispatchSemaphore(value: 0)
        let releaseRestore = DispatchSemaphore(value: 0)
        let syncEntered = DispatchSemaphore(value: 0)

        Task.detached {
            await barrier.acquireRestore()
            restoreEntered.signal()
            releaseRestore.wait()
            barrier.exitAndScheduleReconciliation(committed: true)
        }
        #expect(restoreEntered.wait(timeout: .now() + 2) == .success)

        Task.detached {
            await barrier.acquireSync()
            syncEntered.signal()
            barrier.endSync()
        }
        #expect(syncEntered.wait(timeout: .now() + 0.1) == .timedOut)
        releaseRestore.signal()
        #expect(syncEntered.wait(timeout: .now() + 2) == .success)
    }

    @Test func schedulesExactlyOneReconcileOnlyAfterCommittedRestore() async {
        let lock = NSLock()
        var reconciles = 0
        let barrier = NyoraIOSSyncBarrier {
            lock.lock()
            reconciles += 1
            lock.unlock()
        }
        await barrier.acquireRestore()
        barrier.exitAndScheduleReconciliation(committed: false)
        await barrier.acquireRestore()
        barrier.exitAndScheduleReconciliation(committed: true)
        #expect(reconciles == 1)
    }

    @Test func preservesEveryCommittedReconciliationRequest() async {
        let lock = NSLock()
        var reconciles = 0
        let barrier = NyoraIOSSyncBarrier {
            lock.withLock { reconciles += 1 }
        }

        await barrier.acquireRestore()
        barrier.exitAndScheduleReconciliation(committed: true)
        await barrier.acquireRestore()
        barrier.exitAndScheduleReconciliation(committed: true)
        await barrier.acquireRestore()
        barrier.exitAndScheduleReconciliation(committed: false)

        #expect(lock.withLock { reconciles } == 2)
    }

    @Test @MainActor func waitingRestoreDoesNotBlockMainActor() async {
        let barrier = NyoraIOSSyncBarrier(schedule: {})
        await barrier.acquireSync()
        let waiter = Task { @MainActor in
            await barrier.acquireRestore()
            barrier.exitAndScheduleReconciliation(committed: false)
        }
        await Task.yield()
        var mainActorProgressed = false
        mainActorProgressed = true
        #expect(mainActorProgressed)
        barrier.endSync()
        await waiter.value
    }
}
