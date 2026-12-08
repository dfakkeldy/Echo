// SPDX-License-Identifier: GPL-3.0-or-later
import WatchKit

@MainActor
enum WatchCaptureFeedback {
    static func present(
        _ result: CaptureResult,
        context: FeedbackPresenter.Context,
        earcon: (FeedbackPresenter.Earcon) -> Void,
        announce: (String) -> Void,
        capsule: (String) -> Void
    ) {
        FeedbackPresenter(result, context: context).present(
            haptic: { cue in
                let type: WKHapticType =
                    switch cue {
                    case .acknowledgement: .click
                    case .committed: .success
                    case .queued: .directionUp
                    case .failure: .failure
                    }
                WKInterfaceDevice.current().play(type)
            },
            earcon: earcon,
            announce: announce,
            capsule: capsule
        )
    }
}
