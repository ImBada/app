import XCTest

/// M3U import and export work on URLs, so they run here without the open and save panels.
@MainActor
final class PlaylistM3UTransferTests: XCTestCase {
    func testImportedPlaylistExportsTheSameFiles() throws {
        let vm = PlaylistViewModel.shared
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistM3UTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let clips = ["one.mp4", "two.mov"].map { folder.appendingPathComponent($0) }
        for clip in clips { try Data().write(to: clip) }
        let missing = folder.appendingPathComponent("gone.mp4")
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let source = folder.appendingPathComponent("Set \(UUID().uuidString).m3u")
        try (["#EXTM3U"] + (clips + [folder, link, missing]).map(\.path)).joined(separator: "\n")
            .write(to: source, atomically: true, encoding: .utf8)

        let before = Set(vm.library.playlists.keys)
        let previousSelection = vm.selectedPlaylistID
        vm.importPlaylist(from: source)
        let importedID = try XCTUnwrap(Set(vm.library.playlists.keys).subtracting(before).first)
        // The import selects the new playlist and deleting it selects the first one; put back
        // what other tests on the shared model had.
        defer {
            vm.deletePlaylist(id: importedID)
            vm.selectedPlaylistID = previousSelection
        }
        let imported = try XCTUnwrap(vm.library.playlists[importedID])
        XCTAssertEqual(imported.name, source.deletingPathExtension().lastPathComponent)
        XCTAssertEqual(imported.items.map(\.displayName), ["one.mp4", "two.mov", "gone.mp4"],
                       "a missing file stays as a missing entry, a folder is none")
        XCTAssertEqual(vm.selectedPlaylistID, importedID)

        let exported = folder.appendingPathComponent("out.m3u")
        vm.exportPlaylist(imported, to: exported)
        let lines = try String(contentsOf: exported, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "#EXTM3U")
        let paths = lines.filter { !$0.hasPrefix("#") }.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        XCTAssertEqual(paths, clips.map { $0.resolvingSymlinksInPath().path },
                       "the files that exist come back out in order")
    }
}
