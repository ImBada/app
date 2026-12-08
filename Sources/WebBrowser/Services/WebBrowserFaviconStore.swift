import AppKit
import Combine

/// Site icons for Web Browser bookmarks, keyed by host (`youtube.com`). An icon comes from the
/// address Chromium reports for a visited page, or `https://<host>/favicon.ico` as a fallback,
/// and is cached on disk as a 64×64 PNG.
///
/// Not an `ObservableObject`: a list of many sites gets their icons one by one, and each arrival
/// redraws only the views showing that site (`iconChanges`), not every icon on screen.
@MainActor
final class WebBrowserFaviconStore {
    static let shared = WebBrowserFaviconStore()

    private(set) var icons: [String: NSImage] = [:]
    /// The host whose icon changed.
    let iconChanges = PassthroughSubject<String, Never>()

    private nonisolated static let iconSide = 64
    private nonisolated static let maxDownloadBytes = 1_000_000

    /// Icon address a visited page reported, per host.
    private var knownIconURLs: [String: URL] = [:]
    /// Hosts whose icon already came from a page-reported address this session. Later reports
    /// (unread badges, animated icons, other apps on the same host) keep that icon.
    private var pageReportedHosts: Set<String> = []
    private var inFlight: Set<String> = []
    private var unavailable: Set<String> = []
    /// Hosts with no cached icon, found by a request that may not download one. Such requests
    /// do not read the disk for them again.
    private var uncached: Set<String> = []
    /// Hosts whose disk read was started by a request that may not download, and later asked
    /// for by one that may, with that request's page: a miss then downloads for that page.
    private var downloadsAfterDiskRead: [String: URL] = [:]
    /// Hosts whose cached file was read this session.
    private var diskChecked: Set<String> = []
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
    /// to the store, so it finishes even if the view that asked goes away. The file is read off the
    /// main actor: a list of many sites asks for many icons as it scrolls.
    ///
    /// Without `allowsDownload`, the only download is of an address a page reported this session:
    /// the history list does not contact the sites in it just because they are shown.
    func loadIcon(for pageURL: URL?, allowsDownload: Bool = true) {
        guard let pageURL, let key = Self.key(for: pageURL), icons[key] == nil,
              !unavailable.contains(key) else { return }
        if inFlight.contains(key) {
            if allowsDownload { downloadsAfterDiskRead[key] = pageURL }
            return
        }
        if uncached.contains(key) {
            // Its file was found missing this session: a request that may download goes straight
            // to the download.
            guard allowsDownload else { return }
            uncached.remove(key)
            if let source = knownIconURLs[key] ?? Self.fallbackIconURL(for: pageURL) {
                startFetch(source, key: key)
            } else {
                unavailable.insert(key)
            }
            return
        }
        inFlight.insert(key)
        let file = fileURL(for: key)
        let reportedBefore = knownIconURLs[key]
        Task { [weak self] in
            let png = await Self.readIcon(at: file)
            self?.finishDiskLoad(
                key: key, pageURL: pageURL, image: png.flatMap(NSImage.init(data:)),
                reportedBefore: reportedBefore, allowsDownload: allowsDownload
            )
        }
    }

    private func setIcon(_ image: NSImage, for key: String) {
        icons[key] = image
        iconChanges.send(key)
    }

    private func finishDiskLoad(key: String, pageURL: URL, image: NSImage?, reportedBefore: URL?, allowsDownload: Bool) {
        inFlight.remove(key)
        diskChecked.insert(key)
        // The page of a request that may download: a history row's own address is not asked.
        let downloadPage = allowsDownload ? pageURL : downloadsAfterDiskRead[key]
        downloadsAfterDiskRead.removeValue(forKey: key)
        if let image, icons[key] == nil { setIcon(image, for: key) }
        let reported = knownIconURLs[key]
        // A page reported its icon while the file was read; it replaces the cached one, as it
        // does when reported at any other time.
        if let reported, reported != reportedBefore, !pageReportedHosts.contains(key) {
            startFetch(reported, key: key)
            return
        }
        guard icons[key] == nil else { return }
        if let reported {
            startFetch(reported, key: key)
            return
        }
        guard Self.fallbackIconURL(for: pageURL) != nil else {
            unavailable.insert(key)
            return
        }
        guard let downloadPage, let fallback = Self.fallbackIconURL(for: downloadPage) else {
            uncached.insert(key)
            return
        }
        startFetch(fallback, key: key)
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
        let file = fileURL(for: key)
        Task { [weak self] in
            let png = await Self.downloadIconPNG(from: iconURL, session: session)
            if let png, let file { await Self.writeIcon(png, to: file) }
            self?.finishFetch(iconURL, key: key, png: png)
        }
    }

    private func finishFetch(_ iconURL: URL, key: String, png: Data?) {
        inFlight.remove(key)
        // Asked for while this download ran, which covered it.
        downloadsAfterDiskRead.removeValue(forKey: key)
        let isPageReported = knownIconURLs[key] == iconURL
        if let png, let image = NSImage(data: png) {
            setIcon(image, for: key)
            if isPageReported { pageReportedHosts.insert(key) }
        }
        // A page reported its icon while another address was downloading.
        if !isPageReported, let reported = knownIconURLs[key], !pageReportedHosts.contains(key) {
            unavailable.remove(key)
            startFetch(reported, key: key)
            return
        }
        guard icons[key] == nil else { return }
        // The download failed before the cached file was read (a page reported a new address
        // first): the icon from an earlier session is shown rather than none.
        guard diskChecked.insert(key).inserted, let file = fileURL(for: key) else {
            unavailable.insert(key)
            return
        }
        inFlight.insert(key)
        Task { [weak self] in
            let png = await Self.readIcon(at: file)
            self?.finishCachedReadAfterFailedFetch(iconURL, key: key, image: png.flatMap(NSImage.init(data:)))
        }
    }

    private func finishCachedReadAfterFailedFetch(_ failedURL: URL, key: String, image: NSImage?) {
        inFlight.remove(key)
        downloadsAfterDiskRead.removeValue(forKey: key)
        if let image, icons[key] == nil { setIcon(image, for: key) }
        // A page reported another address while the file was read.
        if let reported = knownIconURLs[key], reported != failedURL, !pageReportedHosts.contains(key) {
            unavailable.remove(key)
            startFetch(reported, key: key)
            return
        }
        if icons[key] == nil { unavailable.insert(key) }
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

    /// Off the main actor.
    private nonisolated static func readIcon(at url: URL?) async -> Data? {
        guard let url else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Off the main actor.
    private nonisolated static func writeIcon(_ png: Data, to url: URL) async {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? png.write(to: url, options: .atomic)
    }
}
