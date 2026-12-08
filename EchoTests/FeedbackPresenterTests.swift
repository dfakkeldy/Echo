// SPDX-License-Identifier: GPL-3.0-or-later
import Testing

@testable import Echo

struct FeedbackPresenterTests {
    @Test(arguments: FeedbackPresenter.Context.allCases)
    func routesEveryResult(context: FeedbackPresenter.Context) {
        let rows: [(CaptureResult, FeedbackPresenter.Haptic, FeedbackPresenter.Earcon?, String?)] =
            [
                (.acknowledged, .acknowledgement, nil, nil),
                (.committed, .committed, .committed, "Saved"),
                (.queued, .queued, .queued, "Queued to send"),
                (.failed(.notSaving), .failure, nil, "Not saved: Echo is running without storage"),
                (.failed(.unavailable), .failure, nil, "Couldn’t save"),
                (.failed(.writeFailed), .failure, nil, "Couldn’t save"),
            ]
        for (result, haptic, earcon, message) in rows {
            let cues = FeedbackPresenter(result, context: context).cues
            let onDevice = context == .screenOn || context == .screenOff
            #expect(cues.haptic == (onDevice ? haptic : nil))
            #expect(cues.earcon == (context == .screenOn ? nil : earcon))
            #expect(cues.announcement == message)
            #expect(cues.capsule == (context == .screenOn ? message : nil))
        }
    }

    @Test func inMemoryCaptureDoesNotCallTheWriter() throws {
        let database = try DatabaseService(inMemory: ())
        var called = false
        let result = CaptureResult.persist(isSaving: database.dbPath != ":memory:") {
            called = true
        }
        #expect(result == .failed(.notSaving))
        #expect(!called)
        let passage = MarkedPassageCapture.capture(
            bookID: "book", isItemLoaded: true, time: 20, snippet: nil,
            isSaving: database.dbPath != ":memory:",
            persist: { _ in called = true }
        )
        #expect(passage == .notSaving)
        #expect(!called)
    }
}
