// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import os.log

// MARK: - PlayerLoadingCoordinator

/// Orchestrates folder and track loading: playlist enumeration, multi-M4B
/// aggregation, non-M4B multi-file timeline ingestion, last-track restore,
/// manifest migration, EPUB auto-import kickoff, and per-track preparation.
/// Extracted from PlayerModel to keep it focused on playback orchestration.
final class PlayerLoadingCoordinator {

    // MARK: - Dependencies (set by PlayerModel)

    @ObservationIgnored var state: PlaybackState?
    @ObservationIgnored var audioEngine: AudioEngine?
    @ObservationIgnored var playbackController: PlaybackController?
    @ObservationIgnored var playlistManager: PlaylistManager?
    @ObservationIgnored var persistence: Persistence?
    @ObservationIgnored var timelinePersistence: PlayerTimelinePersistenceService?
    /// The in-flight no-audio document import (EPUB blocks). `startNarrationPlayback`
    /// awaits this so a freshly opened book isn't read before its blocks exist.
    @ObservationIgnored var documentImportTask: Task<Void, Never>?
    @ObservationIgnored var bookSettingsOverrideStore: BookSettingsOverrideStore?
    @ObservationIgnored var securityScope: SecurityScopeManager?
    @ObservationIgnored var artworkCoordinator: BookmarkArtworkCoordinator?
    @ObservationIgnored var bookmarkStore: BookmarkStore?
    @ObservationIgnored var progressPresenter: PlaybackProgressPresenter?
    @ObservationIgnored var chapterLoadingCoordinator: ChapterLoadingCoordinator?
    @ObservationIgnored var watchSyncManager: WatchSyncManager?
    @ObservationIgnored var transcriptService: TranscriptService?
    @ObservationIgnored var nowPlayingController: NowPlayingController?
    @ObservationIgnored var deepLinkHandler: DeepLinkHandler?

    private var pendingArtworkTask: Task<Void, Never>?
    private var chapterIngestionTask: Task<Void, Never>?
    private var postLoadTask: Task<Void, Never>?
    private var transcriptLoadingTask: Task<Void, Never>?
    private var documentImportGeneration = 0
    private var autoplayGeneration = 0
    private var autoplayAllowed = true

    /// Value providers for properties owned by PlayerModel.
    @ObservationIgnored var databaseServiceProvider: (() -> DatabaseService?)?
    @ObservationIgnored var resolvedVolumeBoostEnabledProvider: (() -> Bool)?
    @ObservationIgnored var defaultPlaybackSpeedProvider: (() -> Float)?

    /// Callbacks for PlayerModel-specific behavior.
    @ObservationIgnored var onConfigureRemoteCommands: (() -> Void)?
    @ObservationIgnored var onPersistSelection: ((URL) -> Void)?
    @ObservationIgnored var onRestoreBookState: (() -> Void)?
    /// Resets the player-level bookmark-check timestamp, used to avoid
    /// stale state bleeding across track boundaries.
    @ObservationIgnored var onResetBookmarkCheckSecond: (() -> Void)?
    @ObservationIgnored var onConfigureContinuousAlignment: (() -> Void)?
    @ObservationIgnored var onPendingLocalRestoreFinished: (() -> Void)?
    @ObservationIgnored var onPendingRemoteRestoreFinished: (() -> Void)?
    @ObservationIgnored var canApplyPendingBookTimeSeek: (() -> Bool)?
    @ObservationIgnored var onTrackConfigured: (() -> Void)?
    @ObservationIgnored var savesTrackSelectionSeparately: (() -> Bool)?
    @ObservationIgnored var canSavePlaybackProgress: (() -> Bool)?
    @ObservationIgnored var onSaveBookProgress:
        ((String, String, TimeInterval, URL?, ResumeCheckpoint.Reason) -> Void)?
    @ObservationIgnored var onSavedPlaybackProgress: (() -> Void)?
    @ObservationIgnored var onPlaybackQueueMutation: (() -> Void)?

    // MARK: - Folder loading

    /// Loads a folder or single audio file as the active playlist. If the URL is a
    /// directory, all supported audio files are enumerated and sorted; if a single
    /// file, it becomes the sole track. Stops any current playback first.
    /// - Parameters:
    ///   - url: The folder or file URL to load.
    ///   - autoplay: Whether to automatically begin playback after loading. Defaults to `true`.
    func loadFolder(_ url: URL, autoplay: Bool = true, persistBookmark: Bool = true) {
        guard let state, let playbackController, let playlistManager, let persistence,
            let timelinePersistence, let bookSettingsOverrideStore, let bookmarkStore
        else { return }

        if autoplay {
            allowAutoplay()
        } else {
            suppressAutoplay()
        }

        // ── Save the *current* book's progress before it gets overwritten ──
        // stop() zeroes audioEngine.currentTime, and state.folderURL is about to
        // change to the new book's key.  Capture both now so the old book's
        // last-known-good position is persisted under the correct folder key.
        if let oldBookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex),
            let audioEngine, audioEngine.isItemLoaded,
            canSavePlaybackProgress?() != false
        {
            let oldTrackId = state.tracks[state.currentIndex].id
            let oldTime = state.bookTime(forCurrentTrackOffset: audioEngine.currentTime)
            if let onSaveBookProgress {
                onSaveBookProgress(
                    oldBookURL.absoluteString, oldTrackId, oldTime,
                    state.persistenceFolderURL, .bookSwitch)
            } else {
                persistence.saveBookProgress(
                    for: oldBookURL.absoluteString, trackId: oldTrackId, time: oldTime,
                    folderURL: state.persistenceFolderURL)
            }
            onSavedPlaybackProgress?()
        }

        playbackController.stop()
        state.durationSeconds = nil
        timelinePersistence.cancelPendingIngestion()
        chapterIngestionTask?.cancel()
        chapterIngestionTask = nil
        postLoadTask?.cancel()
        postLoadTask = nil
        transcriptLoadingTask?.cancel()
        transcriptLoadingTask = nil
        documentImportTask?.cancel()
        documentImportTask = nil
        documentImportGeneration &+= 1
        let currentDocumentImportGeneration = documentImportGeneration
        clearBookAggregationState(state)
        bookmarkStore.bookmarks = []

        // Start security-scoped access for the entire folder loading flow.
        // Must stay alive through async EPUB import, which runs after this method returns.
        // Uses the document picker's exact URL — security scope is tied to this URL.
        securityScope?.startSelection(url: url)
        let pickedIsDirectory =
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if !pickedIsDirectory {
            // A picked file may need its parent scope before sibling scans
            // can find companion audio, EPUB, PDF, or playlist files.
            securityScope?.startParent(url: url.deletingLastPathComponent())
        }

        let trackSelection = loadTracksAndDetectDirectory(
            url: url, state: state, playlistManager: playlistManager)
        let isDir = trackSelection.isDirectory

        // Keep the filesystem container separate from persistent book identity.
        // A directly selected M4B is one book, while companion discovery still
        // needs its parent directory.
        var previousSourceDocumentURL: URL?
        if isDir {
            state.folderURL = url
            state.bookIdentityURL = url
            state.sourceDocumentURL = nil
            // Opening a folder grants recursive access via the selection scope,
            // so no separate parent scope is needed; release any held from a
            // previous single-file open.
            securityScope?.stopParent()
        } else {
            let parentDir = url.deletingLastPathComponent()
            previousSourceDocumentURL = BookPreferencesService.sourceDocumentURL(
                for: parentDir.absoluteString)
            state.folderURL = parentDir
            state.bookIdentityURL = url.pathExtension.lowercased() == "m4b" ? url : parentDir
            state.sourceDocumentURL = PlaylistManager.isDocumentFile(url) ? url : nil
            if state.sourceDocumentURL != nil {
                BookPreferencesService.saveSourceDocumentURL(
                    url, for: parentDir.absoluteString)
            }
        }
        let canonicalBookURL = state.activeBookURL ?? url

        if !isDir,
            url.pathExtension.lowercased() == "m4b",
            let selectedTrack = state.tracks.first
        {
            // Only track-attributable UserDefaults state is migrated. Historical
            // SQL rows keyed to the parent may combine multiple sibling books,
            // so they remain attached to the explicit folder playlist instead
            // of being guessed onto whichever M4B was opened first.
            persistence.migrateLegacyM4BStateIfNeeded(
                from: state.folderURL ?? url.deletingLastPathComponent(),
                to: canonicalBookURL,
                selectedTrackID: selectedTrack.id)
        }

        // A no-audio book (e.g. a study EPUB) must not inherit the previously
        // open book's chapters / artwork / transcript / duration: prepareToPlay —
        // which resets that per-book state — never runs without a track. Clear it
        // up front, before the AudiobookRecord is persisted, so the record's
        // duration is 0 rather than the previous book's.
        if state.tracks.isEmpty {
            clearPerBookState(state)
        }

        // Load per-book settings overrides
        bookSettingsOverrideStore.loadOverrides(for: url.absoluteString)
        playbackController.setVolumeBoost(enabled: resolvedVolumeBoostEnabledProvider?() ?? false)

        // Persist to SQL after tracks are loaded so the DB has accurate track data.
        // Folder playlists and directly opened documents keep their established
        // folder identity; a directly opened M4B uses its file URL so unrelated
        // sibling books cannot overwrite its progress or chapter rows.
        // Exception: a picked folder with no tracks and no study document is a
        // container whose books live in subfolders (the track scan is shallow).
        // Persisting it would create a dead, coverless Library card, so no row
        // is written — the auto-import below is gated by the same shallow scan.
        if !Self.isContainerFolderPick(
            url: url, isDirectory: isDir, hasTracks: !state.tracks.isEmpty)
        {
            timelinePersistence.persistAudiobookToSQL(
                folderURL: canonicalBookURL, tracks: state.tracks, duration: state.durationSeconds
            )
        }

        // Ingest chapter metadata (M4B aggregation or multi-track chapter parsing).
        ingestChapterMetadata(
            folderURL: canonicalBookURL, state: state, timelinePersistence: timelinePersistence)

        // Restore last track position or start from the beginning.
        restoreTrackPosition(
            bookURL: canonicalBookURL, state: state, persistence: persistence,
            autoplay: autoplay, preferredTrackURL: trackSelection.preferredTrackURL)

        if let db = databaseServiceProvider?() {
            bookmarkStore.configureSQLPersistence(database: db)
        }
        // Restoring book state is independent of storing a picker permission.
        // Library roots already provide permission and still need restoration.
        // Run this before migrateManifestIfNeeded so a newly written manifest
        // receives only the active book's bookmarks, never stale state from a
        // previously loaded book.
        onRestoreBookState?()

        // Migrate per-folder UserDefaults state into .echoplaylist.json if needed.
        migrateManifestIfNeeded(
            isDir: isDir || trackSelection.preferredTrackURL != nil,
            folderURL: state.folderURL ?? url,
            state: state, persistence: persistence,
            bookmarkStore: bookmarkStore)

        if persistBookmark {
            onPersistSelection?(url)
        }

        // Post-load hooks: SQL bookmarks and companion-document auto-import.
        // File-backed books keep their file identity while the scanners inspect
        // the parent directory for companion EPUB/PDF material.
        guard let db = databaseServiceProvider?() else { return }
        onConfigureContinuousAlignment?()

        // No-audio book (e.g. a standalone study EPUB): the track-gated
        // auto-import in performPostLoadTasks is never reached without a track to
        // play, so drive the document import directly here — on first open and on
        // every reopen (idempotent once blocks exist).
        if state.tracks.isEmpty {
            importDocumentForAudiolessBook(
                pickedURL: url, isDirectory: isDir, folderURL: state.folderURL ?? url,
                previousSourceDocumentURL: previousSourceDocumentURL,
                generation: currentDocumentImportGeneration,
                state: state, db: db)
        }
    }

    /// Whether a pick is a container folder — a directory that yielded no
    /// tracks (the track scan is shallow) and directly holds no study
    /// document. Such a pick must not persist an audiobook row: the row would
    /// render as a dead, coverless Library card beside the real per-subfolder
    /// books. Internal for tests.
    static func isContainerFolderPick(url: URL, isDirectory: Bool, hasTracks: Bool) -> Bool {
        isDirectory && !hasTracks && !folderContainsStudyDocument(url)
    }

    /// Shallow check backing the container-pick gate: does the picked folder
    /// directly hold a study document? Deliberately non-recursive, matching
    /// `PlaylistManager.loadTracks` and the audio-less document import, so the
    /// gate and the loaders agree on what a folder pick can open.
    private static func folderContainsStudyDocument(_ folder: URL) -> Bool {
        let contents =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return contents.contains { PlaylistManager.isDocumentFile($0) }
    }

    /// Clears per-book derived state that `prepareToPlay` normally owns. An
    /// audio-less book has no track, so `prepareToPlay` never runs — without this
    /// the book would inherit the previously open book's chapters, artwork,
    /// transcript, duration, and multi-M4B aggregation.
    private func clearPerBookState(_ state: PlaybackState) {
        state.chapters = []
        state.currentChapterIndex = nil
        clearBookAggregationState(state)
        state.durationSeconds = nil
        state.thumbnailImage = nil
        state.sourceCoverSignature = nil
        artworkCoordinator?.invalidateCache()
        state.transcription = []
        state.enhancedTranscription = []
    }

    /// Clears playlist-wide timing derived from a previous load before the new
    /// selection reaches track preparation. Without this, a single M4B can
    /// temporarily inherit the prior folder's multi-volume duration and ticks.
    private func clearBookAggregationState(_ state: PlaybackState) {
        state.absProgressTrust.beginLoad()
        state.absRestoreComplete = false
        state.m4bBooks = []
        state.aggregatedChapters = []
        state.totalBookDuration = 0
        state.bookTimeIndex = .empty
        state.pendingBookTimeSeek = nil
        state.pendingBookTimeSeekSuppressesProgressPush = false
        state.pendingAggregatedChapter = nil
    }

    /// Imports an EPUB for a book that has no audio tracks. The normal auto-import
    /// lives inside the track-gated post-load path, which a no-audio book never
    /// reaches. Uses `chapters: []` + `duration: nil` so blocks map by spine index
    /// (a standalone book's spine items are its chapters — see `EPUBImportService`),
    /// and bumps `documentIngestionTrigger` so the reader and narration nudge
    /// appear without playback churn driving the re-render.
    ///
    /// When the user opened an EPUB/PDF/text *file* directly, the picked file is
    /// imported using its own security scope, rather than enumerating the parent
    /// folder — a document-picker file grant does not extend to its parent
    /// directory, so a
    /// parent scan would be denied. `audiobookID` stays the normalised folder so
    /// the reader and narration (which key off `folderURL`) find the blocks.
    private func importDocumentForAudiolessBook(
        pickedURL: URL,
        isDirectory: Bool,
        folderURL: URL,
        previousSourceDocumentURL: URL?,
        generation: Int,
        state: PlaybackState,
        db: DatabaseService
    ) {
        let audiobookID = folderURL.absoluteString
        let ext = pickedURL.pathExtension.lowercased()
        let importedEPUBFile = !isDirectory && ext == "epub"
        let importedTextFile = !isDirectory && ["md", "markdown", "txt", "text"].contains(ext)
        let importedPDFFile = !isDirectory && ext == "pdf"
        documentImportTask = Task { @MainActor in
            if let artworkURL = self.epubArtworkURL(
                pickedURL: pickedURL, isDirectory: isDirectory, folderURL: folderURL)
            {
                let image = await ArtworkCache.epubCoverImage(for: artworkURL)
                guard
                    self.isCurrentDocumentImport(
                        generation: generation,
                        pickedURL: pickedURL,
                        isDirectory: isDirectory,
                        folderURL: folderURL,
                        state: state)
                else { return }
                if let image {
                    self.artworkCoordinator?.applyBaseArtwork(image)
                }
            }

            let didImport: Bool
            if importedEPUBFile {
                didImport = await EPUBAutoImportScanner.importEPUBFile(
                    epubURL: pickedURL, audiobookID: audiobookID, databaseService: db,
                    chapters: [], duration: nil, force: false)
            } else if importedTextFile {
                didImport = await TextAutoImportScanner.importTextFile(
                    textURL: pickedURL, audiobookID: audiobookID, databaseService: db, force: false)
            } else if importedPDFFile {
                didImport = await PDFAutoImportScanner.importPDFFile(
                    pdfURL: pickedURL, audiobookID: audiobookID, databaseService: db,
                    chapters: [], duration: nil, force: false)
            } else {
                let didImportEPUB = await EPUBAutoImportScanner.scanAndImportIfNeeded(
                    folderURL: folderURL, databaseService: db, chapters: [], duration: nil)
                guard
                    self.isCurrentDocumentImport(
                        generation: generation,
                        pickedURL: pickedURL,
                        isDirectory: isDirectory,
                        folderURL: folderURL,
                        state: state)
                else { return }
                if didImportEPUB {
                    didImport = true
                } else {
                    didImport = await PDFAutoImportScanner.scanAndImportIfNeeded(
                        folderURL: folderURL, databaseService: db, chapters: [], duration: nil)
                }
            }
            guard
                self.isCurrentDocumentImport(
                    generation: generation,
                    pickedURL: pickedURL,
                    isDirectory: isDirectory,
                    folderURL: folderURL,
                    state: state)
            else { return }
            // Title the book only when it genuinely has a document — import
            // succeeded, or blocks already exist from a prior open. Otherwise
            // leave restoreTrackPosition's "no audio files found" placeholder so a
            // transient folder-read failure isn't mislabelled as a valid book.
            let hasDocument =
                didImport || (self.timelinePersistence?.hasEPUB(for: audiobookID) ?? false)
            if hasDocument {
                let resolvedTitle = Self.audiolessDocumentDisplayTitle(
                    sourceURL: pickedURL,
                    previousSourceDocumentURL: previousSourceDocumentURL,
                    audiobookID: audiobookID,
                    db: db)
                state.currentTitle = resolvedTitle
                Self.persistStandalonePDFTitleIfPlaceholder(
                    resolvedTitle,
                    sourceURL: pickedURL,
                    previousSourceDocumentURL: previousSourceDocumentURL,
                    audiobookID: audiobookID,
                    db: db)
            }
            state.documentIngestionTrigger += 1
        }
    }

    private func isCurrentDocumentImport(
        generation: Int,
        pickedURL: URL,
        isDirectory: Bool,
        folderURL: URL,
        state: PlaybackState
    ) -> Bool {
        !Task.isCancelled
            && Self.documentImportMatchesActiveBook(
                generation: generation,
                currentGeneration: documentImportGeneration,
                pickedURL: pickedURL,
                isDirectory: isDirectory,
                folderURL: folderURL,
                currentFolderURL: state.folderURL,
                currentSourceDocumentURL: state.sourceDocumentURL)
    }

    static func documentImportMatchesActiveBook(
        generation: Int,
        currentGeneration: Int,
        pickedURL: URL,
        isDirectory: Bool,
        folderURL: URL,
        currentFolderURL: URL?,
        currentSourceDocumentURL: URL?
    ) -> Bool {
        guard generation == currentGeneration,
            currentFolderURL?.standardizedFileURL == folderURL.standardizedFileURL
        else { return false }
        if isDirectory { return currentSourceDocumentURL == nil }
        return currentSourceDocumentURL?.standardizedFileURL == pickedURL.standardizedFileURL
    }

    static func audiolessDocumentDisplayTitle(
        sourceURL: URL,
        previousSourceDocumentURL: URL? = nil,
        audiobookID: String,
        db: DatabaseService
    ) -> String {
        let persistedTitle = (try? AudiobookDAO(db: db.writer).get(audiobookID)?.title)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let persistedTitle, !persistedTitle.isEmpty {
            let parentPlaceholder =
                sourceURL.deletingLastPathComponent().deletingPathExtension().lastPathComponent
            let previousDocumentPlaceholder =
                previousSourceDocumentURL?.deletingPathExtension().lastPathComponent
            if !PlaylistManager.isDocumentFile(sourceURL)
                || (persistedTitle.localizedStandardCompare(parentPlaceholder) != .orderedSame
                    && previousDocumentPlaceholder.map {
                        persistedTitle.localizedStandardCompare($0) != .orderedSame
                    } ?? true)
            {
                return persistedTitle
            }
        }
        return sourceURL.deletingPathExtension().lastPathComponent
    }

    static func persistStandalonePDFTitleIfPlaceholder(
        _ resolvedTitle: String,
        sourceURL: URL,
        previousSourceDocumentURL: URL? = nil,
        audiobookID: String,
        db: DatabaseService
    ) {
        guard sourceURL.pathExtension.localizedCaseInsensitiveCompare("pdf") == .orderedSame,
            let existing = try? AudiobookDAO(db: db.writer).get(audiobookID)
        else { return }
        var record = existing
        let parentPlaceholder =
            sourceURL.deletingLastPathComponent().deletingPathExtension().lastPathComponent
        let previousDocumentPlaceholder =
            previousSourceDocumentURL?.deletingPathExtension().lastPathComponent
        let replacesKnownFallback =
            record.title.localizedStandardCompare(parentPlaceholder) == .orderedSame
            || previousDocumentPlaceholder.map {
                record.title.localizedStandardCompare($0) == .orderedSame
            } == true
        guard replacesKnownFallback else {
            return
        }
        record.title = resolvedTitle
        try? AudiobookDAO(db: db.writer).save(record)
    }

    private func epubArtworkURL(pickedURL: URL, isDirectory: Bool, folderURL: URL) -> URL? {
        if !isDirectory && pickedURL.pathExtension.lowercased() == "epub" {
            return pickedURL
        }
        guard isDirectory else { return nil }
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles
            )) ?? []
        return urls.first { $0.pathExtension.lowercased() == "epub" }
    }

    // MARK: - loadFolder helpers

    /// Loads tracks from a folder or single file, returning how the playlist was resolved.
    private func loadTracksAndDetectDirectory(
        url: URL, state: PlaybackState, playlistManager: PlaylistManager
    ) -> PlaylistSelectionResolver.Result {
        let result = PlaylistSelectionResolver.resolve(url: url) { folderURL in
            playlistManager.loadTracks(from: folderURL)
        }
        state.tracks = result.tracks
        return result
    }

    /// Ingests chapter metadata: multi-M4B aggregation or per-track chapter parsing.
    private func ingestChapterMetadata(
        folderURL: URL, state: PlaybackState, timelinePersistence: PlayerTimelinePersistenceService
    ) {
        let m4bTrackCount = state.tracks.filter { $0.url.pathExtension.lowercased() == "m4b" }.count
        if m4bTrackCount >= 2 {
            ingestMultiM4BChapters(
                folderURL: folderURL, state: state, timelinePersistence: timelinePersistence)
        } else if state.tracks.count > 1 {
            ingestMultiTrackChapters(
                folderURL: folderURL, tracks: state.tracks, state: state,
                timelinePersistence: timelinePersistence)
        }
    }

    private func ingestMultiM4BChapters(
        folderURL: URL, state: PlaybackState, timelinePersistence: PlayerTimelinePersistenceService
    ) {
        let expectedTrackURLs = state.tracks.map(\.url)
        chapterIngestionTask = Task { [weak self] in
            guard let self else { return }
            guard let parsed = await M4BParser.parseFolder(folderURL) else { return }
            guard !Task.isCancelled,
                state.activeBookURL == folderURL,
                state.tracks.map(\.url) == expectedTrackURLs
            else { return }
            state.m4bBooks = parsed.books
            state.aggregatedChapters = parsed.aggregatedChapters
            state.totalBookDuration = parsed.totalDuration
            state.bookTimeIndex = PlaybackBookTimeIndex(
                tracks: parsed.books.compactMap { book in
                    guard let trackIndex = state.tracks.firstIndex(where: { $0.url == book.url })
                    else {
                        return nil
                    }
                    return PlaybackBookTimeIndex.TrackTime(
                        trackID: state.tracks[trackIndex].id,
                        trackURL: book.url,
                        trackIndex: trackIndex,
                        startTime: book.cumulativeStartOffset,
                        duration: book.duration)
                })
            applyPendingBookTimeSeekIfPossible(state: state)

            let chapters = parsed.aggregatedChapters.map { agg in
                Chapter(
                    index: agg.chapterIndex, title: agg.chapterTitle,
                    startSeconds: agg.startSeconds, endSeconds: agg.endSeconds, isEnabled: true)
            }
            let audioURL = parsed.books.first?.url ?? folderURL
            if let db = timelinePersistence.databaseService {
                TimelineIngestionService.persistChapters(
                    db: db, audiobookID: folderURL.absoluteString, chapters: chapters)
                TimelineIngestionService.updateAudiobookDuration(
                    db: db, audiobookID: folderURL.absoluteString, duration: parsed.totalDuration)
            }
            await timelinePersistence.ingestTimelineItems(
                audiobookID: folderURL.absoluteString, audioURL: audioURL, chapters: chapters,
                transcription: state.transcription,
                enhancedTranscription: state.enhancedTranscription, folderURL: folderURL
            )
        }
    }

    private func ingestMultiTrackChapters(
        folderURL: URL, tracks: [Track], state: PlaybackState,
        timelinePersistence: PlayerTimelinePersistenceService
    ) {
        let expectedTrackURLs = tracks.map(\.url)
        chapterIngestionTask = Task { [weak self] in
            guard let self else { return }
            var allChapters: [Chapter] = []
            var durations: [TimeInterval] = []
            for track in tracks {
                guard !Task.isCancelled else { return }
                let asset = AVURLAsset(url: track.url)
                let parsed = await ChapterService.parseChapters(from: asset)
                let loadedDuration = (try? await asset.load(.duration))?.seconds ?? 0
                let duration = loadedDuration.isFinite ? loadedDuration : 0
                durations.append(duration)
                if parsed.count >= 2 {
                    for ch in parsed {
                        allChapters.append(
                            Chapter(
                                index: allChapters.count, title: ch.title,
                                startSeconds: ch.startSeconds, endSeconds: ch.endSeconds,
                                isEnabled: ch.isEnabled))
                    }
                } else {
                    allChapters.append(
                        Chapter(
                            index: allChapters.count, title: track.title, startSeconds: 0,
                            endSeconds: duration.isFinite ? duration : 0, isEnabled: true))
                }
            }
            guard !Task.isCancelled,
                state.activeBookURL == folderURL,
                state.tracks.map(\.url) == expectedTrackURLs,
                !allChapters.isEmpty,
                !tracks.isEmpty
            else { return }
            state.bookTimeIndex = PlaybackBookTimeIndex(
                orderedTracks: zip(tracks, durations).map { ($0.0, $0.1) })
            applyPendingBookTimeSeekIfPossible(state: state)
            if let db = timelinePersistence.databaseService {
                TimelineIngestionService.persistChapters(
                    db: db, audiobookID: folderURL.absoluteString, chapters: allChapters)
                TimelineIngestionService.updateAudiobookDuration(
                    db: db, audiobookID: folderURL.absoluteString, duration: durations.reduce(0, +))
            }
            await timelinePersistence.ingestTimelineItems(
                audiobookID: folderURL.absoluteString, audioURL: tracks[0].url,
                chapters: allChapters,
                transcription: state.transcription,
                enhancedTranscription: state.enhancedTranscription, folderURL: folderURL
            )
        }
    }

    private func applyPendingBookTimeSeekIfPossible(state: PlaybackState) {
        guard let pending = state.pendingBookTimeSeek,
            state.tracks.indices.contains(state.currentIndex),
            let resolved = state.bookTimeIndex.resolve(bookTime: pending)
        else { return }

        guard canApplyPendingBookTimeSeek?() != false else { return }

        if resolved.trackID != state.tracks[state.currentIndex].id {
            prepareToPlay(index: resolved.trackIndex, autoplay: state.isPlaying)
            return
        }

        guard let audioEngine, audioEngine.isItemLoaded else { return }
        let wasRemote = state.pendingBookTimeSeekSuppressesProgressPush
        state.pendingBookTimeSeek = nil
        state.pendingBookTimeSeekSuppressesProgressPush = false
        state.isManualSeeking = true
        audioEngine.seek(to: resolved.offset) { [weak self] succeeded in
            if succeeded { state.absProgressTrust.acceptPosition() }
            state.isManualSeeking = false
            self?.chapterLoadingCoordinator?.updateCurrentChapterFromPlayerTime()
            self?.progressPresenter?.updateElapsedTime()
            self?.progressPresenter?.updateProgress()
            if state.isPlaying {
                self?.audioEngine?.playImmediately(atRate: self?.playbackController?.speed ?? 1.0)
                self?.playbackController?.applySpeedToCurrentItem()
            }
            if wasRemote {
                self?.onPendingRemoteRestoreFinished?()
            } else {
                self?.onPendingLocalRestoreFinished?()
            }
        }
    }

    /// Restores the last-played track index, or defaults to 0. The saved id
    /// may name the track under an older app-container path; the matcher
    /// resolves it by its path relative to the container or the book folder.
    private func restoreTrackPosition(
        bookURL: URL, state: PlaybackState, persistence: Persistence, autoplay: Bool,
        preferredTrackURL: URL? = nil
    ) {
        let folderKey = bookURL.absoluteString
        state.pauseTimestamp = persistence.getPauseTimestamp(for: folderKey)
        if let savedTrackId = persistence.getLastTrack(
            for: folderKey, folderURL: state.persistenceFolderURL),
            let idx = TrackIdentityMatcher.index(
                of: savedTrackId, in: state.tracks.map(\.id), folderURL: state.folderURL)
        {
            state.currentIndex = idx
        } else if let preferredTrackURL,
            let idx = state.tracks.firstIndex(where: {
                PlaylistSelectionResolver.urlsMatch($0.url, preferredTrackURL)
            })
        {
            state.currentIndex = idx
        } else {
            state.currentIndex = 0
        }

        if state.tracks.indices.contains(state.currentIndex) {
            state.currentTitle = state.tracks[state.currentIndex].title
            prepareToPlay(index: state.currentIndex, autoplay: autoplay)
            applyPendingDeepLinkSeekIfPossible()
        } else {
            state.currentTitle = String(localized: "No .mp3/.m4a/.m4b files found")
            progressPresenter?.updateNowPlayingInfo(isPaused: true)
        }
    }

    /// Migrates per-folder UserDefaults state into .echoplaylist.json if no manifest exists yet.
    private func migrateManifestIfNeeded(
        isDir: Bool, folderURL: URL, state: PlaybackState, persistence: Persistence,
        bookmarkStore: BookmarkStore
    ) {
        guard isDir, !state.tracks.isEmpty else { return }
        let manifestURL = folderURL.appendingPathComponent(PlaylistManifestService.fileName)
        guard !FileManager.default.fileExists(atPath: manifestURL.path) else { return }
        let folderKey = folderURL.absoluteString
        let folderBookmarks = bookmarkStore.bookmarks.filter {
            $0.folderKey == nil || $0.folderKey == folderKey
        }
        let manifest = PlaylistManifestService.migrate(
            from: persistence, folderURL: folderURL, tracks: state.tracks,
            bookmarks: folderBookmarks,
            defaultSpeed: defaultPlaybackSpeedProvider?() ?? 1.25
        )
        PlaylistManifestService.write(manifest, to: folderURL)
    }

    // MARK: - Track preparation

    @discardableResult
    func registerAutoplayRequest() -> Int {
        autoplayGeneration &+= 1
        return autoplayGeneration
    }

    /// Invalidates only the deferred play decision. Post-load metadata, artwork,
    /// and document-import work continues for the active track.
    func cancelPendingAutoplay() {
        autoplayGeneration &+= 1
    }

    func allowAutoplay() {
        autoplayAllowed = true
    }

    func suppressAutoplay() {
        autoplayAllowed = false
        cancelPendingAutoplay()
    }

    func isAutoplayRequestCurrent(_ request: Int) -> Bool {
        autoplayAllowed && request == autoplayGeneration
    }

    func prepareToPlay(index: Int, autoplay: Bool) {
        guard let state, let audioEngine, let playbackController, let persistence,
            let artworkCoordinator,
            let progressPresenter, let chapterLoadingCoordinator,
            let watchSyncManager, let transcriptService
        else { return }
        guard state.tracks.indices.contains(index) else { return }

        let autoplayRequest: Int?
        if autoplay {
            autoplayRequest = registerAutoplayRequest()
        } else {
            cancelPendingAutoplay()
            autoplayRequest = nil
        }
        let shouldReportPlaybackActivity =
            autoplayRequest.map { isAutoplayRequestCurrent($0) } ?? true

        saveProgressBeforeTrackChange(
            state: state, persistence: persistence, audioEngine: audioEngine)
        let movesFromTrustedTrack =
            state.currentIndex != index && state.absRestoreComplete
            && state.pendingBookTimeSeek == nil && canSavePlaybackProgress?() == true
        state.absProgressTrust.beginLoad()
        state.absRestoreComplete = false
        if movesFromTrustedTrack { state.absProgressTrust.acceptPosition() }
        onTrackConfigured?()
        configureTrackState(
            state: state, index: index, persistence: persistence,
            playbackController: playbackController, audioEngine: audioEngine)
        onPlaybackQueueMutation?()
        resetPerTrackState(
            state: state, artworkCoordinator: artworkCoordinator,
            transcriptService: transcriptService)
        if shouldReportPlaybackActivity {
            playbackController.reportTrackLoading()
        }
        let loadResult = setupAudioForTrack(
            state: state, index: index, audioEngine: audioEngine,
            playbackController: playbackController)

        // Prime Now Playing metadata even before play (helps show stable controls)
        progressPresenter.updateNowPlayingInfo(isPaused: true)
        progressPresenter.updateProgress()
        watchSyncManager.syncToWatch()

        if case .failure(let failure) = loadResult {
            if shouldReportPlaybackActivity {
                playbackController.reportTrackLoadFailure(failure)
            }
            return
        }

        // Load chapters, thumbnail, and handle autoplay/seek.
        performPostLoadTasks(
            state: state, audioEngine: audioEngine, playbackController: playbackController,
            chapterLoadingCoordinator: chapterLoadingCoordinator,
            artworkCoordinator: artworkCoordinator, autoplayRequest: autoplayRequest)
    }

    // MARK: - prepareToPlay helpers

    private func saveProgressBeforeTrackChange(
        state: PlaybackState, persistence: Persistence, audioEngine: AudioEngine
    ) {
        // Only save progress when there's an actual item loaded with a meaningful
        // playback position. After stop() — which is called during loadFolder before
        // prepareToPlay — isItemLoaded is false and currentTime is 0. Saving 0 would
        // corrupt the per-book progress that was just written by the old-book save
        // in loadFolder, causing the position-restore seek in onDurationLoaded to
        // be skipped (its guard requires progress.time > 0).
        guard let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex),
            audioEngine.isItemLoaded,
            canSavePlaybackProgress?() != false
        else { return }
        let time = state.bookTime(forCurrentTrackOffset: audioEngine.currentTime)
        guard time > 0 else { return }
        if let onSaveBookProgress {
            onSaveBookProgress(
                bookURL.absoluteString, state.tracks[state.currentIndex].id, time,
                state.persistenceFolderURL, .trackChange)
        } else {
            persistence.saveBookProgress(
                for: bookURL.absoluteString, trackId: state.tracks[state.currentIndex].id,
                time: time,
                folderURL: state.persistenceFolderURL)
        }
        onSavedPlaybackProgress?()
    }

    private func configureTrackState(
        state: PlaybackState, index: Int, persistence: Persistence,
        playbackController: PlaybackController, audioEngine: AudioEngine
    ) {
        state.currentIndex = index
        state.currentTitle = state.tracks[index].title
        state.currentSubtitle = ""

        if let bookURL = state.activeBookURL, savesTrackSelectionSeparately?() != false {
            persistence.saveLastTrack(
                for: bookURL.absoluteString, trackId: state.tracks[index].id,
                folderURL: state.persistenceFolderURL
            )
        }

        // Load per-book speed and loop mode.
        if let bookURL = state.activeBookURL {
            let key = bookURL.absoluteString
            playbackController.speed =
                persistence.getSpeed(for: key, folderURL: state.persistenceFolderURL)
                ?? defaultPlaybackSpeedProvider?() ?? 1.25
            if let raw = persistence.getLoopMode(
                for: key, folderURL: state.persistenceFolderURL),
                let mode = LoopMode(rawValue: raw)
            {
                playbackController.loopMode = mode
            } else {
                playbackController.loopMode = .off
            }
        } else {
            playbackController.speed = defaultPlaybackSpeedProvider?() ?? 1.25
            playbackController.loopMode = .off
        }
        audioEngine.setSpeed(playbackController.speed)

        // Multi-M4B: load the correct book's chapter list and duration.
        if state.isMultiM4B,
            let book = state.m4bBooks.first(where: { $0.url == state.tracks[index].url })
        {
            state.chapters = book.chapters
            state.durationSeconds = book.duration
            state.totalBookDuration = state.m4bBooks.reduce(0) { $0 + $1.duration }
        }
    }

    private func resetPerTrackState(
        state: PlaybackState, artworkCoordinator: BookmarkArtworkCoordinator,
        transcriptService: TranscriptService
    ) {
        state.thumbnailImage = nil
        state.sourceCoverSignature = nil
        state.chapters = []
        state.currentChapterIndex = nil
        state.transcription = []
        state.enhancedTranscription = []
        state.isSeekingForChapterBoundary = false
        state.isManualSeeking = false
        artworkCoordinator.invalidateCache()
        onResetBookmarkCheckSecond?()

        // Load transcript for the new track (async but fire-and-forget — data arrives
        // asynchronously in PlaybackState; the caller is not async).
        let transcriptURL = state.tracks[state.currentIndex].url
        transcriptLoadingTask?.cancel()
        transcriptLoadingTask = Task {
            await transcriptService.loadTranscript(for: transcriptURL)
        }
        if let audiobookID = state.activeBookURL?.absoluteString {
            timelinePersistence?.persistTranscriptToSQL(
                audiobookID: audiobookID, transcription: state.transcription)
        }
    }

    private func setupAudioForTrack(
        state: PlaybackState, index: Int, audioEngine: AudioEngine,
        playbackController: PlaybackController
    ) -> Result<Void, AudioItemLoadFailure> {
        if let folderURL = state.folderURL {
            securityScope?.startSelection(url: folderURL)
        }
        securityScope?.stopFile()
        securityScope?.startFile(url: state.tracks[index].url)

        let trackURL = state.tracks[index].url
        pendingArtworkTask?.cancel()
        pendingArtworkTask = Task { await ArtworkCache.ensureItemIsAvailable(url: trackURL) }

        audioEngine.configureAudioSession()
        let result = audioEngine.replaceCurrentItem(with: trackURL)
        playbackController.applySpeedToCurrentItem()
        onConfigureRemoteCommands?()
        return result
    }

    private func performPostLoadTasks(
        state: PlaybackState, audioEngine: AudioEngine, playbackController: PlaybackController,
        chapterLoadingCoordinator: ChapterLoadingCoordinator,
        artworkCoordinator: BookmarkArtworkCoordinator, autoplayRequest: Int?
    ) {
        let trackURL = state.tracks[state.currentIndex].url
        guard let bookURL = state.activeBookURL else { return }
        let contentFolderURL = state.folderURL
        postLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.isActiveLoad(state: state, bookURL: bookURL, trackURL: trackURL) else {
                return
            }
            await chapterLoadingCoordinator.loadDurationForNowPlaying()
            guard self.isActiveLoad(state: state, bookURL: bookURL, trackURL: trackURL) else {
                return
            }
            await chapterLoadingCoordinator.loadChaptersForCurrentItem()
            guard self.isActiveLoad(state: state, bookURL: bookURL, trackURL: trackURL) else {
                return
            }
            await Self.performReaderAndArtworkPostLoad(
                readerWork: {
                    guard
                        self.isActiveLoad(
                            state: state, bookURL: bookURL, trackURL: trackURL
                        )
                    else { return }

                    if let pending = state.pendingAggregatedChapter {
                        state.pendingAggregatedChapter = nil
                        let bookOffset =
                            state.m4bBooks.indices.contains(pending.bookIndex)
                            ? state.m4bBooks[pending.bookIndex].cumulativeStartOffset : 0
                        let intraBookTime = max(0, pending.startSeconds - bookOffset) + 0.05
                        // Cross-book chapter navigation while playing:
                        // reportTrackLoading() zeroed state.isPlaying for this
                        // load, but AudioEngine.replaceCurrentItem auto-resumed
                        // the engine from its own (still-true) flag. Capture
                        // the engine's truth before the seek stops the node,
                        // and restore it so resumeAfterSeek republishes the
                        // state the user actually hears instead of "paused"
                        // over audible playback. A genuinely paused user
                        // (engine never auto-resumed) stays paused, as today.
                        let wasAudiblyPlaying = audioEngine.isPlaying
                        audioEngine.seek(to: intraBookTime) { [weak self] succeeded in
                            guard let self else { return }
                            if succeeded { playbackController.acceptUserPlaybackPosition() }
                            if wasAudiblyPlaying {
                                state.isPlaying = true
                            }
                            self.playbackController?.resumeAfterSeek()
                        }
                    } else if let autoplayRequest,
                        self.isAutoplayRequestCurrent(autoplayRequest)
                    {
                        playbackController.play()
                    }

                    if let db = self.databaseServiceProvider?() {
                        let currentChapters: [Chapter]
                        if state.isMultiM4B, !state.aggregatedChapters.isEmpty {
                            currentChapters = state.aggregatedChapters.map { agg in
                                Chapter(
                                    index: agg.chapterIndex, title: agg.chapterTitle,
                                    startSeconds: agg.startSeconds, endSeconds: agg.endSeconds,
                                    isEnabled: true)
                            }
                        } else {
                            currentChapters = state.chapters
                        }
                        let currentDuration =
                            state.isMultiM4B ? state.totalBookDuration : state.durationSeconds
                        let didImport = await EPUBAutoImportScanner.scanAndImportIfNeeded(
                            folderURL: bookURL, databaseService: db, chapters: currentChapters,
                            duration: currentDuration
                        )
                        guard
                            self.isActiveLoad(
                                state: state, bookURL: bookURL, trackURL: trackURL
                            )
                        else { return }
                        if didImport, let timelinePersistence = self.timelinePersistence {
                            // A first-time import lands after the load-time ingestion pass,
                            // so timeline_item has no EPUB-block rows yet. Rebuild it now
                            // that blocks exist, or the reader/feed shows no timestamps
                            // until the next load.
                            await timelinePersistence.ingestTimelineItems(
                                audiobookID: bookURL.absoluteString,
                                audioURL: trackURL,
                                chapters: currentChapters,
                                transcription: state.transcription,
                                enhancedTranscription: state.enhancedTranscription,
                                folderURL: contentFolderURL
                            )
                            guard
                                self.isActiveLoad(
                                    state: state, bookURL: bookURL, trackURL: trackURL
                                )
                            else { return }
                        }

                        // Also discover an m4b-keyed sidecar (`<m4b-base>.alignment.json`)
                        // sitting next to the audio. The EPUB scan above keys sidecar
                        // discovery off the .epub, so a book whose alignment file is named
                        // after the m4b — or an iCloud placeholder that only just finished
                        // downloading — would otherwise never light up word-level
                        // read-along. Keyed off `trackURL` so `<m4b-base>.alignment.json`
                        // resolves exactly. No-op when no sidecar/placeholder or no text
                        // blocks exist; idempotent when the EPUB scan already applied it.
                        _ =
                            await DocumentImportFinalizer
                            .finalizeExistingImportIfAlignmentSidecarPresent(
                                audiobookID: bookURL.absoluteString,
                                fileURL: trackURL,
                                duration: currentDuration,
                                databaseService: db
                            )
                        guard
                            self.isActiveLoad(
                                state: state, bookURL: bookURL, trackURL: trackURL
                            )
                        else { return }

                        // `hasEPUB` observes this generation. Invalidate it after both
                        // first import and an already-imported Library reopen so Reader
                        // routing re-evaluates the preserved folder identity and its
                        // fully finalized read-along state.
                        state.documentIngestionTrigger += 1
                    }
                },
                artworkWork: {
                    await artworkCoordinator.generateThumbnail(for: trackURL)
                })
        }
    }

    static func performReaderAndArtworkPostLoad(
        readerWork: @MainActor () async -> Void,
        artworkWork: @MainActor () async -> Void
    ) async {
        async let artwork: Void = artworkWork()
        await readerWork()
        await artwork
    }

    private func isActiveLoad(state: PlaybackState, bookURL: URL, trackURL: URL) -> Bool {
        !Task.isCancelled
            && state.activeBookURL == bookURL
            && state.tracks.indices.contains(state.currentIndex)
            && state.tracks[state.currentIndex].url == trackURL
    }

    // MARK: - Private helpers

    private func applyPendingDeepLinkSeekIfPossible() {
        guard var handler = deepLinkHandler, let audioEngine, let playbackController else { return }
        guard
            let action = handler.applyPendingSeekIfPossible(
                isItemLoaded: audioEngine.isItemLoaded
            )
        else { return }
        deepLinkHandler = handler
        if case .seek(let time) = action {
            playbackController.seek(toSeconds: time)
        }
    }
}

enum PlaylistSelectionResolver {
    struct Result {
        var isDirectory: Bool
        var tracks: [Track]
        var preferredTrackURL: URL?
    }

    static func resolve(
        url: URL,
        loadTracksFromFolder: (URL) -> [Track]
    ) -> Result {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDir {
            return Result(
                isDirectory: true,
                tracks: loadTracksFromFolder(url),
                preferredTrackURL: nil)
        }

        if PlaylistManager.isDocumentFile(url) {
            // A study document (EPUB/PDF) opened directly is not a playable
            // track. Leave tracks empty so the no-audio document import path
            // ingests it while preserving the normalized parent book key.
            return Result(isDirectory: false, tracks: [], preferredTrackURL: nil)
        }

        if PlaylistManager.isAudioFile(url) {
            // A directly selected M4B is already a self-contained audiobook.
            // Its parent folder may contain covers, QA reels, samples, or other
            // books, so sibling discovery must not silently redefine its book
            // boundary. Users can still select the folder when they intend to
            // open a genuine multi-volume M4B set.
            if url.pathExtension.lowercased() == "m4b" {
                return Result(
                    isDirectory: false,
                    tracks: [
                        Track(
                            url: url,
                            title: url.deletingPathExtension().lastPathComponent)
                    ],
                    preferredTrackURL: nil)
            }

            let parent = url.deletingLastPathComponent()
            let siblingTracks = loadTracksFromFolder(parent)
            if siblingTracks.count > 1,
                siblingTracks.contains(where: { urlsMatch($0.url, url) })
            {
                return Result(
                    isDirectory: false,
                    tracks: siblingTracks,
                    preferredTrackURL: url)
            }
        }

        return Result(
            isDirectory: false,
            tracks: [Track(url: url, title: url.deletingPathExtension().lastPathComponent)],
            preferredTrackURL: nil)
    }

    static func urlsMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL == rhs.standardizedFileURL
            || lhs.resolvingSymlinksInPath() == rhs.resolvingSymlinksInPath()
    }
}
