// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

@MainActor
struct WatchCommandRouterTests {
    @Test("navigation commands forward through facade and include bookmark jump reply")
    func navigationCommandReplyIncludesBookmarkJump() {
        let facade = FakeWatchCommandFacade()
        facade.navigationShouldBookmarkJump = true
        let router = WatchCommandRouter(facade: facade)

        let reply = self.reply(from: router, message: ["command": "next"])

        #expect(facade.calls == ["skipForwardNavigation"])
        #expect(reply["commandResult"] as? String == "bookmarkJump")
        #expect(reply["title"] as? String == "Test Book")
    }

    @Test("command replies omit bulk thumbnail data")
    func commandRepliesOmitBulkThumbnailData() {
        let facade = FakeWatchCommandFacade()
        facade.watchThumbnailData = Data(repeating: 0xA5, count: 70_000)
        let router = WatchCommandRouter(facade: facade)

        let reply = self.reply(from: router, message: ["command": "requestState"])

        #expect(reply["thumbnailData"] == nil)
        #expect(reply["title"] as? String == "Test Book")
    }

    @Test("scrub and volume deltas clamp through facade settings")
    func deltasUseFacadeSettingsAndClampOutputs() {
        let facade = FakeWatchCommandFacade()
        facade.currentPlaybackTime = 190
        facade.durationSeconds = 200
        facade.watchCommandOutputGain = 8
        facade.crownScrubSensitivity = 1
        facade.crownVolumeSensitivity = 1
        let router = WatchCommandRouter(facade: facade)

        _ = self.reply(from: router, message: ["command": "scrubDelta", "delta": 1.0])
        _ = self.reply(from: router, message: ["command": "volumeDelta", "delta": 1.0])

        #expect(facade.seekSeconds == [200])
        #expect(facade.appliedGains == [9])
    }

    @Test("non-positive crown sensitivities fall back to defaults")
    func deltasUseDefaultSensitivityFallbacks() {
        let facade = FakeWatchCommandFacade()
        facade.currentPlaybackTime = 100
        facade.durationSeconds = 200
        facade.crownScrubSensitivity = 0
        facade.crownVolumeSensitivity = 0
        let router = WatchCommandRouter(facade: facade)

        _ = self.reply(from: router, message: ["command": "scrubDelta", "delta": 1.0])
        _ = self.reply(from: router, message: ["command": "volumeDelta", "delta": 1.0])

        #expect(facade.seekSeconds == [115])
        #expect(abs((facade.appliedGains.last ?? -1) - 0.3) < 0.001)
    }

    @Test("speed and sleep timer commands map to facade operations")
    func speedAndSleepTimerCommandsMapToFacade() {
        let facade = FakeWatchCommandFacade()
        facade.speed = 1.5
        let router = WatchCommandRouter(facade: facade)

        _ = self.reply(from: router, message: ["command": "cycleSpeed"])
        _ = self.reply(from: router, message: ["command": "cycleSpeed", "playbackSpeed": 1.75])
        _ = self.reply(
            from: router,
            message: [
                "command": "setSleepTimer",
                "sleepTimerMode": "minutes",
                "sleepTimerMinutes": 25,
            ])
        _ = self.reply(
            from: router,
            message: [
                "command": "setSleepTimer",
                "sleepTimerMode": "endOfChapter",
            ])
        _ = self.reply(from: router, message: ["command": "cancelSleepTimer"])
        _ = self.reply(from: router, message: ["command": "toggleSleepTimer"])

        #expect(facade.setSpeeds == [2.0, 1.75])
        #expect(facade.sleepModes == [.minutes(25), .endOfChapter])
        #expect(facade.calls.contains("cancelSleepTimer"))
        #expect(facade.calls.contains("toggleSleepTimer"))
        #expect(facade.toggleSleepTimerCalled == true)
    }

    @Test("bookmark, mark-passage, and flashcard commands are forwarded")
    func studyCaptureCommandsForwardPayloads() {
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade)

        _ = self.reply(from: router, message: ["command": "addBookmark"])
        _ = self.reply(from: router, message: ["command": "markPassage"])
        _ = self.reply(
            from: router,
            message: [
                "command": "addWatchTextBookmark",
                "bookmarkStorageKey": "book-1",
                "trackId": "track-1",
                "timestamp": 42.0,
            ])
        _ = self.reply(
            from: router,
            message: [
                "command": "gradeFlashcard",
                "cardID": "card-1",
                "grade": 4,
            ])

        #expect(facade.calls.contains("addBookmarkFromWatchCommand"))
        #expect(facade.calls.contains("markPassageFromWatchCommand"))
        #expect(facade.addedWatchBookmarkPayloads.count == 1)
        #expect(
            facade.addedWatchBookmarkPayloads.first?["bookmarkStorageKey"] as? String == "book-1")
        #expect(facade.gradedFlashcards.count == 1)
        #expect(facade.gradedFlashcards.first?.cardID == "card-1")
        #expect(facade.gradedFlashcards.first?.grade == 4)
    }

    @Test("requestState re-offers the thumbnail only when the watch reports it is behind")
    func requestStateTriggersThumbnailResendForBehindWatch() {
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade)

        _ = self.reply(
            from: router, message: ["command": "requestState", "watchArtworkSeq": 0.0])

        #expect(facade.thumbnailResends.count == 1)
        #expect(facade.thumbnailResends.first?.watchHeld == 0)
        // Compared against the reply's own artworkSeq, so a sequence stamped
        // during context assembly can't orphan the re-sent thumbnail.
        #expect(facade.thumbnailResends.first?.current == 40)

        // An older watch build that doesn't report its artwork never triggers one.
        _ = self.reply(from: router, message: ["command": "requestState"])
        #expect(facade.thumbnailResends.count == 1)
    }

    @Test("queued (background) channel drops stale transport and navigation commands")
    func queuedChannelIgnoresTimeSensitiveCommands() {
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade)

        // These arrive via WCSession.transferUserInfo, a persistent FIFO queue that
        // can drain minutes later (even on the next launch). By then the intent is
        // stale, so the router must drop them rather than replay them on the player.
        let staleCommands = [
            "play", "pause", "toggle",
            "next", "previous", "nextSection", "previousSection",
            "skipForward", "skipBackward",
            "seek", "scrubDelta", "volumeDelta",
            "cycleSpeed", "cycleLoopMode",
            "setSleepTimer", "cancelSleepTimer", "toggleSleepTimer",
            "markPassage",
        ]
        for command in staleCommands {
            router.route(queuedMessage: ["command": command])
        }

        #expect(facade.calls.isEmpty)
    }

    @Test("queued (background) channel still delivers bookmarks and flashcard grades")
    func queuedChannelDeliversDeferredSafeCommands() {
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade)

        router.route(queuedMessage: ["command": "addBookmark"])
        router.route(queuedMessage: [
            "command": "addWatchTextBookmark",
            "bookmarkStorageKey": "book-1",
        ])
        router.route(queuedMessage: [
            "command": "gradeFlashcard",
            "cardID": "card-9",
            "grade": 3,
        ])

        #expect(facade.calls.contains("addBookmarkFromWatchCommand"))
        #expect(facade.calls.contains("addWatchBookmark"))
        #expect(facade.calls.contains("gradeFlashcard"))
    }

    @Test func inboxDictationResumesOnlyThePlaybackItPaused() {
        let facade = FakeWatchCommandFacade()
        facade.isPlaying = true
        let router = WatchCommandRouter(facade: facade)
        _ = reply(from: router, message: ["command": "beginInboxCapture", "captureID": "capture-1"])
        _ = reply(from: router, message: ["command": "finishInboxCapture", "captureID": "another-capture"])
        #expect(facade.calls == ["pause"])
        _ = reply(from: router, message: ["command": "finishInboxCapture", "captureID": "capture-1"])
        #expect(facade.calls == ["pause", "play"])
        _ = reply(from: router, message: ["command": "finishInboxCapture", "captureID": "capture-1"])
        #expect(facade.calls == ["pause", "play"])
    }

    @Test func inboxDoesNotStartPausedPlaybackOrResumeADifferentBook() {
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade)
        _ = reply(from: router, message: ["command": "beginInboxCapture", "captureID": "paused"])
        _ = reply(from: router, message: ["command": "finishInboxCapture", "captureID": "paused"])
        #expect(facade.calls.isEmpty)
        facade.isPlaying = true
        _ = reply(from: router, message: ["command": "beginInboxCapture", "captureID": "playing"])
        facade.bookKey = "another-book"
        _ = reply(from: router, message: ["command": "finishInboxCapture", "captureID": "playing"])
        #expect(facade.calls == ["pause"])
    }

    @Test func queuedInboxPlaybackCommandsNeverResumeLater() {
        let facade = FakeWatchCommandFacade()
        facade.isPlaying = true
        let router = WatchCommandRouter(facade: facade)
        router.route(queuedMessage: ["command": "beginInboxCapture", "captureID": "stale"])
        router.route(queuedMessage: ["command": "finishInboxCapture", "captureID": "stale"])
        #expect(facade.calls.isEmpty)
    }

    private func reply(
        from router: WatchCommandRouter,
        message: [String: Any]
    ) -> [String: Any] {
        var result: [String: Any] = [:]
        router.route(message: message) { reply in
            result = reply
        }
        return result
    }
}

@MainActor
private final class FakeWatchCommandFacade: WatchCommandRoutingFacade {
    var calls: [String] = []
    var isPlaying = false
    var bookKey = "test-book"
    var currentPlaybackTime: TimeInterval = 0
    var durationSeconds: Double?
    var speed: Float = 1.0
    var watchCommandOutputGain: Float = 0
    var watchThumbnailData: Data? = Data([0x01, 0x02, 0x03])
    var crownScrubSensitivity: Double = 1
    var crownVolumeSensitivity: Double = 1
    var navigationShouldBookmarkJump = false
    var seekSeconds: [Double] = []
    var seekFractions: [Double] = []
    var appliedGains: [Float] = []
    var setSpeeds: [Float] = []
    var sleepModes: [SleepTimerMode] = []
    var toggleSleepTimerCalled = false
    var addedWatchBookmarkPayloads: [[String: Any]] = []
    var gradedFlashcards: [(cardID: String, grade: Int)] = []

    func play() { calls.append("play"); isPlaying = true }
    func pause() { calls.append("pause"); isPlaying = false }
    func togglePlayPause() { calls.append("togglePlayPause") }

    func skipBackwardNavigation() -> Bool {
        calls.append("skipBackwardNavigation")
        return navigationShouldBookmarkJump
    }

    func skipForwardNavigation() -> Bool {
        calls.append("skipForwardNavigation")
        return navigationShouldBookmarkJump
    }

    func nextSection() {
        calls.append("nextSection")
    }

    func previousSectionOrRestart() {
        calls.append("previousSectionOrRestart")
    }

    func skipBackward30() -> Bool {
        calls.append("skipBackward30")
        return navigationShouldBookmarkJump
    }

    func skipForward30() -> Bool {
        calls.append("skipForward30")
        return navigationShouldBookmarkJump
    }

    func seek(toSeconds targetSeconds: Double) {
        calls.append("seekToSeconds")
        seekSeconds.append(targetSeconds)
    }

    func seek(toFraction fraction: Double) {
        calls.append("seekToFraction")
        seekFractions.append(fraction)
    }

    func setSpeed(_ newSpeed: Float) {
        calls.append("setSpeed")
        speed = newSpeed
        setSpeeds.append(newSpeed)
    }

    func setWatchCommandOutputGain(_ gain: Float) {
        calls.append("setWatchCommandOutputGain")
        watchCommandOutputGain = gain
        appliedGains.append(gain)
    }

    func cycleLoopMode() { calls.append("cycleLoopMode") }

    func setSleepTimer(_ mode: SleepTimerMode) {
        calls.append("setSleepTimer")
        sleepModes.append(mode)
    }

    func cancelSleepTimer() { calls.append("cancelSleepTimer") }

    func toggleSleepTimer() {
        calls.append("toggleSleepTimer")
        toggleSleepTimerCalled = true
    }

    func addBookmarkFromWatchCommand() { calls.append("addBookmarkFromWatchCommand") }

    var addWatchBookmarkResult = true

    @discardableResult
    func addWatchBookmark(from payload: [String: Any]) -> Bool {
        calls.append("addWatchBookmark")
        addedWatchBookmarkPayloads.append(payload)
        return addWatchBookmarkResult
    }

    func markPassageFromWatchCommand() {
        calls.append("markPassageFromWatchCommand")
    }

    func gradeFlashcard(cardID: String, grade: Int) {
        calls.append("gradeFlashcard")
        gradedFlashcards.append((cardID, grade))
    }

    func watchStateContext() -> [String: Any] {
        [
            "title": "Test Book",
            "isPlaying": isPlaying,
            "bookmarkStorageKey": bookKey,
            "artworkSeq": 40.0,
        ]
    }

    var thumbnailResends: [(watchHeld: Double, current: Double?)] = []

    func resendWatchThumbnail(watchHeldArtworkSequence: Double, currentArtworkSequence: Double?) {
        calls.append("resendWatchThumbnail")
        thumbnailResends.append((watchHeldArtworkSequence, currentArtworkSequence))
    }
}

/// C-9(1), no-lost-progress matrix row C1: a Watch voice memo survives
/// WatchConnectivity deleting the delivered file as the delegate returns, and
/// a termination between staging and draining.
@MainActor
struct WatchReceivedFileDrainTests {
    private struct Fixture {
        let root: URL
        let store: WatchReceivedFileStore
        let memoDirectory: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("EchoWatchFiles-\(UUID().uuidString)", isDirectory: true)
            store = WatchReceivedFileStore(
                directory: root.appendingPathComponent("store", isDirectory: true))
            memoDirectory = root.appendingPathComponent("VoiceMemos", isDirectory: true)
            try FileManager.default.createDirectory(
                at: memoDirectory, withIntermediateDirectories: true)
        }

        /// A file where WatchConnectivity would hand it to the delegate.
        func makeDelivery(named name: String = "delivered.m4a", contents: String = "voice")
            throws -> URL
        {
            let inbox = root.appendingPathComponent("wc-inbox", isDirectory: true)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let url = inbox.appendingPathComponent(name)
            try Data(contents.utf8).write(to: url)
            return url
        }

        func router(for facade: FakeWatchCommandFacade) -> WatchCommandRouter {
            let memoDirectory = memoDirectory
            return WatchCommandRouter(facade: facade, voiceMemoDirectory: { memoDirectory })
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func voiceMetadata(
        bookmarkID: String = UUID().uuidString, fileName: String = "watch-memo-1.m4a"
    ) -> [String: Any] {
        [
            "command": "addWatchVoiceBookmark",
            "bookmarkID": bookmarkID,
            "bookmarkStorageKey": "book-1",
            "folderKey": "book-1",
            "trackId": "track-2",
            "timestamp": 3_700.5,
            "createdAt": 1_765_000_000.0,
            "voiceMemoFileName": fileName,
        ]
    }

    @Test("staging keeps the memo when the delivered file is deleted as the callback returns")
    func stagedMemoSurvivesSourceDeletion() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let delivered = try fixture.makeDelivery()
        let bookmarkID = UUID().uuidString

        try fixture.store.stage(fileAt: delivered, metadata: voiceMetadata(bookmarkID: bookmarkID))
        // WatchConnectivity removes its copy as soon as the delegate returns.
        try? FileManager.default.removeItem(at: delivered)

        let facade = FakeWatchCommandFacade()
        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)

        let payload = try #require(facade.addedWatchBookmarkPayloads.first)
        #expect(facade.addedWatchBookmarkPayloads.count == 1)
        #expect(payload["bookmarkID"] as? String == bookmarkID)
        #expect(payload["bookmarkStorageKey"] as? String == "book-1")
        #expect(payload["trackId"] as? String == "track-2")
        #expect(payload["timestamp"] as? Double == 3_700.5)
        #expect(payload["voiceMemoFileName"] as? String == "watch-memo-1.m4a")
        let saved = fixture.memoDirectory.appendingPathComponent("watch-memo-1.m4a")
        #expect(try Data(contentsOf: saved) == Data("voice".utf8))
        #expect(fixture.store.pendingEntries().isEmpty)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: fixture.store.directory.path)
                .isEmpty)
    }

    @Test("a capture staged before termination is applied by the next launch's drain")
    func stagedCaptureRecoveredAfterRelaunch() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let delivered = try fixture.makeDelivery()
        try fixture.store.stage(fileAt: delivered, metadata: voiceMetadata())
        try? FileManager.default.removeItem(at: delivered)

        // Relaunch: nothing survives in memory, only the store directory.
        let relaunchedStore = WatchReceivedFileStore(directory: fixture.store.directory)
        let facade = FakeWatchCommandFacade()
        #expect(fixture.router(for: facade).drainReceivedFiles(from: relaunchedStore) == 1)
        #expect(facade.addedWatchBookmarkPayloads.count == 1)
        #expect(relaunchedStore.pendingEntries().isEmpty)
        // The recovered memo still opens with its original audio.
        let saved = fixture.memoDirectory.appendingPathComponent("watch-memo-1.m4a")
        #expect(try Data(contentsOf: saved) == Data("voice".utf8))
    }

    @Test("a refused bookmark keeps the staged capture and retries it with the same id")
    func refusedBookmarkKeepsEntryForRetry() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.stage(fileAt: try fixture.makeDelivery(), metadata: voiceMetadata())
        let facade = FakeWatchCommandFacade()
        let router = fixture.router(for: facade)

        facade.addWatchBookmarkResult = false
        #expect(router.drainReceivedFiles(from: fixture.store) == 0)
        #expect(fixture.store.pendingEntries().count == 1)

        facade.addWatchBookmarkResult = true
        #expect(router.drainReceivedFiles(from: fixture.store) == 1)
        #expect(fixture.store.pendingEntries().isEmpty)
        let ids = facade.addedWatchBookmarkPayloads.compactMap { $0["bookmarkID"] as? String }
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
    }

    @Test("a failed memo copy keeps the staged capture and adds no bookmark")
    func failedCopyKeepsEntry() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.stage(fileAt: try fixture.makeDelivery(), metadata: voiceMetadata())
        // A plain file where the memo directory should be makes the copy fail.
        let blocked = fixture.root.appendingPathComponent("not-a-directory")
        try Data().write(to: blocked)
        let facade = FakeWatchCommandFacade()
        let router = WatchCommandRouter(facade: facade, voiceMemoDirectory: { blocked })

        #expect(router.drainReceivedFiles(from: fixture.store) == 0)
        #expect(facade.calls.isEmpty)
        #expect(fixture.store.pendingEntries().count == 1)
    }

    @Test("interrupted stages and unreadable envelopes are kept, never deleted")
    func orphanedFilesAreKept() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let directory = fixture.store.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Audio moved in, then the process died before the envelope was written.
        let orphanAudio = directory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data("orphan".utf8).write(to: orphanAudio)
        let unreadable = directory.appendingPathComponent("\(UUID().uuidString).envelope.plist")
        try Data("not a property list".utf8).write(to: unreadable)
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 0)
        #expect(facade.calls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: orphanAudio.path))
        #expect(FileManager.default.fileExists(atPath: unreadable.path))
    }

    @Test("redelivery of the same capture converges on one staged entry")
    func redeliveryOfSameCaptureConverges() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let bookmarkID = UUID().uuidString
        try fixture.store.stage(
            fileAt: try fixture.makeDelivery(named: "first.m4a", contents: "first"),
            metadata: voiceMetadata(bookmarkID: bookmarkID))
        try fixture.store.stage(
            fileAt: try fixture.makeDelivery(named: "second.m4a", contents: "second"),
            metadata: voiceMetadata(bookmarkID: bookmarkID))

        let entries = fixture.store.pendingEntries()
        #expect(entries.count == 1)
        #expect(entries.first?.captureID == bookmarkID.uppercased())

        // The envelope points at the newest copy; one bookmark is added.
        let facade = FakeWatchCommandFacade()
        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        #expect(facade.addedWatchBookmarkPayloads.count == 1)
        let saved = fixture.memoDirectory.appendingPathComponent("watch-memo-1.m4a")
        #expect(try Data(contentsOf: saved) == Data("second".utf8))
    }

    @Test("a non-UUID bookmark id never names a path in the store")
    func invalidBookmarkIDIsNotUsedAsAFileName() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let captureID = try fixture.store.stage(
            fileAt: try fixture.makeDelivery(),
            metadata: voiceMetadata(bookmarkID: "../../escape"))

        #expect(UUID(uuidString: captureID) != nil)
        let entry = try #require(fixture.store.pendingEntries().first)
        #expect(entry.fileURL.deletingLastPathComponent().path == fixture.store.directory.path)

        // The stable staged id replaces the invalid one, so a retry after a
        // crash merges into the same bookmark instead of minting a new id.
        let facade = FakeWatchCommandFacade()
        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        let payload = try #require(facade.addedWatchBookmarkPayloads.first)
        #expect(payload["bookmarkID"] as? String == captureID)
    }

    @Test("a dot or empty memo file name cannot address the memo directory or its parent")
    func unsafeMemoFileNameFallsBackToAPlainName() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let sentinel = fixture.memoDirectory.appendingPathComponent("existing.m4a")
        try Data("keep".utf8).write(to: sentinel)
        for unsafeName in ["..", ".", "", "/"] {
            try fixture.store.stage(
                fileAt: try fixture.makeDelivery(named: "delivered.m4a"),
                metadata: voiceMetadata(fileName: unsafeName))
        }
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 4)
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
        for payload in facade.addedWatchBookmarkPayloads {
            let name = try #require(payload["voiceMemoFileName"] as? String)
            #expect(WatchReceivedFileStore.isSafeFileName(name))
            #expect(
                FileManager.default.fileExists(
                    atPath: fixture.memoDirectory.appendingPathComponent(name).path))
        }
    }

    @Test("with no usable file name the memo gets a name from the capture id")
    func memoWithoutUsableNameUsesCaptureIDName() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let directory = fixture.store.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captureID = UUID().uuidString
        try Data("voice".utf8).write(to: directory.appendingPathComponent("\(captureID)-a.m4a"))
        let metadata = voiceMetadata(bookmarkID: captureID, fileName: "..")
        let envelope: [String: Any] = [
            "version": 1, "captureID": captureID, "stagedFileName": "\(captureID)-a.m4a",
            "originalFileName": "..", "metadata": metadata,
        ]
        try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
            .write(to: directory.appendingPathComponent("\(captureID).envelope.plist"))
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        let payload = try #require(facade.addedWatchBookmarkPayloads.first)
        #expect(payload["voiceMemoFileName"] as? String == "watch-memo-\(captureID).m4a")
        let saved = fixture.memoDirectory.appendingPathComponent("watch-memo-\(captureID).m4a")
        #expect(try Data(contentsOf: saved) == Data("voice".utf8))
    }

    @Test("an envelope naming a path outside the store is kept, not followed")
    func envelopeWithUnsafeStagedNameIsKept() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let directory = fixture.store.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let envelope = directory.appendingPathComponent("\(UUID().uuidString).envelope.plist")
        let crafted: [String: Any] = [
            "version": 1, "captureID": UUID().uuidString, "stagedFileName": "..",
            "metadata": voiceMetadata(),
        ]
        try PropertyListSerialization.data(fromPropertyList: crafted, format: .binary, options: 0)
            .write(to: envelope)
        // A capture id that is not a UUID could name a path through the
        // fallback memo name, so it is not followed either.
        try Data("voice".utf8).write(to: directory.appendingPathComponent("staged.m4a"))
        let badID = directory.appendingPathComponent("\(UUID().uuidString).envelope.plist")
        let badIDEnvelope: [String: Any] = [
            "version": 1, "captureID": "../../outside", "stagedFileName": "staged.m4a",
            "metadata": voiceMetadata(),
        ]
        try PropertyListSerialization.data(
            fromPropertyList: badIDEnvelope, format: .binary, options: 0
        ).write(to: badID)
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 0)
        #expect(facade.calls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: envelope.path))
        #expect(FileManager.default.fileExists(atPath: badID.path))
        #expect(FileManager.default.fileExists(atPath: fixture.memoDirectory.path))
    }

    @Test("a slash hidden behind a combining mark still cannot leave the memo directory")
    func combiningMarkAfterSlashStaysInTheMemoDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let hostile = "../\u{0301}escaped.m4a"
        #expect(!WatchReceivedFileStore.isSafeFileName(hostile))
        #expect(!WatchReceivedFileStore.isSafeFileName("\u{0600}/.."))
        #expect(!WatchReceivedFileStore.isSafeFileName(String(repeating: "a", count: 256)))
        #expect(WatchReceivedFileStore.isSafeFileName(String(repeating: "a", count: 255)))
        let bookmarkID = UUID().uuidString
        try fixture.store.stage(
            fileAt: try fixture.makeDelivery(),
            metadata: voiceMetadata(bookmarkID: bookmarkID, fileName: hostile))
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        let name = try #require(
            facade.addedWatchBookmarkPayloads.first?["voiceMemoFileName"] as? String)
        #expect(WatchReceivedFileStore.isSafeFileName(name))
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.memoDirectory.appendingPathComponent(name).path))
        #expect(
            !FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent("\u{0301}escaped.m4a").path))
    }

    @Test("a memo named like a folder never replaces the folder")
    func memoNamedLikeAFolderKeepsTheFolder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let folder = fixture.memoDirectory.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("kept.txt")
        try Data("keep".utf8).write(to: kept)
        let bookmarkID = UUID().uuidString
        try fixture.store.stage(
            fileAt: try fixture.makeDelivery(),
            metadata: voiceMetadata(bookmarkID: bookmarkID, fileName: "Notes/"))
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        #expect(try Data(contentsOf: kept) == Data("keep".utf8))
        let payload = try #require(facade.addedWatchBookmarkPayloads.first)
        #expect(payload["voiceMemoFileName"] as? String == "watch-memo-\(bookmarkID).m4a")
    }

    @Test("an envelope whose capture id hides a NUL byte is kept, not followed")
    func captureIDWithNULIsKept() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let directory = fixture.store.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("voice".utf8).write(to: directory.appendingPathComponent("staged.m4a"))
        let envelope = directory.appendingPathComponent("\(UUID().uuidString).envelope.plist")
        let crafted: [String: Any] = [
            "version": 1, "captureID": UUID().uuidString + "\0/../../evil",
            "stagedFileName": "staged.m4a", "originalFileName": "..",
            "metadata": voiceMetadata(fileName: ".."),
        ]
        try PropertyListSerialization.data(fromPropertyList: crafted, format: .binary, options: 0)
            .write(to: envelope)
        let facade = FakeWatchCommandFacade()

        #expect(fixture.store.pendingEntries().isEmpty)
        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 0)
        #expect(facade.calls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: envelope.path))
    }

    @Test("a long file extension still stages a name the drain can read back")
    func longExtensionStagesAReadableName() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        // Legal on its own, but over one APFS name once the staged prefix is
        // added.
        let delivered = try fixture.makeDelivery(
            named: "a." + String(repeating: "\u{00E9}", count: 61))
        try fixture.store.stage(fileAt: delivered, metadata: voiceMetadata())

        let entries = fixture.store.pendingEntries()
        #expect(entries.count == 1)
        #expect(entries.first?.fileURL.pathExtension == "m4a")
        let facade = FakeWatchCommandFacade()
        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        #expect(fixture.store.pendingEntries().isEmpty)
    }

    @Test("files with an unsupported command are dropped, as before")
    func unsupportedCommandIsDropped() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.stage(
            fileAt: try fixture.makeDelivery(), metadata: ["command": "somethingElse"])
        let facade = FakeWatchCommandFacade()

        #expect(fixture.router(for: facade).drainReceivedFiles(from: fixture.store) == 1)
        #expect(facade.calls.isEmpty)
        #expect(fixture.store.pendingEntries().isEmpty)
    }
}
