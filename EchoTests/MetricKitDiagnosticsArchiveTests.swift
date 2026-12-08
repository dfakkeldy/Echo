// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import Echo

struct MetricKitDiagnosticsArchiveTests {
    private func makeArchive(maxRetainedPayloads: Int = 30) throws -> (MetricKitDiagnosticsArchive, URL) {
        let root = URL.temporaryDirectory
            .appending(path: "metric-kit-\(UUID().uuidString)", directoryHint: .isDirectory)
        let archive = MetricKitDiagnosticsArchive(
            directory: root,
            maxRetainedPayloads: maxRetainedPayloads
        )
        return (archive, root)
    }

    @Test func keepsNewestDiagnosticPayloadsAndRetainsLegacyFilesUntilPruned() throws {
        let (archive, root) = try makeArchive(maxRetainedPayloads: 2)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let older = MetricKitDiagnosticsArchive.Payload(
            data: Data("older".utf8), start: start, end: start.addingTimeInterval(60)
        )
        let newer = MetricKitDiagnosticsArchive.Payload(
            data: Data("newer".utf8), start: start, end: start.addingTimeInterval(120)
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = root.appendingPathComponent("diagnostic-2025-05-01T00-00-00Z-000.json")
        try Data("legacy".utf8).write(to: legacy)

        _ = try archive.store([newer, older], kind: .diagnostic)
        let files = try archive.storedPayloadURLs()
        #expect(try files.map { try Data(contentsOf: $0) } == [older.data, newer.data])
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test func replayAfterRelaunchUsesPayloadTimeRange() throws {
        let (archive, root) = try makeArchive(maxRetainedPayloads: 2)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let end = start.addingTimeInterval(60)
        let original = MetricKitDiagnosticsArchive.Payload(data: Data("first".utf8), start: start, end: end)
        let revised = MetricKitDiagnosticsArchive.Payload(data: Data("revised".utf8), start: start, end: end)
        let newer = MetricKitDiagnosticsArchive.Payload(
            data: Data("next".utf8), start: start.addingTimeInterval(86_400),
            end: end.addingTimeInterval(86_400)
        )

        #expect(try archive.store([original], kind: .metric).count == 1)
        let reopened = MetricKitDiagnosticsArchive(directory: root, maxRetainedPayloads: 2)
        #expect(try reopened.store([revised, newer], kind: .metric).count == 1)
        #expect(try reopened.storedPayloadURLs(kind: .metric).count == 2)

        #expect(try archive.store([original, revised, original], kind: .diagnostic).count == 2)
        #expect(try archive.store([original], kind: .diagnostic).isEmpty)
    }
}
