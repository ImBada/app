import AppKit
import UniformTypeIdentifiers

/// The open and save panels the view models ask for. The view models keep the decisions
/// (whether a file may load, what an import does) and work on the URLs these return.
@MainActor
enum FilePanels {
    private static let m3uType = UTType(filenameExtension: "m3u")!

    /// One file for a deck; `videoOnly` is a mini deck's: no images or PDFs. A file the panel let
    /// through by extension but that isn't a video beeps and returns nil.
    static func chooseMediaFile(videoOnly: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = videoOnly ? MediaFileSupport.videoContentTypes : MediaFileSupport.pickerContentTypes
        // Also allow selecting by extension for formats without UTType
        panel.allowsOtherFileTypes = true
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = videoOnly ? "Select a video file" : "Select a video, song, image, or PDF file"

        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if videoOnly, MediaFileSupport.kind(for: url) != .video {
            NSSound.beep()
            return nil
        }
        return url
    }

    /// Files, and folders of them, to add to a playlist.
    static func chooseMediaFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaFileSupport.pickerContentTypes
        panel.allowsOtherFileTypes = true
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Select videos, songs, images, PDFs, or folders of videos, images, and PDFs to add to playlist"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    /// A page of the user's own for an effect, starting in `folder`.
    static func chooseHTMLFile(startingIn folder: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = folder
        panel.message = "Choose an HTML file to show"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func chooseM3UToImport() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [m3uType]
        panel.allowsMultipleSelection = false
        panel.message = "Import M3U playlist"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func chooseM3UExportDestination(playlistName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [m3uType]
        panel.nameFieldStringValue = "\(playlistName).m3u"
        panel.message = "Export playlist as M3U"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// A folder to search, starting in `directory`. Calls back only when one was chosen.
    static func chooseSearchDirectory(startingIn directory: URL?, completion: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        panel.message = "Choose a path to search"
        panel.prompt = "Select"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in completion(url) }
        }
    }
}
