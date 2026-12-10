// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Pure last-write-wins conflict resolution between local playback progress and ABS's.
/// Timestamps are epoch ms. ABS is authoritative on a tie / when there is no local stamp.
nonisolated enum ABSProgressDecision: Equatable, Sendable {
    case seekLocalTo(Double)  // remote newer & meaningfully different — move the local playhead
    case pushLocal  // local newer (or no remote) — push local to ABS
    case noop  // already in sync
}

/// Minimal Sendable snapshot of remote ABS progress used for off-main reconciliation.
nonisolated struct ABSRemoteProgressSnapshot: Equatable, Sendable {
    let currentTime: Double?
    let updatedAtMs: Double?
}

nonisolated enum ABSProgressReconciler {
    /// Combines the current local position/timestamp with any durable pending ABS record for
    /// the same item so an unsent local checkpoint is not overshadowed by an older manifest stamp.
    static func effectiveLocalProgress(
        localTime: Double,
        localUpdatedAt: Double?,
        pending: ABSPendingProgressRecord?
    ) -> (time: Double, updatedAt: Double?) {
        guard let pending else { return (localTime, localUpdatedAt) }
        if let localUpdatedAt, localUpdatedAt > pending.updatedAtMs {
            return (localTime, localUpdatedAt)
        }
        return (pending.currentTime, pending.updatedAtMs)
    }

    static func decideForLoad(
        requested: ABSProgressLoadIdentity, current: ABSProgressLoadIdentity?,
        localTime: Double, localUpdatedAt: Double?, localPositionTrusted: Bool,
        remoteTime: Double?, remoteUpdatedAt: Double?
    ) -> ABSProgressDecision {
        guard requested == current else { return .noop }
        return decide(
            localTime: localTime, localUpdatedAt: localUpdatedAt,
            remoteTime: remoteTime, remoteUpdatedAt: remoteUpdatedAt,
            localPositionTrusted: localPositionTrusted)
    }

    static func decide(
        localTime: Double,
        localUpdatedAt: Double?,
        remoteTime: Double?,
        remoteUpdatedAt: Double?,
        thresholdSeconds: Double = 5,
        localPositionTrusted: Bool = true
    ) -> ABSProgressDecision {
        if !localPositionTrusted {
            guard let remoteTime, remoteTime.isFinite, remoteTime >= 0 else { return .noop }
            return .seekLocalTo(remoteTime)
        }
        guard let remoteTime, let remoteUpdatedAt else { return .pushLocal }
        guard let localUpdatedAt else {  // no local stamp → trust remote
            return abs(remoteTime - localTime) > thresholdSeconds ? .seekLocalTo(remoteTime) : .noop
        }
        if remoteUpdatedAt > localUpdatedAt {
            return abs(remoteTime - localTime) > thresholdSeconds ? .seekLocalTo(remoteTime) : .noop
        }
        if localUpdatedAt > remoteUpdatedAt { return .pushLocal }
        return .noop
    }
}
