// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Sequences the Mac quit so progress is durable before the app exits (C-10.11).
///
/// AppKit gives no time for async work after `applicationWillTerminate`, and
/// `applicationShouldTerminate` used to answer `.terminateNow`, so a quit kept
/// only the last throttled checkpoint and never pushed pending Audiobookshelf
/// progress. The quit now runs through here:
///
/// 1. `flush` runs synchronously, before AppKit gets an answer. It writes the
///    resume checkpoint and, for an Audiobookshelf book, the durable pending
///    progress record (C-3b).
/// 2. With nothing to push, the answer is `.terminateNow` and `reply` is never
///    called.
/// 3. Otherwise the answer is `.terminateLater`. The push starts, a deadline is
///    armed, and `reply` fires exactly once: when the push returns (success or
///    failure) or when the deadline passes, whichever comes first. A push that
///    returns after the deadline changes nothing. The pending store keeps the
///    record until a push succeeds, so the next launch retries it.
///
/// There is no AppKit here, so EchoTests can drive every path with a manual
/// deadline. `MacAppDelegate` maps `Decision` onto `NSApplication.TerminateReply`
/// and supplies `reply(toApplicationShouldTerminate: true)` as `reply`.
@MainActor
final class MacTerminationCoordinator {
    /// The two `NSApplication.TerminateReply` answers this coordinator gives.
    enum Decision: Equatable {
        case terminateNow
        case terminateLater
    }

    /// Work started after the synchronous flush, such as the ABS progress push.
    typealias Push = @MainActor @Sendable () async -> Void
    /// Arms a one-shot callback `delay` seconds from now. `fire` must run
    /// asynchronously, after the scheduler returns, as the main-queue
    /// scheduler does; `shouldTerminate()` relies on it to answer
    /// `.terminateLater` before any reply.
    typealias DeadlineScheduler =
        @MainActor (_ delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) ->
        Void

    /// How long AppKit waits for the push before the app quits anyway.
    static let defaultDeadline: TimeInterval = 1

    private enum Phase {
        case idle
        case waiting
        case replied
    }

    private let deadline: TimeInterval
    private let flush: @MainActor () -> Push?
    private let scheduleDeadline: DeadlineScheduler
    private let reply: @MainActor () -> Void
    private var phase = Phase.idle

    /// The running push, if any. Exposed so tests can await its end.
    private(set) var pushTask: Task<Void, Never>?

    /// - Parameters:
    ///   - deadline: Seconds AppKit waits for the push.
    ///   - flush: Synchronously writes the resume checkpoint and any pending
    ///     ABS record, then returns the push to attempt, or `nil` when there is
    ///     nothing to send.
    ///   - scheduleDeadline: Arms the deadline. Production uses
    ///     `scheduleOnMainQueue(after:_:)`; tests fire it by hand.
    ///   - reply: Tells AppKit to finish quitting. Called at most once.
    init(
        deadline: TimeInterval = MacTerminationCoordinator.defaultDeadline,
        flush: @escaping @MainActor () -> Push?,
        scheduleDeadline: @escaping DeadlineScheduler = MacTerminationCoordinator
            .scheduleOnMainQueue,
        reply: @escaping @MainActor () -> Void
    ) {
        self.deadline = deadline
        self.flush = flush
        self.scheduleDeadline = scheduleDeadline
        self.reply = reply
    }

    /// The answer for `applicationShouldTerminate`. The flush has finished, and
    /// its records are on disk, by the time this returns.
    func shouldTerminate() -> Decision {
        switch phase {
        case .waiting:
            // AppKit asked again while it already waits for us. The pending
            // reply answers both requests; do not flush or arm a second deadline.
            return .terminateLater
        case .replied:
            return .terminateNow
        case .idle:
            break
        }
        guard let push = flush() else { return .terminateNow }
        phase = .waiting
        scheduleDeadline(deadline) { [weak self] in
            self?.finish()
        }
        pushTask = Task { [weak self] in
            await push()
            self?.finish()
        }
        return .terminateLater
    }

    /// Replies once. Whichever of the push and the deadline ends second finds
    /// the phase already `.replied` and does nothing.
    private func finish() {
        guard phase == .waiting else { return }
        phase = .replied
        reply()
    }

    /// The production deadline.
    ///
    /// After `.terminateLater`, AppKit runs the main run loop in
    /// `NSModalPanelRunLoopMode` until it gets
    /// `reply(toApplicationShouldTerminate:)`. A `Timer` made with
    /// `Timer.scheduledTimer` is in `.default` mode only, so it would not fire
    /// during that wait. The main dispatch queue is serviced in every common
    /// run-loop mode, and AppKit makes `NSModalPanelRunLoopMode` a common mode,
    /// so `DispatchQueue.main.asyncAfter` fires on time while AppKit waits. The
    /// push's main-actor hops (`MacPlayerModel` is main-actor) go through the
    /// same main queue.
    static func scheduleOnMainQueue(
        after delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { fire() }
        }
    }
}

/// What the quit flush writes (C-10.11).
///
/// A book playing at quit is saved and pushed: its position is new, and so is
/// the time stamped on it. A paused book was saved when it paused or seeked.
/// Saving it again would stamp an old position as new, and Audiobookshelf
/// progress made since on another device would then lose to it, at the quit
/// push or at the next launch's reconcile. A paused book is pushed only when
/// its trusted position moved since the last durable write, which happens
/// when the push throttle held back a paused seek.
nonisolated enum MacQuitFlushPolicy {
    nonisolated struct Plan: Equatable, Sendable {
        var saveCheckpoint: Bool
        var pushProgress: Bool
    }

    /// Positions closer than this count as unchanged.
    static let movedThreshold: Double = 0.5

    static func plan(
        wasPlaying: Bool, trustedPosition: Double?, lastPersistedPosition: Double?
    ) -> Plan {
        if wasPlaying { return Plan(saveCheckpoint: true, pushProgress: true) }
        guard let trustedPosition, let lastPersistedPosition else {
            return Plan(saveCheckpoint: false, pushProgress: false)
        }
        let moved = abs(trustedPosition - lastPersistedPosition) > movedThreshold
        return Plan(saveCheckpoint: false, pushProgress: moved)
    }
}
