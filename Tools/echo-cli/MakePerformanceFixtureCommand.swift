// SPDX-License-Identifier: GPL-3.0-or-later
#if PERF_FIXTURES
    import ArgumentParser
    import CoreGraphics
    import Foundation
    import GRDB

    struct MakePerformanceFixtureCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "make-performance-fixture")

        @Argument(help: "Path to a new fixture directory.")
        var directory: String

        @Option(help: "Absolute fixture directory on the measurement device, if different.")
        var runtimeRoot: String?

        @MainActor func run() async throws {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                try await generate(in: root)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }

        @MainActor
        private func generate(in root: URL) async throws {
            let audioOutput = root.appendingPathComponent("fixture.m4a")
            let media = root.appendingPathComponent("fixture.m4b")
            let sampleRate = 24_000.0
            let silence = TTSChunk.silence(seconds: 60, sampleRate: sampleRate)
            _ = try await AVFoundationAudioWriter().write([silence], to: audioOutput)
            try FileManager.default.moveItem(at: audioOutput, to: media)

            let pdf = root.appendingPathComponent("fixture.pdf")
            var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
            guard let context = CGContext(pdf as CFURL, mediaBox: &mediaBox, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            for page in 0..<PerformanceFixtures.pdfPages {
                context.beginPDFPage(nil)
                context.fill(CGRect(x: 48, y: 680, width: 80 + page, height: 12))
                context.endPDFPage()
            }
            context.closePDF()

            let runtime = runtimeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root
            let runtimeMedia = runtime.appendingPathComponent(media.lastPathComponent)
            let runtimePDF = runtime.appendingPathComponent(pdf.lastPathComponent)
            let database = try DatabaseService(
                databaseURL: root.appendingPathComponent("echo.sqlite"))
            try PerformanceFixtures.seed(database, bookID: runtimeMedia.absoluteString)
            try database.write { db in
                try db.execute(
                    sql: "UPDATE audiobook SET duration = 60, file_count = 1 WHERE id = ?",
                    arguments: [runtimeMedia.absoluteString])
                try db.execute(
                    sql: """
                        INSERT INTO track (id, audiobook_id, title, duration, file_path)
                        VALUES ('performance-audio', ?, 'Fixture audio', 60, ?)
                        """, arguments: [runtimeMedia.absoluteString, runtimeMedia.path])
                try db.execute(
                    sql: """
                        INSERT INTO timeline_item (
                            id, audiobook_id, item_type, title, audio_start_time, audio_end_time,
                            epub_sequence_index, epub_block_id, alignment_status
                        )
                        SELECT 'perf-timeline-' || sequence_index, audiobook_id, ?, 'Fixture paragraph',
                            sequence_index * 60.0 / ?, (sequence_index + 1) * 60.0 / ?,
                            sequence_index, id, ?
                        FROM epub_block WHERE audiobook_id = ?
                        """,
                    arguments: [
                        TimelineItemType.textSegment.rawValue, PerformanceFixtures.blocks,
                        PerformanceFixtures.blocks, AlignmentStatus.interpolated.rawValue,
                        runtimeMedia.absoluteString,
                    ])
                try db.execute(
                    sql:
                        "UPDATE audiobook SET id = ?, title = 'PDF fixture' WHERE id = 'perf-shelf-1'",
                    arguments: [runtimePDF.absoluteString])
            }
            // Package one complete SQLite file, including the writes made in WAL mode.
            try await database.writer.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        }
    }
#endif
