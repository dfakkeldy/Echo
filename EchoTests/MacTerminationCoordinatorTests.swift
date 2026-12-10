// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

/// C-10.11 (QA matrix rows P7 and C3): quitting the Mac app writes the resume
/// checkpoint and the pending Audiobookshelf record before AppKit is answered,
/// then replies exactly once, when the push ends or the deadline passes.
///
/// The deadline is fired by hand, so no test waits on the wall clock. The
/// `Echo macOS` wiring (`MacAppDelegate`, `MacPlayerModel.prepareForTermination`)
/// is not compiled into EchoTests and is checked against source text.
@MainActor
struct MacTerminationCoordinatorTests {
    /// Records each armed deadline so a test can fire it by hand.
    private final class ManualDeadline {
        private(set) var delays: [TimeInterval] = []
        private var pending: [@MainActor @Sendable () -> Void] = []

        func schedule(_ delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) {
            delays.append(delay)
            pending.append(fire)
        }

        func fire() {
            let due = pending
            pending = []
            for callback in due { callback() }
        }
    }

    /// The order in which the flush, the push and the reply happened.
    private final class EventLog {
        private(set) var events: [String] = []
        func record(_ event: String) { events.append(event) }
        var replies: Int { events.filter { $0 == "reply" }.count }
    }

    private nonisolated struct StubNetworkError: Error {}

    private func makeCoordinator(
        log: EventLog,
        deadline: ManualDeadline,
        flush: @escaping @MainActor () -> MacTerminationCoordinator.Push?
    ) -> MacTerminationCoordinator {
        MacTerminationCoordinator(
            flush: {
                log.record("flush")
                return flush()
            },
            scheduleDeadline: { delay, fire in deadline.schedule(delay, fire) },
            reply: { log.record("reply") })
    }

    private static func makeStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("echo-mac-quit-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("pending.json")
    }

    private static let key = ABSPendingProgressKey(
        serverID: "server-1", account: "reader", itemID: "item-1")

    // MARK: - Exactly one reply

    @Test func nothingToSaveQuitsNowWithoutArmingADeadline() {
        let log = EventLog()
        let deadline = ManualDeadline()
        let coordinator = makeCoordinator(log: log, deadline: deadline) { nil }

        #expect(coordinator.shouldTerminate() == .terminateNow)
        #expect(log.events == ["flush"])
        #expect(deadline.delays.isEmpty)
        #expect(coordinator.pushTask == nil)
    }

    @Test func fastPushRepliesOnceAfterTheFlush() async {
        let log = EventLog()
        let deadline = ManualDeadline()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            return { log.record("push") }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        // The flush ran before the answer; the reply waits for the push.
        #expect(log.events == ["flush"])
        #expect(deadline.delays == [MacTerminationCoordinator.defaultDeadline])
        #expect(MacTerminationCoordinator.defaultDeadline == 1)

        await coordinator.pushTask?.value
        #expect(log.events == ["flush", "push", "reply"])

        // The deadline still fires later; it must not reply a second time.
        deadline.fire()
        #expect(log.replies == 1)
    }

    @Test func hungPushRepliesAtTheDeadlineAndIgnoresTheLateCompletion() async {
        let log = EventLog()
        let deadline = ManualDeadline()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            return {
                for await _ in gate {}
                log.record("late push")
            }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        #expect(log.replies == 0)

        deadline.fire()
        #expect(log.events == ["flush", "reply"])

        release.finish()
        await coordinator.pushTask?.value
        #expect(log.events == ["flush", "reply", "late push"])
        #expect(log.replies == 1)
    }

    @Test func repeatedQuitWhileWaitingDoesNotFlushOrArmAgain() async {
        let log = EventLog()
        let deadline = ManualDeadline()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            return { for await _ in gate {} }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        #expect(coordinator.shouldTerminate() == .terminateLater)
        #expect(log.events == ["flush"])
        #expect(deadline.delays.count == 1)

        deadline.fire()
        release.finish()
        await coordinator.pushTask?.value
        #expect(log.replies == 1)
    }

    // MARK: - Pending ABS record (C-3b)

    @Test func failedPushRepliesOnceAndKeepsThePendingRecord() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let pushes = ABSProgressPushCoordinator(
            store: store, sendPatch: { _ in throw StubNetworkError() })
        let log = EventLog()
        let deadline = ManualDeadline()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            guard
                case .success = store.upsert(
                    key: Self.key, currentTime: 1_234, duration: 3_600, isFinished: false,
                    updatedAtMs: 1_000)
            else { return nil }
            return { _ = await pushes.flush(key: Self.key) }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        await coordinator.pushTask?.value
        #expect(log.replies == 1)

        // The next launch opens the store from disk and finds the record to retry.
        let relaunched = ABSPendingProgressStore(fileURL: storeURL)
        let record = try #require(relaunched.record(for: Self.key))
        #expect(record.currentTime == 1_234)
        #expect(record.needsReconcile)

        deadline.fire()
        #expect(log.replies == 1)
    }

    @Test func pushPastTheDeadlineLeavesTheRecordForTheNextLaunch() async throws {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let pushes = ABSProgressPushCoordinator(
            store: store,
            sendPatch: { _ in
                for await _ in gate {}
                throw StubNetworkError()
            })
        let log = EventLog()
        let deadline = ManualDeadline()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            guard
                case .success = store.upsert(
                    key: Self.key, currentTime: 2_000, duration: 3_600, isFinished: false,
                    updatedAtMs: 1_000)
            else { return nil }
            return { _ = await pushes.flush(key: Self.key) }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        // The record is on disk before AppKit gets the answer.
        #expect(ABSPendingProgressStore(fileURL: storeURL).record(for: Self.key) != nil)

        // The push hangs; the deadline replies and the app would exit here.
        deadline.fire()
        #expect(log.replies == 1)
        let relaunched = ABSPendingProgressStore(fileURL: storeURL)
        #expect(relaunched.record(for: Self.key)?.currentTime == 2_000)

        // A late failure neither replies again nor drops the record.
        release.finish()
        await coordinator.pushTask?.value
        #expect(log.replies == 1)
        #expect(ABSPendingProgressStore(fileURL: storeURL).record(for: Self.key) != nil)
    }

    @Test func successfulPushClearsTheRecordBeforeReplying() async {
        let storeURL = Self.makeStoreURL()
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }
        let store = ABSPendingProgressStore(fileURL: storeURL)
        let pushes = ABSProgressPushCoordinator(store: store, sendPatch: { _ in })
        let log = EventLog()
        let deadline = ManualDeadline()
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            guard
                case .success = store.upsert(
                    key: Self.key, currentTime: 42, duration: 3_600, isFinished: false,
                    updatedAtMs: 1_000)
            else { return nil }
            return { _ = await pushes.flush(key: Self.key) }
        }

        #expect(coordinator.shouldTerminate() == .terminateLater)
        await coordinator.pushTask?.value
        #expect(log.replies == 1)
        #expect(ABSPendingProgressStore(fileURL: storeURL).record(for: Self.key) == nil)
    }

    // MARK: - Resume checkpoint

    @Test func checkpointWrittenAtQuitIsWhatTheNextLaunchRestores() throws {
        let suiteName = "mac-quit-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let track = URL(fileURLWithPath: "/Books/Dune/02.mp3")
        let log = EventLog()
        let deadline = ManualDeadline()
        // A local (non-Audiobookshelf) book: the flush writes the checkpoint and
        // has nothing to push, so the app quits at once.
        let coordinator = makeCoordinator(log: log, deadline: deadline) {
            MacPlaybackResumeState(
                audiobookID: "file:///Books/Dune/",
                trackURL: track.absoluteString,
                trackIndex: 1,
                position: 1_812.5,
                updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
            ).save(to: defaults)
            return nil
        }

        #expect(coordinator.shouldTerminate() == .terminateNow)
        #expect(log.replies == 0)

        // Relaunch: a fresh defaults handle on the same suite, read the way
        // `MacPlayerModel.restoreResumePositionIfNeeded()` reads it.
        let relaunched = try #require(UserDefaults(suiteName: suiteName))
        let restored = try #require(MacPlaybackResumeState.load(from: relaunched))
        #expect(restored.matches(audiobookID: "file:///Books/Dune/", trackURL: track))
        #expect(
            restored.matchingTrackIndex(
                in: [URL(fileURLWithPath: "/Books/Dune/01.mp3"), track],
                audiobookID: "file:///Books/Dune/") == 1)
        #expect(restored.clampedPosition(duration: 3_600) == 1_812.5)
    }

    // MARK: - Production deadline

    @Test(.timeLimit(.minutes(1)))
    func mainQueueDeadlineFires() async {
        let (fired, signal) = AsyncStream<Void>.makeStream()
        MacTerminationCoordinator.scheduleOnMainQueue(after: 0.01) {
            signal.yield(())
            signal.finish()
        }
        var firings = 0
        for await _ in fired { firings += 1 }
        #expect(firings == 1)
    }

    /// The acceptance case end to end: a push that never finishes, the
    /// production main-queue deadline (no injected scheduler), one reply.
    @Test(.timeLimit(.minutes(1)))
    func productionDeadlineRepliesOnceWhenThePushHangs() async {
        let (fired, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var replies = 0
        let coordinator = MacTerminationCoordinator(
            deadline: 0.05,
            flush: { { for await _ in gate {} } },
            reply: {
                replies += 1
                signal.yield(())
            })

        #expect(coordinator.shouldTerminate() == .terminateLater)
        for await _ in fired { break }
        #expect(replies == 1)

        // The push finishing after the deadline does not reply again.
        release.finish()
        await coordinator.pushTask?.value
        #expect(replies == 1)
        signal.finish()
    }

    // MARK: - Quit flush policy

    @Test func playingBookIsSavedAndPushedAtQuit() {
        let plan = MacQuitFlushPolicy.plan(
            wasPlaying: true, trustedPosition: 120, lastPersistedPosition: 120)
        #expect(plan == MacQuitFlushPolicy.Plan(saveCheckpoint: true, pushProgress: true))
    }

    @Test func idlePausedBookWritesNothingAtQuit() {
        // Paused at the restored or last pushed position: re-saving it would
        // stamp it as new and rewind progress made on another device.
        #expect(
            MacQuitFlushPolicy.plan(
                wasPlaying: false, trustedPosition: 3_600, lastPersistedPosition: 3_600.2)
                == MacQuitFlushPolicy.Plan(saveCheckpoint: false, pushProgress: false))
        // No durable write known, or no trusted position: nothing to send.
        #expect(
            MacQuitFlushPolicy.plan(
                wasPlaying: false, trustedPosition: 3_600, lastPersistedPosition: nil)
                == MacQuitFlushPolicy.Plan(saveCheckpoint: false, pushProgress: false))
        #expect(
            MacQuitFlushPolicy.plan(
                wasPlaying: false, trustedPosition: nil, lastPersistedPosition: 10)
                == MacQuitFlushPolicy.Plan(saveCheckpoint: false, pushProgress: false))
    }

    @Test func pausedSeekTheThrottleHeldBackIsPushedAtQuit() {
        let plan = MacQuitFlushPolicy.plan(
            wasPlaying: false, trustedPosition: 900, lastPersistedPosition: 600)
        #expect(plan == MacQuitFlushPolicy.Plan(saveCheckpoint: false, pushProgress: true))
    }

    // MARK: - Mac wiring (source text)

    @Test func appDelegateRoutesQuitThroughTheCoordinator() throws {
        let app = try MacSource.read("Echo_macOSApp.swift")
        #expect(app.contains("MacAppDelegate.player = player"))
        #expect(app.contains("flush: { MacAppDelegate.player?.prepareForTermination() }"))
        #expect(app.contains("reply: { NSApp.reply(toApplicationShouldTerminate: true) }"))
        #expect(
            app.contains(
                "switch termination.shouldTerminate() { case .terminateNow: return .terminateNow case .terminateLater: return .terminateLater }"
            ))
        #expect(
            !app.contains(
                "func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateNow }"
            ))
    }

    @Test func quitFlushWritesCheckpointAndPendingRecordBeforePushing() throws {
        let model = try MacSource.read("Views/MacPlayerModel.swift")
        let start = try #require(model.range(of: "func prepareForTermination()"))
        let body = model[start.upperBound...]
        let checkpoint = try #require(body.range(of: "persistResumeState()"))
        let record = try #require(body.range(of: "persistPendingABSProgress(force: true)"))
        let push = try #require(body.range(of: "return { _ = await coordinator.flush(key: key) }"))
        #expect(checkpoint.lowerBound < record.lowerBound)
        #expect(record.lowerBound < push.lowerBound)
        // Only what the policy asks for is written: an idle paused book keeps
        // its saved timestamps.
        let wasPlaying = try #require(body.range(of: "let wasPlaying = isPlaying"))
        let pause = try #require(body.range(of: "player.pause()"))
        #expect(wasPlaying.lowerBound < pause.lowerBound)
        #expect(body.contains("if plan.saveCheckpoint, !absRestorePending {"))
        #expect(
            body.contains(
                "guard plan.pushProgress, let key = persistPendingABSProgress(force: true) else {"))

        let abs = try MacSource.read("Views/MacPlayerModel+Audiobookshelf.swift")
        #expect(
            abs.contains("func persistPendingABSProgress(force: Bool) -> ABSPendingProgressKey?"))
        #expect(
            abs.contains("guard let key = persistPendingABSProgress(force: force) else { return }"))
        #expect(abs.contains("absLastPersistedPosition = current"))
    }

    @Test func pausedReaderKeepsTheBlockHighlighted() throws {
        let feed = try MacSource.read("Views/MacReaderFeedView.swift")
        let start = try #require(feed.range(of: "private func trackCurrentBlock() async {"))
        let end = try #require(feed[start.upperBound...].range(of: "// MARK: - Block Card Views"))
        let loop = feed[start.upperBound..<end.lowerBound]
        // The highlight is resolved whenever the playhead is past zero, playing
        // or paused; only the chapter auto-expand waits for playback.
        #expect(!loop.contains("if player.isPlaying, time > 0 {"))
        #expect(loop.contains("if time > 0 {"))
        #expect(loop.contains("if isPlaying, let playingID = currentBlockID,"))
        // A paused playhead does not move, so the poll must also re-resolve when
        // a new timeline lands; `loadRevision` moves before the snapshot does.
        #expect(loop.contains("previousRevision == timelineRevision"))
        #expect(!loop.contains("previousRevision == loadRevision"))
        #expect(feed.contains("wordIndex = snapshot.playback.wordIndex timelineRevision &+= 1"))
        #expect(feed.contains("wordIndex = .init(rows: []) timelineRevision &+= 1"))
    }
}
