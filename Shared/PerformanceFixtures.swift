// SPDX-License-Identifier: GPL-3.0-or-later
#if (DEBUG || PERF_FIXTURES) && (os(iOS) || os(macOS))
    import Foundation
    import GRDB

    enum PerformanceFixtures {
        static let blocks = 5_000
        static let wordsPerBlock = 30
        static let pdfPages = 300
        static let books = 1_000
        static let segments = 20_000

        static func seed(_ database: DatabaseService, bookID: String) throws {
            let paragraph = Array(repeating: "synthetic", count: wordsPerBlock).joined(
                separator: " ")
            try database.write { db in
                try db.execute(
                    sql:
                        "INSERT INTO audiobook (id, title, duration) VALUES (?, 'Performance fixture', ?)",
                    arguments: [bookID, segments]
                )
                try db.execute(
                    sql: """
                        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < ?)
                        INSERT INTO audiobook (id, title, duration)
                        SELECT 'perf-shelf-' || i, 'Shelf fixture ' || i, 60 FROM n
                        """, arguments: [books - 1])
                try db.execute(
                    sql: """
                        WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1 < ?)
                        INSERT INTO epub_block (
                            id, audiobook_id, spine_href, spine_index, block_index,
                            sequence_index, block_kind, text, chapter_index, word_count
                        )
                        SELECT 'perf-block-' || i, ?, 'fixture.xhtml', 0, i, i, 'paragraph', ?, 0, ?
                        FROM n
                        """, arguments: [blocks, bookID, paragraph, wordsPerBlock])
                try db.execute(
                    sql: """
                        WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1 < ?)
                        INSERT INTO playback_event (
                            audiobook_id, event_type, started_at, ended_at, start_position, end_position, speed
                        )
                        SELECT ?, 'play', strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-' || (i+2) || ' seconds'),
                            strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-' || (i+1) || ' seconds'), i, i+1, 1
                        FROM n
                        """, arguments: [segments, bookID])
                try db.execute(
                    sql: """
                        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 200)
                        INSERT INTO flashcard (
                            id, audiobook_id, front_text, back_text, media_timestamp, next_review_date
                        )
                        SELECT 'perf-review-' || i, ?, 'Fixture question ' || i, 'Fixture answer', i,
                            '2000-01-01T00:00:00Z' FROM n
                        """, arguments: [bookID])
            }
        }
    }

    #if PERF_FIXTURES
        extension PerformanceFixtures {
            static var argumentIsPresent: Bool {
                CommandLine.arguments.contains("-EchoPerfFixture")
            }

            /// Use a unique disposable database so a fixture can never replace the real library.
            static func stagedDatabase() throws -> URL? {
                let arguments = CommandLine.arguments
                guard let flag = arguments.firstIndex(of: "-EchoPerfFixture") else { return nil }
                guard arguments.indices.contains(flag + 1) else {
                    throw CocoaError(.fileReadInvalidFileName)
                }
                let source = URL(fileURLWithPath: arguments[flag + 1])
                let folder = URL.temporaryDirectory.appendingPathComponent("EchoPerf-\(UUID())")
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: false)
                let target = folder.appendingPathComponent("echo.sqlite")
                do {
                    try FileManager.default.copyItem(at: source, to: target)
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                return target
            }
        }
    #endif
#endif
