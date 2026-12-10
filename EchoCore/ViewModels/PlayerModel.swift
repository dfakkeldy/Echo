// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import GRDB
import MediaPlayer
import Observation
import SwiftUI
import UIKit
import WatchConnectivity
import os.log

// MARK: - Model

/// The central observable model managing audiobook playback, bookmarks,
/// chapter navigation, sleep timer, Watch connectivity, and Now Playing
/// metadata. Serves as the single source of truth for the player UI.
@Observable @MainActor
final class PlayerModel {
    static let nowPlayingBottomInset: CGFloat = 230
    static let compactPlaybackBottomInset: CGFloat = 150
    static let utilityOnlyBottomInset: CGFloat = 90

    // MARK: - Services

    let playbackController = PlaybackController()
    let watchSyncManager: WatchSyncManager
    #if os(iOS)
        @ObservationIgnored var watchStateSequenceGenerator = WatchStateSequenceGenerator()
        @ObservationIgnored var lastWatchArtworkVersion: Int?
        @ObservationIgnored var watchArtworkSequence: Double = 0
    #endif
    /// Mirrors the playback snapshot into the shared App Group so the iOS
    /// home-screen widget + Control Center toggle reflect real play/pause state.
    /// The watch syncs over WatchConnectivity; the widgets had no such writer.
    @ObservationIgnored let widgetStatePublisher = WidgetStatePublisher()
    @ObservationIgnored private lazy var watchCommandRouter = WatchCommandRouter(
        facade: WatchConnectivityCoordinator(playerModel: self)
    )
    @ObservationIgnored let eventLogger = PlaybackEventLogger()

    /// Voice memo recorder used for CarPlay voice-memo capture. Owned by
    /// PlayerModel so recordings can start even when no bookmark-editing view
    /// is presented (e.g. fired from a CarPlay notification).
    /// Guarded by `canImport(UIKit)` because `VoiceMemoRecorder` is iOS-only.
    #if canImport(UIKit)
        @ObservationIgnored private(set) var carPlayVoiceMemoRecorder: VoiceMemoRecorder?
    #endif

    /// Observer tokens for CarPlay notifications. Retained so they can be
    /// removed in deinit, preventing stale callbacks after PlayerModel is torn down.
    @ObservationIgnored private var carPlayNotificationObservers: [NSObjectProtocol] = []

    /// Analytics-grade listening-segment capture (playback_event table).
    /// Parallel to eventLogger's real_time_event channel, which feeds the
    /// timeline UI; this one feeds Stats. Nil when the database is unavailable.
    @ObservationIgnored private(set) var sessionRecorder: PlaybackSessionRecorder?

    /// Opt-in context-dependent memory: coarse location capture for sessions, bookmarks, and chapter starts.
    @ObservationIgnored let locationCapture = LocationCaptureService()

    var audioEngine: AudioEngine { playbackController.audioEngine }
    @ObservationIgnored weak var settingsManager: SettingsManager?
    @ObservationIgnored var freeTierGate: FreeTierGate?
    let bookSettingsOverrideStore = BookSettingsOverrideStore()

    /// Convenience accessor for the shared playback state owned by PlaybackController.
    var state: PlaybackState { playbackController.state }

    // MARK: - Services (continued)

    @ObservationIgnored let playlistManager: PlaylistManager
    let transcriptService: TranscriptService
    let timelinePersistence = PlayerTimelinePersistenceService()

    // MARK: - Audiobookshelf cache

    /// Cached warm `AudiobookshelfService` instance. Must be in the class body (not an
    /// extension) because extensions cannot hold stored properties.
    @ObservationIgnored var absService: AudiobookshelfService?
    /// Server ID of the currently cached `absService`, used to detect stale caches.
    @ObservationIgnored var absServiceServerID: String?
    /// Cached per-server services so multi-server pending progress retries reuse warm tokens
    /// without invalidating the active server's session.
    @ObservationIgnored var absServiceCacheByServerID: [String: AudiobookshelfService] = [:]
    /// Remote item ID of the currently loaded ABS book. nil = not ABS-sourced.
    /// Cached so the hot save path is a cheap nil-check, not a DB hit every tick.
    @ObservationIgnored var absSyncBookServerID: String?
    @ObservationIgnored var absSyncBookAccount: String?
    @ObservationIgnored var absSyncRemoteItemID: String? = nil
    /// Epoch-seconds timestamp of the last enqueued ABS progress push.
    @ObservationIgnored var absLastPushAt: TimeInterval? = nil
    /// Durable store + per-item serial coordinator for ABS progress pushes (C-3b).
    @ObservationIgnored var absPendingProgressStore: ABSPendingProgressStore = .shared
    @ObservationIgnored var absProgressPushCoordinator: ABSProgressPushCoordinator?
    @ObservationIgnored var absBackgroundTaskStarter:
        ((String, @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier)?
    @ObservationIgnored var absBackgroundTaskEnder: ((UIBackgroundTaskIdentifier) -> Void)?
    /// User-visible warning when local ABS disconnect succeeds but server-side revoke fails.
    var absRemoteSignOutWarning: String?

    // MARK: - UI state (local to PlayerModel)

    @ObservationIgnored private var readerTabSwitch: Signposts.Interval?

    /// The currently selected tab (Listen, Read, or Timeline).
    var selectedTab: TabSelection = .nowPlaying {
        didSet {
            guard oldValue != selectedTab else { return }
            finishReaderTabSwitch()
            if selectedTab == .read && (hasEPUB || hasPDF) {
                readerTabSwitch = Signposts.begin(Signposts.reader, "ReaderTabSwitch")
            }
        }
    }

    func finishReaderTabSwitch() {
        readerTabSwitch?.end()
        readerTabSwitch = nil
    }

    /// Programmatic navigation destination set by deep link handling.
    /// RootTabView observes this and appends it to the appropriate
    /// NavigationStack path, then clears it.
    var pendingNavigationDestination: NavigationDestination?

    /// Bumped when an explicit Library selection must reveal the root Listen
    /// screen. RootTabView owns the Now Playing `NavigationPath`, so it watches
    /// this one-shot and pops back to the root; a new value every time keeps
    /// two opens of the same book from collapsing into one no-op change.
    var nowPlayingRootRequestID = UUID()

    /// Presentation state of the Help/Focus guide sheet.
    var showingHelp: Bool = false

    /// Presentation state of the Paywall sheet.
    var showPaywall: Bool = false
    /// Context describing what Pro feature was denied, shown as subheadline.
    var paywallContext: PaywallContext = .flashcardCap

    // MARK: - Shared Top Header / Reader / Playlist state
    var epubSearchText: String = ""
    var showReaderSettings: Bool = false
    var showReaderTOC: Bool = false
    var readerCaptureAnchorBlockID: String?
    var isReaderVoiceMemoRecording: Bool = false
    @ObservationIgnored var readerAddNoteAction: (@MainActor () -> Void)?
    @ObservationIgnored var readerToggleVoiceMemoAction: (@MainActor () -> Void)?

    var showChapters: Bool = true
    var showBookmarks: Bool = true
    var isPlaylistEditing: Bool = false
    var showingDocumentImporter: Bool = false
    var showingBookmarkPersistenceWarning: Bool = false
    /// Set when a previously-open book can't be restored because its files were
    /// moved or deleted. Drives the "Can't Find This Book's Files" recovery alert.
    var showingMissingBookWarning: Bool = false
    var showingABSBrowse: Bool = false

    #if canImport(UIKit)
        /// Image presented edge-to-edge by RootTabView's fullScreenCover.
        var fullscreenImage: FullscreenImageItem? = nil
    #endif

    /// The dynamic bottom clearance required for scrollable views to not be covered by the custom dock.
    var bottomInset: CGFloat {
        if selectedTab == .nowPlaying && folderURL != nil && hasPlaybackContent {
            return Self.nowPlayingBottomInset
        }
        if folderURL != nil && hasPlaybackContent {
            return Self.compactPlaybackBottomInset
        } else {
            return Self.utilityOnlyBottomInset
        }
    }

    /// When true, the timeline feed is frozen so the user can browse the EPUB
    /// column independently without the feed chasing playback position.
    var isTimelineFrozen: Bool = false

    /// Active bookmark draft used to present the edit bookmark modal.
    var activeBookmarkDraft: BookmarkDraft? = nil

    /// The current state of the PDF view, updated as the user scrolls or zooms.
    @ObservationIgnored var currentPDFViewState: PDFViewState? = nil
    @ObservationIgnored private var pdfViewStatesByAudiobookID: [String: PDFViewState] = [:]

    /// When a bookmark is tapped, this stores its PDF view state so the PDFDocumentView can restore it.
    var pendingPDFViewStateRestore: PDFViewState? = nil

    func pdfViewState(for folderURL: URL) -> PDFViewState? {
        pdfViewStatesByAudiobookID[folderURL.absoluteString]
    }

    func updatePDFViewState(_ state: PDFViewState, for folderURL: URL) {
        currentPDFViewState = state
        pdfViewStatesByAudiobookID[folderURL.absoluteString] = state
    }

    // MARK: - UI state (pass-through to PlaybackController)

    var loopMode: LoopMode {
        get { playbackController.loopMode }
        set { playbackController.loopMode = newValue }
    }
    var speed: Float {
        get { playbackController.speed }
        set { playbackController.speed = newValue }
    }
    var isVolumeBoostEnabled: Bool {
        get {
            UserDefaults.standard.bool(forKey: "global_volumeBoostEnabled")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "global_volumeBoostEnabled")
            playbackController.setVolumeBoost(
                enabled: resolvedVolumeBoostEnabled,
                gainDB: settingsManager?.volumeBoostGain ?? SettingsManager.Defaults.volumeBoostGain
            )
        }
    }

    // MARK: - Per-Book Settings Overrides (pass-through to BookSettingsOverrideStore)

    var bookFontOverride: String? {
        get { bookSettingsOverrideStore.bookFontOverride }
        set { bookSettingsOverrideStore.bookFontOverride = newValue }
    }

    var bookPlayBookmarksInlineOverride: String? {
        get { bookSettingsOverrideStore.bookPlayBookmarksInlineOverride }
        set { bookSettingsOverrideStore.bookPlayBookmarksInlineOverride = newValue }
    }

    var bookVolumeBoostOverride: String? {
        get { bookSettingsOverrideStore.bookVolumeBoostOverride }
        set { bookSettingsOverrideStore.bookVolumeBoostOverride = newValue }
    }

    var resolvedAppFont: String {
        BookPreferencesService.resolveAppFont(
            override: bookFontOverride, globalFont: settingsManager?.appFont)
    }

    var resolvedPlayBookmarksInline: Bool {
        BookPreferencesService.resolvePlayBookmarksInline(
            override: bookPlayBookmarksInlineOverride,
            globalValue: settingsManager?.playBookmarksInline)
    }

    var resolvedVolumeBoostEnabled: Bool {
        BookPreferencesService.resolveVolumeBoost(
            override: bookVolumeBoostOverride, globalEnabled: isVolumeBoostEnabled)
    }

    func updateBookFontOverride(_ value: String?) {
        bookFontOverride = value
        if let key = bookIdentityURL?.absoluteString {
            bookSettingsOverrideStore.persistFontOverride(value, for: key)
        }
    }

    func updateBookPlayBookmarksInlineOverride(_ value: String?) {
        bookPlayBookmarksInlineOverride = value
        if let key = bookIdentityURL?.absoluteString {
            bookSettingsOverrideStore.persistBookmarksInlineOverride(value, for: key)
        }
    }

    func updateBookVolumeBoostOverride(_ value: String?) {
        bookVolumeBoostOverride = value
        if let key = bookIdentityURL?.absoluteString {
            bookSettingsOverrideStore.persistVolumeBoostOverride(value, for: key)
        }
        playbackController.setVolumeBoost(
            enabled: resolvedVolumeBoostEnabled,
            gainDB: settingsManager?.volumeBoostGain ?? SettingsManager.Defaults.volumeBoostGain)
    }

    // MARK: - Sleep timer state (pass-through to SleepTimerManager)

    var sleepTimerMode: SleepTimerMode { sleepTimerManager.mode }
    var sleepTimerRemainingSeconds: Int { sleepTimerManager.remainingSeconds }

    // MARK: - Playlist state (pass-through to PlaybackState)

    var folderURL: URL? {
        get { state.folderURL }
        set {
            state.folderURL = newValue
            state.bookIdentityURL = newValue
        }
    }
    var bookIdentityURL: URL? { state.activeBookURL }
    var persistenceFolderURL: URL? { state.persistenceFolderURL }
    var tracks: [Track] {
        get { state.tracks }
        set { state.tracks = newValue }
    }
    var currentIndex: Int { state.currentIndex }

    // MARK: - Playback state (pass-through to PlaybackState)

    var isPlaying: Bool { state.isPlaying }
    var playbackError: PlaybackErrorNotice? { state.playbackError }
    func dismissPlaybackError() { state.playbackError = nil }
    var resumeCheckpointError: String? { state.resumeCheckpointError }
    var currentTitle: String { state.currentTitle }
    var currentSubtitle: String {
        state.currentSubtitle.applyingChapterTruncation(
            enabled: settingsManager?.truncateChapterNamesEnabled ?? false)
    }
    var isManualSeeking: Bool { state.isManualSeeking }

    // MARK: - Progress (pass-through to PlaybackState)

    var progressFraction: Double { state.progressFraction }
    var progressText: String { state.progressText }
    var elapsedText: String { state.elapsedText }
    var durationText: String { state.durationText }
    var durationSeconds: Double? { state.durationSeconds }
    var currentPlaybackTime: TimeInterval { audioEngine.currentTime }
    /// Total playback position on the book-absolute time base.
    var cumulativePlaybackTime: TimeInterval {
        state.bookTime(forCurrentTrackOffset: currentPlaybackTime)
    }
    var effectiveBookDuration: TimeInterval { state.effectiveBookDuration }
    var bookProgressFraction: Double {
        state.bookProgressFraction(forCurrentTrackOffset: currentPlaybackTime)
    }
    var bookProgressBoundaryFractions: [Double] { state.bookProgressBoundaryFractions }
    var hasWholeBookProgress: Bool { state.hasWholeBookProgress }
    /// Coarse 0–100 book progress that changes ~1 Hz, not per tick (§7.3).
    var bookProgressPercent: Int { state.bookProgressPercent }
    var thumbnailImage: UIImage? { state.thumbnailImage }
    var currentDisplayArtwork: UIImage? { state.currentDisplayArtwork }
    var currentDisplayArtworkVersion: Int { state.currentDisplayArtworkVersion }
    var watchThumbnailData: Data? { state.watchThumbnailData }

    // MARK: - Book chrome (display title / author)

    /// Human-facing book title for chrome (player eyebrow, book-settings
    /// header): the persisted metadata title when the library has one, else
    /// the folder name — both humanized. `currentTitle` is the raw track
    /// FILENAME and can be a dash-slug ("system-that-does-the-reviewing").
    var bookDisplayTitle: String { bookChrome.title }

    /// Metadata author when the library knows one; nil lets callers fall back
    /// to their own heuristics (e.g. the parent-folder guess in the eyebrow).
    var bookMetadataAuthor: String? { bookChrome.author }

    /// One DB lookup per loaded book (same retry-free cache pattern as
    /// `cachedSignature`); metadata enriched after this session shows up on
    /// the next book load.
    @ObservationIgnored private var cachedBookChrome:
        (identity: URL, title: String, author: String?)?

    private var bookChrome: (title: String, author: String?) {
        guard let identity = bookIdentityURL else {
            return (BookTitleFormatter.humanized(currentTitle), nil)
        }
        if let cached = cachedBookChrome, cached.identity == identity {
            return (cached.title, cached.author)
        }
        var record: AudiobookRecord?
        if let db = databaseService {
            record = try? AudiobookDAO(db: db.writer).get(identity.absoluteString)
        }
        let title = BookTitleFormatter.displayTitle(
            storedTitle: record?.title,
            fallbackName: identity.deletingPathExtension().lastPathComponent
        )
        let trimmedAuthor = record?.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (trimmedAuthor?.isEmpty ?? true) ? nil : trimmedAuthor
        cachedBookChrome = (identity, title, author)
        return (title, author)
    }

    // MARK: - Dynamic accent colour from artwork

    /// Current UI colour scheme, fed from `RootTabView`. Drives theme
    /// construction so light/dark switches rebuild the theme.
    var uiColorScheme: ColorScheme = .light

    @ObservationIgnored private var cachedSignature: CoverSignature?
    @ObservationIgnored private var cachedSignatureVersion: Int = -1

    @ObservationIgnored private var cachedTheme: CoverTheme?
    @ObservationIgnored private var cachedThemeVersion: Int = -1
    @ObservationIgnored private var cachedThemeScheme: ColorScheme = .light
    @ObservationIgnored private var cachedThemeVivid = false

    // The Watch's roles need no scheme in the cache key: they are always
    // resolved dark, so unlike `cachedTheme` they survive a light/dark switch.
    @ObservationIgnored private var cachedWatchRoles: CoverThemeBuilder.Resolved?
    @ObservationIgnored private var cachedWatchRolesVersion: Int = -1
    @ObservationIgnored private var cachedWatchRolesVivid = false

    /// One cached signature for the current cover. Base artwork prefers the
    /// signature extracted from the SOURCE cover at load time
    /// (`PlaybackState.sourceCoverSignature`): the displayed images are the
    /// square blur-fill composites whose margins and scrim dilute small vivid
    /// counter-colours below the accent-promotion floor. Bookmark artwork is
    /// displayed un-composited, so extracting from the displayed image stays
    /// correct there. Nil ONLY while no artwork is loaded, so the next access
    /// retries — the same retry contract the old palette cache had.
    private var currentSignature: CoverSignature? {
        let version = currentDisplayArtworkVersion
        if version != cachedSignatureVersion || cachedSignature == nil {
            if !artworkCoordinator.isShowingBookmarkArtwork,
                let source = state.sourceCoverSignature
            {
                cachedSignature = source
            } else {
                guard let image = currentDisplayArtwork ?? thumbnailImage else { return nil }
                cachedSignature = DominantColorExtractor.signature(from: image)
            }
            cachedSignatureVersion = version
        }
        return cachedSignature
    }

    /// Accent-promotion style from Settings. Read inside the theme getters so
    /// Observation tracks the SettingsManager property and themed views
    /// refresh when the toggle flips.
    private var vividAccentEnabled: Bool {
        settingsManager?.vividCoverAccent ?? SettingsManager.Defaults.vividCoverAccent
    }

    /// The role-based theme for the current cover and colour scheme.
    /// Never nil: missing artwork gets the designed neutral theme.
    var coverTheme: CoverTheme {
        let vivid = vividAccentEnabled
        guard let signature = currentSignature else {
            return CoverThemeBuilder.build(from: .neutral, scheme: uiColorScheme)
        }
        let version = currentDisplayArtworkVersion
        if version == cachedThemeVersion,
            uiColorScheme == cachedThemeScheme,
            vivid == cachedThemeVivid,
            let theme = cachedTheme
        {
            return theme
        }
        let theme = CoverThemeBuilder.build(
            from: signature, scheme: uiColorScheme, vividAccent: vivid)
        cachedTheme = theme
        cachedThemeVersion = version
        cachedThemeScheme = uiColorScheme
        cachedThemeVivid = vivid
        return theme
    }

    /// The scheme the current cover asks for when the appearance setting is
    /// "Cover": light for covers anchoring pale, dark for covers anchoring
    /// deep, nil (follow system) when no artwork is loaded or the cover
    /// expresses no preference.
    var coverPreferredScheme: ColorScheme? {
        CoverThemeBuilder.preferredScheme(for: currentSignature)
    }

    /// Artwork accent facade. Nil when the cover has no vivid colour
    /// (greyscale / no image) so callers' `?? .accentColor` fallbacks engage.
    var artworkAccentColor: Color? {
        let theme = coverTheme
        return theme.isNeutralFallback ? nil : theme.accent
    }

    /// The accent the whole app should be tinted with (audit E2): the
    /// artwork-derived accent when the theme is "Artwork", else the static
    /// theme color, else nil (system default). Settings sheets must use this
    /// too — re-applying the static-only tint nils out the artwork accent.
    var resolvedThemeTint: Color? {
        let theme =
            ThemeColor(rawValue: settingsManager?.themeColor ?? SettingsManager.Defaults.themeColor)
            ?? .artwork
        return resolvedTint(for: theme)
    }

    func resolvedTint(for theme: ThemeColor) -> Color? {
        switch theme {
        case .artwork:
            return artworkAccentColor ?? coverTheme.accent
        case .system:
            return nil
        default:
            return theme.color
        }
    }

    /// Cover roles for the Watch, built with the DARK recipe — Watch surfaces
    /// are always dark regardless of the phone's scheme.
    ///
    /// Nil for a neutral cover, which keeps the Watch on flat black rather than
    /// trading it for the near-grey neutral room: on an OLED watch face black
    /// costs no power and says the same nothing more cheaply.
    /// Cached like `coverTheme` is: all three hexes below read this, and
    /// `watchStateContext()` reads all three on every progress tick, so an
    /// uncached resolve would run the OKLCH work three times a second on the
    /// main actor for a cover that has not changed.
    private var watchCoverRoles: CoverThemeBuilder.Resolved? {
        let version = currentDisplayArtworkVersion
        let vivid = vividAccentEnabled
        if version == cachedWatchRolesVersion, vivid == cachedWatchRolesVivid {
            return cachedWatchRoles
        }

        let roles: CoverThemeBuilder.Resolved? =
            if let signature = currentSignature, !signature.isNeutral {
                CoverThemeBuilder.resolve(
                    signature,
                    scheme: .dark,
                    brand: ColorMetrics.rgb(Color.accentColor),
                    vividAccent: vivid
                )
            } else {
                nil
            }
        cachedWatchRoles = roles
        cachedWatchRolesVersion = version
        cachedWatchRolesVivid = vivid
        return roles
    }

    var artworkAccentColorHex: String? { watchCoverRoles.map { Self.hex($0.accent) } }

    /// Ends of the Watch's background ramp. They ride the same state replies as
    /// the accent — three short strings, never image data (PR #521).
    var coverRampTopHex: String? { watchCoverRoles.map { Self.hex($0.backgroundTop) } }
    var coverRampBottomHex: String? { watchCoverRoles.map { Self.hex($0.backgroundBottom) } }

    private static func hex(_ c: ColorMetrics.RGB) -> String {
        String(
            format: "#%02X%02X%02X",
            Int((c.r * 255).rounded()),
            Int((c.g * 255).rounded()),
            Int((c.b * 255).rounded()))
    }

    // MARK: - Chapters (pass-through to PlaybackState)

    var chapters: [Chapter] {
        get { state.chapters }
        set { state.chapters = newValue }
    }

    var alignmentPickerChapters: [Chapter] {
        if state.isMultiM4B, !state.aggregatedChapters.isEmpty {
            return state.aggregatedChapters.map { agg in
                Chapter(
                    index: agg.chapterIndex,
                    title: agg.chapterTitle.isEmpty
                        ? "Chapter \(agg.chapterIndex + 1)" : agg.chapterTitle,
                    startSeconds: agg.startSeconds,
                    endSeconds: agg.endSeconds,
                    isEnabled: true
                )
            }
        }
        return state.chapters
    }
    var transcription: [TranscriptionSegment] {
        get { state.transcription }
        set { state.transcription = newValue }
    }
    var enhancedTranscription: [EnhancedTranscriptionSegment] {
        get { state.enhancedTranscription }
        set { state.enhancedTranscription = newValue }
    }
    var currentChapterIndex: Int? { state.currentChapterIndex }

    /// True when the loaded book has chapter-style navigation. M4B/M4A chapter
    /// metadata uses `chapters`; MP3 folders usually expose one synthetic
    /// chapter per file, so their chapter navigation falls back to the track list.
    var hasChapterNavigation: Bool { chapters.count >= 2 || tracks.count >= 2 }

    /// True when the loaded book can navigate to a previous chapter-like item.
    /// `currentChapterIndex` is optional; an unresolved parsed-chapter index is
    /// treated as 0. MP3-folder books fall back to previous enabled tracks.
    var hasPreviousChapter: Bool {
        if chapters.count >= 2 {
            return (currentChapterIndex ?? 0) > 0
        }
        guard tracks.indices.contains(currentIndex), currentIndex > 0 else { return false }
        return tracks[..<currentIndex].contains { $0.isEnabled }
    }

    /// True when the loaded book can navigate to a next chapter-like item.
    /// `currentChapterIndex` is optional; an unresolved parsed-chapter index is
    /// treated as 0. MP3-folder books fall back to next enabled tracks.
    var hasNextChapter: Bool {
        if chapters.count >= 2 {
            return (currentChapterIndex ?? 0) < chapters.count - 1
        }
        guard tracks.indices.contains(currentIndex), currentIndex < tracks.count - 1 else {
            return false
        }
        return tracks[(currentIndex + 1)...].contains { $0.isEnabled }
    }

    var chapterWordClouds: [Int: [WordFrequency]] {
        get { state.chapterWordClouds }
        set { state.chapterWordClouds = newValue }
    }
    var rollingWordClouds: [(startTime: TimeInterval, frequencies: [WordFrequency])] {
        get { state.rollingWordClouds }
        set { state.rollingWordClouds = newValue }
    }
    var currentChapterWordCloud: [WordFrequency] {
        guard let idx = state.currentChapterIndex else { return [] }
        return state.chapterWordClouds[idx] ?? []
    }

    /// The fine-grained sub-section atoms for the currently active logical chapter.
    /// Non-empty only for Libation-ripped M4Bs where chapter grouping was applied.
    /// Used by `PlayerScrubberView` to render hairline tick marks on the scrubber rail.
    var currentChapterSections: [Chapter] {
        guard let idx = state.currentChapterIndex else { return [] }
        return state.chapterSections[idx] ?? []
    }

    /// Whether EPUB blocks have been imported for the current audiobook.
    var hasEPUB: Bool {
        _ = state.documentIngestionTrigger  // register dependency
        return timelinePersistence.hasEPUB(for: bookIdentityURL?.absoluteString)
    }

    var hasActiveNarrationWork: Bool {
        narrationPlaybackState.isRunning || state.narrationRenderInFlight
    }

    var documentIngestionTrigger: Int {
        state.documentIngestionTrigger
    }

    @ObservationIgnored private var cachedHasPDF:
        (trigger: Int, bookURL: URL?, sourceDocumentURL: URL?, value: Bool)?

    /// Whether a PDF file is present in the current audiobook folder. The
    /// directory scan is cached against `documentIngestionTrigger`, so it runs
    /// once per import rather than on every view-body read (§7.2).
    var hasPDF: Bool {
        let trigger = state.documentIngestionTrigger  // register observation dependency
        let bookURL = bookIdentityURL
        let sourceDocumentURL = state.sourceDocumentURL
        if let cached = cachedHasPDF,
            cached.trigger == trigger,
            cached.bookURL == bookURL,
            cached.sourceDocumentURL == sourceDocumentURL
        {
            return cached.value
        }
        let value: Bool
        if let sourceDocumentURL,
            sourceDocumentURL.pathExtension.localizedCaseInsensitiveCompare("pdf") == .orderedSame
        {
            value = true
        } else if let folderURL,
            let contents = try? FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles)
        {
            let pdfs = contents.filter {
                $0.pathExtension.localizedCaseInsensitiveCompare("pdf") == .orderedSame
            }
            if let bookURL, bookURL != folderURL {
                value =
                    CompanionDocumentSelector.select(
                        documents: pdfs,
                        for: bookURL,
                        folderIsDirectory: false,
                        siblingFiles: contents) != nil
            } else {
                value = !pdfs.isEmpty
            }
        } else {
            value = false
        }
        cachedHasPDF = (trigger, bookURL, sourceDocumentURL, value)
        return value
    }

    /// Whether a standalone transcript exists for the current audiobook (no EPUB/PDF).
    var hasStandaloneTranscript: Bool {
        _ = state.documentIngestionTrigger  // register dependency
        guard let db = databaseService, let folder = bookIdentityURL?.absoluteString else {
            return false
        }
        return
            ((try? db.read { db in
                try StandaloneTranscriptRecord
                    .filter(GRDB.Column("audiobook_id") == folder)
                    .fetchCount(db)
            }) ?? 0) > 0
    }

    /// Whether transcript or enhanced transcript data is loaded for the current audiobook.
    var hasTranscript: Bool {
        _ = state.documentIngestionTrigger  // register dependency
        return !transcription.isEmpty || !enhancedTranscription.isEmpty
    }

    /// Bumps the document-ingestion trigger so reader routing re-evaluates after
    /// transcript materialization inserts `epub_block` rows (`hasEPUB` flips true).
    func bumpDocumentIngestionTrigger() {
        playbackController.state.documentIngestionTrigger += 1
    }

    var isTranscriptProcessingEnabled: Bool {
        get { state.isTranscriptProcessingEnabled }
        set { state.isTranscriptProcessingEnabled = newValue }
    }

    // MARK: - Multi-M4B Aggregation (pass-through to PlaybackState)

    var isMultiM4B: Bool { state.isMultiM4B }
    var m4bBooks: [M4BBook] { state.m4bBooks }
    var aggregatedChapters: [AggregatedChapter] { state.aggregatedChapters }
    var totalBookDuration: TimeInterval { state.totalBookDuration }

    let snippetPlayer = SnippetPlayer()
    var isPlayingSnippet: Bool { snippetPlayer.isPlaying }

    var deepLinkHandler = DeepLinkHandler()
    let nowPlayingController = NowPlayingController()
    let bookmarkStore = BookmarkStore()
    let sleepTimerManager = SleepTimerManager()
    let artworkCoordinator = BookmarkArtworkCoordinator()
    let progressPresenter = PlaybackProgressPresenter()
    let chapterLoadingCoordinator = ChapterLoadingCoordinator()
    let playerLoadingCoordinator = PlayerLoadingCoordinator()
    var checkpointCoordinator: StudyCheckpointCoordinator?
    var pendingRetirePrompt: StudyChapterRetireService.RetirePrompt?
    @ObservationIgnored let checkpointAnnouncer = StudyCheckpointAnnouncer()
    @ObservationIgnored let checkpointNotifications = StudyCheckpointNotificationService()
    var continuousAlignmentService: ContinuousAlignmentService?

    // On-device narration playback: an audio-less study EPUB renders its
    // narration into the main playback pipeline (so CarPlay / lock screen / the
    // scrubber all work). The TTS engine is reused across books so the one-time
    // ANE model compile is paid once, not per book.
    @ObservationIgnored lazy var narrationTTS: any TTSEngine = NarrationEngineFactory.make()
    @ObservationIgnored var narrationAudioWriter: any AudioFileWriting = AVFoundationAudioWriter()
    @ObservationIgnored var narrationCacheDirectoryProvider: () -> URL = {
        NarrationCache.directory()
    }
    @ObservationIgnored var narrationRenderTask: Task<Void, Never>?
    @ObservationIgnored var narrationOperation = NarrationOperationToken()
    @ObservationIgnored var narrationExpectedFileNamesByChapter: [Int: Set<String>] = [:]
    let narrationPlaybackState = NarrationState()

    @discardableResult
    func replaceNarrationOperation() -> NarrationOperationToken {
        let operation = NarrationOperationToken()
        narrationOperation = operation
        return operation
    }

    private func computeWordClouds() {
        transcriptService.computeWordClouds()
    }

    // MARK: - Bookmarks

    /// All bookmarks for the currently loaded book, sorted by timestamp.
    var bookmarks: [Bookmark] { bookmarkStore.bookmarks }
    /// Whether a voice memo attached to a bookmark is currently playing in overlay mode.
    var isPlayingVoiceMemo: Bool { bookmarkStore.isPlayingVoiceMemo }
    /// 0...1 progress of the currently playing voice memo, for the overlay UI.
    var voiceMemoProgress: Double { bookmarkStore.voiceMemoProgress }

    /// Active playback session event ID for timeline logging.
    @ObservationIgnored var currentPlaybackEventID: String?
    /// UUID of the most recently triggered bookmark, used to prevent retrigger loops.
    @ObservationIgnored var lastTriggeredBookmarkID: UUID?
    /// Player time at which the most recent bookmark was triggered, used to suppress duplicate firings.
    @ObservationIgnored var lastTriggeredAtPlayerSecond: Double = -1
    /// The player time used during the last bookmark voice-memo trigger check.
    @ObservationIgnored var lastBookmarkCheckSecond: Double?

    /// Tracks the last track ID for which a thumbnail was sent to the watch,
    /// avoiding redundant heavy image transfers on every periodic sync.

    /// The display scale used for thumbnail rendering. Set from the SwiftUI
    /// environment to avoid `UIScreen.main` deprecation on iOS 26+.
    var displayScale: CGFloat = 2.0

    /// Sets the display scale used for thumbnail rendering.
    /// Called from the SwiftUI environment to avoid `UIScreen.main` on iOS 26+.
    /// - Parameter scale: The display scale factor (e.g. 2.0 or 3.0).
    func setDisplayScale(_ scale: CGFloat) {
        displayScale = scale
    }

    func setSettingsManager(_ settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
    }

    func setFreeTierGate(_ gate: FreeTierGate) {
        freeTierGate = gate
    }

    // MARK: - Playback infrastructure

    /// Background task claim held during pause to reduce the chance of eviction
    /// from the system Now Playing slot.
    private var pauseBackgroundTask: DatabaseWorkToken?

    /// Task driving the joystick scrubbing loop in ManualAlignmentSheet.
    /// Fires every 0.1 s, relaying the current playback time to the view's
    /// `onTick` closure so it can compute scrub deltas. A `Task` rather than a
    /// `Timer` so the main-actor `onTick`/`timeProvider` closures stay on-actor
    /// (a `Timer`'s `@Sendable` callback can't capture them under Swift 6).
    @ObservationIgnored private var joystickScrubTask: Task<Void, Never>?
    /// Task that plays brief 0.2 s audio snippets during joystick scrubbing.
    /// Fires every 0.4 s while the user holds a joystick deflection.
    @ObservationIgnored private var snippetPlaybackTask: Task<Void, Never>?

    /// Tracks if audio was playing prior to an interruption, to determine if we should resume.
    var wasPlayingBeforeInterruption: Bool = false

    // MARK: - Security-scoped access (delegated to SecurityScopeManager)

    let persistence = Persistence()
    @ObservationIgnored var resumeCheckpointPolicy = ResumeCheckpointPolicy()
    @ObservationIgnored var resumeCheckpointWriter: ResumeCheckpointWriter
    @ObservationIgnored var resumeCheckpointWallClock: () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }
    let securityScope = SecurityScopeManager()

    /// Current app-level output gain in dB, used for watch crown volume control.
    /// Not observable — gain changes don't trigger view re-renders.
    @ObservationIgnored private var _outputGain: Float = 0

    // MARK: - Watch command support (accessed by WatchConnectivityCoordinator)

    var watchCommandOutputGain: Float { _outputGain }

    var crownScrubSensitivity: Double {
        settingsManager?.crownScrubSensitivity ?? SettingsManager.Defaults.crownScrubSensitivity
    }

    var crownVolumeSensitivity: Double {
        settingsManager?.crownVolumeSensitivity ?? SettingsManager.Defaults.crownVolumeSensitivity
    }

    func setWatchCommandOutputGain(_ gain: Float) {
        _outputGain = gain
        audioEngine.setGain(gain)
    }

    func addBookmarkFromWatchCommand() {
        _ = addBookmarkAtCurrentTime()
    }

    func gradeFlashcard(cardID: String, grade: Int) {
        guard let database = databaseService else {
            os_log(.error, "gradeFlashcard: no database writer available")
            return
        }
        Task {
            var committed = false
            while !Task.isCancelled {
                do {
                    try await database.withBackgroundOperation(name: "watch review") {
                        try FlashcardDAO(db: database.writer).grade(cardID: cardID, grade: grade)
                        committed = true
                    }
                    return
                } catch {
                    guard !committed else { return }
                    guard database.isWorkDeferred(error) else {
                        os_log(.error, "Could not save watch review")
                        return
                    }
                    do { try await database.waitUntilForeground() }
                    catch { return }
                }
            }
        }
    }

    /// Applies voice-memo bookmarks the Watch sent with `transferFile`.
    /// `WatchSyncManager` already staged each delivery durably; this runs after
    /// each delivery, on session activation, when the database installs and on
    /// foreground, so a capture interrupted by termination is recovered.
    func drainWatchReceivedFiles() {
        // Before the database installs, a merge would land in the legacy store,
        // which a SQL-migrated book never reads again; in "Continue Offline"
        // the database is in memory and would drop the capture on quit. Either
        // way the files stay staged until a durable database drains them.
        guard let databaseService, databaseService.dbPath != ":memory:" else { return }
        watchCommandRouter.drainReceivedFiles(from: watchSyncManager.receivedFileStore)
    }

    /// Optional database service for SQL persistence.
    /// Set externally to enable SQL-backed bookmark storage.
    var databaseService: DatabaseService? {
        get { timelinePersistence.databaseService }
        set {
            timelinePersistence.databaseService = newValue
            configureContinuousAlignment()
            configureStudyCheckpoint()
            if let db = newValue {
                sessionRecorder = PlaybackSessionRecorder(writer: db.writer, database: db)
                retryPendingABSProgressIfNeeded()
                drainWatchReceivedFiles()
            } else {
                sessionRecorder = nil
            }
        }
    }

    /// - Parameter receivedFileStore: where Watch file deliveries are staged.
    ///   Tests pass a temporary store; the app uses the App Group one.
    init(receivedFileStore: WatchReceivedFileStore = .standard) {
        watchSyncManager = WatchSyncManager(receivedFileStore: receivedFileStore)
        SettingsManager.registerDefaults()

        playlistManager = PlaylistManager(state: playbackController.state, persistence: persistence)
        transcriptService = TranscriptService(state: playbackController.state)
        resumeCheckpointWriter = ResumeCheckpointWriter(
            writeCheckpoint: persistence.makeProgressWriter())
        playbackController.delegate = self

        watchSyncManager.onMessage = { [weak self] message, reply in
            self?.watchCommandRouter.route(message: message, replyHandler: reply)
        }
        watchSyncManager.onQueuedMessage = { [weak self] message in
            self?.watchCommandRouter.route(queuedMessage: message)
        }
        watchSyncManager.onReceiveApplicationContext = { [weak self] context in
            self?.watchCommandRouter.route(message: context)
        }
        watchSyncManager.onReceivedFilesStaged = { [weak self] in
            self?.drainWatchReceivedFiles()
        }
        watchSyncManager.stateProvider = { [weak self] in
            self?.watchStateContext() ?? [:]
        }
        watchSyncManager.thumbnailProvider = { [weak self] in
            guard let self, self.state.tracks.indices.contains(self.currentIndex) else {
                return (nil, nil)
            }
            return (self.artworkCoordinator.currentArtworkSyncKey, self.state.watchThumbnailData)
        }

        bookmarkStore.onPersist = { [weak self] bookmarks in
            guard let self, let key = bookmarksStorageKey else { return }
            persistence.saveBookmarks(bookmarks, for: key, folderURL: persistenceFolderURL)
        }
        bookmarkStore.onDeleteFile = { url in
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                os_log(.error, "Failed to remove file: %{private}@", error.localizedDescription)
            }
        }
        bookmarkStore.onBookmarksChanged = { [weak self] in
            guard let self else { return }
            // Deliberately NOT invalidateCache(): that would drop the base
            // cover's watch payload, which nothing regenerates mid-book, and
            // the watch would show no cover until the book is reloaded.
            artworkCoordinator.invalidateBookmarkArtwork()
            artworkCoordinator.updateCurrentDisplayArtwork(at: currentPlaybackTime, force: true)
            if loopMode == .bookmark && !canBookmarkLoop {
                setLoopMode(.off)
            }
        }
        bookmarkStore.storageKeyProvider = { [weak self] in self?.bookmarksStorageKey }
        bookmarkStore.onSwitchToVoiceMemo = { [weak self] in
            self?.prepareAudioForVoiceMemo()
        }
        bookmarkStore.onSwitchToMainPlayer = { [weak self] in
            guard let self else { return }
            self.bookmarkStore.stopVoiceMemo()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
            try? session.setActive(true)
            if self.isPlaying {
                self.audioEngine.playImmediately(atRate: self.speed)
                self.playbackController.applySpeedToCurrentItem()
                self.updateNowPlayingInfo(isPaused: false)
            }
        }

        snippetPlayer.onPlaybackWillStart = { [weak self] in
            self?.prepareAudioForVoiceMemo()
        }
        snippetPlayer.onPlaybackDidEnd = { [weak self] in
            guard let self else { return }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
            try? session.setActive(true)
            if self.isPlaying {
                self.audioEngine.playImmediately(atRate: self.speed)
                self.playbackController.applySpeedToCurrentItem()
                self.updateNowPlayingInfo(isPaused: false)
            }
        }

        sleepTimerManager.onFire = { [weak self] in
            guard let self else { return }
            // Cancel any pending narration auto-resume: during the at-gap wait isPlaying
            // is already false, so pause() (which clears the flag) won't run — clear it
            // here so a chapter that finishes rendering after the cutoff doesn't auto-
            // advance one chapter past the sleep cutoff.
            let narrationPlayback = self.narrationPlaybackState.snapshot.playback
            let narrationAutoplayWasPending: Bool
            switch narrationPlayback {
            case .waitingForRender, .resuming:
                narrationAutoplayWasPending = true
            default:
                narrationAutoplayWasPending = false
            }
            let cancelledNarrationWait =
                self.narrationPlaybackState.hasSession
                && (self.state.awaitingNarrationChapter || narrationAutoplayWasPending)
            self.state.awaitingNarrationChapter = false
            if cancelledNarrationWait {
                self.playerLoadingCoordinator.suppressAutoplay()
            }
            if self.isPlaying { self.pause() }
            if cancelledNarrationWait {
                self.narrationPlaybackState.transitionPlayback(
                    to: .paused(
                        chapterDisplayNumber: self.currentNarrationChapterDisplayNumber),
                    event: self.playbackEvent(
                        "Narration wait cancelled by sleep timer", severity: .notice))
                self.publishNarrationStatusToNowPlaying()
            }
            self.syncToWatch()
        }
        sleepTimerManager.onTick = { [weak self] in
            // Per-second countdown tick — ephemeral, so live-only (see SyncReason).
            self?.syncToWatch(reason: .progress)
        }

        // Wire artwork coordinator dependencies.
        artworkCoordinator.state = state
        artworkCoordinator.bookmarkProvider = { [weak self] in self?.bookmarkStore.bookmarks ?? [] }
        artworkCoordinator.folderURLProvider = { [weak self] in self?.folderURL }
        artworkCoordinator.trackIDProvider = { [weak self] in
            guard let self, self.state.tracks.indices.contains(self.currentIndex) else {
                return nil
            }
            return self.state.tracks[self.currentIndex].id
        }
        artworkCoordinator.isPlayingProvider = { [weak self] in self?.isPlaying ?? false }
        artworkCoordinator.currentPlaybackTimeProvider = { [weak self] in
            self?.currentPlaybackTime ?? 0
        }
        artworkCoordinator.onUpdateNowPlaying = { [weak self] isPaused in
            self?.updateNowPlayingInfo(isPaused: isPaused)
        }
        artworkCoordinator.onSyncToWatch = { [weak self] in
            self?.syncToWatch()
        }

        // Wire progress presenter dependencies.
        progressPresenter.state = state
        progressPresenter.audioEngine = audioEngine
        progressPresenter.nowPlayingController = nowPlayingController
        progressPresenter.speedProvider = { [weak self] in self?.speed ?? 1.0 }
        progressPresenter.currentTitleProvider = { [weak self] in self?.currentTitle ?? "" }
        progressPresenter.currentSubtitleProvider = { [weak self] in
            guard let self else { return "" }
            return NarrationStatusFormatter.presentation(
                for: self.narrationPlaybackState.snapshot,
                hasSession: self.narrationPlaybackState.hasSession,
                now: Date())?.lockScreenSubtitle ?? self.currentSubtitle
        }
        progressPresenter.currentDisplayArtworkProvider = { [weak self] in
            self?.currentDisplayArtwork
        }
        progressPresenter.thumbnailImageProvider = { [weak self] in self?.thumbnailImage }
        progressPresenter.onSyncToWatch = { [weak self] in self?.syncToWatch(reason: .progress) }
        progressPresenter.onChapterOutOfBounds = { [weak self] in
            self?.chapterLoadingCoordinator.updateCurrentChapterFromPlayerTime()
        }

        // Wire chapter loading coordinator dependencies.
        chapterLoadingCoordinator.state = state
        chapterLoadingCoordinator.audioEngine = audioEngine
        chapterLoadingCoordinator.persistence = persistence
        chapterLoadingCoordinator.timelinePersistence = timelinePersistence
        chapterLoadingCoordinator.isPlayingProvider = { [weak self] in self?.isPlaying ?? false }
        chapterLoadingCoordinator.databaseServiceProvider = { [weak self] in self?.databaseService }
        chapterLoadingCoordinator.onUpdateNowPlayingInfo = { [weak self] isPaused in
            self?.progressPresenter.updateNowPlayingInfo(isPaused: isPaused)
        }
        chapterLoadingCoordinator.onSyncToWatch = { [weak self] in self?.syncToWatch() }
        chapterLoadingCoordinator.onUpdateProgress = { [weak self] in
            self?.progressPresenter.updateProgress()
        }
        chapterLoadingCoordinator.onComputeWordClouds = { [weak self] in self?.computeWordClouds() }
        chapterLoadingCoordinator.onChapterChanged = { [weak self] chapterIndex in
            self?.handleChapterChangedForResumeCheckpoint(chapterIndex: chapterIndex)
        }
        chapterLoadingCoordinator.onDurationLoaded = { [weak self] seconds in
            guard let self else { return }
            self.state.absRestoreComplete = true
            if self.deepLinkHandler.pendingSeekTime != nil {
                self.seedResumeCheckpointBaseline()
                if let action = self.deepLinkHandler.applyPendingSeekIfPossible(
                    isItemLoaded: self.audioEngine.isItemLoaded), case .seek(let time) = action
                {
                    self.seek(toSeconds: time)
                }
                self.reconcileABSProgressOnLoad()
                return
            } else if let pending = self.state.pendingBookTimeSeek {
                if self.state.tracks.indices.contains(self.currentIndex),
                    let offset = self.state.trackOffset(
                        forBookTime: pending, trackID: self.state.tracks[self.currentIndex].id),
                    offset < seconds
                {
                    guard self.canApplyPendingABSBookTimeSeek else { return }
                    let wasRemote = self.state.pendingBookTimeSeekSuppressesProgressPush
                    self.state.pendingBookTimeSeek = nil
                    self.state.pendingBookTimeSeekSuppressesProgressPush = false
                    self.suspendResumeCheckpointsForRestore()
                    self.playbackController.seek(toSeconds: offset, chosenByUser: false) {
                        [weak self] in
                        guard let self else { return }
                        self.seedResumeCheckpointBaseline()
                        if wasRemote {
                            if let bookURL = self.state.activeBookURL,
                                self.state.tracks.indices.contains(self.currentIndex)
                            {
                                self.saveForcedResumeCheckpoint(
                                    bookID: bookURL.absoluteString,
                                    trackID: self.state.tracks[self.currentIndex].id,
                                    bookTime: self.cumulativePlaybackTime,
                                    folderURL: self.state.persistenceFolderURL,
                                    reason: .seek,
                                    synchronous: false)
                            }
                        } else {
                            self.reconcileABSProgressOnLoad()
                        }
                    }
                }
                return
            } else if self.absSyncRemoteItemID == nil || !self.state.absProgressTrust.isTrusted,
                let bookURL = self.bookIdentityURL,
                let progress = self.persistence.getBookProgress(
                    for: bookURL.absoluteString, folderURL: self.persistenceFolderURL),
                self.state.tracks.indices.contains(self.currentIndex),
                // The saved id may predate an app-container move.
                TrackIdentityMatcher.index(
                    of: progress.trackId, in: self.state.tracks.map(\.id),
                    folderURL: self.state.folderURL) == self.currentIndex,
                progress.time.isFinite, progress.time >= 0,
                self.absSyncRemoteItemID == nil || progress.time > 0
                    || self.persistenceFolderURL.flatMap({
                        PlaylistManifestService.read(from: $0)?.playbackState.updatedAt
                    }) != nil
            {
                let currentTrackID = self.state.tracks[self.currentIndex].id
                let savedTime =
                    self.state.trackOffset(forBookTime: progress.time, trackID: currentTrackID)
                    ?? max(0, progress.time - self.state.currentTrackStartOffset)
                if (self.absSyncRemoteItemID != nil && !self.state.hasCompleteABSBookTimeline)
                    || (self.state.tracks.count > 1 && self.state.bookTimeIndex.totalDuration == 0
                        && savedTime >= seconds)
                {
                    self.state.pendingBookTimeSeek = progress.time
                    self.state.pendingBookTimeSeekSuppressesProgressPush = false
                    return
                } else if savedTime < seconds {
                    self.suspendResumeCheckpointsForRestore()
                    self.playbackController.seek(toSeconds: savedTime, chosenByUser: false) {
                        [weak self] in
                        guard let self else { return }
                        self.seedResumeCheckpointBaseline()
                        self.reconcileABSProgressOnLoad()
                    }
                    return
                }
            }

            self.seedResumeCheckpointBaseline()
            self.reconcileABSProgressOnLoad()
        }

        // Wire player loading coordinator dependencies.
        playerLoadingCoordinator.state = state
        playerLoadingCoordinator.audioEngine = audioEngine
        playerLoadingCoordinator.playbackController = playbackController
        playerLoadingCoordinator.playlistManager = playlistManager
        playerLoadingCoordinator.persistence = persistence
        playerLoadingCoordinator.timelinePersistence = timelinePersistence
        playerLoadingCoordinator.bookSettingsOverrideStore = bookSettingsOverrideStore
        playerLoadingCoordinator.securityScope = securityScope
        playerLoadingCoordinator.artworkCoordinator = artworkCoordinator
        playerLoadingCoordinator.bookmarkStore = bookmarkStore
        playerLoadingCoordinator.progressPresenter = progressPresenter
        playerLoadingCoordinator.chapterLoadingCoordinator = chapterLoadingCoordinator
        playerLoadingCoordinator.watchSyncManager = watchSyncManager
        playerLoadingCoordinator.transcriptService = transcriptService
        playerLoadingCoordinator.nowPlayingController = nowPlayingController
        playerLoadingCoordinator.deepLinkHandler = deepLinkHandler
        playerLoadingCoordinator.databaseServiceProvider = { [weak self] in self?.databaseService }
        playerLoadingCoordinator.resolvedVolumeBoostEnabledProvider = { [weak self] in
            self?.resolvedVolumeBoostEnabled ?? false
        }
        playerLoadingCoordinator.defaultPlaybackSpeedProvider = { [weak self] in
            Float(
                self?.settingsManager?.defaultPlaybackSpeed
                    ?? SettingsManager.Defaults.defaultPlaybackSpeed)
        }
        playerLoadingCoordinator.onConfigureRemoteCommands = { [weak self] in
            self?.configureRemoteCommandsIfNeeded()
        }
        playerLoadingCoordinator.onPersistSelection = { [weak self] url in
            self?.persistSelection(url: url)
        }
        playerLoadingCoordinator.onRestoreBookState = { [weak self] in
            self?.loadBookmarksForCurrentBook()
        }
        playerLoadingCoordinator.onResetBookmarkCheckSecond = { [weak self] in
            self?.lastBookmarkCheckSecond = nil
        }
        playerLoadingCoordinator.onConfigureContinuousAlignment = { [weak self] in
            self?.configureContinuousAlignment()
        }
        playerLoadingCoordinator.onPendingLocalRestoreFinished = { [weak self] in
            self?.seedResumeCheckpointBaseline()
            self?.reconcileABSProgressOnLoad()
        }
        playerLoadingCoordinator.onPendingRemoteRestoreFinished = { [weak self] in
            guard let self else { return }
            self.seedResumeCheckpointBaseline()
            if let bookURL = self.state.activeBookURL,
                self.state.tracks.indices.contains(self.currentIndex)
            {
                self.saveForcedResumeCheckpoint(
                    bookID: bookURL.absoluteString,
                    trackID: self.state.tracks[self.currentIndex].id,
                    bookTime: self.cumulativePlaybackTime,
                    folderURL: self.state.persistenceFolderURL,
                    reason: .seek,
                    synchronous: false)
            }
        }
        playerLoadingCoordinator.canApplyPendingBookTimeSeek = { [weak self] in
            self?.canApplyPendingABSBookTimeSeek != false
        }
        playerLoadingCoordinator.onTrackConfigured = { [weak self] in
            self?.suspendResumeCheckpointsForRestore()
            self?.refreshABSSyncIdentity()
        }
        // An ABS checkpoint must write the track and position together.
        playerLoadingCoordinator.savesTrackSelectionSeparately = { [weak self] in
            self?.absSyncRemoteItemID == nil
        }
        playerLoadingCoordinator.canSavePlaybackProgress = { [weak self] in
            self?.canSaveABSCheckpoint != false
        }
        playerLoadingCoordinator.onSaveBookProgress = {
            [weak self] bookID, trackID, bookTime, folderURL, reason in
            self?.saveForcedResumeCheckpoint(
                bookID: bookID,
                trackID: trackID,
                bookTime: bookTime,
                folderURL: folderURL,
                reason: reason,
                synchronous: true)
        }
        playerLoadingCoordinator.onSavedPlaybackProgress = { [weak self] in
            guard self?.state.pendingBookTimeSeekSuppressesProgressPush != true else {
                return
            }
            self?.maybePushABSProgress(force: true)
        }
        playerLoadingCoordinator.onPlaybackQueueMutation = { [weak self] in
            guard let self, self.narrationPlaybackState.hasSession else { return }
            self.refreshNarrationBufferStatus()
        }

        // Wire PlaybackController coordination closures.
        playbackController.coordinator_seekBackwardDuration = { [weak self] in
            Double(
                self?.settingsManager?.seekBackwardDuration
                    ?? SettingsManager.Defaults.seekBackwardDuration)
        }
        playbackController.coordinator_seekForwardDuration = { [weak self] in
            Double(
                self?.settingsManager?.seekForwardDuration
                    ?? SettingsManager.Defaults.seekForwardDuration)
        }

        playbackController.coordinator_smartRewind = { [weak self] pausedDuration in
            self?.smartRewindAmount(for: pausedDuration) ?? 0
        }
        playbackController.coordinator_jumpToChapterStartForHours = { [weak self] pausedDuration in
            self?.shouldJumpToChapterStartForHoursLevel(pausedDuration: pausedDuration) ?? false
        }
        playbackController.coordinator_loadTrack = { [weak self] index, autoplay in
            self?.playerLoadingCoordinator.prepareToPlay(index: index, autoplay: autoplay)
        }
        playbackController.coordinator_pauseRequested = { [weak self] in
            self?.playerLoadingCoordinator.suppressAutoplay()
        }
        playbackController.coordinator_persistAndSync = { [weak self] isPaused in
            self?.updateNowPlayingInfo(isPaused: isPaused)
            self?.syncToWatch()
            if let folder = self?.bookIdentityURL?.absoluteString {
                self?.persistence.savePauseTimestamp(self?.state.pauseTimestamp, for: folder)
            }
        }
        playbackController.coordinator_checkVoiceMemo = { [weak self] at, prev in
            self?.checkVoiceMemoTrigger(at: at, previousSeconds: prev)
        }
        playbackController.coordinator_seekCompleted = { [weak self] isManual in
            guard let self else { return }
            if !isManual {
                self.updateCurrentChapterFromPlayerTime()
            }
            self.updateNowPlayingInfo(isPaused: !self.isPlaying)
            self.sessionRecorder?.yield(
                .seeked(toPosition: self.audioEngine.currentTime, at: Date()))
            self.handleSeekCompletedForResumeCheckpoint()
        }
        playbackController.coordinator_persistSpeed = { [weak self] key, speed in
            self?.persistence.saveSpeed(
                for: key, speed: speed, folderURL: self?.persistenceFolderURL)
            self?.sessionRecorder?.yield(.speedChanged(newSpeed: Double(speed), at: Date()))
        }
        playbackController.coordinator_persistLoopMode = { [weak self] key, mode in
            self?.persistence.saveLoopMode(
                for: key, loopMode: mode, folderURL: self?.persistenceFolderURL)
        }
        playbackController.coordinator_canBookmarkLoop = { [weak self] in
            self?.canBookmarkLoop ?? false
        }
        playbackController.coordinator_refreshProgress = { [weak self] in
            self?.updateProgressFromPlayer()
            if let self, self.audioEngine.currentTime.isFinite {
                self.sessionRecorder?.yield(
                    .progressTick(position: self.audioEngine.currentTime, at: Date()))
            }
        }
        playbackController.coordinator_enabledBookmarks = { [weak self] in
            self?.enabledCurrentTrackBookmarks ?? []
        }
        playbackController.coordinator_jumpToBookmark = { [weak self] bookmark in
            self?.jumpToBookmark(bookmark)
        }
        playbackController.coordinator_refreshArtwork = { [weak self] at, force in
            self?.artworkCoordinator.updateCurrentDisplayArtwork(at: at, force: force)
        }
        playbackController.coordinator_endBackgroundTask = { [weak self] in
            self?.endBackgroundTask()
        }
        playbackController.coordinator_saveProgress = { [weak self] folder, trackId, time in
            guard let self, self.canSaveABSCheckpoint else { return }
            let bookTime = self.state.bookTime(forCurrentTrackOffset: time)
            self.saveForcedResumeCheckpoint(
                bookID: folder,
                trackID: trackId,
                bookTime: bookTime,
                folderURL: self.persistenceFolderURL,
                reason: .pause,
                synchronous: true)
            // C-3a: pause() sets isPlaying = false before saving, so force the push
            // (gated by C-4a's canSaveABSCheckpoint / canPushABSPosition guards).
            self.maybePushABSProgress(force: true)
        }
        playbackController.coordinator_stopSecurityScope = { [weak self] in
            self?.resumeCheckpointWriter.flush()
            self?.stopCurrentFileSecurityScopeIfNeeded()
        }
        playbackController.coordinator_handleChapterEndSleepTimer = { [weak self] in
            guard let self else { return false }
            if case .endOfChapter = self.sleepTimerMode {
                self.sleepTimerManager.evaluateAtChapterEnd()
                return true
            }
            return false
        }
        playbackController.coordinator_currentTrackBookmarks = { [weak self] in
            self?.currentTrackBookmarks ?? []
        }
        playbackController.coordinator_isRewindEnabled = { [weak self] in
            self?.settingsManager?.isRewindEnabled ?? SettingsManager.Defaults.isRewindEnabled
        }
        playbackController.coordinator_configureAudioSession = { [weak self] in
            self?.configureAudioSessionIfNeeded()
        }
        playbackController.coordinator_startSecurityScope = { [weak self] in
            self?.startSelectionSecurityScopeIfNeeded()
            self?.startCurrentFileSecurityScopeIfNeeded()
        }
        playbackController.coordinator_playStateChanged = { [weak self] change in
            guard let self else { return }
            if change == .playing {
                self.startPlaybackSessionLogging()
                self.sessionRecorder?.yield(
                    .opened(
                        audiobookID: self.bookIdentityURL?.absoluteString ?? "unknown",
                        trackID: self.state.tracks.indices.contains(self.state.currentIndex)
                            ? self.state.tracks[self.state.currentIndex].id : nil,
                        position: self.audioEngine.currentTime,
                        speed: Double(self.playbackController.speed),
                        source: "user",
                        at: Date()
                    ))
                if self.settingsManager?.continuousAutoAlignmentEnabled == true {
                    self.continuousAlignmentService?.start()
                }
            } else {
                self.endPlaybackSessionLogging()
                self.sessionRecorder?.yield(
                    .closed(position: self.audioEngine.currentTime, at: Date()))
                self.continuousAlignmentService?.stop()
            }

            guard self.narrationPlaybackState.hasSession else { return }
            switch change {
            case .loading:
                self.narrationPlaybackState.transitionPlayback(
                    to: .loading(
                        chapterDisplayNumber: self.currentNarrationChapterDisplayNumber),
                    event: .init(
                        category: .playback, severity: .info,
                        message: String(localized: "Loading narration audio"),
                        developerMessage: "playback audio loading"))
            case .playing:
                self.narrationPlaybackState.transitionPlayback(
                    to: .playing(
                        chapterDisplayNumber: self.currentNarrationChapterDisplayNumber),
                    event: self.playbackEvent("Playing", severity: .notice))
            case .paused:
                self.narrationPlaybackState.transitionPlayback(
                    to: .paused(
                        chapterDisplayNumber: self.currentNarrationChapterDisplayNumber),
                    event: self.playbackEvent("Paused", severity: .notice))
            case .waitingForNarration:
                self.narrationPlaybackState.transitionPlayback(
                    to: .waitingForRender(
                        chapterDisplayNumber: self.currentRenderingChapterDisplayNumber),
                    event: self.playbackEvent(
                        "Waiting for rendered narration", severity: .warning))
            case .reachedNaturalEnd:
                self.narrationPlaybackState.transitionPlayback(
                    to: .completed,
                    event: self.playbackEvent(
                        "Narration playback complete", severity: .notice))
            case .failed(let privateDetail):
                let message = String(localized: "Unable to load narration audio")
                self.narrationPlaybackState.transitionPlayback(
                    to: .failed(message: message),
                    event: .init(
                        category: .error, severity: .error,
                        message: message,
                        developerMessage: "playback audio load failed",
                        privateDetail: privateDetail))
            }
            self.publishNarrationStatusToNowPlaying()
        }
        playlistManager.coordinator_postResetRefresh = { [weak self] in
            self?.updateCurrentChapterFromPlayerTime()
        }

        // MARK: - CarPlay notification observers

        let bookmarkObs = NotificationCenter.default.addObserver(
            forName: .carPlayAddBookmark,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // queue: .main runs this on the main thread, so assumeIsolated lets
            // us call the @MainActor method synchronously (CODE_AUDIT.md §3.1).
            MainActor.assumeIsolated { _ = self?.addBookmarkAtCurrentTime() }
        }

        let voiceMemoObs = NotificationCenter.default.addObserver(
            forName: .carPlayVoiceMemo,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            #if canImport(UIKit)
                MainActor.assumeIsolated { self?.carPlayStartVoiceMemo() }
            #else
                // CarPlay is iOS-only; this observer never fires on macOS.
                os_log("CarPlay voice memo requested — CarPlay not available on this platform")
            #endif
        }

        let markPassageObs = NotificationCenter.default.addObserver(
            forName: .carPlayMarkPassage,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.markPassageAtCurrentTime() }
        }

        carPlayNotificationObservers = [bookmarkObs, voiceMemoObs, markPassageObs]
    }

    /// Delegates to `WatchSyncManager.syncToWatch(reason:)`. Defaults to
    /// `.significant`; only high-frequency callers (progress / sleep-timer ticks)
    /// pass `.progress` to stay live-only and avoid churning the durable context.
    func syncToWatch(reason: WatchSyncManager.SyncReason = .significant) {
        watchSyncManager.syncToWatch(reason: reason)
        // Mirror the same snapshot into the App Group so the iOS widget + Control
        // Center toggle stay in sync. Only on `.significant` (play/pause, track,
        // speed, loop, load): progress ticks would hammer the defaults + widget
        // reloads, and the widget's own 60s timeline already covers the ring.
        if reason == .significant {
            widgetStatePublisher.publish(
                context: watchStateContext(), thumbnailData: state.watchThumbnailData)
        }
        // The "Bookmark this in Echo" Siri / App Intent needs the live PER-TRACK
        // position, so publish it on every sync (reload-free) — a position only
        // refreshed on `.significant` would be minutes stale mid-chapter and
        // mis-place the bookmark.
        widgetStatePublisher.publishPlaybackPosition(currentWidgetPlaybackState())
    }

    /// Snapshot of the live per-track playback position for the widget / Siri
    /// bookmark intent, or `nil` when no book is loaded (which clears the keys).
    /// `currentPlaybackTime` (`audioEngine.currentTime`) is the per-track offset
    /// `Bookmark.timestamp` stores — the same value the in-app
    /// `addBookmarkAtCurrentTime()` records, never the cumulative book time.
    private func currentWidgetPlaybackState() -> WidgetPlaybackState? {
        guard audioEngine.isItemLoaded,
            currentPlaybackTime.isFinite,
            let folderKey = bookIdentityURL?.absoluteString,
            tracks.indices.contains(currentIndex)
        else { return nil }
        return WidgetPlaybackState(
            folderKey: folderKey,
            trackId: tracks[currentIndex].id,
            perTrackTime: currentPlaybackTime)
    }

    /// Persists the current playback progress and pause timestamp.
    /// Called when the app enters the background to prevent data loss.
    func persistCurrentState() {
        if audioEngine.isItemLoaded, canSaveABSCheckpoint,
            let bookURL = state.activeBookURL,
            state.tracks.indices.contains(state.currentIndex)
        {
            saveForcedResumeCheckpoint(
                bookID: bookURL.absoluteString,
                trackID: state.tracks[state.currentIndex].id,
                bookTime: cumulativePlaybackTime,
                folderURL: state.persistenceFolderURL,
                reason: .background,
                synchronous: true)
            persistence.savePauseTimestamp(state.pauseTimestamp, for: bookURL.absoluteString)
            pushABSProgressInBackground()
        }
    }

    deinit {
        // Synchronous teardown on the MainActor instead of a fire-and-forget Task.
        // PlayerModel is @MainActor, so the deinit runs on the main actor.
        MainActor.assumeIsolated {
            // Remove CarPlay notification observers to prevent stale callbacks.
            carPlayNotificationObservers.forEach {
                NotificationCenter.default.removeObserver($0)
            }
            carPlayNotificationObservers.removeAll()

            sessionRecorder?.yield(.closed(position: nil, at: Date()))
            audioEngine.cleanup()
            bookmarkStore.stopVoiceMemo()
            if let pauseBackgroundTask {
                DatabaseLifecycleCoordinator.shared.endOperation(pauseBackgroundTask)
            }
            for service in absServiceCacheByServerID.values {
                service.invalidate()
            }
            absServiceCacheByServerID.removeAll()
            absService?.invalidate()
            absService = nil
            stopAllSecurityScope()
            // Stop the opt-in continuous-alignment service: its 15s repeating
            // timer and WhisperKit task would otherwise keep running untethered
            // after PlayerModel is torn down (CODE_AUDIT.md §3.3).
            continuousAlignmentService?.stop()
            continuousAlignmentService = nil

            // Cancel scrub / snippet tasks so they do not outlive the model.
            joystickScrubTask?.cancel()
            joystickScrubTask = nil
            snippetPlaybackTask?.cancel()
            snippetPlaybackTask = nil
        }
    }

    // MARK: Folder + track loading

    /// Reorders tracks within the playlist and persists the new order.
    /// - Parameters:
    ///   - source: The indices of tracks to move.
    ///   - destination: The index to insert the tracks at.
    func moveTracks(from source: IndexSet, to destination: Int) {
        playlistManager.moveTracks(from: source, to: destination)
    }

    func moveChapters(from source: IndexSet, to destination: Int) {
        playlistManager.moveChapters(from: source, to: destination)
    }

    func toggleTrackEnabled(at index: Int) {
        playlistManager.toggleTrackEnabled(at: index)
    }

    func toggleChapterEnabled(at index: Int) {
        playlistManager.toggleChapterEnabled(at: index)
    }

    func resetPlaylist() {
        playlistManager.resetPlaylist()
    }

    /// Loads a folder or single audio file as the active playlist. If the URL is a
    /// directory, all supported audio files are enumerated and sorted; if a single
    /// file, it becomes the sole track. Stops any current playback first.
    /// - Parameters:
    ///   - url: The folder or file URL to load.
    ///   - autoplay: Whether to automatically begin playback after loading. Defaults to `true`.
    func loadFolder(_ url: URL, autoplay: Bool = true, persistBookmark: Bool = true) {
        if audioEngine.isItemLoaded {
            maybePushABSProgress(force: true)
        }
        // Stop narrating the previous book before its tracks are replaced, so a
        // stale render can't append chapters onto the newly loaded book, and
        // clear its narration playback state so the new book starts fresh.
        let hadActiveNarrationWork = hasActiveNarrationWork
        narrationRenderTask?.cancel()
        narrationRenderTask = nil
        replaceNarrationOperation()
        if hadActiveNarrationWork {
            narrationPlaybackState.transitionRender(
                to: .cancelled,
                event: .init(
                    category: .render,
                    severity: .notice,
                    message: String(
                        localized: "Narration cancelled because the active book changed"),
                    developerMessage: "render cancelled active book changed"))
        }
        state.narrationRenderInFlight = false
        state.awaitingNarrationChapter = false
        state.narrationDefaultVoice = nil
        state.narrationVoiceOverrideCount = 0
        narrationExpectedFileNamesByChapter = [:]
        narrationPlaybackState.reset()
        playerLoadingCoordinator.loadFolder(
            url, autoplay: autoplay, persistBookmark: persistBookmark)
    }

    /// Opens a book resolved from the Library. A root-backed child book cannot be
    /// independently bookmarked, so the root scope stays held while the player
    /// loads the child and the per-book bookmark save is skipped. Switches to the
    /// Now Playing tab so the loaded book is actually visible — otherwise the book
    /// loads behind the still-showing Library shelf and the tap looks inert.
    func openLibraryBook(_ target: LibraryOpenTarget) {
        if let root = target.scopedRoot {
            securityScope.startLibraryRoot(url: root)
        } else {
            securityScope.stopLibraryRoot()
        }
        persistence.saveLastLibraryBook(id: target.url.absoluteString)
        let openingURL =
            BookPreferencesService.reopenDocumentURL(for: target.url) ?? target.url
        loadFolder(openingURL, autoplay: false, persistBookmark: false)
        nowPlayingRootRequestID = UUID()
        selectedTab = .nowPlaying
    }

    /// Validating entry point used by the Library shelf. Verifies sandbox
    /// readability before mutating player state or switching to Now Playing so
    /// an unscoped book surfaces an actionable permission alert instead of a
    /// silent, unplayable Play button.
    func openLibraryBookOrThrow(
        _ target: LibraryOpenTarget,
        isReadable: (URL) -> Bool = { FileManager.default.isReadableFile(atPath: $0.path) },
        isUbiquitous: (URL) -> Bool = { url in
            (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) ?? false
        },
        startScope: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopScope: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) throws {
        let openingURL =
            BookPreferencesService.reopenDocumentURL(for: target.url) ?? target.url
        let scopeURL = target.scopedRoot ?? openingURL
        let startedProbe = startScope(scopeURL)
        defer { if startedProbe { stopScope(scopeURL) } }

        if !isUbiquitous(openingURL) && !isReadable(openingURL) {
            if target.scopedRoot == nil && !startedProbe {
                throw LibraryBookOpenError.permissionDenied(openingURL)
            }
            if !FileManager.default.fileExists(atPath: openingURL.path) {
                throw LibraryBookOpenError.missing(openingURL)
            }
            throw LibraryBookOpenError.unreadable(openingURL)
        }
        openLibraryBook(target)
    }

    func registerLibraryRoot(url: URL) async {
        guard let db = databaseService else { return }
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isDirectory else { return }

        let service = LibraryService(db: db)
        do {
            let root = try service.registerRoot(url: url)
            _ = try await service.rescan(
                root: root,
                readMetadata: { await LibraryScanner.readMetadata(for: $0) },
                coversDir: FileLocations.libraryCoversDirectory)
        } catch {
            Logger(category: "LibraryRegistration")
                .error("registerLibraryRoot failed: \(error.localizedDescription)")
        }
    }

    /// Restores the last selected folder or file from a security-scoped bookmark,

    /// Re-ingests timeline items for the current audiobook, reloading EPUB blocks
    /// and anchors from the database. Call after EPUB import or anchor changes.
    func reingestTimelineFromEPUB() async {
        guard let audiobookID = bookIdentityURL?.absoluteString else { return }
        let audioURL: URL = {
            if state.tracks.indices.contains(currentIndex) {
                return state.tracks[currentIndex].url
            }
            return folderURL ?? URL(fileURLWithPath: "/")
        }()
        await timelinePersistence.reingestTimelineFromEPUB(
            audiobookID: audiobookID,
            audioURL: audioURL,
            chapters: state.chapters,
            transcription: state.transcription,
            enhancedTranscription: state.enhancedTranscription,
            folderURL: folderURL
        )
    }

    /// Restores the last selected folder or file from a security-scoped bookmark,
    /// loading it without autoplay.
    func restoreLastSelectionIfPossible() {
        let interval = Signposts.begin(Signposts.launch, "Launch.RestoreSelection")
        defer { interval.end() }
        #if DEBUG && targetEnvironment(simulator)
            if let forcedSampleURL = MockMediaProvider.forcedSampleMediaURL() {
                loadFolder(forcedSampleURL, autoplay: false)
                return
            }
        #endif

        switch persistence.restoreBookmarkResult() {
        case .restored(let url):
            loadFolder(url, autoplay: false)
        case .missing:
            showingMissingBookWarning = true
        case .none:
            if !restoreLastLibraryBookIfPossible() {
                #if DEBUG && targetEnvironment(simulator)
                    if let sampleURL = MockMediaProvider.sampleMediaURL() {
                        loadFolder(sampleURL, autoplay: false)
                    }
                #endif
            }
        }
    }

    @discardableResult
    private func restoreLastLibraryBookIfPossible() -> Bool {
        guard let bookID = persistence.lastLibraryBookID(),
            let db = databaseService,
            let book = try? AudiobookDAO(db: db.writer).get(bookID),
            let target = try? LibraryService(db: db).urlForOpening(book)
        else { return false }
        openLibraryBook(target)
        return true
    }

    /// Sets up or tears down the continuous alignment service.
    func configureContinuousAlignment() {
        guard let db = databaseService?.writer,
            let audiobookID = bookIdentityURL?.absoluteString
        else {
            continuousAlignmentService?.stop()
            continuousAlignmentService = nil
            return
        }
        if continuousAlignmentService == nil {
            continuousAlignmentService = ContinuousAlignmentService(
                audioEngine: audioEngine, db: db, audiobookID: audiobookID)
        }

        if isPlaying && settingsManager?.continuousAutoAlignmentEnabled == true {
            continuousAlignmentService?.start()
        } else {
            continuousAlignmentService?.stop()
        }
    }

    func handleDeepLink(_ deepLink: PlayerDeepLink) {
        guard
            let action = deepLinkHandler.handle(
                deepLink, isItemLoaded: audioEngine.isItemLoaded, isPlaying: isPlaying)
        else { return }
        switch action {
        case .play:
            play()
        case .seek(let time):
            seek(toSeconds: time)
        case .queueSeek:
            break
        case .navigate(let tab):
            selectedTab = tab
        case .showFocusGuide:
            selectedTab = .nowPlaying
            showingHelp = true
        case .navigateToSettings:
            selectedTab = .nowPlaying
            pendingNavigationDestination = .settingsAppearance
        case .navigateToAppearance:
            selectedTab = .nowPlaying
            pendingNavigationDestination = .settingsAppearance
        case .navigateToAudioSettings:
            selectedTab = .nowPlaying
            pendingNavigationDestination = .settingsAudio
        case .navigateToChapter(let index):
            selectedTab = .read
            pendingNavigationDestination = .chapter(index)
        case .navigateToBookmark:
            selectedTab = .read
        // Bookmarks are visible in the Read & Study feed.
        }
    }

    // MARK: Playback controls

    private func smartRewindAmount(for pausedDuration: TimeInterval) -> Double {
        let settings = settingsManager

        let policy = SmartRewindPolicy(
            secondsThreshold: settings?.rewindPauseSecondsThreshold
                ?? SettingsManager.Defaults.rewindPauseSecondsThreshold,
            secondsAmount: settings?.rewindAmountAfterSeconds
                ?? SettingsManager.Defaults.rewindAmountAfterSeconds,
            minutesThreshold: settings?.rewindPauseMinutesThreshold
                ?? SettingsManager.Defaults.rewindPauseMinutesThreshold,
            minutesAmount: settings?.rewindAmountAfterMinutes
                ?? SettingsManager.Defaults.rewindAmountAfterMinutes,
            hoursThreshold: settings?.rewindPauseHoursThreshold
                ?? SettingsManager.Defaults.rewindPauseHoursThreshold,
            hoursAmount: settings?.rewindAmountAfterHours
                ?? SettingsManager.Defaults.rewindAmountAfterHours
        )
        var rewindAmount = policy.rewindAmount(forPausedDuration: pausedDuration)

        // Backward compatibility with previous single-level rewind settings.
        if rewindAmount == 0 {
            let defaults = UserDefaults.standard
            let legacyThreshold = defaults.integer(forKey: "rewindPauseDuration")
            let legacyAmount = defaults.integer(forKey: "rewindAmount")
            if legacyThreshold > 0, pausedDuration >= Double(legacyThreshold) {
                rewindAmount = legacyAmount
            }
        }

        return Double(rewindAmount)
    }

    private func shouldJumpToChapterStartForHoursLevel(pausedDuration: TimeInterval) -> Bool {
        let settings = settingsManager
        let hoursThreshold =
            settings?.rewindPauseHoursThreshold
            ?? SettingsManager.Defaults.rewindPauseHoursThreshold
        let hoursToChapterStart =
            settings?.rewindHoursToChapterStart
            ?? SettingsManager.Defaults.rewindHoursToChapterStart
        return hoursToChapterStart && pausedDuration >= Double(hoursThreshold * 3600)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        playerLoadingCoordinator.allowAutoplay()
        // For narration-only books (EPUB with no audio tracks), pressing Play
        // should start narration instead of no-op'ing (§8.1).
        if state.tracks.isEmpty, hasEPUB, !hasActiveNarrationWork {
            let voiceID = settingsManager?.narrationVoiceID ?? ""
            let voice =
                voiceID.isEmpty
                ? VoiceCatalog.default
                : VoiceCatalog.voice(for: VoiceID(voiceID)) ?? VoiceCatalog.default
            startNarrationPlayback(voice: voice)
            return
        }
        playbackController.play()
    }

    func pause() {
        startPauseBackgroundTask()
        playbackController.pause()
    }

    private func startPauseBackgroundTask() {
        guard pauseBackgroundTask == nil || pauseBackgroundTask?.isCancelled == true else { return }
        pauseBackgroundTask = try? DatabaseLifecycleCoordinator.shared.beginOperation(name: "playback pause")
    }

    private func endBackgroundTask() {
        guard let token = pauseBackgroundTask else { return }
        DatabaseLifecycleCoordinator.shared.endOperation(token)
        pauseBackgroundTask = nil
    }

    func nextTrack() {
        playbackController.nextTrack()
    }

    func previousTrackOrRestart() {
        playbackController.previousTrackOrRestart()
    }

    func nextChapter() {
        playbackController.nextChapter()
    }

    func previousChapterOrRestart() {
        playbackController.previousChapterOrRestart()
    }

    func nextSection() {
        playbackController.nextSection()
    }

    func previousSectionOrRestart() {
        playbackController.previousSectionOrRestart()
    }

    private var enabledCurrentTrackBookmarks: [Bookmark] {
        currentTrackBookmarks.filter { $0.isEnabled && $0.timestamp.isFinite }
    }

    @discardableResult
    func skipBackwardNavigation() -> Bool {
        playbackController.skipBackwardNavigation()
    }

    @discardableResult
    func skipForwardNavigation() -> Bool {
        playbackController.skipForwardNavigation()
    }

    @discardableResult
    func skipBackward30() -> Bool {
        playbackController.skipBackward30()
    }

    @discardableResult
    func skipForward30() -> Bool {
        playbackController.skipForward30()
    }

    func seek(toSeconds targetSeconds: Double) {
        playbackController.seek(toSeconds: targetSeconds)
    }

    func seek(toFraction fraction: Double) {
        playbackController.seek(toFraction: fraction)
    }

    // MARK: - Joystick scrubbing & snippet playback (used by ManualAlignmentSheet)

    /// Starts a recurring 0.1 s joystick-scrub timer. The closure is called on
    /// each tick with the model's current playback time. The view uses this to
    /// compute scrub deltas from its `joystickValue` State.
    func startJoystickScrubbing(onTick: @escaping (TimeInterval) -> Void) {
        stopJoystickScrubbing()
        joystickScrubTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
                guard let self else { return }
                onTick(self.currentPlaybackTime)
            }
        }
    }

    /// Cancels the joystick scrub task.
    func stopJoystickScrubbing() {
        joystickScrubTask?.cancel()
        joystickScrubTask = nil
    }

    /// Starts a recurring 0.4 s snippet playback timer that plays brief 0.2 s
    /// audio clips at the position returned by `timeProvider`. The view supplies
    /// `timeProvider` to forward the current scrubbed time.
    func startSnippetPlayback(timeProvider: @escaping () -> TimeInterval) {
        stopSnippetPlayback()
        snippetPlaybackTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                if Task.isCancelled { return }
                // nil self means the model was deallocated → terminate the loop
                // (matching startJoystickScrubbing); the not-playing/invalid-index
                // cases are transient, so keep polling.
                guard let self else { return }
                guard !self.isPlaying else { continue }
                guard self.tracks.indices.contains(self.currentIndex) else { continue }
                let currentScrubTime = timeProvider()
                let url = self.tracks[self.currentIndex].url
                let duration = self.durationSeconds ?? .infinity
                let start = min(currentScrubTime, max(0, duration - 0.2))
                self.snippetPlayer.play(url: url, startTime: start, endTime: start + 0.2)
            }
        }
    }

    /// Cancels the snippet playback task.
    func stopSnippetPlayback() {
        snippetPlaybackTask?.cancel()
        snippetPlaybackTask = nil
    }

    func setSpeed(_ newSpeed: Float) {
        playbackController.setSpeed(newSpeed)
    }

    func setVolumeBoost(enabled: Bool) {
        isVolumeBoostEnabled = enabled
    }

    func setLoopMode(_ mode: LoopMode) {
        playbackController.setLoopMode(mode)
    }

    func cycleLoopMode() {
        playbackController.cycleLoopMode()
    }

    // MARK: - Sleep Timer

    func setSleepTimer(_ mode: SleepTimerMode) {
        sleepTimerManager.setTimer(mode)
        syncToWatch()
    }

    func cancelSleepTimer() {
        sleepTimerManager.cancel()
        syncToWatch()
    }

    func toggleSleepTimer() {
        let presets = [15, 30, 45, 60]
        switch sleepTimerMode {
        case .off:
            setSleepTimer(.minutes(presets[0]))
        case .minutes(let m) where m == presets[0]:
            setSleepTimer(.minutes(presets[1]))
        case .minutes(let m) where m == presets[1]:
            setSleepTimer(.minutes(presets[2]))
        case .minutes(let m) where m == presets[2]:
            setSleepTimer(.minutes(presets[3]))
        case .minutes(let m) where m == presets[3]:
            setSleepTimer(.endOfChapter)
        case .minutes:
            setSleepTimer(.minutes(presets[0]))
        case .endOfChapter:
            cancelSleepTimer()
        }
    }

    func stop() {
        playerLoadingCoordinator.suppressAutoplay()
        if narrationPlaybackState.hasSession {
            state.awaitingNarrationChapter = false
        }
        playbackController.stop()
        if narrationPlaybackState.hasSession {
            let chapterSuffix =
                currentNarrationChapterDisplayNumber.map {
                    " chapter=\($0)"
                } ?? ""
            narrationPlaybackState.transitionPlayback(
                to: .stopped,
                event: .init(
                    category: .playback,
                    severity: .notice,
                    message: String(localized: "Narration playback stopped"),
                    developerMessage: "playback stopped\(chapterSuffix)"))
            publishNarrationStatusToNowPlaying()
        }
        // stop() doesn't flow through the play/pause persistAndSync path, so
        // without this the iOS widget + Control Center toggle stay stuck on the
        // last "playing" snapshot. Publish the stopped state explicitly.
        syncToWatch()
    }

    private func configureAudioSessionIfNeeded() {
        audioEngine.configureAudioSession()
    }

    // MARK: Security-scoped resource handling

    private func startSelectionSecurityScopeIfNeeded() {
        guard let url = folderURL else { return }
        securityScope.startSelection(url: url)
    }

    private func stopSelectionSecurityScopeIfNeeded() {
        securityScope.stopSelection()
    }

    private func startCurrentFileSecurityScopeIfNeeded() {
        guard state.tracks.indices.contains(currentIndex) else { return }
        securityScope.startFile(url: state.tracks[currentIndex].url)
    }

    private func startCurrentFileSecurityScopeForURL(_ url: URL) {
        securityScope.startFile(url: url)
    }

    private func stopCurrentFileSecurityScopeIfNeeded() {
        securityScope.stopFile()
    }

    private func stopAllSecurityScope() {
        securityScope.stopAll()
    }

    // MARK: Now Playing + Remote controls (Apple Watch / Control Center)

    private func configureRemoteCommandsIfNeeded() {
        nowPlayingController.configureRemoteCommands(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            togglePlayPause: { [weak self] in self?.togglePlayPause() },
            nextTrack: { [weak self] in
                guard let self else { return }
                if self.consumeRemoteSkipAsCheckpointGrade(.good) { return }
                self.skipForwardNavigation()
            },
            skipBackward: { [weak self] in
                guard let self else { return }
                if self.consumeRemoteSkipAsCheckpointGrade(.again) { return }
                self.skipBackward30()
            },
            skipForward: { [weak self] in
                guard let self else { return }
                if self.consumeRemoteSkipAsCheckpointGrade(.good) { return }
                self.skipForward30()
            },
            previousTrack: { [weak self] in
                guard let self else { return }
                if self.consumeRemoteSkipAsCheckpointGrade(.again) { return }
                self.skipBackwardNavigation()
            },
            seek: { [weak self] position in
                self?.playbackController.seekFromRemoteCommand(positionTime: position)
            },
            skipBackwardInterval: settingsManager?.seekBackwardDuration
                ?? SettingsManager.Defaults.seekBackwardDuration,
            skipForwardInterval: settingsManager?.seekForwardDuration
                ?? SettingsManager.Defaults.seekForwardDuration
        )
    }

    func updateNowPlayingElapsedTime() {
        progressPresenter.updateElapsedTime()
    }

    func updateNowPlayingInfo(isPaused: Bool) {
        progressPresenter.updateNowPlayingInfo(isPaused: isPaused)
    }

    func updateProgressFromPlayer() {
        progressPresenter.updateProgress()
    }

    private func loadDurationForNowPlaying() async {
        await chapterLoadingCoordinator.loadDurationForNowPlaying()
    }

    private func loadChaptersForCurrentItem() async {
        await chapterLoadingCoordinator.loadChaptersForCurrentItem()
    }

    func updateCurrentChapterFromPlayerTime() {
        chapterLoadingCoordinator.updateCurrentChapterFromPlayerTime()
    }

    // MARK: Audio Source Switching

    /// Configures the AVAudioSession for voice memo overlay playback.
    /// Called by BookmarkStore via `onSwitchToVoiceMemo` callback.
    private func prepareAudioForVoiceMemo() {
        audioEngine.pause()
        updateNowPlayingInfo(isPaused: true)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playback, mode: .spokenAudio,
            options: [.interruptSpokenAudioAndMixWithOthers, .duckOthers])
        try? session.setActive(true)
    }

    /// Restores the AVAudioSession for main player playback.
    /// Called by BookmarkStore via `onSwitchToMainPlayer` callback.
    private func resumeAudioForMainPlayer() {
        bookmarkStore.stopVoiceMemo()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    /// Stops the currently playing voice memo overlay and resumes main playback.
    func stopVoiceMemo() {
        bookmarkStore.stopVoiceMemo()
        resumeAudioForMainPlayer()
        // Resume only if the book was playing when the memo took over.
        // `prepareAudioForVoiceMemo()` pauses the engine without touching
        // `state.isPlaying`, so that flag still carries the pre-memo truth.
        // Resuming unconditionally restarted a paused book the listener never
        // asked to resume, and published rate = speed over it — leaving the
        // system Now Playing card showing a pause button while Echo's own UI
        // (which reads `isPlaying`) still showed play. Mirrors the guards in
        // `bookmarkStore.onSwitchToMainPlayer` and `snippetPlayer.onPlaybackDidEnd`.
        guard isPlaying else {
            updateNowPlayingInfo(isPaused: true)
            return
        }
        audioEngine.playImmediately(atRate: speed)
        playbackController.applySpeedToCurrentItem()
        updateNowPlayingInfo(isPaused: false)
    }

    /// Called from the CarPlay voice-memo notification.  Creates a bookmark at the
    /// current playback position and starts an audio recording.  Pauses playback so
    /// the microphone can capture the driver's note without bleed from the audiobook.
    /// The recording can be stopped / saved later through the bookmark editing UI.
    /// Guarded by `canImport(UIKit)` because `VoiceMemoRecorder` is defined inside
    /// that same conditional in Bookmarks.swift (CarPlay is iOS-only, so this code
    /// path is never reached on macOS).
    #if canImport(UIKit)
        func carPlayStartVoiceMemo() {
            addBookmarkAtCurrentTime()

            guard let dir = folderURL else {
                os_log("CarPlay voice memo: no audiobook folder — recording skipped")
                return
            }

            pause()

            do {
                let r = VoiceMemoRecorder(destinationDirectory: dir)
                try r.start()
                carPlayVoiceMemoRecorder = r
            } catch {
                os_log(
                    .error, "CarPlay voice memo recording failed: %{public}@",
                    error.localizedDescription)
            }
        }
    #endif

    /// Delegates to BookmarkStore to detect and fire inline voice memo triggers.
    func checkVoiceMemoTrigger(at currentSeconds: Double, previousSeconds: Double?) {
        let trackId =
            state.tracks.indices.contains(currentIndex) ? state.tracks[currentIndex].id : nil
        if let memoURL = bookmarkStore.checkVoiceMemoTrigger(
            at: currentSeconds,
            previousSeconds: previousSeconds,
            isPlaying: isPlaying,
            isManualSeeking: isManualSeeking,
            loopMode: loopMode,
            playBookmarksInline: resolvedPlayBookmarksInline,
            trackId: trackId,
            folderURL: folderURL,
            lastTriggeredBookmarkID: &lastTriggeredBookmarkID,
            lastTriggeredAtPlayerSecond: &lastTriggeredAtPlayerSecond
        ) {
            bookmarkStore.startVoiceMemoPlayback(url: memoURL)
        }
    }

    private func persistSelection(url: URL) {
        // Refresh security scope for the new selection.
        securityScope.stopSelection()
        securityScope.startSelection(url: url)

        // Save security-scoped bookmark so it restores after relaunch.
        showingBookmarkPersistenceWarning = !persistence.saveBookmark(url: url)

        // Also save a per-book security-scoped bookmark in the Keychain so
        // reopening this standalone book later from the Library page retains
        // sandbox access even after switching books or rebooting.
        if let bookID = bookIdentityURL?.absoluteString {
            LibraryAccess.saveBookBookmark(for: url, bookID: bookID)
        }
        if url.absoluteString != bookIdentityURL?.absoluteString {
            LibraryAccess.saveBookBookmark(for: url, bookID: url.absoluteString)
        }
    }
}
