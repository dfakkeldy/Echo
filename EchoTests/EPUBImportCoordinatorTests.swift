// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import GRDB
import Testing

@testable import Echo

private final class EPUBCoordinatorFixtureLocator {}

@MainActor
struct EPUBImportCoordinatorTests {
    @Test func cancelledImportPreservesExistingCompanionAndRemovesUnusedStage() async throws {
        let database = try DatabaseService(inMemory: ())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("book")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("new.epub")
        let existing = target.appendingPathComponent("old.epub")
        try Data("source".utf8).write(to: source)
        try Data("existing".utf8).write(to: existing)

        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await EPUBImportCoordinator.importEPUB(
                from: source, to: target, databaseService: database,
                chapters: [], duration: nil, networkPolicy: .localOnly)
        }
        await #expect(throws: DatabaseWorkDeferred.self) { _ = try await task.value }
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
        #expect(try Data(contentsOf: source) == Data("source".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path) == ["old.epub"])
    }

    private var fixtureChapters: [Chapter] {
        [
            Chapter(
                index: 0, title: "Chapter One", startSeconds: 0, endSeconds: 1800, isEnabled: true
            ),
            Chapter(
                index: 1, title: "Chapter Two", startSeconds: 1800, endSeconds: 3600,
                isEnabled: true
            ),
        ]
    }

    @Test("Same-folder import preserves the source EPUB file")
    func preservesSourceWhenSameFolder() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let epubURL = tmpDir.appendingPathComponent("test.epub")
        try Data("fake epub content".utf8).write(to: epubURL)

        #expect(FileManager.default.fileExists(atPath: epubURL.path))

        do {
            _ = try await EPUBImportCoordinator.importEPUB(
                from: epubURL,
                to: tmpDir,
                databaseService: db,
                chapters: [],
                duration: nil
            )
            Issue.record("Expected fake EPUB payload to report scanner failure.")
        } catch EPUBImportCoordinator.ImportError.scannerFailed(let url, let underlying) {
            #expect(url == epubURL)
            #expect(underlying != nil)
        } catch {
            Issue.record("Expected scanner failure, got \(error).")
        }

        // Source must still exist — same-folder imports skip the copy.
        #expect(FileManager.default.fileExists(atPath: epubURL.path))
    }

    @Test("Failed outside-folder EPUB import preserves existing document and source")
    func failedOutsideFolderImportPreservesExistingDocumentAndSource() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Pre-existing EPUB in the folder should survive.
        let oldURL = tmpDir.appendingPathComponent("old.epub")
        try Data("old".utf8).write(to: oldURL)

        // Source EPUB outside the folder.
        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = outerDir.appendingPathComponent("new.epub")
        try Data("new".utf8).write(to: sourceURL)

        do {
            _ = try await EPUBImportCoordinator.importEPUB(
                from: sourceURL,
                to: tmpDir,
                databaseService: db,
                chapters: [],
                duration: nil
            )
            Issue.record("Expected fake EPUB payload to report scanner failure.")
        } catch EPUBImportCoordinator.ImportError.scannerFailed(let url, let underlying) {
            #expect(url.deletingLastPathComponent() == tmpDir)
            #expect(url.pathExtension == "epub")
            #expect(url.lastPathComponent.hasPrefix("new.echo-import-"))
            #expect(underlying != nil)
        } catch {
            Issue.record("Expected scanner failure, got \(error).")
        }

        // Failed imports must not clean up the existing companion document.
        #expect(FileManager.default.fileExists(atPath: oldURL.path))

        let destURL = tmpDir.appendingPathComponent("new.epub")
        // The failed staged copy is removed and never promoted to the final file.
        #expect(!FileManager.default.fileExists(atPath: destURL.path))

        // Source at original location is preserved.
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    @Test("Failed same-name EPUB import preserves existing destination")
    func failedSameNameImportPreservesExistingDestination() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Pre-existing file at destination with same name.
        let existingURL = tmpDir.appendingPathComponent("book.epub")
        try Data("old content".utf8).write(to: existingURL)

        // Source outside folder with same filename.
        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = outerDir.appendingPathComponent("book.epub")
        try Data("new content".utf8).write(to: sourceURL)

        do {
            _ = try await EPUBImportCoordinator.importEPUB(
                from: sourceURL,
                to: tmpDir,
                databaseService: db,
                chapters: [],
                duration: nil
            )
            Issue.record("Expected fake EPUB payload to report scanner failure.")
        } catch EPUBImportCoordinator.ImportError.scannerFailed(let url, let underlying) {
            #expect(url.deletingLastPathComponent() == tmpDir)
            #expect(url.pathExtension == "epub")
            #expect(url.lastPathComponent.hasPrefix("book.echo-import-"))
            #expect(underlying != nil)
        } catch {
            Issue.record("Expected scanner failure, got \(error).")
        }

        // Destination still holds the old content because the staged import failed.
        #expect(FileManager.default.fileExists(atPath: existingURL.path))
        let content = try Data(contentsOf: existingURL)
        #expect(String(data: content, encoding: .utf8) == "old content")
    }

    @Test("Outside-folder EPUB import reads final-name alignment sidecar")
    func outsideFolderImportReadsFinalNameAlignmentSidecar() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let learningDB = try DatabaseService(inMemory: ())
        let learningDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: learningDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: learningDir) }

        let learningEPUB = learningDir.appendingPathComponent("minimal-book.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: learningEPUB)
        try Data("[]".utf8).write(
            to: learningDir.appendingPathComponent("minimal-book.alignment.json")
        )
        let learningID = learningDir.absoluteString
        try learningDB.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Fixture', 3600)",
                arguments: [learningID]
            )
        }
        _ = await EPUBAutoImportScanner.importEPUBFile(
            epubURL: learningEPUB,
            audiobookID: learningID,
            databaseService: learningDB,
            chapters: fixtureChapters,
            duration: 3600,
            force: true
        )
        let learnedBlockID = try #require(
            EPubBlockDAO(db: learningDB.writer).visibleBlocks(for: learningID).first?.id
        )
        let portableSuffix = AlignmentSidecar.portableSuffix(of: learnedBlockID)

        let db = try DatabaseService(inMemory: ())
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = outerDir.appendingPathComponent("minimal-book.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: sourceURL)
        let sidecar = [
            AlignmentSidecar.Anchor(blockId: portableSuffix, timestamp: 123.5, confidence: 1.0)
        ]
        try JSONEncoder().encode(sidecar).write(
            to: tmpDir.appendingPathComponent("minimal-book.alignment.json")
        )
        let audiobookID = tmpDir.absoluteString
        try db.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Fixture', 3600)",
                arguments: [audiobookID]
            )
        }

        let result = try await EPUBImportCoordinator.importEPUB(
            from: sourceURL,
            to: tmpDir,
            databaseService: db,
            chapters: fixtureChapters,
            duration: 3600
        )

        #expect(result.destinationURL == tmpDir.appendingPathComponent("minimal-book.epub"))
        let expectedLocalID = AlignmentSidecar.localBlockID(
            portableSuffix,
            audiobookID: audiobookID
        )
        let anchors = try AlignmentAnchorDAO(db: db.writer).anchors(for: audiobookID)
        #expect(
            anchors.contains {
                $0.epubBlockID == expectedLocalID && abs($0.audioTime - 123.5) < 0.001
            }
        )
    }

    @Test("Missing EPUB source reports a typed source error")
    func missingSourceThrowsSourceUnavailable() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let missingURL = tmpDir.appendingPathComponent("missing.epub")

        do {
            _ = try await EPUBImportCoordinator.importEPUB(
                from: missingURL,
                to: tmpDir,
                databaseService: db,
                chapters: [],
                duration: nil
            )
            Issue.record("Expected missing source to throw.")
        } catch EPUBImportCoordinator.ImportError.sourceUnavailable(let url, _) {
            #expect(url == missingURL)
        } catch {
            Issue.record("Expected sourceUnavailable, got \(error).")
        }
    }

    @Test("EPUB folder import preserves sibling EPUB and PDF files")
    func epubImportPreservesSiblingEPUBAndPDFDocuments() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let db = try DatabaseService(inMemory: ())
        let bookFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-siblings-book-\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-siblings-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bookFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: bookFolder)
            try? FileManager.default.removeItem(at: sourceFolder)
        }

        let siblingEPUB = bookFolder.appendingPathComponent("SiblingBook.epub")
        let siblingPDF = bookFolder.appendingPathComponent("CompanionNotes.pdf")
        let orphanedStage = bookFolder.appendingPathComponent("old.echo-import-stale.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: siblingEPUB)
        let generatedPDF = try TestPDFFixture.singleChapter(in: sourceFolder)
        try FileManager.default.moveItem(at: generatedPDF, to: siblingPDF)
        try Data("stale-stage".utf8).write(to: orphanedStage)

        let incomingEPUB = sourceFolder.appendingPathComponent("NewBook.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: incomingEPUB)

        let audiobookID = bookFolder.absoluteString
        try db.write { conn in
            try conn.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Book', 600)",
                arguments: [audiobookID]
            )
        }

        let result = try await EPUBImportCoordinator.importEPUB(
            from: incomingEPUB,
            to: bookFolder,
            databaseService: db,
            chapters: [],
            duration: 600,
            audiobookID: audiobookID
        )

        #expect(result.destinationURL == bookFolder.appendingPathComponent("NewBook.epub"))
        #expect(FileManager.default.fileExists(atPath: result.destinationURL.path))
        #expect(FileManager.default.fileExists(atPath: siblingEPUB.path))
        #expect(FileManager.default.fileExists(atPath: siblingPDF.path))
        #expect(!FileManager.default.fileExists(atPath: orphanedStage.path))
    }

    @Test("In-place EPUB import in a shared folder preserves sibling EPUB and PDF files")
    func inPlaceEPUBImportInSharedFolderPreservesSiblingDocuments() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let db = try DatabaseService(inMemory: ())
        let sharedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-inplace-shared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let docA = sharedDir.appendingPathComponent("A.epub")
        let docB = sharedDir.appendingPathComponent("B.epub")
        let docC = sharedDir.appendingPathComponent("C.pdf")
        try FileManager.default.copyItem(at: fixtureURL, to: docA)
        try FileManager.default.copyItem(at: fixtureURL, to: docB)
        let generatedPDF = try TestPDFFixture.singleChapter(in: sharedDir)
        try FileManager.default.moveItem(at: generatedPDF, to: docC)

        let audiobookID = docA.absoluteString
        try db.write { conn in
            try conn.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'A', 0)",
                arguments: [audiobookID]
            )
        }

        let result = try await EPUBImportCoordinator.importEPUB(
            from: docA,
            to: docA,
            databaseService: db,
            chapters: [],
            duration: nil
        )

        #expect(!result.copiedFile)
        #expect(FileManager.default.fileExists(atPath: docA.path))
        #expect(FileManager.default.fileExists(atPath: docB.path))
        #expect(FileManager.default.fileExists(atPath: docC.path))
    }

    @Test("Same-name EPUB import replaces only the matching destination and preserves siblings")
    func sameNameEPUBImportReplacesOnlyMatchingDestinationAndPreservesSiblings() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let db = try DatabaseService(inMemory: ())
        let bookFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-samename-book-\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-samename-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bookFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: bookFolder)
            try? FileManager.default.removeItem(at: sourceFolder)
        }

        let existingSameName = bookFolder.appendingPathComponent("book.epub")
        let oldPayload = Data("old-placeholder".utf8)
        try oldPayload.write(to: existingSameName)
        let siblingEPUB = bookFolder.appendingPathComponent("SiblingBook.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: siblingEPUB)
        let siblingPDF = bookFolder.appendingPathComponent("Notes.pdf")
        let generatedPDF = try TestPDFFixture.singleChapter(in: sourceFolder)
        try FileManager.default.moveItem(at: generatedPDF, to: siblingPDF)

        let incomingEPUB = sourceFolder.appendingPathComponent("book.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: incomingEPUB)
        let expectedData = try Data(contentsOf: incomingEPUB)

        let audiobookID = bookFolder.absoluteString
        try db.write { conn in
            try conn.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Book', 600)",
                arguments: [audiobookID]
            )
        }

        let result = try await EPUBImportCoordinator.importEPUB(
            from: incomingEPUB,
            to: bookFolder,
            databaseService: db,
            chapters: [],
            duration: 600,
            audiobookID: audiobookID
        )

        #expect(result.destinationURL == existingSameName)
        #expect(try Data(contentsOf: existingSameName) == expectedData)
        #expect(FileManager.default.fileExists(atPath: siblingEPUB.path))
        #expect(FileManager.default.fileExists(atPath: siblingPDF.path))
    }
}

@MainActor
struct PDFImportCoordinatorTests {

    @Test("Invalid PDF payload fails before copy or cleanup")
    func invalidPDFThrowsBeforeCopyOrCleanup() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let existingURL = tmpDir.appendingPathComponent("existing.pdf")
        try Data("existing".utf8).write(to: existingURL)

        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = outerDir.appendingPathComponent("not-really.pdf")
        try Data("this is not a pdf".utf8).write(to: sourceURL)

        let destURL = tmpDir.appendingPathComponent("not-really.pdf")
        do {
            _ = try await PDFImportCoordinator.importPDF(
                from: sourceURL,
                to: tmpDir,
                databaseService: db,
                chapters: [],
                duration: nil
            )
            Issue.record("Expected invalid PDF payload to report unreadable document.")
        } catch PDFImportCoordinator.ImportError.unreadableDocument(let url) {
            #expect(url == sourceURL)
        } catch {
            Issue.record("Expected unreadable document, got \(error).")
        }

        #expect(!FileManager.default.fileExists(atPath: destURL.path))
        #expect(FileManager.default.fileExists(atPath: existingURL.path))
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    @Test("Valid PDF import returns result and creates blocks")
    func validPDFImportCreatesBlocks() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = try TestPDFFixture.singleChapter(in: outerDir)
        let audiobookID = tmpDir.absoluteString
        try db.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Fixture', 120)",
                arguments: [audiobookID]
            )
        }

        let result = try await PDFImportCoordinator.importPDF(
            from: sourceURL,
            to: tmpDir,
            databaseService: db,
            chapters: [],
            duration: nil
        )

        #expect(result.copiedFile)
        #expect(result.destinationURL == tmpDir.appendingPathComponent(sourceURL.lastPathComponent))

        let blocks = try EPubBlockDAO(db: db.writer).visibleBlocks(for: audiobookID)
        #expect(!blocks.isEmpty)
    }

    @Test("Textless but readable PDF attaches without creating text blocks")
    func textlessPDFImportSucceedsWithoutBlocks() async throws {
        let db = try DatabaseService(inMemory: ())

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let outerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outerDir) }

        let sourceURL = try TestPDFFixture.blank(in: outerDir)
        let audiobookID = tmpDir.absoluteString
        try db.write { db in
            try db.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Fixture', 120)",
                arguments: [audiobookID]
            )
        }
        let staleEPUBURL = tmpDir.appendingPathComponent("stale.epub")
        try Data("stale".utf8).write(to: staleEPUBURL)
        try EPubBlockDAO(db: db.writer).insert(
            EPubBlockRecord(
                id: "stale-block",
                audiobookID: audiobookID,
                spineHref: "stale.xhtml",
                spineIndex: 0,
                blockIndex: 0,
                sequenceIndex: 0,
                blockKind: EPubBlockRecord.Kind.paragraph.rawValue,
                text: "Stale EPUB text",
                htmlContent: nil,
                cardColor: nil,
                chapterThemeColor: nil,
                imagePath: nil,
                chapterIndex: 0,
                isHidden: false,
                hiddenReason: nil,
                isFrontMatter: false,
                wordCount: 3,
                markers: nil,
                textFormats: nil,
                createdAt: nil,
                modifiedAt: nil
            )
        )

        let result = try await PDFImportCoordinator.importPDF(
            from: sourceURL,
            to: tmpDir,
            databaseService: db,
            chapters: [],
            duration: nil
        )

        #expect(result.copiedFile)
        #expect(FileManager.default.fileExists(atPath: result.destinationURL.path))
        // Replacing blocks for this book must not delete sibling documents on disk.
        #expect(FileManager.default.fileExists(atPath: staleEPUBURL.path))

        let blocks = try EPubBlockDAO(db: db.writer).visibleBlocks(for: audiobookID)
        #expect(blocks.isEmpty)
    }

    @Test("PDF folder import preserves sibling EPUB and PDF files")
    func pdfImportPreservesSiblingEPUBAndPDFDocuments() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let db = try DatabaseService(inMemory: ())
        let bookFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-siblings-book-\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-siblings-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bookFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: bookFolder)
            try? FileManager.default.removeItem(at: sourceFolder)
        }

        let siblingEPUB = bookFolder.appendingPathComponent("SiblingBook.epub")
        let siblingPDF = bookFolder.appendingPathComponent("OldNotes.pdf")
        try FileManager.default.copyItem(at: fixtureURL, to: siblingEPUB)
        let existingPDF = try TestPDFFixture.singleChapter(in: bookFolder)
        try FileManager.default.moveItem(at: existingPDF, to: siblingPDF)

        let generatedIncoming = try TestPDFFixture.twoChapters(in: sourceFolder)
        let incomingPDF = sourceFolder.appendingPathComponent("NewCompanion.pdf")
        try FileManager.default.moveItem(at: generatedIncoming, to: incomingPDF)

        let audiobookID = bookFolder.absoluteString
        try db.write { connection in
            try connection.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'PDFBook', 600)",
                arguments: [audiobookID]
            )
        }

        let result = try await PDFImportCoordinator.importPDF(
            from: incomingPDF,
            to: bookFolder,
            databaseService: db,
            chapters: [],
            duration: 600,
            audiobookID: audiobookID
        )

        #expect(result.destinationURL == bookFolder.appendingPathComponent("NewCompanion.pdf"))
        #expect(FileManager.default.fileExists(atPath: result.destinationURL.path))
        #expect(FileManager.default.fileExists(atPath: siblingEPUB.path))
        #expect(FileManager.default.fileExists(atPath: siblingPDF.path))
    }

    @Test("Same-name PDF import replaces only the matching destination and preserves siblings")
    func sameNamePDFImportReplacesOnlyMatchingDestinationAndPreservesSiblings() async throws {
        let fixtureURL = try #require(
            Bundle(for: EPUBCoordinatorFixtureLocator.self)
                .url(forResource: "minimal-book", withExtension: "epub"),
            "minimal-book.epub is missing from the EchoTests bundle resources"
        )

        let db = try DatabaseService(inMemory: ())
        let bookFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-samename-book-\(UUID().uuidString)", isDirectory: true)
        let sourceFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdf-samename-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bookFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: bookFolder)
            try? FileManager.default.removeItem(at: sourceFolder)
        }

        let existingSameName = bookFolder.appendingPathComponent("guide.pdf")
        let oldPDF = try TestPDFFixture.blank(in: bookFolder)
        try FileManager.default.moveItem(at: oldPDF, to: existingSameName)

        let siblingEPUB = bookFolder.appendingPathComponent("SiblingBook.epub")
        try FileManager.default.copyItem(at: fixtureURL, to: siblingEPUB)
        let siblingPDF = bookFolder.appendingPathComponent("OldNotes.pdf")
        let otherPDF = try TestPDFFixture.singleChapter(in: bookFolder)
        try FileManager.default.moveItem(at: otherPDF, to: siblingPDF)

        let incomingGenerated = try TestPDFFixture.twoChapters(in: sourceFolder)
        let incomingPDF = sourceFolder.appendingPathComponent("guide.pdf")
        try FileManager.default.moveItem(at: incomingGenerated, to: incomingPDF)
        let expectedData = try Data(contentsOf: incomingPDF)

        let audiobookID = bookFolder.absoluteString
        try db.write { connection in
            try connection.execute(
                sql: "INSERT INTO audiobook (id, title, duration) VALUES (?, 'PDFBook', 600)",
                arguments: [audiobookID]
            )
        }

        let result = try await PDFImportCoordinator.importPDF(
            from: incomingPDF,
            to: bookFolder,
            databaseService: db,
            chapters: [],
            duration: 600,
            audiobookID: audiobookID
        )

        #expect(result.destinationURL == existingSameName)
        #expect(try Data(contentsOf: existingSameName) == expectedData)
        #expect(FileManager.default.fileExists(atPath: siblingEPUB.path))
        #expect(FileManager.default.fileExists(atPath: siblingPDF.path))
    }
}

struct CompanionDocumentImportRequestTests {
    private enum FileImporterFailure: Error, Equatable {
        case denied
    }

    @Test("Unsupported companion document selections throw a visible selection error")
    func unsupportedSelectionThrows() {
        let url = URL(fileURLWithPath: "/tmp/notes.txt")

        #expect {
            try CompanionDocumentImportRequest(url: url)
        } throws: { error in
            guard
                case CompanionDocumentImportSelectionError.unsupportedFileType(let failedURL) =
                    error
            else {
                return false
            }
            return failedURL == url
        }
    }

    @Test("File importer failures are preserved for presentation")
    func fileImporterFailureIsPreserved() {
        let result: Result<[URL], Error> = .failure(FileImporterFailure.denied)

        #expect {
            try CompanionDocumentImportRequest(result: result)
        } throws: { error in
            (error as? FileImporterFailure) == .denied
        }
    }
}
