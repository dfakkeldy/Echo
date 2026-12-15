// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GRDB
import Testing

@testable import Echo

@MainActor
@Suite(.serialized)
struct PlayerLoadingManifestMigrationTests {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSilentM4A(seconds: Double, at destination: URL) async throws {
        let tmp = try await SilentAudioFixture.makeSilentM4A(seconds: seconds)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tmp, to: destination)
    }

    private func cleanupStandardDefaults(for bookURL: URL) {
        let key = bookURL.absoluteString
        for prefix in Persistence.containerScopedKeyPrefixes {
            UserDefaults.standard.removeObject(forKey: prefix + key)
        }
    }

    @Test("Opening a new folder without a manifest does not persist the previous book's bookmarks")
    func openingNewFolderWithoutManifestDoesNotPersistPreviousBookBookmarks() async throws {
        let db = try DatabaseService(inMemory: ())
        let folderA = try makeTempDir("manifest-switch-bookA")
        let folderB = try makeTempDir("manifest-switch-bookB")
        defer {
            cleanupStandardDefaults(for: folderA)
            cleanupStandardDefaults(for: folderB)
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
        }

        try await makeSilentM4A(
            seconds: 5, at: folderA.appendingPathComponent("01_bookA.m4a"))
        try await makeSilentM4A(
            seconds: 5, at: folderB.appendingPathComponent("01_bookB.m4a"))

        let manifestBURL = folderB.appendingPathComponent(PlaylistManifestService.fileName)
        #expect(!FileManager.default.fileExists(atPath: manifestBURL.path))

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        model.databaseService = db

        // Open Book A and save a bookmark with a note.
        model.loadFolder(folderA, autoplay: false, persistBookmark: false)
        let bookmarkA = try #require(model.addBookmarkAtCurrentTime())
        model.updateBookmark(
            id: bookmarkA.id,
            title: "Book A Bookmark",
            timestamp: 2.5,
            note: "Study note from Book A",
            voiceMemoFileName: nil
        )
        await model.bookmarkStore.flushPersistence()

        // Switch to Folder B (no .echoplaylist.json yet) in the same session.
        model.loadFolder(folderB, autoplay: false, persistBookmark: false)
        await model.bookmarkStore.flushPersistence()

        let manifestB = try #require(PlaylistManifestService.read(from: folderB))
        let manifestBookmarks = manifestB.bookmarks ?? []
        let sqlBookmarksInB = try BookmarkDAO(db: db.writer).bookmarks(
            for: folderB.absoluteString)

        #expect(manifestBookmarks.isEmpty)
        #expect(!manifestBookmarks.contains { $0.note == "Study note from Book A" })
        #expect(sqlBookmarksInB.isEmpty)
        #expect(model.bookmarkStore.bookmarks.isEmpty)
    }

    @Test("Opening a folder without a manifest migrates only that folder's own bookmarks")
    func openingFolderWithoutManifestMigratesOnlyItsOwnBookmarks() async throws {
        let db = try DatabaseService(inMemory: ())
        let folderA = try makeTempDir("manifest-own-bookA")
        let folderB = try makeTempDir("manifest-own-bookB")
        defer {
            cleanupStandardDefaults(for: folderA)
            cleanupStandardDefaults(for: folderB)
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
        }

        let trackA = folderA.appendingPathComponent("01_bookA.m4a")
        let trackB = folderB.appendingPathComponent("01_bookB.m4a")
        try await makeSilentM4A(seconds: 5, at: trackA)
        try await makeSilentM4A(seconds: 5, at: trackB)

        // Pre-seed Book B with its own persisted bookmark in SQL, but no manifest on disk.
        let bookBID = folderB.absoluteString
        try db.write { connection in
            try connection.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Book B', 5)",
                arguments: [bookBID]
            )
        }
        let existingBookmarkB = Bookmark(
            title: "Book B Bookmark",
            folderKey: bookBID,
            trackId: trackB.absoluteString,
            timestamp: 1.5,
            note: "Note belonging to Book B"
        )
        try BookmarkDAO(db: db.writer).insert(try BookmarkRecord(from: existingBookmarkB))

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        model.databaseService = db

        model.loadFolder(folderA, autoplay: false, persistBookmark: false)
        let bookmarkA = try #require(model.addBookmarkAtCurrentTime())
        model.updateBookmark(
            id: bookmarkA.id,
            title: "Book A Bookmark",
            timestamp: 2.0,
            note: "Note belonging to Book A",
            voiceMemoFileName: nil
        )
        await model.bookmarkStore.flushPersistence()

        model.loadFolder(folderB, autoplay: false, persistBookmark: false)
        await model.bookmarkStore.flushPersistence()

        let manifestB = try #require(PlaylistManifestService.read(from: folderB))
        let manifestBookmarks = manifestB.bookmarks ?? []
        #expect(manifestBookmarks.map(\.title) == ["Book B Bookmark"])
        #expect(manifestBookmarks.compactMap(\.note) == ["Note belonging to Book B"])
        #expect(model.bookmarkStore.bookmarks.map(\.title) == ["Book B Bookmark"])
    }

    @Test("Switching books clears stale in-memory bookmarks even without a restore callback")
    func switchingBooksClearsStaleBookmarksWithoutRestoreCallback() async throws {
        let folderA = try makeTempDir("manifest-clear-bookA")
        let folderB = try makeTempDir("manifest-clear-bookB")
        defer {
            cleanupStandardDefaults(for: folderA)
            cleanupStandardDefaults(for: folderB)
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
        }

        try await makeSilentM4A(
            seconds: 5, at: folderA.appendingPathComponent("01_bookA.m4a"))
        try await makeSilentM4A(
            seconds: 5, at: folderB.appendingPathComponent("01_bookB.m4a"))

        let model = PlayerModel()
        defer { model.audioEngine.cleanup() }
        model.loadFolder(folderA, autoplay: false, persistBookmark: false)
        model.bookmarkStore.bookmarks = [
            Bookmark(
                title: "Stale Bookmark",
                folderKey: folderA.absoluteString,
                timestamp: 1.0,
                note: "Stale note"
            )
        ]

        // Simulate a coordinator without a restore callback wired.
        model.playerLoadingCoordinator.onRestoreBookState = nil
        model.loadFolder(folderB, autoplay: false, persistBookmark: false)

        let manifestB = try #require(PlaylistManifestService.read(from: folderB))
        #expect((manifestB.bookmarks ?? []).isEmpty)
        #expect(model.bookmarkStore.bookmarks.isEmpty)
    }
}
