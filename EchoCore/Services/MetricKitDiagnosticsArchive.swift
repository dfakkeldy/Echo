// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

nonisolated struct MetricKitDiagnosticsArchive: Sendable {
    let directory: URL
    let maxRetainedPayloads: Int

    enum Kind: String, Sendable {
        case diagnostic
        case metric
    }

    struct Payload: Sendable {
        let data: Data
        let start: Date
        let end: Date
    }

    func store(_ payloads: [Payload], kind: Kind) throws -> [URL] {
        guard !payloads.isEmpty else { return [] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var inserted: [URL] = []
        for payload in payloads {
            let start = Self.rangeTimestamp(payload.start)
            let end = Self.rangeTimestamp(payload.end)
            // Diagnostic deliveries can contain distinct reports for the same period.
            let identity = kind == .diagnostic ? "-\(Self.diagnosticDigest(payload.data))" : ""
            let url = directory.appending(path: "\(kind.rawValue)-\(end)-\(start)\(identity).json")
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            try payload.data.write(to: url, options: .atomic)
            inserted.append(url)
        }
        try enforceRetentionLimit(kind: kind)
        return inserted
    }

    private static func diagnosticDigest(_ data: Data) -> String {
        // JSON object key order does not identify a report.
        let canonical = (try? JSONSerialization.jsonObject(with: data)).flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
        } ?? data
        return String(SHA256.hash(data: canonical).description.suffix(64))
    }

    private static func rangeTimestamp(_ date: Date) -> String {
        date.ISO8601Format(.init(includingFractionalSeconds: true))
            .replacing(":", with: "-")
    }

    func storedPayloadURLs(kind: Kind = .diagnostic) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default
            .contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            .filter { url in
                url.lastPathComponent.hasPrefix("\(kind.rawValue)-")
                    && url.pathExtension == "json"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func enforceRetentionLimit(kind: Kind = .diagnostic) throws {
        guard maxRetainedPayloads >= 0 else { return }

        let files = try storedPayloadURLs(kind: kind)
        guard files.count > maxRetainedPayloads else { return }

        for file in files.prefix(files.count - maxRetainedPayloads) {
            try FileManager.default.removeItem(at: file)
        }
    }
}
