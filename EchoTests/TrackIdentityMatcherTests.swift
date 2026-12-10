// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing

@testable import Echo

/// `Track.id` is an absolute `file://` URL, so a saved track id names the
/// app container it was written in. After iOS moves the container, the
/// matcher must still find the same track by its relative path, and must
/// never confuse two tracks that share a file name.
@Suite struct TrackIdentityMatcherTests {
    private static let oldBook =
        "file:///private/var/mobile/Containers/Data/Application/OLD-UUID/Documents/My%20Book/"
    private static let newBook =
        "file:///var/mobile/Containers/Data/Application/NEW-UUID/Documents/My%20Book/"
    private static let files = ["01.mp3", "Disc%201/01.mp3", "Disc%202/01.mp3"]

    private var newIDs: [String] { Self.files.map { Self.newBook + $0 } }
    private var newFolder: URL { URL(string: Self.newBook)! }

    @Test func exactIDMatches() {
        let matcher = TrackIdentityMatcher(trackIDs: newIDs, folderURL: newFolder)
        #expect(matcher.index(of: newIDs[2]) == 2)
        #expect(TrackIdentityMatcher.index(of: newIDs[1], in: newIDs, folderURL: nil) == 1)
    }

    @Test func oldContainerIDMatchesByContainerRelativePath() {
        let matcher = TrackIdentityMatcher(trackIDs: newIDs, folderURL: newFolder)
        #expect(matcher.index(of: Self.oldBook + "01.mp3") == 0)
        #expect(matcher.index(of: Self.oldBook + "Disc%202/01.mp3") == 2)
        // The container-relative step needs no folder URL.
        #expect(
            TrackIdentityMatcher.index(
                of: Self.oldBook + "Disc%201/01.mp3", in: newIDs, folderURL: nil) == 1)
    }

    @Test func sameFileNameInTwoSubfoldersStaysDistinct() {
        let matcher = TrackIdentityMatcher(trackIDs: newIDs, folderURL: newFolder)
        #expect(matcher.index(of: Self.oldBook + "Disc%201/01.mp3") == 1)
        #expect(matcher.index(of: Self.oldBook + "Disc%202/01.mp3") == 2)
        #expect(matcher.index(of: Self.oldBook + "01.mp3") == 0)

        // Same check through the book-relative step (no container marker).
        let folder = URL(fileURLWithPath: "/Volumes/New/Books/My Book", isDirectory: true)
        let ids = ["01.mp3", "Disc 1/01.mp3", "Disc 2/01.mp3"].map {
            folder.appendingPathComponent($0).absoluteString
        }
        let moved = TrackIdentityMatcher(trackIDs: ids, folderURL: folder)
        #expect(moved.index(of: "file:///Volumes/Old/Books/My%20Book/Disc%202/01.mp3") == 2)
        #expect(moved.index(of: "file:///Volumes/Old/Books/My%20Book/Disc%201/01.mp3") == 1)
        #expect(moved.index(of: "file:///Volumes/Old/Books/My%20Book/01.mp3") == 0)
    }

    @Test func movedFolderWithoutContainerMarkersMatchesByBookRelativePath() {
        let folder = URL(fileURLWithPath: "/Volumes/New/Books/My Book", isDirectory: true)
        let ids = ["01.mp3", "02.mp3"].map { folder.appendingPathComponent($0).absoluteString }
        let matcher = TrackIdentityMatcher(trackIDs: ids, folderURL: folder)
        #expect(matcher.index(of: "file:///Volumes/Old/My%20Book/02.mp3") == 1)
        // Without the folder the book-relative step cannot run.
        #expect(
            TrackIdentityMatcher.index(
                of: "file:///Volumes/Old/My%20Book/02.mp3", in: ids, folderURL: nil) == nil)
    }

    @Test func unknownTrackReturnsNil() {
        let matcher = TrackIdentityMatcher(trackIDs: newIDs, folderURL: newFolder)
        #expect(matcher.index(of: Self.oldBook + "Disc%203/01.mp3") == nil)
        #expect(matcher.index(of: Self.oldBook + "missing.mp3") == nil)
        #expect(matcher.index(of: "not a url") == nil)
        // Another book's folder name never matches by relative path.
        let folder = URL(fileURLWithPath: "/Volumes/New/Books/My Book", isDirectory: true)
        let ids = ["01.mp3"].map { folder.appendingPathComponent($0).absoluteString }
        #expect(
            TrackIdentityMatcher.index(
                of: "file:///Volumes/Old/Other%20Book/01.mp3", in: ids, folderURL: folder) == nil)
        #expect(TrackIdentityMatcher.index(of: newIDs[0], in: [], folderURL: newFolder) == nil)
    }

    @Test func percentEncodedSpacesMatchLiteralSpaces() {
        let folder = URL(fileURLWithPath: "/Volumes/New/Books/My Book", isDirectory: true)
        let ids = ["Part One.m4b", "Part Two.m4b"].map {
            folder.appendingPathComponent($0).absoluteString
        }
        #expect(ids[1].contains("Part%20Two.m4b"))
        #expect(
            TrackIdentityMatcher.index(
                of: "file:///Volumes/New/Books/My Book/Part Two.m4b", in: ids, folderURL: folder)
                == 1)
        #expect(
            TrackIdentityMatcher.index(
                of: "file:///Volumes/Old/My%20Book/Part%20Two.m4b", in: ids, folderURL: folder)
                == 1)
    }

    @Test func containerMarkersCoverContainerPathRepairAnchors() {
        for anchor in ContainerPathRepair.defaultAnchors() {
            let decoded = anchor.marker.removingPercentEncoding ?? anchor.marker
            #expect(TrackIdentityMatcher.containerMarkers.contains(decoded))
        }
    }
}
