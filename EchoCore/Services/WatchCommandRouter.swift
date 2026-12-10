// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os.log

@MainActor
protocol WatchCommandRoutingFacade: AnyObject {
    var currentPlaybackTime: TimeInterval { get }
    var durationSeconds: Double? { get }
    var speed: Float { get }
    var watchCommandOutputGain: Float { get }
    var crownScrubSensitivity: Double { get }
    var crownVolumeSensitivity: Double { get }

    func play()
    func pause()
    func togglePlayPause()
    func skipBackwardNavigation() -> Bool
    func skipForwardNavigation() -> Bool
    func nextSection()
    func previousSectionOrRestart()
    func skipBackward30() -> Bool
    func skipForward30() -> Bool
    func seek(toSeconds targetSeconds: Double)
    func seek(toFraction fraction: Double)
    func setSpeed(_ newSpeed: Float)
    func setWatchCommandOutputGain(_ gain: Float)
    func cycleLoopMode()
    func setSleepTimer(_ mode: SleepTimerMode)
    func cancelSleepTimer()
    func toggleSleepTimer()
    func addBookmarkFromWatchCommand()
    /// Stages a Watch bookmark for the bookmark store. Returns `false` when
    /// the payload could not be staged (no book key, or the staging write
    /// failed), so a durable caller can keep its copy and retry.
    @discardableResult
    func addWatchBookmark(from payload: [String: Any]) -> Bool
    func markPassageFromWatchCommand()
    func gradeFlashcard(cardID: String, grade: Int)
    func watchStateContext() -> [String: Any]
    func resendWatchThumbnail(watchHeldArtworkSequence: Double, currentArtworkSequence: Double?)
}

@MainActor
final class WatchCommandRouter {
    private let facade: WatchCommandRoutingFacade
    private let voiceMemoDirectory: () -> URL
    private var inboxPlayback: (id: String, book: String?, track: String?, expires: Date)?

    init(
        facade: WatchCommandRoutingFacade,
        voiceMemoDirectory: @escaping () -> URL = Bookmark.legacyVoiceMemoDirectory
    ) {
        self.facade = facade
        self.voiceMemoDirectory = voiceMemoDirectory
    }

    func route(message: [String: Any], replyHandler: (([String: Any]) -> Void)? = nil) {
        let facade = self.facade

        var commandResult: String?
        if let command = message[WatchMessageKey.command] as? String {
            switch command {
            case "beginInboxCapture":
                if let id = message["captureID"] as? String, inboxPlayback?.id != id {
                    let state = facade.watchStateContext()
                    if state["isPlaying"] as? Bool == true {
                        inboxPlayback = (id, state["bookmarkStorageKey"] as? String,
                                         state["trackId"] as? String, Date().addingTimeInterval(300))
                        facade.pause()
                    }
                }
            case "finishInboxCapture":
                if let pending = inboxPlayback, message["captureID"] as? String == pending.id {
                    inboxPlayback = nil
                    let state = facade.watchStateContext()
                    if pending.expires > .now,
                        pending.book == state["bookmarkStorageKey"] as? String,
                        pending.track == state["trackId"] as? String,
                        state["isPlaying"] as? Bool == false
                    {
                        facade.play()
                    }
                }
            case "play":
                inboxPlayback = nil
                facade.play()
            case "pause":
                inboxPlayback = nil
                facade.pause()
            case "next":
                if facade.skipForwardNavigation() { commandResult = "bookmarkJump" }
            case "previous":
                if facade.skipBackwardNavigation() { commandResult = "bookmarkJump" }
            case "nextSection":
                facade.nextSection()
            case "previousSection":
                facade.previousSectionOrRestart()
            case "skipBackward":
                if facade.skipBackward30() { commandResult = "bookmarkJump" }
            case "skipForward":
                if facade.skipForward30() { commandResult = "bookmarkJump" }
            case "seek":
                if let fraction = message["fraction"] as? Double {
                    facade.seek(toFraction: fraction)
                }
            case "scrubDelta":
                if let delta = message["delta"] as? Double {
                    let sensitivity = facade.crownScrubSensitivity
                    let multiplier =
                        sensitivity > 0
                        ? sensitivity : SettingsManager.Defaults.crownScrubSensitivity
                    let duration = facade.durationSeconds ?? 0
                    let target = max(
                        0, min(duration, facade.currentPlaybackTime + (delta * 30.0 * multiplier)))
                    facade.seek(toSeconds: target)
                }
            case "volumeDelta":
                if let delta = message["delta"] as? Double {
                    // Shared formula: the watch mirrors this exact computation for
                    // its optimistic volume indicator and step haptics.
                    let newGain = WatchCrownVolume.applying(
                        delta: delta,
                        sensitivity: facade.crownVolumeSensitivity,
                        to: Double(facade.watchCommandOutputGain))
                    facade.setWatchCommandOutputGain(Float(newGain))
                }
            case "toggle":
                inboxPlayback = nil
                facade.togglePlayPause()
            case "toggleLoopMode", "cycleLoopMode":
                facade.cycleLoopMode()
            case "cycleSpeed":
                if let newSpeed = message["playbackSpeed"] as? Double {
                    facade.setSpeed(Float(newSpeed))
                } else {
                    let speeds = SettingsManager.Defaults.speedPresets
                    let idx = speeds.firstIndex(of: facade.speed) ?? -1
                    let next = speeds[(idx + 1) % speeds.count]
                    facade.setSpeed(next)
                }
            case "setSleepTimer":
                if let modeString = message["sleepTimerMode"] as? String {
                    switch modeString {
                    case "off":
                        facade.setSleepTimer(.off)
                    case "endOfChapter":
                        facade.setSleepTimer(.endOfChapter)
                    case "minutes":
                        let minutes = (message["sleepTimerMinutes"] as? Int) ?? 15
                        facade.setSleepTimer(.minutes(minutes))
                    default:
                        break
                    }
                }
            case "cancelSleepTimer":
                facade.cancelSleepTimer()
            case "toggleSleepTimer":
                facade.toggleSleepTimer()
            case "addBookmark":
                facade.addBookmarkFromWatchCommand()
            case "markPassage":
                facade.markPassageFromWatchCommand()
            case "addWatchTextBookmark":
                facade.addWatchBookmark(from: message)
            case "addWatchVoiceBookmark":
                addWatchVoiceBookmark(from: message)
            case "gradeFlashcard":
                if let cardID = message["cardID"] as? String,
                    let grade = message["grade"] as? Int
                {
                    facade.gradeFlashcard(cardID: cardID, grade: grade)
                }
            case "requestState":
                break
            default:
                break
            }
        }

        var reply = facade.watchStateContext()
        if let commandResult {
            reply["commandResult"] = commandResult
        }
        // The watch reports which artwork transfer it last applied (0 = none).
        // Compare against the reply's artworkSeq — not a value captured before
        // the reply was built — so a sequence stamped during context assembly
        // can't orphan the re-sent thumbnail behind a newer state.
        if let watchHeldArtworkSequence = (message["watchArtworkSeq"] as? NSNumber)?.doubleValue {
            facade.resendWatchThumbnail(
                watchHeldArtworkSequence: watchHeldArtworkSequence,
                currentArtworkSequence: (reply["artworkSeq"] as? NSNumber)?.doubleValue)
        }
        replyHandler?(reply)
    }

    /// Commands that stay meaningful even when delivered late. These carry their
    /// own context (a bookmark's timestamp, a flashcard's grade) so replaying them
    /// after a delay still does the right thing. Everything else is transport,
    /// navigation, seek, speed or sleep-timer state that is only valid "right now".
    private static let deferredSafeCommands: Set<String> = [
        "addBookmark", "addWatchTextBookmark", "addWatchVoiceBookmark", "gradeFlashcard",
    ]

    /// Routes a payload that arrived via the persistent background queue
    /// (`WCSession.transferUserInfo` → `didReceiveUserInfo`). That queue drains
    /// FIFO whenever the phone next becomes reachable — possibly minutes later or
    /// on a subsequent launch — so any time-sensitive command in it is stale and
    /// would fight the user (phantom play/pause, surprise seeks). Only deferred-safe
    /// commands are honored here; the rest are dropped. Live commands continue to
    /// flow through `route(message:replyHandler:)`.
    func route(queuedMessage message: [String: Any]) {
        guard let command = message[WatchMessageKey.command] as? String,
            Self.deferredSafeCommands.contains(command)
        else {
            return
        }
        route(message: message)
    }

    /// Applies every Watch file that `WatchSyncManager` staged in `store`.
    ///
    /// The delegate already moved each file out of WatchConnectivity's reach
    /// before returning (C-9(1)); this runs later on the main actor, on launch,
    /// on foreground and after each delivery. An entry is removed only after
    /// the bookmark store accepted it. A failed copy or a refused bookmark
    /// keeps the entry for the next drain. Re-applying an entry is safe: it
    /// carries the Watch's `bookmarkID`, and the bookmark merge dedupes by id.
    /// Returns the number of entries applied and removed.
    @discardableResult
    func drainReceivedFiles(from store: WatchReceivedFileStore) -> Int {
        var applied = 0
        for entry in store.pendingEntries() where apply(entry) {
            do {
                try store.complete(entry)
                applied += 1
            } catch {
                os_log(
                    .error, "Watch file entry applied but not cleared: %{private}@",
                    error.localizedDescription)
            }
        }
        return applied
    }

    /// Returns `true` when the entry is done with: applied, or a command that
    /// does not travel as a file (dropped, as before C-9(1)).
    private func apply(_ entry: WatchReceivedFileStore.Entry) -> Bool {
        guard entry.command == "addWatchVoiceBookmark" else {
            os_log(.error, "Dropped a Watch file with an unsupported command")
            return true
        }

        // Only a plain file name may name the destination: `""`, `.` or `..`
        // would resolve to the memo directory or its parent, which the
        // overwrite below would then delete.
        let fallbackName = "watch-memo-\(entry.captureID).m4a"
        var safeFileName =
            Self.safeMemoFileName(
                entry.metadata["voiceMemoFileName"] as? String, entry.originalFileName)
            ?? fallbackName
        // A memo replaces an earlier copy of itself, never a folder.
        if Self.isDirectory(voiceMemoDirectory().appendingPathComponent(safeFileName)) {
            safeFileName = fallbackName
        }
        let destinationURL = voiceMemoDirectory().appendingPathComponent(safeFileName)

        do {
            guard !Self.isDirectory(destinationURL) else { return false }
            // `attributesOfItem` does not follow a final symbolic link, so a
            // dangling link is replaced too instead of failing every retry.
            if (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)) != nil {
                try FileManager.default.removeItem(at: destinationURL)
            }
            // Copy, not move: the staged file must survive until the bookmark
            // is accepted, so a failure below can still retry.
            try FileManager.default.copyItem(at: entry.fileURL, to: destinationURL)
        } catch {
            os_log(
                .error, "Watch voice bookmark copy failed; kept for retry: %{private}@",
                error.localizedDescription)
            return false
        }

        var metadata = entry.metadata
        metadata["voiceMemoFileName"] = safeFileName
        // The capture id is the Watch's bookmarkID when it sent a valid one,
        // and a stable staged id otherwise, so a retry never mints a new id.
        metadata["bookmarkID"] = entry.captureID
        return facade.addWatchBookmark(from: metadata)
    }

    /// The first candidate that reduces to a plain file name, or nil.
    ///
    /// Splits on the `/` scalar. `URL(fileURLWithPath:)` would resolve a
    /// relative name such as `..` against the working directory, and a
    /// `Character` split misses a `/` that a combining mark follows.
    private static func safeMemoFileName(_ candidates: String?...) -> String? {
        candidates.lazy
            .compactMap { candidate -> String? in
                guard let last = candidate?.unicodeScalars.split(separator: "/").last
                else { return nil }
                return String(String.UnicodeScalarView(last))
            }
            .first(where: WatchReceivedFileStore.isSafeFileName)
    }

    /// True for a folder, without following a final symbolic link.
    private static func isDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private func addWatchVoiceBookmark(from payload: [String: Any]) {
        guard let voiceMemoData = payload["voiceMemoData"] as? Data else {
            return
        }

        let safeFileName =
            Self.safeMemoFileName(payload["voiceMemoFileName"] as? String)
            ?? "watch-memo-\(UUID().uuidString).m4a"
        let destinationURL = voiceMemoDirectory().appendingPathComponent(safeFileName)
        var metadata = payload
        metadata["voiceMemoFileName"] = safeFileName
        metadata.removeValue(forKey: "voiceMemoData")

        // Stay on the main actor for the facade call: `facade` and `metadata` are
        // non-Sendable and must not be captured into an off-actor task. Only the
        // file write is offloaded (via the `@concurrent` helper below, which takes
        // Sendable `Data`/`URL` and returns a Sendable `Bool`), then we resume here
        // on the main actor to hand the bookmark to the facade.
        let routingFacade = facade
        Task { @MainActor in
            guard await Self.writeVoiceMemo(voiceMemoData, to: destinationURL) else { return }
            routingFacade.addWatchBookmark(from: metadata)
        }
    }

    /// Writes the voice-memo data off the main actor. Returns `true` on success.
    /// `@concurrent` so the disk I/O runs on the global executor; all parameters and
    /// the result are `Sendable`, so nothing crosses isolation unsafely.
    @concurrent
    private nonisolated static func writeVoiceMemo(_ data: Data, to destinationURL: URL) async
        -> Bool
    {
        do {
            // `.atomic` replaces an existing file only once the new bytes are
            // written, so a failed write never removes the previous memo.
            try data.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            os_log(
                .error, "Watch voice bookmark write failed: %{private}@",
                error.localizedDescription)
            return false
        }
    }
}
