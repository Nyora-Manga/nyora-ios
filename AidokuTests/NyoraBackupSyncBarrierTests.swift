import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup sync barrier")
struct NyoraBackupSyncBarrierTests {
    @Test func restoreExcludesOutboundSyncUntilCommit() {
        let barrier = NyoraIOSSyncBarrier(schedule: {})
        let restoreEntered = DispatchSemaphore(value: 0)
        let releaseRestore = DispatchSemaphore(value: 0)
        let syncEntered = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            barrier.enter()
            restoreEntered.signal()
            releaseRestore.wait()
            barrier.exitAndScheduleReconciliation(committed: true)
        }
        #expect(restoreEntered.wait(timeout: .now() + 2) == .success)

        DispatchQueue.global().async {
            barrier.beginSync()
            syncEntered.signal()
            barrier.endSync()
        }
        #expect(syncEntered.wait(timeout: .now() + 0.1) == .timedOut)
        releaseRestore.signal()
        #expect(syncEntered.wait(timeout: .now() + 2) == .success)
    }

    @Test func schedulesExactlyOneReconcileOnlyAfterCommittedRestore() {
        let lock = NSLock()
        var reconciles = 0
        let barrier = NyoraIOSSyncBarrier {
            lock.lock()
            reconciles += 1
            lock.unlock()
        }
        barrier.enter()
        barrier.exitAndScheduleReconciliation(committed: false)
        barrier.enter()
        barrier.exitAndScheduleReconciliation(committed: true)
        #expect(reconciles == 1)
    }

    @Test func preservesEveryCommittedReconciliationRequest() {
        let lock = NSLock()
        var reconciles = 0
        let barrier = NyoraIOSSyncBarrier {
            lock.withLock { reconciles += 1 }
        }

        barrier.enter()
        barrier.exitAndScheduleReconciliation(committed: true)
        barrier.enter()
        barrier.exitAndScheduleReconciliation(committed: true)
        barrier.enter()
        barrier.exitAndScheduleReconciliation(committed: false)

        #expect(lock.withLock { reconciles } == 2)
    }
}
