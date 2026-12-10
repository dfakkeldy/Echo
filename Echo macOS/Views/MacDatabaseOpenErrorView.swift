// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Shown in place of the library when the Release launch could not open the
/// on-disk database (C-10.10). Echo used to fall back silently to an in-memory
/// store, so bookmarks, passages and notes reported "saved" and were lost at
/// quit.
///
/// There is deliberately no "continue anyway" button: a capture made on a
/// temporary store would still report success, which QA matrix row C3 forbids.
/// The user can try again (for example after freeing disk space) or quit.
struct MacDatabaseOpenErrorView: View {
    let message: String
    let onRetry: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text("Echo Can't Open Your Library")
                .font(.title2)
                .bold()
            Text(
                "Your bookmarks, notes, and study cards are stored in a database that did not open. Echo has not changed it. Try again, or quit and check that your Mac has free disk space."
            )
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Quit Echo") { onQuit() }
                Button("Try Again") { onRetry() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
