// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import GRDB
import PDFKit
import os.log

/// Coordinates the file-level operations of importing a PDF into an audiobook folder
enum PDFImportCoordinator {
    private static let logger = Logger(category: "PDFImportCoordinator")

    struct ImportResult {
        let sourceURL: URL
        let destinationURL: URL
        let audiobookID: String
        let copiedFile: Bool
    }

    enum ImportError: LocalizedError {
        case sourceUnavailable(URL, underlying: Error?)
        case targetUnavailable(URL, underlying: Error?)
        case copyFailed(source: URL, destination: URL, underlying: Error)
        case databaseCleanupFailed(audiobookID: String, underlying: Error)
        case unreadableDocument(URL)
        case scannerFailed(URL, underlying: Error?)

        nonisolated var errorDescription: String? {
            switch self {
            case .sourceUnavailable(let url, let underlying):
                if let underlying {
                    return
                        "Could not read \(url.lastPathComponent): \(underlying.localizedDescription)"
                }
                return "Could not read \(url.lastPathComponent)."
            case .targetUnavailable(let url, let underlying):
                if let underlying {
                    return "Could not access the book folder: \(underlying.localizedDescription)"
                }
                return "Could not access the book folder at \(url.lastPathComponent)."
            case .copyFailed(let source, _, let underlying):
                return
                    "Could not copy \(source.lastPathComponent): \(underlying.localizedDescription)"
            case .databaseCleanupFailed(_, let underlying):
                return
                    "Could not clear the previous document import: \(underlying.localizedDescription)"
            case .unreadableDocument(let url):
                return "Could not open \(url.lastPathComponent) as a PDF."
            case .scannerFailed(let url, let underlying):
                if let underlying {
                    return
                        "Echo copied \(url.lastPathComponent), but could not import its text: \(underlying.localizedDescription)"
                }
                return "Echo copied \(url.lastPathComponent), but could not import its text."
            }
        }
    }

    /// Copies a PDF file into the audiobook folder (if not already there).
    /// Also clears previous document blocks and imports readable PDF text.
    @discardableResult
    static func importPDF(
        from sourceURL: URL,
        to folderURL: URL,
        databaseService: DatabaseService,
        chapters: [Chapter],
        duration: TimeInterval?,
        audiobookID explicitAudiobookID: String? = nil
    ) async throws -> ImportResult {
        let didStartSource = sourceURL.startAccessingSecurityScopedResource()
        defer { if didStartSource { sourceURL.stopAccessingSecurityScopedResource() } }

        let didStartFolder = folderURL.startAccessingSecurityScopedResource()
        defer { if didStartFolder { folderURL.stopAccessingSecurityScopedResource() } }

        try validateReadableSource(sourceURL)
        try await validatePDFDocument(sourceURL)

        var isDir: ObjCBool = false
        let targetFolder =
            FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir)
                && isDir.boolValue
            ? folderURL
            : folderURL.deletingLastPathComponent()

        let didStartTarget =
            targetFolder != folderURL ? targetFolder.startAccessingSecurityScopedResource() : false
        defer { if didStartTarget { targetFolder.stopAccessingSecurityScopedResource() } }

        try validateTargetFolder(targetFolder)

        let destinationURL = targetFolder.appendingPathComponent(sourceURL.lastPathComponent)

        let standardizedSource = sourceURL.resolvingSymlinksInPath().standardized
        let standardizedDest = destinationURL.resolvingSymlinksInPath().standardized
        let shouldCopy = standardizedDest.path != standardizedSource.path
        let importURL: URL
        if shouldCopy {
            let stagedURL = stagingURL(in: targetFolder, basedOn: sourceURL)
            try copyCoordinatedItem(from: sourceURL, to: stagedURL)
            importURL = stagedURL
        } else {
            importURL = sourceURL
        }

        if shouldCopy { copyReadAlongFile(from: sourceURL, to: destinationURL) }

        let audiobookID = explicitAudiobookID ?? folderURL.absoluteString

        let importOutcome = await PDFAutoImportScanner.importPDFFileOutcome(
            pdfURL: importURL,
            audiobookID: audiobookID,
            databaseService: databaseService,
            chapters: chapters,
            duration: duration,
            force: true,
            finalizerFileURL: destinationURL
        )
        switch importOutcome {
        case .imported:
            break
        case .noReadableText:
            do {
                try await clearExistingDocumentBlocks(
                    audiobookID: audiobookID,
                    databaseService: databaseService
                )
            } catch {
                if shouldCopy {
                    try? FileManager.default.removeItem(at: importURL)
                }
                throw error
            }
            break
        case .alreadyImported:
            break
        case .unreadable(_, let underlying), .failed(_, let underlying):
            if shouldCopy {
                try? FileManager.default.removeItem(at: importURL)
            }
            throw ImportError.scannerFailed(importURL, underlying: underlying)
        }

        let finalURL = finalizeSuccessfulImport(
            importURL: importURL,
            destinationURL: destinationURL,
            targetFolder: targetFolder,
            sourceURL: sourceURL,
            shouldMoveStagedFile: shouldCopy
        )

        return ImportResult(
            sourceURL: sourceURL,
            destinationURL: finalURL,
            audiobookID: audiobookID,
            copiedFile: shouldCopy
        )
    }

    /// Brings the PDF's read-along file along when one sits beside the source
    /// (`PDFReadAlongFile`). Best-effort: without it the PDF imports through
    /// text extraction, and a picker grant may not cover the sibling file.
    private static func copyReadAlongFile(from sourceURL: URL, to destinationURL: URL) {
        let source = PDFReadAlongFile.url(forPDF: sourceURL)
        let destination = PDFReadAlongFile.url(forPDF: destinationURL)
        // An iCloud placeholder isn't readable yet; the coordinated copy downloads it.
        let placeholder = PDFReadAlongFile.placeholderURL(for: source)
        guard
            FileManager.default.isReadableFile(atPath: source.path)
                || FileManager.default.fileExists(atPath: placeholder.path)
        else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try copyCoordinatedItem(from: source, to: destination)
        } catch {
            logger.error("Could not copy the PDF's read-along file: \(error.localizedDescription)")
        }
    }

    private static func validateReadableSource(_ sourceURL: URL) throws {
        do {
            guard try sourceURL.checkResourceIsReachable() else {
                throw ImportError.sourceUnavailable(sourceURL, underlying: nil)
            }
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.sourceUnavailable(sourceURL, underlying: error)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir),
            !isDir.boolValue,
            FileManager.default.isReadableFile(atPath: sourceURL.path)
        else {
            throw ImportError.sourceUnavailable(sourceURL, underlying: nil)
        }
    }

    private static func validatePDFDocument(_ sourceURL: URL) async throws {
        let canOpen = await Task.detached(priority: .userInitiated) {
            PDFDocument(url: sourceURL) != nil
        }.value

        guard canOpen else {
            throw ImportError.unreadableDocument(sourceURL)
        }
    }

    private static func validateTargetFolder(_ targetFolder: URL) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetFolder.path, isDirectory: &isDir),
            isDir.boolValue
        else {
            throw ImportError.targetUnavailable(targetFolder, underlying: nil)
        }
    }

    private static func clearExistingDocumentBlocks(
        audiobookID: String,
        databaseService: DatabaseService
    ) async throws {
        do {
            try await databaseService.writer.write { database in
                try EPubTOCEntryRecord
                    .filter(Column("audiobook_id") == audiobookID)
                    .deleteAll(database)
                try EPubBlockRecord
                    .filter(Column("audiobook_id") == audiobookID)
                    .deleteAll(database)
            }
        } catch {
            logger.error("Failed to clear existing document blocks: \(error.localizedDescription)")
            throw ImportError.databaseCleanupFailed(audiobookID: audiobookID, underlying: error)
        }
    }

    private static func stagingURL(in targetFolder: URL, basedOn sourceURL: URL) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension
        return
            targetFolder
            .appendingPathComponent("\(base).echo-import-\(UUID().uuidString)")
            .appendingPathExtension(ext)
    }

    private static func copyCoordinatedItem(from sourceURL: URL, to destinationURL: URL) throws {
        var copyError: Error?
        let coordinator = NSFileCoordinator()
        var coordinatorError: NSError?
        coordinator.coordinate(
            readingItemAt: sourceURL, options: .withoutChanges, error: &coordinatorError
        ) { url in
            do {
                try FileManager.default.copyItem(at: url, to: destinationURL)
            } catch {
                copyError = error
            }
        }
        if let error = copyError ?? coordinatorError {
            logger.error("Failed to copy PDF into folder: \(error.localizedDescription)")
            throw ImportError.copyFailed(
                source: sourceURL, destination: destinationURL, underlying: error)
        }
        logger.info("Successfully staged PDF at \(destinationURL.path)")
    }

    /// Moves a staged copy to its final destination without deleting sibling
    /// documents in the target folder. Only Echo-owned orphaned staging files
    /// (`*.echo-import-*`) and an existing file with the exact destination name
    /// are touched.
    private static func finalizeSuccessfulImport(
        importURL: URL,
        destinationURL: URL,
        targetFolder: URL,
        sourceURL: URL,
        shouldMoveStagedFile: Bool
    ) -> URL {
        let excludedPaths: Set<String> = [
            sourceURL.resolvingSymlinksInPath().standardized.path,
            importURL.resolvingSymlinksInPath().standardized.path,
        ]
        removeOrphanedStagingFiles(in: targetFolder, excluding: excludedPaths)

        guard shouldMoveStagedFile else { return importURL }

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(
                    destinationURL,
                    withItemAt: importURL
                )
                logger.info("Successfully finalized PDF at \(destinationURL.path)")
                return destinationURL
            }
            try FileManager.default.moveItem(at: importURL, to: destinationURL)
            logger.info("Successfully finalized PDF at \(destinationURL.path)")
            return destinationURL
        } catch {
            logger.error("Failed to finalize PDF import: \(error.localizedDescription)")
            return importURL
        }
    }

    private static func removeOrphanedStagingFiles(
        in targetFolder: URL,
        excluding excludedPaths: Set<String>
    ) {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: targetFolder.path)
        else { return }
        for file in files {
            let lower = file.lowercased()
            guard lower.contains(".echo-import-"),
                lower.hasSuffix(".epub") || lower.hasSuffix(".pdf")
            else { continue }
            let fileURL = targetFolder.appendingPathComponent(file)
            let standardizedPath = fileURL.resolvingSymlinksInPath().standardized.path
            guard !excludedPaths.contains(standardizedPath) else { continue }
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}
