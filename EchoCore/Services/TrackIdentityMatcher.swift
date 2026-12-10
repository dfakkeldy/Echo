// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Resolves a saved track identity against the tracks loaded for the current
/// book.
///
/// `Track.id` is the track's absolute `file://` URL string, so every saved
/// identity (the manifest's `lastTrackId`, the UserDefaults progress
/// `trackId`) embeds the app container path from the time it was written.
/// iOS moves the data container to a new UUID path on updates and
/// reinstalls, so after a move the saved string names a dead path while the
/// same files load from the new one. Resolution order:
///
/// 1. the exact id, raw and then percent-decoded;
/// 2. the same container-relative path: everything from the first container
///    root directory (`/Documents/`, `/Library/Application Support/`, …, the
///    roots `ContainerPathRepair` rebases) to the end;
/// 3. the same path relative to the book folder, anchored on the folder's own
///    name, so `Disc 1/01.mp3` and `Disc 2/01.mp3` never collide;
/// 4. nil, and the caller keeps its own fallback (index 0).
///
/// The candidates are only the current book's tracks, so a looser step can
/// never pick another book's file.
nonisolated struct TrackIdentityMatcher: Sendable {
    /// Container root directories, percent-decoded. These are the markers of
    /// `ContainerPathRepair.defaultAnchors()`; a test keeps the lists aligned.
    static let containerMarkers: [String] = [
        "/Library/Application Support/",
        "/Documents/",
        "/Library/Caches/",
        "/File Provider Storage/",
    ]

    private let exactIndex: [String: Int]
    private let normalizedIndex: [String: Int]
    private let containerRelativeIndex: [String: Int]
    /// Folder-anchored relative path components per track, longest first.
    private let bookRelative: [(components: [String], index: Int)]

    /// - Parameters:
    ///   - trackIDs: the loaded tracks' ids (`Track.id`), in playlist order.
    ///   - folderURL: the folder the tracks were loaded from
    ///     (`PlaybackState.folderURL`). For a directly opened M4B this is its
    ///     parent folder, not the file.
    init(trackIDs: [String], folderURL: URL?) {
        var exact: [String: Int] = [:]
        var normalized: [String: Int] = [:]
        var containerRelative: [String: Int] = [:]
        var relative: [(components: [String], index: Int)] = []
        let folderComponents = folderURL.map { Self.pathComponents(of: $0.absoluteString) }

        for (index, id) in trackIDs.enumerated() {
            if exact[id] == nil { exact[id] = index }
            let path = Self.normalized(id)
            if normalized[path] == nil { normalized[path] = index }
            if let key = Self.containerRelativeKey(ofNormalized: path),
                containerRelative[key] == nil
            {
                containerRelative[key] = index
            }
            if let folderComponents, let folderName = folderComponents.last {
                let components = Self.pathComponents(ofNormalized: path)
                if components.count > folderComponents.count,
                    components.starts(with: folderComponents)
                {
                    relative.append(
                        (
                            components: [folderName]
                                + components.dropFirst(folderComponents.count),
                            index: index
                        ))
                }
            }
        }

        exactIndex = exact
        normalizedIndex = normalized
        containerRelativeIndex = containerRelative
        // Stable sort keeps playlist order among equal lengths.
        bookRelative = relative.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.components.count != rhs.element.components.count {
                    return lhs.element.components.count > rhs.element.components.count
                }
                return lhs.offset < rhs.offset
            }
            .map { $0.element }
    }

    /// The index of the track `savedTrackID` names, or nil when none matches.
    func index(of savedTrackID: String) -> Int? {
        if let index = exactIndex[savedTrackID] { return index }
        let path = Self.normalized(savedTrackID)
        if let index = normalizedIndex[path] { return index }
        if let key = Self.containerRelativeKey(ofNormalized: path),
            let index = containerRelativeIndex[key]
        {
            return index
        }
        guard !bookRelative.isEmpty else { return nil }
        let savedComponents = Self.pathComponents(ofNormalized: path)
        for candidate in bookRelative
        where savedComponents.count >= candidate.components.count
            && Array(savedComponents.suffix(candidate.components.count)) == candidate.components
        {
            return candidate.index
        }
        return nil
    }

    /// Convenience for one lookup. Takes the exact-match fast path before
    /// building any index.
    static func index(of savedTrackID: String, in trackIDs: [String], folderURL: URL?) -> Int? {
        if let index = trackIDs.firstIndex(of: savedTrackID) { return index }
        return TrackIdentityMatcher(trackIDs: trackIDs, folderURL: folderURL)
            .index(of: savedTrackID)
    }

    // MARK: - Normalization

    /// Percent-decoded, canonically composed form, so `%20` and a literal
    /// space agree and NFC/NFD spellings of the same name compare equal.
    static func normalized(_ id: String) -> String {
        (id.removingPercentEncoding ?? id).precomposedStringWithCanonicalMapping
    }

    /// The suffix from the earliest container root marker, marker included,
    /// or nil when the path has none.
    static func containerRelativeKey(ofNormalized path: String) -> String? {
        var earliest: Range<String.Index>?
        for marker in containerMarkers {
            guard let range = path.range(of: marker) else { continue }
            if let current = earliest, current.lowerBound <= range.lowerBound { continue }
            earliest = range
        }
        guard let earliest, earliest.upperBound < path.endIndex else { return nil }
        return String(path[earliest.lowerBound...])
    }

    static func pathComponents(of id: String) -> [String] {
        pathComponents(ofNormalized: normalized(id))
    }

    /// Path components without the `file://` scheme and without a leading
    /// `private` (iOS reports container paths both as `/private/var/…` and
    /// `/var/…`).
    static func pathComponents(ofNormalized path: String) -> [String] {
        var body = Substring(path)
        if body.hasPrefix("file://") { body = body.dropFirst("file://".count) }
        var components = body.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        if components.first == "private" { components.removeFirst() }
        return components
    }
}
