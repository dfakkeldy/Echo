// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

/// C-10.10 (QA matrix rows P7 and C3): when the Mac library database does not
/// open, Echo reports it. It never passes an in-memory store off as the library,
/// so nothing can report a bookmark, passage or note as saved and then lose it
/// at quit.
///
/// The selection logic is tested directly with an injected open failure. The
/// `Echo macOS` target is not compiled into EchoTests, so the App wiring is
/// checked against source text (see `MacSource`).
@MainActor
struct MacLaunchDatabaseTests {
    private nonisolated struct InjectedOpenFailure: LocalizedError, Sendable {
        var errorDescription: String? { "The disk is full." }
    }

    private nonisolated struct SilentFailure: LocalizedError, Sendable {
        var errorDescription: String? { "" }
    }

    @Test func successfulOpenUsesTheLibraryAndBuildsNoPlaceholder() throws {
        let library = try DatabaseService(inMemory: ())
        let placeholder = try DatabaseService(inMemory: ())
        var placeholderRequests = 0

        let selection = MacLaunchDatabase.select(
            openLibrary: { library },
            makePlaceholder: {
                placeholderRequests += 1
                return placeholder
            })

        #expect(selection.database === library)
        #expect(selection.failureMessage == nil)
        #expect(placeholderRequests == 0)
    }

    @Test func failedOpenCarriesTheErrorWithThePlaceholder() throws {
        let placeholder = try DatabaseService(inMemory: ())
        var openAttempts = 0

        let selection = MacLaunchDatabase.select(
            openLibrary: {
                openAttempts += 1
                throw InjectedOpenFailure()
            },
            makePlaceholder: { placeholder })

        #expect(openAttempts == 1)
        #expect(selection.database === placeholder)
        #expect(selection.failureMessage == "The disk is full.")
    }

    @Test func failureWithoutADescriptionStillShowsAMessage() {
        #expect(!MacLaunchDatabase.failureMessage(for: SilentFailure()).isEmpty)
    }

    // MARK: - App wiring (source text)

    @Test func releaseLaunchNoLongerFallsBackSilentlyToMemory() throws {
        let app = try MacSource.read("Echo_macOSApp.swift")
        #expect(!app.contains("(try? DatabaseService()) ?? makeInMemoryDB()"))
        #expect(
            app.contains(
                "MacLaunchDatabase.select(openLibrary: { try DatabaseService() }, makePlaceholder: { makeInMemoryDB() })"
            ))
        #expect(
            app.contains(
                "_databaseOpenFailure = State(initialValue: launchDatabase.failureMessage)"))
    }

    @Test func failedOpenShowsTheErrorInsteadOfTheLibrary() throws {
        let app = try MacSource.read("Echo_macOSApp.swift")
        let errorBranch = try #require(app.range(of: "if let databaseOpenFailure {"))
        let libraryBranch = try #require(app.range(of: "} else { MacTriPaneView()"))
        let launchRestore = try #require(app.range(of: "player.restoreLastFileAfterLaunch()"))
        let batchResume = try #require(app.range(of: "batchService.resumeOnLaunch()"))

        #expect(app.contains("MacDatabaseOpenErrorView(message: databaseOpenFailure,"))
        #expect(errorBranch.lowerBound < libraryBranch.lowerBound)
        // The launch restore and batch resume belong to the library branch, so
        // neither runs on the placeholder store while the error is showing.
        #expect(libraryBranch.upperBound < launchRestore.lowerBound)
        #expect(libraryBranch.upperBound < batchResume.lowerBound)
    }

    @Test func retryReplacesThePlaceholderAndItsBatchQueue() throws {
        let app = try MacSource.read("Echo_macOSApp.swift")
        #expect(app.contains("private func retryDatabaseOpen()"))
        #expect(app.contains("dbService = retry.database"))
        #expect(
            app.contains(
                "batchService = MacBatchProcessingService(dbService: retry.database, settings: settings)"
            ))
    }

    @Test func commandsThatWriteToThePlaceholderAreDisabledWhileTheErrorShows() throws {
        let app = try MacSource.read("Echo_macOSApp.swift")
        for title in [
            "Article Workshop…", "Open Batch Queue", "Add Folder to Queue…",
            "Narrate Documents…", "Export for Anki…",
        ] {
            let start = try #require(app.range(of: "Button(\"\(title)\")"), "Missing \(title)")
            let rest = app[start.upperBound...]
            let next = rest.range(of: "Button(")?.lowerBound ?? rest.endIndex
            #expect(
                rest[..<next].contains(".disabled(databaseOpenFailure != nil)"),
                "\(title) must be disabled while the library is unavailable.")
        }
    }

    @Test func errorScreenOffersRetryAndQuitButNoUnsavedMode() throws {
        let view = try MacSource.read("Views/MacDatabaseOpenErrorView.swift")
        #expect(view.contains("Button(\"Try Again\")"))
        #expect(view.contains("Button(\"Quit Echo\")"))
        // A capture on a temporary store would still report "saved" (row C3).
        #expect(!view.contains("Button(\"Continue"))
    }
}
