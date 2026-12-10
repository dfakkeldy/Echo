// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GRDB
import MediaPlayer
import Observation
import Testing
import UIKit

@testable import Echo

private final class PlayerModelFixtureLocator {}

@MainActor
struct PlayerModelTests {
    private final class FakeEntitlement: ProEntitlementProviding {
        var isPro: Bool

        init(isPro: Bool = false) {
            self.isPro = isPro
        }
    }

    @Test("PlayerModel initializes with default services")
    func initDefaults() {
        let model = PlayerModel()

        #expect(model.isPlaying == false)
        #expect(model.currentTitle == "No track selected")
        #expect(model.currentPlaybackTime == 0)
    }

    @Test func absIncompleteRestoreBlocksSavingUntilUserRestarts() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let book = audioURL.appendingPathExtension("book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.absSyncRemoteItemID = "remote-item"
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL).get()

        #expect(!model.canSaveABSCheckpoint)
        model.pause()
        model.persistCurrentState()
        #expect(model.persistence.getBookProgress(for: book.absoluteString) == nil)

        model.state.absRestoreComplete = true
        model.playbackController.skipBackward30()
        #expect(model.currentPlaybackTime == 0)
        #expect(model.canSaveABSCheckpoint)

        let nextBook = audioURL.appendingPathExtension("next-book")
        try FileManager.default.createDirectory(at: nextBook, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: nextBook) }
        model.state.absProgressTrust.beginLoad()
        model.state.absRestoreComplete = false
        model.loadFolder(nextBook, autoplay: false, persistBookmark: false)
        #expect(model.persistence.getBookProgress(for: book.absoluteString) == nil)
    }

    @Test func interruptionAndRouteDisconnectSaveResumeCheckpoint() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 30)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let book = audioURL.appendingPathExtension("checkpoint-book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 12.0).get()
        model.seedResumeCheckpointBaseline(position: 0)

        nonisolated(unsafe) var saved: [ResumeCheckpoint] = []
        let queue = DispatchQueue(label: "com.echo.tests.playerModel.interruption")
        model.resumeCheckpointWriter = ResumeCheckpointWriter(queue: queue) { checkpoint in
            saved.append(checkpoint)
            return .success(())
        }

        // P1: Phone-call interruption pauses playback and writes a durable checkpoint.
        model.playbackController.audioEngineInterruptionBegan(model.audioEngine)
        #expect(saved.count == 1)
        #expect(saved.last?.reason == .pause)
        #expect(saved.last?.offset == 12.0)

        // P2: Audio route disconnect pauses playback and writes a durable checkpoint.
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 24.0).get()
        model.playbackController.audioEngineOutputDeviceDisconnected(model.audioEngine)
        #expect(saved.count == 2)
        #expect(saved.last?.reason == .pause)
        #expect(saved.last?.offset == 24.0)
    }

    @Test func threeConsecutiveCheckpointFailuresSurfaceVisibleErrorAndCommitClearsIt() async throws {
        struct WriteFailure: Error {}
        nonisolated final class FailToggle: @unchecked Sendable {
            var shouldFail = true
        }

        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 30)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let book = audioURL.appendingPathExtension("checkpoint-failure-book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 10.0).get()
        model.seedResumeCheckpointBaseline(position: 0)

        let toggle = FailToggle()
        let queue = DispatchQueue(label: "com.echo.tests.playerModel.failures")
        model.resumeCheckpointWriter = ResumeCheckpointWriter(queue: queue) { _ in
            toggle.shouldFail ? .failure(WriteFailure()) : .success(())
        }

        model.pause()
        #expect(model.resumeCheckpointError == nil)
        model.pause()
        #expect(model.resumeCheckpointError == nil)
        model.pause()
        #expect(model.resumeCheckpointError != nil)

        toggle.shouldFail = false
        model.pause()
        #expect(model.resumeCheckpointError == nil)
    }

    @Test func incompleteRestoreBlocksAutomaticTickCheckpointsForLocalAndABSBooks() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 60)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let book = audioURL.appendingPathExtension("local-restore-book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 25.0).get()

        nonisolated(unsafe) var saved: [ResumeCheckpoint] = []
        let queue = DispatchQueue(label: "com.echo.tests.playerModel.restoreGuard")
        model.resumeCheckpointWriter = ResumeCheckpointWriter(queue: queue) { checkpoint in
            saved.append(checkpoint)
            return .success(())
        }
        var now: TimeInterval = 0
        model.resumeCheckpointWallClock = { now }

        // Local book before absRestoreComplete: tick must write nothing.
        model.state.absRestoreComplete = false
        model.handlePlaybackTickForResumeCheckpoint()
        model.resumeCheckpointWriter.flush()
        #expect(saved.isEmpty)

        // Local book with pendingBookTimeSeek: tick must still write nothing.
        model.state.absRestoreComplete = true
        model.state.pendingBookTimeSeek = 40.0
        model.seedResumeCheckpointBaseline(position: 0)
        now = 20
        model.handlePlaybackTickForResumeCheckpoint()
        model.resumeCheckpointWriter.flush()
        #expect(saved.isEmpty)

        // ABS book with incomplete restore: tick must write nothing.
        model.state.pendingBookTimeSeek = nil
        model.absSyncRemoteItemID = "remote-1"
        model.state.absProgressTrust.beginLoad()
        now = 40
        model.handlePlaybackTickForResumeCheckpoint()
        model.resumeCheckpointWriter.flush()
        #expect(saved.isEmpty)
    }

    @Test func restoreSeekCrossingChapterDoesNotBumpManifestUpdatedAtBeforeReconcile() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoRestoreUpdatedAt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 60)
        let trackURL = folder.appendingPathComponent("01.m4a")
        try FileManager.default.moveItem(at: audioURL, to: trackURL)

        let originalUpdatedAt: Double = 1_700_000_000_000
        let manifest = EchoPlaylistManifest(
            version: 1,
            title: "Restore Book",
            author: nil,
            tracks: [.init(file: "01.m4a", title: "Part 1", duration: 60, enabled: true)],
            playbackState: .init(
                lastTrackId: trackURL.absoluteString,
                lastPosition: 35.0,
                speed: 1.0,
                loopMode: "off",
                updatedAt: originalUpdatedAt
            ),
            bookmarks: nil
        )
        try PlaylistManifestService.write(manifest, to: folder).get()

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let track = Track(url: trackURL, title: "Part 1")
        model.state.folderURL = folder
        model.state.bookIdentityURL = folder
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.state.chapters = [
            Chapter(index: 0, title: "Ch 1", startSeconds: 0, endSeconds: 20, isEnabled: true),
            Chapter(index: 1, title: "Ch 2", startSeconds: 20, endSeconds: 60, isEnabled: true),
        ]
        model.state.currentChapterIndex = 0
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: trackURL, startTime: 0).get()

        // Trigger the real onDurationLoaded restore path (which seeks from Ch 1 @ 0s to Ch 2 @ 35s).
        model.suspendResumeCheckpointsForRestore()
        model.chapterLoadingCoordinator.onDurationLoaded?(60)
        model.resumeCheckpointWriter.flush()

        let afterRestore = try #require(PlaylistManifestService.read(from: folder))
        #expect(afterRestore.playbackState.updatedAt == originalUpdatedAt)
        #expect(afterRestore.playbackState.lastPosition == 35.0)
        #expect(model.state.currentChapterIndex == 1)
    }

    @Test func deliberateRestartAtZeroAndChapterChangeWriteCheckpointsThroughRealHooks()
        async throws
    {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 60)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let book = audioURL.appendingPathExtension("hooks-book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.state.chapters = [
            Chapter(index: 0, title: "Ch 1", startSeconds: 0, endSeconds: 20, isEnabled: true),
            Chapter(index: 1, title: "Ch 2", startSeconds: 20, endSeconds: 60, isEnabled: true),
        ]
        model.state.currentChapterIndex = 0
        model.state.absRestoreComplete = true
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 18.0).get()
        model.seedResumeCheckpointBaseline(position: 18.0)

        nonisolated(unsafe) var saved: [ResumeCheckpoint] = []
        let queue = DispatchQueue(label: "com.echo.tests.playerModel.hooks")
        model.resumeCheckpointWriter = ResumeCheckpointWriter(queue: queue) { checkpoint in
            saved.append(checkpoint)
            return .success(())
        }

        // Cross into Chapter 2 via updateCurrentChapterFromPlayerTime -> onChapterChanged hook.
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 22.0).get()
        model.updateCurrentChapterFromPlayerTime()
        model.resumeCheckpointWriter.flush()
        #expect(saved.count == 1)
        #expect(saved.last?.reason == .chapterChange)
        #expect(saved.last?.offset == 22.0)

        // Deliberate restart at 0 via seek(toSeconds: 0) -> coordinator_seekCompleted hook.
        model.playbackController.seek(toSeconds: 0, chosenByUser: true)
        model.resumeCheckpointWriter.flush()
        #expect(saved.count == 2)
        #expect(saved.last?.offset == 0.0)
    }

    @Test func pauseForcesABSPushAndBackgroundPersistsInsideBackgroundTask() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("echo-c3-player-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("pending.json")
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 60)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let db = try DatabaseService(inMemory: ())
        let server = ABSServerRecord(
            id: "srv-c3",
            baseURL: "https://abs.example.test",
            username: "dan",
            defaultLibraryId: "lib-1",
            addedAt: "2026-12-09T00:00:00Z",
            isActive: true)
        try ABSServerDAO(db: db.writer).upsertAndSetActive(server)

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        model.databaseService = db
        model.absPendingProgressStore = ABSPendingProgressStore(fileURL: storeURL)

        actor PatchLog {
            var times: [Double] = []
            func record(_ t: Double) { times.append(t) }
        }
        let patchLog = PatchLog()
        model.absProgressPushCoordinator = ABSProgressPushCoordinator(
            store: model.absPendingProgressStore,
            sendPatch: { record in await patchLog.record(record.currentTime) })

        let book = audioURL.appendingPathExtension("abs-c3-book")
        let track = Track(url: audioURL, title: "Fixture")
        model.state.bookIdentityURL = book
        model.state.tracks = [track]
        model.state.currentIndex = 0
        model.state.durationSeconds = 60
        model.absSyncRemoteItemID = "remote-c3"
        model.absSyncBookServerID = server.id
        model.absSyncBookAccount = server.username
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 22.0).get()
        model.state.absRestoreComplete = true
        model.state.absProgressTrust.acceptPosition()
        model.seedResumeCheckpointBaseline(position: 0)

        let key = ABSPendingProgressKey(
            serverID: server.id, account: server.username, itemID: "remote-c3")

        // C-3a: pause() sets isPlaying = false BEFORE coordinator_saveProgress, yet must still push.
        model.pause()
        #expect(model.isPlaying == false)
        _ = await model.absProgressPushCoordinator?.flush(key: key)
        #expect(await patchLog.times == [22.0])

        // C-3b: persistCurrentState() wraps the background push in beginBackgroundTask / endBackgroundTask.
        nonisolated final class BGTaskLog: @unchecked Sendable {
            var startedNames: [String] = []
            var endedIDs: [UIBackgroundTaskIdentifier] = []
        }
        let bgLog = BGTaskLog()
        let fakeID = UIBackgroundTaskIdentifier(rawValue: 777)
        model.absBackgroundTaskStarter = { name, _ in
            bgLog.startedNames.append(name)
            return fakeID
        }
        model.absBackgroundTaskEnder = { id in
            bgLog.endedIDs.append(id)
        }

        try model.playbackController.replaceCurrentItem(with: audioURL, startTime: 44.0).get()
        model.persistCurrentState()
        _ = await model.absProgressPushCoordinator?.flush(key: key)
        // Give the MainActor defer task a turn to end the background task.
        try await Task.sleep(for: .milliseconds(50))

        #expect(bgLog.startedNames == ["ABS progress sync"])
        #expect(bgLog.endedIDs == [fakeID])
        #expect(await patchLog.times == [22.0, 44.0])
    }

    @Test("Selecting one MP3 from a folder resolves the whole sibling playlist")
    func selectedMP3ExpandsToSiblingPlaylist() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = folder.appendingPathComponent("01.mp3")
        let selected = folder.appendingPathComponent("02.mp3")
        try Data().write(to: first)
        try Data().write(to: selected)

        let result = PlaylistSelectionResolver.resolve(url: selected) { folderURL in
            [
                Track(url: folderURL.appendingPathComponent("01.mp3"), title: "01"),
                Track(url: folderURL.appendingPathComponent("02.mp3"), title: "02"),
            ]
        }

        #expect(result.isDirectory == false)
        #expect(result.tracks.map(\.url) == [first, selected])
        #expect(result.preferredTrackURL == selected)
    }

    @Test("Selecting one M4B does not enlist unrelated sibling audiobooks")
    func selectedM4BRemainsSingleTrack() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let selected = folder.appendingPathComponent("book.m4b")
        try Data().write(to: selected)

        var didEnumerateSiblings = false
        let result = PlaylistSelectionResolver.resolve(url: selected) { folderURL in
            didEnumerateSiblings = true
            return [
                Track(url: folderURL.appendingPathComponent("book.m4b"), title: "Book"),
                Track(
                    url: folderURL.appendingPathComponent("book.pronunciation-reel.m4b"),
                    title: "Pronunciation Review"),
                Track(
                    url: folderURL.appendingPathComponent("unrelated-audiobook.m4b"),
                    title: "Unrelated Audiobook"),
            ]
        }

        #expect(didEnumerateSiblings == false)
        #expect(result.isDirectory == false)
        #expect(result.tracks.map(\.url) == [selected])
        #expect(result.preferredTrackURL == nil)
    }

    @Test("Selecting a folder preserves an intentional multi-volume M4B playlist")
    func selectedFolderPreservesM4BPlaylist() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let volumeOne = Track(
            url: folder.appendingPathComponent("volume-1.m4b"),
            title: "Volume 1")
        let volumeTwo = Track(
            url: folder.appendingPathComponent("volume-2.m4b"),
            title: "Volume 2")

        var enumeratedFolder: URL?
        let result = PlaylistSelectionResolver.resolve(url: folder) { folderURL in
            enumeratedFolder = folderURL
            return [volumeOne, volumeTwo]
        }

        #expect(enumeratedFolder == folder)
        #expect(result.isDirectory)
        #expect(result.tracks.map(\.url) == [volumeOne.url, volumeTwo.url])
        #expect(result.preferredTrackURL == nil)
    }

    @Test("Direct books attach only unambiguous companion documents")
    func directBookCompanionSelectionIsUnambiguous() {
        let folder = URL(fileURLWithPath: "/tmp/Messy Audiobooks", isDirectory: true)
        let book = folder.appendingPathComponent("book.m4b")
        let reviewReel = folder.appendingPathComponent("book-review.m4b")
        let matchingEPUB = folder.appendingPathComponent("book.epub")
        let unrelatedEPUB = folder.appendingPathComponent("other.epub")

        #expect(
            CompanionDocumentSelector.select(
                documents: [unrelatedEPUB, matchingEPUB],
                for: book,
                folderIsDirectory: false,
                siblingFiles: [book, reviewReel, unrelatedEPUB, matchingEPUB]
            ) == matchingEPUB)
        #expect(
            CompanionDocumentSelector.select(
                documents: [unrelatedEPUB],
                for: book,
                folderIsDirectory: false,
                siblingFiles: [book, reviewReel, unrelatedEPUB]
            ) == nil)
        #expect(
            CompanionDocumentSelector.select(
                documents: [unrelatedEPUB],
                for: book,
                folderIsDirectory: false,
                siblingFiles: [book, unrelatedEPUB]
            ) == unrelatedEPUB)
    }

    @Test("Direct M4B PDF availability ignores unrelated sibling documents")
    func directM4BPDFRequiresUnambiguousCompanion() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let selected = folder.appendingPathComponent("book-a.m4b")
        let sibling = folder.appendingPathComponent("book-b.m4b")
        try Data().write(to: selected)
        try Data().write(to: sibling)
        try Data().write(to: folder.appendingPathComponent("book-b.pdf"))

        let model = PlayerModel()
        model.folderURL = folder
        model.state.bookIdentityURL = selected
        #expect(model.hasPDF == false)

        try Data().write(to: folder.appendingPathComponent("book-a.pdf"))
        model.state.documentIngestionTrigger += 1
        #expect(model.hasPDF)
    }

    @Test("A directly selected PDF does not require parent-folder access")
    func directPDFUsesSelectedFileForAvailabilityAndPageMode() async throws {
        let inaccessibleParent = URL(fileURLWithPath: "/provider/no-parent-grant")
        let selectedPDF = inaccessibleParent.appendingPathComponent("selected.pdf")
        let model = PlayerModel()
        model.folderURL = inaccessibleParent
        model.state.bookIdentityURL = inaccessibleParent
        model.state.sourceDocumentURL = selectedPDF

        #expect(model.hasPDF)
        let resolved = try await PDFDocumentView.preferredPDFURL(
            in: inaccessibleParent,
            sourceDocumentURL: selectedPDF,
            bookURL: inaccessibleParent,
            bookTitle: "Selected")
        #expect(resolved == selectedPDF)
    }

    @Test("Opening an audio-less document clears prior book artwork")
    func audiolessDocumentClearsPriorArtwork() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            BookPreferencesService.saveSourceDocumentURL(nil, for: folder.absoluteString)
        }
        let pdf = folder.appendingPathComponent("study.pdf")
        try Data("%PDF-1.4".utf8).write(to: pdf)

        let model = PlayerModel()
        model.state.thumbnailImage = UIImage()
        model.state.currentDisplayArtwork = UIImage()

        model.loadFolder(pdf, autoplay: false, persistBookmark: false)

        #expect(model.state.thumbnailImage == nil)
        #expect(model.state.currentDisplayArtwork == nil)
    }

    @Test("Opening one M4B replaces stale folder aggregation and uses file book identity")
    func openingM4BResetsFolderAggregationAndIdentity() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let selected = folder.appendingPathComponent("book.m4b")
        try Data().write(to: selected)

        let model = PlayerModel()
        let staleFirst = M4BBook(
            url: folder.appendingPathComponent("old-1.m4b"), title: "Old 1",
            duration: 100, chapters: [])
        let staleSecond = M4BBook(
            url: folder.appendingPathComponent("old-2.m4b"), title: "Old 2",
            duration: 200, chapters: [], cumulativeStartOffset: 100, trackIndex: 1)
        model.state.m4bBooks = [staleFirst, staleSecond]
        model.state.aggregatedChapters = [
            AggregatedChapter(
                bookTitle: "Old 1", bookIndex: 0, chapterTitle: "Old chapter",
                chapterIndex: 0, startSeconds: 0, endSeconds: 100,
                sourceBookURL: staleFirst.url)
        ]
        model.state.totalBookDuration = 300

        model.loadFolder(selected, autoplay: false, persistBookmark: false)

        #expect(model.tracks.map(\.url) == [selected])
        #expect(model.folderURL == folder)
        #expect(model.state.bookIdentityURL == selected)
        #expect(model.persistenceFolderURL == nil)
        #expect(model.state.m4bBooks.isEmpty)
        #expect(model.state.aggregatedChapters.isEmpty)
        #expect(model.state.totalBookDuration == 0)
        #expect(model.state.isMultiM4B == false)
    }

    @Test(
        "PlayerModel importEPUB preserves the source EPUB file when imported from the same folder")
    func importEPUBPreservesSourceWhenSameFolder() async throws {
        let model = PlayerModel()
        let db = try DatabaseService(inMemory: ())
        model.databaseService = db

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        model.folderURL = tmpDir

        // Create a fake EPUB file inside the folder
        let epubURL = tmpDir.appendingPathComponent("test.epub")
        try Data("fake epub content".utf8).write(to: epubURL)

        // Verify the file exists initially
        #expect(FileManager.default.fileExists(atPath: epubURL.path))

        do {
            _ = try await model.importEPUBDocument(from: epubURL)
            Issue.record("Expected fake EPUB payload to report scanner failure.")
        } catch EPUBImportCoordinator.ImportError.scannerFailed(let url, let underlying) {
            #expect(url == epubURL)
            #expect(underlying != nil)
        } catch {
            Issue.record("Expected scanner failure, got \(error).")
        }

        // Verify the file was NOT deleted!
        #expect(FileManager.default.fileExists(atPath: epubURL.path))
    }

    @Test(
        "PlayerModel importEPUB deletes other EPUBs and copies new one when imported from outside folder"
    )
    func importEPUBDeletesOtherEPUBs() async throws {
        let model = PlayerModel()
        let db = try DatabaseService(inMemory: ())
        model.databaseService = db

        let fixtureURL = try #require(
            Bundle(for: PlayerModelFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        model.folderURL = tmpDir
        model.state.chapters = [
            Chapter(index: 0, title: "Chapter One", startSeconds: 0, endSeconds: 1800),
            Chapter(index: 1, title: "Chapter Two", startSeconds: 1800, endSeconds: 3600),
        ]
        model.state.durationSeconds = 3600
        try db.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Fixture', 3600)",
                arguments: [tmpDir.absoluteString]
            )
        }

        // Create an existing epub in the folder (which should be deleted)
        let oldEpubURL = tmpDir.appendingPathComponent("old.epub")
        try Data("old epub content".utf8).write(to: oldEpubURL)

        // Create source epub outside the folder
        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceEpubURL = outerDir.appendingPathComponent("minimal-book.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: sourceEpubURL)
        try Data("[]".utf8).write(
            to: tmpDir.appendingPathComponent("minimal-book.alignment.json")
        )

        // Trigger importEPUB through the async path so cleanup has completed before assertions.
        let result = try await model.importEPUBDocument(from: sourceEpubURL)
        let destinationURL = tmpDir.appendingPathComponent("minimal-book.epub")
        #expect(result.destinationURL == destinationURL)

        // Verify old EPUB is deleted to ensure a single companion document
        #expect(!FileManager.default.fileExists(atPath: oldEpubURL.path))

        // Verify new EPUB is copied into folder
        #expect(FileManager.default.fileExists(atPath: destinationURL.path))

        // Verify source EPUB at original location is NOT deleted
        #expect(FileManager.default.fileExists(atPath: sourceEpubURL.path))
    }

    @Test("openLibraryBook surfaces the player by switching to the Now Playing tab")
    func openLibraryBookSwitchesToNowPlaying() throws {
        let model = PlayerModel()
        model.databaseService = try DatabaseService(inMemory: ())
        // The user is browsing the Library shelf when they tap a book.
        model.selectedTab = .library

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let rootRequestBeforeOpen = model.nowPlayingRootRequestID
        model.openLibraryBook(LibraryOpenTarget(url: folder, scopedRoot: nil))

        // Without this the book loads behind the still-visible shelf and the tap
        // looks like it "did nothing".
        #expect(model.selectedTab == .nowPlaying)
        // The Listen tab keeps its NavigationPath across tab switches, so without
        // a reset request the new book appears under whatever child screen the
        // previous book was left on — a chapter list showing the old chapters.
        #expect(model.nowPlayingRootRequestID != rootRequestBeforeOpen)
    }

    @Test("Each library open requests its own Listen-root reset")
    func openLibraryBookRequestsAFreshRootResetEveryTime() throws {
        let model = PlayerModel()
        model.databaseService = try DatabaseService(inMemory: ())

        let first = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        model.openLibraryBook(LibraryOpenTarget(url: first, scopedRoot: nil))
        let afterFirstOpen = model.nowPlayingRootRequestID

        let second = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        model.openLibraryBook(LibraryOpenTarget(url: second, scopedRoot: nil))

        // `.onChange` only fires on a *different* value. A stamp that repeated
        // would leave the second open stranded on the first book's child screen.
        #expect(model.nowPlayingRootRequestID != afterFirstOpen)
    }

    @Test("registerLibraryRoot ignores picked files")
    func registerLibraryRootIgnoresPickedFiles() async throws {
        let model = PlayerModel()
        let db = try DatabaseService(inMemory: ())
        model.databaseService = db

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let pickedFile = folder.appendingPathComponent("Book.m4b")
        try Data().write(to: pickedFile)

        await model.registerLibraryRoot(url: pickedFile)

        #expect(try LibraryRootDAO(db: db.writer).all().isEmpty)
    }

    @Test("Reader tab reserves compact bottom dock clearance")
    func readerTabUsesCompactBottomInset() {
        let model = PlayerModel()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        model.folderURL = folder
        model.state.tracks = [
            Track(url: folder.appendingPathComponent("chapter.m4b"), title: "Chapter")
        ]

        model.selectedTab = .nowPlaying
        #expect(model.bottomInset == PlayerModel.nowPlayingBottomInset)

        model.selectedTab = .read
        #expect(model.bottomInset == PlayerModel.compactPlaybackBottomInset)
        #expect(model.bottomInset < PlayerModel.nowPlayingBottomInset)
    }

    @Test("hasPreviousChapter / hasNextChapter reflect chapter bounds")
    func chapterNavBoundsHelpers() {
        let model = PlayerModel()

        // No chapters → both false (single-chapter / marker-less book).
        #expect(model.hasChapterNavigation == false)
        #expect(model.hasPreviousChapter == false)
        #expect(model.hasNextChapter == false)

        // Three chapters, positioned at the first chapter.
        model.state.chapters = [
            Chapter(index: 0, title: "One", startSeconds: 0, endSeconds: 10),
            Chapter(index: 1, title: "Two", startSeconds: 10, endSeconds: 20),
            Chapter(index: 2, title: "Three", startSeconds: 20, endSeconds: 30),
        ]
        model.state.currentChapterIndex = 0
        #expect(model.hasChapterNavigation == true)
        #expect(model.hasPreviousChapter == false)
        #expect(model.hasNextChapter == true)

        // Middle chapter → both directions available.
        model.state.currentChapterIndex = 1
        #expect(model.hasPreviousChapter == true)
        #expect(model.hasNextChapter == true)

        // Last chapter → only previous.
        model.state.currentChapterIndex = 2
        #expect(model.hasPreviousChapter == true)
        #expect(model.hasNextChapter == false)

        // chapters present but index unresolved (nil) → treated as index 0.
        model.state.currentChapterIndex = nil
        #expect(model.hasPreviousChapter == false)
        #expect(model.hasNextChapter == true)

        // MP3-folder books load as multiple tracks, but each MP3 usually has a
        // single synthetic chapter. The chapter chevrons still need to navigate
        // between files so users do not have to open the chapter/file picker for
        // every track.
        model.state.chapters = [
            Chapter(index: 0, title: "05 - Chapter 5", startSeconds: 0, endSeconds: 600)
        ]
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book/04.mp3"), title: "04 - Chapter 4"),
            Track(url: URL(fileURLWithPath: "/tmp/book/05.mp3"), title: "05 - Chapter 5"),
            Track(url: URL(fileURLWithPath: "/tmp/book/06.mp3"), title: "06 - Chapter 6"),
        ]
        model.state.currentIndex = 1
        model.state.currentChapterIndex = nil
        #expect(model.hasChapterNavigation == true)
        #expect(model.hasPreviousChapter == true)
        #expect(model.hasNextChapter == true)
    }

    @Test("togglePlayPause routes start branch through PlayerModel.play")
    func togglePlayPauseUsesNarrationAwarePlayPath() throws {
        let source = try Self.source(named: "PlayerModel.swift")
        #expect(source.contains("func togglePlayPause()"))
        #expect(
            source.contains(
                "if isPlaying {\n            pause()\n        } else {\n            play()\n        }"
            ))
        #expect(
            !source.contains(
                "func togglePlayPause() {\n        playbackController.togglePlayPause()\n    }"))
    }

    @Test("narration books count as playback content before tracks exist")
    func narrationBooksCountAsPlaybackContent() throws {
        let source = try Self.source(named: "PlayerModel+Narration.swift")
        #expect(source.contains("var hasPlaybackContent: Bool"))
        #expect(source.contains("!state.tracks.isEmpty"))
        #expect(source.contains("isNarrationBook && NarrationCapability.supportsOnDeviceNarration"))
    }

    @Test("free users hit narration paywall after first uncached chapter")
    func narrationRenderGateShowsPaywallWhenFreeCapReached() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionPlayback(
            to: .playing(chapterDisplayNumber: 1), event: nil)
        model.state.narrationRenderInFlight = true
        model.state.awaitingNarrationChapter = true
        model.setFreeTierGate(
            FreeTierGate(
                entitlement: FakeEntitlement(),
                narratedChapters: { _ in FreeTierGate.freeNarrationChaptersPerBook }
            )
        )

        #expect(
            !model.allowNarrationRenderOrPresentPaywall(
                audiobookID: "book",
                alreadyRenderedThisChapter: false
            )
        )
        #expect(model.showPaywall)
        #expect(model.paywallContext == .narrationCap)
        #expect(model.state.narrationRenderInFlight == false)
        #expect(model.state.awaitingNarrationChapter == false)
        #expect(
            model.narrationPlaybackState.snapshot.render
                == .blocked(message: PaywallContext.narrationCap.subheadline))
        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
        let event = model.narrationPlaybackState.events.last
        #expect(event?.category == .error)
        #expect(event?.severity == .warning)
        #expect(event?.message == PaywallContext.narrationCap.subheadline)
        #expect(event?.descriptor.developerMessage == "render blocked by narration entitlement")
        #expect(event?.descriptor.privateDetail == nil)
        #expect(event?.descriptor.developerMessage.contains("book") == false)
    }

    @Test("cached narration chapters stay playable at the free cap")
    func cachedNarrationRenderGateBypassesPaywall() {
        let model = PlayerModel()
        model.setFreeTierGate(
            FreeTierGate(
                entitlement: FakeEntitlement(),
                narratedChapters: { _ in FreeTierGate.freeNarrationChaptersPerBook }
            )
        )

        #expect(
            model.allowNarrationRenderOrPresentPaywall(
                audiobookID: "book",
                alreadyRenderedThisChapter: true
            )
        )
        #expect(!model.showPaywall)
    }

    @Test("narration playback renders and queues segment files")
    func narrationPlaybackUsesSegmentPlan() throws {
        let source = try Self.source(named: "PlayerModel+Narration.swift")
        #expect(source.contains("let preparation = try await NarrationPlaybackPlanPreparation.prepare("))
        #expect(source.contains("let segments = preparation.segments"))
        #expect(source.contains("NarrationSegmentPlanner.resume("))
        #expect(source.contains("NarrationSegmentPlanner.beforeResume("))
        #expect(source.contains("await service.segmentCacheURL("))
        #expect(source.contains("try await service.renderSegment("))
        #expect(source.contains("sourceChapterKey: segment.sourceChapterKey"))
        #expect(source.contains("voice: segment.voice"))
        #expect(source.contains("NarrationCacheStore.staleFiles("))
        #expect(!source.contains("voice: voice.id"))
        #expect(!source.contains("narrationVoiceForFiles"))
        #expect(!source.contains("try await service.renderChapter("))

        let preparationIndex = try #require(source.range(of: "let preparation = try await"))
        let cleanupIndex = try #require(source.range(of: "NarrationCacheStore.staleFiles("))
        let synthesisIndex = try #require(source.range(of: "self.narrationTTS.prepare("))
        #expect(preparationIndex.lowerBound < cleanupIndex.lowerBound)
        #expect(cleanupIndex.lowerBound < synthesisIndex.lowerBound)
    }

    @Test func narrationTaskGuardRejectsSwitchedBook() {
        #expect(throws: CancellationError.self) {
            try NarrationRenderPolicy.checkTaskIsActive(
                currentFolderURL: "file:///new-book/",
                audiobookID: "file:///old-book/")
        }
    }

    @Test func sameBookRestartRejectsStalePreparationProgress() {
        let model = PlayerModel()
        let bookURL = URL(fileURLWithPath: "/same-book", isDirectory: true)
        model.folderURL = bookURL
        let staleOperation = model.replaceNarrationOperation()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.handleNarrationPreparationProgress(
            .ready,
            operation: staleOperation,
            audiobookID: bookURL.absoluteString)
        #expect(model.narrationPlaybackState.snapshot.render == .modelReady)

        _ = model.replaceNarrationOperation()
        model.narrationPlaybackState.transitionRender(
            to: .planning,
            event: nil)
        model.handleNarrationPreparationProgress(
            .ready,
            operation: staleOperation,
            audiobookID: bookURL.absoluteString)

        #expect(model.narrationPlaybackState.snapshot.render == .planning)
    }

    @Test func preparationProgressMapsToExactLifecycle() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Downloading lifecycle"

        model.handleNarrationPreparationProgress(
            .downloadingModel(receivedBytes: 50, totalBytes: 100),
            operation: operation, audiobookID: audiobookID)

        #expect(
            model.narrationPlaybackState.snapshot.render
                == .downloadingModel(receivedBytes: 50, totalBytes: 100))
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .info,
                    message: "Downloading model (50%)",
                    developerMessage: "model download received=50 total=100"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Downloading lifecycle")
    }

    @Test func checkingModelMapsEventAndPublishesNowPlaying() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Checking lifecycle"

        model.handleNarrationPreparationProgress(
            .checkingModel(expectedBytes: 42),
            operation: operation, audiobookID: audiobookID)

        #expect(
            model.narrationPlaybackState.snapshot.render
                == .checkingModel(expectedBytes: 42))
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .info,
                    message: "Checking narration model",
                    developerMessage: "model cache check expectedBytes=42"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Checking lifecycle")
    }

    @Test func modelCacheHitMapsEventAndPublishesNowPlaying() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Cache lifecycle"

        model.handleNarrationPreparationProgress(
            .modelCacheHit(byteCount: 84),
            operation: operation, audiobookID: audiobookID)

        #expect(
            model.narrationPlaybackState.snapshot.render
                == .validatingModel(byteCount: 84))
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .notice,
                    message: "Narration model found in cache",
                    developerMessage: "model cache hit bytes=84"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Cache lifecycle")
    }

    @Test func validatingModelMapsEventAndPublishesNowPlaying() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Validation lifecycle"

        model.handleNarrationPreparationProgress(
            .validatingModel(byteCount: 126),
            operation: operation, audiobookID: audiobookID)

        #expect(
            model.narrationPlaybackState.snapshot.render
                == .validatingModel(byteCount: 126))
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .info,
                    message: "Validating narration model",
                    developerMessage: "model validating bytes=126"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Validation lifecycle")
    }

    @Test func loadingModelMapsEventAndPublishesNowPlaying() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Loading lifecycle"
        let before = Date()

        model.handleNarrationPreparationProgress(
            .loadingModel,
            operation: operation, audiobookID: audiobookID)

        guard case .loadingModel(let startedAt) = model.narrationPlaybackState.snapshot.render
        else {
            Issue.record("Expected loading-model render activity")
            return
        }
        #expect(startedAt >= before)
        #expect(startedAt <= Date())
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .notice,
                    message: "Loading narration model",
                    developerMessage: "model session loading"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Loading lifecycle")
    }

    @Test func readyMapsEventAndPublishesNowPlaying() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }
        model.state.currentTitle = "Ready lifecycle"

        model.handleNarrationPreparationProgress(
            .ready,
            operation: operation, audiobookID: audiobookID)

        #expect(model.narrationPlaybackState.snapshot.render == .modelReady)
        #expect(
            model.narrationPlaybackState.events.last?.descriptor
                == .init(
                    category: .model, severity: .notice,
                    message: "Narration model ready",
                    developerMessage: "model session ready"))
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Ready lifecycle")
    }

    @Test func modelDownloadPublishesOnlyNewMilestones() {
        let (model, operation, audiobookID) = preparationContext()
        let center = MPNowPlayingInfoCenter.default()
        let priorInfo = center.nowPlayingInfo
        defer { center.nowPlayingInfo = priorInfo }

        model.state.currentTitle = "Initial milestone"
        model.handleNarrationPreparationProgress(
            .downloadingModel(receivedBytes: 1, totalBytes: 100),
            operation: operation, audiobookID: audiobookID)
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Initial milestone")

        model.state.currentTitle = "Same milestone"
        model.handleNarrationPreparationProgress(
            .downloadingModel(receivedBytes: 4, totalBytes: 100),
            operation: operation, audiobookID: audiobookID)
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Initial milestone")

        model.state.currentTitle = "Next milestone"
        model.handleNarrationPreparationProgress(
            .downloadingModel(receivedBytes: 5, totalBytes: 100),
            operation: operation, audiobookID: audiobookID)
        #expect(
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
                == "Next milestone")
    }

    @Test func planPreparationRecordsBufferSelectedVoiceAndZeroOverrides() throws {
        let model = PlayerModel()
        let voice = try #require(VoiceCatalog.voice(for: VoiceID("bm_daniel")))
        model.narrationPlaybackState.beginSession(defaultVoiceID: voice.id)

        model.recordNarrationPlanPreparation(
            totalSegments: 7,
            voice: voice,
            voiceOverrideCount: 0)

        #expect(model.narrationPlaybackState.snapshot.buffer.totalSegments == 7)
        #expect(model.state.narrationDefaultVoice == VoiceID("bm_daniel"))
        #expect(model.state.narrationVoiceOverrideCount == 0)
        #expect(
            model.narrationPlaybackState.events.suffix(2).map(\.descriptor)
                == [
                    .init(
                        category: .voice, severity: .notice,
                        message: "Selected voice: Daniel",
                        developerMessage: "default voice selected id=bm_daniel"),
                    .init(
                        category: .voice, severity: .info,
                        message: "Chapter voice overrides: 0",
                        developerMessage: "chapter voice overrides count=0"),
                ])
    }

    @Test func queuedNarrationSegmentUpdatesPlayableBuffer() {
        let model = PlayerModel()
        model.tracks = [
            Track(url: URL(fileURLWithPath: "/segment-0.m4a"), title: "One"),
            Track(url: URL(fileURLWithPath: "/segment-1.m4a"), title: "Two"),
            Track(url: URL(fileURLWithPath: "/segment-2.m4a"), title: "Three"),
        ]
        model.state.currentIndex = 1

        model.recordNarrationSegmentQueued(
            totalSegments: 6,
            chapterDisplayNumber: 2,
            segmentIndex: 1)

        #expect(model.narrationPlaybackState.snapshot.buffer.readyAhead == 1)
        #expect(model.narrationPlaybackState.events.last?.category == .buffer)
        #expect(model.narrationPlaybackState.events.last?.message == "Chapter 2 added to playback queue")
    }

    @Test func narrationBufferRefreshesWhenPlaybackAdvancesWithoutInsertion() {
        let model = PlayerModel()
        model.folderURL = URL(fileURLWithPath: "/tmp/narration-book", isDirectory: true)
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.tracks = [
            Track(url: URL(fileURLWithPath: "/missing/segment-0.m4a"), title: "One"),
            Track(url: URL(fileURLWithPath: "/missing/segment-1.m4a"), title: "Two"),
            Track(url: URL(fileURLWithPath: "/missing/segment-2.m4a"), title: "Three"),
        ]
        model.state.currentIndex = 0
        model.recordNarrationSegmentQueued(
            totalSegments: 3, chapterDisplayNumber: 3, segmentIndex: 2)
        #expect(model.narrationPlaybackState.snapshot.buffer.readyAhead == 2)

        model.playerLoadingCoordinator.prepareToPlay(index: 1, autoplay: false)

        #expect(model.state.currentIndex == 1)
        #expect(model.narrationPlaybackState.snapshot.buffer.currentPlaybackIndex == 1)
        #expect(model.narrationPlaybackState.snapshot.buffer.readyAhead == 1)
    }

    @Test func narrationBufferRefreshesWhenFutureQueueItemsAreRemoved() throws {
        let model = PlayerModel()
        let database = try DatabaseService(inMemory: ())
        model.databaseService = database
        model.folderURL = URL(fileURLWithPath: "/tmp/narration-book", isDirectory: true)
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/segment-0.m4a"), title: "One"),
            Track(url: URL(fileURLWithPath: "/tmp/segment-1.m4a"), title: "Two"),
            Track(url: URL(fileURLWithPath: "/tmp/segment-2.m4a"), title: "Three"),
        ]
        model.state.currentIndex = 0
        model.state.narrationOutline = [
            NarrationOutlineChapter(
                chapterIndex: 1, displayNumber: 2, title: "Private title",
                isExcluded: false, isRendered: true)
        ]
        model.narrationExpectedFileNamesByChapter = [
            1: ["segment-1.m4a", "segment-2.m4a"]
        ]
        model.recordNarrationSegmentQueued(
            totalSegments: 3, chapterDisplayNumber: 3, segmentIndex: 2)

        model.toggleNarrationChapterExcluded(chapterIndex: 1)

        #expect(model.tracks.count == 1)
        #expect(model.narrationPlaybackState.snapshot.buffer.queuedSegments == 1)
        #expect(model.narrationPlaybackState.snapshot.buffer.readyAhead == 0)
    }

    @Test func firstTrackPreparationPublishesNarrationLoading() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 1)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        model.folderURL = audioURL.deletingLastPathComponent()
        model.tracks = [Track(url: audioURL, title: "Private title")]
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.playerLoadingCoordinator.prepareToPlay(index: 0, autoplay: false)

        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .loading(chapterDisplayNumber: 1))
        #expect(model.narrationPlaybackState.events.last?.message == "Loading narration audio")
    }

    @Test func failedNarrationAudioLoadDoesNotReportPlayingOrExposePathPublicly() {
        let model = PlayerModel()
        model.folderURL = URL(fileURLWithPath: "/tmp/narration-book", isDirectory: true)
        model.tracks = [
            Track(
                url: URL(fileURLWithPath: "/private/missing/Hidden Title.m4a"),
                title: "Hidden Title")
        ]
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.play()

        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .failed(message: "Unable to load narration audio"))
        #expect(model.isPlaying == false)
        let event = model.narrationPlaybackState.events.last
        #expect(event?.message == "Unable to load narration audio")
        #expect(event?.descriptor.developerMessage == "playback audio load failed")
        #expect(event?.descriptor.privateDetail?.isEmpty == false)
        #expect(event?.message.contains("Hidden Title") == false)
        #expect(event?.descriptor.developerMessage.contains("Hidden Title") == false)
    }

    @Test func modelReadyRenderInFlightGapDoesNotRestartNarrationFromPlay() throws {
        let (model, root) = try makeNarrationModel(tts: MockTTSEngine(), text: "Narrate me")
        defer {
            model.narrationRenderTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionRender(to: .modelReady, event: nil)
        model.state.narrationRenderInFlight = true

        model.play()

        #expect(model.narrationPlaybackState.snapshot.render == .modelReady)
    }

    @Test func startingRenderRecordsStructuredUnitAndVoiceName() {
        let model = PlayerModel()
        let startedAt = Date(timeIntervalSince1970: 100)

        let unit = model.beginNarrationRenderUnit(
            chapterDisplayNumber: 2,
            segmentIndex: 1,
            voiceID: VoiceID("bm_daniel"),
            totalBlocks: 4,
            at: startedAt)

        #expect(
            unit
                == NarrationRenderUnitStatus(
                    chapterDisplayNumber: 2,
                    segmentIndex: 1,
                    voiceID: VoiceID("bm_daniel"),
                    completedBlocks: 0,
                    totalBlocks: 4,
                    startedAt: startedAt,
                    lastProgressAt: startedAt))
        #expect(model.narrationPlaybackState.snapshot.render == .rendering(unit))
        #expect(model.narrationPlaybackState.events.last?.message == "Rendering chapter 2 with Daniel")
    }

    @Test func backpressureRecordsOnceAndResumesTheSameUnit() {
        let model = PlayerModel()
        let unit = model.beginNarrationRenderUnit(
            chapterDisplayNumber: 2,
            segmentIndex: 1,
            voiceID: VoiceID("bm_daniel"),
            totalBlocks: 4,
            at: Date(timeIntervalSince1970: 100))
        let eventCountBeforeHold = model.narrationPlaybackState.events.count

        model.holdNarrationRenderForBackpressure()
        model.holdNarrationRenderForBackpressure()

        #expect(model.narrationPlaybackState.snapshot.render == .heldByBackpressure(unit))
        #expect(model.narrationPlaybackState.events.count == eventCountBeforeHold + 1)

        model.resumeNarrationRenderAfterBackpressure()

        #expect(model.narrationPlaybackState.snapshot.render == .rendering(unit))
        #expect(model.narrationPlaybackState.events.count == eventCountBeforeHold + 1)
    }

    @Test func completingRenderDoesNotCompletePlayback() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionPlayback(
            to: .playing(chapterDisplayNumber: 2),
            event: nil)

        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.render == .complete)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .playing(chapterDisplayNumber: 2))
        #expect(model.narrationPlaybackState.events.last?.category == .render)
        #expect(model.narrationPlaybackState.events.last?.severity == .notice)
        #expect(model.narrationPlaybackState.events.last?.message == "All narration rendered")
        #expect(
            model.narrationPlaybackState.events.last?.descriptor.developerMessage
                == "render complete")
    }

    @Test func completingResumeBackfillSettlesTheExhaustedPlaybackQueue() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true

        // The final forward segment ends while earlier chapters still render.
        model.playbackController.nextTrack(naturalEnd: true)
        #expect(model.state.awaitingNarrationChapter)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .waitingForRender(chapterDisplayNumber: nil))

        // Backfill inserts only behind the audible track, preserving its index.
        model.state.tracks.insert(
            Track(url: URL(fileURLWithPath: "/tmp/book-ch0-s0-af_heart-v22.m4a"), title: "Chapter 1"),
            at: 0)
        model.state.currentIndex += 1
        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.render == .complete)
        #expect(!model.state.awaitingNarrationChapter)
        #expect(model.state.currentIndex == 1)
        #expect(model.narrationPlaybackState.snapshot.playback == .completed)
        #expect(model.narrationPlaybackState.events.last?.message == "Narration playback complete")
    }

    @Test func completingResumeBackfillPreservesAnExplicitUserPause() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack(naturalEnd: true)
        model.playbackController.pause()
        #expect(!model.state.awaitingNarrationChapter)
        let pausedPlayback = model.narrationPlaybackState.snapshot.playback

        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.render == .complete)
        #expect(model.narrationPlaybackState.snapshot.playback == pausedPlayback)
        #expect(model.state.currentIndex == 0)
    }

    @Test func completingManualNextQueueWaitStaysPaused() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack()
        #expect(model.state.awaitingNarrationChapter)

        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()

        #expect(!model.state.awaitingNarrationChapter)
        #expect(model.narrationPlaybackState.snapshot.playback == .paused(chapterDisplayNumber: 4))
        #expect(!model.narrationPlaybackState.events.contains {
            $0.message == "Narration playback complete"
        })
    }

    @Test func completingQueueWaitLoadsAnEnabledSuccessorOnce() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack(naturalEnd: true)
        #expect(model.state.awaitingNarrationChapter)

        var loadedIndices: [Int] = []
        model.playbackController.coordinator_loadTrack = { index, autoplay in
            #expect(autoplay)
            loadedIndices.append(index)
        }
        model.state.tracks.append(
            Track(url: URL(fileURLWithPath: "/tmp/book-ch4-s0-af_heart-v22.m4a"), title: "Chapter 5"))
        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()
        model.completeNarrationRendering()

        #expect(!model.state.awaitingNarrationChapter)
        #expect(loadedIndices == [1])
        #expect(model.narrationPlaybackState.snapshot.playback != .completed)
    }

    @Test func completingQueueWaitPublishesNaturalCompletionOnlyOnce() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack(naturalEnd: true)
        model.state.narrationRenderInFlight = false

        model.completeNarrationRendering()
        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.playback == .completed)
        #expect(model.narrationPlaybackState.events.filter {
            $0.message == "Narration playback complete"
        }.count == 1)
    }

    @Test func completingQueueWaitPreservesAnExplicitStop() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(url: URL(fileURLWithPath: "/tmp/book-ch3-s0-af_heart-v22.m4a"), title: "Chapter 4")
        ]
        model.state.currentIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack(naturalEnd: true)
        model.stop()
        #expect(!model.state.awaitingNarrationChapter)
        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)

        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
        #expect(!model.narrationPlaybackState.events.contains {
            $0.message == "Narration playback complete"
        })
    }

    @Test(arguments: ["seconds", "direct", "restart", "backward", "forward", "chapter"])
    func completingQueueWaitAfterUserNavigationStaysPaused(_ navigation: String) async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 3)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        defer { model.playbackController.audioEngine.cleanup() }
        model.playbackController.audioEngine.configureAudioSession()
        if case .failure = model.playbackController.replaceCurrentItem(with: audioURL) {
            Issue.record("The isolated silent audio fixture must load successfully")
            return
        }
        #expect(model.playbackController.audioEngine.isItemLoaded)
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [Track(url: audioURL, title: "Fixture")]
        model.state.currentIndex = 0
        model.state.chapters = [
            Chapter(index: 0, title: "Fixture", startSeconds: 0, endSeconds: 3)
        ]
        model.state.currentChapterIndex = 0
        model.state.narrationRenderInFlight = true
        model.playbackController.nextTrack(naturalEnd: true)
        #expect(model.state.awaitingNarrationChapter)

        switch navigation {
        case "seconds": model.playbackController.seek(toSeconds: 1)
        case "direct": model.playbackController.seek(to: 1)
        case "restart": model.playbackController.previousTrackOrRestart()
        case "backward": model.playbackController.skipBackward30()
        case "forward": model.playbackController.skipForward30()
        case "chapter": model.playbackController.seekToChapter(at: 0)
        default: Issue.record("Unexpected navigation fixture")
        }
        #expect(!model.state.awaitingNarrationChapter)
        let pausedPlayback = model.narrationPlaybackState.snapshot.playback
        guard case .paused = pausedPlayback else {
            Issue.record("User navigation must cancel the queue wait with paused activity")
            return
        }

        model.state.narrationRenderInFlight = false
        model.completeNarrationRendering()

        #expect(model.narrationPlaybackState.snapshot.playback == pausedPlayback)
        #expect(!model.narrationPlaybackState.events.contains {
            $0.message == "Narration playback complete"
        })
    }

    @Test func narrationWithNoPlannedChaptersStopsWithVisibleTerminalState() async throws {
        let (model, root) = try makeNarrationModel(tts: MockTTSEngine(), text: nil)
        defer {
            model.narrationRenderTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        model.startNarrationPlayback()
        await model.narrationRenderTask?.value

        #expect(model.narrationPlaybackState.hasSession)
        #expect(model.narrationPlaybackState.snapshot.render == .noNarratableText)
        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
        let event = model.narrationPlaybackState.events.last
        #expect(event?.category == .render)
        #expect(event?.severity == .notice)
        #expect(event?.message == "No text to narrate")
        #expect(event?.descriptor.developerMessage == "render stopped no narratable text")
        #expect(event?.descriptor.privateDetail == nil)
    }

    @Test func genericNarrationFailureKeepsPrivateDescriptionOutOfPublicDiagnostics()
        async throws
    {
        let (model, root) = try makeNarrationModel(
            tts: AlwaysFailingNarrationEngine(), text: "Private source words")
        defer {
            model.narrationRenderTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        model.startNarrationPlayback()
        await model.narrationRenderTask?.value

        let privateDescription = try #require(PrivateNarrationFailure().errorDescription)
        #expect(
            model.narrationPlaybackState.snapshot.render
                == .failed(message: privateDescription))
        let event = try #require(model.narrationPlaybackState.events.last)
        #expect(event.category == .error)
        #expect(event.severity == .error)
        #expect(event.message == privateDescription)
        #expect(event.descriptor.developerMessage.hasPrefix("render failed type="))
        #expect(event.descriptor.developerMessage.contains(privateDescription) == false)
        #expect(event.descriptor.developerMessage.contains(root.path) == false)
        #expect(event.descriptor.privateDetail == privateDescription)
    }

    @Test func cancellingCurrentNarrationOperationLeavesVisibleCancelledState() async throws {
        let probe = NarrationPrepareStartProbe()
        let (model, root) = try makeNarrationModel(
            tts: BlockingNarrationPrepareEngine(probe: probe), text: "Narrate this")
        defer {
            model.narrationRenderTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        model.startNarrationPlayback()
        let task = try #require(model.narrationRenderTask)
        await probe.waitForStartCount(1)
        task.cancel()
        await task.value

        #expect(model.narrationPlaybackState.snapshot.render == .cancelled)
        #expect(model.narrationPlaybackState.hasSession)
        let event = model.narrationPlaybackState.events.last
        #expect(event?.category == .render)
        #expect(event?.severity == .notice)
        #expect(event?.message == "Narration cancelled")
        #expect(event?.descriptor.developerMessage == "render cancelled")
        #expect(event?.descriptor.privateDetail == nil)
    }

    @Test func staleCancellationDoesNotMutateReplacementNarrationSession() async throws {
        let probe = NarrationPrepareStartProbe()
        let (model, root) = try makeNarrationModel(
            tts: BlockingNarrationPrepareEngine(probe: probe), text: "Narrate this")
        defer {
            model.narrationRenderTask?.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        model.startNarrationPlayback()
        let staleTask = try #require(model.narrationRenderTask)
        await probe.waitForStartCount(1)

        model.startNarrationPlayback()
        let replacementTask = try #require(model.narrationRenderTask)
        await probe.waitForStartCount(2)
        await staleTask.value

        #expect(model.narrationPlaybackState.hasSession)
        #expect(model.narrationPlaybackState.snapshot.render == .planning)
        #expect(
            model.narrationPlaybackState.events.contains { event in
                event.descriptor.developerMessage == "render cancelled"
            } == false)

        replacementTask.cancel()
        await replacementTask.value
    }

    @Test func loadFolderInvalidatesNarrationBeforeRecordingBookChangeAndReset() throws {
        let source = try Self.source(named: "PlayerModel.swift")
        let loadFolder = try #require(source.range(of: "func loadFolder("))
        let renderTaskCancellation = try #require(
            source.range(
                of: "narrationRenderTask?.cancel()",
                range: loadFolder.upperBound..<source.endIndex))
        let operationInvalidation = try #require(
            source.range(
                of: "replaceNarrationOperation()",
                range: renderTaskCancellation.upperBound..<source.endIndex))
        let cancellationEvent = try #require(
            source.range(
                of: "Narration cancelled because the active book changed",
                range: operationInvalidation.upperBound..<source.endIndex))
        let reset = try #require(
            source.range(
                of: "narrationPlaybackState.reset()",
                range: cancellationEvent.upperBound..<source.endIndex))

        #expect(renderTaskCancellation.lowerBound < operationInvalidation.lowerBound)
        #expect(operationInvalidation.lowerBound < cancellationEvent.lowerBound)
        #expect(cancellationEvent.lowerBound < reset.lowerBound)
    }

    @Test(
        "Loading a new book does not cancel an already-terminal narration session",
        arguments: [
            NarrationRenderActivity.complete,
            NarrationRenderActivity.failed(message: "Model unavailable"),
            NarrationRenderActivity.noNarratableText,
        ])
    func loadFolderDoesNotRecordBookChangeCancellationForTerminalNarration(
        activity: NarrationRenderActivity
    ) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionRender(to: activity, event: nil)
        let probe = NarrationEventMutationProbe(state: model.narrationPlaybackState)

        model.loadFolder(folder, autoplay: false, persistBookmark: false)

        #expect(model.narrationPlaybackState.hasSession == false)
        #expect(
            probe.developerMessagesBeforeMutation.contains(
                "render cancelled active book changed") == false)
    }

    @Test func loadFolderRecordsBookChangeCancellationForActiveNarrationBeforeReset() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionRender(to: .planning, event: nil)
        let probe = NarrationEventMutationProbe(state: model.narrationPlaybackState)

        model.loadFolder(folder, autoplay: false, persistBookmark: false)

        #expect(model.narrationPlaybackState.hasSession == false)
        #expect(
            probe.developerMessagesBeforeMutation.contains(
                "render cancelled active book changed"))
    }

    @Test func narrationQueueWaitResumePlayingEventsStayOrdered() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(
                url: URL(
                    fileURLWithPath:
                        "/tmp/private_title_book-ch2-s0-af_heart-v22.m4a"),
                title: "Private Chapter Title")
        ]
        model.state.currentIndex = 0
        let renderUnit = NarrationRenderUnitStatus(
            chapterDisplayNumber: 3,
            segmentIndex: 0,
            voiceID: VoiceID("af_heart"),
            completedBlocks: 0,
            totalBlocks: 4,
            startedAt: Date(timeIntervalSince1970: 100),
            lastProgressAt: Date(timeIntervalSince1970: 100))
        model.narrationPlaybackState.transitionRender(to: .rendering(renderUnit), event: nil)

        model.narrationPlaybackState.transitionPlayback(
            to: .waitingForRender(chapterDisplayNumber: 3),
            event: model.playbackEvent("Waiting for rendered narration", severity: .warning))
        model.narrationPlaybackState.transitionPlayback(
            to: .resuming(chapterDisplayNumber: 3),
            event: model.playbackEvent("Chapter 3 ready · resuming", severity: .notice))
        model.narrationPlaybackState.transitionPlayback(
            to: .playing(chapterDisplayNumber: 3),
            event: model.playbackEvent("Playing", severity: .notice))

        #expect(model.currentNarrationChapterDisplayNumber == 3)
        #expect(model.currentRenderingChapterDisplayNumber == 3)
        #expect(
            model.narrationPlaybackState.events.suffix(3).map(\.message)
                == [
                    "Waiting for rendered narration",
                    "Chapter 3 ready · resuming",
                    "Playing",
                ])
        let developerMessages = model.narrationPlaybackState.events.suffix(3).map {
            $0.descriptor.developerMessage
        }
        #expect(developerMessages.allSatisfy { !$0.contains("/tmp/") })
        #expect(developerMessages.allSatisfy { !$0.contains("Private Chapter Title") })
    }

    @Test func playbackChangesUpdateActiveNarrationSession() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(
                url: URL(fileURLWithPath: "/tmp/book-ch2-s0-af_heart-v22.m4a"),
                title: "Chapter 3")
        ]
        model.state.currentIndex = 0
        model.narrationPlaybackState.transitionRender(
            to: .rendering(
                NarrationRenderUnitStatus(
                    chapterDisplayNumber: 4,
                    segmentIndex: 0,
                    voiceID: VoiceID("af_heart"),
                    completedBlocks: 0,
                    totalBlocks: 4,
                    startedAt: Date(timeIntervalSince1970: 100),
                    lastProgressAt: Date(timeIntervalSince1970: 100))),
            event: nil)

        model.playbackController.coordinator_playStateChanged?(.waitingForNarration)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .waitingForRender(chapterDisplayNumber: 4))
        #expect(model.narrationPlaybackState.events.last?.message == "Waiting for rendered narration")

        model.playbackController.coordinator_playStateChanged?(.playing)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .playing(chapterDisplayNumber: 3))

        model.playbackController.coordinator_playStateChanged?(.paused)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .paused(chapterDisplayNumber: 3))

        model.playbackController.coordinator_playStateChanged?(.reachedNaturalEnd)
        #expect(model.narrationPlaybackState.snapshot.playback == .completed)
        #expect(model.narrationPlaybackState.events.last?.message == "Narration playback complete")
    }

    @Test func sleepTimerCancelsNarrationQueueWait() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionPlayback(
            to: .waitingForRender(chapterDisplayNumber: 3),
            event: nil)
        model.state.awaitingNarrationChapter = true
        let autoplayRequest = model.playerLoadingCoordinator.registerAutoplayRequest()
        model.sleepTimerManager.setTimer(.endOfChapter)

        model.sleepTimerManager.evaluateAtChapterEnd()

        #expect(!model.state.awaitingNarrationChapter)
        #expect(
            model.playerLoadingCoordinator.isAutoplayRequestCurrent(autoplayRequest) == false)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .paused(chapterDisplayNumber: nil))
        #expect(
            model.narrationPlaybackState.events.last?.message
                == "Narration wait cancelled by sleep timer")
    }

    @Test func sleepTimerCancelsPendingNarrationAutoplayAfterResumeBegins() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionPlayback(
            to: .resuming(chapterDisplayNumber: 3), event: nil)
        let autoplayRequest = model.playerLoadingCoordinator.registerAutoplayRequest()
        model.sleepTimerManager.setTimer(.endOfChapter)

        model.sleepTimerManager.evaluateAtChapterEnd()

        #expect(
            model.playerLoadingCoordinator.isAutoplayRequestCurrent(autoplayRequest) == false)
        #expect(
            model.narrationPlaybackState.snapshot.playback
                == .paused(chapterDisplayNumber: nil))
        #expect(
            model.narrationPlaybackState.events.last?.message
                == "Narration wait cancelled by sleep timer")
    }

    @Test func explicitStopMarksActiveNarrationSessionStopped() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.state.tracks = [
            Track(
                url: URL(fileURLWithPath: "/tmp/book-ch2-s0-af_heart-v22.m4a"),
                title: "Private Chapter Title")
        ]
        model.state.currentIndex = 0

        model.stop()

        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
        let event = model.narrationPlaybackState.events.last
        #expect(event?.category == .playback)
        #expect(event?.severity == .notice)
        #expect(event?.message == "Narration playback stopped")
        #expect(event?.descriptor.developerMessage == "playback stopped chapter=3")
        #expect(event?.descriptor.privateDetail == nil)
    }

    @Test func explicitStopCancelsNarrationQueueWait() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        model.narrationPlaybackState.transitionPlayback(
            to: .waitingForRender(chapterDisplayNumber: 3), event: nil)
        model.state.awaitingNarrationChapter = true
        let autoplayRequest = model.playerLoadingCoordinator.registerAutoplayRequest()

        model.stop()

        #expect(model.state.awaitingNarrationChapter == false)
        #expect(
            model.playerLoadingCoordinator.isAutoplayRequestCurrent(autoplayRequest) == false)
        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
    }

    @Test func pauseInvalidatesAutoplayRegisteredBeforeDeferredLoadCompletes() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        let autoplayRequest = model.playerLoadingCoordinator.registerAutoplayRequest()

        model.pause()

        #expect(
            model.playerLoadingCoordinator.isAutoplayRequestCurrent(autoplayRequest) == false)
    }

    @Test func directControllerPauseInvalidatesDeferredAutoplay() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        let autoplayRequest = model.playerLoadingCoordinator.registerAutoplayRequest()

        model.playbackController.pause()

        #expect(
            model.playerLoadingCoordinator.isAutoplayRequestCurrent(autoplayRequest) == false)
    }

    @Test func stopBeforeFirstSegmentPreventsFutureAutoplayRegistration() {
        let model = PlayerModel()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.stop()
        let futureRequest = model.playerLoadingCoordinator.registerAutoplayRequest()

        #expect(model.playerLoadingCoordinator.isAutoplayRequestCurrent(futureRequest) == false)
    }

    @Test func pauseBeforeFirstSegmentPreservesPausedStateDuringFuturePreparation() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 1)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        model.folderURL = audioURL.deletingLastPathComponent()
        model.tracks = [Track(url: audioURL, title: "Private title")]
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.pause()
        let pausedPlayback = model.narrationPlaybackState.snapshot.playback
        model.playerLoadingCoordinator.prepareToPlay(index: 0, autoplay: true)

        #expect(pausedPlayback == .paused(chapterDisplayNumber: 1))
        #expect(model.narrationPlaybackState.snapshot.playback == pausedPlayback)
        #expect(model.isPlaying == false)
    }

    @Test func stopBeforeFirstSegmentPreservesStoppedStateDuringFuturePreparation() async throws {
        let audioURL = try await SilentAudioFixture.makeSilentM4A(seconds: 1)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let model = PlayerModel()
        model.folderURL = audioURL.deletingLastPathComponent()
        model.tracks = [Track(url: audioURL, title: "Private title")]
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))

        model.stop()
        model.playerLoadingCoordinator.prepareToPlay(index: 0, autoplay: true)

        #expect(model.narrationPlaybackState.snapshot.playback == .stopped)
        #expect(model.isPlaying == false)
    }

    @Test func explicitBookLoadAutoplayChoiceReplacesPriorIntent() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = PlayerModel()

        model.stop()
        model.loadFolder(folder, autoplay: true)
        let allowedRequest = model.playerLoadingCoordinator.registerAutoplayRequest()
        #expect(model.playerLoadingCoordinator.isAutoplayRequestCurrent(allowedRequest))

        model.loadFolder(folder, autoplay: false)
        let suppressedRequest = model.playerLoadingCoordinator.registerAutoplayRequest()
        #expect(model.playerLoadingCoordinator.isAutoplayRequestCurrent(suppressedRequest) == false)
    }

    @Test func preparationProgressRelayIsOrderedAndAwaited() async throws {
        let probe = PreparationProgressRelayProbe()
        let relayTask = Task {
            try await NarrationPreparationProgressRelay.run(
                prepare: { progress in
                    progress(.checkingModel(expectedBytes: 1))
                    progress(.loadingModel)
                    progress(.ready)
                },
                receive: { progress in
                    await probe.receive(progress)
                })
            await probe.markRelayReturned()
        }

        await probe.waitUntilFirstReceiveStarts()
        await Task.yield()
        #expect(!(await probe.relayReturned))

        await probe.releaseFirstReceive()
        try await relayTask.value

        #expect(
            await probe.received
                == [
                    .checkingModel(expectedBytes: 1),
                    .loadingModel,
                    .ready,
                ])
        #expect(await probe.relayReturned)
    }

    @Test func preparationProgressRelayPropagatesCancellation() async {
        let relayTask = Task {
            try await NarrationPreparationProgressRelay.run(
                prepare: { progress in
                    progress(.checkingModel(expectedBytes: 1))
                    try await Task.sleep(for: .seconds(60))
                },
                receive: { _ in })
        }

        await Task.yield()
        relayTask.cancel()

        await #expect(throws: CancellationError.self) {
            try await relayTask.value
        }
    }

    @Test func preparationProgressRelayThrowsWhenCancelledWhileDraining() async {
        let probe = PreparationProgressCancellationProbe()
        let relayTask = Task {
            try await NarrationPreparationProgressRelay.run(
                prepare: { progress in
                    progress(.checkingModel(expectedBytes: 1))
                },
                receive: { _ in
                    await probe.receive()
                })
        }

        await probe.waitUntilReceiveStarts()
        relayTask.cancel()

        await #expect(throws: CancellationError.self) {
            try await relayTask.value
        }
    }

    @Test func narrationSessionStartsBeforeImportAwait() throws {
        let source = try Self.source(named: "PlayerModel+Narration.swift")
        let begin = try #require(source.range(of: "narrationPlaybackState.beginSession("))
        let importAwait = try #require(
            source.range(of: "await self.playerLoadingCoordinator.documentImportTask?.value"))
        #expect(begin.lowerBound < importAwait.lowerBound)
    }

    @Test func sameBookRestartRejectsStaleBlockProgress() {
        let model = PlayerModel()
        let bookURL = URL(fileURLWithPath: "/same-book", isDirectory: true)
        model.folderURL = bookURL
        model.state.currentSubtitle = "Current chapter"
        let staleOperation = model.replaceNarrationOperation()
        let startedAt = Date(timeIntervalSince1970: 100)
        model.narrationPlaybackState.transitionRender(
            to: .rendering(
                NarrationRenderUnitStatus(
                    chapterDisplayNumber: 3,
                    segmentIndex: 0,
                    voiceID: VoiceID("af_heart"),
                    completedBlocks: 0,
                    totalBlocks: 2,
                    startedAt: startedAt,
                    lastProgressAt: startedAt)),
            event: nil)

        model.handleNarrationBlockProgress(
            NarrationRenderProgress(
                chapterDisplayNumber: 3,
                segmentIndex: 0,
                voiceID: VoiceID("af_heart"),
                completedBlocks: 1,
                totalBlocks: 2,
                timestamp: Date(timeIntervalSince1970: 101)),
            operation: staleOperation,
            audiobookID: bookURL.absoluteString)
        #expect(model.state.currentSubtitle == "Current chapter")

        _ = model.replaceNarrationOperation()
        model.state.currentSubtitle = "Current operation"
        let renderBeforeStaleCallback = model.narrationPlaybackState.snapshot.render
        let eventCountBeforeStaleCallback = model.narrationPlaybackState.events.count
        model.handleNarrationBlockProgress(
            NarrationRenderProgress(
                chapterDisplayNumber: 8,
                segmentIndex: 4,
                voiceID: VoiceID("bm_daniel"),
                completedBlocks: 3,
                totalBlocks: 4,
                timestamp: Date(timeIntervalSince1970: 102)),
            operation: staleOperation,
            audiobookID: bookURL.absoluteString)

        #expect(model.state.currentSubtitle == "Current operation")
        #expect(model.narrationPlaybackState.snapshot.render == renderBeforeStaleCallback)
        #expect(model.narrationPlaybackState.events.count == eventCountBeforeStaleCallback)
    }

    @Test func nowPlayingSubtitleProviderPrefersOperationalNarrationStatus() {
        let model = PlayerModel()
        model.state.currentSubtitle = "Current chapter"
        let now = Date()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"), at: now)
        model.narrationPlaybackState.transitionRender(
            to: .rendering(
                NarrationRenderUnitStatus(
                    chapterDisplayNumber: 4,
                    segmentIndex: 0,
                    voiceID: VoiceID("af_heart"),
                    completedBlocks: 1,
                    totalBlocks: 2,
                    startedAt: now,
                    lastProgressAt: now)),
            event: nil,
            at: now)

        #expect(
            model.progressPresenter.currentSubtitleProvider?()
                == "Rendering chapter 4 with Ava. Rendering chapter 4, segment 1 · block 1 of 2 · Ava · 50%")
        #expect(model.state.currentSubtitle == "Current chapter")
    }

    @Test func nowPlayingSubtitleProviderIncludesModelLoadElapsedTime() throws {
        let model = PlayerModel()
        model.state.currentSubtitle = "Current chapter"
        let now = Date()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"), at: now)
        model.narrationPlaybackState.transitionRender(
            to: .loadingModel(startedAt: now),
            event: nil,
            at: now)

        let subtitle = try #require(model.progressPresenter.currentSubtitleProvider?())
        #expect(subtitle.hasPrefix("Loading narration model. "))
        #expect(subtitle.hasSuffix("s elapsed"))
        #expect(model.state.currentSubtitle == "Current chapter")
    }

    @Test func nowPlayingSubtitleProviderFallsBackToCurrentChapterWithoutSession() {
        let model = PlayerModel()
        model.state.currentSubtitle = "Current chapter"

        #expect(model.progressPresenter.currentSubtitleProvider?() == "Current chapter")
    }

    @Test func nowPlayingSubtitleProviderCallsFormatterBeforeChapterFallback() throws {
        let source = try Self.source(named: "PlayerModel.swift")
        let provider = try #require(
            source.range(of: "progressPresenter.currentSubtitleProvider ="))
        let presentation = try #require(
            source.range(
                of: "NarrationStatusFormatter.presentation(",
                range: provider.upperBound..<source.endIndex))
        let fallback = try #require(
            source.range(
                of: "?.lockScreenSubtitle ?? self.currentSubtitle",
                range: presentation.upperBound..<source.endIndex))

        #expect(provider.lowerBound < presentation.lowerBound)
        #expect(presentation.lowerBound < fallback.lowerBound)
    }

    @Test func blockProgressPreservesRenderStartAndRecordsCompletion() {
        let model = PlayerModel()
        let bookURL = URL(fileURLWithPath: "/same-book", isDirectory: true)
        model.folderURL = bookURL
        let operation = model.replaceNarrationOperation()
        let startedAt = Date(timeIntervalSince1970: 100)
        model.narrationPlaybackState.transitionRender(
            to: .rendering(
                NarrationRenderUnitStatus(
                    chapterDisplayNumber: 3,
                    segmentIndex: 0,
                    voiceID: VoiceID("af_heart"),
                    completedBlocks: 0,
                    totalBlocks: 2,
                    startedAt: startedAt,
                    lastProgressAt: startedAt)),
            event: nil)
        let progressAt = Date(timeIntervalSince1970: 101)

        model.handleNarrationBlockProgress(
            NarrationRenderProgress(
                chapterDisplayNumber: 3,
                segmentIndex: 0,
                voiceID: VoiceID("af_heart"),
                completedBlocks: 1,
                totalBlocks: 2,
                timestamp: progressAt),
            operation: operation,
            audiobookID: bookURL.absoluteString)

        #expect(
            model.narrationPlaybackState.snapshot.render
                == .rendering(
                    NarrationRenderUnitStatus(
                        chapterDisplayNumber: 3,
                        segmentIndex: 0,
                        voiceID: VoiceID("af_heart"),
                        completedBlocks: 1,
                        totalBlocks: 2,
                        startedAt: startedAt,
                        lastProgressAt: progressAt)))
        #expect(model.narrationPlaybackState.events.last?.category == .render)
        #expect(model.narrationPlaybackState.events.last?.message == "Chapter 3 · block 1 of 2")
    }

    @Test func narrationPreparationIsGuardedBeforeMutationAndTTS() throws {
        let source = try Self.source(named: "PlayerModel+Narration.swift")
        let importAwait = try #require(
            source.range(of: "await self.playerLoadingCoordinator.documentImportTask?.value"))
        let firstGuard = try #require(
            source.range(
                of: "try NarrationRenderPolicy.checkTaskIsActive(",
                range: importAwait.upperBound..<source.endIndex))
        let preparation = try #require(
            source.range(of: "let preparation = try await NarrationPlaybackPlanPreparation.prepare("))
        let postPreparationGuard = try #require(
            source.range(
                of: "try NarrationRenderPolicy.checkTaskIsActive(",
                range: preparation.upperBound..<source.endIndex))
        let stateMutation = try #require(source.range(of: "self.recordNarrationPlanPreparation("))
        let ttsPreparation = try #require(source.range(of: "self.narrationTTS.prepare("))

        #expect(importAwait.lowerBound < firstGuard.lowerBound)
        #expect(firstGuard.lowerBound < preparation.lowerBound)
        #expect(preparation.lowerBound < postPreparationGuard.lowerBound)
        #expect(postPreparationGuard.lowerBound < stateMutation.lowerBound)
        #expect(postPreparationGuard.lowerBound < ttsPreparation.lowerBound)
    }

    private static func source(named fileName: String) throws -> String {
        var directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()

        while directory.path != "/" {
            let candidate =
                directory
                .deletingLastPathComponent()
                .appendingPathComponent("EchoCore/ViewModels")
                .appendingPathComponent(fileName)

            if FileManager.default.fileExists(atPath: candidate.path),
                let content = try? String(contentsOf: candidate, encoding: .utf8)
            {
                return content
            }

            directory.deleteLastPathComponent()
        }

        throw CocoaError(.fileNoSuchFile)
    }

    private func preparationContext() -> (PlayerModel, NarrationOperationToken, String) {
        let model = PlayerModel()
        let bookURL = URL(fileURLWithPath: "/same-book", isDirectory: true)
        model.folderURL = bookURL
        let operation = model.replaceNarrationOperation()
        model.narrationPlaybackState.beginSession(defaultVoiceID: VoiceID("af_heart"))
        return (model, operation, bookURL.absoluteString)
    }

    private func makeNarrationModel(
        tts: any TTSEngine,
        text: String?
    ) throws -> (model: PlayerModel, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audiobookID = root.absoluteString
        let database = try DatabaseService(inMemory: ())
        try database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, ?, 0)",
                arguments: [audiobookID, "Private Test Book"])
        }
        if let text {
            try EPubBlockDAO(db: database.writer).insertAll([
                EPubBlockRecord(
                    id: "block-1",
                    audiobookID: audiobookID,
                    spineHref: "chapter.xhtml",
                    spineIndex: 0,
                    blockIndex: 0,
                    sequenceIndex: 0,
                    blockKind: EPubBlockRecord.Kind.paragraph.rawValue,
                    text: text,
                    htmlContent: nil,
                    cardColor: nil,
                    chapterThemeColor: nil,
                    imagePath: nil,
                    chapterIndex: 0,
                    isHidden: false,
                    hiddenReason: nil,
                    isFrontMatter: false,
                    wordCount: nil,
                    markers: nil,
                    textFormats: nil,
                    createdAt: nil,
                    modifiedAt: nil)
            ])
        }

        let model = PlayerModel()
        model.databaseService = database
        model.folderURL = root
        model.narrationTTS = tts
        model.narrationAudioWriter = MockAudioWriter()
        model.narrationCacheDirectoryProvider = { root }
        return (model, root)
    }
}

private struct PrivateNarrationFailure: LocalizedError {
    var errorDescription: String? {
        "Rendering failed for /private/books/Hidden Title.epub"
    }
}

private struct AlwaysFailingNarrationEngine: TTSEngine {
    func prepare() async throws {}

    func synthesize(_ text: String, voice: VoiceID) async throws -> TTSChunk {
        throw PrivateNarrationFailure()
    }
}

private struct BlockingNarrationPrepareEngine: TTSEngine {
    let probe: NarrationPrepareStartProbe

    func prepare() async throws {
        await probe.recordStart()
        try await Task.sleep(for: .seconds(60))
    }

    func synthesize(_ text: String, voice: VoiceID) async throws -> TTSChunk {
        TTSChunk(samples: [0.1], sampleRate: 24_000, duration: 1)
    }
}

private actor NarrationPrepareStartProbe {
    private var startCount = 0
    private var waiters: [(expected: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func recordStart() {
        startCount += 1
        let ready = waiters.filter { startCount >= $0.expected }
        waiters.removeAll { startCount >= $0.expected }
        ready.forEach { $0.continuation.resume() }
    }

    func waitForStartCount(_ expected: Int) async {
        guard startCount < expected else { return }
        await withCheckedContinuation { continuation in
            waiters.append((expected, continuation))
        }
    }
}

@MainActor
private final class NarrationEventMutationProbe {
    private let state: NarrationState
    private(set) var developerMessagesBeforeMutation: [String] = []

    init(state: NarrationState) {
        self.state = state
        observeNextMutation()
    }

    private func observeNextMutation() {
        withObservationTracking {
            _ = state.events
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let developerMessage = self.state.events.last?.descriptor.developerMessage {
                    self.developerMessagesBeforeMutation.append(developerMessage)
                }
                self.observeNextMutation()
            }
        }
    }
}

private actor PreparationProgressRelayProbe {
    private(set) var received: [NarrationPrepareProgress] = []
    private(set) var relayReturned = false
    private var firstReceiveStarted = false
    private var firstReceiveWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstReceiveContinuation: CheckedContinuation<Void, Never>?

    func receive(_ progress: NarrationPrepareProgress) async {
        if case .checkingModel = progress {
            firstReceiveStarted = true
            firstReceiveWaiters.forEach { $0.resume() }
            firstReceiveWaiters.removeAll()
            await withCheckedContinuation { continuation in
                firstReceiveContinuation = continuation
            }
        }
        received.append(progress)
    }

    func waitUntilFirstReceiveStarts() async {
        guard !firstReceiveStarted else { return }
        await withCheckedContinuation { continuation in
            firstReceiveWaiters.append(continuation)
        }
    }

    func releaseFirstReceive() {
        firstReceiveContinuation?.resume()
        firstReceiveContinuation = nil
    }

    func markRelayReturned() {
        relayReturned = true
    }
}

private actor PreparationProgressCancellationProbe {
    private var receiveStarted = false
    private var receiveWaiters: [CheckedContinuation<Void, Never>] = []

    func receive() async {
        receiveStarted = true
        receiveWaiters.forEach { $0.resume() }
        receiveWaiters.removeAll()
        try? await Task.sleep(for: .seconds(60))
    }

    func waitUntilReceiveStarts() async {
        guard !receiveStarted else { return }
        await withCheckedContinuation { continuation in
            receiveWaiters.append(continuation)
        }
    }
}
