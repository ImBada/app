import AppKit
import Combine

/// Site icons for Web Browser bookmarks, keyed by host (`youtube.com`). An icon comes from the
/// address Chromium reports for a visited page, or `https://<host>/favicon.ico` as a fallback,
/// and is cached on disk as a 64×64 PNG.
@MainActor
final class WebBrowserFaviconStore: ObservableObject {
    static let shared = WebBrowserFaviconStore()

    @Published private(set) var icons: [String: NSImage] = [:]

    private nonisolated static let iconSide = 64
    private nonisolated static let maxDownloadBytes = 1_000_000

    /// Icon address a visited page reported, per host.
    private var knownIconURLs: [String: URL] = [:]
    /// Hosts whose icon already came from a page-reported address this session. Later reports
    /// (unread badges, animated icons, other apps on the same host) keep that icon.
    private var pageReportedHosts: Set<String> = []
    private var inFlight: Set<String> = []
    private var unavailable: Set<String> = []
    private let directory: URL?
    private let session: URLSession

    init(
        directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VJDeck/Favicons", isDirectory: true)
    ) {
        self.directory = directory
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        session = URLSession(configuration: configuration)
    }

    nonisolated static func key(for pageURL: URL?) -> String? {
        WebBrowserBookmark.displayHost(for: pageURL)
    }

    var hasDownloadsInFlight: Bool { !inFlight.isEmpty }

    func icon(for pageURL: URL?) -> NSImage? {
        guard let key = Self.key(for: pageURL) else { return nil }
        return icons[key]
    }

    /// Loads the site icon for `pageURL` from disk, or starts downloading it. The download belongs
    /// to the store, so it finishes even if the view that asked goes away.
    func loadIcon(for pageURL: URL?) {
        guard let pageURL, let key = Self.key(for: pageURL), icons[key] == nil,
              !inFlight.contains(key), !unavailable.contains(key) else { return }
        if let image = loadFromDisk(key: key) {
            icons[key] = image
            return
        }
        guard let source = knownIconURLs[key] ?? Self.fallbackIconURL(for: pageURL) else {
            unavailable.insert(key)
            return
        }
        startFetch(source, key: key)
    }

    /// Records the icon Chromium reported for a visited page. The first report per host in a
    /// session replaces the cached or `/favicon.ico` icon; later reports are ignored.
    func noteIconURL(_ iconURL: URL, forPage pageURL: URL?) {
        guard let key = Self.key(for: pageURL), Self.isFetchable(iconURL),
              !pageReportedHosts.contains(key) else { return }
        knownIconURLs[key] = iconURL
        unavailable.remove(key)
        // While a fallback download runs, the reported icon is fetched when it finishes.
        if !inFlight.contains(key) {
            startFetch(iconURL, key: key)
        }
    }

    nonisolated static func fallbackIconURL(for pageURL: URL) -> URL? {
        guard let host = pageURL.host, !host.isEmpty,
              let scheme = pageURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/favicon.ico"
        return components.url
    }

    private nonisolated static func isFetchable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["https", "http", "data"].contains(scheme)
    }

    /// Marks `key` in flight synchronously so a second request cannot start a competing download.
    private func startFetch(_ iconURL: URL, key: String) {
        guard Self.isFetchable(iconURL) else {
            if icons[key] == nil { unavailable.insert(key) }
            return
        }
        inFlight.insert(key)
        let session = session
        Task { [weak self] in
            let png = await Self.downloadIconPNG(from: iconURL, session: session)
            self?.finishFetch(iconURL, key: key, png: png)
        }
    }

    private func finishFetch(_ iconURL: URL, key: String, png: Data?) {
        inFlight.remove(key)
        let isPageReported = knownIconURLs[key] == iconURL
        if let png, let image = NSImage(data: png) {
            icons[key] = image
            if isPageReported { pageReportedHosts.insert(key) }
            saveToDisk(png, key: key)
        } else if icons[key] == nil {
            unavailable.insert(key)
        }
        // A page reported its icon while another address was downloading.
        if !isPageReported, let reported = knownIconURLs[key], !pageReportedHosts.contains(key) {
            unavailable.remove(key)
            startFetch(reported, key: key)
        }
    }

    /// Downloads at most `maxDownloadBytes` and renders the result into a square PNG, off the main
    /// actor. Returns nil for failures, cancellations, oversized responses and non-images.
    private nonisolated static func downloadIconPNG(from iconURL: URL, session: URLSession) async -> Data? {
        do {
            let (bytes, response) = try await session.bytes(from: iconURL)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                bytes.task.cancel()
                return nil
            }
            if response.expectedContentLength > Int64(maxDownloadBytes) {
                bytes.task.cancel()
                return nil
            }
            var data = Data()
            data.reserveCapacity(Int(max(0, min(response.expectedContentLength, Int64(maxDownloadBytes)))))
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxDownloadBytes {
                    bytes.task.cancel()
                    return nil
                }
            }
            return normalizedPNG(from: data, side: iconSide)
        } catch {
            return nil
        }
    }

    /// Decodes any image format NSImage reads (ICO, PNG, SVG, …) and renders it into a square PNG.
    nonisolated static func normalizedPNG(from data: Data, side: Int) -> Data? {
        guard let image = NSImage(data: data), image.isValid,
              image.size.width > 0, image.size.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: side,
                  pixelsHigh: side,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let scale = min(CGFloat(side) / image.size.width, CGFloat(side) / image.size.height)
        let drawSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let drawRect = NSRect(
            x: (CGFloat(side) - drawSize.width) / 2,
            y: (CGFloat(side) - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private func fileURL(for key: String) -> URL? {
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return directory?.appendingPathComponent(safe).appendingPathExtension("png")
    }

    private func loadFromDisk(key: String) -> NSImage? {
        guard let url = fileURL(for: key), let data = try? Data(contentsOf: url) else { return nil }
        return NSImage(data: data)
    }

    private func saveToDisk(_ png: Data, key: String) {
        guard let directory, let url = fileURL(for: key) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: url, options: .atomic)
    }
}
