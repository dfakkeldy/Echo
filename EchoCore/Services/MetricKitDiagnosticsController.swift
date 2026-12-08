// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

#if canImport(MetricKit)
    import MetricKit
#endif

@MainActor
final class MetricKitDiagnosticsController: NSObject {
    static let shared = MetricKitDiagnosticsController()

    private nonisolated let archive: MetricKitDiagnosticsArchive
    private nonisolated let logger = Logger(category: "MetricKitDiagnostics")
    private nonisolated static let archiveQueue = DispatchQueue(label: "com.echo.metrickit-archive", qos: .utility)
    private var isStarted = false

    init(archive: MetricKitDiagnosticsArchive? = nil) {
        self.archive = archive ?? Self.defaultArchive()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        #if canImport(MetricKit)
            MXMetricManager.shared.add(self)
            didReceive(MXMetricManager.shared.pastDiagnosticPayloads)
            didReceive(MXMetricManager.shared.pastPayloads)
        #endif
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false

        #if canImport(MetricKit)
            MXMetricManager.shared.remove(self)
        #endif
    }

    deinit {
        #if canImport(MetricKit)
            if isStarted {
                MXMetricManager.shared.remove(self)
            }
        #endif
    }

    private static func defaultArchive() -> MetricKitDiagnosticsArchive {
        MetricKitDiagnosticsArchive(
            directory: FileLocations.applicationSupportDirectory
                .appending(path: "MetricKitDiagnostics", directoryHint: .isDirectory),
            maxRetainedPayloads: 30
        )
    }
}

#if canImport(MetricKit)
    // MetricKit payloads are immutable after delivery. Keep the conversion to JSON
    // on the same utility queue as the writes, including replay at subscription.
    nonisolated private struct MetricKitBatch<Payload>: @unchecked Sendable {
        let payloads: [Payload]
    }

    extension MetricKitDiagnosticsController: MXMetricManagerSubscriber {
        nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
            enqueue(payloads, kind: .diagnostic) {
                .init(data: $0.jsonRepresentation(), start: $0.timeStampBegin, end: $0.timeStampEnd)
            }
        }

        nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
            enqueue(payloads, kind: .metric) {
                .init(data: $0.jsonRepresentation(), start: $0.timeStampBegin, end: $0.timeStampEnd)
            }
        }

        private nonisolated func enqueue<Payload>(
            _ payloads: [Payload], kind: MetricKitDiagnosticsArchive.Kind,
            encode: @escaping @Sendable (Payload) -> MetricKitDiagnosticsArchive.Payload
        ) {
            guard !payloads.isEmpty else { return }
            let batch = MetricKitBatch(payloads: payloads)
            Self.archiveQueue.async { [archive, logger] in
                do {
                    _ = try archive.store(batch.payloads.map(encode), kind: kind)
                } catch {
                    logger.error("MetricKit archive failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
#endif
