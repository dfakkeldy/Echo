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
/// missing old path and an existing rebased path. The pass is idempotent: a
/// book whose current id already holds any per-book key keeps its own state,
/// so once one generation has moved, later launches move nothing more.
nonisolated enum ContainerMoveResumeRebase {
    private static let logger = Logger(category: "ContainerMoveResumeRebase")

    nonisolated struct Outcome: Equatable, Sendable {
        var movedKeys = 0
        var skippedKeys = 0
        var rebasedLastLibraryBook = false
        var rewrittenManifests = 0
    }

    /// The SQL repair's re-keys, recorded as each one commits and cleared when
    /// a rebase run finishes. A re-key is the only record of which generation
    /// of a book is the newest. Without this record, a launch deferred to the
    /// background (or killed) between the SQL commit and the rebase would
    /// retry with no re-keys, because the SQL rows are already current.
    static let committedRekeysKey = "EchoAudiobooks.containerMove.committedRekeys"

    /// Hook for `DatabaseService.openForLaunch(onRekeyCommitted:)`.
    static func recordCommittedRekey(
        _ rekey: ContainerPathRepair.Rekey, defaults: UserDefaults = .standard
    ) {
        var recorded = defaults.array(forKey: committedRekeysKey) as? [[String]] ?? []
        recorded.append([rekey.oldID, rekey.newID])
        defaults.set(recorded, forKey: committedRekeysKey)
    }

    /// Launch hook for `DatabaseService.openForLaunch(afterContainerRepair:)`.
    /// Runs on the database opening queue, before any view restores a book.
    static func runAtLaunch(
        _ rekeys: [ContainerPathRepair.Rekey],
        defaults: UserDefaults = .standard,
        anchors: [ContainerPathRepair.Anchor] = ContainerPathRepair.defaultAnchors()
    ) {
        // Re-keys recorded by a launch that never reached this step come
        // first (they are older), then this launch's own. A recorded re-key
        // whose new id is itself stale belongs to an earlier move: drop it.
        let recorded = (defaults.array(forKey: committedRekeysKey) as? [[String]] ?? [])
            .compactMap { pair in
                pair.count == 2 ? ContainerPathRepair.Rekey(oldID: pair[0], newID: pair[1]) : nil
            }
            .filter { rekey in
                guard let current = ContainerPathRepair.rebasedID(rekey.newID, anchors: anchors)
                else { return true }
                return PathRebaser.canonical(current) == PathRebaser.canonical(rekey.newID)
            }
        var attested: [ContainerPathRepair.Rekey] = []
        for rekey in recorded + rekeys where !attested.contains(rekey) {
            attested.append(rekey)
        }
        let outcome = run(rekeys: attested, defaults: defaults, anchors: anchors)
        defaults.removeObject(forKey: committedRekeysKey)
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
        for (order, rekey) in rekeys.enumerated() {
            pairs.add(old: rekey.oldID, new: rekey.newID, attestedOrder: order)
        }

        // Every per-book key whose URL suffix is stale.
        let prefixes = Persistence.containerScopedKeyPrefixes
        var staleKeys: [StaleKey] = []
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
            staleKeys.append(StaleKey(key: key, prefix: prefix, id: id))
        }

        let lastBookID = defaults.string(forKey: Persistence.lastLibraryBookIDDefaultsKey)
        if let lastBookID, pairs.rebased(lastBookID) == nil,
            let derived = ContainerPathRepair.strandedRebase(
                of: lastBookID, anchors: anchors, fileManager: fileManager)
        {
            pairs.add(old: lastBookID, new: derived.newID)
        }

        // Manifests first. Their rewrite is idempotent, and the stale keys
        // below are what lets a later run rediscover these pairs, so the keys
        // move last: a run stopped part-way is finished by the next launch.
        // A track id can also be a generation older than its book's pair
        // (left behind by a build without this step), so fall back to the
        // SQL repair's own stranded-path check.
        for newID in pairs.newIDs {
            guard let folderURL = URL(string: newID), folderURL.isFileURL else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { continue }
            let result = PlaylistManifestService.rebaseTrackIDs(folderURL: folderURL) { id in
                pairs.rebased(id)
                    ?? ContainerPathRepair.strandedRebase(
                        of: id, anchors: anchors, fileManager: fileManager)?.newID
            }
            if case .success(true) = result { outcome.rewrittenManifests += 1 }
        }

        // Several stale generations of one book can map to the same current
        // book (a book that lived through two moves before this step existed).
        // One generation wins per book, and only its keys move, so the book's
        // progress, last track and pause time all come from the same
        // generation. The SQL repair names the newest one: its row moved with
        // the book on every earlier launch, so its old id is the generation the
        // app used last. Among generations it does not name, the one paused
        // most recently wins (Play clears the pause timestamp, so it cannot
        // outrank the SQL repair). Ranks are read before anything moves,
        // because the pause timestamp is itself one of the moved keys. Losing
        // keys are kept, like any value the current key already holds.
        var generations: [String: Set<String>] = [:]
        for stale in staleKeys {
            guard let newID = pairs.rebased(stale.id) else { continue }
            // A generation is one old container, in either spelling.
            generations[newID, default: []].insert(PathRebaser.canonical(stale.id))
        }
        // The current generation is a generation too, and it always wins. A
        // book whose current id already holds any per-book key, in either
        // spelling of the container, keeps its own state and takes nothing
        // from a stale generation. This is also what lets the pass settle:
        // once the winner's keys have moved, the losers' keys stay put on
        // every later launch instead of filling the gaps one by one.
        let current = Set(
            generations.keys.filter { newID in
                let ids = [newID, PathRebaser.otherSpelling(of: newID)].compactMap { $0 }
                return prefixes.contains { prefix in
                    ids.contains { defaults.object(forKey: prefix + $0) != nil }
                }
            })
        var winners: [String: String] = [:]
        for (newID, generationIDs) in generations where !current.contains(newID) {
            let ranked = generationIDs.map { id in
                let paused = [id, PathRebaser.otherSpelling(of: id)].compactMap { $0 }
                    .compactMap {
                        defaults.object(forKey: Persistence.pauseTimestampKeyPrefix + $0) as? Double
                    }
                    .max()
                return (
                    id: id,
                    rank: Rank(
                        pausedAt: paused ?? -.infinity,
                        attestedOrder: pairs.attestedOrder(of: id) ?? -1,
                        key: id))
            }
            winners[newID] = ranked.max(by: { $0.rank < $1.rank })?.id
        }
        // Both spellings of the winning generation can hold the same key.
        // The SQL repair's `/var` spelling moves first and wins, because that
        // is the id Library and CarPlay open the book by.
        let moveOrder = staleKeys.sorted { lhs, rhs in
            (lhs.id == PathRebaser.canonical(lhs.id) ? 0 : 1, lhs.key)
                < (rhs.id == PathRebaser.canonical(rhs.id) ? 0 : 1, rhs.key)
        }
        for stale in moveOrder {
            guard let newID = pairs.rebased(stale.id),
                winners[newID] == PathRebaser.canonical(stale.id)
            else {
                outcome.skippedKeys += 1
                continue
            }
            let newKey = stale.prefix + newID
            guard defaults.object(forKey: newKey) == nil else {
                outcome.skippedKeys += 1
                continue
            }
            guard let value = defaults.object(forKey: stale.key) else { continue }
            defaults.set(pairs.rewrite(value), forKey: newKey)
            defaults.removeObject(forKey: stale.key)
            outcome.movedKeys += 1
        }

        if let lastBookID, let newID = pairs.rebased(lastBookID) {
            defaults.set(newID, forKey: Persistence.lastLibraryBookIDDefaultsKey)
            outcome.rebasedLastLibraryBook = true
        }
        return outcome
    }

    private struct StaleKey {
        let key: String
        let prefix: String
        let id: String
    }

    /// Orders stale generations of one key: the SQL repair's order first
    /// (unnamed generations rank below every named one), then the newest
    /// pause, then the key itself so the choice is stable.
    private struct Rank: Comparable {
        var pausedAt: Double
        var attestedOrder: Int
        var key: String

        static func < (lhs: Rank, rhs: Rank) -> Bool {
            (lhs.attestedOrder, lhs.pausedAt, lhs.key) < (rhs.attestedOrder, rhs.pausedAt, rhs.key)
        }
    }
}

/// Old-to-new id prefix pairs. An id is rebased when it equals an old id or
/// lies inside an old folder; the longest matching old id wins.
///
/// iOS spells one container `/private/var/…` or `/var/…` depending on the API
/// that made the URL (a resolved bookmark gives `/private/var`, the container
/// directory APIs give `/var`), so pairs are keyed and matched in the `/var`
/// spelling. A result always takes the pair's new spelling: the one the SQL
/// repair wrote, which Library and CarPlay open books by and which the last
/// library book id is looked up with.
nonisolated struct PathRebaser: Sendable {
    /// Canonical old id to the new id as given.
    private var pairs: [String: String] = [:]
    private var attested: [String: Int] = [:]

    var newIDs: [String] { Set(pairs.values).sorted() }

    mutating func add(old: String, new: String, attestedOrder: Int? = nil) {
        let canonicalOld = Self.canonical(old)
        guard canonicalOld != Self.canonical(new) else { return }
        if pairs[canonicalOld] == nil { pairs[canonicalOld] = new }
        if let attestedOrder {
            attested[canonicalOld] = max(attested[canonicalOld] ?? -1, attestedOrder)
        }
    }

    func rebased(_ id: String) -> String? { match(id)?.rebased }

    /// The SQL repair's position for the pair `id` falls under (later is
    /// newer), or nil when the pair was derived from stale keys.
    func attestedOrder(of id: String) -> Int? {
        match(id).flatMap { attested[$0.old] }
    }

    /// The same container path in its other spelling, or nil when `id` is
    /// not under `/var` or `/private/var`.
    static func otherSpelling(of id: String) -> String? {
        if id.hasPrefix(privateVar) { return plainVar + id.dropFirst(privateVar.count) }
        if id.hasPrefix(plainVar) { return privateVar + id.dropFirst(plainVar.count) }
        return nil
    }

    private static let privateVar = "file:///private/var/"
    private static let plainVar = "file:///var/"

    /// The `/var` spelling of a container path.
    static func canonical(_ id: String) -> String {
        id.hasPrefix(privateVar) ? plainVar + id.dropFirst(privateVar.count) : id
    }

    private static func folder(_ id: String) -> String {
        id.hasSuffix("/") ? id : id + "/"
    }

    private func match(_ id: String) -> (old: String, rebased: String)? {
        let canonicalID = Self.canonical(id)
        var best: (old: String, new: String)?
        for (old, new) in pairs {
            let matches = canonicalID == old || canonicalID.hasPrefix(Self.folder(old))
            guard matches, old.count > (best?.old.count ?? -1) else { continue }
            best = (old, new)
        }
        guard let best else { return nil }
        if canonicalID == best.old { return (best.old, best.new) }
        let suffix = canonicalID.dropFirst(Self.folder(best.old).count)
        return (best.old, Self.folder(best.new) + suffix)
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
            // Sorted, so two stale keys that land on one key resolve the same
            // way on every run.
            for key in dictionary.keys.sorted() {
                guard let element = dictionary[key] else { continue }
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
