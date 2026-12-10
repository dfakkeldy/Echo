// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// Identifies one remote Audiobookshelf item scoped to a specific saved server and account.
nonisolated struct ABSPendingProgressKey: Hashable, Codable, Sendable {
    let serverID: String
    let account: String
    let itemID: String
}

/// Durable latest-position record waiting to be pushed to Audiobookshelf.
nonisolated struct ABSPendingProgressRecord: Equatable, Codable, Sendable {
    let key: ABSPendingProgressKey
    let currentTime: Double
    let duration: Double
    let isFinished: Bool
    /// Local checkpoint timestamp in epoch milliseconds for reconciliation against remote `lastUpdate`.
    let updatedAtMs: Double
    let sequenceNumber: UInt64
    /// Set after an uncertain/failed push so the next retry reconciles against server progress first.
    var needsReconcile: Bool

    init(
        key: ABSPendingProgressKey,
        currentTime: Double,
        duration: Double,
        isFinished: Bool,
        updatedAtMs: Double,
        sequenceNumber: UInt64,
        needsReconcile: Bool = false
    ) {
        self.key = key
        self.currentTime = currentTime
        self.duration = duration
        self.isFinished = isFinished
        self.updatedAtMs = updatedAtMs
        self.sequenceNumber = sequenceNumber
        self.needsReconcile = needsReconcile
    }
}

/// Atomic file-backed durable store holding the latest pending ABS progress record per
/// `(serverID, account, itemID)` with a globally monotonic sequence number.
///
/// Write failures roll back the in-memory envelope and return `.failure` so callers never
/// start a send for an undurable record. Discard observers let attached coordinators (such as
/// `MacPlayerModel`'s coordinator when sign-out happens from a detached sheet) cancel in-flight
/// sends immediately on sign-out.
nonisolated final class ABSPendingProgressStore: @unchecked Sendable {
    private static let logger = Logger(subsystem: Logger.echoSubsystem, category: "AudiobookshelfSync")

    static let shared: ABSPendingProgressStore = {
        let baseDir =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url =
            baseDir
            .appendingPathComponent("Echo", isDirectory: true)
            .appendingPathComponent("abs-pending-progress.json")
        return ABSPendingProgressStore(fileURL: url)
    }()

    private nonisolated struct Envelope: Codable, Sendable {
        var version: Int = 1
        var nextSequenceNumber: UInt64 = 1
        var records: [ABSPendingProgressRecord] = []
    }

    /// Returns cancelled in-flight task handles so `discardAndDrain` can await their exit
    /// before credentials are cleared.
    typealias DiscardObserver =
        @Sendable (_ serverID: String, _ account: String?) -> [Task<Void, Never>]

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.echo.absPendingProgress.store", qos: .utility)
    private var envelope: Envelope
    private var discardObservers: [UUID: DiscardObserver] = [:]

    init(fileURL: URL) {
        self.fileURL = fileURL
        self.envelope = Self.loadEnvelope(from: fileURL)
    }

    /// Registers a callback invoked whenever `discard(serverID:account:)` removes an account's
    /// pending records. Returns the observer token for removal.
    @discardableResult
    func addDiscardObserver(token: UUID = UUID(), _ observer: @escaping DiscardObserver) -> UUID {
        queue.sync {
            discardObservers[token] = observer
        }
        return token
    }

    func removeDiscardObserver(_ token: UUID) {
        queue.sync {
            _ = discardObservers.removeValue(forKey: token)
        }
    }

    /// Durably persists the newest position for `key`, coalescing any older pending record for the
    /// same key and allocating a strictly monotonic sequence number. Preserves `needsReconcile` if
    /// an earlier unsent record for `key` already failed and needs server-timestamp reconciliation.
    ///
    /// If writing to disk fails, rolls back in-memory state and returns `.failure(error)` so
    /// callers do not send an undurable record.
    func upsert(
        key: ABSPendingProgressKey,
        currentTime: Double,
        duration: Double,
        isFinished: Bool,
        updatedAtMs: Double,
        needsReconcile: Bool = false
    ) -> Result<ABSPendingProgressRecord, Error> {
        queue.sync {
            let previous = envelope
            let existingNeedsReconcile =
                envelope.records.first(where: { $0.key == key })?.needsReconcile ?? false
            let seq = envelope.nextSequenceNumber
            envelope.nextSequenceNumber &+= 1

            let record = ABSPendingProgressRecord(
                key: key,
                currentTime: currentTime,
                duration: duration,
                isFinished: isFinished,
                updatedAtMs: updatedAtMs,
                sequenceNumber: seq,
                needsReconcile: needsReconcile || existingNeedsReconcile)

            envelope.records.removeAll { $0.key == key }
            envelope.records.append(record)
            do {
                try saveLocked()
                return .success(record)
            } catch {
                envelope = previous
                return .failure(error)
            }
        }
    }

    /// Clears the pending record for `key` ONLY if its stored sequence number is less than or
    /// equal to `sequenceNumber`. A delayed completion for an older sequence never clears a newer
    /// pending record.
    @discardableResult
    func clearIfNotSuperseded(key: ABSPendingProgressKey, sequenceNumber: UInt64) -> Bool {
        queue.sync {
            guard let idx = envelope.records.firstIndex(where: { $0.key == key }) else {
                return false
            }
            guard envelope.records[idx].sequenceNumber <= sequenceNumber else {
                return false
            }
            let previous = envelope
            envelope.records.remove(at: idx)
            do {
                try saveLocked()
                return true
            } catch {
                envelope = previous
                return false
            }
        }
    }

    /// Marks the pending record for `key` as requiring remote-timestamp reconciliation before the
    /// next push (called after a failed or uncertain push outcome).
    func markNeedsReconcile(key: ABSPendingProgressKey) {
        queue.sync {
            guard let idx = envelope.records.firstIndex(where: { $0.key == key }) else { return }
            guard !envelope.records[idx].needsReconcile else { return }
            envelope.records[idx].needsReconcile = true
            try? saveLocked()
        }
    }

    /// Discards all pending records matching `serverID` (and `account` when provided) and
    /// synchronously cancels any in-flight sends registered on attached coordinators.
    @discardableResult
    func discard(serverID: String, account: String? = nil) -> [Task<Void, Never>] {
        let observers: [DiscardObserver] = queue.sync {
            let before = envelope.records.count
            envelope.records.removeAll { record in
                record.key.serverID == serverID
                    && (account == nil || record.key.account == account)
            }
            if envelope.records.count != before {
                try? saveLocked()
            }
            return Array(discardObservers.values)
        }
        return observers.flatMap { $0(serverID, account) }
    }

    /// Discards pending records for `(serverID, account)`, synchronously cancels every matching
    /// in-flight send on attached coordinators, and awaits their completion before returning.
    /// Used by async sign-out paths before clearing tokens or deleting the server record.
    func discardAndDrain(serverID: String, account: String? = nil) async {
        let cancelledTasks = discard(serverID: serverID, account: account)
        for task in cancelledTasks {
            await task.value
        }
    }

    /// Discards the pending record for a single key unconditionally.
    func discard(key: ABSPendingProgressKey) {
        queue.sync {
            let before = envelope.records.count
            envelope.records.removeAll { $0.key == key }
            if envelope.records.count != before {
                try? saveLocked()
            }
        }
    }

    func record(for key: ABSPendingProgressKey) -> ABSPendingProgressRecord? {
        queue.sync {
            envelope.records.first { $0.key == key }
        }
    }

    func allRecords() -> [ABSPendingProgressRecord] {
        queue.sync {
            envelope.records
        }
    }

    func records(forServerID serverID: String, account: String? = nil) -> [ABSPendingProgressRecord]
    {
        queue.sync {
            envelope.records.filter { record in
                record.key.serverID == serverID
                    && (account == nil || record.key.account == account)
            }
        }
    }

    // MARK: - Disk I/O

    private static func loadEnvelope(from fileURL: URL) -> Envelope {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return Envelope()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            var loaded = try JSONDecoder().decode(Envelope.self, from: data)
            let maxSeq = loaded.records.map(\.sequenceNumber).max() ?? 0
            if loaded.nextSequenceNumber <= maxSeq {
                loaded.nextSequenceNumber = maxSeq &+ 1
            }
            // Records reloaded from disk across a process launch may have been superseded on the
            // server while this device was offline, so reconcile them before pushing.
            for idx in loaded.records.indices {
                loaded.records[idx].needsReconcile = true
            }
            return loaded
        } catch {
            logger.error(
                "Failed to load pending ABS progress store: \(error.localizedDescription, privacy: .private)"
            )
            return Envelope()
        }
    }

    private func saveLocked() throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error(
                "Failed to persist pending ABS progress store: \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }
    }
}

/// Outcome of attempting to flush one key's pending ABS progress.
nonisolated enum ABSPushFlushResult: Equatable, Sendable {
    case pushed
    case remoteWon(Double)
    case alreadyInSync
    case failed
    case persistenceFailed
    case empty
}

/// Coordinates durable, per-`(serverID, account, itemID)` serialized ABS progress pushes.
///
/// Guarantees:
/// - Records are persisted durably before any send begins; if disk persistence fails, no send
///   is started.
/// - At most one in-flight send per `(serverID, account, itemID)` key at any time, so an older
///   position is never sent after a newer one.
/// - Rapid updates while a send is in flight coalesce in `ABSPendingProgressStore` to the newest
///   position; when the in-flight send completes, the sender immediately drains the newest record.
/// - A delayed completion for an older sequence never clears a newer pending record.
/// - On uncertain failure (timeout, offline, 5xx), the pending record remains durable on disk and
///   reconciles against remote timestamps before pushing on retry.
/// - Sign-out (`discardPending` or `store.discard(serverID:account:)`) discards pending records
///   and cancels any in-flight sends for that account immediately.
/// - Distinct keys (multiple books or multiple servers) drain independently.
actor ABSProgressPushCoordinator {
    typealias PatchSender = @Sendable (ABSPendingProgressRecord) async throws -> Void
    typealias RemoteFetcher = @Sendable (ABSPendingProgressKey) async throws ->
        ABSRemoteProgressSnapshot?
    typealias RemoteWonHandler = @Sendable (ABSPendingProgressKey, Double) async -> Void

    let store: ABSPendingProgressStore
    private let sendPatch: PatchSender
    private let fetchRemote: RemoteFetcher?
    private let onRemoteWon: RemoteWonHandler?

    private let taskRegistry = ABSInFlightTaskRegistry()
    private var discardWatermarks: [ABSPendingProgressKey: UInt64] = [:]
    private let discardObserverToken: UUID

    init(
        store: ABSPendingProgressStore = .shared,
        sendPatch: @escaping PatchSender,
        fetchRemote: RemoteFetcher? = nil,
        onRemoteWon: RemoteWonHandler? = nil
    ) {
        self.store = store
        self.sendPatch = sendPatch
        self.fetchRemote = fetchRemote
        self.onRemoteWon = onRemoteWon
        let token = UUID()
        self.discardObserverToken = token
        let registry = self.taskRegistry
        store.addDiscardObserver(token: token) { serverID, account in
            registry.cancel(serverID: serverID, account: account)
        }
    }

    deinit {
        store.removeDiscardObserver(discardObserverToken)
    }

    /// Persists the newest position durably and schedules a serial drain for `key`.
    /// Returns `.failure` without starting a send if the durable store write fails.
    @discardableResult
    func enqueue(
        key: ABSPendingProgressKey,
        currentTime: Double,
        duration: Double,
        isFinished: Bool,
        updatedAtMs: Double
    ) -> Result<ABSPendingProgressRecord, Error> {
        let result = store.upsert(
            key: key,
            currentTime: currentTime,
            duration: duration,
            isFinished: isFinished,
            updatedAtMs: updatedAtMs)
        if case .success = result {
            startDrainIfNeeded(for: key)
        }
        return result
    }

    /// Persists the newest position durably and awaits the serial drain for `key`.
    /// Returns `.persistenceFailed` without sending if the durable write fails.
    @discardableResult
    func enqueueAndFlush(
        key: ABSPendingProgressKey,
        currentTime: Double,
        duration: Double,
        isFinished: Bool,
        updatedAtMs: Double
    ) async -> ABSPushFlushResult {
        switch store.upsert(
            key: key,
            currentTime: currentTime,
            duration: duration,
            isFinished: isFinished,
            updatedAtMs: updatedAtMs)
        {
        case .success:
            return await flush(key: key)
        case .failure:
            return .persistenceFailed
        }
    }

    /// Flushes the latest pending record for `key`, coalescing any updates that arrive while
    /// a send is already in flight.
    @discardableResult
    func flush(key: ABSPendingProgressKey) async -> ABSPushFlushResult {
        while true {
            if let existing = taskRegistry.task(for: key) {
                let result = await existing.value
                // If another update landed after the existing task finished (or it succeeded and
                // left a newer pending record), loop once more; on failure stop retrying this pass.
                if result == .failed || store.record(for: key) == nil {
                    return result
                }
                continue
            }

            guard store.record(for: key) != nil else { return .empty }
            let task = startDrainTask(for: key)
            let result = await task.value
            if result == .failed || store.record(for: key) == nil {
                return result
            }
        }
    }

    /// Retries all persisted pending records (optionally scoped to one server/account).
    /// Distinct keys run concurrently while each key remains strictly serialized.
    func retryPending(forServerID serverID: String? = nil, account: String? = nil) async {
        let records =
            serverID.map { store.records(forServerID: $0, account: account) } ?? store.allRecords()
        let keys = records.map(\.key)
        guard !keys.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for key in keys {
                group.addTask {
                    _ = await self.flush(key: key)
                }
            }
        }
    }

    /// Discards pending records for `serverID` (and `account` when specified), cancels all
    /// matching in-flight sends, and awaits their completion. Used on sign-out.
    func discardPending(serverID: String, account: String? = nil) async {
        let matching = store.records(forServerID: serverID, account: account)
        for record in matching {
            discardWatermarks[record.key] = max(
                discardWatermarks[record.key] ?? 0, record.sequenceNumber)
        }
        await store.discardAndDrain(serverID: serverID, account: account)
    }

    /// Discards a pending record for `key` if its sequence is `<= upToSequence` (or unconditionally
    /// when `upToSequence == nil`), such as when load-time reconciliation finds newer server progress.
    func discardPending(for key: ABSPendingProgressKey, upToSequence: UInt64? = nil) {
        if let upToSequence {
            discardWatermarks[key] = max(discardWatermarks[key] ?? 0, upToSequence)
            _ = store.clearIfNotSuperseded(key: key, sequenceNumber: upToSequence)
        } else {
            if let existing = store.record(for: key) {
                discardWatermarks[key] = max(discardWatermarks[key] ?? 0, existing.sequenceNumber)
            }
            store.discard(key: key)
            _ = taskRegistry.cancel(key: key)
        }
    }

    func pendingRecord(for key: ABSPendingProgressKey) -> ABSPendingProgressRecord? {
        store.record(for: key)
    }

    /// Applies a delayed response completion for `sequenceNumber`; returns `true` only if that
    /// sequence was not superseded by a newer pending record.
    @discardableResult
    func recordExternalCompletion(for key: ABSPendingProgressKey, sequenceNumber: UInt64) -> Bool {
        store.clearIfNotSuperseded(key: key, sequenceNumber: sequenceNumber)
    }

    // MARK: - Serial per-key drain

    private func startDrainIfNeeded(for key: ABSPendingProgressKey) {
        guard taskRegistry.task(for: key) == nil else { return }
        _ = startDrainTask(for: key)
    }

    private func startDrainTask(for key: ABSPendingProgressKey) -> Task<ABSPushFlushResult, Never> {
        let taskID = UUID()
        let task = Task<ABSPushFlushResult, Never> {
            let result = await self.drainSerialLoop(for: key)
            self.finishDrainTask(for: key, taskID: taskID, result: result)
            return result
        }
        taskRegistry.register(task: task, id: taskID, for: key)
        return task
    }

    private func finishDrainTask(
        for key: ABSPendingProgressKey,
        taskID: UUID,
        result: ABSPushFlushResult
    ) {
        guard taskRegistry.removeIfMatching(key: key, id: taskID) else { return }
        if result != .failed, store.record(for: key) != nil {
            startDrainIfNeeded(for: key)
        }
    }

    private func drainSerialLoop(for key: ABSPendingProgressKey) async -> ABSPushFlushResult {
        var lastResult: ABSPushFlushResult = .empty

        while let pending = store.record(for: key) {
            if Task.isCancelled { return lastResult }
            if let watermark = discardWatermarks[key], pending.sequenceNumber <= watermark {
                _ = store.clearIfNotSuperseded(key: key, sequenceNumber: pending.sequenceNumber)
                continue
            }

            if pending.needsReconcile, let fetchRemote {
                do {
                    let remote = try await fetchRemote(key)
                    if Task.isCancelled { return lastResult }
                    // Re-check whether a newer local record superseded `pending` while GET was in flight.
                    if let latest = store.record(for: key),
                        latest.sequenceNumber > pending.sequenceNumber
                    {
                        continue
                    }
                    let decision = ABSProgressReconciler.decide(
                        localTime: pending.currentTime,
                        localUpdatedAt: pending.updatedAtMs,
                        remoteTime: remote?.currentTime,
                        remoteUpdatedAt: remote?.updatedAtMs,
                        localPositionTrusted: true)
                    switch decision {
                    case .seekLocalTo(let remoteTime):
                        _ = store.clearIfNotSuperseded(
                            key: key, sequenceNumber: pending.sequenceNumber)
                        await onRemoteWon?(key, remoteTime)
                        lastResult = .remoteWon(remoteTime)
                        continue
                    case .noop:
                        _ = store.clearIfNotSuperseded(
                            key: key, sequenceNumber: pending.sequenceNumber)
                        lastResult = .alreadyInSync
                        continue
                    case .pushLocal:
                        break
                    }
                } catch {
                    if Task.isCancelled { return lastResult }
                    store.markNeedsReconcile(key: key)
                    return .failed
                }
            }

            do {
                try await sendPatch(pending)
                if Task.isCancelled { return lastResult }
                _ = store.clearIfNotSuperseded(key: key, sequenceNumber: pending.sequenceNumber)
                lastResult = .pushed
                // Loop immediately checks `store.record(for: key)`: if a newer record superseded
                // `pending` while the PATCH was in flight, it sends the newest position next!
            } catch {
                if Task.isCancelled { return lastResult }
                store.markNeedsReconcile(key: key)
                return .failed
            }
        }

        return lastResult
    }
}

/// Lock-protected registry of active per-key drain tasks so `ABSPendingProgressStore.discard`
/// can cancel matching in-flight sends synchronously and return handles for `discardAndDrain`
/// to await without hopping onto the coordinator actor first.
private nonisolated final class ABSInFlightTaskRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries:
        [ABSPendingProgressKey: (id: UUID, task: Task<ABSPushFlushResult, Never>)] = [:]

    func task(for key: ABSPendingProgressKey) -> Task<ABSPushFlushResult, Never>? {
        lock.withLock { entries[key]?.task }
    }

    func register(
        task: Task<ABSPushFlushResult, Never>,
        id: UUID,
        for key: ABSPendingProgressKey
    ) {
        lock.withLock {
            entries[key] = (id: id, task: task)
        }
    }

    func removeIfMatching(key: ABSPendingProgressKey, id: UUID) -> Bool {
        lock.withLock {
            guard entries[key]?.id == id else { return false }
            entries.removeValue(forKey: key)
            return true
        }
    }

    func cancel(key: ABSPendingProgressKey) -> Task<Void, Never>? {
        let removed: Task<ABSPushFlushResult, Never>? = lock.withLock {
            guard let entry = entries.removeValue(forKey: key) else { return nil }
            entry.task.cancel()
            return entry.task
        }
        guard let removed else { return nil }
        return Task { _ = await removed.value }
    }

    func cancel(serverID: String, account: String?) -> [Task<Void, Never>] {
        let cancelled: [Task<ABSPushFlushResult, Never>] = lock.withLock {
            var matched: [Task<ABSPushFlushResult, Never>] = []
            for key in Array(entries.keys) where key.serverID == serverID
                && (account == nil || key.account == account)
            {
                if let entry = entries.removeValue(forKey: key) {
                    entry.task.cancel()
                    matched.append(entry.task)
                }
            }
            return matched
        }
        return cancelled.map { task in Task { _ = await task.value } }
    }
}
