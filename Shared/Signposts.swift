// SPDX-License-Identifier: GPL-3.0-or-later
import OSLog

nonisolated enum Signposts {
    static let launch = make("Launch")
    static let player = make("Player")
    static let reader = make("Reader")
    static let pdf = make("PDF")
    static let shelf = make("Shelf")
    static let stats = make("Stats")
    static let capture = make("Capture")
    static let watch = make("Watch")
    static let narration = make("Narration")

    private static func make(_ category: String) -> OSSignposter {
        OSSignposter(subsystem: Logger.echoSubsystem, category: category)
    }

    struct Interval: Sendable {
        let signposter: OSSignposter
        let name: StaticString
        let state: OSSignpostIntervalState

        var id: ObjectIdentifier { ObjectIdentifier(state) }

        func end() {
            signposter.endInterval(name, state)
        }
    }

    static func begin(_ signposter: OSSignposter, _ name: StaticString) -> Interval {
        Interval(
            signposter: signposter, name: name,
            state: signposter.beginInterval(name, id: signposter.makeSignpostID()))
    }
}
