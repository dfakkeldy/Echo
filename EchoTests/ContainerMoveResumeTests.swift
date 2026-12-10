// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GRDB
import Testing

@testable import Echo

/// C-4b (QA matrix row P4): iOS moves the app's data container to a new UUID
/// path on updates and reinstalls. Saved track ids, the playlist manifest and
/// the UserDefaults resume keys all embed the old absolute path. These tests
/// build a book under a scratch "new container", save state under a dead
/// "old container" path, and check that the saved track and offset survive.
@MainActor
// Serialized: two tests build a PlayerModel, which touches process-wide
// UserDefaults and audio-session state across suspension points.
@Suite(.serialized) struct ContainerMoveResumeTests {
    private static let oldDocuments =
        "file:///private/var/mobile/Containers/Data/Application/OLD-UUID/Documents/"

    /// A scratch container whose `Documents` folder stands in for the current
    /// container root. The folder names mirror the real layout so the
    /// container-relative match and the repair anchors work as on a device.
    private struct ScratchContainer {
        let root: URL
        let documents: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(
                path: "ContainerMoveResumeTests-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            documents = root.appending(
                path: "Containers/Data/Application/NEW-UUID/Documents",
                directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: documents, withIntermediateDirectories: true)
        }

        var anchors: [ContainerPathRepair.Anchor] {
            [ContainerPathRepair.Anchor(marker: "/Documents/", root: documents)]
        }

        func makeFolder(_ relativePath: String) throws -> URL {
            let folder = documents.appending(path: relativePath, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static func makeTrack(seconds: Double, at destination: URL) async throws -> URL {
        let audio = try await SilentAudioFixture.makeSilentM4A(seconds: seconds)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: audio, to: destination)
        return destination
    }

    private static func writeManifest(
        files: [String], lastTrackID: String, lastPosition: Double, updatedAt: Double,
        bookmarkTrackID: String? = nil, to folder: URL
    ) throws {
        let manifest = EchoPlaylistManifest(
            version: 1,
            title: folder.lastPathComponent,
            author: nil,
            tracks: files.map {
                EchoPlaylistManifest.ManifestTrack(
                    file: $0, title: $0, duration: 30, enabled: true)
            },
            playbackState: EchoPlaylistManifest.ManifestPlaybackState(
                lastTrackId: lastTrackID,
                lastPosition: lastPosition,
                speed: 1.0,
                loopMode: "off",
                updatedAt: updatedAt),
            bookmarks: bookmarkTrackID.map {
                [
                    EchoPlaylistManifest.ManifestBookmark(
                        id: UUID().uuidString, title: "Mark", timestamp: 5, trackId: $0,
                        note: nil)
                ]
            })
        try PlaylistManifestService.write(manifest, to: folder).get()
    }

    private static func makeSuite() -> (name: String, defaults: UserDefaults) {
        let name = "ContainerMoveResumeTests.\(UUID().uuidString)"
        return (name, UserDefaults(suiteName: name)!)
    }

    private static func persistence(_ defaults: UserDefaults) -> Persistence {
        Persistence(
            defaults: defaults,
            saveSecurityScopedBookmarkData: { _ in true },
            loadSecurityScopedBookmarkData: { nil })
    }

    private static func removeStandardKeys(for book: URL) {
        let key = book.absoluteString
        for prefix in Persistence.containerScopedKeyPrefixes {
            UserDefaults.standard.removeObject(forKey: prefix + key)
        }
    }

    // MARK: - Acceptance: an old-UUID manifest restores the saved offset

    @Test func oldUUIDManifestRestoresSavedTrackAndOffset() async throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("My Book")
        _ = try await Self.makeTrack(
            seconds: 30, at: folder.appending(path: "01 Intro.m4a"))
        _ = try await Self.makeTrack(
            seconds: 30, at: folder.appending(path: "02 Part.m4a"))
        defer { Self.removeStandardKeys(for: folder) }

        // Saved under the dead container: second track, 12 s in (book time 42).
        let oldSecondID = Self.oldDocuments + "My%20Book/02%20Part.m4a"
        let updatedAt: Double = 1_700_000_000_000
        try Self.writeManifest(
            files: ["01 Intro.m4a", "02 Part.m4a"], lastTrackID: oldSecondID,
            lastPosition: 42, updatedAt: updatedAt, to: folder)

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        model.loadFolder(folder, autoplay: false, persistBookmark: false)

        // The real restore path picks the saved track, not index 0.
        #expect(model.state.tracks.map(\.url.lastPathComponent) == ["01 Intro.m4a", "02 Part.m4a"])
        #expect(model.state.currentIndex == 1)
        #expect(model.state.tracks[model.state.currentIndex].url.lastPathComponent == "02 Part.m4a")

        // Duration load restores the saved offset inside that track.
        model.state.bookTimeIndex = PlaybackBookTimeIndex(
            orderedTracks: model.state.tracks.map { ($0, 30) })
        model.suspendResumeCheckpointsForRestore()
        model.chapterLoadingCoordinator.onDurationLoaded?(30)
        model.resumeCheckpointWriter.flush()

        #expect(abs(model.audioEngine.currentTime - 12) < 0.5)
        let manifest = try #require(PlaylistManifestService.read(from: folder))
        #expect(manifest.playbackState.lastPosition == 42)
        #expect(manifest.playbackState.updatedAt == updatedAt)
    }

    /// The duration-load check compares the saved id with the current track
    /// itself, so it must match across the move too. Here the tracks share a
    /// file name in two subfolders and the manifest still holds the old id.
    @Test func oldUUIDManifestRestoresOffsetForSubfolderTrack() async throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("My Book")
        let discOne = try await Self.makeTrack(
            seconds: 30, at: folder.appending(path: "Disc 1/01.m4a"))
        let discTwo = try await Self.makeTrack(
            seconds: 30, at: folder.appending(path: "Disc 2/01.m4a"))
        defer { Self.removeStandardKeys(for: folder) }

        let oldDiscTwoID = Self.oldDocuments + "My%20Book/Disc%202/01.m4a"
        try Self.writeManifest(
            files: ["Disc 1/01.m4a", "Disc 2/01.m4a"], lastTrackID: oldDiscTwoID,
            lastPosition: 42, updatedAt: 1_700_000_000_000, to: folder)

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        let tracks = [Track(url: discOne, title: "Disc 1"), Track(url: discTwo, title: "Disc 2")]
        model.state.folderURL = folder
        model.state.bookIdentityURL = folder
        model.state.tracks = tracks
        model.state.currentIndex = 1
        model.state.bookTimeIndex = PlaybackBookTimeIndex(orderedTracks: tracks.map { ($0, 30) })
        model.audioEngine.configureAudioSession()
        try model.playbackController.replaceCurrentItem(with: discTwo, startTime: 0).get()

        model.suspendResumeCheckpointsForRestore()
        model.chapterLoadingCoordinator.onDurationLoaded?(30)
        model.resumeCheckpointWriter.flush()

        #expect(abs(model.audioEngine.currentTime - 12) < 0.5)
        // Nothing rewrote the manifest first: the old id itself matched.
        let manifest = try #require(PlaylistManifestService.read(from: folder))
        #expect(manifest.playbackState.lastTrackId == oldDiscTwoID)
    }

    // MARK: - Rebase alongside ContainerPathRepair

    @Test func containerRepairRebasesResumeKeysAndManifestAlongsideSQLRows() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("My Book")
        try Data("x".utf8).write(to: folder.appending(path: "01.m4a"))
        try Data("x".utf8).write(to: folder.appending(path: "02.m4a"))
        let old = Self.oldDocuments + "My%20Book/"
        let new = folder.absoluteString
        #expect(new.hasSuffix("/Documents/My%20Book/"))

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: old, trackId: old + "02.m4a", time: 42)
        persistence.saveLastTrack(for: old, trackId: old + "02.m4a")
        persistence.saveSpeed(for: old, speed: 1.5)
        persistence.saveOrder(for: old, ids: [old + "02.m4a", old + "01.m4a"])
        persistence.saveEnabledState(
            for: old, states: [old + "01.m4a": false, old + "02.m4a": true])
        persistence.markBookmarksMigratedToSQL(for: old)
        persistence.saveLastLibraryBook(id: old)

        let updatedAt: Double = 1_700_000_000_000
        try Self.writeManifest(
            files: ["01.m4a", "02.m4a"], lastTrackID: old + "02.m4a", lastPosition: 42,
            updatedAt: updatedAt, bookmarkTrackID: old + "01.m4a", to: folder)

        let writer = try DatabaseQueue()
        try DatabaseService.makeMigrator().migrate(writer)
        try writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO audiobook (id, title, duration, added_at)
                    VALUES (?, 'My Book', 60, '2026-01-01T00:00:00Z')
                    """,
                arguments: [old])
            for file in ["01.m4a", "02.m4a"] {
                try db.execute(
                    sql: """
                        INSERT INTO track (id, audiobook_id, title, duration, file_path)
                        VALUES (?, ?, ?, 30, ?)
                        """,
                    arguments: [old + file, old, file, old + file])
            }
        }

        var rekeys: [ContainerPathRepair.Rekey] = []
        let repaired = try ContainerPathRepair.repairStrandedBooks(
            writer: writer, anchors: container.anchors
        ) { rekeys.append($0) }
        #expect(repaired == 1)
        #expect(rekeys == [ContainerPathRepair.Rekey(oldID: old, newID: new)])

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: rekeys, defaults: suite.defaults, anchors: container.anchors)
        #expect(outcome.movedKeys == 6)
        #expect(outcome.skippedKeys == 0)
        #expect(outcome.rebasedLastLibraryBook)
        #expect(outcome.rewrittenManifests == 1)

        // SQL rows and resume keys now agree on the current path.
        try writer.read { db in
            let bookIDs = try String.fetchAll(db, sql: "SELECT id FROM audiobook")
            #expect(bookIDs == [new])
            let trackIDs = try String.fetchAll(db, sql: "SELECT id FROM track ORDER BY id")
            #expect(trackIDs == [new + "01.m4a", new + "02.m4a"])
        }
        let progress = try #require(persistence.getBookProgress(for: new))
        #expect(progress.trackId == new + "02.m4a")
        #expect(progress.time == 42)
        #expect(persistence.getLastTrack(for: new) == new + "02.m4a")
        #expect(persistence.getSpeed(for: new) == 1.5)
        #expect(persistence.loadOrder(for: new) == [new + "02.m4a", new + "01.m4a"])
        #expect(
            persistence.loadEnabledState(for: new) == [new + "01.m4a": false, new + "02.m4a": true])
        #expect(persistence.bookmarksMigratedToSQL(for: new))
        #expect(persistence.lastLibraryBookID() == new)
        #expect(suite.defaults.object(forKey: Persistence.progressKey(for: old)) == nil)
        #expect(suite.defaults.object(forKey: Persistence.lastTrackKeyPrefix + old) == nil)

        // The manifest's ids move; its position and timestamp do not.
        let manifest = try #require(PlaylistManifestService.read(from: folder))
        #expect(manifest.playbackState.lastTrackId == new + "02.m4a")
        #expect(manifest.playbackState.lastPosition == 42)
        #expect(manifest.playbackState.updatedAt == updatedAt)
        #expect(manifest.bookmarks?.first?.trackId == new + "01.m4a")

        // A second launch finds nothing left to move.
        let second = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(second == ContainerMoveResumeRebase.Outcome())
        #expect(persistence.getBookProgress(for: new)?.time == 42)
    }

    /// A directly opened M4B has no manifest, so its progress lives only in
    /// UserDefaults. When the SQL repair already ran (an older build, or a
    /// crash before this step), the stale keys alone must be enough.
    @Test func strandedKeysRebaseWithoutSQLRekey() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Solo")
        let bookFile = folder.appending(path: "book.m4b")
        try Data("x".utf8).write(to: bookFile)
        let old = Self.oldDocuments + "Solo/book.m4b"
        let new = bookFile.absoluteString

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: old, trackId: old, time: 42)
        let paused = Date(timeIntervalSince1970: 1_700_000_000)
        persistence.savePauseTimestamp(paused, for: old)
        #expect(persistence.getBookProgress(for: new) == nil)

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(outcome.movedKeys == 2)

        let progress = try #require(persistence.getBookProgress(for: new))
        #expect(progress.trackId == new)
        #expect(progress.time == 42)
        #expect(persistence.getPauseTimestamp(for: new) == paused)
        // The restored id matches the loaded track exactly.
        #expect(
            TrackIdentityMatcher.index(
                of: progress.trackId, in: [new], folderURL: folder) == 0)
    }

    @Test func rebaseKeepsCurrentValuesAndIgnoresUnrelatedPaths() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Kept")
        let old = Self.oldDocuments + "Kept/"
        let new = folder.absoluteString
        // Gone from both containers: nothing to rebase onto.
        let missing = Self.oldDocuments + "Deleted/"
        // Not container-managed (an external volume): never rebased.
        let foreign = "file:///Volumes/Archive/Documents/Kept/"

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: old, trackId: old + "01.m4a", time: 42)
        persistence.saveBookProgress(for: new, trackId: new + "01.m4a", time: 5)
        persistence.saveBookProgress(for: missing, trackId: missing + "01.m4a", time: 7)
        persistence.saveBookProgress(for: foreign, trackId: foreign + "01.m4a", time: 9)

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(outcome.movedKeys == 0)
        #expect(outcome.skippedKeys == 1)

        // The current generation's value wins and the stranded one is kept.
        #expect(persistence.getBookProgress(for: new)?.time == 5)
        #expect(persistence.getBookProgress(for: old)?.time == 42)
        #expect(persistence.getBookProgress(for: missing)?.time == 7)
        #expect(persistence.getBookProgress(for: foreign)?.time == 9)
    }

    @Test func newestStaleGenerationWinsWhenTwoMapToOneBook() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Twice")
        let new = folder.absoluteString
        // A book that lived through two moves before this step existed. The
        // older generation's UUID sorts first, so key order cannot pick it.
        let base = "file:///private/var/mobile/Containers/Data/Application/"
        let older = base + "AAAA-OLDER/Documents/Twice/"
        let newer = base + "ZZZZ-NEWER/Documents/Twice/"

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: older, trackId: older + "01.m4a", time: 300)
        persistence.savePauseTimestamp(Date(timeIntervalSince1970: 1_700_000_000), for: older)
        persistence.saveBookProgress(for: newer, trackId: newer + "02.m4a", time: 2_700)
        let newerPause = Date(timeIntervalSince1970: 1_750_000_000)
        persistence.savePauseTimestamp(newerPause, for: newer)

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(outcome.movedKeys == 2)
        #expect(outcome.skippedKeys == 2)

        let progress = try #require(persistence.getBookProgress(for: new))
        #expect(progress.time == 2_700)
        #expect(progress.trackId == new + "02.m4a")
        #expect(persistence.getPauseTimestamp(for: new) == newerPause)
        // The older generation is kept, and a second run changes nothing.
        #expect(persistence.getBookProgress(for: older)?.time == 300)
        let again = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(again.movedKeys == 0)
        #expect(persistence.getBookProgress(for: new)?.time == 2_700)
    }

    @Test func attestedGenerationWinsOverAnOlderPausedOne() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Live")
        let new = folder.absoluteString
        let base = "file:///private/var/mobile/Containers/Data/Application/"
        // Paused long ago, then stranded by a move made before this step.
        let older = base + "AAAA-OLDER/Documents/Live/"
        // The generation the SQL repair moves now. It was playing at the
        // move, and Play clears the pause timestamp, so it has none.
        let live = base + "ZZZZ-LIVE/Documents/Live/"

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: older, trackId: older + "01.m4a", time: 300)
        persistence.savePauseTimestamp(Date(timeIntervalSince1970: 1_700_000_000), for: older)
        persistence.saveBookProgress(for: live, trackId: live + "02.m4a", time: 2_700)

        ContainerMoveResumeRebase.run(
            rekeys: [ContainerPathRepair.Rekey(oldID: live, newID: new)],
            defaults: suite.defaults, anchors: container.anchors)

        let progress = try #require(persistence.getBookProgress(for: new))
        #expect(progress.time == 2_700)
        #expect(progress.trackId == new + "02.m4a")
        #expect(persistence.getBookProgress(for: older)?.time == 300)
        // Only the winning generation's keys move: the older generation's
        // pause time does not land beside the live generation's progress,
        // on this launch or the next one.
        #expect(persistence.getPauseTimestamp(for: new) == nil)
        let again = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)
        #expect(again.movedKeys == 0)
        #expect(persistence.getPauseTimestamp(for: new) == nil)
        #expect(persistence.getBookProgress(for: new)?.time == 2_700)
    }

    @Test func committedRekeySurvivesADeferredLaunch() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Deferred")
        let new = folder.absoluteString
        let base = "file:///private/var/mobile/Containers/Data/Application/"
        let older = base + "AAAA-OLDER/Documents/Deferred/"
        let live = base + "ZZZZ-LIVE/Documents/Deferred/"

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        persistence.saveBookProgress(for: older, trackId: older + "01.m4a", time: 300)
        persistence.savePauseTimestamp(Date(timeIntervalSince1970: 1_700_000_000), for: older)
        persistence.saveBookProgress(for: live, trackId: live + "02.m4a", time: 2_700)

        // The SQL repair committed this re-key, then the launch was deferred
        // to the background before the rebase ran. The retry finds the SQL
        // rows already current, so it reports no re-keys of its own.
        ContainerMoveResumeRebase.recordCommittedRekey(
            ContainerPathRepair.Rekey(oldID: live, newID: new), defaults: suite.defaults)
        ContainerMoveResumeRebase.runAtLaunch(
            [], defaults: suite.defaults, anchors: container.anchors)

        // Without the record, the older paused generation would outrank the
        // live one (both unattested) and the book would resume at 300 s.
        #expect(persistence.getBookProgress(for: new)?.time == 2_700)
        #expect(persistence.getPauseTimestamp(for: new) == nil)
        #expect(
            suite.defaults.object(forKey: ContainerMoveResumeRebase.committedRekeysKey) == nil)
    }

    @Test func currentGenerationKeepsItsStateAndTakesNothingStale() throws {
        let container = try ScratchContainer()
        defer { container.remove() }
        let folder = try container.makeFolder("Current")
        let old = Self.oldDocuments + "Current/"
        let new = folder.absoluteString

        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        // An older build already ran in the new container and saved progress;
        // the stranded generation also has a pause time and a speed.
        persistence.saveBookProgress(for: old, trackId: old + "02.m4a", time: 42)
        persistence.savePauseTimestamp(Date(timeIntervalSince1970: 1_700_000_000), for: old)
        persistence.saveSpeed(for: old, speed: 1.5)
        persistence.saveBookProgress(for: new, trackId: new + "01.m4a", time: 5)

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [], defaults: suite.defaults, anchors: container.anchors)

        #expect(outcome.movedKeys == 0)
        #expect(outcome.skippedKeys == 3)
        #expect(persistence.getBookProgress(for: new)?.time == 5)
        #expect(persistence.getPauseTimestamp(for: new) == nil)
        #expect(suite.defaults.object(forKey: Persistence.speedKeyPrefix + new) == nil)
        #expect(persistence.getBookProgress(for: old)?.time == 42)
    }

    @Test func pathRebaserMatchesBothContainerPathForms() {
        let plain = "file:///var/mobile/Containers/Data/Application/"
        let private_ = "file:///private/var/mobile/Containers/Data/Application/"
        var pairs = PathRebaser()
        pairs.add(
            old: plain + "OLD/Documents/Book/", new: plain + "NEW/Documents/Book/",
            attestedOrder: 0)

        // Either spelling of the old container matches, and the result takes
        // the pair's spelling: the one the SQL repair wrote, which Library and
        // CarPlay open the book by.
        #expect(
            pairs.rebased(private_ + "OLD/Documents/Book/Disc%201/01.mp3")
                == plain + "NEW/Documents/Book/Disc%201/01.mp3")
        #expect(
            pairs.rebased(plain + "OLD/Documents/Book/Disc%201/01.mp3")
                == plain + "NEW/Documents/Book/Disc%201/01.mp3")
        #expect(pairs.attestedOrder(of: private_ + "OLD/Documents/Book/") == 0)
        #expect(pairs.rebased(plain + "OTHER/Documents/Book/01.mp3") == nil)
        // A sibling whose name only starts with the book's name is not inside it.
        #expect(pairs.rebased(plain + "OLD/Documents/Book%202/01.mp3") == nil)

        // The same old folder named in both spellings is one pair, and the
        // later SQL position wins whichever spelling is matched.
        pairs.add(
            old: private_ + "OLD/Documents/Book/", new: plain + "NEW/Documents/Book/",
            attestedOrder: 3)
        #expect(pairs.attestedOrder(of: plain + "OLD/Documents/Book/") == 3)

        // Two generations onto one folder visit that folder once.
        pairs.add(old: private_ + "OLDER/Documents/Book/", new: plain + "NEW/Documents/Book/")
        #expect(pairs.newIDs == [plain + "NEW/Documents/Book/"])
        #expect(pairs.attestedOrder(of: plain + "OLDER/Documents/Book/") == nil)
        #expect(PathRebaser.otherSpelling(of: plain + "X/") == private_ + "X/")
        #expect(PathRebaser.otherSpelling(of: private_ + "X/") == plain + "X/")
        #expect(PathRebaser.otherSpelling(of: "file:///Volumes/X/") == nil)
    }

    @Test func currentKeyInTheOtherSpellingIsKept() throws {
        let plain = "file:///var/mobile/Containers/Data/Application/"
        let private_ = "file:///private/var/mobile/Containers/Data/Application/"
        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        // The SQL repair writes /var; the current generation, opened through a
        // resolved bookmark, already saved progress under /private/var.
        let old = private_ + "OLD/Documents/Solo/book.m4b"
        let current = private_ + "NEW/Documents/Solo/book.m4b"
        persistence.saveBookProgress(for: old, trackId: old, time: 42)
        persistence.saveBookProgress(for: current, trackId: current, time: 7)

        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [
                ContainerPathRepair.Rekey(
                    oldID: plain + "OLD/Documents/Solo/book.m4b",
                    newID: plain + "NEW/Documents/Solo/book.m4b")
            ],
            defaults: suite.defaults, anchors: [])

        #expect(outcome.movedKeys == 0)
        #expect(outcome.skippedKeys == 1)
        #expect(persistence.getBookProgress(for: current)?.time == 7)
        #expect(persistence.getBookProgress(for: plain + "NEW/Documents/Solo/book.m4b") == nil)
        #expect(persistence.getBookProgress(for: old)?.time == 42)
    }

    @Test func sqlSpellingWinsWhenBothSpellingsHoldTheSameKey() throws {
        let plain = "file:///var/mobile/Containers/Data/Application/"
        let private_ = "file:///private/var/mobile/Containers/Data/Application/"
        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        // In one old container the book was opened through a resolved
        // bookmark (/private/var) and later from Library (/var).
        let book = "OLD/Documents/Solo/book.m4b"
        persistence.saveBookProgress(for: private_ + book, trackId: private_ + book, time: 42)
        persistence.saveBookProgress(for: plain + book, trackId: plain + book, time: 2_700)

        let newID = plain + "NEW/Documents/Solo/book.m4b"
        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [ContainerPathRepair.Rekey(oldID: plain + book, newID: newID)],
            defaults: suite.defaults, anchors: [])

        #expect(outcome.movedKeys == 1)
        #expect(outcome.skippedKeys == 1)
        #expect(persistence.getBookProgress(for: newID)?.time == 2_700)
        #expect(persistence.getBookProgress(for: private_ + book)?.time == 42)
    }

    @Test func bothSpellingsOfTheWinningGenerationMove() throws {
        let plain = "file:///var/mobile/Containers/Data/Application/"
        let private_ = "file:///private/var/mobile/Containers/Data/Application/"
        let suite = Self.makeSuite()
        defer { UserDefaults().removePersistentDomain(forName: suite.name) }
        let persistence = Self.persistence(suite.defaults)
        // One old generation wrote its progress through a resolved bookmark
        // (/private/var) and its last track through the container APIs (/var).
        let book = "OLD/Documents/Solo/book.m4b"
        persistence.saveBookProgress(for: private_ + book, trackId: private_ + book, time: 42)
        persistence.saveLastTrack(for: plain + book, trackId: plain + book)

        let newID = plain + "NEW/Documents/Solo/book.m4b"
        let outcome = ContainerMoveResumeRebase.run(
            rekeys: [ContainerPathRepair.Rekey(oldID: plain + book, newID: newID)],
            defaults: suite.defaults, anchors: [])

        #expect(outcome.movedKeys == 2)
        #expect(outcome.skippedKeys == 0)
        #expect(persistence.getBookProgress(for: newID)?.time == 42)
        #expect(persistence.getBookProgress(for: newID)?.trackId == newID)
        #expect(persistence.getLastTrack(for: newID) == newID)
    }
}
