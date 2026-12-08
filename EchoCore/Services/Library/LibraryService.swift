// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GRDB
import os.log

/// The grouping axes available in the Library browser.
nonisolated enum LibraryAxis: CaseIterable, Equatable, Hashable, Sendable {
    case recentlyAdded
    case author
    case topic
    case folder
    case studyStatus
    case processingStatus
}

/// Study progress for a book, derived from `playback_state.last_position` vs
/// `audiobook.duration`. No new storage — pure query.
nonisolated enum StudyStatus: Equatable, Sendable {
    case notStarted
    case inProgress
    case finished
}

/// A book's processing state — which pipeline stages have been applied.
/// A book may satisfy multiple states simultaneously.
nonisolated struct ProcessingStatus: OptionSet, Equatable, Sendable {
    let rawValue: Int
    /// Real alignment anchors beyond the 2 default seed anchors exist.
    static let aligned = ProcessingStatus(rawValue: 1 << 0)
    /// At least one synthesised (narrated) track exists.
    static let narrated = ProcessingStatus(rawValue: 1 << 1)
    /// Transcription segments exist.
    static let transcribed = ProcessingStatus(rawValue: 1 << 2)
}

/// Study + processing status for one library book.
nonisolated struct LibraryBookStatus: Equatable, Sendable {
    var study: StudyStatus
    var processing: ProcessingStatus
}

/// A titled group of books returned by `LibraryService.sections(by:)`.
/// Note: not `Equatable` because `AudiobookRecord` is not `Equatable`; add
/// conformance once `AudiobookRecord` gains it (Task 10+).
nonisolated struct LibrarySection: Sendable {
    let title: String
    let books: [AudiobookRecord]
}

/// Errors thrown by `LibraryService` query methods.
enum LibraryError: Error {
    /// The book's id could not be parsed to a URL and has no resolvable root.
    case unresolvableBook(String)
}

/// Resolution result for opening a library book. The caller (the player layer)
/// owns the security-scope lifecycle: before accessing `url`, call
/// `scopedRoot?.startAccessingSecurityScopedResource()`, and call the matching
/// `stopAccessingSecurityScopedResource()` when the book is closed (M3 routes this
/// through SecurityScopeManager). LibraryService intentionally starts NO scope itself.
struct LibraryOpenTarget {
    let url: URL  // book folder URL to open
    let scopedRoot: URL?  // root whose scope the caller must start/stop; nil for standalone books
}

/// The concrete loading intent for a resolved Library target. Document routes
/// keep the readable payload separate from the durable audiobook identity.
enum LibraryBookOpenRoute: Equatable {
    case audioFolder(URL)
    /// A single regular audio file (e.g. a flat-root `OpenAudible/Dune.m4b`).
    /// Its URL is both the playable track and the book identity.
    case audioFile(URL)
    case audiolessDocument(documentURL: URL, audiobookIdentityURL: URL)
}

enum LibraryBookOpenError: LocalizedError, Equatable {
    case missing(URL)
    case unreadable(URL)
    case permissionDenied(URL)
    case unsupported(URL)
    case empty(URL)

    var errorDescription: String? {
        switch self {
        case .missing:
            "This book can’t be opened because its file or folder is missing."
        case .unreadable:
            "This book can’t be opened because Echo can’t read it."
        case .permissionDenied:
            "Echo needs permission to open this book. Pick it once with the folder button (or add its folder to your Library) to restore access."
        case .unsupported:
            "This Library item doesn’t contain a supported audiobook or study document."
        case .empty:
            "This Library item is empty."
        }
    }
}

/// Concrete, closure-backed filesystem access for the Library open dispatcher.
/// Tests can describe unreadable or unusual targets without changing real file
/// permissions, while production uses the same Foundation calls as the loaders.
struct LibraryOpenFileAccess {
    enum ItemKind: Equatable {
        case missing
        case regularFile
        case directory
        case other
    }

    let kind: (URL) throws -> ItemKind
    let isReadable: (URL) -> Bool
    let directoryContents: (URL) throws -> [URL]

    static let live = LibraryOpenFileAccess(
        kind: { url in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            else { return .missing }
            if isDirectory.boolValue { return .directory }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            return values.isRegularFile == true ? .regularFile : .other
        },
        isReadable: { FileManager.default.isReadableFile(atPath: $0.path) },
        directoryContents: {
            try FileManager.default.contentsOfDirectory(
                at: $0,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles])
        })
}

/// Testable seam between Library resolution and platform player loading. It
/// decides intent synchronously, before either loader mutates player state.
struct LibraryBookOpenDispatcher {
    private static let defaultAudioExtensions: Set<String> = [
        "mp3", "m4b", "m4a", "wav", "flac",
    ]
    private static let documentExtensions: Set<String> = [
        "epub", "pdf", "md", "markdown", "txt", "text",
    ]

    private let files: LibraryOpenFileAccess
    private let audioExtensions: Set<String>

    init(
        files: LibraryOpenFileAccess = .live,
        audioExtensions: Set<String> = Self.defaultAudioExtensions
    ) {
        self.files = files
        self.audioExtensions = audioExtensions
    }

    func route(for target: LibraryOpenTarget) throws -> LibraryBookOpenRoute {
        let url = target.url
        switch try files.kind(url) {
        case .missing:
            throw LibraryBookOpenError.missing(url)
        case .other:
            throw LibraryBookOpenError.unsupported(url)
        case .regularFile:
            guard files.isReadable(url) else { throw LibraryBookOpenError.unreadable(url) }
            let ext = url.pathExtension.lowercased()
            if audioExtensions.contains(ext) && !PlaylistManager.isAuxiliaryNarrationArtifact(url) {
                return .audioFile(url)
            }
            guard Self.documentExtensions.contains(ext) else {
                throw LibraryBookOpenError.unsupported(url)
            }
            return .audiolessDocument(documentURL: url, audiobookIdentityURL: url)
        case .directory:
            guard files.isReadable(url) else { throw LibraryBookOpenError.unreadable(url) }
            let contents: [URL]
            do {
                contents = try files.directoryContents(url)
            } catch {
                throw LibraryBookOpenError.unreadable(url)
            }
            guard !contents.isEmpty else { throw LibraryBookOpenError.empty(url) }

            if contents.contains(where: {
                (try? files.kind($0)) == .regularFile
                    && audioExtensions.contains($0.pathExtension.lowercased())
                    && !PlaylistManager.isAuxiliaryNarrationArtifact($0)
                    && files.isReadable($0)
            }) {
                return .audioFolder(url)
            }

            if let generatedEPUB = contents.first(where: {
                $0.lastPathComponent.compare("book.epub", options: .caseInsensitive) == .orderedSame
            }) {
                guard (try? files.kind(generatedEPUB)) == .regularFile,
                    files.isReadable(generatedEPUB)
                else { throw LibraryBookOpenError.unreadable(generatedEPUB) }
                return .audiolessDocument(
                    documentURL: generatedEPUB,
                    audiobookIdentityURL: url)
            }

            let documents = contents.filter {
                (try? files.kind($0)) == .regularFile
                    && Self.documentExtensions.contains($0.pathExtension.lowercased())
                    && files.isReadable($0)
            }
            guard documents.count == 1, let document = documents.first else {
                throw LibraryBookOpenError.unsupported(url)
            }
            return .audiolessDocument(
                documentURL: document,
                audiobookIdentityURL: url)
        }
    }

    /// Retains the resolved root before inspecting the target. Successful opens
    /// keep it alive for the player; failures balance it before propagating an
    /// error back to the Library alert.
    func open(
        _ target: LibraryOpenTarget,
        retainSecurityScope: (URL) -> Void,
        releaseSecurityScope: () -> Void,
        openAudioFolder: (URL) -> Void,
        openAudioFile: (URL) -> Void,
        openAudiolessDocument: (URL, URL) -> Void
    ) throws {
        if let root = target.scopedRoot {
            retainSecurityScope(root)
        } else {
            releaseSecurityScope()
        }

        do {
            switch try route(for: target) {
            case .audioFolder(let folder):
                openAudioFolder(folder)
            case .audioFile(let file):
                openAudioFile(file)
            case .audiolessDocument(let document, let identity):
                openAudiolessDocument(document, identity)
            }
        } catch {
            if target.scopedRoot != nil { releaseSecurityScope() }
            throw error
        }
    }
}

/// Owns the on-device Library: registers folder roots, rescans them for books
/// (cheap shallow upsert), and resolves a book's URL for opening. A launcher
/// layer above the single-book player — it does not change playback.
@MainActor
struct LibraryService {
    private let logger = Logger(category: "LibraryService")
    private let db: DatabaseService
    private nonisolated let queryWriter: any DatabaseWriter

    init(db: DatabaseService) {
        self.db = db
        self.queryWriter = db.writer
    }

    nonisolated struct RescanResult: Equatable {
        var added: Int
        var updated: Int
        var hidden: Int
    }

    /// Registers `url` as a rescannable root: stores its security-scoped bookmark
    /// and a `library_root` row. `now` injects the timestamp for testability.
    @discardableResult
    func registerRoot(url: URL, now: () -> String = { Date().ISO8601Format() }) throws
        -> LibraryRootRecord
    {
        let bookmark: Data
        if let made = LibraryAccess.makeBookmark(for: url) {
            bookmark = made
        } else {
            logger.warning(
                "Could not bookmark root at \(url.path); storing empty bookmark (rescan will skip)."
            )
            bookmark = Data()
        }
        let root = LibraryRootRecord(
            id: "root-\(UUID().uuidString)",
            displayName: url.lastPathComponent,
            bookmark: bookmark,
            addedAt: now(),
            lastScannedAt: nil)
        try LibraryRootDAO(db: db.writer).save(root)
        return root
    }

    /// Rescans a root: shallow-upserts newly found books, refreshes availability
    /// for present ones, and hides ones that vanished (never deleted). `discover`
    /// is injected so tests pass a fixed book list. Metadata enrichment is layered
    /// on in a later task; this pass establishes identity + availability.
    @discardableResult
    func rescan(
        root: LibraryRootRecord,
        discover: (URL) -> [DiscoveredBook],
        startScope: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopScope: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
        now: () -> String = { Date().ISO8601Format() }
    ) throws -> RescanResult {
        // A stale/unresolvable bookmark (the missing-root scenario) must NOT fall
        // through to scanning a placeholder path — that would enumerate the whole
        // filesystem root. Skip the rescan and leave existing rows untouched.
        guard let rootURL = LibraryAccess.resolveURL(from: root.bookmark)?.url else {
            logger.warning("Root \(root.id) bookmark unresolved; skipping rescan.")
            return RescanResult(added: 0, updated: 0, hidden: 0)
        }
        // User-picked folders live outside the sandbox; enumeration returns
        // nothing unless the security scope is active. Without this a cold
        // rescan (e.g. after relaunch) finds zero books and the hide pass below
        // marks the entire shelf unavailable.
        let scopeStarted = startScope(rootURL)
        defer { if scopeStarted { stopScope(rootURL) } }

        let dao = AudiobookDAO(db: db.writer)
        let discovery = LibraryScanner.Discovery(books: discover(rootURL), isComplete: true)
        let found = discovery.books
        let foundIDs = Set(found.map { $0.folderURL.absoluteString })
        var result = RescanResult(added: 0, updated: 0, hidden: 0)
        let timestamp = now()

        // Synchronous seam; interactive rescans use the async overload below.
        for book in found {
            let id = book.folderURL.absoluteString
            let relativePath = LibraryAccess.relativePath(of: book.folderURL, from: rootURL)
            if let existing = try dao.get(id) {
                var updated = existing
                updated.isAvailable = true
                updated.lastSeenAt = timestamp
                if updated.sourceRootID == nil { updated.sourceRootID = root.id }
                if let relativePath { updated.sourceRelativePath = relativePath }
                try dao.save(updated)
                result.updated += 1
            } else {
                let record = AudiobookRecord(
                    id: id,
                    title: LibraryScanner.fallbackTitle(for: book),
                    author: nil,
                    duration: 0,
                    fileCount: book.audioFiles.count,
                    addedAt: timestamp,
                    indexState: 0,
                    isAvailable: true,
                    lastSeenAt: timestamp,
                    authorSort: nil,
                    sourceRootID: root.id,
                    sourceRelativePath: relativePath)
                try dao.save(record)
                result.added += 1
            }
        }

        // Hide books previously under this root that weren't found this pass.
        let knownUnderRoot = try db.writer.read { db in
            try AudiobookRecord
                .filter(Column("source_root_id") == root.id)
                .filter(Column("is_available") == true)
                .fetchAll(db)
        }
        for book in knownUnderRoot where discovery.isComplete && !foundIDs.contains(book.id) {
            var hidden = book
            hidden.isAvailable = false
            try dao.save(hidden)
            result.hidden += 1
        }

        try refreshEditionGroups()

        var stampedRoot = root
        if discovery.isComplete { stampedRoot.lastScannedAt = timestamp }
        try LibraryRootDAO(db: db.writer).save(stampedRoot)
        return result
    }

    /// Rescan that also enriches each found book with cheap metadata (title,
    /// author, narrator, duration, cover). `readMetadata` is injected for tests;
    /// production passes `LibraryScanner.readMetadata`. Covers are written as JPEG
    /// under `coversDir` and the relative path stored on the row.
    @discardableResult
    func rescan(
        root: LibraryRootRecord,
        discover: ((URL) async -> LibraryScanner.Discovery)? = nil,
        readMetadata: (DiscoveredBook) async -> LibraryScanner.ScannedMetadata,
        companionCoverData: ((DiscoveredBook) -> Data?)? = nil,
        coversDir: URL,
        startScope: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopScope: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
        now: () -> String = { Date().ISO8601Format() }
    ) async throws -> RescanResult {
        guard let rootURL = LibraryAccess.resolveURL(from: root.bookmark)?.url else {
            logger.warning("Root \(root.id) bookmark unresolved; skipping metadata rescan.")
            return RescanResult(added: 0, updated: 0, hidden: 0)
        }
        // Keep the security scope active across discovery AND metadata reads
        // (cover/AVAsset file access) for sandbox-external user folders.
        let scopeStarted = startScope(rootURL)
        defer { if scopeStarted { stopScope(rootURL) } }
        let discovery: LibraryScanner.Discovery
        if let discover {
            discovery = await discover(rootURL)
        } else {
            discovery = await LibraryScanner.discoverOffMain(in: rootURL)
        }
        try Task.checkCancellation()
        let timestamp = now()
        var prepared: [(DiscoveredBook, LibraryScanner.ScannedMetadata, String?)] = []
        for book in discovery.books {
            try Task.checkCancellation()
            let metadata = await readMetadata(book)
            try Task.checkCancellation()
            let coverData = metadata.coverImageData ?? companionCoverData?(book)
            let cover = await Self.prepareCover(
                data: coverData, epubURL: companionCoverData == nil ? book.companionEPUB : nil,
                id: book.folderURL.absoluteString, coversDir: coversDir)
            prepared.append((book, metadata, cover))
        }
        try Task.checkCancellation()
        let pending = prepared
        let rootID = root.id
        let foundIDs = Set(discovery.books.map { $0.folderURL.absoluteString })
        let result = try await db.writer.write { connection in
            try Task.checkCancellation()
            guard let currentRoot = try LibraryRootRecord.fetchOne(connection, key: rootID),
                currentRoot.bookmark == root.bookmark
            else { throw CancellationError() }
            var result = RescanResult(added: 0, updated: 0, hidden: 0)
            for (book, meta, coverPath) in pending {
                let id = book.folderURL.absoluteString
                let relativePath = LibraryAccess.relativePath(of: book.folderURL, from: rootURL)
                let existing = try AudiobookRecord.fetchOne(connection, key: id)
                var record =
                    existing
                    ?? AudiobookRecord(
                    id: id, title: meta.title, author: meta.author,
                        duration: meta.duration, fileCount: book.audioFiles.count,
                        addedAt: timestamp)
                record.title = meta.title
                record.author = meta.author ?? record.author
                record.narrator = meta.narrator ?? record.narrator
                if meta.duration > 0 { record.duration = meta.duration }
                record.authorSort = LibraryAccess.authorSort(meta.author ?? record.author)
                record.coverArtPath = coverPath ?? record.coverArtPath
                record.fileCount = book.audioFiles.count
                record.isAvailable = true
                record.lastSeenAt = timestamp
                if record.sourceRootID == nil { record.sourceRootID = rootID }
                if let relativePath { record.sourceRelativePath = relativePath }
                try record.save(connection)
                if existing == nil { result.added += 1 } else { result.updated += 1 }
            }
            if discovery.isComplete {
                let known = try AudiobookRecord.filter(Column("source_root_id") == rootID)
                    .filter(Column("is_available") == true).fetchAll(connection)
                for var book in known where !foundIDs.contains(book.id) {
                    book.isAvailable = false
                    try book.save(connection)
                    result.hidden += 1
                }
                try connection.execute(
                    sql: "UPDATE library_root SET last_scanned_at = ? WHERE id = ?",
                    arguments: [timestamp, rootID])
            }
            try Task.checkCancellation()
            return result
        }
        _ = try await refreshEditionGroupsAsync()
        return result
    }

    @concurrent
    private nonisolated static func prepareCover(
        data: Data?, epubURL: URL?, id: String, coversDir: URL
    ) async -> String? {
        try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        let fallback =
            data == nil
            ? epubURL.flatMap {
                EpubCoverResolver.coverData(epubArchiveURL: $0)
                    ?? EpubCoverResolver.coverData(expandedEPUBDir: $0)
            } : nil
        return LibraryCoverStore.writeCover(data ?? fallback, id: id, coversDir: coversDir)
    }

    func relocateRoot(rootID: String, to newURL: URL) throws {
        guard var root = try LibraryRootDAO(db: db.writer).get(rootID) else {
            throw LibraryError.unresolvableBook(rootID)
        }
        root.displayName = newURL.lastPathComponent
        root.bookmark = LibraryAccess.makeBookmark(for: newURL) ?? Data()
        try LibraryRootDAO(db: db.writer).save(root)
    }

    func removeRoot(rootID: String, forgetBooks: Bool) throws {
        try db.writer.write { db in
            if forgetBooks {
                try db.execute(
                    sql: "DELETE FROM audiobook WHERE source_root_id = ?", arguments: [rootID])
            } else {
                try db.execute(
                    sql: """
                        UPDATE audiobook
                        SET source_root_id = NULL, is_available = 0
                        WHERE source_root_id = ?
                        """,
                    arguments: [rootID])
            }
            try db.execute(sql: "DELETE FROM library_root WHERE id = ?", arguments: [rootID])
        }
    }

    func markUnavailableUnderMissingRoot(rootID: String) throws {
        try db.writer.write { db in
            try db.execute(
                sql: "UPDATE audiobook SET is_available = 0 WHERE source_root_id = ?",
                arguments: [rootID])
        }
    }

    /// Writes cover JPEG bytes under `coversDir`, named with a SHA-256 hash of
    /// the book id for cross-launch stability. Returns the relative filename, or
    /// nil if `data` is nil or the write fails.
    private func writeCover(_ data: Data?, id: String, coversDir: URL) -> String? {
        LibraryCoverStore.writeCover(data, id: id, coversDir: coversDir)
    }

    // MARK: - Query

    /// Returns books ordered by `added_at` DESC. Filters out unavailable books
    /// unless `includeUnavailable` is `true`. Listening history includes books
    /// whose playback started, including an active segment at position zero.
    /// Imports and saved resume positions alone never count as listening.
    nonisolated func books(includeUnavailable: Bool, listenedOnly: Bool = false) throws
        -> [AudiobookRecord]
    {
        try queryWriter.read { db in
            var request = AudiobookRecord.order(Column("added_at").desc)
            if !includeUnavailable && !listenedOnly {
                request = request.filter(Column("is_available") == true)
            }
            var records = try request.fetchAll(db)
            if listenedOnly {
                let listenedIDs = Set(
                    try String.fetchAll(
                        db,
                        sql: """
                            SELECT audiobook_id FROM playback_event WHERE event_type = 'play'
                            UNION
                            SELECT audiobook_id FROM real_time_event
                            WHERE event_type = 'playback_session' AND audiobook_id IS NOT NULL
                            """))
                // Keep the whole edition group when a hidden sibling was played:
                // the representative may own the cover, metadata and root scope.
                let listenedGroups = Set(
                    records.filter { listenedIDs.contains($0.id) }.map(editionGroupKey))
                records = records.filter { listenedGroups.contains(editionGroupKey($0)) }
            }
            if !includeUnavailable {
                // A missing sibling can still prove this edition group was played.
                records = records.filter(\.isAvailable)
            }
            return collapseEditionGroups(records)
        }
    }

    /// Async variant of `books(includeUnavailable:)` for surfaces that must not
    /// block the main actor while a large library loads (CarPlay connect —
    /// audit §7.3). Same availability filter and edition-group collapse.
    func booksAsync(includeUnavailable: Bool) async throws -> [AudiobookRecord] {
        let rows = try await db.writer.read { db in
            var request = AudiobookRecord.order(Column("added_at").desc)
            if !includeUnavailable {
                request = request.filter(Column("is_available") == true)
            }
            return try request.fetchAll(db)
        }
        return collapseEditionGroups(rows)
    }

    /// Returns books grouped into sections according to `axis`. Books within each
    /// section are sorted by title; sections are sorted deterministically by key.
    nonisolated func sections(
        by axis: LibraryAxis, includeUnavailable: Bool, listenedOnly: Bool = false
    ) throws -> [LibrarySection] {
        let all = try books(includeUnavailable: includeUnavailable, listenedOnly: listenedOnly)
        return try sections(by: axis, books: all, statuses: nil)
    }

    private nonisolated func sections(
        by axis: LibraryAxis, books all: [AudiobookRecord], statuses: [String: LibraryBookStatus]?
    ) throws -> [LibrarySection] {
        switch axis {
        case .recentlyAdded:
            return [LibrarySection(title: "Recently Added", books: all)]
        case .author:
            // Prefer persisted author sort keys, but derive the key from
            // `author` when older/imported rows have NULL `author_sort`.
            return grouped(
                all,
                key: {
                    if let authorSort = $0.authorSort, !authorSort.isEmpty {
                        return authorSort
                    }
                    return LibraryAccess.authorSort($0.author) ?? "unknown"
                },
                title: { $0.author ?? "Unknown Author" })
        case .topic:
            return groupedByTopic(all)
        case .folder:
            return grouped(all, key: { rootKey(for: $0) }, title: { rootKey(for: $0) })
        case .studyStatus:
            return try studyStatusSections(all, statuses: statuses)
        case .processingStatus:
            return try processingStatusSections(all, statuses: statuses)
        }
    }

    nonisolated struct ShelfSnapshot: Sendable {
        let sections: [LibrarySection]
        let siblings: [String: [AudiobookRecord]]
        let statuses: [String: LibraryBookStatus]
        let booksWithText: Set<String>
    }

    @concurrent
    nonisolated func shelfSnapshot(axis: LibraryAxis, includeUnavailable: Bool, listenedOnly: Bool)
        async throws -> ShelfSnapshot
    {
        let interval = Signposts.begin(Signposts.shelf, "Shelf.snapshot")
        defer { interval.end() }
        let books = try books(includeUnavailable: includeUnavailable, listenedOnly: listenedOnly)
        let siblings = try siblingEditionsMap(for: books)
        let ids = Array(Set(books.map(\.id))).sorted()
        let allIDs = Array(Set(ids + siblings.values.flatMap { $0.map(\.id) })).sorted()
        let statuses = Self.foldingSiblingStatuses(
            into: try statusMap(for: allIDs), visibleIDs: ids, siblings: siblings)
        let textIDs = try await queryWriter.read { connection in
            try Set(
                String.fetchAll(
                    connection,
                    sql:
                        "SELECT DISTINCT audiobook_id FROM epub_block WHERE audiobook_id IN "
                        + sqlIn(ids),
                    arguments: StatementArguments(ids)))
        }
        try Task.checkCancellation()
        return ShelfSnapshot(
            sections: try sections(by: axis, books: books, statuses: statuses),
            siblings: siblings, statuses: statuses, booksWithText: textIDs)
    }

    /// Returns the other visible editions in each displayed book's group.
    nonisolated func siblingEditionsMap(for books: [AudiobookRecord]) throws -> [String:
        [AudiobookRecord]]
    {
        let groupIDs = Set(
            books.compactMap { book -> String? in
                guard let groupID = book.editionGroupID,
                    !groupID.isEmpty,
                    !book.editionGroupOptOut
                else { return nil }
                return groupID
            })
        guard !groupIDs.isEmpty else { return [:] }

        let members = try queryWriter.read { db in
            try AudiobookRecord
                .filter(Column("is_available") == true)
                .filter(groupIDs.contains(Column("edition_group_id")))
                .fetchAll(db)
        }
        let byGroup = Dictionary(
            grouping: members.filter { book in
                guard let groupID = book.editionGroupID else { return false }
                return groupIDs.contains(groupID) && !book.editionGroupOptOut
            },
            by: { $0.editionGroupID! }
        )

        var result: [String: [AudiobookRecord]] = [:]
        for book in books {
            guard let groupID = book.editionGroupID,
                let siblings = byGroup[groupID]
            else { continue }
            result[book.id] =
                siblings
                .filter { $0.id != book.id }
                .sorted(by: editionDisplaySort)
        }
        return result
    }

    /// Removes one persisted edition from its presentation group and refreshes
    /// remaining groups so singleton leftovers become ordinary standalone cards.
    func separateEdition(_ book: AudiobookRecord) throws {
        let dao = AudiobookDAO(db: db.writer)
        guard var persisted = try dao.get(book.id) else { return }
        persisted.editionGroupID = nil
        persisted.editionGroupOptOut = true
        try dao.save(persisted)
        try refreshEditionGroups()
    }

    // MARK: - Shelf-load regroup

    /// Best-effort shelf hygiene, run when the shelf loads so direct-open and
    /// document imports (which never rescan) still render as one presentable
    /// card each: prune verified-empty junk rows, fill missing metadata and
    /// covers, then refresh edition groups. Returns true when any row changed
    /// and the caller should re-fetch. Never throws: a failed background
    /// regroup must leave the shelf exactly as the sync fetch rendered it.
    func regroupForShelfLoad(
        coversDir: URL = FileLocations.libraryCoversDirectory,
        coverData: @escaping @Sendable (URL) async -> Data? = {
            await LibraryScanner.coverJPEGData(forBookURL: $0)
        },
        now: () -> Date = { Date() }
    ) async -> Bool {
        let interval = Signposts.begin(Signposts.shelf, "Shelf.regroup")
        defer { interval.end() }
        var changed = false
        do {
            if try await pruneEmptyContainerRows(now: now()) > 0 { changed = true }
        } catch {
            logger.error("Empty-row prune failed: \(error.localizedDescription)")
        }
        do {
            if try await enrichTextOnlyBooks() { changed = true }
        } catch {
            logger.error("Text-only metadata enrichment failed: \(error.localizedDescription)")
        }
        do {
            if try await enrichCoverlessAudioBooks(coverData: coverData, coversDir: coversDir) {
                changed = true
            }
        } catch {
            logger.error("Cover enrichment failed: \(error.localizedDescription)")
        }
        do {
            if try await refreshEditionGroupsAsync() > 0 { changed = true }
        } catch {
            logger.error("Edition group refresh failed: \(error.localizedDescription)")
        }
        return changed
    }

    /// Recomputes `edition_group_id` for stored editions from the current
    /// title/author metadata. Returns the number of rows whose assignment changed.
    /// Synchronous — reserved for the explicit rescan/separate paths; the
    /// per-shelf-load pass uses `refreshEditionGroupsAsync()` so the recurring
    /// read + writes stay off the main actor.
    @discardableResult
    func refreshEditionGroups() throws -> Int {
        let all = try db.writer.read { db in
            try AudiobookRecord.fetchAll(db)
        }
        let updates = editionGroupUpdates(for: all)
        guard !updates.isEmpty else { return 0 }
        let originalByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return try db.writer.write { connection in
            try Self.writeEditionGroups(updates, originals: originalByID, in: connection)
        }
    }

    /// Async twin of `refreshEditionGroups()`: reads off the main actor and
    /// commits every changed row in a single write transaction, so the
    /// every-shelf-load regroup never blocks the UI (CLAUDE.md database-safety
    /// rule; same concern as the rescan `FIXME(M3)`).
    @discardableResult
    func refreshEditionGroupsAsync() async throws -> Int {
        let all = try await db.writer.read { db in
            try AudiobookRecord.fetchAll(db)
        }
        let updates = await Task.detached { editionGroupUpdates(for: all) }.value
        guard !updates.isEmpty else { return 0 }
        let originalByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return try await db.writer.write { connection in
            try Self.writeEditionGroups(updates, originals: originalByID, in: connection)
        }
    }

    private nonisolated static func writeEditionGroups(
        _ updates: [AudiobookRecord], originals: [String: AudiobookRecord], in connection: Database
    ) throws -> Int {
        var changed = 0
        for record in updates {
            guard let original = originals[record.id],
                let current = try AudiobookRecord.fetchOne(connection, key: record.id),
                current.isAvailable == original.isAvailable, current.title == original.title,
                current.author == original.author, current.fileCount == original.fileCount,
                current.editionGroupOptOut == original.editionGroupOptOut,
                current.editionGroupID == original.editionGroupID
            else { continue }
            try connection.execute(
                sql: "UPDATE audiobook SET edition_group_id = ? WHERE id = ?",
                arguments: [record.editionGroupID, record.id])
            changed += 1
        }
        return changed
    }

    /// Pure diff: the rows whose `edition_group_id` must change to match the
    /// matcher's current assignment.
    private nonisolated func editionGroupUpdates(for all: [AudiobookRecord]) -> [AudiobookRecord] {
        let identities =
            all
            .filter { !$0.editionGroupOptOut }
            .map {
                EditionMatcher.Identity(
                    id: $0.id, title: $0.title, author: $0.author, fileCount: $0.fileCount,
                    isAvailable: $0.isAvailable, editionGroupID: $0.editionGroupID)
            }
        let groupIDs = EditionMatcher.groups(for: identities)
        return all.compactMap { book in
            let desiredID = book.editionGroupOptOut ? nil : groupIDs[book.id]
            guard book.editionGroupID != desiredID else { return nil }
            var updated = book
            updated.editionGroupID = desiredID
            return updated
        }
    }

    /// Text-only rows already attempted this session, so unresolvable ids aren't
    /// re-parsed (archive open + XML) on every shelf load.
    private static var enrichmentAttemptedIDs: Set<String> = []

    /// Fills `author` (and folder-name placeholder titles) for local text-only
    /// rows from their EPUB's OPF metadata, so `EditionMatcher` can pair them
    /// with the audio edition. Candidates are the rows a direct epub import
    /// creates: local source, no audio, no author, not opted out. Per-row
    /// resolution is best-effort — missing/unreadable epubs are skipped.
    private func enrichTextOnlyBooks() async throws -> Bool {
        let all = try await db.writer.read { db in
            try AudiobookRecord
                .filter(Column("is_available") == true)
                .fetchAll(db)
        }
        let attempted = Self.enrichmentAttemptedIDs
        let candidates = all.filter { book in
            book.sourceType != "audiobookshelf"
                && (book.fileCount ?? 0) == 0
                && book.duration <= 0
                && (book.author ?? "").isEmpty
                && !book.editionGroupOptOut
                && !attempted.contains(book.id)
        }
        guard !candidates.isEmpty else { return false }

        var updates: [AudiobookRecord] = []
        for book in candidates {
            Self.enrichmentAttemptedIDs.insert(book.id)
            let id = book.id
            // Archive open + XML parse is file I/O — keep it off the main actor;
            // only the row diff comes back.
            let metadata = await Task.detached(priority: .utility) {
                EpubMetadataResolver.metadata(forAudiobookID: id)
            }.value
            guard let metadata else { continue }

            var updated = book
            if let author = metadata.author, !author.isEmpty {
                updated.author = author
                updated.authorSort = LibraryAccess.authorSort(author)
            }
            // Only replace the folder-derived placeholder persistAudiobook wrote —
            // never clobber a meaningful (tagged/ABS/user) title.
            let folderDefault = URL(string: id)?.deletingPathExtension().lastPathComponent
            if let title = metadata.title, !title.isEmpty, book.title == folderDefault {
                updated.title = title
            }
            if updated.author != book.author || updated.title != book.title {
                updates.append(updated)
            }
        }
        guard !updates.isEmpty else { return false }
        // One transaction off the main actor, matching refreshEditionGroupsAsync.
        // Immutable snapshot: the Sendable write closure cannot capture a `var`.
        let pendingWrites = updates
        try await db.writer.write { db in
            for record in pendingWrites {
                var mutable = record
                try mutable.save(db)
            }
        }
        return true
    }

    /// Tables probed before deleting a suspected junk row. Every table here
    /// references `audiobook.id` (most with ON DELETE CASCADE): a single hit
    /// means the row carries ingested content or user data and must never be
    /// pruned — deleting it would cascade that data away.
    private static let junkRowContentProbes = [
        "track", "chapter", "epub_block", "epub_toc_entry",
        "transcription_segment", "standalone_transcript", "word_timing",
        "alignment_anchor", "playback_state", "playback_event",
        "note", "bookmark", "flashcard", "study_plan",
        "marked_passage", "voice_memo", "planned_session", "timeline_item",
    ]

    /// Deletes rows left behind by picking a container folder (one whose audio
    /// lives in subfolders): `loadFolder` persists the row before the shallow
    /// track scan comes back empty, so the shelf shows a dead, coverless card.
    /// Deletion is gated three ways — the row must look empty on its own
    /// columns (no audio, no text origin, purely local), must be at least an
    /// hour old (an in-flight import may not have written its content yet),
    /// and must have zero rows in every content/user-data table above.
    /// Returns the number of rows deleted.
    private func pruneEmptyContainerRows(now: Date) async throws -> Int {
        let all = try await db.writer.read { db in
            try AudiobookRecord.fetchAll(db)
        }
        let candidateIDs = all.filter { book in
            book.sourceType != "audiobookshelf"
                && book.sourceRootID == nil
                && book.serverID == nil
                && (book.fileCount ?? 0) == 0
                && book.duration <= 0
                && book.textOrigin == nil
                && isOlderThanOneHour(book.addedAt, now: now)
        }.map(\.id)
        guard !candidateIDs.isEmpty else { return 0 }

        let probes = Self.junkRowContentProbes
        return try await db.writer.write { db in
            var deleted = 0
            for id in candidateIDs {
                // Probe table names are compile-time constants; only the id is
                // interpolated, and it goes through a bound argument.
                let hasContent = try probes.contains { table in
                    try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE audiobook_id = ?)",
                        arguments: [id]) ?? false
                }
                guard !hasContent else { continue }
                try db.execute(sql: "DELETE FROM audiobook WHERE id = ?", arguments: [id])
                deleted += 1
            }
            return deleted
        }
    }

    private func isOlderThanOneHour(_ addedAt: String, now: Date) -> Bool {
        guard let added = try? Date(addedAt, strategy: .iso8601) else {
            // Unparseable timestamps stay untouched: age is a safety gate, and
            // a row we can't date is a row we can't safely call abandoned.
            return false
        }
        return now.timeIntervalSince(added) > 3600
    }

    /// Audio rows already attempted this session, mirroring
    /// `enrichmentAttemptedIDs`: a book with no extractable artwork must not
    /// re-run AVAsset + image decoding on every shelf load.
    private static var coverEnrichmentAttemptedIDs: Set<String> = []

    /// Fills `coverArtPath` for local audio rows the scanner never enriched —
    /// direct folder/m4b opens, whose `persistAudiobook` path only consults
    /// EPUB covers. Artwork comes from the audio itself (embedded tag, then a
    /// sidecar image in the folder) via `coverData`, injected for tests;
    /// production passes `LibraryScanner.coverJPEGData(forBookURL:)`, which is
    /// `@concurrent` and keeps the extraction off the main actor.
    private func enrichCoverlessAudioBooks(
        coverData: @escaping @Sendable (URL) async -> Data?,
        coversDir: URL
    ) async throws -> Bool {
        let all = try await db.writer.read { db in
            try AudiobookRecord
                .filter(Column("is_available") == true)
                .fetchAll(db)
        }
        let attempted = Self.coverEnrichmentAttemptedIDs
        // Rooted rows are excluded: the Library rescan owns their covers and
        // re-reads artwork on every scan pass.
        let candidates = all.filter { book in
            book.sourceType != "audiobookshelf"
                && book.sourceRootID == nil
                && book.coverArtPath == nil
                && ((book.fileCount ?? 0) > 0 || book.duration > 0)
                && !attempted.contains(book.id)
        }
        guard !candidates.isEmpty else { return false }

        var updates: [AudiobookRecord] = []
        for book in candidates {
            Self.coverEnrichmentAttemptedIDs.insert(book.id)
            guard let bookURL = URL(string: book.id), bookURL.isFileURL else { continue }
            guard let data = await coverData(bookURL) else { continue }
            guard
                let path = LibraryCoverStore.writeCover(data, id: book.id, coversDir: coversDir)
            else { continue }
            var updated = book
            updated.coverArtPath = path
            updates.append(updated)
        }
        guard !updates.isEmpty else { return false }
        let pendingWrites = updates
        try await db.writer.write { db in
            for record in pendingWrites {
                var mutable = record
                try mutable.save(db)
            }
        }
        return true
    }

    // MARK: - Derived status

    /// Study progress, derived from `playback_state.last_position` vs the book's
    /// duration. No new storage.
    func studyStatus(for book: AudiobookRecord) throws -> StudyStatus {
        let lastPosition = try db.writer.read { db in
            try Double.fetchOne(
                db,
                sql: "SELECT last_position FROM playback_state WHERE audiobook_id = ?",
                arguments: [book.id])
        }
        guard let pos = lastPosition, pos > 0 else { return .notStarted }
        if book.duration > 0, pos >= book.duration * 0.98 { return .finished }
        return .inProgress
    }

    /// Processing state: aligned (real anchors beyond the 2 default seed anchors),
    /// narrated (a synthesised track), transcribed (transcription segments exist).
    /// A book may be several at once.
    func processingStatus(for book: AudiobookRecord) throws -> ProcessingStatus {
        try db.writer.read { db in
            var status: ProcessingStatus = []
            let anchorCount =
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM alignment_anchor WHERE audiobook_id = ?",
                    arguments: [book.id]) ?? 0
            if anchorCount > 2 { status.insert(.aligned) }
            let narratedCount =
                try Int.fetchOne(
                    db,
                    sql:
                        "SELECT COUNT(*) FROM track WHERE audiobook_id = ? AND narration_voice IS NOT NULL",
                    arguments: [book.id]) ?? 0
            if narratedCount > 0 { status.insert(.narrated) }
            let transcribedCount =
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM transcription_segment WHERE audiobook_id = ?",
                    arguments: [book.id]) ?? 0
            if transcribedCount > 0 { status.insert(.transcribed) }
            return status
        }
    }

    /// Study + processing status for many books in a bounded number of queries.
    nonisolated func statusMap(for bookIDs: [String]) throws -> [String: LibraryBookStatus] {
        let bookIDs = Array(Set(bookIDs)).sorted()
        guard !bookIDs.isEmpty else { return [:] }
        return try queryWriter.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT a.id AS id, a.duration AS duration, ps.last_position AS pos
                    FROM audiobook a
                    LEFT JOIN playback_state ps ON ps.audiobook_id = a.id
                    WHERE a.id IN \(sqlIn(bookIDs))
                    """,
                arguments: StatementArguments(bookIDs))
            let narrated = try idsWithRows(
                db, table: "track", bookIDs: bookIDs,
                extraPredicate: "AND narration_voice IS NOT NULL")
            let transcribed = try idsWithRows(
                db, table: "transcription_segment", bookIDs: bookIDs)
            let alignedCounts = try counts(
                db, table: "alignment_anchor", bookIDs: bookIDs)

            var result: [String: LibraryBookStatus] = [:]
            for row in rows {
                let id: String = row["id"]
                let duration: Double = row["duration"] ?? 0
                let position: Double? = row["pos"]
                let study: StudyStatus = {
                    guard let position, position > 0 else { return .notStarted }
                    if duration > 0, position >= duration * 0.98 { return .finished }
                    return .inProgress
                }()
                var processing: ProcessingStatus = []
                if (alignedCounts[id] ?? 0) > 2 { processing.insert(.aligned) }
                if narrated.contains(id) { processing.insert(.narrated) }
                if transcribed.contains(id) { processing.insert(.transcribed) }
                result[id] = LibraryBookStatus(study: study, processing: processing)
            }
            return result
        }
    }

    /// A collapsed card shows one representative row, but playback may have
    /// been recorded against a sibling edition's id — the same book opened
    /// through a different URL form. Fold each sibling's status into the
    /// visible book's: the furthest study state wins and processing flags
    /// union, so a book finished via direct open never shows Not Started on
    /// its Library card.
    nonisolated static func foldingSiblingStatuses(
        into statuses: [String: LibraryBookStatus],
        visibleIDs: [String],
        siblings: [String: [AudiobookRecord]]
    ) -> [String: LibraryBookStatus] {
        var result = statuses
        for id in visibleIDs {
            guard var folded = result[id] else { continue }
            for sibling in siblings[id] ?? [] {
                guard let siblingStatus = statuses[sibling.id] else { continue }
                folded.study = furthestStudyStatus(folded.study, siblingStatus.study)
                folded.processing.formUnion(siblingStatus.processing)
            }
            result[id] = folded
        }
        return result
    }

    private nonisolated static func furthestStudyStatus(_ a: StudyStatus, _ b: StudyStatus)
        -> StudyStatus
    {
        func rank(_ status: StudyStatus) -> Int {
            switch status {
            case .notStarted: 0
            case .inProgress: 1
            case .finished: 2
            }
        }
        return rank(a) >= rank(b) ? a : b
    }

    /// Folded status for the displayed (collapsed) books: hidden sibling
    /// editions' statuses merge onto each representative, so the status
    /// section a card lands in agrees with the badge it wears.
    private nonisolated func foldedStatusMap(
        for books: [AudiobookRecord]
    ) throws -> [String: LibraryBookStatus] {
        let siblings = try siblingEditionsMap(for: books)
        let ids = books.map(\.id)
        let siblingIDs = siblings.values.flatMap { $0.map(\.id) }
        return Self.foldingSiblingStatuses(
            into: try statusMap(for: ids + siblingIDs),
            visibleIDs: ids,
            siblings: siblings)
    }

    /// Resolves the folder URL to open this book, together with the library root
    /// whose security scope the caller must enter. This method is SIDE-EFFECT-FREE:
    /// it does NOT call `startAccessingSecurityScopedResource()` — the player layer
    /// owns that lifecycle (start before access, stop on close) so the scope is
    /// never leaked. See `LibraryOpenTarget` for the contract.
    ///
    /// A root-backed book whose root row is missing or whose bookmark no longer
    /// resolves is treated as unavailable and throws `LibraryError.unresolvableBook`
    /// (it must not silently fall through to an unscoped open).
    func urlForOpening(
        _ book: AudiobookRecord,
        resolveBookBookmark: (String) -> URL? = { LibraryAccess.resolveBookBookmark(for: $0) },
        restoreLastSelectionBookmark: () -> URL? = { Persistence().restoreBookmark() },
        isReadableWithoutScope: (URL) -> Bool = {
            FileManager.default.isReadableFile(atPath: $0.path)
        }
    ) throws -> LibraryOpenTarget {
        if let rootID = book.sourceRootID {
            guard let root = try LibraryRootDAO(db: db.writer).get(rootID),
                let resolved = LibraryAccess.resolveURL(from: root.bookmark)
            else {
                throw LibraryError.unresolvableBook(book.id)
            }
            let storedURL = URL(string: book.id)
            guard
                let childURL = LibraryAccess.resolveChildURL(
                    resolvedRoot: resolved.url,
                    relativePath: book.sourceRelativePath,
                    fallbackURL: storedURL,
                    rootDisplayName: root.displayName),
                childURL.isFileURL
            else {
                throw LibraryError.unresolvableBook(book.id)
            }
            if resolved.isStale, let refreshed = LibraryAccess.makeBookmark(for: resolved.url) {
                var updatedRoot = root
                updatedRoot.bookmark = refreshed
                try? LibraryRootDAO(db: db.writer).save(updatedRoot)
            }
            if book.sourceRelativePath == nil,
                let derivedRel = LibraryAccess.relativePath(of: childURL, from: resolved.url)
            {
                var updatedBook = book
                updatedBook.sourceRelativePath = derivedRel
                try? AudiobookDAO(db: db.writer).save(updatedBook)
            }
            return LibraryOpenTarget(url: childURL, scopedRoot: resolved.url)
        }
        guard let url = URL(string: book.id), url.isFileURL else {
            throw LibraryError.unresolvableBook(book.id)
        }
        // 1. Prefer the book's own Keychain security-scoped bookmark (saved when
        //    the book was picked directly from the file selector).
        if let bookmarkedURL = resolveBookBookmark(book.id) {
            return LibraryOpenTarget(url: bookmarkedURL, scopedRoot: nil)
        }
        // 2. If this book matches the single global last-opened bookmark (e.g.
        //    picked before per-book bookmarks existed), use its scoped URL and
        //    backfill the per-book bookmark so it survives switching books.
        if let lastURL = restoreLastSelectionBookmark(),
            lastURL.standardizedFileURL == url.standardizedFileURL
        {
            LibraryAccess.saveBookBookmark(for: lastURL, bookID: book.id)
            return LibraryOpenTarget(url: lastURL, scopedRoot: nil)
        }
        // 3. When a directly picked file (e.g. an .m4b) lives inside a registered
        //    Library root and isn't readable without a scope, borrow that root's
        //    security scope so opening from the Library page still works.
        if !isReadableWithoutScope(url),
            let coveringRoot = try coveringLibraryRoot(for: url)
        {
            return LibraryOpenTarget(url: url, scopedRoot: coveringRoot)
        }
        return LibraryOpenTarget(url: url, scopedRoot: nil)
    }

    /// Finds the deepest registered `library_root` whose resolved directory
    /// contains `targetURL`, refreshing stale root bookmarks along the way.
    private func coveringLibraryRoot(for targetURL: URL) throws -> URL? {
        let roots = try LibraryRootDAO(db: db.writer).all()
        var bestMatch: (url: URL, depth: Int)?
        for root in roots {
            guard !root.bookmark.isEmpty,
                let resolved = LibraryAccess.resolveURL(from: root.bookmark)
            else { continue }
            if resolved.isStale, let refreshed = LibraryAccess.makeBookmark(for: resolved.url) {
                var updatedRoot = root
                updatedRoot.bookmark = refreshed
                try? LibraryRootDAO(db: db.writer).save(updatedRoot)
            }
            guard Self.isDescendant(targetURL, of: resolved.url) else { continue }
            let depth = resolved.url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.count
            if bestMatch == nil || depth > bestMatch!.depth {
                bestMatch = (resolved.url, depth)
            }
        }
        return bestMatch?.url
    }

    private static func isDescendant(_ child: URL, of ancestor: URL) -> Bool {
        let childComponents = child.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let ancestorComponents = ancestor.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard childComponents.count >= ancestorComponents.count else { return false }
        return Array(childComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    // MARK: - Private grouping helpers

    /// Groups `books` by `key`, sorts sections by that key, and derives each
    /// section's display title from the first book in the group.
    private nonisolated func grouped(
        _ books: [AudiobookRecord],
        key: (AudiobookRecord) -> String,
        title: (AudiobookRecord) -> String
    ) -> [LibrarySection] {
        let groups = Dictionary(grouping: books, by: key)
        return groups.keys.sorted().map { k in
            let items = groups[k]!.sorted { $0.title < $1.title }
            return LibrarySection(title: title(items[0]), books: items)
        }
    }

    private nonisolated func editionGroupKey(_ book: AudiobookRecord) -> String {
        if let editionGroupID = book.editionGroupID,
            !editionGroupID.isEmpty,
            !book.editionGroupOptOut
        {
            return "edition:\(editionGroupID)"
        }
        return "book:\(book.id)"
    }

    private nonisolated func collapseEditionGroups(_ books: [AudiobookRecord]) -> [AudiobookRecord]
    {
        let grouped = Dictionary(grouping: books, by: editionGroupKey)

        return grouped.values.map { editions in
            var representative = editions.sorted(by: editionSort).first!
            if representative.coverArtPath == nil {
                representative.coverArtPath = editions.compactMap(\.coverArtPath).first
            }
            if representative.author == nil {
                representative.author = editions.compactMap(\.author).first
            }
            if representative.authorSort == nil {
                representative.authorSort = editions.compactMap(\.authorSort).first
            }
            return representative
        }
        .sorted { $0.addedAt > $1.addedAt }
    }

    private nonisolated func editionSort(_ lhs: AudiobookRecord, _ rhs: AudiobookRecord) -> Bool {
        if lhs.isAvailable != rhs.isAvailable { return lhs.isAvailable && !rhs.isAvailable }
        // A root-backed row is scanner-managed: tag-derived title, extracted
        // cover, availability tracking, and a security scope for opening. It
        // should front the card over a raw direct-open duplicate.
        let lhsRooted = lhs.sourceRootID != nil
        let rhsRooted = rhs.sourceRootID != nil
        if lhsRooted != rhsRooted { return lhsRooted && !rhsRooted }
        let lhsHasAudio = (lhs.fileCount ?? 0) > 0 || lhs.duration > 0
        let rhsHasAudio = (rhs.fileCount ?? 0) > 0 || rhs.duration > 0
        if lhsHasAudio != rhsHasAudio { return lhsHasAudio && !rhsHasAudio }
        if lhs.duration != rhs.duration { return lhs.duration > rhs.duration }
        return lhs.addedAt > rhs.addedAt
    }

    private nonisolated func editionDisplaySort(_ lhs: AudiobookRecord, _ rhs: AudiobookRecord)
        -> Bool
    {
        let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
        if titleOrder != .orderedSame {
            return titleOrder == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    /// Groups books by each decoded topic tag; a book with multiple topics appears
    /// in multiple sections.
    private nonisolated func groupedByTopic(_ books: [AudiobookRecord]) -> [LibrarySection] {
        var byTopic: [String: [AudiobookRecord]] = [:]
        for book in books {
            for topic in decodeTopics(book.topicsJSON) {
                byTopic[topic, default: []].append(book)
            }
        }
        return byTopic.keys.sorted().map { topic in
            LibrarySection(
                title: topic, books: byTopic[topic]!.sorted { $0.title < $1.title })
        }
    }

    /// Decodes a JSON array of topic strings from `json`. Returns `[]` on any failure.
    private nonisolated func decodeTopics(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
            let topics = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return topics
    }

    /// Returns the parent folder name from the book's `id` URL for grouping by folder.
    private nonisolated func rootKey(for book: AudiobookRecord) -> String {
        URL(string: book.id)?.deletingLastPathComponent().lastPathComponent ?? "Other"
    }

    private nonisolated func studyStatusSections(
        _ books: [AudiobookRecord], statuses: [String: LibraryBookStatus]? = nil
    ) throws -> [LibrarySection] {
        let statuses = try statuses ?? foldedStatusMap(for: books)
        var inProgress: [AudiobookRecord] = []
        var finished: [AudiobookRecord] = []
        var notStarted: [AudiobookRecord] = []
        for book in books {
            switch statuses[book.id]?.study ?? .notStarted {
            case .inProgress: inProgress.append(book)
            case .finished: finished.append(book)
            case .notStarted: notStarted.append(book)
            }
        }
        func section(_ title: String, _ items: [AudiobookRecord]) -> LibrarySection? {
            items.isEmpty
                ? nil : LibrarySection(title: title, books: items.sorted { $0.title < $1.title })
        }
        return [
            section("In Progress", inProgress), section("Finished", finished),
            section("Not Started", notStarted),
        ].compactMap { $0 }
    }

    private nonisolated func processingStatusSections(
        _ books: [AudiobookRecord], statuses: [String: LibraryBookStatus]? = nil
    ) throws -> [LibrarySection] {
        let statuses = try statuses ?? foldedStatusMap(for: books)
        var aligned: [AudiobookRecord] = []
        var narrated: [AudiobookRecord] = []
        var transcribed: [AudiobookRecord] = []
        var notProcessed: [AudiobookRecord] = []
        for book in books {
            let s = statuses[book.id]?.processing ?? []
            if s.contains(.aligned) { aligned.append(book) }
            if s.contains(.narrated) { narrated.append(book) }
            if s.contains(.transcribed) { transcribed.append(book) }
            if s.isEmpty { notProcessed.append(book) }
        }
        func section(_ title: String, _ items: [AudiobookRecord]) -> LibrarySection? {
            items.isEmpty
                ? nil : LibrarySection(title: title, books: items.sorted { $0.title < $1.title })
        }
        return [
            section("Aligned", aligned), section("Narrated", narrated),
            section("Transcribed", transcribed), section("Not Processed", notProcessed),
        ].compactMap { $0 }
    }

    private nonisolated func sqlIn(_ ids: [String]) -> String {
        "(" + Array(repeating: "?", count: ids.count).joined(separator: ",") + ")"
    }

    private nonisolated func idsWithRows(
        _ db: Database,
        table: String,
        bookIDs: [String],
        extraPredicate: String = ""
    ) throws -> Set<String> {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT audiobook_id AS id
                FROM \(table)
                WHERE audiobook_id IN \(sqlIn(bookIDs)) \(extraPredicate)
                """,
            arguments: StatementArguments(bookIDs))
        return Set(
            rows.map { row in
                let id: String = row["id"]
                return id
            })
    }

    private nonisolated func counts(_ db: Database, table: String, bookIDs: [String]) throws
        -> [String: Int]
    {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT audiobook_id AS id, COUNT(*) AS count
                FROM \(table)
                WHERE audiobook_id IN \(sqlIn(bookIDs))
                GROUP BY audiobook_id
                """,
            arguments: StatementArguments(bookIDs))
        return Dictionary(
            uniqueKeysWithValues: rows.map { row in
                let id: String = row["id"]
                let count: Int = row["count"]
                return (id, count)
            })
    }
}
