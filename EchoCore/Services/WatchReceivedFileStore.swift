// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// Durable landing zone for files the Watch sends with `WCSession.transferFile`
/// (voice-memo bookmarks).
///
/// WatchConnectivity deletes a received file as soon as
/// `session(_:didReceive:)` returns, so the delegate must move it somewhere
/// durable *before* returning. Hopping to a `Task` first races that deletion
/// and silently loses the memo (C-9(1), no-lost-progress matrix row C1).
///
/// `stage(fileAt:metadata:)` runs synchronously inside the delegate. It moves
/// the file into this directory, then writes an envelope (capture id, command
/// and the Watch's metadata) with an atomic write-then-rename, so a half-written
/// envelope is never read as complete. The envelope is the commit point:
/// - an envelope lists a capture as pending until `complete(_:)` removes it;
/// - an audio file without an envelope is an interrupted stage. It is kept,
///   never deleted, so nothing is thrown away that might still be recovered.
///
/// The main-actor drain (`WatchCommandRouter.drainReceivedFiles(from:)`) applies
/// each pending entry and calls `complete(_:)` only after the bookmark store
/// accepted it. Anything that fails stays here and is retried on the next drain:
/// on launch, on foreground and after every new delivery.
///
/// Foundation only: this file is compiled into every target that shares
/// `EchoCore`, and tests drive it with plain file URLs because `WCSessionFile`
/// cannot be constructed outside WatchConnectivity.
nonisolated struct WatchReceivedFileStore: Sendable {
    /// One committed capture waiting to be applied.
    struct Entry {
        /// The Watch's `bookmarkID` when it is a valid UUID, otherwise a UUID
        /// minted at staging time. Names both files in the store.
        let captureID: String
        let command: String?
        /// The staged audio file inside the store.
        let fileURL: URL
        /// The file name WatchConnectivity delivered, kept as a fallback name.
        let originalFileName: String
        /// The Watch's `transferFile` metadata, unchanged.
        let metadata: [String: Any]
        let receivedAt: Date
        let envelopeURL: URL
    }

    private static let envelopeSuffix = ".envelope.plist"
    /// `WatchMessageKey.command`, spelled out because that enum is main-actor
    /// isolated under the app targets' default isolation and staging is not.
    private static let commandKey = "command"
    private static let envelopeVersion = 1
    private static let logger = Logger(category: "WatchReceivedFileStore")

    /// The process-wide store in the App Group container (Application Support
    /// when the App Group is unavailable, e.g. unsigned test hosts).
    static let standard = WatchReceivedFileStore(directory: defaultDirectory())

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    static func defaultDirectory() -> URL {
        let base = (try? FileLocations.appGroupContainer()) ?? URL.applicationSupportDirectory
        return base.appendingPathComponent("WatchReceivedFiles", isDirectory: true)
    }

    // MARK: - Staging (delegate callback, synchronous)

    /// Moves `sourceURL` into the store and commits its envelope. Call this
    /// synchronously from `session(_:didReceive:)`: WatchConnectivity deletes
    /// the source once that callback returns.
    ///
    /// Every stage writes its audio under a fresh name and never deletes an
    /// earlier file, so nothing already durable is at risk while it runs. A
    /// re-delivery of the same capture id atomically replaces the envelope,
    /// which then points at the newest audio; both copies describe the same
    /// capture, and the bookmark merge dedupes by id. The superseded audio is
    /// left as an orphan (kept, like any other).
    @discardableResult
    func stage(fileAt sourceURL: URL, metadata: [String: Any]?, now: Date = .now) throws
        -> String
    {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let metadata = metadata ?? [:]
        let captureID = Self.captureID(from: metadata)
        // The whole staged name must pass the check `pendingEntries` applies,
        // or a capture staged here could never be read back.
        let stem = "\(captureID)-\(UUID().uuidString)"
        let candidate = "\(stem).\(sourceURL.pathExtension)"
        let stagedFileName =
            !sourceURL.pathExtension.isEmpty && Self.isSafeFileName(candidate)
            ? candidate : "\(stem).m4a"
        let stagedURL = directory.appendingPathComponent(stagedFileName)

        do {
            // Same volume as the WatchConnectivity inbox, so this is a rename.
            try fileManager.moveItem(at: sourceURL, to: stagedURL)
        } catch {
            // A partial copy is harmless: no envelope names it until the copy
            // finished and the envelope below commits.
            try fileManager.copyItem(at: sourceURL, to: stagedURL)
        }

        let envelope: [String: Any] = [
            "version": Self.envelopeVersion,
            "captureID": captureID,
            "stagedFileName": stagedFileName,
            "originalFileName": sourceURL.lastPathComponent,
            "receivedAt": now.timeIntervalSince1970,
            "metadata": Self.propertyListSafe(metadata),
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: envelope, format: .binary, options: 0)
        // `.atomic` writes a temporary file and renames it into place.
        try data.write(to: envelopeURL(for: captureID), options: .atomic)
        return captureID
    }

    // MARK: - Draining (main actor)

    /// Committed entries, oldest first. Unreadable envelopes and audio files
    /// without an envelope are logged and left in place.
    func pendingEntries() -> [Entry] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return []
        }

        var entries: [Entry] = []
        for name in names where name.hasSuffix(Self.envelopeSuffix) {
            let envelopeURL = directory.appendingPathComponent(name)
            // Never follow a path out of the store, whatever the envelope says.
            guard let data = try? Data(contentsOf: envelopeURL),
                // `.init()`: the echo-cli target imports `ReadOptions` as
                // `Int`, the app targets as an option set.
                let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: .init(), format: nil) as? [String: Any],
                let rawCaptureID = plist["captureID"] as? String,
                // Exactly the canonical form `stage` writes: `UUID(uuidString:)`
                // alone stops at a NUL byte and would accept a longer string.
                let captureID = UUID(uuidString: rawCaptureID)?.uuidString,
                captureID == rawCaptureID,
                let stagedFileName = plist["stagedFileName"] as? String,
                Self.isSafeFileName(stagedFileName)
            else {
                Self.logger.error("Kept an unreadable Watch file envelope for a later retry")
                continue
            }
            let receivedAt = (plist["receivedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let metadata = plist["metadata"] as? [String: Any] ?? [:]
            entries.append(
                Entry(
                    captureID: captureID,
                    command: metadata[Self.commandKey] as? String,
                    fileURL: directory.appendingPathComponent(stagedFileName),
                    originalFileName: plist["originalFileName"] as? String ?? stagedFileName,
                    metadata: metadata,
                    receivedAt: receivedAt ?? .distantPast,
                    envelopeURL: envelopeURL))
        }
        return entries.sorted {
            ($0.receivedAt, $0.captureID) < ($1.receivedAt, $1.captureID)
        }
    }

    /// Removes an applied entry. The envelope goes first: if the process dies
    /// between the two removals, the leftover is an orphaned audio file (kept,
    /// harmless), never an envelope that would apply the capture again.
    func complete(_ entry: Entry) throws {
        try FileManager.default.removeItem(at: entry.envelopeURL)
        do {
            try FileManager.default.removeItem(at: entry.fileURL)
        } catch CocoaError.fileNoSuchFile {
            // Already gone; the envelope removal above is what matters.
        }
    }

    // MARK: - Helpers

    private func envelopeURL(for captureID: String) -> URL {
        directory.appendingPathComponent(captureID + Self.envelopeSuffix)
    }

    /// The Watch's `bookmarkID` names the capture end to end, so a duplicate
    /// delivery lands on the same staged files and the same bookmark id. Only
    /// a valid UUID is trusted as a file name.
    private static func captureID(from metadata: [String: Any]) -> String {
        if let bookmarkID = metadata["bookmarkID"] as? String,
            let uuid = UUID(uuidString: bookmarkID)
        {
            return uuid.uuidString
        }
        return UUID().uuidString
    }

    /// A single, ordinary path component: not empty, not `.` or `..`, no
    /// separator or NUL byte, and short enough for one APFS name (255 bytes).
    /// Anything else could resolve to the store or its parent, or never be
    /// written at all. The checks read bytes, not `Character`s: a `/` followed
    /// by a combining mark is one `Character`, but the file system still sees
    /// the separator byte.
    static func isSafeFileName(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && name != "." && name != ".."
            && !bytes.contains(UInt8(ascii: "/")) && !bytes.contains(0)
            && name.decomposedStringWithCanonicalMapping.utf8.count <= 255
    }

    /// `transferFile` metadata is a property list by contract. If a value ever
    /// is not, keep the encodable keys rather than losing the whole capture.
    private static func propertyListSafe(_ metadata: [String: Any]) -> [String: Any] {
        if PropertyListSerialization.propertyList(metadata, isValidFor: .binary) {
            return metadata
        }
        return metadata.filter {
            PropertyListSerialization.propertyList([$0.key: $0.value], isValidFor: .binary)
        }
    }
}
