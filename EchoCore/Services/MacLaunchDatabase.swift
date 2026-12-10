// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os.log

/// How the Mac app opens its library database at launch (C-10.10).
///
/// The Release build used to fall back silently to an in-memory store whenever
/// the on-disk library would not open. Bookmarks, marked passages and notes then
/// reported "saved" and were lost at quit. Now the failure travels with the
/// store: the app gets a placeholder in-memory database only so that its scenes
/// can be built, and the main window shows the error (Try Again or Quit) instead
/// of the library. Nothing is restored into, captured into or queued on the
/// placeholder.
///
/// This lives in EchoCore, not the `Echo macOS` target, so that EchoTests can
/// inject an open failure (QA matrix rows P7 and C3).
enum MacLaunchDatabase {
    struct Selection {
        /// The on-disk library, or a placeholder in-memory store when
        /// `failureMessage` is set. Never expose the placeholder as the library.
        let database: DatabaseService
        /// Why the on-disk library did not open, or `nil` when it opened.
        let failureMessage: String?
    }

    /// Opens the library with `openLibrary`. On failure, returns the store from
    /// `makePlaceholder` together with a message for the error screen; it never
    /// treats the placeholder as a successful open.
    static func select(
        openLibrary: () throws -> DatabaseService,
        makePlaceholder: () -> DatabaseService
    ) -> Selection {
        do {
            return Selection(database: try openLibrary(), failureMessage: nil)
        } catch {
            Logger(category: "MacLaunchDatabase").error(
                "Library database did not open: \(error.localizedDescription, privacy: .private)"
            )
            return Selection(
                database: makePlaceholder(), failureMessage: failureMessage(for: error))
        }
    }

    /// The text shown under the error title. Falls back to a generic sentence
    /// when the error has no description.
    static func failureMessage(for error: any Error) -> String {
        let description = error.localizedDescription
        return description.isEmpty
            ? String(localized: "An unknown database error occurred.") : description
    }
}
