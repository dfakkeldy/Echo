// SPDX-License-Identifier: GPL-3.0-or-later
//
//  Echo_macOSApp.swift
//  Echo macOS
//
//  Native macOS entry point for the Echo AudioBooks Mac app.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct Echo_macOSApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var player: MacPlayerModel
    /// Shared user-preferences store. macOS had no SettingsManager instance
    /// before the Settings scene existed; this is the single source of truth
    /// injected into the main window, the Settings scene, and the batch service
    /// (which reads the narration-voice preference). Created in `init` so the
    /// same instance can be handed to `MacBatchProcessingService`.
    @State private var settings: SettingsManager
    @State private var transcriptionManager: TranscriptionManager
    @State private var transcriptStore: TranscriptStore
    /// Shared database. When the Release launch cannot open the on-disk library,
    /// this holds a placeholder in-memory store and `databaseOpenFailure` is set
    /// (C-10.10).
    @State private var dbService: DatabaseService
    /// Why the on-disk library did not open at launch. While set, the main
    /// window shows `MacDatabaseOpenErrorView` instead of the library, and the
    /// commands that would write to the placeholder store are disabled.
    @State private var databaseOpenFailure: String?
    @State private var lastOpenToken: UUID = UUID()

    // WS-12: Anki export state
    @State private var showAnkiExport = false
    @State private var showAudioExport = false
    @State private var showVideoExport = false
    @State private var showArticleWorkshop = false

    /// Persistent batch pipeline (import → transcribe → align → word timings).
    /// Survives app restart; the queue lives in the shared database.
    @State private var batchService: MacBatchProcessingService
    @State private var showBatchQueue = false

    @State private var launchInterval: Signposts.Interval?

    init() {
        _launchInterval = State(initialValue: Signposts.begin(Signposts.launch, "Launch.AppInit"))
        // Resolve the shared database once, then hand the same instance to the
        // batch service so both the queue and the rest of the app write through
        // a single `DatabaseService`/writer.
        let player = MacPlayerModel()
        let transcriptionManager = TranscriptionManager()
        let transcriptStore = TranscriptStore()
        let launchDatabase = Self.makeLaunchDatabase()
        let db = launchDatabase.database
        let settings = SettingsManager()
        let batchService = MacBatchProcessingService(dbService: db, settings: settings)
        _player = State(initialValue: player)
        _transcriptionManager = State(initialValue: transcriptionManager)
        _transcriptStore = State(initialValue: transcriptStore)
        _dbService = State(initialValue: db)
        _databaseOpenFailure = State(initialValue: launchDatabase.failureMessage)
        _settings = State(initialValue: settings)
        _batchService = State(initialValue: batchService)
        // The delegate is built by SwiftUI, so it cannot take the player through
        // its initializer. Quit flushes this player's progress (C-10.11).
        MacAppDelegate.player = player
        NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { @MainActor in
                NSApp.setActivationPolicy(.regular)
                MacAppDelegate.scheduleWindowActivationPasses()
            }
        }
    }

    var body: some Scene {
        Window("Echo AudioBooks", id: "main") {
            if let databaseOpenFailure {
                // C-10.10: the on-disk library did not open. Show the error in
                // place of the library, so the launch restore, the batch resume
                // and every capture stay off the placeholder store. The library
                // (and the `.task` wiring below) appears only once a retry works.
                MacDatabaseOpenErrorView(
                    message: databaseOpenFailure,
                    onRetry: { retryDatabaseOpen() },
                    onQuit: { NSApp.terminate(nil) }
                )
                .frame(minWidth: 900, minHeight: 560)
                .background(MacMainWindowActivator())
                .onAppear {
                    launchInterval?.end()
                    launchInterval = nil
                }
            } else {
                MacTriPaneView()
                    .environment(player)
                    .environment(transcriptionManager)
                    .environment(transcriptStore)
                    .environment(dbService)
                    .environment(settings)
                    .environment(batchService)
                    .preferredColorScheme(Self.colorScheme(for: settings.appAppearance))
                    .tint(Self.tintColor(for: settings.themeColor))
                    .customFont(.body, appFont: settings.appFont)
                    .frame(minWidth: 900, minHeight: 560)
                    .background(MacMainWindowActivator())
                    .onAppear {
                        launchInterval?.end()
                        launchInterval = nil
                    }
                    // Restore after the window exists so startup cannot block launch/quit handling.
                    .task {
                        player.restoreLastFileAfterLaunch()
                        MetricKitDiagnosticsController.shared.start()
                        batchService.resumeOnLaunch()
                    }
                    .onChange(of: player.openFileRequestToken) { _, newValue in
                        if newValue != lastOpenToken {
                            lastOpenToken = newValue
                            showOpenPanel()
                        }
                    }
                    // The reader's idle-state "Narrate an EPUB" nudge routes here so
                    // it reuses the same picker as the Batch ▸ "Narrate Documents…" command.
                    .onReceive(NotificationCenter.default.publisher(for: .requestNarrateEPUBs)) {
                        _ in
                        narrateEPUBs()
                    }
                    // The main window's batch-activity strip opens the same sheet
                    // as ⌘⇧B rather than presenting its own copy.
                    .onReceive(NotificationCenter.default.publisher(for: .requestBatchQueue)) { _ in
                        showBatchQueue = true
                    }
                    // WS-12 sheets
                    .sheet(isPresented: $showBatchQueue) {
                        MacBatchQueueView()
                            .environment(batchService)
                            .environment(player)
                    }
                    // Every sheet below must be handed the services it needs
                    // explicitly. A `.sheet` inherits the environment that exists
                    // where its modifier is attached, and these modifiers sit
                    // *outside* the `.environment(...)` writes applied to
                    // MacTriPaneView above — so sheet content sees none of them, and
                    // an environment-observable read inside one traps the moment the
                    // sheet opens. MacSheetEnvironmentInjectionTests enforces this.
                    .sheet(isPresented: $showAnkiExport) {
                        MacAnkiExportView(dbService: dbService)
                    }
                    .sheet(isPresented: $showAudioExport) {
                        if let id = player.audiobookID, let db = player.dbService?.writer {
                            MacAudioExportView(
                                audiobookID: id,
                                bookTitle: player.currentTitle,
                                databaseWriter: db,
                                settings: settings)
                        }
                    }
                    .sheet(isPresented: $showVideoExport) {
                        if let id = player.audiobookID, let db = player.dbService?.writer {
                            MacVideoExportView(
                                audiobookID: id,
                                bookTitle: player.currentTitle,
                                databaseWriter: db,
                                settings: settings)
                        }
                    }
                    .sheet(isPresented: $showArticleWorkshop) {
                        MacArticleWorkshopView(db: dbService, settings: settings)
                    }
            }
        }
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Audiobook…") {
                    player.requestOpenFile()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Connect to Audiobookshelf…") {
                    NotificationCenter.default.post(name: .requestAudiobookshelf, object: nil)
                }

                Divider()

                Button("Export Transcript…") {
                    NotificationCenter.default.post(name: .requestExportTranscript, object: nil)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Button("Export Audiobook (.m4b)…") {
                    showAudioExport = true
                }
                .disabled(player.audiobookID == nil)

                Button(.videoExportMenuTitle) {
                    showVideoExport = true
                }
                .disabled(player.audiobookID == nil)
            }

            CommandGroup(replacing: .textEditing) {
                Button("Find in Book") {
                    NotificationCenter.default.post(name: .requestFocusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(!player.hasMedia)
            }

            CommandMenu("View") {
                Button("Article Workshop…") {
                    showArticleWorkshop = true
                }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(databaseOpenFailure != nil)

                Divider()

                // Shows/hides the trailing notes inspector. Named for what it
                // acts on, not "Review Pane" — the pane it used to toggle was
                // the split view's detail column, which could not be hidden.
                Button("Hide or Show Notes") {
                    NotificationCenter.default.post(name: .requestToggleDetailPane, object: nil)
                }
                .keyboardShortcut("t", modifiers: [.command])
            }

            CommandMenu("Batch") {
                Button("Open Batch Queue") {
                    showBatchQueue = true
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(databaseOpenFailure != nil)

                Button("Add Folder to Queue…") {
                    if let folder = chooseBatchFolder() {
                        try? FolderAudioScanner.enqueueFolder(folder, into: batchService)
                    }
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(databaseOpenFailure != nil)

                Button("Narrate Documents…") {
                    narrateEPUBs()
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(databaseOpenFailure != nil)
            }

            CommandMenu("Playback") {
                Button(player.isPlaying ? "Pause" : "Play") {
                    player.togglePlayPause()
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!player.hasMedia)

                Divider()

                Button("Skip Back") {
                    player.skipBackward()
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!player.hasMedia)

                Button("Skip Forward") {
                    player.skipForward()
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!player.hasMedia)

                Divider()

                Button("Previous Chapter") {
                    player.previousChapter()
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
                .disabled(player.chapters.count < 2 || player.currentChapterIndex <= 0)

                Button("Next Chapter") {
                    player.nextChapter()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
                .disabled(
                    player.chapters.count < 2
                        || player.currentChapterIndex >= player.chapters.count - 1)

                Divider()

                Button("Skip Back 30s") {
                    player.skip(by: -30)
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(!player.hasMedia)

                Button("Skip Forward 30s") {
                    player.skip(by: 30)
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(!player.hasMedia)
            }

            CommandMenu("Study") {
                Button("Bookmark") {
                    player.addBookmarkAtCurrentTime()
                }
                .keyboardShortcut("b", modifiers: [.command])
                .disabled(!player.hasMedia)

                Button("Mark Passage") {
                    markPassage()
                }
                .keyboardShortcut("m", modifiers: [.command])
                .disabled(!player.hasMedia)

                Button("New Note") {
                    NotificationCenter.default.post(name: .requestNewNote, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(!player.hasMedia)

                Divider()

                Button("Daily Review…") {
                    NotificationCenter.default.post(name: .requestDailyReview, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("Card Inbox…") {
                    NotificationCenter.default.post(name: .requestCardInbox, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Study Plan…") {
                    NotificationCenter.default.post(name: .requestStudyPlan, object: nil)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!player.hasMedia || player.audiobookID == nil)

                Button("Generate Study Deck…") {
                    NotificationCenter.default.post(name: .requestGenerateStudyDeck, object: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(player.audiobookID == nil || player.dbService == nil)

                Button("Import Deck…") {
                    NotificationCenter.default.post(name: .requestImportDeck, object: nil)
                }

                Button("Export for Anki…") {
                    showAnkiExport = true
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(databaseOpenFailure != nil)
            }
        }

        Settings {
            MacSettingsView()
                .environment(settings)
                .environment(player)
                .environment(dbService)
                .frame(minWidth: 480, minHeight: 360)
        }
    }

    // MARK: - Actions

    /// Marks the current playback position as a passage for later flashcard
    /// conversion, via the shared database's MarkedPassageDAO.
    private func markPassage() {
        player.markPassage(database: dbService)
    }

    // MARK: - Open Panel

    /// Presents an NSOpenPanel to select a folder of audiobooks to add to the
    /// persistent batch queue. Returns the chosen folder, or `nil` if cancelled.
    /// Enqueuing (and processing) is handled by `MacBatchProcessingService`.
    private func chooseBatchFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Add Audiobook Folder to Batch Queue")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(
            localized:
                "Choose a folder containing audiobooks (M4B/MP3/M4A) with companion EPUB files."
        )

        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Presents an NSOpenPanel to select documents and/or folders to narrate
    /// on-device. Returns the chosen URLs (empty if cancelled). Folders are
    /// scanned for EPUBs and PDFs; individual `.epub`, `.pdf`, `.md`,
    /// `.markdown`, `.txt`, or `.text` files are enqueued directly.
    private func chooseDocumentsToNarrate() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Narrate Documents")
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "epub") ?? .data,
            .pdf,
            UTType(filenameExtension: "md") ?? .plainText,
            UTType(filenameExtension: "markdown") ?? .plainText,
            .plainText,
        ]
        panel.message = String(
            localized:
                "Choose EPUB, PDF, or text files (or a folder of them) to narrate on-device overnight."
        )

        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    /// Prompts for documents to narrate, enqueues them, and — if anything was
    /// enqueued — opens the Batch Queue so the user gets immediate feedback
    /// (synthesis runs in the background, so without this there was no visible
    /// sign anything happened, success or failure).
    private func narrateEPUBs() {
        let urls = chooseDocumentsToNarrate()
        for url in urls { narrateSelection(url) }
        if !urls.isEmpty { showBatchQueue = true }
    }

    /// Extensions accepted as an explicit single-file narration pick. Wider than
    /// `FolderAudioScanner.narratableDocumentExtensions`, which deliberately does
    /// not sweep loose `.md`/`.txt` out of a folder.
    private static let narratableFileExtensions: Set<String> = [
        "epub", "pdf", "md", "markdown", "txt", "text",
    ]

    /// Enqueues a selected URL for narration: a folder is scanned for EPUBs and
    /// PDFs, a narratable file is enqueued directly; anything else is ignored.
    private func narrateSelection(_ url: URL) {
        let isDirectory =
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDirectory {
            try? FolderAudioScanner.enqueueDocumentsForNarration(url, into: batchService)
        } else if Self.narratableFileExtensions.contains(url.pathExtension.lowercased()) {
            try? batchService.enqueueNarration(documentURL: url)
        }
    }

    /// Document extensions opened as audio-less study books (read-only text),
    /// matching the iOS companion-document set.
    private static let documentExtensions: Set<String> = [
        "epub", "pdf", "md", "markdown", "txt", "text",
    ]

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open Audiobook or Document…")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.message = String(
            localized:
                "Select an audiobook (file or folder), or an EPUB / PDF / text document to read.")
        let audioTypes: [UTType] = [
            .audio, .mp3, .mpeg4Audio,
            UTType(filenameExtension: "aiff") ?? .audio,
            UTType(filenameExtension: "aac") ?? .audio,
            UTType(filenameExtension: "ogg") ?? .audio,
            UTType(filenameExtension: "opus") ?? .audio,
            UTType(filenameExtension: "wma") ?? .audio,
            UTType(filenameExtension: "flac") ?? .audio,
        ]
        let documentTypes: [UTType] = [
            UTType(filenameExtension: "epub") ?? .data,
            .pdf,
            .plainText,
            UTType(filenameExtension: "md") ?? .plainText,
            UTType(filenameExtension: "markdown") ?? .plainText,
        ]
        panel.allowedContentTypes = audioTypes + documentTypes
        if panel.runModal() == .OK, let url = panel.url {
            let isDirectory =
                (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                player.loadFolder(url: url)
            } else if Self.documentExtensions.contains(url.pathExtension.lowercased()) {
                player.loadAudiolessDocument(url: url)
            } else {
                player.open(url: url)
            }
        }
    }

    // MARK: - Helpers

    /// Maps the stored `appAppearance` string ("System"/"Light"/"Dark") to a
    /// SwiftUI `ColorScheme?` — `nil` means follow the OS. Mirrors the iOS
    /// helper in `SettingsView.colorScheme(for:)` so both platforms agree.
    static func colorScheme(for appearance: String) -> ColorScheme? {
        switch appearance {
        case "Light": return .light
        case "Dark": return .dark
        default: return nil
        }
    }

    static func tintColor(for themeColor: String) -> Color {
        ThemeColor(rawValue: themeColor)?.color ?? .accentColor
    }

    /// In-memory database for DEBUG builds, and the placeholder store behind the
    /// launch error screen when the on-disk library does not open (C-10.10). In
    /// Release it is never presented as the library.
    ///
    /// A single attempt — the previous `(try? …) ?? (try! …)` form repeated the
    /// identical initializer, so the `try!` could only ever crash with the same
    /// failure the `try?` had just swallowed: a redundant trap with a useless
    /// diagnostic (CODE_AUDIT §5.3). If even an in-memory SQLite store cannot
    /// open, the process has no database to run on at all, so fail loudly with a
    /// clear message rather than a bare `try!` re-trap.
    private static func makeInMemoryDB() -> DatabaseService {
        do {
            return try DatabaseService(inMemory: ())
        } catch {
            fatalError(
                "Echo could not open even an in-memory database — SQLite is unavailable: \(error)")
        }
    }

    /// Opens the library for launch. In Release a failed on-disk open no longer
    /// falls back silently to an in-memory store: the selection carries the
    /// failure, and the main window shows it instead of the library (C-10.10).
    private static func makeLaunchDatabase() -> MacLaunchDatabase.Selection {
        #if PERF_FIXTURES
            if PerformanceFixtures.argumentIsPresent {
                do {
                    guard let fixture = try PerformanceFixtures.stagedDatabase() else {
                        preconditionFailure("Missing performance database")
                    }
                    return MacLaunchDatabase.Selection(
                        database: try DatabaseService(databaseURL: fixture), failureMessage: nil)
                } catch {
                    preconditionFailure("Cannot open performance database: \(error)")
                }
            }
        #endif
        #if DEBUG
            return MacLaunchDatabase.Selection(database: makeInMemoryDB(), failureMessage: nil)
        #else
            return MacLaunchDatabase.select(
                openLibrary: { try DatabaseService() }, makePlaceholder: { makeInMemoryDB() })
        #endif
    }

    /// The error screen's Try Again (C-10.10). On success the on-disk library
    /// replaces the placeholder store, with a batch queue built on it, and the
    /// main window switches to the library. The placeholder's batch service was
    /// never resumed and its commands were disabled, so it holds no work.
    private func retryDatabaseOpen() {
        let retry = MacLaunchDatabase.select(
            openLibrary: { try DatabaseService() }, makePlaceholder: { dbService })
        guard retry.failureMessage == nil else {
            databaseOpenFailure = retry.failureMessage
            return
        }
        dbService = retry.database
        batchService = MacBatchProcessingService(dbService: retry.database, settings: settings)
        databaseOpenFailure = nil
    }
}

private struct MacMainWindowActivator: NSViewRepresentable {
    func makeNSView(context: Context) -> MainWindowHostingView {
        MainWindowHostingView()
    }

    // Deliberately a no-op: SwiftUI calls `updateNSView` on every re-render of
    // MacTriPaneView (playback ticks, environment changes, etc.), and re-running
    // `makeKeyAndOrderFront` there would repeatedly steal key-window status from
    // any `.sheet()` the user currently has open, silently breaking clicks in it.
    // `viewDidMoveToWindow` already covers the real one-time "window just appeared"
    // case this view exists for.
    func updateNSView(_ nsView: MainWindowHostingView, context: Context) {}

    final class MainWindowHostingView: NSView {
        private var hasActivated = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !hasActivated else { return }
            hasActivated = true
            activateAttachedWindow()
        }

        @MainActor
        private func activateAttachedWindow() {
            Task { @MainActor in
                await Task.yield()
                MacAppDelegate.orderMainWindowFront(preferred: window)
            }
        }
    }
}

private final class MacAppDelegate: NSObject, NSApplicationDelegate {
    /// The app's player, set once in `Echo_macOSApp.init`, so that quitting can
    /// flush its progress (C-10.11).
    @MainActor static weak var player: MacPlayerModel?

    /// Quit sequencing (C-10.11): writes the resume checkpoint and the pending
    /// Audiobookshelf record synchronously, then gives the push up to one
    /// second before AppKit finishes quitting.
    @MainActor private lazy var termination = MacTerminationCoordinator(
        flush: { MacAppDelegate.player?.prepareForTermination() },
        reply: { NSApp.reply(toApplicationShouldTerminate: true) })

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        Self.scheduleWindowActivationPasses()
    }

    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool)
        -> Bool
    {
        if !flag {
            Self.orderMainWindowFront()
        }
        sender.activate(ignoringOtherApps: true)
        return true
    }

    /// AppKit gives no time for async work after `applicationWillTerminate`, so
    /// the quit flush happens here. With nothing to push the app quits at once;
    /// otherwise AppKit waits until the push ends or the deadline passes.
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination.shouldTerminate() {
        case .terminateNow: return .terminateNow
        case .terminateLater: return .terminateLater
        }
    }

    @MainActor
    fileprivate static func scheduleWindowActivationPasses() {
        orderMainWindowFront()
        let delays: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2)]
        for delay in delays {
            Task { @MainActor in
                try? await Task.sleep(for: delay)
                orderMainWindowFront()
            }
        }
    }

    @MainActor
    fileprivate static func orderMainWindowFront(preferred: NSWindow? = nil) {
        if let window = preferred, window.canBecomeMain {
            orderFront(window)
            return
        }

        if let window = NSApp.windows.first(where: { $0.canBecomeMain && !$0.isVisible }) {
            orderFront(window)
            return
        }

        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            orderFront(window)
        }
    }

    @MainActor
    private static func orderFront(_ window: NSWindow) {
        window.title = "Echo AudioBooks"
        window.setAccessibilityRole(.window)
        window.setAccessibilitySubrole(.standardWindow)
        window.setAccessibilityLabel("Echo AudioBooks")
        window.setAccessibilityIdentifier("main")
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted when the user presses the "New Note" menu command.
    static let requestNewNote = Notification.Name("com.echo.requestNewNote")
    /// Posted when the user presses "Find in Book".
    static let requestFocusSearch = Notification.Name("com.echo.requestFocusSearch")
    /// Posted when the user presses "Hide/Show Notes Pane" (⌘T). Toggles the
    /// trailing transcript/notes inspector in `MacTriPaneView`.
    static let requestToggleDetailPane = Notification.Name("com.echo.requestToggleDetailPane")
    /// Posted by the batch-activity strip to open the shared Batch Queue sheet.
    static let requestBatchQueue = Notification.Name("com.echo.requestBatchQueue")
    /// Posted when the user presses "Export Transcript".
    static let requestExportTranscript = Notification.Name("com.echo.requestExportTranscript")
    /// Posted by the reader's idle "Narrate an EPUB" nudge to open the picker.
    static let requestNarrateEPUBs = Notification.Name("com.echo.requestNarrateEPUBs")
    static let requestDailyReview = Notification.Name("com.echo.requestDailyReview")
    static let requestCardInbox = Notification.Name("com.echo.requestCardInbox")
    static let requestStudyPlan = Notification.Name("com.echo.requestStudyPlan")
    static let requestAudiobookshelf = Notification.Name("com.echo.requestAudiobookshelf")
    static let requestGenerateStudyDeck = Notification.Name("com.echo.requestGenerateStudyDeck")
    static let requestImportDeck = Notification.Name("com.echo.requestImportDeck")
}
