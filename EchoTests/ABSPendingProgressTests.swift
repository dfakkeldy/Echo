// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

@Suite struct ABSPendingProgressTests {
    private struct StubNetworkError: Error {}

    /// Stub server recording the exact order every write was applied per `(serverID, account, itemID)`.
    private actor StubABSServer {
        struct AppliedWrite: Equatable, Sendable {
            let key: ABSPendingProgressKey
            let currentTime: Double
            let sequenceNumber: UInt64
        }

        private(set) var appliedWrites: [AppliedWrite] = []
        private(set) var latestPositionByKey: [ABSPendingProgressKey: Double] = [:]
        private var failuresRemainingByKey: [ABSPendingProgressKey: Int] = [:]
        private var remoteSnapshotByKey: [ABSPendingProgressKey: ABSRemoteProgressSnapshot] = [:]

        func setFailuresRemaining(_ count: Int, for key: ABSPendingProgressKey) {
            failuresRemainingByKey[key] = count
        }

        func setRemoteSnapshot(
            _ snapshot: ABSRemoteProgressSnapshot?, for key: ABSPendingProgressKey
        ) {
            remoteSnapshotByKey[key] = snapshot
        }

        func fetchRemote(for key: ABSPendingProgressKey) -> ABSRemoteProgressSnapshot? {
            if let explicit = remoteSnapshotByKey[key] {
                return explicit
            }
            return latestPositionByKey[key].map {
                ABSRemoteProgressSnapshot(currentTime: $0, updatedAtMs: 0)
            }
        }

        func apply(_ record: ABSPendingProgressRecord) throws {
            let remaining = failuresRemainingByKey[record.key] ?? 0
            if remaining > 0 {
                failuresRemainingByKey[record.key] = remaining - 1
                throw StubNetworkError()
            }
            appliedWrites.append(
                AppliedWrite(
                    key: record.key,
                    currentTime: record.currentTime,
                    sequenceNumber: record.sequenceNumber))
            latestPositionByKey[record.key] = record.currentTime
        }

        func appliedPositions(for key: ABSPendingProgressKey) -> [Double] {
            appliedWrites.filter { $0.key == key }.map(\.currentTime)
        }
    }

    private static func makeStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("echo-abs-pending-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("pending.json")
    }

    @Test func serialSenderCoalescesToNewestPositionAndEndsAtLatestCheckpoint() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let server = StubABSServer()
        let key = ABSPendingProgressKey(serverID: "s1", account: "dan", itemID: "book-1")

        // Hold the first in-flight PATCH while newer checkpoints arrive.
        let firstEntered = AsyncStream<Void>.makeStream()
        let releaseFirst = AsyncStream<Void>.makeStream()
        actor FirstGate {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let gate = FirstGate()

        let coordinator = ABSProgressPushCoordinator(
            store: store,
            sendPatch: { record in
                let call = await gate.next()
                if call == 1 {
                    firstEntered.continuation.yield(())
                    firstEntered.continuation.finish()
                    for await _ in releaseFirst.stream { break }
                }
                try await server.apply(record)
            })

        _ = await coordinator.enqueue(
            key: key, currentTime: 100, duration: 3600, isFinished: false, updatedAtMs: 1000)

        for await _ in firstEntered.stream { break }

        // Rapid newer checkpoints arrive while position 100 is in flight.
        _ = await coordinator.enqueue(
            key: key, currentTime: 150, duration: 3600, isFinished: false, updatedAtMs: 2000)
        _ = await coordinator.enqueue(
            key: key, currentTime: 225, duration: 3600, isFinished: false, updatedAtMs: 3000)
        _ = await coordinator.enqueue(
            key: key, currentTime: 300, duration: 3600, isFinished: false, updatedAtMs: 4000)

        releaseFirst.continuation.yield(())
        releaseFirst.continuation.finish()

        let result = await coordinator.flush(key: key)
        #expect(result == .pushed)
        #expect(await coordinator.pendingRecord(for: key) == nil)

        // Coalesced directly from 100 -> 300 (skipping 150 and 225), monotonic order, ending at 300.
        let positions = await server.appliedPositions(for: key)
        #expect(positions == [100, 300])
        #expect(await server.latestPositionByKey[key] == 300)
    }

    @Test func delayedOlderResponseNeverClearsNewerPendingRecord() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let key = ABSPendingProgressKey(serverID: "s1", account: "dan", itemID: "book-1")

        let first = try store.upsert(
            key: key, currentTime: 100, duration: 1000, isFinished: false, updatedAtMs: 1000
        ).get()
        let second = try store.upsert(
            key: key, currentTime: 250, duration: 1000, isFinished: false, updatedAtMs: 2000
        ).get()
        #expect(second.sequenceNumber > first.sequenceNumber)

        let coordinator = ABSProgressPushCoordinator(store: store, sendPatch: { _ in })

        // Delayed response for `first` arrives after `second` is already persisted.
        let clearedOlder = await coordinator.recordExternalCompletion(
            for: key, sequenceNumber: first.sequenceNumber)
        #expect(clearedOlder == false)
        #expect(store.record(for: key)?.currentTime == 250)
        #expect(store.record(for: key)?.sequenceNumber == second.sequenceNumber)

        // Completion for `second` clears the pending record cleanly.
        let clearedNewer = await coordinator.recordExternalCompletion(
            for: key, sequenceNumber: second.sequenceNumber)
        #expect(clearedNewer == true)
        #expect(store.record(for: key) == nil)
    }

    @Test func twoBooksAndTwoServersRetryAfterFailuresAndConvergeAcrossRelaunch() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        let bookA = ABSPendingProgressKey(serverID: "server-1", account: "alice", itemID: "item-A")
        let bookB = ABSPendingProgressKey(serverID: "server-1", account: "alice", itemID: "item-B")
        let bookC = ABSPendingProgressKey(serverID: "server-2", account: "bob", itemID: "item-C")

        let server = StubABSServer()
        // Fail twice for bookA (timeout/offline), once for bookB, once for bookC.
        await server.setFailuresRemaining(2, for: bookA)
        await server.setFailuresRemaining(1, for: bookB)
        await server.setFailuresRemaining(1, for: bookC)

        // Session 1: all three books fail initial push while offline.
        do {
            let store1 = ABSPendingProgressStore(fileURL: storeURL)
            let coord1 = ABSProgressPushCoordinator(
                store: store1,
                sendPatch: { try await server.apply($0) },
                fetchRemote: { await server.fetchRemote(for: $0) })

            #expect(
                await coord1.enqueueAndFlush(
                    key: bookA, currentTime: 120, duration: 1000, isFinished: false,
                    updatedAtMs: 1000) == .failed)
            #expect(
                await coord1.enqueueAndFlush(
                    key: bookB, currentTime: 450, duration: 1000, isFinished: false,
                    updatedAtMs: 1100) == .failed)
            #expect(
                await coord1.enqueueAndFlush(
                    key: bookC, currentTime: 780, duration: 2000, isFinished: false,
                    updatedAtMs: 1200) == .failed)

            // User advances bookA locally while still offline; newest position supersedes 120.
            _ = try store1.upsert(
                key: bookA, currentTime: 240, duration: 1000, isFinished: false, updatedAtMs: 2000
            ).get()
        }

        // Session 2 (simulated relaunch): fresh store & coordinator reload durable pending records.
        let store2 = ABSPendingProgressStore(fileURL: storeURL)
        #expect(store2.allRecords().count == 3)
        #expect(store2.record(for: bookA)?.currentTime == 240)
        #expect(store2.record(for: bookA)?.needsReconcile == true)

        let coord2 = ABSProgressPushCoordinator(
            store: store2,
            sendPatch: { try await server.apply($0) },
            fetchRemote: { await server.fetchRemote(for: $0) })

        // First retry on launch: bookB and bookC succeed; bookA still has 1 failure remaining.
        await coord2.retryPending()
        #expect(store2.record(for: bookB) == nil)
        #expect(store2.record(for: bookC) == nil)
        #expect(store2.record(for: bookA)?.currentTime == 240)

        // Second retry (next checkpoint): bookA succeeds and converges to 240.
        await coord2.retryPending()
        #expect(store2.allRecords().isEmpty)

        #expect(await server.latestPositionByKey[bookA] == 240)
        #expect(await server.latestPositionByKey[bookB] == 450)
        #expect(await server.latestPositionByKey[bookC] == 780)
    }

    @Test func serverNewerThanPendingRecordWinsReconciliationAndDiscardsStalePending() async throws
    {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let server = StubABSServer()
        let key = ABSPendingProgressKey(serverID: "s1", account: "dan", itemID: "book-reconcile")

        // Server already has newer progress from another device (600s @ t=5000).
        await server.setRemoteSnapshot(
            ABSRemoteProgressSnapshot(currentTime: 600, updatedAtMs: 5000), for: key)

        // Local pending record from an offline session is older (300s @ t=2000).
        _ = try store.upsert(
            key: key, currentTime: 300, duration: 2000, isFinished: false, updatedAtMs: 2000,
            needsReconcile: true
        ).get()

        actor WinnerRecorder {
            var events: [(ABSPendingProgressKey, Double)] = []
            func record(_ key: ABSPendingProgressKey, _ time: Double) {
                events.append((key, time))
            }
        }
        let recorder = WinnerRecorder()

        let coordinator = ABSProgressPushCoordinator(
            store: store,
            sendPatch: { try await server.apply($0) },
            fetchRemote: { await server.fetchRemote(for: $0) },
            onRemoteWon: { k, t in await recorder.record(k, t) })

        let outcome = await coordinator.flush(key: key)
        #expect(outcome == .remoteWon(600))
        #expect(store.record(for: key) == nil)
        // Server must NOT have been overwritten with the stale local 300s position.
        #expect(await server.appliedPositions(for: key).isEmpty)
        let winners = await recorder.events
        #expect(winners.count == 1)
        #expect(winners.first?.0 == key)
        #expect(winners.first?.1 == 600)
    }

    @Test func signOutDiscardsOnlySignedOutAccountPendingRecords() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let server = StubABSServer()

        let alice1 = ABSPendingProgressKey(serverID: "s1", account: "alice", itemID: "item-1")
        let alice2 = ABSPendingProgressKey(serverID: "s1", account: "alice", itemID: "item-2")
        let bob1 = ABSPendingProgressKey(serverID: "s2", account: "bob", itemID: "item-1")

        _ = try store.upsert(
            key: alice1, currentTime: 100, duration: 1000, isFinished: false, updatedAtMs: 1000
        ).get()
        _ = try store.upsert(
            key: alice2, currentTime: 200, duration: 1000, isFinished: false, updatedAtMs: 1000
        ).get()
        _ = try store.upsert(
            key: bob1, currentTime: 300, duration: 1000, isFinished: false, updatedAtMs: 1000
        ).get()

        let coordinator = ABSProgressPushCoordinator(
            store: store, sendPatch: { try await server.apply($0) })

        await coordinator.discardPending(serverID: "s1", account: "alice")
        #expect(store.record(for: alice1) == nil)
        #expect(store.record(for: alice2) == nil)
        #expect(store.record(for: bob1)?.currentTime == 300)

        await coordinator.retryPending()
        #expect(await server.appliedPositions(for: alice1).isEmpty)
        #expect(await server.appliedPositions(for: alice2).isEmpty)
        #expect(await server.appliedPositions(for: bob1) == [300])
    }

    @Test func effectiveLocalProgressPrefersNewerPendingRecordOverOlderManifestStamp() {
        let key = ABSPendingProgressKey(serverID: "s1", account: "dan", itemID: "item-1")
        let pending = ABSPendingProgressRecord(
            key: key, currentTime: 420, duration: 1000, isFinished: false,
            updatedAtMs: 5000, sequenceNumber: 4)

        let newerPending = ABSProgressReconciler.effectiveLocalProgress(
            localTime: 300, localUpdatedAt: 2000, pending: pending)
        #expect(newerPending.time == 420)
        #expect(newerPending.updatedAt == 5000)

        let newerManifest = ABSProgressReconciler.effectiveLocalProgress(
            localTime: 500, localUpdatedAt: 8000, pending: pending)
        #expect(newerManifest.time == 500)
        #expect(newerManifest.updatedAt == 8000)

        let noStamp = ABSProgressReconciler.effectiveLocalProgress(
            localTime: 300, localUpdatedAt: nil, pending: pending)
        #expect(noStamp.time == 420)
        #expect(noStamp.updatedAt == 5000)
    }

    @Test func unwritableStoreFailsWithoutMutatingInMemoryStateOrSending() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("echo-abs-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)

        let store = ABSPendingProgressStore(fileURL: dir.appendingPathComponent("pending.json"))
        let server = StubABSServer()
        let coordinator = ABSProgressPushCoordinator(
            store: store, sendPatch: { try await server.apply($0) })
        let key = ABSPendingProgressKey(serverID: "s1", account: "dan", itemID: "item-ro")

        let flushResult = await coordinator.enqueueAndFlush(
            key: key, currentTime: 180, duration: 1000, isFinished: false, updatedAtMs: 1000)
        #expect(flushResult == .persistenceFailed)
        #expect(store.record(for: key) == nil)
        #expect(await server.appliedPositions(for: key).isEmpty)
    }

    @Test func signOutViaStoreDiscardCancelsInFlightSend() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let key = ABSPendingProgressKey(serverID: "s1", account: "alice", itemID: "item-inflight")

        let sendStarted = AsyncStream<Void>.makeStream()
        actor ApplyTracker {
            var completed = false
            var cancelled = false
            func markCompleted() { completed = true }
            func markCancelled() { cancelled = true }
        }
        let tracker = ApplyTracker()

        let coordinator = ABSProgressPushCoordinator(
            store: store,
            sendPatch: { _ in
                sendStarted.continuation.yield(())
                sendStarted.continuation.finish()
                do {
                    try await Task.sleep(for: .seconds(10))
                    await tracker.markCompleted()
                } catch is CancellationError {
                    await tracker.markCancelled()
                    throw CancellationError()
                }
            })

        _ = await coordinator.enqueue(
            key: key, currentTime: 90, duration: 1000, isFinished: false, updatedAtMs: 1000)
        for await _ in sendStarted.stream { break }

        // Simulate macOS detached sheet sign-out calling `store.discardAndDrain(serverID:account:)`:
        // it must cancel the in-flight send and wait for it to finish before returning.
        await store.discardAndDrain(serverID: "s1", account: "alice")

        #expect(await tracker.cancelled == true)
        #expect(await tracker.completed == false)
        #expect(store.record(for: key) == nil)
    }
}
