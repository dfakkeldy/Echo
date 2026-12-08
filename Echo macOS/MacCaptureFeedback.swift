// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

@MainActor
enum MacCaptureFeedback {
    static func present(
        _ result: CaptureResult,
        context: FeedbackPresenter.Context,
        earcon: (FeedbackPresenter.Earcon) -> Void,
        capsule: (String) -> Void
    ) {
        FeedbackPresenter(result, context: context).present(
            haptic: { _ in },
            earcon: earcon,
            announce: { message in
                NSAccessibility.post(
                    element: NSApplication.shared,
                    notification: .announcementRequested,
                    userInfo: [
                        .announcement: message,
                        .priority: NSAccessibilityPriorityLevel.high.rawValue,
                    ]
                )
            },
            capsule: capsule
        )
    }
}
