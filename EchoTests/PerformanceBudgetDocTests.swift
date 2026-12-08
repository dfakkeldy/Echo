// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

struct PerformanceBudgetDocTests {
    @Test func documentsAllMeasurementIntervals() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
        let doc = try String(
            contentsOf: root.appendingPathComponent("docs/PERFORMANCE_BUDGET.md"), encoding: .utf8)
        for name in [
            "Launch.AppInit", "Launch.DatabaseOpen", "Launch.RestoreSelection",
            "Launch.ContainerRepair",
            "Player.Tick", "Reader.open", "Reader.edit.ack", "Reader.edit.result",
            "ReaderTabSwitch",
            "PDF.open", "Shelf.snapshot", "StatsLoad", "Capture.ack", "Capture.result",
            "ResumeCheckpoint", "WatchContextBuild", "Narration.firstAudio", "Reader.reload",
            "Reader.tapSeek", "Shelf.regroup", "Narration.prepare", "Narration.renderSegment",
        ] {
            #expect(doc.contains(name), "Missing budget for \(name)")
        }
        #expect(doc.contains("A14 iPhone 12 Pro"))
        #expect(doc.contains("M-series Mac"))
    }
}
