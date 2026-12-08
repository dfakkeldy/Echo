// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

nonisolated enum CaptureResult: Equatable, Sendable {
    enum Failure: Equatable, Sendable {
        case notSaving
        case unavailable
        case writeFailed
    }

    case acknowledged
    case committed
    case queued
    case failed(Failure)

    /// Call after determining whether the store can make a durable write.
    static func persist(isSaving: Bool, write: () throws -> Void) -> Self {
        guard isSaving else { return .failed(.notSaving) }
        do {
            try write()
            return .committed
        } catch {
            return .failed(.writeFailed)
        }
    }
}

nonisolated struct FeedbackPresenter {
    enum Context: CaseIterable, Sendable {
        case screenOn, screenOff, remote, carPlay
    }

    enum Haptic: Equatable, Sendable {
        case acknowledgement, committed, queued, failure
    }

    enum Earcon: Equatable, Sendable {
        case committed, queued
    }

    struct Cues: Equatable, Sendable {
        let haptic: Haptic?
        let earcon: Earcon?
        let announcement: String?
        let capsule: String?
    }

    let cues: Cues

    init(_ result: CaptureResult, context: Context) {
        let haptic: Haptic
        let earcon: Earcon?
        let message: String?
        switch result {
        case .acknowledged:
            (haptic, earcon, message) = (.acknowledgement, nil, nil)
        case .committed:
            (haptic, earcon, message) = (.committed, .committed, String(localized: "Saved"))
        case .queued:
            (haptic, earcon, message) = (.queued, .queued, String(localized: "Queued to send"))
        case .failed(.notSaving):
            (haptic, earcon, message) = (
                .failure, nil, String(localized: "Not saved: Echo is running without storage")
            )
        case .failed(.unavailable), .failed(.writeFailed):
            (haptic, earcon, message) = (.failure, nil, String(localized: "Couldn’t save"))
        }
        switch context {
        case .screenOn:
            cues = Cues(haptic: haptic, earcon: nil, announcement: message, capsule: message)
        case .screenOff:
            cues = Cues(haptic: haptic, earcon: earcon, announcement: message, capsule: nil)
        case .remote, .carPlay:
            cues = Cues(haptic: nil, earcon: earcon, announcement: message, capsule: nil)
        }
    }

    @MainActor
    func present(
        haptic: (Haptic) -> Void,
        earcon: (Earcon) -> Void,
        announce: (String) -> Void,
        capsule: (String) -> Void
    ) {
        if let cue = cues.haptic { haptic(cue) }
        if let cue = cues.earcon { earcon(cue) }
        if let message = cues.announcement { announce(message) }
        if let message = cues.capsule { capsule(message) }
    }
}
