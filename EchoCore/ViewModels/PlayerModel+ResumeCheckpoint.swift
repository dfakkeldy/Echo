// SPDX-License-Identifier: GPL-3.0-or-later
#if os(iOS)
import Foundation
import UIKit

extension PlayerModel {
    private static let resumeCheckpointErrorMessage = String(
        localized: "Couldn’t save your playback position. Storage may be full or unavailable."
    )

    var canEmitAutomaticResumeCheckpoint: Bool {
        audioEngine.isItemLoaded
            && state.absRestoreComplete
            && state.pendingBookTimeSeek == nil
            && canSaveABSCheckpoint
            && !resumeCheckpointPolicy.isRestoring
    }

    func dismissResumeCheckpointError() {
        state.resumeCheckpointError = nil
    }

    func suspendResumeCheckpointsForRestore() {
        resumeCheckpointPolicy.suspendForRestore()
    }

    func retryResumeCheckpoint() {
        guard audioEngine.isItemLoaded, state.absRestoreComplete,
            state.pendingBookTimeSeek == nil, canSaveABSCheckpoint,
            let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex)
        else { return }
        saveForcedResumeCheckpoint(
            bookID: bookURL.absoluteString,
            trackID: state.tracks[state.currentIndex].id,
            bookTime: cumulativePlaybackTime,
            folderURL: state.persistenceFolderURL,
            reason: .manualRetry,
            synchronous: false)
    }

    func seedResumeCheckpointBaseline(position: TimeInterval? = nil) {
        guard let bookURL = state.activeBookURL else { return }
        let bookID = bookURL.absoluteString
        if resumeCheckpointPolicy.activeBookID != bookID {
            state.resumeCheckpointError = nil
        }
        let trackID =
            state.tracks.indices.contains(state.currentIndex)
            ? state.tracks[state.currentIndex].id : nil
        let baseline = position ?? cumulativePlaybackTime
        resumeCheckpointPolicy.beginBook(
            bookID: bookID,
            trackID: trackID,
            position: baseline,
            chapterIndex: state.currentChapterIndex,
            wallTime: resumeCheckpointWallClock())
    }

    func handlePlaybackTickForResumeCheckpoint() {
        guard canEmitAutomaticResumeCheckpoint, !state.isManualSeeking,
            let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex)
        else { return }
        let trackID = state.tracks[state.currentIndex].id
        guard
            let checkpoint = resumeCheckpointPolicy.evaluateTick(
                bookID: bookURL.absoluteString,
                trackID: trackID,
                position: cumulativePlaybackTime,
                chapterIndex: state.currentChapterIndex,
                wallTime: resumeCheckpointWallClock(),
                folderURL: state.persistenceFolderURL)
        else { return }
        enqueueResumeCheckpoint(checkpoint)
    }

    func handleSeekCompletedForResumeCheckpoint() {
        guard canEmitAutomaticResumeCheckpoint,
            let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex)
        else { return }
        let trackID = state.tracks[state.currentIndex].id
        guard
            let checkpoint = resumeCheckpointPolicy.evaluateSeek(
                bookID: bookURL.absoluteString,
                trackID: trackID,
                to: cumulativePlaybackTime,
                chapterIndex: state.currentChapterIndex,
                wallTime: resumeCheckpointWallClock(),
                folderURL: state.persistenceFolderURL)
        else { return }
        enqueueResumeCheckpoint(checkpoint)
    }

    func handleChapterChangedForResumeCheckpoint(chapterIndex: Int) {
        guard canEmitAutomaticResumeCheckpoint, !state.isManualSeeking,
            let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex)
        else { return }
        let trackID = state.tracks[state.currentIndex].id
        guard
            let checkpoint = resumeCheckpointPolicy.evaluateChapterChange(
                bookID: bookURL.absoluteString,
                trackID: trackID,
                position: cumulativePlaybackTime,
                chapterIndex: chapterIndex,
                wallTime: resumeCheckpointWallClock(),
                folderURL: state.persistenceFolderURL)
        else { return }
        enqueueResumeCheckpoint(checkpoint)
    }

    func saveForcedResumeCheckpoint(
        bookID: String,
        trackID: String,
        bookTime: TimeInterval,
        folderURL: URL?,
        reason: ResumeCheckpoint.Reason,
        synchronous: Bool
    ) {
        guard
            let checkpoint = resumeCheckpointPolicy.makeForcedCheckpoint(
                bookID: bookID,
                trackID: trackID,
                position: bookTime,
                chapterIndex: state.currentChapterIndex,
                wallTime: resumeCheckpointWallClock(),
                folderURL: folderURL,
                reason: reason)
        else { return }

        if synchronous {
            let interval = Signposts.begin(Signposts.player, "ResumeCheckpoint")
            let outcome = resumeCheckpointWriter.writeSynchronously(checkpoint)
            interval.end()
            applyResumeCheckpointOutcome(outcome, for: checkpoint)
        } else {
            enqueueResumeCheckpoint(checkpoint)
        }
    }

    func enqueueResumeCheckpoint(_ checkpoint: ResumeCheckpoint) {
        let enqueueSpan = Signposts.begin(Signposts.player, "ResumeCheckpoint.Enqueue")
        let commitSpan = Signposts.begin(Signposts.player, "ResumeCheckpoint")
        resumeCheckpointWriter.enqueue(checkpoint) { [weak self] outcome in
            commitSpan.end()
            Task { @MainActor [weak self] in
                self?.applyResumeCheckpointOutcome(outcome, for: checkpoint)
            }
        }
        enqueueSpan.end()
    }

    func applyResumeCheckpointOutcome(
        _ outcome: ResumeCheckpointWriteOutcome,
        for checkpoint: ResumeCheckpoint
    ) {
        let transition = resumeCheckpointPolicy.recordOutcome(
            outcome, for: checkpoint, atWallTime: resumeCheckpointWallClock())
        switch transition {
        case .surfaced:
            let shouldAnnounce = state.resumeCheckpointError == nil
            let message = Self.resumeCheckpointErrorMessage
            state.resumeCheckpointError = message
            if shouldAnnounce {
                UIAccessibility.post(notification: .announcement, argument: message)
            }
        case .cleared:
            state.resumeCheckpointError = nil
        case .none:
            break
        }

        // C-3b: drive throttled ABS progress push and retry any pending ABS records from C-2's
        // committed checkpoints (pause/background/bookSwitch/trackChange push explicitly).
        if outcome.isCommitted {
            switch checkpoint.reason {
            case .periodicWall, .periodicMedia, .seek, .chapterChange, .manualRetry:
                maybePushABSProgress()
                retryPendingABSProgressIfNeeded()
            case .pause, .background, .bookSwitch, .trackChange:
                break
            }
        }
    }
}
#endif
