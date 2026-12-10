// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

struct WatchConnectivityIsolationTests {
    @Test func phoneLiveSyncCallbacksDoNotInheritMainActorIsolation() throws {
        let source = try Self.source(at: "EchoCore/Services/WatchSyncManager.swift")
        let syncToWatch = try Self.slice(
            of: source,
            after: "func syncToWatch(reason:",
            until: "private func sendThumbnailIfNeeded("
        )

        #expect(
            syncToWatch.contains("replyHandler: { @Sendable _ in"),
            "WatchSyncManager live-sync reply handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
        #expect(
            syncToWatch.contains("errorHandler: { @Sendable error in"),
            "WatchSyncManager live-sync error handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
    }

    @Test func watchRequestStateCallbacksDoNotInheritMainActorIsolation() throws {
        let source = try Self.source(at: "Echo Watch App/Services/WatchViewModel.swift")
        let requestCurrentState = try Self.slice(
            of: source,
            after: "func requestCurrentState() -> Bool",
            until: "func refreshAfterWake()"
        )

        #expect(
            requestCurrentState.contains("replyHandler: { @Sendable reply in"),
            "Watch requestState reply handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
        #expect(
            requestCurrentState.contains("errorHandler: { @Sendable error in"),
            "Watch requestState error handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
    }

    @Test func watchWakeStateRefreshAttemptsLiveRequestWithoutReachabilityGate() throws {
        let source = try Self.source(at: "Echo Watch App/Services/WatchViewModel.swift")
        let requestCurrentState = try Self.slice(
            of: source,
            after: "func requestCurrentState() -> Bool",
            until: "func refreshAfterWake()"
        )

        #expect(
            requestCurrentState.contains("session.sendMessage("),
            "Wrist-raise refresh must actively request current phone state, not only replay the last durable application context."
        )
        #expect(
            !requestCurrentState.contains("session.isReachable"),
            "Wrist-raise refresh must attempt the same live request path as button commands; gating on isReachable leaves the watch stale until a button press."
        )
    }

    @Test func watchCommandCallbacksDoNotInheritMainActorIsolation() throws {
        let source = try Self.source(at: "Echo Watch App/Services/WatchViewModel.swift")
        let sendCommand = try Self.slice(
            of: source,
            after: "func sendCommand(_ command:",
            until: "if pendingSnapshot != nil"
        )

        #expect(
            sendCommand.contains("replyHandler: { @Sendable reply in"),
            "Watch command reply handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
        #expect(
            sendCommand.contains("errorHandler: { @Sendable error in"),
            "Watch command error handler must be @Sendable so WCSession background callbacks do not inherit @MainActor isolation."
        )
    }

    /// C-9(1): WatchConnectivity deletes a received file as soon as the
    /// delegate returns. `WCSessionFile` cannot be built in a test, so guard
    /// the ordering at the source: stage synchronously, then hop to the actor.
    @Test func phoneStagesReceivedWatchFileBeforeLeavingTheDelegate() throws {
        let source = try Self.source(at: "EchoCore/Services/WatchSyncManager.swift")
        let didReceiveFile = try Self.slice(
            of: source,
            after: "func session(_ session: WCSession, didReceive file: WCSessionFile)",
            until: "func session("
        )

        let stage = try #require(didReceiveFile.range(of: "receivedFileStore.stage("))
        let hop = try #require(didReceiveFile.range(of: "Task {"))
        #expect(
            stage.lowerBound < hop.lowerBound,
            "The received file must be staged before the delegate returns, not inside a Task."
        )
    }

    private static func source(at relativePath: String) throws -> String {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

        while directory.path != "/" {
            let candidate = directory
                .deletingLastPathComponent()
                .appending(path: relativePath)

            if FileManager.default.fileExists(atPath: candidate.path) {
                return try String(contentsOf: candidate, encoding: .utf8)
            }

            directory.deleteLastPathComponent()
        }

        throw CocoaError(.fileNoSuchFile)
    }

    private static func slice(of source: String, after: String, until: String) throws -> String {
        guard let startRange = source.range(of: after),
              let endRange = source[startRange.upperBound...].range(of: until)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }

        return String(source[startRange.upperBound..<endRange.lowerBound])
    }
}
