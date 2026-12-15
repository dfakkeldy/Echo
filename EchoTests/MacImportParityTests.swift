// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

/// Structural tests for macOS document-import parity. The `Echo macOS` target is
/// not compiled into EchoTests, so we assert against source text via `MacSource`.
/// Import work reuses the shared, macOS-clean auto-import scanners.
struct MacImportParityTests {

    @Test func folderLoadPersistsAudiobookAndTrackRecords() throws {
        let src = try MacSource.read("Views/MacPlayerModel.swift")
        #expect(
            src.contains(
                "persistFolderAudiobookToSQL(folderURL: folderURL, audioFiles: audioFiles)"),
            "MacPlayerModel.loadFolder must persist the opened folder to SQL after audio discovery."
        )
        #expect(
            src.contains("AudiobookDAO(db: db.writer)") && src.contains("TrackDAO(db: db.writer)"),
            "Folder persistence must use the shared audiobook and track DAOs.")
        #expect(
            src.contains("let audiobookID = folderURL.absoluteString"),
            "The persisted AudiobookRecord ID must match MacPlayerModel.audiobookID.")
        #expect(
            src.contains("id: audioURL.absoluteString")
                && src.contains("filePath: audioURL.absoluteString"),
            "Persisted TrackRecord IDs must remain compatible with macOS URL-string track IDs.")
    }

    @Test func batchNarrationImportsPDFsThroughTheSharedScanner() throws {
        let src = try MacSource.read("Services/MacBatchProcessingService.swift")
        // Anchored on the whole call, not on "force: true" alone — that fragment
        // appears three times in this file, so a bare match would be vacuous.
        #expect(
            src.contains(
                "PDFAutoImportScanner.importPDFFile(pdfURL: documentURL, audiobookID: audiobookID, databaseService: dbService, chapters: [], duration: nil, force: true)"
            ),
            "A queued PDF must import through the shared PDF scanner with force: true (matching the headless runner), not fall through to the EPUB coordinator."
        )
        #expect(
            src.contains("TextAutoImportScanner.importTextFile")
                && src.contains(
                    "EPUBAutoImportScanner.importEPUBFileOutcome(epubURL: documentURL, audiobookID: audiobookID, databaseService: dbService, chapters: [], duration: nil, force: true)"
                )
                && !src.contains(
                    "EPUBImportCoordinator.importEPUB(from: documentURL, to: documentURL"),
            "The PDF branch must sit alongside the existing text and direct EPUB scanner branches without running folder-level coordinator import on a single document."
        )
    }

    @Test func batchNarrationAcceptsPDFSelections() throws {
        let scanner = try MacSource.read("Services/FolderAudioScanner.swift")
        #expect(
            scanner.contains("narratableDocumentExtensions: Set<String> = [\"epub\", \"pdf\"]")
                && scanner.contains(
                    "for documentURL in scanForNarratableDocuments(in: folderURL)"),
            "A narrate folder sweep must enqueue PDFs alongside EPUBs.")

        // `showOpenPanel` lists `.pdf` too, so this anchors on the narrate panel's
        // own assignment rather than a bare ".pdf".
        let app = try MacSource.read("Echo_macOSApp.swift")
        #expect(
            app.contains("func chooseDocumentsToNarrate()")
                && app.contains(
                    "panel.allowedContentTypes = [UTType(filenameExtension: \"epub\") ?? .data, .pdf,"
                ),
            "The narrate open panel must offer PDF, or a PDF can never be selected in the first place."
        )
        #expect(
            app.contains(
                "narratableFileExtensions: Set<String> = [\"epub\", \"pdf\", \"md\", \"markdown\", \"txt\", \"text\"]"
            ),
            "The single-file narrate gate must accept .pdf, or the panel selection is silently dropped."
        )
        #expect(
            app.contains("FolderAudioScanner.enqueueDocumentsForNarration"),
            "Folder selections must route through the generalized document sweep.")
    }

    @Test func folderLoadImportsSiblingEPUBAndPDFDocuments() throws {
        let src = try MacSource.read("Views/MacPlayerModel.swift")
        #expect(
            src.contains(
                "prepareCompanionDocumentImport(folderURL: folderURL, audioFiles: audioFiles)"),
            "MacPlayerModel.loadFolder must schedule sibling document import with every discovered audio file."
        )
        #expect(
            src.contains("EPUBAutoImportScanner.scanAndImportIfNeeded")
                && src.contains("PDFAutoImportScanner.scanAndImportIfNeeded"),
            "Folder document import must reuse the shared EPUB and PDF scanner paths.")
        #expect(
            src.contains("if didImportEPUB || didImportPDF")
                && src.contains("self?.bumpDocumentIngestionTrigger()"),
            "The document ingestion trigger must bump when either companion import succeeds.")
        #expect(
            src.contains("let didStart = folderURL.startAccessingSecurityScopedResource()")
                && src.contains(
                    "defer { if didStart { folderURL.stopAccessingSecurityScopedResource() } }"),
            "Asynchronous companion scanning must balance folder security-scoped access.")
    }

    @Test func folderCompanionImportBuildsWholeBookContextForMultiTrackFolders() throws {
        let src = try MacSource.read("Views/MacPlayerModel.swift")
        let loadFolder = try sourceSection(
            in: src,
            from: "func loadFolder",
            to: "private func persistFolderAudiobookToSQL")
        let pendingImport = try sourceSection(
            in: src,
            from: "private struct PendingCompanionDocumentImport",
            to: "private struct CompanionDocumentImportContext")
        let contextBuilder = try sourceSection(
            in: src,
            from: "private func companionDocumentImportContext",
            to: "private func importCompanionDocumentsIfNeeded")
        let companionImport = try sourceSection(
            in: src,
            from: "private func importCompanionDocumentsIfNeeded",
            to: "func openLibraryBook")

        #expect(
            loadFolder.contains(
                "prepareCompanionDocumentImport(folderURL: folderURL, audioFiles: audioFiles)"),
            "Folder audio import must queue every discovered track for companion context aggregation."
        )
        #expect(
            !loadFolder.contains(
                "prepareCompanionDocumentImport(folderURL: folderURL, audioURL: audioFiles[currentTrackIndex])"
            ),
            "Multi-track companion import must not limit context to the selected/current track.")
        #expect(
            pendingImport.contains("let audioFiles: [URL]"),
            "Pending companion imports must retain the full folder track list, not only one audio URL."
        )
        #expect(
            src.contains("CompanionDocumentImportContext")
                && src.contains(
                    "importPendingCompanionDocumentsIfNeeded(for: url, loadedChapters: parsed, loadedDuration: loadedDuration)"
                ),
            "MacPlayerModel must defer companion import until the selected file has loaded parsed chapters and duration."
        )
        #expect(
            contextBuilder.contains("audioFiles.count <= 1")
                && contextBuilder.contains("loadedChapters: loadedChapters"),
            "Single-file folders must preserve the currently loaded file's parsed chapter context.")
        #expect(
            contextBuilder.contains("for audioFile in audioFiles")
                && contextBuilder.contains("var totalDuration: TimeInterval = 0")
                && contextBuilder.contains("let cumulativeOffset = totalDuration"),
            "Multi-track folders must aggregate every audio file with a running whole-book offset.")
        #expect(
            contextBuilder.contains("startSeconds: cumulativeOffset + chapter.startSeconds")
                && contextBuilder.contains("endSeconds: cumulativeOffset + chapter.endSeconds"),
            "Embedded track chapters must be shifted into whole-book time before EPUB/PDF import.")
        #expect(
            contextBuilder.contains("title: audioFile.deletingPathExtension().lastPathComponent")
                && contextBuilder.contains("duration: totalDuration > 0 ? totalDuration : nil"),
            "Tracks without embedded chapters need fallback track windows and the scanners need total duration."
        )
        #expect(
            companionImport.contains("chapters: context.chapters")
                && companionImport.contains("duration: context.duration"),
            "EPUB/PDF companion scanners must receive the whole-book audio context snapshot.")
        #expect(
            !companionImport.contains("chapters: []")
                && !companionImport.contains("duration: nil"),
            "Folder audio companion import must not call scanners with empty chapters and nil duration."
        )
    }

    @Test func modelOpensAudiolessDocuments() throws {
        let src = try MacSource.read("Views/MacPlayerModel.swift")
        #expect(
            src.contains("func loadAudiolessDocument("),
            "MacPlayerModel must open standalone EPUB/PDF/text as audio-less study books.")
        #expect(
            src.contains("EPUBAutoImportScanner.importEPUBFile")
                && src.contains("PDFAutoImportScanner.importPDFFile")
                && src.contains("TextAutoImportScanner.importTextFile"),
            "Audio-less open must reuse the shared EPUB/PDF/text auto-import scanners.")
        #expect(
            src.contains("bumpDocumentIngestionTrigger()"),
            "After import the model must bump the ingestion trigger so the reader populates.")
        #expect(
            src.contains("let identityURL = audiobookIdentityURL ?? url")
                && src.contains("let audiobookID = identityURL.absoluteString")
                && src.contains("folderURL = identityURL"),
            "Audio-less Library opens must keep the durable container identity separate from the readable child document."
        )
        #expect(
            src.contains("if alreadyImported")
                && src.contains("EPubBlockDAO(db: db.writer).count(for: audiobookID)"),
            "Opening an already-imported generated anthology must surface existing blocks without re-importing them."
        )
        #expect(
            src.contains("AudiobookDAO(db: db.writer).get(audiobookID)")
                && src.contains("let baseTitle = record?.title")
                && src.contains("loadLibraryCover(path: record?.coverArtPath"),
            "Audio-less Library opens must restore shelf-owned title and cover metadata from the existing record."
        )
    }

    @Test func primaryClickAndContextMenuUseTheSameLibraryDispatcher() throws {
        let src = try MacSource.read("Views/MacLibraryView.swift")
        #expect(
            src.contains("libraryVM.open(book)"),
            "The primary row click must enter LibraryViewModel.open.")
        #expect(
            src.contains("onSelectEdition: { libraryVM.open($0) }"),
            "Context-menu edition Open must enter the same LibraryViewModel dispatcher.")
    }

    @Test func openPanelAcceptsDocuments() throws {
        let src = try MacSource.read("Echo_macOSApp.swift")
        #expect(
            src.contains("loadAudiolessDocument(url:"),
            "The Open panel must route EPUB/PDF/text files to the audio-less document loader.")
        #expect(
            src.contains("documentExtensions"),
            "The Open panel must distinguish document files from audio by extension.")
    }

    private func sourceSection(in source: String, from startMarker: String, to endMarker: String)
        throws -> String
    {
        guard let start = source.range(of: startMarker) else {
            throw MacImportParitySourceError.missingMarker(startMarker)
        }
        guard let end = source[start.upperBound...].range(of: endMarker) else {
            throw MacImportParitySourceError.missingMarker(endMarker)
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }
}

private enum MacImportParitySourceError: Error {
    case missingMarker(String)
}
