import Combine
import Foundation

/// Downloads the web videos of clips ahead, so that they play at once, and keeps their files in the
/// web video cache for as long as there is a clip of them.
@MainActor
final class ClipDownloads {
    typealias Download = (_ url: URL, _ report: @escaping @Sendable (WebVideoDownloadState) -> Void) async throws -> WebVideoDownloadResult

    /// At once; the others wait.
    private static let limit = 2

    /// How far each video is, by its link. Those that are there, or were not asked for yet, are left out.
    private(set) var states: [URL: WebVideoDownloadState] = [:]
    /// Sent after `states` changed.
    let changes = PassthroughSubject<Void, Never>()
    /// A video is there.
    var onDone: (_ link: URL, _ file: URL, _ title: String) -> Void = { _, _, _ in }

    private let download: Download
    private let cache: WebVideoCache
    private var tasks: [URL: Task<Void, Never>] = [:]
    private var waiting: [URL] = []
    /// By the file they keep.
    private var leases: [URL: WebVideoCacheLease] = [:]

    init(cache: WebVideoCache = .shared, download: Download? = nil) {
        self.cache = cache
        let service = WebVideoDownloadService(cache: cache)
        self.download = download ?? { url, report in try await service.download(urlString: url.absoluteString, onStateChange: report) }
    }

    /// Downloads those that neither are on their way nor failed, and stops those not asked for any more.
    func want(_ links: [URL]) {
        let wanted = Set(links)
        var didChange = false
        for (link, _) in states where !wanted.contains(link) {
            tasks.removeValue(forKey: link)?.cancel()
            states[link] = nil
            didChange = true
        }
        waiting.removeAll { !wanted.contains($0) }
        for link in links where states[link] == nil {
            states[link] = .validating
            waiting.append(link)
            didChange = true
        }
        startNext()
        if didChange { changes.send() }
    }

    /// Lets one that failed be tried again.
    func forgetFailure(of link: URL) {
        if case .failed? = states[link] { states[link] = nil }
    }

    private func startNext() {
        while tasks.count < Self.limit, !waiting.isEmpty {
            let link = waiting.removeFirst()
            let download = download
            let cache = cache
            tasks[link] = Task { [weak self] in
                let result: Result<WebVideoDownloadResult, Error>
                do {
                    result = .success(try await download(link) { state in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.report(state, of: link) } }
                    })
                } catch {
                    result = .failure(error)
                }
                guard let self, !Task.isCancelled else {
                    if case .success(let done) = result, let lease = done.cacheLease { cache.releaseLease(lease) }
                    return
                }
                self.finish(link, result)
            }
        }
    }

    private func report(_ state: WebVideoDownloadState, of link: URL) {
        // One that ended may still have some to tell.
        guard tasks[link] != nil, states[link] != state else { return }
        states[link] = state
        changes.send()
    }

    private func finish(_ link: URL, _ result: Result<WebVideoDownloadResult, Error>) {
        tasks[link] = nil
        switch result {
        case .success(let done):
            states[link] = nil
            let file = done.localURL.standardizedFileURL
            if let lease = done.cacheLease {
                if let old = leases.updateValue(lease, forKey: file) { cache.releaseLease(old) }
            }
            onDone(link, file, done.title)
        case .failure(let error):
            states[link] = .failed(error.localizedDescription)
        }
        changes.send()
        startNext()
    }

    /// Keeps these files of the cache from being removed, and no others.
    func keep(_ files: Set<URL>) {
        for (file, lease) in leases where !files.contains(file) {
            leases[file] = nil
            cache.releaseLease(lease)
        }
        for file in files where leases[file] == nil { leases[file] = cache.acquireLease(for: file) }
    }
}
