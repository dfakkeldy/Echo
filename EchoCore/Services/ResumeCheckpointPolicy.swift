// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// Immutable playback resume checkpoint passed to the serial checkpoint writer.
nonisolated struct ResumeCheckpoint: Equatable, Sendable {
    enum Reason: String, Equatable, Sendable {
        case periodicWall
        case periodicMedia
        case seek
        case chapterChange
        case pause
        case background
        case bookSwitch
        case trackChange
        case manualRetry
    }

    let bookID: String
    let trackID: String
    /// Book-absolute playback offset in seconds.
    let offset: TimeInterval
    /// Folder URL when the book persists a `.echoplaylist.json` manifest; `nil` for direct files.
    let folderURL: URL?
    let sequenceNumber: UInt64
    let reason: Reason
    let triggeredAtWallTime: TimeInterval
}

/// Result of attempting to commit one `ResumeCheckpoint` through `ResumeCheckpointWriter`.
nonisolated enum ResumeCheckpointWriteOutcome: Sendable {
    case committed
    case droppedStale(lastWrittenSequence: UInt64)
    case failed(Error)

    var isCommitted: Bool {
        if case .committed = self { return true }
        return false
    }

    var isDroppedStale: Bool {
        if case .droppedStale = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// UI error transition produced when recording a checkpoint write outcome.
nonisolated enum ResumeCheckpointFailureTransition: Equatable, Sendable {
    case none
    case surfaced(consecutiveFailures: Int)
    case cleared
}

/// Pure, deterministic policy deciding when to emit a durable resume checkpoint.
///
/// Triggers every 15 seconds of wall time *or* 15 seconds of media time, whichever comes first
/// (so 3x speed saves every 5 wall seconds), after a jump of more than 5 seconds, and on chapter
/// or track changes. Tracks durable commit outcomes so consecutive write failures retry on the
/// next checkpoint and surface a visible error after 3 failures in a row.
///
/// Automatic triggers (`evaluateTick`, `evaluateSeek`, `evaluateChapterChange`) remain gated off
/// until `beginBook` establishes a settled post-restore baseline for that book, preventing an
/// incomplete restore from overwriting a saved position.
nonisolated struct ResumeCheckpointPolicy: Sendable {
    static let defaultWallInterval: TimeInterval = 15.0
    static let defaultMediaInterval: TimeInterval = 15.0
    static let defaultJumpThreshold: TimeInterval = 5.0
    static let defaultFailureAlertThreshold: Int = 3

    let wallInterval: TimeInterval
    let mediaInterval: TimeInterval
    let jumpThreshold: TimeInterval
    let failureAlertThreshold: Int

    private(set) var activeBookID: String?
    private(set) var isRestoring: Bool = false
    private(set) var nextSequenceNumber: UInt64 = 1

    private(set) var lastCommittedCheckpoint: ResumeCheckpoint?
    private(set) var lastCommittedPosition: TimeInterval?
    private(set) var lastCommittedWallTime: TimeInterval?

    private var lastAttemptPosition: TimeInterval?
    private var lastAttemptWallTime: TimeInterval?
    private var lastObservedPosition: TimeInterval?
    private var lastObservedChapterIndex: Int?
    private var lastObservedTrackID: String?
    private var highestRecordedOutcomeSequence: UInt64 = 0

    private(set) var consecutiveFailureCount: Int = 0

    var shouldSurfaceFailure: Bool {
        consecutiveFailureCount >= failureAlertThreshold
    }

    init(
        wallInterval: TimeInterval = defaultWallInterval,
        mediaInterval: TimeInterval = defaultMediaInterval,
        jumpThreshold: TimeInterval = defaultJumpThreshold,
        failureAlertThreshold: Int = defaultFailureAlertThreshold
    ) {
        self.wallInterval = wallInterval
        self.mediaInterval = mediaInterval
        self.jumpThreshold = jumpThreshold
        self.failureAlertThreshold = max(1, failureAlertThreshold)
    }

    /// Suspends automatic triggers while a book or track load/restore seek is in flight.
    mutating func suspendForRestore() {
        isRestoring = true
    }

    /// Seeds the policy baseline for a book once its restored or initial position is settled.
    /// Keeps `nextSequenceNumber` monotonic across book switches so delayed writes from an
    /// earlier session of the same book can never outrank a newer checkpoint, and preserves
    /// `consecutiveFailureCount` across track changes within the same book.
    mutating func beginBook(
        bookID: String,
        trackID: String?,
        position: TimeInterval,
        chapterIndex: Int?,
        wallTime: TimeInterval
    ) {
        let safePosition = position.isFinite && position >= 0 ? position : 0
        let isSameBook = activeBookID == bookID
        activeBookID = bookID
        isRestoring = false
        lastCommittedPosition = safePosition
        lastCommittedWallTime = wallTime
        lastAttemptPosition = safePosition
        lastAttemptWallTime = wallTime
        lastObservedPosition = safePosition
        lastObservedChapterIndex = chapterIndex
        lastObservedTrackID = trackID
        if !isSameBook {
            lastCommittedCheckpoint = nil
            highestRecordedOutcomeSequence = 0
            consecutiveFailureCount = 0
        }
    }

    /// Evaluates a periodic playback tick. Returns an immutable checkpoint when the wall-time,
    /// media-time, jump, or chapter-change rule fires. Returns `nil` until `beginBook` settles
    /// the current book.
    mutating func evaluateTick(
        bookID: String,
        trackID: String,
        position: TimeInterval,
        chapterIndex: Int?,
        wallTime: TimeInterval,
        folderURL: URL? = nil
    ) -> ResumeCheckpoint? {
        guard !isRestoring, activeBookID == bookID,
            position.isFinite, position >= 0, wallTime.isFinite
        else { return nil }

        let previousPosition = lastObservedPosition
        let previousChapter = lastObservedChapterIndex
        let previousTrack = lastObservedTrackID

        let reason = triggerReason(
            position: position,
            previousPosition: previousPosition,
            trackID: trackID,
            previousTrackID: previousTrack,
            chapterIndex: chapterIndex,
            previousChapterIndex: previousChapter,
            wallTime: wallTime)

        lastObservedPosition = position
        if chapterIndex != nil {
            lastObservedChapterIndex = chapterIndex
        }
        lastObservedTrackID = trackID

        guard let reason else { return nil }
        return emitCheckpoint(
            bookID: bookID, trackID: trackID, offset: position, folderURL: folderURL,
            reason: reason, wallTime: wallTime)
    }

    /// Evaluates a completed seek. Emits a checkpoint when the jump exceeds `jumpThreshold`,
    /// crosses a chapter/track boundary, or crosses the periodic wall/media interval.
    mutating func evaluateSeek(
        bookID: String,
        trackID: String,
        from previousPosition: TimeInterval? = nil,
        to newPosition: TimeInterval,
        chapterIndex: Int?,
        wallTime: TimeInterval,
        folderURL: URL? = nil
    ) -> ResumeCheckpoint? {
        guard !isRestoring, activeBookID == bookID,
            newPosition.isFinite, newPosition >= 0, wallTime.isFinite
        else { return nil }

        let basePosition = previousPosition ?? lastObservedPosition ?? lastAttemptPosition
        let previousChapter = lastObservedChapterIndex
        let previousTrack = lastObservedTrackID

        let reason = triggerReason(
            position: newPosition,
            previousPosition: basePosition,
            trackID: trackID,
            previousTrackID: previousTrack,
            chapterIndex: chapterIndex,
            previousChapterIndex: previousChapter,
            wallTime: wallTime)

        lastObservedPosition = newPosition
        if chapterIndex != nil {
            lastObservedChapterIndex = chapterIndex
        }
        lastObservedTrackID = trackID

        guard let reason else { return nil }
        return emitCheckpoint(
            bookID: bookID, trackID: trackID, offset: newPosition, folderURL: folderURL,
            reason: reason, wallTime: wallTime)
    }

    /// Evaluates an explicit chapter transition.
    mutating func evaluateChapterChange(
        bookID: String,
        trackID: String,
        position: TimeInterval,
        chapterIndex: Int?,
        wallTime: TimeInterval,
        folderURL: URL? = nil
    ) -> ResumeCheckpoint? {
        guard !isRestoring, activeBookID == bookID,
            position.isFinite, position >= 0, wallTime.isFinite
        else { return nil }

        let chapterChanged =
            lastObservedChapterIndex != nil
            && chapterIndex != nil
            && lastObservedChapterIndex != chapterIndex
        let trackChanged = lastObservedTrackID != nil && lastObservedTrackID != trackID

        lastObservedPosition = position
        if chapterIndex != nil {
            lastObservedChapterIndex = chapterIndex
        }
        lastObservedTrackID = trackID

        guard chapterChanged || trackChanged else { return nil }
        return emitCheckpoint(
            bookID: bookID, trackID: trackID, offset: position, folderURL: folderURL,
            reason: .chapterChange, wallTime: wallTime)
    }

    /// Emits a forced checkpoint for pause, backgrounding, book switch, track change, or retry.
    mutating func makeForcedCheckpoint(
        bookID: String,
        trackID: String,
        position: TimeInterval,
        chapterIndex: Int?,
        wallTime: TimeInterval,
        folderURL: URL? = nil,
        reason: ResumeCheckpoint.Reason
    ) -> ResumeCheckpoint? {
        guard position.isFinite, position >= 0, wallTime.isFinite else { return nil }

        if activeBookID == bookID {
            lastObservedPosition = position
            if chapterIndex != nil {
                lastObservedChapterIndex = chapterIndex
            }
            lastObservedTrackID = trackID
        }

        return emitCheckpoint(
            bookID: bookID, trackID: trackID, offset: position, folderURL: folderURL,
            reason: reason, wallTime: wallTime, updateBookBaselines: activeBookID == bookID)
    }

    /// Records the durable outcome returned by `ResumeCheckpointWriter`.
    /// Ignores outcomes for sequences older than or equal to the highest already-recorded
    /// outcome so a late async commit can never clear a newer failure, and a late failure
    /// can never tarnish a newer commit.
    @discardableResult
    mutating func recordOutcome(
        _ outcome: ResumeCheckpointWriteOutcome,
        for checkpoint: ResumeCheckpoint,
        atWallTime wallTime: TimeInterval
    ) -> ResumeCheckpointFailureTransition {
        guard checkpoint.bookID == activeBookID else { return .none }
        guard checkpoint.sequenceNumber > highestRecordedOutcomeSequence else { return .none }
        highestRecordedOutcomeSequence = checkpoint.sequenceNumber

        switch outcome {
        case .committed:
            lastCommittedCheckpoint = checkpoint
            lastCommittedPosition = checkpoint.offset
            // Anchor wall time to the earlier of trigger or commit time so commit latency
            // never drifts the next periodic checkpoint past the 15s budget.
            lastCommittedWallTime = min(checkpoint.triggeredAtWallTime, wallTime)
            let wasSurfaced = shouldSurfaceFailure
            consecutiveFailureCount = 0
            return wasSurfaced ? .cleared : .none

        case .droppedStale:
            return .none

        case .failed:
            consecutiveFailureCount += 1
            if consecutiveFailureCount >= failureAlertThreshold {
                return .surfaced(consecutiveFailures: consecutiveFailureCount)
            }
            return .none
        }
    }

    // MARK: - Private helpers

    private func triggerReason(
        position: TimeInterval,
        previousPosition: TimeInterval?,
        trackID: String,
        previousTrackID: String?,
        chapterIndex: Int?,
        previousChapterIndex: Int?,
        wallTime: TimeInterval
    ) -> ResumeCheckpoint.Reason? {
        if let prevTrack = previousTrackID, prevTrack != trackID {
            return .chapterChange
        }
        if let prevChapter = previousChapterIndex, let nextChapter = chapterIndex,
            prevChapter != nextChapter
        {
            return .chapterChange
        }
        if let prev = previousPosition, abs(position - prev) > jumpThreshold {
            return .seek
        }

        let referencePosition = lastAttemptPosition ?? lastCommittedPosition ?? position
        if abs(position - referencePosition) >= mediaInterval {
            return .periodicMedia
        }

        let referenceWallTime = lastAttemptWallTime ?? lastCommittedWallTime ?? wallTime
        if wallTime - referenceWallTime >= wallInterval {
            return .periodicWall
        }

        return nil
    }

    private mutating func emitCheckpoint(
        bookID: String,
        trackID: String,
        offset: TimeInterval,
        folderURL: URL?,
        reason: ResumeCheckpoint.Reason,
        wallTime: TimeInterval,
        updateBookBaselines: Bool = true
    ) -> ResumeCheckpoint {
        let sequence = nextSequenceNumber
        nextSequenceNumber &+= 1
        if updateBookBaselines {
            lastAttemptPosition = offset
            lastAttemptWallTime = wallTime
        }
        return ResumeCheckpoint(
            bookID: bookID,
            trackID: trackID,
            offset: offset,
            folderURL: folderURL,
            sequenceNumber: sequence,
            reason: reason,
            triggeredAtWallTime: wallTime)
    }
}

/// Serializes resume checkpoint writes off the main actor, drops stale out-of-order checkpoints
/// per book, and shares `PlaylistManifestService.serialQueue` by default so manifest updates
/// cannot race one another.
nonisolated final class ResumeCheckpointWriter: @unchecked Sendable {
    private static let logger = Logger(subsystem: Logger.echoSubsystem, category: "Persistence")

    private let queue: DispatchQueue
    private let queueKey: DispatchSpecificKey<UInt8>?
    private let writeCheckpoint: @Sendable (ResumeCheckpoint) -> Result<Void, Error>
    private var lastWrittenSequenceByBook: [String: UInt64] = [:]

    init(
        queue: DispatchQueue = PlaylistManifestService.serialQueue,
        writeCheckpoint: @escaping @Sendable (ResumeCheckpoint) -> Result<Void, Error>
    ) {
        self.queue = queue
        self.writeCheckpoint = writeCheckpoint
        if queue === PlaylistManifestService.serialQueue {
            self.queueKey = nil
        } else {
            let key = DispatchSpecificKey<UInt8>()
            queue.setSpecific(key: key, value: 1)
            self.queueKey = key
        }
    }

    deinit {
        if let queueKey {
            queue.setSpecific(key: queueKey, value: nil)
        }
    }

    /// Enqueues a checkpoint asynchronously onto the serial writer queue.
    func enqueue(
        _ checkpoint: ResumeCheckpoint,
        completion: (@Sendable (ResumeCheckpointWriteOutcome) -> Void)? = nil
    ) {
        queue.async { [self] in
            let outcome = self.performWriteLocked(checkpoint)
            completion?(outcome)
        }
    }

    /// Applies a checkpoint synchronously on the serial writer queue (used on pause, backgrounding,
    /// and book/track switches so the durable write completes before suspension or state teardown).
    @discardableResult
    func writeSynchronously(_ checkpoint: ResumeCheckpoint) -> ResumeCheckpointWriteOutcome {
        performOnQueue {
            performWriteLocked(checkpoint)
        }
    }

    /// Waits for all previously enqueued checkpoint writes to finish.
    func flush() {
        performOnQueue {}
    }

    /// Returns the highest committed sequence number written for `bookID`, if any.
    func lastWrittenSequence(for bookID: String) -> UInt64? {
        performOnQueue {
            lastWrittenSequenceByBook[bookID]
        }
    }

    private func performOnQueue<T>(_ body: () -> T) -> T {
        if let queueKey {
            if DispatchQueue.getSpecific(key: queueKey) != nil {
                return body()
            }
            return queue.sync(execute: body)
        }
        return PlaylistManifestService.performSerialized(body)
    }

    private func performWriteLocked(_ checkpoint: ResumeCheckpoint) -> ResumeCheckpointWriteOutcome {
        if let lastWritten = lastWrittenSequenceByBook[checkpoint.bookID],
            checkpoint.sequenceNumber <= lastWritten
        {
            return .droppedStale(lastWrittenSequence: lastWritten)
        }

        let result = writeCheckpoint(checkpoint)
        switch result {
        case .success:
            lastWrittenSequenceByBook[checkpoint.bookID] = checkpoint.sequenceNumber
            return .committed
        case .failure(let error):
            Self.logger.error(
                "Resume checkpoint write failed (reason=\(checkpoint.reason.rawValue, privacy: .public), seq=\(checkpoint.sequenceNumber, privacy: .public)): \(error.localizedDescription, privacy: .private)"
            )
            return .failed(error)
        }
    }
}
