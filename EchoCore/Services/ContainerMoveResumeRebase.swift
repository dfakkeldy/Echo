// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import OSLog

/// Carries per-book resume state across an iOS app-container move.
///
/// `ContainerPathRepair` re-keys SQL rows when iOS moves the data container
/// to a new UUID path. `Persistence` also keeps per-book UserDefaults entries
/// keyed by, and holding, absolute `file://` URLs (progress, last track,
/// speed, loop mode, track and chapter order and enabled state), and each
/// book folder's `.echoplaylist.json` stores its last track and bookmark
/// tracks as absolute URLs. This step moves those keys to the current path
/// and rewrites the stored ids, so a book that resumes from UserDefaults (a
/// directly opened M4B has no manifest) finds its saved track and offset.
///
/// The SQL repair reports each book once, after its commit. A crash between
/// that commit and this step, or a book already repaired by an older build,
/// would strand the keys for good, so each run also derives old-to-new pairs
/// from the stale keys themselves with the SQL repair's own checks
/// (`ContainerPathRepair.strandedRebase`): a container-managed prefix, a
/// missing old path and an existing rebased path. The pass is idempotent and
/// never overwrites a value already stored under the current key.
nonisolated enum ContainerMoveResumeRebase {
    private static let logger = Logger(category: "ContainerMoveResumeRebase")

    nonisolated struct Outcome: Equatable, Sendable {
        var movedKeys = 0
        var skippedKeys = 0
        var rebasedLastLibraryBook = false
        var rewrittenManifests = 0
    }

    /// Launch hook for `DatabaseService.openForLaunch(afterContainerRepair:)`.
    /// Runs on the database opening queue, before any view restores a book.
    static func runAtLaunch(_ rekeys: [ContainerPathRepair.Rekey]) {
        let outcome = run(
            rekeys: rekeys, defaults: .standard, anchors: ContainerPathRepair.defaultAnchors())
        if outcome.movedKeys > 0 || outcome.rewrittenManifests > 0
            || outcome.rebasedLastLibraryBook
        {
            logger.notice(
                "Moved \(outcome.movedKeys, privacy: .public) resume key(s) and rewrote \(outcome.rewrittenManifests, privacy: .public) manifest(s) after a container move."
            )
        }
        if outcome.skippedKeys > 0 {
            logger.info(
                "Kept \(outcome.skippedKeys, privacy: .public) stranded resume key(s); the current key already holds a value."
            )
        }
    }

    @discardableResult
    static func run(
        rekeys: [ContainerPathRepair.Rekey],
        defaults: UserDefaults,
        anchors: [ContainerPathRepair.Anchor],
        fileManager: FileManager = .default
    ) -> Outcome {
        var outcome = Outcome()
        var pairs = PathRebaser()
        for rekey in rekeys {
            pairs.add(old: rekey.oldID, new: rekey.newID)
        }

        // Every per-book key whose URL suffix is stale, in a stable order so
        // a collision between two stale generations resolves the same way on
        // every run.
        let prefixes = Persistence.containerScopedKeyPrefixes
        var staleKeys: [(key: String, prefix: String, id: String)] = []
        for key in defaults.dictionaryRepresentation().keys.sorted() {
            // Longest prefix first, although no listed prefix contains another.
            guard
                let prefix = prefixes.filter({ key.hasPrefix($0) })
                    .max(by: { $0.count < $1.count })
            else { continue }
            let id = String(key.dropFirst(prefix.count))
            // `rebasedID` is a pure string check that skips ids already on
            // the current container before any filesystem lookup.
            if pairs.rebased(id) == nil,
                ContainerPathRepair.rebasedID(id, anchors: anchors) != nil,
                let derived = ContainerPathRepair.strandedRebase(
                    of: id, anchors: anchors, fileManager: fileManager)
            {
                pairs.add(old: id, new: derived.newID)
            }
            guard pairs.rebased(id) != nil else { continue }
            staleKeys.append((key: key, prefix: prefix, id: id))
        }

        for stale in staleKeys {
            guard let newID = pairs.rebased(stale.id),
                let value = defaults.object(forKey: stale.key)
            else { continue }
            let newKey = stale.prefix + newID
            guard defaults.object(forKey: newKey) == nil else {
                // The current generation already wrote this key; keep both.
                outcome.skippedKeys += 1
                continue
            }
            defaults.set(pairs.rewrite(value), forKey: newKey)
            defaults.removeObject(forKey: stale.key)
            outcome.movedKeys += 1
        }

        if let lastBookID = defaults.string(forKey: Persistence.lastLibraryBookIDDefaultsKey) {
            if pairs.rebased(lastBookID) == nil,
                let derived = ContainerPathRepair.strandedRebase(
                    of: lastBookID, anchors: anchors, fileManager: fileManager)
            {
                pairs.add(old: lastBookID, new: derived.newID)
            }
            if let newID = pairs.rebased(lastBookID) {
                defaults.set(newID, forKey: Persistence.lastLibraryBookIDDefaultsKey)
                outcome.rebasedLastLibraryBook = true
            }
        }

        // Manifests live inside the (already moved) book folder; only their
        // absolute track ids are stale.
        for newID in pairs.newIDs {
            guard let folderURL = URL(string: newID), folderURL.isFileURL else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { continue }
            let result = PlaylistManifestService.rebaseTrackIDs(folderURL: folderURL) {
                pairs.rebased($0)
            }
            if case .success(true) = result { outcome.rewrittenManifests += 1 }
        }
        return outcome
    }
}

/// Old-to-new id prefix pairs. An id is rebased when it equals an old id or
/// lies inside an old folder; the longest matching old id wins.
nonisolated struct PathRebaser: Sendable {
    private var pairs: [String: String] = [:]

    var newIDs: [String] { pairs.values.sorted() }

    mutating func add(old: String, new: String) {
        guard old != new, pairs[old] == nil else { return }
        pairs[old] = new
    }

    func rebased(_ id: String) -> String? {
        var best: (old: String, new: String)?
        for (old, new) in pairs {
            let matches: Bool
            if id == old {
                matches = true
            } else {
                let oldFolder = old.hasSuffix("/") ? old : old + "/"
                matches = id.hasPrefix(oldFolder)
            }
            guard matches, old.count > (best?.old.count ?? -1) else { continue }
            best = (old, new)
        }
        guard let best else { return nil }
        if id == best.old { return best.new }
        let oldFolder = best.old.hasSuffix("/") ? best.old : best.old + "/"
        let newFolder = best.new.hasSuffix("/") ? best.new : best.new + "/"
        return newFolder + id.dropFirst(oldFolder.count)
    }

    /// Rewrites every string, array element and dictionary key or value that
    /// names a rebased path. Other property-list values pass through.
    func rewrite(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return rebased(string) ?? string
        case let array as [Any]:
            return array.map { rewrite($0) }
        case let dictionary as [String: Any]:
            var result: [String: Any] = [:]
            for (key, element) in dictionary {
                let newKey = rebased(key) ?? key
                // An entry already under the current key wins over a stale one.
                if result[newKey] != nil, newKey != key { continue }
                result[newKey] = rewrite(element)
            }
            return result
        default:
            return value
        }
    }
}
