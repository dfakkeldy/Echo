// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import Foundation
import GRDB
import Observation
import Testing

@testable import Echo

@MainActor
struct RenderFanoutTests {
    @MainActor
    private final class Counter {
        var value = 0

        func track(_ access: @escaping @MainActor () -> Void) {
            withObservationTracking {
                access()
            } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.value += 1
                    self.track(access)
                }
            }
        }
    }

    @Test func playbackTicksDoNotInvalidateBookMetadata() async throws {
        let url = try await SilentAudioFixture.makeSilentM4A(seconds: 30)
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(
            node, to: engine.mainMixerNode,
            format: try AVAudioFile(forReading: url).processingFormat)
        let audio = AudioEngine(engine: engine, playerNode: node)
        defer {
            audio.cleanup()
            try? FileManager.default.removeItem(at: url)
        }
        try audio.replaceCurrentItem(with: url).get()
        let state = PlaybackState()
        state.tracks = [Track(url: url, title: "Performance fixture")]
        state.durationSeconds = audio.duration
        let presenter = PlaybackProgressPresenter()
        presenter.state = state
        presenter.audioEngine = audio
        presenter.updateProgress()

        let changes = Counter()
        changes.track { [weak state] in
            _ = state?.currentTitle
            _ = state?.durationText
        }
        for tick in 1...20 {
            audio.seek(to: Double(tick) / 2, completion: nil)
            presenter.updateProgress()
        }
        #expect(state.elapsedText != "--:--")
        #expect(changes.value == 0)
    }

    #if DEBUG || PERF_FIXTURES
        @Test func readerReloadPublishesOneSectionInvalidation() throws {
            let database = try DatabaseService(inMemory: ())
            try PerformanceFixtures.seed(database, bookID: "perf-book")
            let reader = ReaderFeedViewModel(
                audiobookID: "perf-book", db: database.writer, playlistFolderURL: nil)
            let changes = Counter()
            changes.track { [weak reader] in _ = reader?.displaySections }
            reader.reload()
            #expect(changes.value == 1)
            #expect(reader.sections.flatMap(\.items).count >= PerformanceFixtures.blocks)
        }

    #endif

    @Test func renderProgressDoesNotInvalidateRunningState() {
        let state = NarrationState()
        state.beginSession(defaultVoiceID: VoiceID("af_heart"))
        state.transitionRender(to: .planning, event: nil)
        let timestamp = Date(timeIntervalSince1970: 0)
        let changes = Counter()
        changes.track { [weak state] in _ = state?.isRunning }
        for block in 1...20 {
            state.transitionRender(
                to: .rendering(
                    .init(
                        chapterDisplayNumber: 1, segmentIndex: nil, voiceID: VoiceID("af_heart"),
                        completedBlocks: block, totalBlocks: 20, startedAt: timestamp,
                        lastProgressAt: timestamp
                    )), event: nil, at: timestamp)
        }
        #expect(changes.value == 0)
    }
}
