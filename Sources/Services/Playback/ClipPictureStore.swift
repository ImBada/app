import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// The pictures of clips on disk, so that they are there at once after a relaunch. In a cache
/// folder: one that is gone is made again. Reads and writes files: never on the main thread.
struct ClipPictureStore: Sendable {
    let folder: URL
    /// They are 20 to 50 KB each.
    var limit = 2000

    static let standard = ClipPictureStore(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VJDeck/clip-pictures", isDirectory: true))

    /// `time` is nil for the usual picture. A file that was saved again has another date, and another picture.
    func url(of file: URL, modified: Date, time: Double?) -> URL {
        let key = "v2|\(file.path)|\(modified.timeIntervalSinceReferenceDate)|\(time.map { "\($0)" } ?? "usual")"
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".jpg")
    }

    func picture(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              // Decoded here, not on the main thread when it is first drawn.
              let picture = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        // The ones that were not used for longest go first.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return picture
    }

    func save(_ picture: CGImage, to url: URL) {
        let data = NSMutableData()
        guard let picture = Self.opaque(picture),
              let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, picture, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? (data as Data).write(to: url, options: .atomic)
    }

    /// Keeps the ones that were used last.
    func trim() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - limit) { try? FileManager.default.removeItem(at: file) }
    }

    /// JPEG has no transparency: over black, as the window shows it.
    private static func opaque(_ picture: CGImage) -> CGImage? {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo) { return picture }
        guard let context = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(rect)
        context.draw(picture, in: rect)
        return context.makeImage()
    }
}
