import XCTest

final class MediaFoldersTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MediaFoldersTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    @discardableResult
    private func make(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        return url
    }

    private func names(_ urls: [URL]) -> [String] { MediaFolders.expand(urls).map(\.lastPathComponent) }

    func testAFolderGivesItsMediaFilesByNameAndThenThoseOfItsFolders() throws {
        for path in ["Set/clip 10.mp4", "Set/clip 2.MKV", "Set/notes.txt", "Set/.hidden.mp4", "Set/A/B/deep.m2ts", "Set/A/still.png",
                     "Set/C/page.pdf", "Set/C/song.mp3", "Set/Folder.mp4/inside.mov", "Set/Empty/none.json"] { try make(path) }
        XCTAssertEqual(names([root.appendingPathComponent("Set")]),
                       ["clip 2.MKV", "clip 10.mp4", "still.png", "deep.m2ts", "page.pdf", "inside.mov"])
        XCTAssertEqual(names([root.appendingPathComponent("Set/Empty")]), [])
    }

    func testWhatIsNoFolderStaysInItsPlace() throws {
        let (text, link) = (try make("notes.txt"), URL(string: "https://example.com/v")!)
        try make("Set/a.mov")
        let gone = root.appendingPathComponent("gone.mp4")
        XCTAssertEqual(MediaFolders.expand([text, link, root.appendingPathComponent("Set"), gone]).map(\.lastPathComponent),
                       ["notes.txt", "v", "a.mov", "gone.mp4"])
    }

    /// Selecting everything in Finder's list takes an open folder and its files.
    func testAFileComesOnce() throws {
        let file = try make("Set/Inner/a.mov")
        try make("Set/b.mov")
        let set = root.appendingPathComponent("Set")
        XCTAssertEqual(names([set, file]), ["b.mov", "a.mov"])
        XCTAssertEqual(names([set, set.appendingPathComponent("Inner")]), ["b.mov", "a.mov"])
        // One that is not taken by itself still comes with its folder.
        XCTAssertEqual(MediaFolders.expand([set, file], accepts: { _ in false }).map(\.lastPathComponent), ["b.mov", "a.mov"])
    }

    func testPackagesAreNotLookedIntoAndLinksDoNotLeadBack() throws {
        try make("Set/a.mov")
        try make("Set/Tool.app/Contents/Resources/intro.mov")
        let set = root.appendingPathComponent("Set")
        try FileManager.default.createSymbolicLink(at: set.appendingPathComponent("back"), withDestinationURL: set)
        XCTAssertEqual(names([set]), ["a.mov"])
        XCTAssertEqual(names([set.appendingPathComponent("Tool.app")]), [])
        // One that was picked itself is a folder too.
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: set)
        XCTAssertEqual(names([link]), ["a.mov"])
        let alias = root.appendingPathComponent("alias")
        try URL.writeBookmarkData(set.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        XCTAssertEqual(names([alias]), ["a.mov"])
    }

    func testLinksAndAliasesInAFolderGiveTheirFile() throws {
        let video = try make("Other/video.mp4")
        let text = try make("Other/notes.txt")
        try make("Set/a.mov")
        let set = root.appendingPathComponent("Set")
        try FileManager.default.createSymbolicLink(at: set.appendingPathComponent("b.mp4"), withDestinationURL: video)
        try FileManager.default.createSymbolicLink(at: set.appendingPathComponent("gone.mp4"), withDestinationURL: root.appendingPathComponent("gone.mp4"))
        XCTAssertEqual(names([set]), ["a.mov", "video.mp4"])
        let other = try make("Other/other.mov")
        for (name, file) in [("c alias", video), ("d.mp4", text), ("e alias", other)] {
            try URL.writeBookmarkData(file.bookmarkData(options: .suitableForBookmarkFile), to: set.appendingPathComponent(name))
        }
        XCTAssertEqual(names([set]), ["a.mov", "video.mp4", "other.mov"], "Once, though two lead there")
        // Picked by themselves too, with their folder or without. One that leads nowhere stays.
        let picked = ["b.mp4", "e alias", "gone.mp4"].map(set.appendingPathComponent)
        XCTAssertEqual(names([set] + picked), ["a.mov", "video.mp4", "other.mov", "gone.mp4"])
        XCTAssertEqual(names(picked), ["video.mp4", "other.mov", "gone.mp4"])
    }

    func testOnlyWhatTheDecksOpen() {
        for name in ["a.mp4", "a.mkv", "a.webm", "a.vob", "a.MTS", "a.jpg", "a.heic", "a.gif", "a.pdf"] {
            XCTAssertTrue(MediaFolders.isMedia(URL(fileURLWithPath: "/\(name)")), name)
        }
        for name in ["a", "a.txt", "a.mp3", "a.wav", "a.mxf", "a.svg", "a.srt", "a.vjdeckfx"] {
            XCTAssertFalse(MediaFolders.isMedia(URL(fileURLWithPath: "/\(name)")), name)
        }
    }
}
