// SPDX-License-Identifier: GPL-3.0-or-later
//
//  MacBatchProcessingService.swift
//  Echo macOS
//
//  macOS batch queue: DB-backed, survives restart, runs the full per-book
//  pipeline (import → transcribe → align → word timings) one book at a time.
//  Wraps the shared `BatchQueueRunner` with real stages and exposes queue
//  state for `MacBatchQueueView`.
//

import AVFoundation
import Foundation
import Observation
import os.log

/// macOS batch queue: DB-backed, survives restart, runs import → transcribe →
/// align → word timings per book. Wraps the shared `BatchQueueRunner` with real
/// stages and exposes queue state for `MacBatchQueueView`.
///
/// Each item persists the source audio file as a macOS **security-scoped
/// bookmark** so it stays reachable after relaunch. The book's `audiobookID`
/// is the source directory's `absoluteString`, matching the formula used by
/// `EPUBImportCoordinator` and `MacAlignmentService` so blocks, anchors, and
/// word timings all key off the same identifier.
@MainActor
@Observable
final class MacBatchProcessingService {
    /// Live detail about the book the runner is working on right now.
    ///
    /// Held in memory rather than persisted. `batch_queue` stores a `Double`
    /// progress and a message, which is everything a relaunch needs to
    /// reconstruct the queue — but the UI also wants two things that are
    /// worthless the moment the app quits: whether the current phase has a
    /// meaningful fraction at all, and when this book started. Adding schema
    /// columns for a presentation hint would mean a migration (and a forced
    /// re-import risk) for state with no persistent meaning.
    struct Activity: Equatable, Sendable {
        let itemID: Int64?
        let displayName: String
        let message: String
        /// `nil` while the current phase's duration cannot be predicted, so the
        /// UI can show an indeterminate bar instead of a parked number.
        let fraction: Double?
        let startedAt: Date

        /// How long this book has been processing, as `m:ss` under an hour and
        /// `h:mm:ss` above it. Pure, so the formatting is testable without a
        /// running queue.
        func elapsedLabel(at now: Date) -> String {
            let seconds = max(0, Int(now.timeIntervalSince(startedAt)))
            let (hours, minutes, secs) = (seconds / 3600, (seconds % 3600) / 60, seconds % 60)
            return hours > 0
                ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                : String(format: "%d:%02d", minutes, secs)
        }
    }

    /// The in-flight book's live phase, or `nil` when nothing is processing.
    private(set) var activity: Activity?

    private let dbService: DatabaseService
    private let settings: SettingsManager
    private let dao: BatchQueueDAO
    private let alignmentService = MacAlignmentService()
    private let logger = Logger(category: "MacBatchProcessing")

    private(set) var items: [BatchQueueRecord] = []
    private(set) var isProcessing = false
    private var runner: BatchQueueRunner?
    /// The live drain, retained so `remove` can cancel a book mid-render.
    private var drainTask: Task<Void, Never>?
    /// Row id the runner is currently working, set at the top of the stage closure.
    /// Only this id needs the drain cancelled when it is removed.
    private var processingItemID: Int64?

    init(dbService: DatabaseService, settings: SettingsManager) {
        self.dbService = dbService
        self.settings = settings
        self.dao = BatchQueueDAO(db: dbService.writer)
    }

    /// Resets items interrupted by a previous quit, then resumes draining.
    ///
    /// Attached to the WindowGroup root via `.task`, which fires once per *view*
    /// appearance — NOT once per app launch. On macOS the window can be closed
    /// while this App-level service keeps draining, then reopened (Dock / Window
    /// menu), re-firing `.task`. Guard against that: `recoverInFlight()` rewrites
    /// every importing/transcribing/aligning row back to `.queued` (progress 0,
    /// `started_at` NULL), which would clobber the row the live runner is
    /// mid-processing and, if the drain has just finished (`runner == nil` again),
    /// silently re-run a finished book from scratch. A relaunch-style recovery is
    /// only ever correct when nothing is draining, so bail out if a runner is
    /// live: the existing drain already owns the in-flight rows.
    func resumeOnLaunch() {
        guard runner == nil else { return }
        try? dao.recoverInFlight()
        refresh()
        start()
    }

    /// Adds one audio file to the persistent queue and (re)starts processing.
    ///
    /// The file is persisted as a security-scoped bookmark so the queue can
    /// re-open it after an app relaunch. Creating a `.withSecurityScope`
    /// bookmark requires the `com.apple.security.files.bookmarks.app-scope`
    /// entitlement, which the sandboxed macOS target already declares.
    ///
    /// `companionEPUB`, when supplied, is bookmarked **now** while the
    /// user-selected folder's security scope is still active (see
    /// `FolderAudioScanner.enqueueFolder`). The companion lives at a
    /// sibling path that the audio file's own bookmark does NOT cover, so under
    /// the sandbox the EPUB read would fail at processing time without its own
    /// scope. We persist a separate bookmark and resolve it in `makeStages()`.
    func enqueue(fileURL: URL, companionEPUB: URL? = nil) throws {
        let bookmark = try fileURL.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil)
        // Capture the companion EPUB's scope while the folder scope is live.
        // A failure here must not silently drop the companion: log and proceed
        // with a nil bookmark so the item still enqueues (import will then fail
        // with a clear error rather than completing an empty book).
        let companionBookmark: Data?
        if let companionEPUB {
            do {
                companionBookmark = try companionEPUB.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil)
            } catch {
                logger.error(
                    "Failed to bookmark companion EPUB \(companionEPUB.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                companionBookmark = nil
            }
        } else {
            companionBookmark = nil
        }
        // Key off the source directory so blocks/anchors/word-timings written
        // during processing match the importer's `folderURL.absoluteString`.
        let audiobookID = fileURL.deletingLastPathComponent().absoluteString
        _ = try dao.enqueue(
            BatchQueueRecord(
                audiobookID: audiobookID,
                sourceBookmark: bookmark,
                companionBookmark: companionBookmark,
                displayName: fileURL.deletingPathExtension().lastPathComponent,
                queuePosition: 0,
                status: .queued,
                progress: 0,
                enqueuedAt: ISO8601DateFormatter().string(from: Date())))
        refresh()
        start()
    }

    /// Adds a standalone document — EPUB, PDF, or a Markdown/plain-text file — to
    /// the persistent queue as a **text-only narration** item (`kind: .narrate`)
    /// and (re)starts processing.
    ///
    /// Unlike `enqueue(fileURL:companionEPUB:)`, the document itself is the
    /// bookmarked primary source — there is no companion audio. `audiobookID` is
    /// the document's own `absoluteString`, matching the importer's
    /// `folderURL.absoluteString` scheme so synthesized tracks, EPUB blocks, and
    /// `.synthesized` anchors all key off the same identifier. (Device-local id
    /// portability is tracked separately, consistent with the align path.)
    func enqueueNarration(documentURL: URL) throws {
        let bookmark = try documentURL.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil)
        // One document = one book, so key off the document's own URL (not its
        // parent directory): several books in one folder must not share an id.
        let audiobookID = documentURL.absoluteString
        _ = try dao.enqueue(
            BatchQueueRecord(
                audiobookID: audiobookID,
                sourceBookmark: bookmark,
                companionBookmark: nil,
                displayName: documentURL.deletingPathExtension().lastPathComponent,
                queuePosition: 0,
                status: .queued,
                progress: 0,
                kind: .narrate,
                enqueuedAt: ISO8601DateFormatter().string(from: Date())))
        refresh()
        start()
    }

    /// Starts draining the queue if not already running.
    ///
    /// Guards against a lost-wakeup race: `await runner.drain()` is a suspension
    /// point, so an `enqueue()` (also on the main actor) can insert a new
    /// `.queued` row *after* the drain loop observed an empty queue but *before*
    /// the continuation here clears `runner`. That just-enqueued item would
    /// otherwise sit orphaned with no running drain. After clearing `runner` we
    /// re-check `dao.nextQueued()`; if work appeared during the gap we restart.
    func start() {
        guard runner == nil else { return }
        let runner = BatchQueueRunner(dao: dao, stages: makeStages())
        self.runner = runner
        // An unstructured `Task` does NOT inherit cancellation from the task that
        // creates it, so the restart below still gives a live drain even when it
        // runs inside the continuation of a task `remove` just cancelled.
        drainTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            self.isProcessing = true
            await runner.drain()
            self.runner = nil
            self.drainTask = nil
            self.processingItemID = nil
            self.activity = nil
            self.refresh()
            // Re-check for work enqueued during the drain→clear gap, and pick up
            // whatever a cancelled drain left behind.
            if (try? self.dao.nextQueued()) != nil {
                self.start()
            } else {
                self.isProcessing = false
            }
        }
    }

    func refresh() { items = (try? dao.allItems()) ?? [] }

    /// Clears every terminal row — completed *and* failed.
    func clearFinished() {
        try? dao.deleteFinished()
        refresh()
    }

    /// Removes any item from the queue, whatever its status.
    ///
    /// Deleting the row is not enough for an item the runner is mid-way through:
    /// the render would keep burning the engine for a book that is no longer
    /// queued, and the next status write would silently no-op. So when the removed
    /// row is the live one, cancel the drain too. `start()`'s completion path then
    /// spins up a fresh drain for whatever is still queued.
    ///
    /// Only the queue row is deleted — any chapters already rendered for the book
    /// stay in the library.
    func remove(_ item: BatchQueueRecord) {
        guard let id = item.id else { return }
        try? dao.delete(id: id)
        if processingItemID == id {
            drainTask?.cancel()
            processingItemID = nil
            // Drop the live phase with the row it described, so the activity
            // strip doesn't keep reporting a book that is no longer queued
            // during the window before the drain actually unwinds.
            activity = nil
        }
        refresh()
    }

    /// Whether a narrated book has at least one rendered chapter on disk. Lets the
    /// queue offer "Open" for a `.failed` narrate item that still produced playable
    /// chapters before it stopped (e.g. a mid-book vocoder failure).
    func hasRenderedTracks(for audiobookID: String) -> Bool {
        ((try? TrackDAO(db: dbService.writer).tracks(for: audiobookID).count) ?? 0) > 0
    }

    // MARK: - Stages

    private func makeStages() -> BatchQueueRunner.Stages {
        let dbService = self.dbService
        let settings = self.settings
        let alignmentService = self.alignmentService
        let logger = self.logger
        return .init(run: { [weak self] record, rawProgress in
            // Record which row is live so `remove` knows whether deleting it also
            // has to cancel the drain. Cleared by `start()`'s completion path.
            self?.processingItemID = record.id

            let itemStartedAt = Date()
            // Transcription reports once per 30-second chunk — hundreds of
            // times for a full-length book. Persisting every one of them would
            // rewrite the queue row and re-read the whole table for movement
            // finer than a pixel, so the DB write is gated on the rounded
            // percentage or the message actually changing. `activity` is
            // updated unconditionally: it is in-memory and drives the live UI.
            var lastPersisted: (percent: Int, message: String?) = (-1, nil)

            // Wrap the runner's DAO-writing progress callback so each stage
            // transition ALSO refreshes the in-memory `items` snapshot. Without
            // this, the runner persists importing→transcribing→aligning to the
            // DB but `MacBatchQueueView` (bound to `items`) never re-reads it
            // while a book is processing, so the icon/ProgressView never advance.
            // A nested func (vs a closure-typed `let`) stays non-escaping so it
            // can legally call the non-escaping `rawProgress` parameter.
            @MainActor func progress(
                _ status: BatchItemStatus,
                _ value: Double,
                _ message: String?,
                indeterminate: Bool = false
            ) {
                self?.activity = Activity(
                    itemID: record.id,
                    displayName: record.displayName,
                    message: message ?? self?.activity?.message ?? "",
                    fraction: indeterminate ? nil : value,
                    startedAt: itemStartedAt)

                let percent = Int((value * 100).rounded())
                guard percent != lastPersisted.percent || message != lastPersisted.message
                else { return }
                lastPersisted = (percent, message)
                rawProgress(status, value, message)
                self?.refresh()
            }

            // Text-only narration: synthesize on-device audio for a document
            // (EPUB, PDF, or Markdown/plain text) with no companion audiobook,
            // instead of the align pipeline. The document itself is the bookmarked
            // source, so this branch resolves its own bookmark and returns early,
            // leaving the audio-oriented align body below untouched. Everything
            // downstream of the import is extension-agnostic — it reads
            // `epub_block` rows, not the source file.
            if record.kind == .narrate {
                var narrateStale = false
                let sourceURL = try URL(
                    resolvingBookmarkData: record.sourceBookmark,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &narrateStale)
                if narrateStale {
                    logger.warning(
                        "Bookmark stale for \(record.displayName, privacy: .public); continuing this run"
                    )
                }
                guard sourceURL.startAccessingSecurityScopedResource() else {
                    throw BatchProcessingError.cannotAccessFile(sourceURL.lastPathComponent)
                }
                defer { sourceURL.stopAccessingSecurityScopedResource() }

                // Per-document id (matches enqueueNarration) — see importDocumentOnly.
                let audiobookID = sourceURL.absoluteString

                // 1) Import the document's blocks (no audio). `chapterIndex` comes
                //    from the document's own structure, so empty audio `chapters`
                //    is fine — the same path the iOS study-book reader uses.
                progress(.importing, 0.05, "Importing document…")
                try await self?.importDocumentOnly(
                    documentURL: sourceURL, audiobookID: audiobookID, dbService: dbService)

                let blocks =
                    (try? EPubBlockDAO(db: dbService.writer).blocks(for: audiobookID)) ?? []
                let plannedChapters = NarrationChapterPlanner.plan(from: blocks)
                guard !plannedChapters.isEmpty else {
                    throw BatchProcessingError.emptyImport(sourceURL.lastPathComponent)
                }

                // 2) Synthesize each chapter on-device into the shared narration
                //    cache. The stage closure inherits the runner's @MainActor
                //    isolation, so the @MainActor NarrationService is constructed
                //    and driven inline. A thrown synthesis error is isolated to
                //    this book by the runner (marked `.failed`).
                // Honor the user's shared narration-voice preference (the same
                // `narrationVoiceID` the iOS player reads), falling back to the
                // catalog default when unset or unknown.
                let voice =
                    VoiceCatalog.voice(for: VoiceID(settings.narrationVoiceID))?.id
                    ?? VoiceCatalog.default.id
                let manifest = try AnthologyNarrationManifestResolver(db: dbService.writer).resolve(
                    audiobookID: audiobookID,
                    epubURL: sourceURL.standardizedFileURL)
                let chapters = try NarrationChapterRenderPlanner.plan(
                    chapters: plannedChapters,
                    preferredVoice: voice,
                    manifest: manifest)
                let pronunciationPack = await EnglishPronunciationPack.bundledOrEmpty()
                let pronunciationAuditPack = await EnglishPronunciationAuditPack.bundledOrEmpty()
                // Built via a closure so a failed chapter can retry with a FRESH
                // engine — re-initialising KokoroAne resets the ANE state that an
                // inference failure (e.g. the Kokoro vocoder tripping on the Neural
                // Engine) can leave wedged. The closure also injects the user's
                // pronunciation overrides so each (re-)created service honors them.
                @MainActor func makeService() -> NarrationService {
                    // Wire BOTH the global/book dictionary and the per-occurrence
                    // corrections via the shared factory, so this macOS batch path
                    // injects exactly what the iOS player does. Guarded by
                    // PronunciationOverrideStoreTests
                    // .narrationOverrideClosuresWireBothDictionaryAndOccurrencesFromStore.
                    let overrideClosures = PronunciationOverrideStore.shared
                        .narrationOverrideClosures(forBookID: audiobookID)
                    return NarrationService(
                        db: dbService.writer, audiobookID: audiobookID,
                        tts: NarrationEngineFactory.make(),
                        audioWriter: AVFoundationAudioWriter(),
                        cacheDirectory: NarrationCache.directory(), state: NarrationState(),
                        pronunciationOverrides: overrideClosures.overrides,
                        pronunciationOccurrenceOverrides: overrideClosures.occurrenceOverrides,
                        pronunciationPack: pronunciationPack,
                        pronunciationAuditPack: pronunciationAuditPack,
                        neuralEvaluator: { word in
                            try await MiniBARTG2PEngine.shared.evaluate(word: word)
                        })
                }
                var service = makeService()
                // One-time engine prepare (download + compile the CoreML model set) BEFORE the
                // chapter loop, reported as its own phase. Without this the UI sits on
                // "Narrating chapter 1" for minutes while prepare runs lazily inside the first
                // synthesize.
                //
                // The engine calls its progress closure from a non-main actor (KokoroFixed's
                // actor), so we cannot capture the non-escaping `rawProgress` parameter in the
                // `@escaping @Sendable` closure that `prepare(progress:)` requires.
                //
                // Solution: use an AsyncStream as a Sendable channel. The `@Sendable` producer
                // closure calls `continuation.yield(p)` (safe — AsyncStream is Sendable), and
                // the consumer `for await` loop runs on @MainActor, calling the nested
                // `progress(_:_:_:)` func that wraps `rawProgress`. A child task in
                // `withThrowingTaskGroup` runs `prepare` concurrently with the consumer; the
                // `defer` on `continuation.finish()` ends the stream once prepare resolves so
                // the for-await loop drains to completion before the group exits. This is fully
                // structured — no unstructured Task, no withoutActuallyEscaping.
                do {
                    let (prepareStream, prepareContinuation) =
                        AsyncStream<NarrationPrepareProgress>.makeStream()
                    // Capture only the `Sendable` engine, not the whole @MainActor
                    // `service`, so the @Sendable child-task closure stays data-race
                    // free under Swift 6 (TTSEngine: Sendable; NarrationService is
                    // main-actor-isolated and not Sendable).
                    let prepareEngine: TTSEngine = service.tts
                    let preparationVoice = chapters.first?.voice ?? voice
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            defer { prepareContinuation.finish() }
                            try await prepareEngine.prepare(voice: preparationVoice) { p in
                                prepareContinuation.yield(p)
                            }
                        }
                        for await p in prepareStream {
                            let s = NarrationPrepareStatus.batch(for: p)
                            progress(.transcribing, s.fraction, s.message)
                        }
                        try await group.waitForAll()
                    }
                } catch is CancellationError {
                    throw CancellationError()
                }
                // A non-cancellation prepare failure (e.g. model download) propagates to the
                // runner, which marks this book .failed — same as any stage error.
                var skipped = 0
                for (n, chapter) in chapters.enumerated() {
                    try Task.checkCancellation()

                    // Resume: a chapter already rendered by a prior (partial) run is
                    // cached on disk with its TrackRecord, so skip it instead of
                    // re-burning the ANE — mirrors the iOS render loop.
                    let cachedFile = await service.chapterCacheURL(
                        chapterIndex: chapter.chapterIndex,
                        sourceChapterKey: chapter.sourceChapterKey,
                        blocks: chapter.blocks,
                        voice: chapter.voice)
                    if FileManager.default.fileExists(atPath: cachedFile.path) {
                        let reusedCachedNarration = try await service.updateCachedNarrationTitle(
                            chapterIndex: chapter.chapterIndex,
                            sourceChapterKey: chapter.sourceChapterKey,
                            chapterDisplayNumber: chapter.displayNumber,
                            blocks: chapter.blocks,
                            voice: chapter.voice,
                            chapterTitle: chapter.title)
                        if reusedCachedNarration { continue }
                    }

                    progress(
                        .transcribing,
                        0.15 + 0.80 * Double(n) / Double(chapters.count),
                        "Narrating chapter \(n + 1) of \(chapters.count)…")
                    do {
                        try await service.renderChapter(
                            chapterIndex: chapter.chapterIndex,
                            sourceChapterKey: chapter.sourceChapterKey,
                            chapterNumber: chapter.displayNumber,
                            blocks: chapter.blocks, voice: chapter.voice,
                            blockVoice: { _ in chapter.voice },
                            chapterTitle: chapter.title)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // A single Kokoro/ANE vocoder failure must not fail the whole
                        // book. Retry once with a fresh engine (resets ANE state);
                        // if it still fails, skip this chapter and keep going so the
                        // rest of the book still renders.
                        logger.error(
                            "Narration chapter \(n + 1) failed (\(error.localizedDescription, privacy: .public)); retrying with a fresh engine."
                        )
                        let failedChapter = chapter
                        service = makeService()
                        do {
                            try await service.renderChapter(
                                chapterIndex: failedChapter.chapterIndex,
                                sourceChapterKey: failedChapter.sourceChapterKey,
                                chapterNumber: failedChapter.displayNumber,
                                blocks: failedChapter.blocks, voice: failedChapter.voice,
                                blockVoice: { _ in failedChapter.voice },
                                chapterTitle: failedChapter.title)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            logger.error(
                                "Narration chapter \(n + 1) failed again; skipping. \(error.localizedDescription, privacy: .public)"
                            )
                            skipped += 1
                        }
                    }
                }
                if skipped > 0 {
                    progress(
                        .transcribing, 0.97,
                        "Narrated — \(skipped) chapter(s) skipped (synthesis failed).")
                }

                // Release both ONNX sessions and the grown arena now that every chapter
                // of this book is rendered (§7.1). The next book re-prepares lazily.
                await service.tts.unload()

                // Write the read-along sidecar next to the EPUB so a book narrated
                // on the Mac gets read-along on the device on import. Narration's
                // synthesized anchor times are per-chapter-relative; convert to
                // ABSOLUTE using exact current-plan track IDs and durations in plan
                // order (the same order the m4b exporter concatenates), and store
                // the portable `s<i>-b<j>` suffix. Best-effort: never fail the book
                // when the exact current inventory cannot be proven.
                do {
                    let chapterOfBlock: [String: Int] = chapters.reduce(into: [:]) { acc, ch in
                        for b in ch.blocks { acc[b.id] = ch.chapterIndex }
                    }
                    let blockByID = Dictionary(
                        uniqueKeysWithValues: chapters.flatMap(\.blocks).map { ($0.id, $0) }
                    )
                    let tracks =
                        (try? TrackDAO(db: dbService.writer).tracks(for: audiobookID)) ?? []
                    var expectedFilePathsByTrackID: [String: String] = [:]
                    for chapter in chapters {
                        let trackID = NarrationFileNaming.trackID(
                            audiobookID: audiobookID,
                            chapterIndex: chapter.chapterIndex,
                            sourceChapterKey: chapter.sourceChapterKey,
                            segmentIndex: nil)
                        expectedFilePathsByTrackID[trackID] = await service.chapterCacheURL(
                            chapterIndex: chapter.chapterIndex,
                            sourceChapterKey: chapter.sourceChapterKey,
                            blocks: chapter.blocks,
                            voice: chapter.voice
                        ).path
                    }
                    guard
                        let offset = NarrationPlanTrackOffsets.chapterOffsets(
                            audiobookID: audiobookID,
                            chapters: chapters,
                            tracks: tracks,
                            expectedFilePathsByTrackID: expectedFilePathsByTrackID)
                    else { throw CocoaError(.fileReadCorruptFile) }
                    let sidecar: [AlignmentSidecar.Anchor] =
                        ((try? AlignmentAnchorDAO(db: dbService.writer).anchors(for: audiobookID))
                        ?? [])
                        .filter { $0.source == AlignmentAnchorRecord.Source.synthesized.rawValue }
                        .compactMap { a in
                            guard
                                let ci = chapterOfBlock[a.epubBlockID],
                                let off = offset[ci],
                                let block = blockByID[a.epubBlockID]
                            else { return nil }
                            return AlignmentSidecar.Anchor(
                                blockId: AlignmentSidecar.portableSuffix(of: a.epubBlockID),
                                timestamp: a.audioTime + off,
                                confidence: 1.0,
                                sourceBlockIdentity: AlignmentSidecar.sourceIdentity(for: block)
                            )
                        }
                    if !sidecar.isEmpty {
                        let scURL = AlignmentSidecar.url(forEPUB: sourceURL)
                        let enc = JSONEncoder()
                        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                        try enc.encode(sidecar).write(to: scURL, options: .atomic)
                        logger.info(
                            "Wrote narration sidecar: \(scURL.lastPathComponent, privacy: .public)")
                    }
                } catch {
                    logger.error(
                        "Failed to write narration sidecar: \(error.localizedDescription, privacy: .public)"
                    )
                }

                self?.refresh()
                return
            }

            // Resolve the security-scoped bookmark for restart-safe file access.
            // A resolved bookmark does NOT auto-start access — we must start it,
            // check the Bool, and always balance the stop via defer.
            var stale = false
            let url = try URL(
                resolvingBookmarkData: record.sourceBookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &stale)
            if stale {
                // A stale bookmark still resolves to a valid URL for this run;
                // it only signals that it should be recreated for future use.
                // Processing continues — we do not abort on staleness.
                logger.warning(
                    "Bookmark stale for \(record.displayName, privacy: .public); continuing this run"
                )
            }
            guard url.startAccessingSecurityScopedResource() else {
                throw BatchProcessingError.cannotAccessFile(url.lastPathComponent)
            }
            defer { url.stopAccessingSecurityScopedResource() }

            // Resolve the companion EPUB. When a companion bookmark was captured
            // at enqueue time (folder scope was live), resolve it and start its
            // OWN security scope — the audio file's bookmark does not cover the
            // sibling EPUB, so under the sandbox the import's EPUB read fails
            // without this. Old queue rows (pre-companion-bookmark) and same-run
            // re-enqueues fall back to the directory scan, which works when the
            // audio file's scope already grants the parent directory.
            let epubURL: URL
            var companionAccessToStop: URL?
            if let companionBookmark = record.companionBookmark {
                var companionStale = false
                let resolved = try URL(
                    resolvingBookmarkData: companionBookmark,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &companionStale)
                guard resolved.startAccessingSecurityScopedResource() else {
                    throw BatchProcessingError.cannotAccessFile(resolved.lastPathComponent)
                }
                companionAccessToStop = resolved
                epubURL = resolved
                if companionStale {
                    // Recreate the bookmark for future runs while access is live
                    // (a stale bookmark still resolves to a valid URL for this
                    // run). Recreation while access is active is what lets the new
                    // bookmark carry scope; failure is non-fatal — we just warn.
                    if let fresh = try? resolved.bookmarkData(
                        options: .withSecurityScope,
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil), let id = record.id
                    {
                        try? self?.dao.updateCompanionBookmark(id: id, bookmark: fresh)
                    }
                    logger.warning(
                        "Companion bookmark stale for \(record.displayName, privacy: .public); continuing this run"
                    )
                }
            } else if let scanned = self?.companionEPUB(for: url) {
                epubURL = scanned
            } else {
                // Fail fast if there is no EPUB companion to align against.
                throw BatchProcessingError.noCompanion(url.lastPathComponent)
            }
            defer { companionAccessToStop?.stopAccessingSecurityScopedResource() }

            let audiobookID = url.deletingLastPathComponent().absoluteString

            // 1) Import: persist EPUB blocks for the book so the reader can show
            //    it. Reuses the existing import path (chapters + duration parsed
            //    from the audio file). `importBook` throws if zero blocks were
            //    persisted (a swallowed copy/extract failure), so the runner
            //    marks the item .failed instead of completing an empty book.
            progress(.importing, 0.05, "Importing…")
            try await self?.importBook(
                audioURL: url, epubURL: epubURL, audiobookID: audiobookID,
                dbService: dbService)

            // 2) Transcribe + 3) Align + 4) word timings. `MacAlignmentService`
            //    transcribes with WhisperKit, runs TokenDTW, writes anchors, then
            //    calls `recalculateTimeline` — which materializes `word_timing`
            //    rows (Phase A).
            //
            //    This used to be two bare `progress` calls (0.33, then 0.66)
            //    fired back-to-back *before* the single `align` await. The bar
            //    therefore jumped to 66% in a millisecond and then sat there for
            //    the entire run — hours, for a full-length audiobook — with no
            //    way to tell work from a hang. `align` reports its own phases
            //    now, including genuine per-chunk transcription progress, and
            //    they are mapped into this item's remaining budget below.
            progress(.transcribing, Self.alignBandStart, "Starting alignment…")
            // An indeterminate phase carries no fraction of its own, so it
            // holds the last known one. Recomputing from zero would drag the
            // bar backwards to 10% every time alignment entered the DTW match
            // or the timeline rebuild.
            var lastAlignFraction = 0.0
            try await alignmentService.align(
                audiobookID: audiobookID,
                audioURL: url,
                epubURL: epubURL,
                dbService: dbService,
                onProgress: { report in
                    if let fraction = report.fraction { lastAlignFraction = fraction }
                    progress(
                        Self.queueStatus(forAlignmentFraction: lastAlignFraction),
                        Self.queueProgress(forAlignmentFraction: lastAlignFraction),
                        report.message,
                        indeterminate: report.fraction == nil)
                })
            self?.refresh()
        })
    }

    // MARK: - Alignment Progress Mapping

    /// Where the align pipeline picks up in a queue item's 0…1 budget. Import
    /// owns everything below it.
    static let alignBandStart = 0.10

    /// The queue item's overall progress for a given alignment fraction.
    ///
    /// Alignment owns the whole band above ``alignBandStart``, so a book that
    /// is halfway through transcription reads as roughly halfway through the
    /// queue item too, rather than pinned to whichever constant the stage
    /// happened to be labelled with.
    static func queueProgress(forAlignmentFraction fraction: Double) -> Double {
        let clamped = min(1.0, max(0.0, fraction))
        return alignBandStart + (1.0 - alignBandStart) * clamped
    }

    /// The queue status — and therefore the row's icon — for a given alignment
    /// fraction. Crossing from transcription into matching flips the icon from
    /// a waveform to text, which is a second, glanceable signal that the run is
    /// moving even when the reader isn't watching the percentage.
    static func queueStatus(forAlignmentFraction fraction: Double) -> BatchItemStatus {
        fraction < MacAlignmentService.transcribeEnd ? .transcribing : .aligning
    }

    // MARK: - Adapters

    /// Thin adapter around `EPUBImportCoordinator`: parses chapters + duration
    /// from the audio file, then persists the companion EPUB's blocks into the
    /// shared database under the directory-derived audiobook ID.
    ///
    /// `EPUBImportCoordinator.importEPUB` propagates file/copy/parse failures.
    /// After awaiting the import we still verify blocks were actually persisted
    /// and throw when none were, letting `BatchQueueRunner.drain` record the item
    /// as `.failed`.
    private func importBook(
        audioURL: URL, epubURL: URL, audiobookID: String, dbService: DatabaseService
    ) async throws {
        let folderURL = audioURL.deletingLastPathComponent()
        let asset = AVURLAsset(url: audioURL)
        let chapters = await ChapterService.parseChapters(from: asset)
        let duration = try? await asset.load(.duration).seconds

        _ = try await EPUBImportCoordinator.importEPUB(
            from: epubURL,
            to: folderURL,
            databaseService: dbService,
            chapters: chapters,
            duration: duration.flatMap { $0.isFinite ? $0 : nil })

        // Verify the import actually produced blocks. `importEPUB` keys off
        // `folderURL.absoluteString`, which equals `audiobookID` here.
        let blockCount = (try? EPubBlockDAO(db: dbService.writer).count(for: audiobookID)) ?? 0
        guard blockCount > 0 else {
            throw BatchProcessingError.emptyImport(audioURL.lastPathComponent)
        }
    }

    /// Imports a standalone document's blocks (no audio) under `audiobookID`,
    /// reusing the same auto-import scanners as the reader with no audio
    /// chapters/duration. EPUBs, PDFs, and text files are imported in place
    /// without folder-level companion operations. Throws on import failure or
    /// if zero blocks were persisted, so the runner marks the item `.failed`
    /// rather than completing an empty book.
    private func importDocumentOnly(
        documentURL: URL, audiobookID: String, dbService: DatabaseService
    ) async throws {
        // Create the parent `audiobook` row FIRST. `epub_block` has a NOT-NULL
        // FK to `audiobook` (ON DELETE CASCADE, Schema V5), and — unlike the
        // align path, where the player's folder-load persists it — nothing else
        // creates it for a text-only narrate item. Without it every block insert
        // fails the FK and the import silently yields zero blocks. INSERT-OR-
        // REPLACE via `save`, so it's idempotent across re-runs.
        try AudiobookDAO(db: dbService.writer).save(
            AudiobookRecord(
                id: audiobookID,
                title: documentURL.deletingPathExtension().lastPathComponent,
                author: nil,
                duration: 0,
                fileCount: 0,
                addedAt: Date().ISO8601Format()))

        // Import in place under the per-file `audiobookID`. Text files
        // (.md/.markdown/.txt/.text) are handled by `TextAutoImportScanner`,
        // PDFs by `PDFAutoImportScanner`, and EPUBs by `EPUBAutoImportScanner`
        // directly (without folder-level companion operations). All three key
        // blocks off the file's own URL so multiple files in one folder don't
        // collide on a shared parent-dir id.
        let ext = documentURL.pathExtension.lowercased()
        if ["md", "markdown", "txt", "text"].contains(ext) {
            _ = await TextAutoImportScanner.importTextFile(
                textURL: documentURL, audiobookID: audiobookID, databaseService: dbService,
                force: true)
        } else if ext == "pdf" {
            // `force: true` matches the headless runner: a queued narrate item is
            // an explicit request, so re-running it must re-extract rather than
            // silently skip on the "blocks already exist" fast path.
            let imported = await PDFAutoImportScanner.importPDFFile(
                pdfURL: documentURL,
                audiobookID: audiobookID,
                databaseService: dbService,
                chapters: [],
                duration: nil,
                force: true)
            guard imported else {
                throw BatchProcessingError.emptyImport(documentURL.lastPathComponent)
            }
        } else {
            let outcome = await EPUBAutoImportScanner.importEPUBFileOutcome(
                epubURL: documentURL,
                audiobookID: audiobookID,
                databaseService: dbService,
                chapters: [],
                duration: nil,
                force: true)
            switch outcome {
            case .imported, .alreadyImported:
                break
            case .deferred:
                throw DatabaseWorkDeferred()
            case .failed(let url, let underlying):
                throw EPUBImportCoordinator.ImportError.scannerFailed(
                    url, underlying: underlying)
            }
        }
        let blockCount = (try? EPubBlockDAO(db: dbService.writer).count(for: audiobookID)) ?? 0
        guard blockCount > 0 else {
            throw BatchProcessingError.emptyImport(documentURL.lastPathComponent)
        }
    }

    /// Finds the EPUB companion living alongside `audioURL` (same directory).
    private func companionEPUB(for audioURL: URL) -> URL? {
        let dir = audioURL.deletingLastPathComponent()
        let siblings =
            (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles)) ?? []
        return siblings.first { $0.pathExtension.lowercased() == "epub" }
    }

    enum BatchProcessingError: LocalizedError {
        case cannotAccessFile(String)
        case noCompanion(String)
        case emptyImport(String)

        var errorDescription: String? {
            switch self {
            case .cannotAccessFile(let name):
                return "Cannot access \(name) — security-scoped access denied."
            case .noCompanion(let name):
                return "No EPUB companion found alongside \(name)."
            case .emptyImport(let name):
                return "EPUB import produced no blocks for \(name) — the import failed."
            }
        }
    }
}
