// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import GRDB
import SwiftUI
import UIKit
import os.log

struct ReaderTab: View {
    let folderURL: URL
    let bookURL: URL
    @Binding private var followState: ReaderFollowState
    let viewportAnchor: ReaderViewportAnchor?
    let viewportPublicationContext: ReaderViewportPublicationContext
    let onViewportAnchorCaptured: (ReaderViewportPublication) -> Void
    let rootOverlayClearance: CGFloat
    let returnRequest: Int
    let claimReturnRequest: (Int) -> Bool
    let onReturnTargetResolved: (Bool) -> Void
    var audiobookID: String { bookURL.absoluteString }

    init(
        folderURL: URL,
        bookURL: URL? = nil,
        followState: Binding<ReaderFollowState>,
        viewportAnchor: ReaderViewportAnchor?,
        viewportPublicationContext: ReaderViewportPublicationContext,
        onViewportAnchorCaptured: @escaping (ReaderViewportPublication) -> Void,
        rootOverlayClearance: CGFloat,
        returnRequest: Int,
        claimReturnRequest: @escaping (Int) -> Bool,
        onReturnTargetResolved: @escaping (Bool) -> Void
    ) {
        self.folderURL = folderURL
        self.bookURL = bookURL ?? folderURL
        _followState = followState
        self.viewportAnchor = viewportAnchor
        self.viewportPublicationContext = viewportPublicationContext
        self.onViewportAnchorCaptured = onViewportAnchorCaptured
        self.rootOverlayClearance = rootOverlayClearance
        self.returnRequest = returnRequest
        self.claimReturnRequest = claimReturnRequest
        self.onReturnTargetResolved = onReturnTargetResolved
    }
    @Environment(PlayerModel.self) var model
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(FreeTierGate.self) var freeTierGate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var readerOpen: Signposts.Interval?
    @State internal var viewModel: ReaderFeedViewModel?
    @State internal var showChapterPickerForBlockID: String? = nil
    @State internal var showCardColorPickerForBlockID: String? = nil
    @State internal var showChapterThemePickerForBlockID: String? = nil
    @State private var isHeaderVisible = true
    @State private var topPartTitle: String? = nil
    @State private var topChapterTitle: String? = nil
    @State private var topSectionTitle: String? = nil
    @State private var topChapterThemeColor: String? = nil
    @State internal var pulseBlockID: String? = nil
    @State internal var pulseResetTask: Task<Void, Never>?
    @State private var forceScrollBlockID: String? = nil
    @State private var forceScrollTrigger: Int = 0
    @State private var forceScrollIntent: ReaderScrollIntent? = nil

    /// AVAudioPlayer for voice memo playback (Phase 4). Retained so playback
    /// continues until the user taps a different memo or leaves the screen.
    @State private var memoPlayer: AVAudioPlayer?
    /// Recorder for capturing standalone voice memos (Phase 4). Destination is
    /// the book folder's `voice-memos/` subdirectory so relative `filePath` rows
    /// survive across relaunches when re-joined with `folderURL`.
    @State private var memoRecorder = VoiceMemoRecorder(
        destinationDirectory: FileLocations.applicationSupportDirectory
            .appendingPathComponent("voice-memos-tmp", isDirectory: true))
    @State private var isComposingReaderNote = false
    @State private var readerNoteText = ""
    @State private var readerCaptureError: String?
    @State private var pendingMemoSave:
        (url: URL, duration: TimeInterval, blockID: String, bookID: String)?
    @State private var composingNoteBlockID: String?
    @State private var recordingMemoBlockID: String?

    /// Coalesces per-chapter `.timelineItemsIngested` posts during a narration
    /// render into a single trailing `reload()` (reload re-reads the whole book on
    /// the main thread — running it per chapter is O(chapters²) over a render run).
    @State private var readerReloadToken = 0
    @State private var readerIngestionReloadTracker = ReaderIngestionReloadTracker()
    @State private var showSessions = false
    @AppStorage("hasSeenReaderContextMenuHint") private var hasSeenContextMenuHint = false
    @State private var showAlignmentBanner = false
    @State private var hasDismissedAlignmentBanner = false
    let haptic = UIImpactFeedbackGenerator(style: .medium)
    let logger = Logger(category: "ReaderTab")

    @State private var readerSettings = ReaderSettings(
        fontSize: 17, lineSpacing: 1.4, cardTintHex: "#F5F0E8", appFont: "System"
    )

    @ViewBuilder
    private var topChapterHeaderView: some View {
        HStack(spacing: 0) {
            Button {
                model.previousSectionOrRestart()
                Haptic.play(.light)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.tracks.isEmpty)
            .accessibilityLabel(Text("Previous section"))

            VStack(spacing: 4) {
                if let part = topPartTitle, !part.isEmpty {
                    Text(part)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                }
                if let title = topChapterTitle, !title.isEmpty,
                    !Self.repeatsHeader(ChapterLabel.name(title), part: topPartTitle, chapter: nil)
                {
                    let isTop = topPartTitle?.isEmpty ?? true
                    Text(ChapterLabel.name(title))
                        .font(isTop ? .headline : .subheadline)
                        .foregroundStyle(isTop ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.top, isTop ? 8 : 0)
                }
                if let section = topSectionTitle, !section.isEmpty,
                    !Self.repeatsHeader(section, part: topPartTitle, chapter: topChapterTitle)
                {
                    Text(section)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                } else {
                    Spacer().frame(height: 4)
                }
            }
            .frame(maxWidth: .infinity)

            Button {
                model.nextSection()
                Haptic.play(.light)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.tracks.isEmpty)
            .accessibilityLabel(Text("Next section"))
        }
        // Audit D2: the header floats in the same tonal world as the rest of
        // the app — chapter theme color when set, else the cover accent.
        .background(
            Rectangle()
                .fill(topChapterThemeColor.map { Color(hex: $0) } ?? model.coverTheme.accent)
                .opacity(topChapterThemeColor != nil ? 0.3 : 0.12)
        )
        .background(.ultraThinMaterial)
        .shadow(color: Color.black.opacity(0.05), radius: 3, y: 2)
        .zIndex(1)
    }

    /// True when the section line would print the same words as the line
    /// above it (an EPUB's "Titlepage" chapter whose only heading is also
    /// "Titlepage"), so the header shows the name once.
    static func repeatsHeader(_ section: String, part: String?, chapter: String?) -> Bool {
        let key = section.trimmingCharacters(in: .whitespacesAndNewlines)
        return [part, chapter.map { ChapterLabel.name($0) }, chapter]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains {
                $0.compare(key, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
    }

    @ViewBuilder
    private var feedCollectionView: some View {
        if let vm = viewModel {
            let query: String? = model.epubSearchText.isEmpty ? nil : model.epubSearchText
            let bindableVM = Bindable(vm)

            ZStack {
                ReaderFeedCollectionView(
                    sections: vm.displaySections,
                    activeBlockID: bindableVM.activeBlockID,
                    activeWord: vm.activeWord,
                    isHeaderVisible: $isHeaderVisible,
                    followState: $followState,
                    viewportAnchor: viewportAnchor,
                    viewportPublicationContext: viewportPublicationContext,
                    onViewportAnchorCaptured: onViewportAnchorCaptured,
                    onParagraphVisible: readerOpen.map { measurement in
                        {
                            guard readerOpen?.id == measurement.id else { return }
                            finishReaderOpen()
                        }
                    },
                    reduceMotion: reduceMotion,
                    onReturnTargetResolved: onReturnTargetResolved,
                    topPartTitle: $topPartTitle,
                    topChapterTitle: $topChapterTitle,
                    topSectionTitle: $topSectionTitle,
                    topChapterThemeColor: $topChapterThemeColor,
                    settings: readerSettings,
                    pageAccent: UIColor(model.resolvedThemeTint ?? model.coverTheme.accent),
                    alignmentStatusByBlockID: vm.alignmentStatusByBlockID,
                    audioStartTimeByBlockID: vm.audioStartTimeByBlockID,
                    chapterHasAudio: vm.chapterHasAudio,
                    chapterThemeColorByKey: vm.chapterThemeColorByKey,
                    openChapterKey: vm.openChapterKey,
                    onToggleChapter: { (chapterKey: Int) -> Void in
                        vm.toggleChapter(chapterKey)
                    },
                    searchQuery: query,
                    pulseBlockID: pulseBlockID,
                    forceScrollBlockID: forceScrollBlockID,
                    forceScrollTrigger: forceScrollTrigger,
                    forceScrollIntent: forceScrollIntent,
                    onTapBlock: { (blockID: String) -> Void in
                        tapBlock(blockID)
                    },
                    onTapWord: { (blockID: String, wordIndex: Int?) -> Void in
                        tapWord(blockID, wordIndex)
                    },
                    onContextMenu: {
                        (block: EPubBlockRecord, wordHit: ReaderFeedCollectionView.ReaderWordHit?)
                            -> UIContextMenuConfiguration? in
                        buildContextMenu(block: block, word: wordHit)
                    },
                    onAccessibilityActions: {
                        (block: EPubBlockRecord) -> [UIAccessibilityCustomAction] in
                        buildAccessibilityActions(block: block)
                    },
                    onChapterHeaderContextMenu: {
                        (chapterIndex: Int) -> UIContextMenuConfiguration? in
                        let state = vm.chapterOffState(chapterIndex)
                        let hasAudio = vm.chapterHasAudio[chapterIndex] ?? false

                        return UIContextMenuConfiguration(
                            identifier: nil, previewProvider: nil
                        ) { _ in
                            // Turn off/on everywhere (toggles whole chapter).
                            let everywhereOn = (state == .allOn)
                            let everywhere = UIAction(
                                title: everywhereOn ? "Turn off everywhere" : "Turn on everywhere",
                                image: UIImage(systemName: everywhereOn ? "eye.slash" : "eye")
                            ) { _ in
                                vm.setChapterOff(.all, on: everywhereOn, chapterIndex: chapterIndex)
                            }

                            // Granular: Listen (audio).
                            let listen = UIAction(
                                title: state.isAudioOff
                                    ? "Turn on listening" : "Turn off listening",
                                image: UIImage(systemName: "headphones"),
                                attributes: hasAudio ? [] : .disabled
                            ) { _ in
                                vm.setChapterOff(
                                    .audio, on: !state.isAudioOff, chapterIndex: chapterIndex)
                            }

                            // Granular: Narrate (shares the same manifest audio flag in v1).
                            // v1 limitation: narration and listening map to the same `isEnabled`
                            // flag; a distinct narration off-switch requires separately-addressable
                            // narration tracks (future work).
                            let narrate = UIAction(
                                title: state.isAudioOff
                                    ? "Turn on narration" : "Turn off narration",
                                image: UIImage(systemName: "waveform"),
                                attributes: hasAudio ? [] : .disabled
                            ) { _ in
                                vm.setChapterOff(
                                    .audio, on: !state.isAudioOff, chapterIndex: chapterIndex)
                            }

                            // Granular: Cards/text (epub off flag).
                            let cards = UIAction(
                                title: state.isEpubOff
                                    ? "Turn on reading & cards" : "Turn off reading & cards",
                                image: UIImage(systemName: "text.book.closed")
                            ) { _ in
                                vm.setChapterOff(
                                    .epub, on: !state.isEpubOff, chapterIndex: chapterIndex)
                            }

                            let granular = UIMenu(
                                title: "", options: .displayInline,
                                children: [listen, narrate, cards])
                            return UIMenu(title: "", children: [everywhere, granular])
                        }
                    },
                    offState: { chapterIndex in vm.chapterOffState(chapterIndex) },
                    onPlayMemo: { memo in
                        // Re-join the stored relative filePath with the book's voice-memos
                        // subfolder so the file is found correctly after relaunch.
                        let memoDir =
                            folderURL
                            .appendingPathComponent("voice-memos", isDirectory: true)
                        let fileURL = memoDir.appendingPathComponent(memo.filePath)
                        memoPlayer?.stop()
                        memoPlayer = try? AVAudioPlayer(contentsOf: fileURL)
                        memoPlayer?.play()
                    }
                )

                if vm.showsNoResults {
                    readerNoResultsView(vm)
                }
            }
        }
    }

    /// The reader's own floating header: the search/utilities row (when visible),
    /// the sticky chapter-hierarchy title, and any active hint banners.
    ///
    /// Hosted via `.safeAreaInset` so the collection reserves exactly this view's
    /// measured height — replacing the old hard-coded `topInset: 110`.
    @ViewBuilder
    private func readerHeaderOverlay(vm: ReaderFeedViewModel) -> some View {
        VStack(spacing: 0) {
            if isHeaderVisible {
                localUtilitiesRow
                    .transition(.move(edge: .top).combined(with: .opacity))
                filterBar(vm)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            topChapterHeaderView

            // ── Context menu / alignment hints ──
            if !hasSeenContextMenuHint {
                hintBanner(
                    icon: "hand.point.up.left",
                    message:
                        "Long-press any card to align it with the audio, change its color, bookmark it, or copy text.",
                    dismissible: true,
                    onDismiss: { withAnimation { hasSeenContextMenuHint = true } }
                )
            } else if showAlignmentBanner && !hasDismissedAlignmentBanner {
                hintBanner(
                    icon: "align.horizontal.center",
                    message:
                        "The alignment was estimated automatically. Long-press any paragraph and choose \"Align to Now\" to make it exact — this makes the book fully searchable.",
                    dismissible: true,
                    onDismiss: { withAnimation { hasDismissedAlignmentBanner = true } }
                )
            }
        }
        .background(.ultraThinMaterial)
        .shadow(color: Color.black.opacity(0.05), radius: 3, y: 2)
    }

    var body: some View {
        readerPresentationContent()
    }

    private var showCaptureErrorInRoot: Bool {
        readerCaptureError != nil && !isComposingReaderNote
    }

    private func readerPresentationContent() -> some View {
        readerAuxiliarySheetContent()
            .alert(
                showCaptureErrorInRoot ? "Couldn't save" : "Auto-Alignment Failed",
                isPresented: Binding(
                    get: {
                        showCaptureErrorInRoot
                            || (viewModel?.showAutoAlignmentFailedAlert ?? false)
                    },
                    set: { presented in
                        guard !presented else { return }
                        if showCaptureErrorInRoot {
                            readerCaptureError = nil
                        } else {
                            viewModel?.showAutoAlignmentFailedAlert = false
                        }
                    }
                )
            ) {
                if showCaptureErrorInRoot, pendingMemoSave != nil {
                    Button("Retry") {
                        Task { @MainActor in
                            await Task.yield()
                            retryMemoSave()
                        }
                    }
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text(
                    (showCaptureErrorInRoot
                        ? readerCaptureError : viewModel?.autoAlignmentErrorMessage)
                        ?? "An unknown error occurred.")
            }
            .background(Color.clear)
    }

    private func readerAuxiliarySheetContent() -> some View {
        readerPickerSheetContent()
            .sheet(
                isPresented: Binding(
                    get: { viewModel?.showAutoAlignmentProgress ?? false },
                    set: { viewModel?.showAutoAlignmentProgress = $0 }
                )
            ) {
                if let vm = viewModel {
                    AutoAlignmentProgressView(
                        sharedState: vm.autoAlignmentState,
                        onCancel: { vm.autoAlignmentTask?.cancel() }
                    )
                }
            }
    }

    private func readerPickerSheetContent() -> some View {
        @Bindable var model = model

        return readerPrimarySheetContent()
            .sheet(item: chapterPickerBinding) { ident in
                let blockID = ident.id
                ChapterPickerSheet(
                    chapters: model.alignmentPickerChapters,
                    onSelect: { selectedChapter in
                        alignBlock(
                            blockID,
                            to: selectedChapter.startSeconds,
                            source: .chapterBoundary
                        )
                        showChapterPickerForBlockID = nil
                    }
                )
            }
            .sheet(item: cardColorPickerBinding) { ident in
                cardColorPickerSheet(blockID: ident.id)
            }
            .sheet(item: chapterThemePickerBinding) { ident in
                chapterThemePickerSheet(blockID: ident.id)
            }
    }

    private func readerPrimarySheetContent() -> some View {
        @Bindable var model = model

        return readerLifecycleContent()
            .sheet(isPresented: $model.showReaderSettings) {
                ReaderSettingsSheet(settings: $readerSettings)
            }
            .sheet(isPresented: $showSessions) {
                readerSessionsSheet()
            }
            .sheet(isPresented: $isComposingReaderNote) {
                ReaderNoteComposerSheet(
                    text: $readerNoteText,
                    onCancel: cancelReaderNote,
                    onSave: saveReaderNote
                )
                .alert(
                    "Couldn't save note",
                    isPresented: Binding(
                        get: { readerCaptureError != nil },
                        set: { if !$0 { readerCaptureError = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) { readerCaptureError = nil }
                } message: {
                    Text(readerCaptureError ?? "")
                }
            }
            .sheet(isPresented: $model.showReaderTOC) {
                readerTOCSheet()
            }
    }

    private func readerLifecycleContent() -> some View {
        readerRootContent()
            .animation(.easeInOut(duration: 0.25), value: isHeaderVisible)
            .onAppear(perform: prepareReader)
            .onDisappear(perform: finishReaderOpen)
            .onChange(of: settingsManager.appFont) { _, newFont in
                updateReaderAppFont(newFont)
            }
            .onChange(of: readerSettings.fontSize) { _, newSize in
                settingsManager.readerFontSize = newSize
            }
            .onChange(of: readerSettings.lineSpacing) { _, newLineSpacing in
                settingsManager.readerLineSpacing = newLineSpacing
            }
            .onChange(of: readerSettings.cardTintHex) { _, newHex in
                settingsManager.readerCardTint = newHex
            }
            .onChange(of: model.epubSearchText) { _, newValue in
                viewModel?.searchQuery = newValue.isEmpty ? nil : newValue
            }
            .onChange(of: viewModel?.activeBlockID) { _, newValue in
                model.readerCaptureAnchorBlockID = newValue
            }
            .onChange(of: returnRequest, initial: true) { _, _ in
                handleReturnRequest()
            }
            .onChange(of: model.currentPlaybackTime) { _, newPos in
                updateActiveReaderBlock(time: newPos)
            }
            .onChange(of: model.currentIndex) { _, _ in
                updateActiveReaderBlockForCurrentTrack()
            }
            .onReceive(NotificationCenter.default.publisher(for: .timelineItemsIngested)) {
                handleTimelineItemsIngested($0)
            }
            .onChange(of: model.documentIngestionTrigger) { _, _ in
                scheduleReaderReload()
            }
            .task(id: readerReloadToken) {
                await reloadReaderAfterTimelineIngestion()
            }
            .onDisappear(perform: tearDownReader)
    }

    @ViewBuilder
    private func readerRootContent() -> some View {
        if let vm = viewModel {
            readerLoadedContent(vm: vm)
        } else {
            readerLoadingContent()
        }
    }

    @ViewBuilder
    private func readerLoadedContent(vm: ReaderFeedViewModel) -> some View {
        // The collection reserves only its local, self-measuring chapter header
        // and the root-owned floating bottom dock.
        VStack(spacing: 0) {
            if let recap = vm.recap {
                recapCard(recap)
                    .padding(.bottom, 8)
            }
            feedCollectionView
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            readerHeaderOverlay(vm: vm)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(
                height: CGFloat(
                    ReaderChromeClearance.bottomInset(
                        dockHeight: Double(model.bottomInset),
                        overlayHeight: Double(rootOverlayClearance)
                    )
                )
            )
        }
        // One continuous page surface from the header to the screen edge, so
        // the return pill and the dock float on the same wash as the text.
        .background {
            Color(
                uiColor: UIColor(hex: readerSettings.cardTintHex)?.withAlphaComponent(0.08)
                    ?? .clear
            )
            .ignoresSafeArea()
        }
    }

    private func readerLoadingContent() -> some View {
        VStack {
            Spacer()
            ProgressView("Loading EPUB...")
            Spacer()
        }
    }

    @ViewBuilder
    private func readerNoResultsView(_ vm: ReaderFeedViewModel) -> some View {
        let hasSearch = !model.epubSearchText.isEmpty
        let hasFilter =
            vm.filter.contentType != .everything || vm.filter.scope != .wholeBook
            || vm.sessionScope != .wholeBook

        ContentUnavailableView {
            Label("No Results", systemImage: "magnifyingglass")
        } description: {
            Text("Try a different search or loosen the Reader filters.")
        } actions: {
            HStack {
                if hasSearch {
                    Button("Clear Search") {
                        model.epubSearchText = ""
                        vm.searchQuery = nil
                    }
                }
                if hasFilter {
                    Button("Show Everything") {
                        vm.filter = FeedFilter()
                        vm.sessionScope = .wholeBook
                    }
                }
            }
        }
        .padding()
    }

    private func readerSessionsSheet() -> some View {
        // Presented from the reader's book chrome, so it continues the cover's
        // tonal room like the other book sheets.
        CoverThemedSheet(theme: model.coverTheme) {
            Group {
                if let db = model.databaseService {
                    SessionsListView(
                        audiobookID: audiobookID,
                        dbService: db,
                        onStartListening: {
                            showSessions = false
                            if !model.isPlaying { model.play() }
                        }
                    )
                } else {
                    // Database init failed and the user chose "Continue Offline".
                    ContentUnavailableView(
                        "Sessions Unavailable",
                        systemImage: "exclamationmark.triangle",
                        description: Text("Sessions need the database, which couldn't be opened."))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showSessions = false }
                }
            }
        }
        // Half height fits the empty state and a few sessions; a longer
        // history pulls up to full height.
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private func readerTOCSheet() -> some View {
        @Bindable var model = model

        if let vm = viewModel {
            EPUBTOCSheet(
                sections: vm.sections,
                tocEntries: vm.tocEntries,
                activeBlockID: vm.activeBlockID,
                onSelect: { blockID in
                    seekToBlockAndScroll(blockID)
                    forceScrollBlockID = blockID
                    forceScrollIntent = .tableOfContents
                    forceScrollTrigger &+= 1
                    model.showReaderTOC = false
                }
            )
        }
    }

    private func cardColorPickerSheet(blockID: String) -> some View {
        CardColorPickerSheet(blockID: blockID) { blockID, colorHex in
            if let db = model.databaseService {
                let blockDAO = EPubBlockDAO(db: db.writer)
                do {
                    try blockDAO.setCardColor(colorHex, blockID: blockID)
                    viewModel?.reload()
                } catch {
                    // Best-effort
                }
            }
            showCardColorPickerForBlockID = nil
        }
    }

    private func chapterThemePickerSheet(blockID: String) -> some View {
        CardColorPickerSheet(blockID: blockID) { blockID, colorHex in
            if let db = model.databaseService {
                let blockDAO = EPubBlockDAO(db: db.writer)
                do {
                    let allBlocks = allReaderBlocks()

                    if let block = allBlocks.first(where: { $0.id == blockID }),
                        let chapterIndex = block.chapterIndex
                    {
                        try blockDAO.setChapterThemeColor(
                            colorHex, chapterIndex: chapterIndex, audiobookID: block.audiobookID
                        )
                        viewModel?.reload()
                        // Update the header theme before the collection scrolls again.
                        topChapterThemeColor = colorHex
                    }
                } catch {
                    // Best-effort
                }
            }
            showChapterThemePickerForBlockID = nil
        }
    }

    private func finishReaderOpen() {
        readerOpen?.end()
        readerOpen = nil
        model.finishReaderTabSwitch()
    }

    private func prepareReader() {
        readerOpen?.end()
        readerOpen = Signposts.begin(Signposts.reader, "Reader.open")
        let overrides = BookPreferencesService.loadOverrides(for: audiobookID)
        readerSettings = ReaderSettings.resolved(
            fontSizeOverride: nil,
            lineSpacingOverride: nil,
            cardTintOverride: nil,
            appFontOverride: overrides.font,
            globalFontSize: settingsManager.readerFontSize,
            globalLineSpacing: settingsManager.readerLineSpacing,
            globalCardTint: settingsManager.readerCardTint,
            globalAppFont: settingsManager.appFont
        )
        if viewModel == nil {
            loadViewModel()
            readerIngestionReloadTracker.markInitialLoadCompleted(
                generation: model.documentIngestionTrigger
            )
        } else {
            scheduleReaderReload()
        }
    }

    private func updateReaderAppFont(_ newFont: String) {
        let overrides = BookPreferencesService.loadOverrides(for: audiobookID)
        readerSettings.appFont = BookPreferencesService.resolveAppFont(
            override: overrides.font,
            globalFont: newFont
        )
    }

    private func handleReturnRequest() {
        guard followState == .exploring, returnRequest != 0 else { return }
        if viewModel == nil {
            prepareReader()
        }
        guard viewModel != nil, claimReturnRequest(returnRequest) else { return }
        guard let activeID = viewModel?.activeBlockID else {
            onReturnTargetResolved(false)
            return
        }
        viewModel?.expandChapter(containingBlockID: activeID)
        forceScrollBlockID = activeID
        forceScrollIntent = .returnToCurrent
        forceScrollTrigger &+= 1
    }

    private func updateActiveReaderBlock(time: TimeInterval) {
        viewModel?.updateActiveBlock(
            time: time,
            currentTrackSegmentKey: currentTrackSegmentKey,
            currentTrackChapterIndices: currentTrackChapterIndices,
            isPlaying: model.isPlaying,
            allowsPlaybackFollowing: followState.allowsPlaybackMovement
        )
    }

    private func updateActiveReaderBlockForCurrentTrack() {
        // Re-scope + re-resolve at a track boundary: the per-track playback time
        // can be identical across tracks, so without re-scoping the highlight
        // would stay stuck in the previous track's chapter.
        updateActiveReaderBlock(time: model.currentPlaybackTime)
    }

    private func handleTimelineItemsIngested(_ notification: Notification) {
        guard let ingestedID = notification.userInfo?["audiobookID"] as? String,
            ingestedID == audiobookID
        else { return }
        scheduleReaderReload(receivedNotification: true)
    }

    private func scheduleReaderReload(receivedNotification: Bool = false) {
        guard
            readerIngestionReloadTracker.requestReload(
                generation: model.documentIngestionTrigger,
                receivedNotification: receivedNotification
            )
        else { return }
        readerReloadToken &+= 1
    }

    private func reloadReaderAfterTimelineIngestion() async {
        do {
            try await Task.sleep(for: .milliseconds(250))
        } catch {
            return
        }
        guard Task.isCancelled == false else { return }
        guard let ticket = readerIngestionReloadTracker.nextPendingReload() else { return }
        // Off-main: ingestion posts once per rendered chapter and each reload
        // re-reads the whole book; the rebuild must not stall the main actor.
        viewModel?.reloadOffMainAndResolveActiveBlock(
            time: model.currentPlaybackTime,
            currentTrackSegmentKey: currentTrackSegmentKey,
            currentTrackChapterIndices: currentTrackChapterIndices,
            isPlaying: model.isPlaying,
            allowsPlaybackFollowing: followState.allowsPlaybackMovement
        )
        readerIngestionReloadTracker.complete(ticket)
    }

    private func tearDownReader() {
        pulseResetTask?.cancel()
        pulseResetTask = nil
        pulseBlockID = nil
        viewModel?.autoAlignmentTask?.cancel()
        clearReaderCaptureActions()
    }

    private func allReaderBlocks() -> [EPubBlockRecord] {
        viewModel?.sections.flatMap(\.items).compactMap { item -> EPubBlockRecord? in
            if case .block(let block) = item { return block }
            return nil
        } ?? []
    }

    // MARK: - Phase-3 filter bar + recap card

    /// Phase-3 content-type chips + scope selector. Sits directly above the feed.
    @ViewBuilder
    private func filterBar(_ vm: ReaderFeedViewModel) -> some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(FeedContentType.allCases, id: \.self) { type in
                        let disabled = (type == .bookmarks || type == .cards)  // fork 3: Phase 2 dep
                        Button {
                            vm.filter.contentType = type
                        } label: {
                            Text(Self.chipLabel(type))
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(
                                        vm.filter.contentType == type
                                            ? Color.accentColor.opacity(0.2)
                                            : Color.secondary.opacity(0.12))
                                )
                                .overlay(
                                    Capsule().stroke(
                                        vm.filter.contentType == type
                                            ? Color.accentColor : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                        .opacity(disabled ? 0.4 : 1)
                        .accessibilityLabel(Self.chipLabel(type))
                        .accessibilityAddTraits(vm.filter.contentType == type ? [.isSelected] : [])
                    }
                }
                .padding(.horizontal)
            }
            // Fade the trailing edge so a chip that runs past the screen reads
            // as "scroll for more" rather than as clipped text.
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.9),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )

            Picker(
                "Scope",
                selection: Binding(
                    get: { vm.filter.scope == .wholeBook ? 0 : 1 },
                    set: { vm.filter.scope = ($0 == 0) ? .wholeBook : .lastSession }
                )
            ) {
                Text("Whole book").tag(0)
                Text("Last session").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
        }
        .padding(.vertical, 6)
    }

    private static func chipLabel(_ type: FeedContentType) -> String {
        switch type {
        case .everything: return "Everything"
        case .audio: return "Audio"
        case .text: return "Text"
        case .pics: return "Pics"
        case .picsAndAudio: return "Pics + Audio"
        case .bookmarks: return "Bookmarks"
        case .cards: return "Cards"
        }
    }

    /// Phase-3 recap card shown atop a scoped feed (only when `.lastSession` resolves).
    @ViewBuilder
    private func recapCard(_ recap: SessionRecap) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Last session")
                .font(.headline)
            HStack(spacing: 16) {
                recapLabel("clock", Self.minutesText(recap.listenedSeconds))
                if !recap.coveredChapterIndices.isEmpty {
                    recapLabel("book", Self.chaptersText(recap.coveredChapterIndices))
                }
                if recap.bookmarkCount > 0 {
                    recapLabel("bookmark", "\(recap.bookmarkCount)")
                }
                if recap.cardCount > 0 {
                    recapLabel("rectangle.on.rectangle", "\(recap.cardCount)")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Text(recap.startedAt, style: .date)
                .font(.caption)
                .foregroundStyle(.tertiary)
            // GPS ("where") deferred to Phase 5 — session_location has no writer yet.
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.1)))
        .padding(.horizontal)
    }

    @ViewBuilder
    private func recapLabel(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).labelStyle(.titleAndIcon)
    }

    private static func minutesText(_ seconds: TimeInterval) -> String {
        let mins = Int((seconds / 60).rounded())
        return "\(mins) min"
    }

    private static func chaptersText(_ indices: [Int]) -> String {
        guard let first = indices.first, let last = indices.last else { return "" }
        // chapter index is 0-based; show 1-based to the reader.
        return first == last ? "Ch \(first + 1)" : "Ch \(first + 1)–\(last + 1)"
    }

    // MARK: - Helpers

    /// The set of EPUB chapter indices belonging to the currently-playing track,
    /// used to scope read-along resolution (Layer 1 of the multi-file fix).
    ///
    /// The scope must follow the **playing chapter**, not the queue position. For
    /// narration those diverge: a dropped image-only chapter leaves a gap in the
    /// plan, and C3 resume front-truncates the plan so `currentIndex == 0` while
    /// the playing chapter is `resumeIndex`. The absolute chapter is encoded in the
    /// narration track filename (`<safeID>-ch<N>-<voice>.m4a`), so we recover it via
    /// `NarrationFileNaming.chapterIndex(fromFileName:)`. For MP3-folder books there
    /// is no such filename and track position equals `chapter_index` 1:1, so the
    /// parse returns `nil` and the shared helper falls back to `{currentIndex}`.
    ///
    /// Single-track and multi-M4B fallbacks (→ `nil`, no scoping) live in the shared
    /// `ReaderActiveBlockResolver.trackChapterScope` so iOS and macOS share one path.
    private var currentTrackChapterIndices: Set<Int>? {
        let tracks = model.tracks
        let currentIndex = model.currentIndex
        var playingChapterIndex: Int?
        if tracks.indices.contains(currentIndex) {
            playingChapterIndex = NarrationFileNaming.chapterIndex(
                fromFileName: tracks[currentIndex].url.lastPathComponent)
        }
        return ReaderActiveBlockResolver.trackChapterScope(
            trackCount: tracks.count,
            isMultiM4B: model.isMultiM4B,
            currentIndex: currentIndex,
            playingChapterIndex: playingChapterIndex)
    }

    /// Segment-scoped read-along key for segment narration tracks. Whole-chapter
    /// narration, imported audio, and MP3/M4B files return nil and keep the
    /// chapter/whole-book resolver paths.
    private var currentTrackSegmentKey: String? {
        let tracks = model.tracks
        let currentIndex = model.currentIndex
        guard tracks.indices.contains(currentIndex),
            let location = NarrationFileNaming.segmentLocation(
                fromFileName: tracks[currentIndex].url.lastPathComponent)
        else { return nil }
        return ReaderActiveBlockResolver.segmentKey(
            forChapter: location.chapterIndex,
            segment: location.segmentIndex)
    }

    private struct IdentifiableBlockID: Identifiable {
        let id: String
    }

    private var chapterPickerBinding: Binding<IdentifiableBlockID?> {
        Binding<IdentifiableBlockID?>(
            get: { showChapterPickerForBlockID.map(IdentifiableBlockID.init) },
            set: { showChapterPickerForBlockID = $0?.id }
        )
    }

    private var cardColorPickerBinding: Binding<IdentifiableBlockID?> {
        Binding<IdentifiableBlockID?>(
            get: { showCardColorPickerForBlockID.map(IdentifiableBlockID.init) },
            set: { showCardColorPickerForBlockID = $0?.id }
        )
    }

    private var chapterThemePickerBinding: Binding<IdentifiableBlockID?> {
        Binding<IdentifiableBlockID?>(
            get: { showChapterThemePickerForBlockID.map(IdentifiableBlockID.init) },
            set: { showChapterThemePickerForBlockID = $0?.id }
        )
    }

    private func loadViewModel() {
        guard let db = model.databaseService else { return }
        // Only folder playlists expose a shared manifest for audio on/off state.
        // A direct M4B keeps that nil so reader controls cannot mutate siblings.
        let vm = ReaderFeedViewModel(
            audiobookID: audiobookID,
            db: db.writer,
            playlistFolderURL: model.persistenceFolderURL)
        // Off-main: the first build of a large book decodes every block and
        // word-timing row — on the main actor it froze the play controls.
        vm.reloadOffMainAndResolveActiveBlock(
            time: model.currentPlaybackTime,
            currentTrackSegmentKey: currentTrackSegmentKey,
            currentTrackChapterIndices: currentTrackChapterIndices,
            isPlaying: model.isPlaying,
            allowsPlaybackFollowing: followState.allowsPlaybackMovement,
            restoringOpenChapterKey: followState == .exploring
                ? viewportAnchor?.openChapterKey : nil
        )
        self.viewModel = vm

        // Point the recorder at the book's own voice-memos subfolder so relative
        // filePath rows survive relaunches when re-joined with `folderURL`.
        memoRecorder = VoiceMemoRecorder(
            destinationDirectory:
                folderURL
                .appendingPathComponent("voice-memos", isDirectory: true))

        // Check if alignment is entirely auto-estimated (no user-created anchors yet).
        // Only show the alignment banner after the one-time context-menu hint has been dismissed.
        showAlignmentBanner = !vm.hasUserAlignmentAnchors(audiobookID: audiobookID)
        configureReaderCaptureActions()
    }

    /// Tapping a paragraph card seeks to it AND starts playing (the user wants to
    /// hear from there). Uses the canonical user-seek (`model.seek(toSeconds:)`,
    /// which refreshes progress/artwork/now-playing) — not the bare engine seek —
    /// and gives feedback instead of a silent no-op when the block has no audio yet.
    private func tapBlock(_ blockID: String) {
        let interval = Signposts.begin(Signposts.reader, "Reader.tapSeek")
        defer { interval.end() }
        guard let vm = viewModel else { return }
        let time = vm.audioStartTime(for: blockID, audiobookID: audiobookID)
        switch CardTapDecision.make(time: time) {
        case .seekAndPlay(let seconds):
            model.seek(toSeconds: seconds)
            if !model.isPlaying { model.play() }
        case .noTime:
            Haptic.play(.light)  // un-narrated / un-aligned block — acknowledge the tap
        }
        viewModel?.activeBlockID = blockID  // highlight + scroll the tapped card either way
        model.readerCaptureAnchorBlockID = blockID
    }

    /// Word-refined version of `tapBlock`: seeks to the tapped word when timing is
    /// available, otherwise falls back to the block's audio start time. Always fires
    /// exactly once per tap — the collection view's `didSelectItemAt` is the single
    /// call site and it calls either `tapWord` (when `onTapWord` is set) or
    /// `tapBlock`, never both.
    private func tapWord(_ blockID: String, _ wordIndex: Int?) {
        let interval = Signposts.begin(Signposts.reader, "Reader.tapSeek")
        defer { interval.end() }
        guard let vm = viewModel else { return }
        let wordTime = wordIndex.flatMap { vm.wordTiming(blockID: blockID, wordIndex: $0)?.start }
        let time = wordTime ?? vm.audioStartTime(for: blockID, audiobookID: audiobookID)
        switch CardTapDecision.make(time: time) {
        case .seekAndPlay(let seconds):
            model.seek(toSeconds: seconds)
            if !model.isPlaying { model.play() }
        case .noTime:
            Haptic.play(.light)  // un-narrated / un-aligned block — acknowledge the tap
        }
        viewModel?.activeBlockID = blockID  // highlight + scroll the tapped card either way
        model.readerCaptureAnchorBlockID = blockID
    }

    /// Seek-only (no auto-play) — used by TOC navigation, which should jump without
    /// starting playback. Upgraded from the bare engine seek to the canonical
    /// user-seek so progress/artwork refresh and a playing session resumes there.
    private func seekToBlock(_ blockID: String) {
        guard let vm = viewModel else { return }
        if let time = vm.audioStartTime(for: blockID, audiobookID: audiobookID), time >= 0 {
            model.seek(toSeconds: time)
        }
    }

    private func seekToBlockAndScroll(_ blockID: String) {
        // Attempt to seek audio if the block has a timestamp
        seekToBlock(blockID)

        // Immediately set the active block ID so the UI scrolls to it
        // even if the block doesn't have an audio timestamp yet.
        viewModel?.activeBlockID = blockID
        model.readerCaptureAnchorBlockID = blockID
    }

    private func configureReaderCaptureActions() {
        model.readerCaptureAnchorBlockID = viewModel?.activeBlockID
        model.readerAddNoteAction = { beginReaderNote() }
        model.readerToggleVoiceMemoAction = { toggleReaderVoiceMemo() }
    }

    private func clearReaderCaptureActions() {
        cancelReaderMemoIfNeeded()
        model.readerCaptureAnchorBlockID = nil
        model.readerAddNoteAction = nil
        model.readerToggleVoiceMemoAction = nil
    }

    private func currentReaderCaptureBlockID() -> String? {
        viewModel?.activeBlockID ?? model.readerCaptureAnchorBlockID
    }

    private func beginReaderNote() {
        guard let blockID = currentReaderCaptureBlockID() else { return }
        composingNoteBlockID = blockID
        readerNoteText = ""
        isComposingReaderNote = true
    }

    private func cancelReaderNote() {
        readerNoteText = ""
        composingNoteBlockID = nil
        isComposingReaderNote = false
    }

    private func saveReaderNote() {
        let text = readerNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let blockID = composingNoteBlockID, !text.isEmpty else {
            cancelReaderNote()
            return
        }
        guard viewModel?.addNote(text: text, atBlockID: blockID) == true else {
            readerCaptureError =
                "Your note could not be saved. The draft is still available. Try saving it again."
            return
        }
        readerCaptureError = nil
        cancelReaderNote()
    }

    private func toggleReaderVoiceMemo() {
        if model.isReaderVoiceMemoRecording {
            stopReaderMemo()
        } else {
            startReaderMemo()
        }
    }

    private func startReaderMemo() {
        guard let blockID = currentReaderCaptureBlockID() else { return }
        do {
            try memoRecorder.start()
            recordingMemoBlockID = blockID
            model.readerCaptureAnchorBlockID = blockID
            model.isReaderVoiceMemoRecording = true
        } catch {
            recordingMemoBlockID = nil
            model.isReaderVoiceMemoRecording = false
            logger.error(
                "Failed to start reader memo: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopReaderMemo() {
        defer {
            recordingMemoBlockID = nil
            model.isReaderVoiceMemoRecording = false
        }
        guard let result = memoRecorder.stop(),
            let blockID = recordingMemoBlockID ?? currentReaderCaptureBlockID()
        else { return }
        pendingMemoSave = (result.url, result.duration, blockID, audiobookID)
        retryMemoSave()
    }

    private func retryMemoSave() {
        guard let memo = pendingMemoSave, memo.bookID == audiobookID else { return }
        if viewModel?.addVoiceMemo(
            fileURL: memo.url, duration: memo.duration, atBlockID: memo.blockID) == true
        {
            pendingMemoSave = nil
        } else {
            readerCaptureError = "Your recording is kept on this device. Try saving it again."
        }
    }

    private func cancelReaderMemoIfNeeded() {
        if memoRecorder.isRecording {
            memoRecorder.cancel()
        }
        recordingMemoBlockID = nil
        model.isReaderVoiceMemoRecording = false
    }

    /// Renders a compact instructional banner.
    @ViewBuilder
    private func hintBanner(
        icon: String, message: String, dismissible: Bool, onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.caption)
                    // ~75% of the label colour: .secondary measured ~45% white on
                    // the dark page, too faint for a hint the user must read once.
                    .foregroundStyle(.primary.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                if dismissible {
                    // A plain-language way out next to the words, for readers
                    // who don't read a bare ✕ as "I understand".
                    Button("Got it", action: onDismiss)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                        .tint(.accentColor)
                }
            }
            Spacer(minLength: 0)
            if dismissible {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss hint")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// Resolves a block's image from its recorded path, falling back to the
    /// EPUBAssets store (same fallback saveImageToCameraRoll used).
    func resolvedImage(for block: EPubBlockRecord) -> UIImage? {
        guard let imagePath = block.imagePath else { return nil }
        var url = URL(fileURLWithPath: imagePath)
        if !FileManager.default.fileExists(atPath: url.path) {
            let filename = url.lastPathComponent
            let dirName = url.deletingLastPathComponent().lastPathComponent
            let appSupport = FileLocations.applicationSupportDirectory
            url = appSupport.appendingPathComponent("EPUBAssets").appendingPathComponent(dirName)
                .appendingPathComponent(filename)
        }
        return UIImage(contentsOfFile: url.path)
    }

    func saveImageToCameraRoll(block: EPubBlockRecord) {
        guard let image = resolvedImage(for: block) else { return }
        Task { _ = await PhotoLibrarySaver().save(image) }
    }

    @ViewBuilder
    private var localUtilitiesRow: some View {
        @Bindable var model = model
        let readerHeaderButtonSize: CGFloat = 44
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Find in book...", text: $model.epubSearchText)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                if !model.epubSearchText.isEmpty {
                    Button {
                        model.epubSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(Text("Clear search"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))
            .clipShape(.rect(cornerRadius: 10))

            Button {
                model.showReaderTOC = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 16))
            }
            .frame(width: readerHeaderButtonSize, height: readerHeaderButtonSize)
            .background(Color(.secondarySystemBackground), in: Circle())
            .accessibilityLabel(Text("Table of Contents"))

            Button {
                model.showReaderSettings = true
            } label: {
                Image(systemName: "textformat.size")
                    .font(.system(size: 16))
            }
            .frame(width: readerHeaderButtonSize, height: readerHeaderButtonSize)
            .background(Color(.secondarySystemBackground), in: Circle())
            .accessibilityLabel(Text("Reader settings"))

            Button {
                showSessions = true
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 16))
            }
            .frame(width: readerHeaderButtonSize, height: readerHeaderButtonSize)
            .background(Color(.secondarySystemBackground), in: Circle())
            .accessibilityLabel(Text("Listening sessions"))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

private struct ReaderNoteComposerSheet: View {
    @Binding var text: String
    let onCancel: () -> Void
    let onSave: () -> Void

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .padding()
                .navigationTitle("New Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: onSave)
                            .disabled(!canSave)
                    }
                }
        }
    }
}

/// Sheet showing the EPUB's Table of Contents (sections/headings) for navigation.
struct EPUBTOCSheet: View {
    let sections: [ReaderCardSection]
    /// Publisher-declared TOC entries (NCX/nav). When present they define the
    /// tree; heading inference is only a fallback for books without one.
    var tocEntries: [EPubTOCEntryRecord] = []
    let activeBlockID: String?
    let onSelect: (String) -> Void
    @Environment(PlayerModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var expandedChapters: Set<String> = []
    @State private var detent: PresentationDetent = .medium
    /// One row's height, scaled with Dynamic Type.
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 56

    var body: some View {
        // Presented from the reader's book chrome, so it continues the cover's
        // tonal room like the other book sheets.
        CoverThemedSheet(theme: model.coverTheme) {
            // Same inset tonal cards as the Chapters sheet, so both pickers
            // read as one object.
            List {
                ForEach(chapters) { chapter in
                    TOCNodeView(
                        node: chapter,
                        depth: 0,
                        activeBlockID: activeBlockID,
                        onSelect: { blockID in
                            onSelect(blockID)
                            dismiss()
                        },
                        expandedNodes: $expandedChapters
                    )
                }
            }
            .listStyle(.insetGrouped)
            // Fitted to the rows on show, so a short contents list has no
            // empty floor. Opening or closing a group refits the sheet unless
            // the reader has pulled it up to full height.
            .presentationDetents([fittedDetent, .large], selection: $detent)
            .onChange(of: fittedDetent, initial: true) { _, fitted in
                if detent != .large { detent = fitted }
            }
            .navigationTitle("Table of Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if let activeID = activeBlockID {
                    // Pure recursive search that returns the node IDs to expand,
                    // so the MainActor-isolated `expandedChapters` is mutated only
                    // here in the `.onAppear` closure (not from a nonisolated
                    // nested function) under Swift 6 strict concurrency.
                    func pathToActive(in nodes: [TOCNode], path: [String]) -> [String]? {
                        for node in nodes {
                            let newPath = path + [node.id]
                            if node.blockID == activeID {
                                return newPath
                            }
                            if let found = pathToActive(in: node.children, path: newPath) {
                                return found
                            }
                        }
                        return nil
                    }
                    if let matched = pathToActive(in: chapters, path: []) {
                        expandedChapters.formUnion(matched)
                    }
                }
            }
        }
    }
}

// Sizing and tree helpers sit apart so the struct opens on `body`.
extension EPUBTOCSheet {
    private var fittedDetent: PresentationDetent {
        CoverSheetFit.listDetent(rows: visibleRowCount(chapters), rowHeight: rowHeight)
    }

    /// Rows on show: every top-level node plus the children of open groups,
    /// matching `TOCNodeView`'s expansion rule.
    private func visibleRowCount(_ nodes: [TOCNode]) -> Int {
        nodes.reduce(0) { count, node in
            let isOpen = !node.children.isEmpty && expandedChapters.contains(node.id)
            return count + 1 + (isOpen ? visibleRowCount(node.children) : 0)
        }
    }

    private var chapters: [TOCNode] {
        var allBlocks: [EPubBlockRecord] = []
        for section in sections {
            for item in section.items {
                if case .block(let b) = item {
                    allBlocks.append(b)
                }
            }
        }
        return TOCTreeBuilder.build(from: allBlocks, tocEntries: tocEntries)
    }
}

struct TOCNodeView: View {
    let node: TOCNode
    var depth: Int = 0
    let activeBlockID: String?
    let onSelect: (String) -> Void
    @Binding var expandedNodes: Set<String>

    /// Each node is its own list row; an open group's children follow as
    /// further rows, indented one step per level.
    var body: some View {
        nodeRow
            .listRowBackground(CoverSheetRowBackground())
        if isExpanded {
            ForEach(node.children) { child in
                TOCNodeView(
                    node: child,
                    depth: depth + 1,
                    activeBlockID: activeBlockID,
                    onSelect: onSelect,
                    expandedNodes: $expandedNodes
                )
            }
        }
    }

    /// One chevron meaning: a leading chevron only on groups, turning down
    /// when open (the reader's section headers use the same rule). The
    /// trailing column holds only the current-row check, so a check never
    /// sits beside a chevron. Only one row is "current": a group whose own
    /// start is the active block defers the mark to the child that shares it.
    private var isCurrent: Bool {
        guard node.blockID == activeBlockID else { return false }
        return !Self.containsActive(node.children, activeBlockID: activeBlockID)
    }

    private var isExpanded: Bool {
        !node.children.isEmpty && expandedNodes.contains(node.id)
    }

    private static func containsActive(_ nodes: [TOCNode], activeBlockID: String?) -> Bool {
        nodes.contains {
            $0.blockID == activeBlockID || containsActive($0.children, activeBlockID: activeBlockID)
        }
    }

    private func toggle() {
        withAnimation(.snappy) {
            if expandedNodes.contains(node.id) {
                expandedNodes.remove(node.id)
            } else {
                expandedNodes.insert(node.id)
            }
        }
    }

    private var nodeRow: some View {
        HStack(spacing: 6) {
            if node.children.isEmpty {
                Color.clear.frame(width: 28, height: 28)
                    .accessibilityHidden(true)
            } else {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(
                    Text(isExpanded ? "Collapse \(node.title)" : "Expand \(node.title)"))
            }
            TOCRow(title: node.title, isActive: isCurrent, isNested: depth > 0) {
                onSelect(node.blockID)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
    }
}

struct TOCRow: View {
    let title: String
    let isActive: Bool
    var isNested: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(isNested ? .subheadline : .body)
                    .foregroundStyle(
                        isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary)
                    )
                    .lineLimit(2)
                Spacer()
                if isActive {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .font(.caption.bold())
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
