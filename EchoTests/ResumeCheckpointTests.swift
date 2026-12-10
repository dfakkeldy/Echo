// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

@Suite struct ResumeCheckpointTests {
    private struct SimulatedWriteError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - Policy tests (all speed presets, seek, chapter change, failure surfacing)

    @Test func allSpeedPresetsStayWithinTwentyMediaSecondLossBound() {
        let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]
        let tickStep: TimeInterval = 0.5
        let commitDelay: TimeInterval = 0.25  // C-2 commit budget <= 250 ms
        let totalWallSeconds: TimeInterval = 90.0

        for speed in speeds {
            var policy = ResumeCheckpointPolicy()
            let bookID = "book-\(speed)"
            let trackID = "track-1"
            policy.beginBook(
                bookID: bookID, trackID: trackID, position: 0, chapterIndex: 0, wallTime: 0)

            var durablePosition: TimeInterval = 0
            var pendingCommits: [(commitAt: TimeInterval, checkpoint: ResumeCheckpoint)] = []
            var maxObservedMediaLoss: TimeInterval = 0
            var checkpointCount = 0

            var wall: TimeInterval = 0
            while wall <= totalWallSeconds {
                let media = wall * speed

                // Commit any writes whose delay elapsed at or before this tick.
                let ready = pendingCommits.filter { $0.commitAt <= wall }
                pendingCommits.removeAll { $0.commitAt <= wall }
                for item in ready {
                    durablePosition = item.checkpoint.offset
                    _ = policy.recordOutcome(
                        .committed, for: item.checkpoint, atWallTime: item.commitAt)
                }

                // Measure loss from the last durable commit (NOT the last trigger).
                let loss = media - durablePosition
                maxObservedMediaLoss = max(maxObservedMediaLoss, loss)
                #expect(
                    loss <= 20.0,
                    "At speed \(speed)x, wall \(wall)s, media \(media)s, durable \(durablePosition)s exceeded 20s loss bound (\(loss)s)"
                )

                if let checkpoint = policy.evaluateTick(
                    bookID: bookID, trackID: trackID, position: media, chapterIndex: 0,
                    wallTime: wall)
                {
                    checkpointCount += 1
                    pendingCommits.append((wall + commitDelay, checkpoint))
                }

                wall += tickStep
            }

            #expect(checkpointCount >= 5, "Expected periodic checkpoints at speed \(speed)x")
            #expect(maxObservedMediaLoss <= 20.0)
        }
    }

    @Test func wallTimeBoundFiresAtFifteenSecondsForSlowPlayback() {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-slow", trackID: "t1", position: 0, chapterIndex: 0, wallTime: 0)

        // At 0.5x speed, wall time hits 15s when media is only 7.5s.
        for step in 1..<30 {
            let wall = Double(step) * 0.5
            let cp = policy.evaluateTick(
                bookID: "book-slow", trackID: "t1", position: wall * 0.5, chapterIndex: 0,
                wallTime: wall)
            #expect(cp == nil)
        }

        let triggered = policy.evaluateTick(
            bookID: "book-slow", trackID: "t1", position: 7.5, chapterIndex: 0, wallTime: 15.0)
        #expect(triggered?.reason == .periodicWall)
        #expect(triggered?.offset == 7.5)
    }

    @Test func mediaTimeBoundFiresAtFiveWallSecondsForThreeXSpeed() {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-3x", trackID: "t1", position: 0, chapterIndex: 0, wallTime: 0)

        for step in 1..<10 {
            let wall = Double(step) * 0.5
            let cp = policy.evaluateTick(
                bookID: "book-3x", trackID: "t1", position: wall * 3.0, chapterIndex: 0,
                wallTime: wall)
            #expect(cp == nil)
        }

        let triggered = policy.evaluateTick(
            bookID: "book-3x", trackID: "t1", position: 15.0, chapterIndex: 0, wallTime: 5.0)
        #expect(triggered?.reason == .periodicMedia)
        #expect(triggered?.offset == 15.0)
    }

    @Test func automaticTriggersReturnNilUntilBeginBookAndWhileSuspendedForRestore() {
        var policy = ResumeCheckpointPolicy()

        // Before beginBook, automatic triggers must never self-seed or emit checkpoints.
        #expect(
            policy.evaluateTick(
                bookID: "book-unseeded", trackID: "t1", position: 30, chapterIndex: 1, wallTime: 20)
                == nil)
        #expect(
            policy.evaluateSeek(
                bookID: "book-unseeded", trackID: "t1", to: 100, chapterIndex: 2, wallTime: 21)
                == nil)
        #expect(
            policy.evaluateChapterChange(
                bookID: "book-unseeded", trackID: "t1", position: 100, chapterIndex: 3, wallTime: 22)
                == nil)

        policy.beginBook(
            bookID: "book-unseeded", trackID: "t1", position: 100, chapterIndex: 1, wallTime: 25)
        policy.suspendForRestore()

        // While restore is in flight, tick/seek/chapter-change must stay silent.
        #expect(
            policy.evaluateTick(
                bookID: "book-unseeded", trackID: "t1", position: 130, chapterIndex: 2, wallTime: 45)
                == nil)
        #expect(
            policy.evaluateSeek(
                bookID: "book-unseeded", trackID: "t1", to: 200, chapterIndex: 3, wallTime: 46)
                == nil)
        #expect(
            policy.evaluateChapterChange(
                bookID: "book-unseeded", trackID: "t1", position: 200, chapterIndex: 4, wallTime: 47)
                == nil)
    }

    @Test func seekOverFiveSecondsTriggersImmediatelyWhileSmallSeekWaits() {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-seek", trackID: "t1", position: 100, chapterIndex: 0, wallTime: 0)

        let smallSeek = policy.evaluateSeek(
            bookID: "book-seek", trackID: "t1", to: 105.0, chapterIndex: 0, wallTime: 1.0)
        #expect(smallSeek == nil)

        let largeForwardSeek = policy.evaluateSeek(
            bookID: "book-seek", trackID: "t1", to: 111.0, chapterIndex: 0, wallTime: 2.0)
        #expect(largeForwardSeek?.reason == .seek)
        #expect(largeForwardSeek?.offset == 111.0)

        let largeBackwardRestart = policy.evaluateSeek(
            bookID: "book-seek", trackID: "t1", to: 0.0, chapterIndex: 0, wallTime: 3.0)
        #expect(largeBackwardRestart?.reason == .seek)
        #expect(largeBackwardRestart?.offset == 0.0)
    }

    @Test func chapterChangeTriggersCheckpointWithoutSpuriousInitialLoadTrigger() {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-ch", trackID: "t1", position: 0, chapterIndex: nil, wallTime: 0)

        // First resolved chapter (nil -> 0) is initial metadata load, not a chapter change.
        let initial = policy.evaluateChapterChange(
            bookID: "book-ch", trackID: "t1", position: 1.0, chapterIndex: 0, wallTime: 1.0)
        #expect(initial == nil)

        // Transition 0 -> 1 triggers immediately.
        let changed = policy.evaluateChapterChange(
            bookID: "book-ch", trackID: "t1", position: 2.0, chapterIndex: 1, wallTime: 2.0)
        #expect(changed?.reason == .chapterChange)
        #expect(changed?.offset == 2.0)

        // Immediate tick in the same chapter does not duplicate.
        let nextTick = policy.evaluateTick(
            bookID: "book-ch", trackID: "t1", position: 2.5, chapterIndex: 1, wallTime: 2.5)
        #expect(nextTick == nil)
    }

    @Test func threeConsecutiveFailuresSurfaceErrorAndSubsequentCommitClearsIt() throws {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-err", trackID: "t1", position: 0, chapterIndex: 0, wallTime: 0)
        let err = SimulatedWriteError(message: "disk full")

        let maybeCP1 = policy.evaluateTick(
            bookID: "book-err", trackID: "t1", position: 15, chapterIndex: 0, wallTime: 15)
        let cp1 = try #require(maybeCP1)
        #expect(policy.recordOutcome(.failed(err), for: cp1, atWallTime: 15.1) == .none)
        #expect(policy.consecutiveFailureCount == 1)
        #expect(!policy.shouldSurfaceFailure)

        // Retries on the next checkpoint trigger, not on every tick.
        #expect(
            policy.evaluateTick(
                bookID: "book-err", trackID: "t1", position: 15.5, chapterIndex: 0, wallTime: 15.5)
                == nil)

        let maybeCP2 = policy.evaluateTick(
            bookID: "book-err", trackID: "t1", position: 30, chapterIndex: 0, wallTime: 30)
        let cp2 = try #require(maybeCP2)
        #expect(policy.recordOutcome(.failed(err), for: cp2, atWallTime: 30.1) == .none)
        #expect(policy.consecutiveFailureCount == 2)
        #expect(!policy.shouldSurfaceFailure)

        let maybeCP3 = policy.evaluateTick(
            bookID: "book-err", trackID: "t1", position: 45, chapterIndex: 0, wallTime: 45)
        let cp3 = try #require(maybeCP3)
        #expect(
            policy.recordOutcome(.failed(err), for: cp3, atWallTime: 45.1)
                == .surfaced(consecutiveFailures: 3))
        #expect(policy.shouldSurfaceFailure)

        let maybeCP4 = policy.evaluateTick(
            bookID: "book-err", trackID: "t1", position: 60, chapterIndex: 0, wallTime: 60)
        let cp4 = try #require(maybeCP4)
        #expect(policy.recordOutcome(.committed, for: cp4, atWallTime: 60.1) == .cleared)
        #expect(policy.consecutiveFailureCount == 0)
        #expect(!policy.shouldSurfaceFailure)

        // A stale failure callback from an older sequence after a newer commit must not re-fail.
        #expect(policy.recordOutcome(.failed(err), for: cp2, atWallTime: 60.2) == .none)
        #expect(policy.consecutiveFailureCount == 0)
    }

    @Test func lateOlderCommitDoesNotClearNewerFailureAndSameBookTrackSwitchPreservesFailures()
        throws
    {
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-multi", trackID: "t1", position: 0, chapterIndex: 0, wallTime: 0)
        let err = SimulatedWriteError(message: "io error")

        let maybeAsyncOlder = policy.evaluateTick(
            bookID: "book-multi", trackID: "t1", position: 15, chapterIndex: 0, wallTime: 15)
        let asyncOlder = try #require(maybeAsyncOlder)
        let maybeSyncNewer = policy.makeForcedCheckpoint(
            bookID: "book-multi", trackID: "t1", position: 18, chapterIndex: 0, wallTime: 18,
            reason: .pause)
        let syncNewer = try #require(maybeSyncNewer)

        // Newer write fails and is recorded first.
        #expect(policy.recordOutcome(.failed(err), for: syncNewer, atWallTime: 18.1) == .none)
        #expect(policy.consecutiveFailureCount == 1)

        // Older async commit arrives late and must NOT reset the newer failure count.
        #expect(policy.recordOutcome(.committed, for: asyncOlder, atWallTime: 18.2) == .none)
        #expect(policy.consecutiveFailureCount == 1)

        // Switching to track 2 of the SAME book preserves consecutiveFailureCount.
        policy.beginBook(
            bookID: "book-multi", trackID: "t2", position: 600, chapterIndex: 0, wallTime: 20)
        #expect(policy.consecutiveFailureCount == 1)

        // Switching to a DIFFERENT book resets consecutiveFailureCount.
        policy.beginBook(
            bookID: "book-other", trackID: "x1", position: 0, chapterIndex: 0, wallTime: 25)
        #expect(policy.consecutiveFailureCount == 0)
    }

    // MARK: - Serial writer & stale checkpoint dropping

    @Test func enqueueReturnsWithoutBlockingWhileSlowWriteRunsOffMain() {
        let queue = DispatchQueue(label: "com.echo.tests.resumeWriter.nonblocking")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)

        let writer = ResumeCheckpointWriter(queue: queue) { _ in
            entered.signal()
            release.wait()
            return .success(())
        }

        let cp = ResumeCheckpoint(
            bookID: "book-nonblock", trackID: "t1", offset: 15.0, folderURL: nil,
            sequenceNumber: 1, reason: .periodicMedia, triggeredAtWallTime: 5.0)

        writer.enqueue(cp) { outcome in
            if outcome.isCommitted { completed.signal() }
        }

        // Caller returns immediately and can unblock the worker after it enters.
        #expect(entered.wait(timeout: .now() + 2) == .success)
        release.signal()
        #expect(completed.wait(timeout: .now() + 2) == .success)
    }

    @Test func staleCheckpointArrivingAfterNewerOneIsDropped() {
        let queue = DispatchQueue(label: "com.echo.tests.resumeWriter.stale")
        nonisolated(unsafe) var writtenOffsets: [TimeInterval] = []
        let writer = ResumeCheckpointWriter(queue: queue) { cp in
            writtenOffsets.append(cp.offset)
            return .success(())
        }

        let newer = ResumeCheckpoint(
            bookID: "book-a", trackID: "t1", offset: 120, folderURL: nil,
            sequenceNumber: 5, reason: .periodicMedia, triggeredAtWallTime: 40)
        let stale = ResumeCheckpoint(
            bookID: "book-a", trackID: "t1", offset: 90, folderURL: nil,
            sequenceNumber: 3, reason: .periodicMedia, triggeredAtWallTime: 30)
        let equalSeq = ResumeCheckpoint(
            bookID: "book-a", trackID: "t1", offset: 125, folderURL: nil,
            sequenceNumber: 5, reason: .periodicMedia, triggeredAtWallTime: 41)
        let otherBook = ResumeCheckpoint(
            bookID: "book-b", trackID: "t2", offset: 10, folderURL: nil,
            sequenceNumber: 2, reason: .pause, triggeredAtWallTime: 42)

        #expect(writer.writeSynchronously(newer).isCommitted)
        #expect(writer.writeSynchronously(stale).isDroppedStale)
        #expect(writer.writeSynchronously(equalSeq).isDroppedStale)
        #expect(writer.writeSynchronously(otherBook).isCommitted)
        #expect(writtenOffsets == [120, 10])
        #expect(writer.lastWrittenSequence(for: "book-a") == 5)
        #expect(writer.lastWrittenSequence(for: "book-b") == 2)
    }

    @Test func delayedWriterTerminatedJustAfterTriggerKeepsLossWithinTwentyMediaSeconds() throws {
        // Drive the real policy at 3x speed with 0.5s ticks. Hold the second async write open
        // for 1.0 wall second (2 more ticks = +3.0 media seconds) to simulate a slow disk writer
        // terminated before commit, and verify loss from the last durable commit stays <= 20s.
        let speed = 3.0
        var policy = ResumeCheckpointPolicy()
        policy.beginBook(bookID: "book-delay", trackID: "t1", position: 0, chapterIndex: 0, wallTime: 0)

        let queue = DispatchQueue(label: "com.echo.tests.resumeWriter.delayed")
        let releaseHeldWrite = DispatchSemaphore(value: 0)
        let secondWriteEntered = DispatchSemaphore(value: 0)
        let firstWriteCommitted = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var durableOffset: TimeInterval = 0
        nonisolated(unsafe) var attemptedWrites = 0

        let writer = ResumeCheckpointWriter(queue: queue) { cp in
            attemptedWrites += 1
            if attemptedWrites == 2 {
                secondWriteEntered.signal()
                releaseHeldWrite.wait()
                return .failure(SimulatedWriteError(message: "terminated before commit"))
            }
            durableOffset = cp.offset
            return .success(())
        }

        var secondTriggerWall: TimeInterval?
        var wall: TimeInterval = 0.5
        while wall <= 15.0 {
            let media = wall * speed
            if let cp = policy.evaluateTick(
                bookID: "book-delay", trackID: "t1", position: media, chapterIndex: 0,
                wallTime: wall)
            {
                if secondTriggerWall == nil, cp.sequenceNumber == 1 {
                    writer.enqueue(cp) { outcome in
                        if outcome.isCommitted { firstWriteCommitted.signal() }
                    }
                    #expect(firstWriteCommitted.wait(timeout: .now() + 2) == .success)
                    _ = policy.recordOutcome(.committed, for: cp, atWallTime: wall + 0.2)
                } else {
                    secondTriggerWall = wall
                    writer.enqueue(cp)
                    #expect(secondWriteEntered.wait(timeout: .now() + 2) == .success)
                }
            }

            if let triggerWall = secondTriggerWall, wall >= triggerWall + 1.0 {
                // Terminate 1.0 wall second after the second trigger while cp #2 is still in flight.
                let loss = media - durableOffset
                #expect(durableOffset == 15.0)
                #expect(loss <= 20.0)
                break
            }

            wall += 0.5
        }

        #expect(secondTriggerWall != nil)
        releaseHeldWrite.signal()
        writer.flush()
        #expect(durableOffset == 15.0)
    }

    @Test func bookSwitchWithOlderAsyncWriteInFlightPreservesBothBooksInOrder() throws {
        let queue = DispatchQueue(label: "com.echo.tests.resumeWriter.bookSwitch")
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var committedByBook: [String: [TimeInterval]] = [:]

        let writer = ResumeCheckpointWriter(queue: queue) { cp in
            if cp.sequenceNumber == 1 {
                firstEntered.signal()
                releaseFirst.wait()
            }
            committedByBook[cp.bookID, default: []].append(cp.offset)
            return .success(())
        }

        let bookAAsync = ResumeCheckpoint(
            bookID: "book-a", trackID: "a1", offset: 60, folderURL: nil,
            sequenceNumber: 1, reason: .periodicMedia, triggeredAtWallTime: 20)
        let bookASwitch = ResumeCheckpoint(
            bookID: "book-a", trackID: "a1", offset: 72, folderURL: nil,
            sequenceNumber: 2, reason: .bookSwitch, triggeredAtWallTime: 24)
        let bookBCheckpoint = ResumeCheckpoint(
            bookID: "book-b", trackID: "b1", offset: 15, folderURL: nil,
            sequenceNumber: 3, reason: .periodicMedia, triggeredAtWallTime: 29)

        writer.enqueue(bookAAsync)
        #expect(firstEntered.wait(timeout: .now() + 2) == .success)

        // Unblock the in-flight write shortly after bookSwitch starts waiting on the serial queue.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            releaseFirst.signal()
        }
        #expect(writer.writeSynchronously(bookASwitch).isCommitted)
        #expect(writer.writeSynchronously(bookBCheckpoint).isCommitted)

        #expect(committedByBook["book-a"] == [60, 72])
        #expect(committedByBook["book-b"] == [15])
    }

    // MARK: - Manifest atomicity & serialization tests

    @Test func failedAtomicManifestWritePreservesPreviousDurableManifestOnDisk() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoCheckpointAtomicity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }

        let trackURL = folder.appendingPathComponent("01.m4b")
        let initial = EchoPlaylistManifest(
            version: 1,
            title: "Fixture Book",
            author: nil,
            tracks: [.init(file: "01.m4b", title: "Part 1", duration: 600, enabled: true)],
            playbackState: .init(
                lastTrackId: trackURL.absoluteString,
                lastPosition: 100.0,
                speed: 1.5,
                loopMode: "off",
                updatedAt: 1000
            ),
            bookmarks: nil
        )
        try PlaylistManifestService.write(initial, to: folder).get()

        // Make the folder read-only so Foundation's real `.atomic` write cannot stage or rename
        // the replacement file, and verify the previous committed manifest survives untouched.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        let failedResult = PlaylistManifestService.updatePlaybackState(
            folderURL: folder,
            lastTrackId: trackURL.absoluteString,
            lastPosition: 120.0)

        if case .success = failedResult {
            Issue.record("Expected atomic write into read-only folder to fail")
        }

        let surviving = try #require(PlaylistManifestService.read(from: folder))
        #expect(surviving.playbackState.lastTrackId == trackURL.absoluteString)
        #expect(surviving.playbackState.lastPosition == 100.0)
        #expect(surviving.playbackState.speed == 1.5)
        #expect(surviving.playbackState.updatedAt == 1000)
    }

    @Test func missingManifestFolderReturnsFailureInsteadOfSilentSuccess() throws {
        let missingFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoMissingFolder-\(UUID().uuidString)", isDirectory: true)

        let result = PlaylistManifestService.updatePlaybackState(
            folderURL: missingFolder,
            lastTrackId: "track-1",
            lastPosition: 45.0)

        if case .success = result {
            Issue.record("Expected missing manifest folder to fail checkpoint write")
        }
    }

    @Test func concurrentManifestWritersAndCheckpointsDoNotClobberOrCorruptManifest() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoManifestSerial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let track1 = folder.appendingPathComponent("01.m4b")
        let track2 = folder.appendingPathComponent("02.m4b")
        let initial = EchoPlaylistManifest(
            version: 1,
            title: "Concurrent Book",
            author: nil,
            tracks: [
                .init(file: "01.m4b", title: "Part 1", duration: 600, enabled: true),
                .init(file: "02.m4b", title: "Part 2", duration: 600, enabled: true),
            ],
            playbackState: .init(
                lastTrackId: track1.absoluteString,
                lastPosition: 0,
                speed: 1.0,
                loopMode: "off",
                updatedAt: nil
            ),
            bookmarks: nil
        )
        try PlaylistManifestService.write(initial, to: folder).get()

        let suiteName = "com.echo.tests.resume.concurrent.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let persistence = Persistence(defaults: defaults)
        let writer = ResumeCheckpointWriter(writeCheckpoint: persistence.makeProgressWriter())

        let group = DispatchGroup()
        for seq in 1...25 {
            let cp = ResumeCheckpoint(
                bookID: folder.absoluteString,
                trackID: track1.absoluteString,
                offset: Double(seq) * 15.0,
                folderURL: folder,
                sequenceNumber: UInt64(seq),
                reason: .periodicMedia,
                triggeredAtWallTime: Double(seq) * 5.0)
            writer.enqueue(cp)

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                PlaylistManifestService.updatePlaybackState(folderURL: folder, speed: 2.0)
                PlaylistManifestService.updateEnabledStates(
                    folderURL: folder, states: [track2.absoluteString: false])
                group.leave()
            }
        }

        group.wait()
        writer.flush()

        let finalManifest = try #require(PlaylistManifestService.read(from: folder))
        #expect(finalManifest.playbackState.lastPosition == 375.0)
        #expect(finalManifest.playbackState.speed == 2.0)
        #expect(finalManifest.tracks.first { $0.file == "02.m4b" }?.enabled == false)
    }

    @Test func persistenceSaveBookProgressReturnsFailureWhenManifestFolderIsUnwritable() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoReadOnly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }

        let trackURL = folder.appendingPathComponent("01.m4b")
        let initial = EchoPlaylistManifest(
            version: 1,
            title: "ReadOnly Book",
            author: nil,
            tracks: [.init(file: "01.m4b", title: "Part 1", duration: 600, enabled: true)],
            playbackState: .init(
                lastTrackId: trackURL.absoluteString,
                lastPosition: 42.0,
                speed: 1.0,
                loopMode: "off",
                updatedAt: 100
            ),
            bookmarks: nil
        )
        try PlaylistManifestService.write(initial, to: folder).get()

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        let suiteName = "com.echo.tests.resume.readonly.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let persistence = Persistence(defaults: defaults)
        let result = persistence.saveBookProgress(
            for: folder.absoluteString,
            trackId: trackURL.absoluteString,
            time: 99.0,
            folderURL: folder)

        if case .success = result {
            Issue.record("Expected saveBookProgress to fail for read-only manifest folder")
        }

        let surviving = try #require(PlaylistManifestService.read(from: folder))
        #expect(surviving.playbackState.lastPosition == 42.0)
    }
}
