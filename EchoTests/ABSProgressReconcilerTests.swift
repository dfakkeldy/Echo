// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

@Suite struct ABSProgressReconcilerTests {
    @Test func incompleteRestoreHasNoLocalPositionToPush() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 0, localUpdatedAt: 2000, remoteTime: nil, remoteUpdatedAt: nil,
                localPositionTrusted: false) == .noop)
        #expect(
            ABSProgressReconciler.decide(
                localTime: 0, localUpdatedAt: 2000, remoteTime: 3, remoteUpdatedAt: 1000,
                localPositionTrusted: false) == .seekLocalTo(3))
    }

    @Test func staleResponsesCanNeitherSeekNorPush() {
        let generation = UUID()
        let request = ABSProgressLoadIdentity(
            bookID: "A", serverID: "S1", itemID: "remote-A", generation: generation)
        let bookChanged = ABSProgressLoadIdentity(
            bookID: "B", serverID: "S1", itemID: "remote-A", generation: generation)
        let serverChanged = ABSProgressLoadIdentity(
            bookID: "A", serverID: "S2", itemID: "remote-A", generation: generation)
        let sameBookReloaded = ABSProgressLoadIdentity(
            bookID: "A", serverID: "S1", itemID: "remote-A", generation: UUID())

        for remoteStamp: Double in [1000, 3000] {
            func outcome(current: ABSProgressLoadIdentity?) -> ABSProgressDecision {
                ABSProgressReconciler.decideForLoad(
                    requested: request, current: current,
                    localTime: 20, localUpdatedAt: 2000, localPositionTrusted: true,
                    remoteTime: 100, remoteUpdatedAt: remoteStamp)
            }
            #expect(
                outcome(current: request) == (remoteStamp == 1000 ? .pushLocal : .seekLocalTo(100)))
            for current in [bookChanged, serverChanged, sameBookReloaded, nil] {
                #expect(outcome(current: current) == .noop)
            }
        }
    }

    @Test func noRemotePushesLocal() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: 5, remoteTime: nil, remoteUpdatedAt: nil)
                == .pushLocal)
    }
    @Test func remoteTimeWithoutTimestampPushesLocal() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: 5, remoteTime: 300, remoteUpdatedAt: nil)
                == .pushLocal)
    }
    @Test func remoteNewerAndDifferentSeeksLocal() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: 1000, remoteTime: 300, remoteUpdatedAt: 2000)
                == .seekLocalTo(300))
    }
    @Test func localNewerPushes() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 300, localUpdatedAt: 2000, remoteTime: 100, remoteUpdatedAt: 1000)
                == .pushLocal)
    }
    @Test func remoteNewerButCloseIsNoop() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: 1000, remoteTime: 102, remoteUpdatedAt: 2000)
                == .noop)
    }
    @Test func equalTimestampsNoop() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: 1000, remoteTime: 300, remoteUpdatedAt: 1000)
                == .noop)
    }
    @Test func noLocalStampTrustsRemote() {
        #expect(
            ABSProgressReconciler.decide(
                localTime: 100, localUpdatedAt: nil, remoteTime: 300, remoteUpdatedAt: 2000)
                == .seekLocalTo(300))
    }
}
