import Foundation

/// Web Browser data cleared from Settings › Browser.
enum BrowsingDataKind: Identifiable {
    case cookies
    /// Cached images and files.
    case cache

    var id: Self { self }

    fileprivate var cefData: VJDeckCEFBrowsingData {
        switch self {
        case .cookies: return .cookies
        case .cache: return .cache
        }
    }
}

/// Clears the Web Browser's browsing data. Shared so the progress and result outlive the Settings
/// window, which builds a new view each time it opens.
@MainActor
final class WebBrowserBrowsingData: ObservableObject {
    static let shared = WebBrowserBrowsingData()

    /// The data being cleared right now.
    @Published private(set) var clearingKind: BrowsingDataKind?
    @Published private(set) var resultMessage: String?
    /// Bytes on disk used by Chromium's HTTP and code caches and by saved web video waveforms and
    /// cues (`WebBrowserVideoStore`); nil until measured.
    @Published private(set) var diskCacheBytes: Int64?

    var isBusy: Bool { clearingKind != nil }

    func clear(_ kind: BrowsingDataKind) {
        guard clearingKind == nil else { return }
        clearingKind = kind
        resultMessage = nil
        if kind.cefData.contains(.cache) {
            WebBrowserWaveformService.shared.clearSessionCache()
        }
        Task {
            let chromiumCleared = await withCheckedContinuation { continuation in
                VJDeckCEFRuntime.clearBrowsingData(kind.cefData) { success in
                    continuation.resume(returning: success)
                }
            }
            var succeeded = chromiumCleared
            if kind.cefData.contains(.cache), let videoStore = WebBrowserWaveformService.shared.diskStore {
                let videosCleared = await Task.detached(priority: .utility) { videoStore.didRemoveAll() }.value
                succeeded = succeeded && videosCleared
            }
            await refreshDiskCacheSize()
            clearingKind = nil
            switch (kind, succeeded) {
            case (.cookies, true): resultMessage = "Cookies deleted"
            case (.cookies, false): resultMessage = "Some cookies could not be deleted"
            case (.cache, true): resultMessage = "Cache cleared"
            case (.cache, false): resultMessage = "The cache could not be fully cleared"
            }
        }
    }

    func refreshDiskCacheSize() async {
        let directory = VJDeckCEFRuntime.diskCacheDirectoryURL()
        let videoStore = WebBrowserWaveformService.shared.diskStore
        diskCacheBytes = await Task.detached(priority: .utility) {
            let chromium = directory.map(Self.allocatedSize(ofDirectory:)) ?? 0
            return chromium + (videoStore?.allocatedSize() ?? 0)
        }.value
    }

    private nonisolated static func allocatedSize(ofDirectory directory: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }
}
