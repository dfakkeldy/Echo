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
        return service
    }

    /// Drops the cached service so the next call to `makeAudiobookshelfService()`
    /// rebuilds against whichever server is now active. `makeAudiobookshelfService()`
    /// itself calls this on every server-mismatch/DB-read-failure, so it self-heals
    /// after a switch or removal even without an explicit external call.
    func invalidateAudiobookshelfServiceCache() {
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
        absSyncBookServerID = nil
        guard let db = dbService,
            let id = audiobookID,
            let record = try? AudiobookDAO(db: db.writer).get(id)
        else {
            absSyncRemoteItemID = nil
            return
        }
        absSyncRemoteItemID = record.sourceType == "audiobookshelf" ? record.remoteItemID : nil
        absSyncBookServerID = record.serverID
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

    /// Throttled push of the current playback position to ABS. No-op for
    /// non-ABS books. Mac has no multi-m4b book-time axis yet (a separately
    /// tracked future item), so `currentTime`/`duration` — the current track
    /// only — are pushed directly; this is the same single-track limitation
    /// Mac's local resume already has.
    func maybePushABSProgress(force: Bool = false) {
        guard absSyncRemoteItemID != nil, let current = trustedABSPosition,
            let service = makeAudiobookshelfService(),
            let identity = absProgressLoadIdentity
        else {
            return
        }
        let now = Date().timeIntervalSince1970
        guard
            force
                || ABSProgressSync.shouldPush(
                    now: now, lastPushAt: absLastPushAt, minInterval: 20, isPlaying: isPlaying)
        else { return }
        absLastPushAt = now
        let total = duration
        let finished = ABSProgressSync.isFinished(currentTime: current, duration: total)
        Task { [weak self] in
            guard let self, self.absService === service,
                (try? self.absServerDAO?.current())?.id == identity.serverID
            else { return }
            try? await service.patchProgress(
                itemID: identity.itemID, currentTime: current, duration: total, isFinished: finished
            )
        }
    }

    /// On ABS-book load: pulls ABS progress, reconciles vs local, and either
    /// re-seeks or pushes local. Runs async after the normal local restore;
    /// never blocks playback.
    func reconcileABSProgressOnLoad() {
        guard absSyncRemoteItemID != nil, let service = makeAudiobookshelfService(),
            let identity = absProgressLoadIdentity
        else {
            return
        }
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
            let decision = ABSProgressReconciler.decideForLoad(
                requested: identity, current: current,
                localTime: localPosition ?? self.currentTime, localUpdatedAt: localUpdatedAt,
                localPositionTrusted: localPosition != nil,
                remoteTime: remote?.currentTime,
                remoteUpdatedAt: remote?.lastUpdate.map(Double.init))
            switch decision {
            case .seekLocalTo(let target):
                guard target >= 0 else { return }
                self.seek(to: target, source: .remote)
            case .pushLocal:
                self.maybePushABSProgress(force: true)
            case .noop:
                break
            }
        }
    }
}
