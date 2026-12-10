// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// Reads, writes, and migrates `.echoplaylist.json` manifest files within
/// playlist folders. The manifest consolidates per-folder state (track order,
/// enabled states, speed, loop mode, playback progress, bookmarks) into a
/// single portable JSON file stored alongside the audio files.
///
/// Every read and mutation runs through `serialQueue` so periodic resume
/// checkpoints and other manifest updates never race or clobber one another.
nonisolated struct PlaylistManifestService {

    static let fileName = ".echoplaylist.json"

    private static let logger = Logger(subsystem: Logger.echoSubsystem, category: "Persistence")

    /// Single serial queue coordinating `.echoplaylist.json` reads/writes and
    /// `ResumeCheckpointWriter` commits.
    static let serialQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.echo.playlistManifest.serial", qos: .utility)
        queue.setSpecific(key: serialQueueKey, value: 1)
        return queue
    }()

    private static let serialQueueKey = DispatchSpecificKey<UInt8>()

    /// Executes `body` on `serialQueue` without deadlocking if already running on it.
    static func performSerialized<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: serialQueueKey) != nil {
            return try body()
        }
        return try serialQueue.sync(execute: body)
    }

    // MARK: - Read / Write

    /// Plain reads run directly against the atomic manifest file so main-actor
    /// callers never block behind an in-flight background checkpoint write.
    /// Every writer uses `.atomic` write-then-rename, so readers always observe
    /// either the complete previous manifest or the complete new manifest.
    static func read(from folderURL: URL) -> EchoPlaylistManifest? {
        readUnlocked(from: folderURL)
    }

    @discardableResult
    static func write(
        _ manifest: EchoPlaylistManifest,
        to folderURL: URL,
        writeData: (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) -> Result<Void, Error> {
        performSerialized {
            writeUnlocked(manifest, to: folderURL, writeData: writeData)
        }
    }

    // MARK: - Migration

    /// Builds a manifest from existing UserDefaults data, preserving all
    /// per-folder state. Called once when a folder is opened and no manifest
    /// exists yet.
    @MainActor
    static func migrate(
        from persistence: Persistence,
        folderURL: URL,
        tracks: [Track],
        bookmarks: [Bookmark],
        defaultSpeed: Float = 1.25
    ) -> EchoPlaylistManifest {
        let key = folderURL.absoluteString

        let manifestTracks = tracks.map { track in
            EchoPlaylistManifest.ManifestTrack(
                file: track.url.lastPathComponent,
                title: track.title,
                duration: nil,
                enabled: track.isEnabled
            )
        }

        let progress = persistence.getBookProgress(for: key)
        let speed = persistence.getSpeed(for: key) ?? defaultSpeed
        let loopMode = persistence.getLoopMode(for: key) ?? "off"

        let manifestBookmarks: [EchoPlaylistManifest.ManifestBookmark]? =
            bookmarks.isEmpty
            ? nil
            : bookmarks.map { bm in
                EchoPlaylistManifest.ManifestBookmark(
                    id: bm.id.uuidString,
                    title: bm.title,
                    timestamp: bm.timestamp,
                    trackId: bm.trackId,
                    note: bm.note
                )
            }

        return EchoPlaylistManifest(
            version: 1,
            title: folderURL.lastPathComponent,
            author: nil,
            tracks: manifestTracks,
            playbackState: EchoPlaylistManifest.ManifestPlaybackState(
                lastTrackId: progress?.trackId,
                lastPosition: progress?.time ?? 0,
                speed: Double(speed),
                loopMode: loopMode
            ),
            bookmarks: manifestBookmarks
        )
    }

    // MARK: - Targeted Updates

    /// Repairs manifests created before generated review reels were excluded.
    /// Preserve all ordinary entries and book metadata, including files that
    /// may be temporarily unavailable from the file provider.
    static func removeAuxiliaryTracks(folderURL: URL, tracks: [Track]) {
        performSerialized {
            guard var manifest = readUnlocked(from: folderURL) else { return }
            let removed = manifest.tracks.filter {
                PlaylistManager.isAuxiliaryNarrationArtifact(folderURL.appending(path: $0.file))
            }
            guard !removed.isEmpty else { return }

            let removedFiles = Set(removed.map(\.file))
            manifest.tracks.removeAll { removedFiles.contains($0.file) }
            let removedIDs = Set(removed.map { folderURL.appending(path: $0.file).absoluteString })
            if let lastID = manifest.playbackState.lastTrackId, removedIDs.contains(lastID) {
                manifest.playbackState.lastTrackId = tracks.first?.id
                manifest.playbackState.lastPosition = 0
            }
            _ = writeUnlocked(manifest, to: folderURL)
        }
    }

    @discardableResult
    static func updatePlaybackState(
        folderURL: URL,
        speed: Float? = nil,
        loopMode: String? = nil,
        lastTrackId: String? = nil,
        lastPosition: Double? = nil,
        writeData: (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) -> Result<Void, Error> {
        performSerialized {
            guard FileManager.default.fileExists(atPath: folderURL.path) else {
                let error = CocoaError(
                    .fileNoSuchFile,
                    userInfo: [NSFilePathErrorKey: folderURL.path])
                logger.error(
                    "Playlist manifest update failed because folder is unavailable: \(error.localizedDescription, privacy: .private)"
                )
                return .failure(error)
            }
            let manifestURL = folderURL.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: manifestURL.path) else {
                return .success(())
            }
            var manifest: EchoPlaylistManifest
            do {
                let data = try Data(contentsOf: manifestURL)
                manifest = try JSONDecoder().decode(EchoPlaylistManifest.self, from: data)
            } catch {
                logger.error(
                    "Playlist manifest read failed during playback state update: \(error.localizedDescription, privacy: .private)"
                )
                return .failure(error)
            }
            if let s = speed { manifest.playbackState.speed = Double(s) }
            if let lm = loopMode { manifest.playbackState.loopMode = lm }
            if let lt = lastTrackId { manifest.playbackState.lastTrackId = lt }
            if let lp = lastPosition {
                manifest.playbackState.lastPosition = lp
                manifest.playbackState.updatedAt = Date().timeIntervalSince1970 * 1000
            }
            return writeUnlocked(manifest, to: folderURL, writeData: writeData)
        }
    }

    /// Rewrites the absolute track ids the manifest stores (`lastTrackId` and
    /// bookmark `trackId`s) through `rebase` after an app-container move.
    /// `rebase` returns nil for an id that needs no change. `lastPosition` and
    /// `updatedAt` stay as they are: a path rewrite is not a newer local
    /// position and must not win ABS reconciliation. Writes only when an id
    /// changed; `.success(true)` means the manifest was rewritten.
    @discardableResult
    static func rebaseTrackIDs(
        folderURL: URL,
        rebase: (String) -> String?
    ) -> Result<Bool, Error> {
        performSerialized {
            guard var manifest = readUnlocked(from: folderURL) else { return .success(false) }
            var changed = false
            if let lastTrackID = manifest.playbackState.lastTrackId,
                let rebased = rebase(lastTrackID), rebased != lastTrackID
            {
                manifest.playbackState.lastTrackId = rebased
                changed = true
            }
            if var bookmarks = manifest.bookmarks {
                for index in bookmarks.indices {
                    guard let trackID = bookmarks[index].trackId, let rebased = rebase(trackID),
                        rebased != trackID
                    else { continue }
                    bookmarks[index].trackId = rebased
                    changed = true
                }
                manifest.bookmarks = bookmarks
            }
            guard changed else { return .success(false) }
            return writeUnlocked(manifest, to: folderURL).map { true }
        }
    }

    static func updateTrackOrder(folderURL: URL, tracks: [Track]) {
        performSerialized {
            guard var manifest = readUnlocked(from: folderURL) else { return }
            let orderedFiles = tracks.map(\.url.lastPathComponent)
            manifest.tracks.sort { a, b in
                let ai = orderedFiles.firstIndex(of: a.file) ?? Int.max
                let bi = orderedFiles.firstIndex(of: b.file) ?? Int.max
                return ai < bi
            }
            _ = writeUnlocked(manifest, to: folderURL)
        }
    }

    /// `states` is keyed by `Track.id`, the track's absolute URL string, while
    /// the manifest stores a portable relative `file` name. Rebuild the track
    /// URL per entry so the two key spaces line up, and still accept a bare
    /// file name so a manifest-relative caller resolves too.
    static func updateEnabledStates(folderURL: URL, states: [String: Bool]) {
        performSerialized {
            guard var manifest = readUnlocked(from: folderURL) else { return }
            for i in manifest.tracks.indices {
                let file = manifest.tracks[i].file
                let trackID = folderURL.appending(path: file).absoluteString
                if let enabled = states[trackID] ?? states[file] {
                    manifest.tracks[i].enabled = enabled
                }
            }
            _ = writeUnlocked(manifest, to: folderURL)
        }
    }

    static func updateBookmarks(folderURL: URL, bookmarks: [Bookmark]) {
        performSerialized {
            guard var manifest = readUnlocked(from: folderURL) else { return }
            manifest.bookmarks =
                bookmarks.isEmpty
                ? nil
                : bookmarks.map { bm in
                    EchoPlaylistManifest.ManifestBookmark(
                        id: bm.id.uuidString,
                        title: bm.title,
                        timestamp: bm.timestamp,
                        trackId: bm.trackId,
                        note: bm.note
                    )
                }
            _ = writeUnlocked(manifest, to: folderURL)
        }
    }

    // MARK: - Unlocked I/O (must run inside `performSerialized`)

    private static func readUnlocked(from folderURL: URL) -> EchoPlaylistManifest? {
        let manifestURL = folderURL.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
            let data = try? Data(contentsOf: manifestURL)
        else { return nil }
        return try? JSONDecoder().decode(EchoPlaylistManifest.self, from: data)
    }

    @discardableResult
    private static func writeUnlocked(
        _ manifest: EchoPlaylistManifest,
        to folderURL: URL,
        writeData: (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) -> Result<Void, Error> {
        let manifestURL = folderURL.appendingPathComponent(fileName)
        do {
            let data = try JSONEncoder().encode(manifest)
            try writeData(data, manifestURL)
            return .success(())
        } catch {
            logger.error(
                "Playlist manifest write failed: \(error.localizedDescription, privacy: .private)"
            )
            return .failure(error)
        }
    }
}
