import AppKit
import Combine

/// What is known of the files cues open: where they are, how long, and their hot cues. Read off
/// the main thread, so a slow or missing disk never holds up a cue.
@MainActor
final class CueFiles {
    struct Info: Equatable, Sendable {
        /// Nil: the file is gone.
        let url: URL?
        /// Another one at the same place is another file.
        var modified: Date?
        var isStill = false
        /// Nil when it could not be read.
        var duration: Double?
        var hotCues: [Double?] = HotCueSlots.empty

        /// Whether opening it asks first (`MediaLoadPreflight`).
        @MainActor var asksBeforeOpening: Bool {
            guard url != nil, !isStill else { return false }
            guard let duration, duration.isFinite, duration > 0 else { return true }
            return duration >= MediaLoadPreflight.warningDuration
        }

        fileprivate static func read(_ file: CueFile, last: Info?) -> Info {
            guard let url = file.resolve() else { return Info(url: nil) }
            var info = Info(url: url)
            info.modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            info.isStill = MediaFileSupport.kind(for: url).isStillVisual
            guard !info.isStill else { return info }
            info.duration = last?.url == url && last?.modified == info.modified && last?.duration != nil ? last?.duration : MediaDurationProbe.duration(of: url)
            info.hotCues = WaveformCache.loadHotCues(for: url)
            return info
        }
    }

    private(set) var infos: [CueFile: Info] = [:]
    let changes = PassthroughSubject<Void, Never>()
    private(set) var files: Set<CueFile> = []
    private var isReading = false
    private var readsAgain = false
    private var subscriptions: Set<AnyCancellable> = []
    private static let queue = DispatchQueue(label: "com.bada.VJDeck.cue-files", qos: .userInitiated)

    init() {
        let center = NotificationCenter.default
        center.publisher(for: WaveformCache.hotCuesDidChange)
            .merge(with: center.publisher(for: NSApplication.didBecomeActiveNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.read() }
            .store(in: &subscriptions)
    }

    func follow(_ files: Set<CueFile>) {
        guard files != self.files else { return }
        self.files = files
        infos = infos.filter { files.contains($0.key) }
        read()
    }

    /// Looks again: a file or its disk may have gone or come back.
    func read() {
        guard !files.isEmpty else { return }
        guard !isReading else {
            readsAgain = true
            return
        }
        isReading = true
        let (files, last) = (files, infos)
        Self.queue.async { [weak self] in
            // One by one: a slow disk holds up only its own files, and those after them.
            for file in files {
                let info = Info.read(file, last: last[file])
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.didRead(info, of: file) } }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finishReading(files) } }
        }
    }

    private func didRead(_ info: Info, of file: CueFile) {
        guard files.contains(file), infos[file] != info else { return }
        infos[file] = info
        changes.send()
    }

    private func finishReading(_ read: Set<CueFile>) {
        isReading = false
        guard readsAgain || read != files else { return }
        readsAgain = false
        self.read()
    }
}
