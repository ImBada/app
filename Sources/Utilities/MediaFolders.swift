import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Lists that take media files take folders as the files in them: the Playlist and the Clips window.
enum MediaFolders {
    /// `urls` with each folder replaced by the media files in it and in its folders, by name, a folder's own
    /// files first. One that is in `urls` itself or in an earlier folder too comes only once. A package, such
    /// as a photo library, gives nothing. What is not a folder stays as it is, if `accepts` takes it. Links and
    /// aliases give what they lead to: the decks cannot open an alias. Reads the disk: not for the main thread.
    static func expand(_ urls: [URL], accepts: (URL) -> Bool = { _ in true }) -> [URL] {
        let taken = urls.map(original).map { (url: $0, isFolder: isDirectory($0)) }.filter { $0.isFolder || accepts($0.url) }
        var seen = Set(taken.filter { !$0.isFolder && $0.url.isFileURL }.map(\.url.standardizedFileURL.path))
        return taken.flatMap { url, isFolder in
            isFolder ? files(in: url).filter { seen.insert($0.standardizedFileURL.path).inserted } : [url]
        }
    }

    /// Whether it is a folder, or a link or an alias to one.
    static func isFolder(_ url: URL) -> Bool { isDirectory(original(of: url)) }

    /// Whether a file in a folder is one the decks open. Only by its extension, and not by the type that the
    /// system has for it: macOS itself knows no MKV or M2TS, and has types for videos that FFmpeg here cannot read.
    static func isMedia(_ url: URL) -> Bool {
        let name = url.pathExtension.lowercased()
        if videoExtensions.contains(name) { return true }
        guard let type = UTType(filenameExtension: name) else { return false }
        return type == .pdf || type.conforms(to: .image) && imageTypes.contains(type.identifier)
    }

    /// Of the containers that the bundled FFmpeg reads (its demuxers, see vjdeck/ffmpeg).
    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "qt", "3gp", "3g2", "f4v", "mkv", "webm", "avi", "divx", "flv", "wmv", "asf",
        "ogv", "ogm", "ts", "mts", "m2ts", "m2t", "mpg", "mpeg", "mpe", "vob", "m1v", "m2v",
    ]
    private static let imageTypes = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

    private static func isDirectory(_ url: URL) -> Bool {
        url.isFileURL && (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// Where a link or an alias leads; the URL itself when it is neither, or leads nowhere.
    private static func original(of url: URL) -> URL {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true,
              let original = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]),
              (try? original.checkResourceIsReachable()) == true else { return url }
        return original
    }

    /// Links to folders in it are not followed: they could lead back.
    private static func files(in folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isAliasFileKey]
        guard (try? folder.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true,
              let contents = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                         options: .skipsHiddenFiles) else { return [] }
        var (files, folders) = ([URL](), [URL]())
        for url in contents.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isDirectory == true {
                folders.append(url)
            } else if values?.isAliasFile == true {
                let original = original(of: url)
                if original != url, isMedia(original), !isDirectory(original) { files.append(original) }
            } else if isMedia(url) {
                files.append(url)
            }
        }
        // Without the pools, what each folder leaves behind stays until the last one was read: over 1 GB for a whole disk.
        return files + folders.flatMap { folder in autoreleasepool { Self.files(in: folder) } }
    }
}
