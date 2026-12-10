// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog
import UIKit

extension PlayerModel {
    private static var absLogger: Logger { Logger(category: "AudiobookshelfAuth") }

    /// DAO for the single connected ABS server. nil if the DB isn't ready yet.
    var absServerDAO: ABSServerDAO? {
        guard let writer = databaseService?.writer else { return nil }
        return ABSServerDAO(db: writer)
    }

    /// Connect + persist the server (non-secret) and tokens (Keychain). Always uses a delegate-backed
    /// session so self-signed certs can be pinned. On first connect to a self-signed host (no pin
    /// yet) `login()` throws `ABSError.untrustedCertificate` — the connect UI shows the fingerprint
    /// and, on approval, calls this again with `trustingCertificate:` set. CA-trusted and `http://`
    /// servers succeed on the first call with `pinnedSHA256 == nil` (the delegate just defers to
    /// default handling).
    @discardableResult
    func connectAudiobookshelf(
        baseURL: URL, username: String, password: String,
        trustingCertificate pinnedSHA256: String? = nil
    ) async throws -> ABSServerRecord {
        guard let dao = absServerDAO, let database = databaseService else { throw ABSError.notConnected }
        let serverID = UUID().uuidString
        let host = baseURL.host?.lowercased() ?? ""
        let tokens = ABSTokenStore(serverID: serverID)
        if let pinnedSHA256 { tokens.pinnedCertificateSHA256 = pinnedSHA256 }
        let (session, delegate) = ABSURLSession.make(expectedHost: host, pinnedSHA256: pinnedSHA256)
        let service = AudiobookshelfService(
            baseURL: baseURL, tokens: tokens, session: session, trustDelegate: delegate)

        let defaultLib: String?
        do {
            defaultLib = try await service.login(username: username, password: password)
            Self.absLogger.info("ABS login succeeded; attempting to persist server record.")
        } catch {
            service.invalidate()
            // Roll back every token-store value for this unsaved server, including non-pin
            // refresh tokens from partial auth responses and optimistic trust pins.
            tokens.clear()
            Self.absLogger.warning(
                "ABS login failed; cleared local credentials for unsaved server.")
            throw error
        }

        let record = ABSServerRecord(
            id: serverID, baseURL: baseURL.absoluteString, username: username,
            defaultLibraryId: defaultLib,
            addedAt: ISO8601DateFormatter().string(from: Date()))
        do {
            try await database.withBackgroundOperation(name: "audiobookshelf connection") {
                try dao.upsert(record)
                try dao.setActive(serverID)
            }
        } catch {
            // Symmetric with the login-failure rollback above: don't leave access/refresh tokens,
            // Keychain trust pins, or a live delegate session behind when the DB record is absent.
            service.invalidate()
            tokens.clear()
            Self.absLogger.error(
                "ABS server record save failed after login; cleared local credentials.")
            throw error
        }
        absService?.invalidate()  // release any previously-cached delegate session
        absService = service  // cache the warm instance (access token + refresh serialization)
        absServiceServerID = serverID
        absServiceCacheByServerID[serverID] = service
        return record
    }

    @discardableResult
    func disconnectAudiobookshelf(_ server: ABSServerRecord) async throws -> ABSSignOutResult {
        absRemoteSignOutWarning = nil

        // C-3b: discard pending progress records, cancel in-flight sends, and await their exit
        // before revoking credentials so in-flight retries cannot race sign-out.
        if let coordinator = absProgressPushCoordinator {
            await coordinator.discardPending(serverID: server.id, account: server.username)
        } else {
            await absPendingProgressStore.discardAndDrain(
                serverID: server.id, account: server.username)
        }

        let service = makeAudiobookshelfService(for: server)
        let signOutResult: ABSSignOutResult
        if let service {
            signOutResult = await service.signOut()  // clears access/refresh + the pinned cert
            service.invalidate()  // release the delegate-backed session
        } else {
            signOutResult = clearAudiobookshelfTokensWithUnknownRemoteStatus(for: server)
        }

        if case .remoteRevokeFailed(let error) = signOutResult {
            setRemoteSignOutWarning()
            Self.absLogger.warning(
                "ABS remote sign-out failed during disconnect; local disconnect continuing: \(error.privacySafeLogDescription, privacy: .public)"
            )
        } else if case .remoteRevokeUnknown = signOutResult {
            setRemoteSignOutWarning()
            Self.absLogger.warning(
                "ABS remote sign-out status is unknown during disconnect; local disconnect continuing."
            )
        }

        absServiceCacheByServerID.removeValue(forKey: server.id)
        if absServiceServerID == server.id {
            absService = nil
            absServiceServerID = nil
        }

        guard let dao = absServerDAO, let database = databaseService else {
            Self.absLogger.error(
                "ABS local server delete failed because the database is unavailable.")
            throw ABSError.notConnected
        }
        do {
            try await database.withBackgroundOperation(name: "audiobookshelf disconnect") {
                try dao.delete(server.id)
            }
        } catch {
            Self.absLogger.error("ABS local server delete failed after credentials were cleared.")
            throw error
        }

        return signOutResult
    }

    private func setRemoteSignOutWarning() {
        absRemoteSignOutWarning =
            String(
                localized:
                    "Echo signed out locally, but Audiobookshelf did not confirm remote sign-out. The server session may remain active until it expires."
            )
    }

    private func clearAudiobookshelfTokensWithUnknownRemoteStatus(
        for server: ABSServerRecord
    ) -> ABSSignOutResult {
        let tokens = ABSTokenStore(serverID: server.id)
        let hadRefreshToken = tokens.refreshToken != nil
        tokens.clear()

        if hadRefreshToken {
            Self.absLogger.warning(
                "ABS disconnect could not build a service; cleared local credentials with unknown remote sign-out status."
            )
            return .remoteRevokeUnknown
        }

        Self.absLogger.info(
            "ABS disconnect could not build a service; cleared local credentials with no remote refresh token present."
        )
        return .noRemoteToken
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
        if (try? absServerDAO?.current())?.id == server.id {
            absService = service
            absServiceServerID = server.id
        }
        return service
    }

    /// The SINGLE, cached service for the connected server. ONE instance is required for
    /// CORRECTNESS, not just efficiency: `ABSTokenStore.accessToken` is memory-only per
    /// instance (a fresh service per call discards the login's access token and forces a
    /// refresh every time), and the `inFlightRefresh` serialization (Task A5) is per
    /// instance (fresh instances let concurrent refreshes collide — the exact /auth/refresh
    /// self-invalidation that A5 prevents). Browse, import, and progress-push MUST all go
    /// through this one accessor. Warm cache returns FIRST, before any DB read (this is
    /// called per-row by the Browse cover builder).
    func makeAudiobookshelfService() -> AudiobookshelfService? {
        if let cached = absService { return cached }
        guard let dao = absServerDAO,
            let server = try? dao.current(),
            let url = URL(string: server.baseURL)
        else { return nil }
        if let cached = absServiceCacheByServerID[server.id] {
            absService = cached
            absServiceServerID = server.id
            return cached
        }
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

    func makeABSBrowseModel() -> ABSBrowseModel? {
        guard let service = makeAudiobookshelfService(),
            let db = databaseService,
            let serverID = absServiceServerID ?? (try? absServerDAO?.current())?.id,
            !serverID.isEmpty
        else {
            return nil
        }
        return ABSBrowseModel(service: service, db: db, serverID: serverID)
    }

    func openAudiobookshelfBook(_ book: ABSImportedBook) {
        loadFolder(book.folderURL, autoplay: false)
        selectedTab = .nowPlaying
    }

    // MARK: - Progress sync

    /// Cache whether the currently-loaded book is ABS-sourced (so the hot save path is a
    /// cheap nil-check, not a DB hit every tick). Call when a book finishes loading.
    func refreshABSSyncIdentity() {
        absLastPushAt = nil
        absSyncBookServerID = nil
        absSyncBookAccount = nil
        guard let db = databaseService,
            let id = bookIdentityURL?.absoluteString,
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

    var canSaveABSCheckpoint: Bool {
        absSyncRemoteItemID == nil || canPushABSPosition
    }

    var canApplyPendingABSBookTimeSeek: Bool {
        if state.pendingBookTimeSeekSuppressesProgressPush, absProgressLoadIdentity == nil {
            state.pendingBookTimeSeek = nil
            state.pendingBookTimeSeekSuppressesProgressPush = false
            return false
        }
        return absSyncRemoteItemID == nil || state.hasCompleteABSBookTimeline
    }

    private var canPushABSPosition: Bool {
        audioEngine.isItemLoaded && state.hasCompleteABSBookTimeline
            && state.absProgressTrust.canPush(
                position: cumulativePlaybackTime,
                restorePending: !state.absRestoreComplete || state.pendingBookTimeSeek != nil)
    }

    private var absProgressLoadIdentity: ABSProgressLoadIdentity? {
        guard let bookID = bookIdentityURL?.absoluteString,
            let itemID = absSyncRemoteItemID, let serverID = absSyncBookServerID,
            absServiceServerID == serverID, (try? absServerDAO?.current())?.id == serverID
        else { return nil }
        return ABSProgressLoadIdentity(
            bookID: bookID, serverID: serverID, itemID: itemID,
            generation: state.absProgressTrust.generation)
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
            // The account/server is no longer configured (signed out or deleted).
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
            resolvedABSAccount(for: identity.serverID) == key.account
        else { return }
        seekToBookTimeFromABS(remoteTime)
    }

    /// Builds a pending progress payload if the currently-loaded ABS book is eligible to push.
    private func makeCurrentABSPushRequest(force: Bool) -> (
        key: ABSPendingProgressKey, currentTime: Double, duration: Double, isFinished: Bool,
        updatedAtMs: Double
    )? {
        guard absSyncRemoteItemID != nil, canPushABSPosition,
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
        let current = cumulativePlaybackTime
        // Whole-book duration: `current` is book-absolute (cumulativePlaybackTime),
        // so it must be divided by the whole-book span, not the current track's
        // `durationSeconds` — otherwise multi-M4B books read as finished after the
        // first track (CODE_AUDIT §5.20).
        let duration = state.effectiveBookDuration
        let finished = ABSProgressSync.isFinished(currentTime: current, duration: duration)
        let key = ABSPendingProgressKey(
            serverID: identity.serverID, account: account, itemID: identity.itemID)
        return (key, current, duration, finished, now * 1000)
    }

    /// Throttled push of the current book-absolute position to ABS through the durable per-item
    /// serial coordinator. No-op for non-ABS books or untrusted restore positions.
    func maybePushABSProgress(force: Bool = false) {
        guard let request = makeCurrentABSPushRequest(force: force) else { return }
        let coordinator = ensureABSProgressPushCoordinator()
        // Persist durably before starting any send so uncertain outcomes always have a durable
        // pending record on disk for retry.
        guard
            case .success = absPendingProgressStore.upsert(
                key: request.key,
                currentTime: request.currentTime,
                duration: request.duration,
                isFinished: request.isFinished,
                updatedAtMs: request.updatedAtMs)
        else { return }
        Task {
            _ = await coordinator.flush(key: request.key)
        }
    }

    /// Retries any persisted pending ABS progress records across configured servers.
    func retryPendingABSProgressIfNeeded() {
        guard !absPendingProgressStore.allRecords().isEmpty else { return }
        let coordinator = ensureABSProgressPushCoordinator()
        Task {
            await coordinator.retryPending()
        }
    }

    /// Persists the current ABS position (if eligible) and flushes pending ABS progress inside
    /// an iOS background task so the OS gives the request time to finish when backgrounding.
    func pushABSProgressInBackground() {
        let currentRequest = makeCurrentABSPushRequest(force: true)
        if let request = currentRequest {
            _ = absPendingProgressStore.upsert(
                key: request.key,
                currentTime: request.currentTime,
                duration: request.duration,
                isFinished: request.isFinished,
                updatedAtMs: request.updatedAtMs)
        }
        guard !absPendingProgressStore.allRecords().isEmpty else { return }

        let coordinator = ensureABSProgressPushCoordinator()
        let startTask =
            absBackgroundTaskStarter
            ?? { name, expiration in
                UIApplication.shared.beginBackgroundTask(
                    withName: name, expirationHandler: expiration)
            }
        let endTask =
            absBackgroundTaskEnder
            ?? { identifier in
                UIApplication.shared.endBackgroundTask(identifier)
            }

        let handle = ABSProgressBackgroundTaskHandle(
            name: "ABS progress sync", start: startTask, end: endTask)

        Task { @MainActor in
            defer { handle.finish() }
            await coordinator.retryPending()
        }
    }

    /// On ABS-book load: pull ABS progress, reconcile vs local (including any durable pending
    /// record from an offline session), and either re-seek or push local. Runs async after the
    /// normal local restore; never blocks playback.
    func reconcileABSProgressOnLoad() {
        guard absSyncRemoteItemID != nil, state.absRestoreComplete,
            state.pendingBookTimeSeek == nil, let service = makeAudiobookshelfService(),
            let identity = absProgressLoadIdentity, let folder = folderURL
        else { return }
        let account = resolvedABSAccount(for: identity.serverID)
        let pendingKey = account.map {
            ABSPendingProgressKey(
                serverID: identity.serverID, account: $0, itemID: identity.itemID)
        }
        let pendingRecord = pendingKey.flatMap { absPendingProgressStore.record(for: $0) }
        let manifestUpdatedAt =
            canPushABSPosition
            ? PlaylistManifestService.read(from: folder)?.playbackState.updatedAt : nil
        let effectiveLocal = ABSProgressReconciler.effectiveLocalProgress(
            localTime: cumulativePlaybackTime,
            localUpdatedAt: manifestUpdatedAt,
            pending: canPushABSPosition ? pendingRecord : nil)
        let hasCheckpoint =
            persistence.getBookProgress(
                for: identity.bookID, folderURL: persistenceFolderURL) != nil
        Task { [weak self] in
            let remote: ABSMediaProgressResponse?
            do {
                remote = try await service.getProgress(itemID: identity.itemID)
            } catch {
                return
            }
            guard let self, self.audioEngine.isItemLoaded,
                self.absService === service
            else { return }
            let current = self.absProgressLoadIdentity
            if current == identity, remote == nil, !hasCheckpoint,
                self.state.pendingBookTimeSeek == nil
            {
                // ABS confirmed that starting from the default position is safe.
                self.state.absProgressTrust.confirmNoCheckpoint()
            }
            let decision = ABSProgressReconciler.decideForLoad(
                requested: identity, current: current,
                localTime: effectiveLocal.time, localUpdatedAt: effectiveLocal.updatedAt,
                localPositionTrusted: self.canPushABSPosition,
                remoteTime: remote?.currentTime,
                remoteUpdatedAt: remote?.lastUpdate.map(Double.init))
            switch decision {
            case .seekLocalTo(let target):
                if let pendingKey, let pendingRecord {
                    await self.ensureABSProgressPushCoordinator().discardPending(
                        for: pendingKey, upToSequence: pendingRecord.sequenceNumber)
                }
                self.seekToBookTimeFromABS(target)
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

    private func seekToBookTimeFromABS(_ target: Double) {
        guard target.isFinite, target >= 0 else { return }
        if !state.hasCompleteABSBookTimeline {
            state.pendingBookTimeSeek = target
            state.pendingBookTimeSeekSuppressesProgressPush = true
            return
        }
        if let resolved = state.bookTimeIndex.resolve(bookTime: target) {
            if resolved.trackIndex == currentIndex {
                playbackController.seek(toSeconds: resolved.offset, chosenByUser: false)
            } else if tracks.indices.contains(resolved.trackIndex) {
                state.pendingBookTimeSeek = target
                state.pendingBookTimeSeekSuppressesProgressPush = true
                playerLoadingCoordinator.prepareToPlay(
                    index: resolved.trackIndex, autoplay: isPlaying)
            }
            return
        }

        if state.shouldDeferBookTimeSeek(target) {
            state.pendingBookTimeSeek = target
            state.pendingBookTimeSeekSuppressesProgressPush = true
            return
        }

        if tracks.count == 1, target <= (durationSeconds ?? .greatestFiniteMagnitude) {
            playbackController.seek(toSeconds: target, chosenByUser: false)
        }
    }

    /// Download an ABS item into the local library and start loading it.
    func addFromAudiobookshelf(_ item: ABSLibraryItem) async throws {
        guard let service = makeAudiobookshelfService(), let db = databaseService else {
            throw ABSError.notConnected
        }
        guard let serverID = absServiceServerID ?? (try? absServerDAO?.current())?.id,
            !serverID.isEmpty
        else {
            throw ABSError.notConnected
        }
        let importer = ABSImportService(service: service, db: db, serverID: serverID)
        let book = try await db.withBackgroundOperation(name: "audiobookshelf import") {
            try await importer.prepareLocalFolder(for: item)
        }
        loadFolder(book.folderURL, autoplay: false)
    }
}

@MainActor
private final class ABSProgressBackgroundTaskHandle {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private let endTask: (UIBackgroundTaskIdentifier) -> Void

    init(
        name: String,
        start: (String, @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
        end: @escaping (UIBackgroundTaskIdentifier) -> Void
    ) {
        self.endTask = end
        self.identifier = start(name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.finish()
            }
        }
    }

    func finish() {
        guard identifier != .invalid else { return }
        let active = identifier
        identifier = .invalid
        endTask(active)
    }
}
