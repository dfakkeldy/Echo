// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

/// Covers the widget/Siri → app bookmark hand-off. `CreateBookmarkIntent`
/// (in the widget extension) can only stage bookmarks in App Group
/// `UserDefaults` under `bookmarks_<folderKey>`; the app must drain those into
/// the real per-book store on foreground / book load, or they never surface.
@MainActor
struct WidgetBookmarkDrainTests {

    @Test("Widget bookmarks drain into the current book, dedupe by id, and clear the app group")
    func drainsIntoCurrentBookDedupesByIDAndClears() throws {
        let model = PlayerModel()

        // A real temp folder gives the current book a `folderURL`, so
        // `bookmarksStorageKey` resolves and matches the app-group key suffix.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoWidgetDrain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.folderURL = folder
        let storageKey = try #require(model.bookmarksStorageKey)
        let appGroupKey = "bookmarks_\(storageKey)"

        // Isolated stand-in for the shared app group the widget intent wrote to.
        let suiteName = "com.echo.tests.widgetdrain.\(UUID().uuidString)"
        let appGroup = try #require(UserDefaults(suiteName: suiteName))
        appGroup.removePersistentDomain(forName: suiteName)
        defer { appGroup.removePersistentDomain(forName: suiteName) }
        // `saveBookmarks` mirrors to `.standard`; keep the test hermetic.
        defer { UserDefaults.standard.removeObject(forKey: appGroupKey) }

        // One bookmark already lives in the active store.
        let existing = Bookmark(
            id: UUID(), title: "Existing", folderKey: storageKey, trackId: nil, timestamp: 10)
        model.bookmarkStore.bookmarks = [existing]

        // The widget staged a duplicate of `existing` (same id) plus a new one.
        let fresh = Bookmark(
            id: UUID(), title: "From Widget", folderKey: storageKey, trackId: nil, timestamp: 5)
        let staged = try JSONEncoder().encode([existing, fresh])
        appGroup.set(staged, forKey: appGroupKey)

        model.drainPendingWidgetBookmarks(from: appGroup)

        // The live store now holds both, de-duplicated by id and sorted by time.
        let drained = model.bookmarkStore.bookmarks
        #expect(drained.count == 2)
        #expect(Set(drained.map(\.id)) == Set([existing.id, fresh.id]))
        #expect(drained.map(\.timestamp) == [5, 10])

        // The staged entry is cleared so it is never re-imported.
        #expect(appGroup.data(forKey: appGroupKey) == nil)
    }

    @Test("A redelivered Watch capture keeps the Watch's id and merges into one bookmark")
    func redeliveredWatchCaptureMergesIntoOneBookmark() throws {
        let model = PlayerModel()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoWatchCapture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.folderURL = folder
        let storageKey = try #require(model.bookmarksStorageKey)
        let appGroupKey = "bookmarks_\(storageKey)"

        let suiteName = "com.echo.tests.watchcapture.\(UUID().uuidString)"
        let appGroup = try #require(UserDefaults(suiteName: suiteName))
        appGroup.removePersistentDomain(forName: suiteName)
        defer { appGroup.removePersistentDomain(forName: suiteName) }
        defer { UserDefaults.standard.removeObject(forKey: appGroupKey) }

        let watchID = UUID()
        let payload: [String: Any] = [
            "bookmarkID": watchID.uuidString,
            "bookmarkStorageKey": storageKey,
            "timestamp": 42.0,
            "voiceMemoFileName": "watch-memo.m4a",
        ]

        // A re-drained or redelivered capture arrives twice.
        #expect(model.addWatchBookmark(from: payload, appGroupDefaults: appGroup))
        #expect(model.addWatchBookmark(from: payload, appGroupDefaults: appGroup))

        let matching = model.bookmarkStore.bookmarks.filter { $0.id == watchID }
        #expect(matching.count == 1)
        #expect(matching.first?.voiceMemoFileName == "watch-memo.m4a")
        #expect(matching.first?.timestamp == 42)

        // Without a book key nothing can be staged, and the caller is told so.
        #expect(!model.addWatchBookmark(from: ["timestamp": 1.0], appGroupDefaults: appGroup))
    }

    @Test("A Watch capture for a SQL-backed book stays staged until the database installs")
    func watchCaptureForSQLBackedBookWaitsForDatabase() async throws {
        let model = PlayerModel()
        // Not the current book, and already migrated: SQL owns its bookmarks
        // and the legacy store is never read for it again.
        let storageKey = "file:///tmp/EchoWatchSQL-\(UUID().uuidString)/"
        let migratedFlag = "Echo.bookmarksSQL." + storageKey
        model.persistence.markBookmarksMigratedToSQL(for: storageKey)
        defer { UserDefaults.standard.removeObject(forKey: migratedFlag) }
        let appGroupKey = "bookmarks_\(storageKey)"
        defer { UserDefaults.standard.removeObject(forKey: appGroupKey) }

        let suiteName = "com.echo.tests.watchsql.\(UUID().uuidString)"
        let appGroup = try #require(UserDefaults(suiteName: suiteName))
        appGroup.removePersistentDomain(forName: suiteName)
        defer { appGroup.removePersistentDomain(forName: suiteName) }

        let watchID = UUID()
        let payload: [String: Any] = [
            "bookmarkID": watchID.uuidString,
            "bookmarkStorageKey": storageKey,
            "timestamp": 12.5,
            "voiceMemoFileName": "watch-memo.m4a",
        ]

        // Before the database installs, the capture must not be merged into
        // the legacy store (and cleared from the App Group).
        #expect(model.addWatchBookmark(from: payload, appGroupDefaults: appGroup))
        #expect(appGroup.data(forKey: appGroupKey) != nil)

        let database = try DatabaseService(inMemory: ())
        try AudiobookDAO(db: database.writer).insert(
            AudiobookRecord(
                id: storageKey, title: "Book", duration: 0, addedAt: "2026-12-10T00:00:00Z"))
        model.databaseService = database
        for task in model.drainPendingWidgetBookmarks(from: appGroup) { await task.value }

        // A redelivery after the database installed converges on the same row.
        #expect(model.addWatchBookmark(from: payload, appGroupDefaults: appGroup))
        for task in model.drainPendingWidgetBookmarks(from: appGroup) { await task.value }

        let rows = try BookmarkDAO(db: database.writer).bookmarks(for: storageKey)
        #expect(rows.filter { $0.id == watchID.uuidString }.count == 1)
        #expect(appGroup.data(forKey: appGroupKey) == nil)
    }
}
