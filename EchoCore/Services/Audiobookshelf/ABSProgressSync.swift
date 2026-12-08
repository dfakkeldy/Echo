// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Pure, testable policy helpers for ABS progress push throttling + finished detection.
enum ABSProgressSync {
    /// Throttle: push only while playing and at most once per `minInterval` seconds.
    static func shouldPush(
        now: TimeInterval,
        lastPushAt: TimeInterval?,
        minInterval: TimeInterval,
        isPlaying: Bool
    ) -> Bool {
        guard isPlaying else { return false }
        guard let lastPushAt else { return true }
        return now - lastPushAt >= minInterval
    }

    /// "Finished" once within ~15s of the end (or past it).
    static func isFinished(currentTime: Double, duration: Double, tailSeconds: Double = 15) -> Bool
    {
        guard currentTime > 0, duration > 0 else { return false }
        return currentTime >= duration - tailSeconds
    }
}

/// A response can act only on the exact playback load and server that requested it.
struct ABSProgressLoadIdentity: Equatable {
    let bookID: String
    let serverID: String
    let itemID: String
    let generation: UUID
}

/// Reset before replacing a player item. A default playhead is not a checkpoint.
struct ABSProgressTrust {
    private(set) var generation = UUID()
    private(set) var isTrusted = false
    private var confirmedNoCheckpoint = false

    mutating func beginLoad() {
        generation = UUID()
        isTrusted = false
        confirmedNoCheckpoint = false
    }

    mutating func acceptPosition() {
        isTrusted = true
    }

    mutating func choosePosition() {
        generation = UUID()
        acceptPosition()
    }

    mutating func confirmNoCheckpoint() {
        confirmedNoCheckpoint = true
    }

    func canPush(position: Double, restorePending: Bool) -> Bool {
        !restorePending && position.isFinite && position >= 0
            && (isTrusted || (confirmedNoCheckpoint && position > 0))
    }
}
