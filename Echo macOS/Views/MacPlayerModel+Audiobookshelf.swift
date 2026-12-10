// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// macOS counterpart to `PlayerModel+Audiobookshelf.swift`'s progress-sync half.
/// Connect/disconnect/browse/import stay owned by `MacAudiobookshelfViewModel`
/// (sheet-scoped, dies when the "Connect to Audiobookshelf…" sheet closes) — this
/// extension gives the long-lived `MacPlayerModel` its own independent
/// `AudiobookshelfService` so progress keeps syncing whether or not that sheet is
/// open. Two independently-cached `AudiobookshelfService` instances each mint
/// their own memory-only access token against the same Keychain-persisted
/// refresh token (`ABSTokenStore`'s designed per-instance behavior) — this is
/// not a new sharing concern.
extension MacPlayerModel {
    /// DAO for the connected ABS server. nil if the DB isn't ready yet.
    var absServerDAO: ABSServerDAO? {
        guard let writer = dbService?.writer else { return nil }
        return ABSServerDAO(db: writer)
    }

    /// The cached service for the active connected server, building one on
    /// first use. The cache is only trusted when it still matches the
    /// currently-active server: `MacAudiobookshelfViewModel` (sheet-scoped,
    /// wired to `MacPlayerModel` only via an `onPlay` closure — see
    /// `MacTriPaneView`) can switch or remove the active saved server behind
    /// this long-lived object's back, with no signal between the two. Without
    /// this check, progress would keep pushing to a stale/possibly-deleted
    /// server. Matches iOS's `PlayerModel+Audiobookshelf.makeAudiobookshelfService()`.
    func makeAudiobookshelfService() -> AudiobookshelfService? {
        guard let dao = absServerDAO,
            let server = try? dao.current(),
            let url = URL(string: server.baseURL)
        else {
            invalidateAudiobookshelfServiceCache()
            return nil
        }
        if let cached = absService, absServiceServerID == server.id { return cached }
        invalidateAudiobookshelfServiceCache()
        let tokens = ABSTokenStore(serverID: server.id)
        let host = url.host?.lowercased() ?? ""
        let (session, delegate) = ABSURLSession.make(
            expectedHost: host, pinnedSHA256: tokens.pinnedCertificateSHA256)
        let service = AudiobookshelfService(
            baseURL: url, tokens: tokens, session: session, trustDelegate: delegate)
        absService = service
        absServiceServerID = server.id
        absServiceCacheByServerID[server.id] = service
        return service
    }

    private func makeAudiobookshelfService(for server: ABSServerRecord) -> AudiobookshelfService? {
        if let cached = absService, absServiceServerID == server.id { return cached }
        if let cached = absServiceCacheByServerID[server.id] { return cached }
        guard let url = URL(string: server.baseURL) else { return nil }
        let tokens = ABSTokenStore(serverID: server.id)
        let host = url.host?.lowercased() ?? ""
        let (session, delegate) = ABSURLSession.make(
            expectedHost: host, pinnedSHA256: tokens.pinnedCertificateSHA256)
        let service = AudiobookshelfService(
            baseURL: url, tokens: tokens, session: session, trustDelegate: delegate)
        absServiceCacheByServerID[server.id] = service
        return service
    }

    /// Drops the cached service so the next call to `makeAudiobookshelfService()`
    /// rebuilds against whichever server is now active. `makeAudiobookshelfService()`
    /// itself calls this on every server-mismatch/DB-read-failure, so it self-heals
    /// after a switch or removal even without an explicit external call.
    func invalidateAudiobookshelfServiceCache() {
        if let id = absServiceServerID {
            absServiceCacheByServerID.removeValue(forKey: id)
        }
        absService?.invalidate()
        absService = nil
        absServiceServerID = nil
    }

    // MARK: - Progress sync

    /// Caches whether the currently-loaded book is ABS-sourced, so the hot save
    /// path (every periodic tick) is a cheap nil-check, not a DB hit per tick.
    /// Call on every book load.
    func refreshABSSyncIdentity() {
        absLastPushAt = nil
        absLastPersistedPosition = nil
        absSyncBookServerID = nil
        absSyncBookAccount = nil
        guard let db = dbService,
            let id = audiobookID,
            let record = try? AudiobookDAO(db: db.writer).get(id)
        else {
            absSyncRemoteItemID = nil
            return
        }
        absSyncRemoteItemID = record.sourceType == "audiobookshelf" ? record.remoteItemID : nil
        absSyncBookServerID = record.serverID
        if let serverID = record.serverID {
            absSyncBookAccount =
                (try? absServerDAO?.all())?.first(where: { $0.id == serverID })?.username
        }
    }

    private var absProgressLoadIdentity: ABSProgressLoadIdentity? {
        guard let bookID = audiobookID,
            let itemID = absSyncRemoteItemID, let serverID = absSyncBookServerID,
            absServiceServerID == serverID, (try? absServerDAO?.current())?.id == serverID
        else { return nil }
        return ABSProgressLoadIdentity(
            bookID: bookID, serverID: serverID, itemID: itemID,
            generation: absProgressTrust.generation)
    }

    private func resolvedABSServer(serverID: String, account: String?) -> ABSServerRecord? {
        guard let servers = try? absServerDAO?.all() else { return nil }
        return servers.first { server in
            server.id == serverID && (account == nil || server.username == account)
        }
    }

    private func resolvedABSAccount(for serverID: String) -> String? {
        if let cached = absSyncBookAccount, absSyncBookServerID == serverID {
            return cached
        }
        let account = resolvedABSServer(serverID: serverID, account: nil)?.username
        if absSyncBookServerID == serverID {
            absSyncBookAccount = account
        }
        return account
    }

    func ensureABSProgressPushCoordinator() -> ABSProgressPushCoordinator {
        if let existing = absProgressPushCoordinator { return existing }
        let coordinator = ABSProgressPushCoordinator(
            store: absPendingProgressStore,
            sendPatch: { [weak self] record in
                try await self?.sendPendingABSProgressRecord(record)
            },
            fetchRemote: { [weak self] key in
                try await self?.fetchRemoteABSProgress(for: key)
            },
            onRemoteWon: { [weak self] key, remoteTime in
                await self?.applyRemoteProgressWonDuringRetry(for: key, remoteTime: remoteTime)
            })
        absProgressPushCoordinator = coordinator
        return coordinator
    }

    private func sendPendingABSProgressRecord(_ record: ABSPendingProgressRecord) async throws {
        guard
            let server = resolvedABSServer(
                serverID: record.key.serverID, account: record.key.account),
            let service = makeAudiobookshelfService(for: server)
        else {
            absPendingProgressStore.discard(
                serverID: record.key.serverID, account: record.key.account)
            return
        }
        try await service.patchProgress(
            itemID: record.key.itemID,
            currentTime: record.currentTime,
            duration: record.duration,
            isFinished: record.isFinished)
    }

    private func fetchRemoteABSProgress(
        for key: ABSPendingProgressKey
    ) async throws -> ABSRemoteProgressSnapshot? {
        guard
            let server = resolvedABSServer(serverID: key.serverID, account: key.account),
            let service = makeAudiobookshelfService(for: server)
        else {
            absPendingProgressStore.discard(serverID: key.serverID, account: key.account)
            return nil
        }
        guard let remote = try await service.getProgress(itemID: key.itemID) else {
            return nil
        }
        return ABSRemoteProgressSnapshot(
            currentTime: remote.currentTime,
            updatedAtMs: remote.lastUpdate.map(Double.init))
    }

    private func applyRemoteProgressWonDuringRetry(
        for key: ABSPendingProgressKey,
        remoteTime: Double
    ) {
        guard let identity = absProgressLoadIdentity,
            identity.serverID == key.serverID,
            identity.itemID == key.itemID,
            resolvedABSAccount(for: identity.serverID) == key.account,
            remoteTime >= 0
        else { return }
        seek(to: remoteTime, source: .remote)
    }

    /// Throttled push of the current playback position to ABS through the durable per-item
    /// serial coordinator. No-op for non-ABS books. Mac has no multi-m4b book-time axis yet
    /// (a separately tracked future item), so `currentTime`/`duration` — the current track
    /// only — are pushed directly; this is the same single-track limitation Mac's local
    /// resume already has.
    func maybePushABSProgress(force: Bool = false) {
        guard let key = persistPendingABSProgress(force: force) else { return }
        let coordinator = ensureABSProgressPushCoordinator()
        Task {
            _ = await coordinator.flush(key: key)
        }
    }

    /// The synchronous half of `maybePushABSProgress`. For an Audiobookshelf
    /// book with a trusted position, and when the throttle allows it (or
    /// `force`), durably writes the pending progress record and returns its key.
    /// Returns `nil` when nothing was written, including when the durable write
    /// failed, so no send starts for an undurable record. The quit flush
    /// (`prepareForTermination()`, C-10.11) calls this directly so the record is
    /// on disk before AppKit is answered.
    func persistPendingABSProgress(force: Bool) -> ABSPendingProgressKey? {
        guard absSyncRemoteItemID != nil, let current = trustedABSPosition,
            makeAudiobookshelfService() != nil,
            let identity = absProgressLoadIdentity,
            let account = resolvedABSAccount(for: identity.serverID)
        else {
            return nil
        }
        let now = Date().timeIntervalSince1970
        guard
            force
                || ABSProgressSync.shouldPush(
                    now: now, lastPushAt: absLastPushAt, minInterval: 20, isPlaying: isPlaying)
        else { return nil }
        absLastPushAt = now
        let total = duration
        let finished = ABSProgressSync.isFinished(currentTime: current, duration: total)
        let key = ABSPendingProgressKey(
            serverID: identity.serverID, account: account, itemID: identity.itemID)
        // Attach the push coordinator, and its sign-out discard observer, before
        // the record exists.
        _ = ensureABSProgressPushCoordinator()
        guard
            case .success = absPendingProgressStore.upsert(
                key: key,
                currentTime: current,
                duration: total,
                isFinished: finished,
                updatedAtMs: now * 1000)
        else { return nil }
        absLastPersistedPosition = current
        return key
    }

    func retryPendingABSProgressIfNeeded() {
        guard !absPendingProgressStore.allRecords().isEmpty else { return }
        let coordinator = ensureABSProgressPushCoordinator()
        Task {
            await coordinator.retryPending()
        }
    }

    /// On ABS-book load: pulls ABS progress, reconciles vs local (including any durable pending
    /// record from an offline session), and either re-seeks or pushes local. Runs async after the
    /// normal local restore; never blocks playback.
    func reconcileABSProgressOnLoad() {
        guard absSyncRemoteItemID != nil, let service = makeAudiobookshelfService(),
            let identity = absProgressLoadIdentity
        else {
            return
        }
        let account = resolvedABSAccount(for: identity.serverID)
        let pendingKey = account.map {
            ABSPendingProgressKey(
                serverID: identity.serverID, account: $0, itemID: identity.itemID)
        }
        let pendingRecord = pendingKey.flatMap { absPendingProgressStore.record(for: $0) }
        // `MacPlaybackResumeState` is a SINGLE global resume slot for the whole app, not
        // per-book (unlike iOS's per-folder `PlaylistManifestService`). If it still holds a
        // different book's data, its `updatedAt` must not be paired with this book's
        // `currentTime` (≈0 here, since local restore correctly skipped applying the other
        // book's position) — that mismatched pairing can look "newer" than genuine remote
        // progress and force-push a bogus position-0 over it. Only trust the stamp when the
        // slot actually belongs to the book that's loading; otherwise `nil` tells the
        // reconciler there's no local stamp, so it trusts remote (its documented default).
        let slot = MacPlaybackResumeState.load(from: AppGroupDefaults.shared)
        let localUpdatedAt: Double? =
            (trustedABSPosition != nil && slot?.audiobookID == audiobookID)
            ? slot.map { $0.updatedAt.timeIntervalSince1970 * 1000 } : nil
        Task { [weak self] in
            let remote: ABSMediaProgressResponse?
            do {
                remote = try await service.getProgress(itemID: identity.itemID)
            } catch {
                return
            }
            guard let self, self.absService === service
            else { return }
            let current = self.absProgressLoadIdentity
            if current == identity, remote == nil, slot?.audiobookID != identity.bookID {
                self.absProgressTrust.confirmNoCheckpoint()
            }
            let localPosition = self.trustedABSPosition
            let effectiveLocal = ABSProgressReconciler.effectiveLocalProgress(
                localTime: localPosition ?? self.currentTime,
                localUpdatedAt: localUpdatedAt,
                pending: localPosition != nil ? pendingRecord : nil)
            let decision = ABSProgressReconciler.decideForLoad(
                requested: identity, current: current,
                localTime: effectiveLocal.time, localUpdatedAt: effectiveLocal.updatedAt,
                localPositionTrusted: localPosition != nil,
                remoteTime: remote?.currentTime,
                remoteUpdatedAt: remote?.lastUpdate.map(Double.init))
            switch decision {
            case .seekLocalTo(let target):
                if let pendingKey, let pendingRecord {
                    await self.ensureABSProgressPushCoordinator().discardPending(
                        for: pendingKey, upToSequence: pendingRecord.sequenceNumber)
                }
                guard target >= 0 else { return }
                self.seek(to: target, source: .remote)
            case .pushLocal:
                self.maybePushABSProgress(force: true)
            case .noop:
                if let pendingKey, let pendingRecord {
                    await self.ensureABSProgressPushCoordinator().discardPending(
                        for: pendingKey, upToSequence: pendingRecord.sequenceNumber)
                }
            }
        }
    }
}
