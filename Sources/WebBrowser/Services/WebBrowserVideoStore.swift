import CryptoKit
import Foundation

/// Keeps web videos' waveforms, beat grids and cue state on disk, like `WaveformCache` does for
/// files, so a video opened again after a relaunch shows its waveform and grid at once and gets
/// back its cue point, hot cues, markers and playback range.
///
/// Files are named by a SHA-256 of `WebBrowserVideoIdentity` and hold no address, but anyone who
/// knows an address can still tell whether it was saved. Clearing the Web Browser cache removes
/// them all (`removeAll()`). Decoded audio for Auto Sync is never saved: it is ~10 MB a minute.
final class WebBrowserVideoStore: @unchecked Sendable {
    static let shared = WebBrowserVideoStore(directory: defaultDirectory)

    /// The oldest-used files beyond these are removed (a waveform is ~80 KB, a beat grid ~20 KB,
    /// cues well under 1 KB). Beat grids keep as many as waveforms.
    static let maxWaveformFiles = 300
    static let maxCueFiles = 2_000

    /// Cue state of one video; hot cues, markers and the range are normalized (0–1).
    struct Cues: Codable, Equatable {
        var duration: Double
        var cuePointSeconds: Double
        var hotCues: [Double?]
        var markers: [Double]
        var playbackRange: PlaybackRange?

        init(
            duration: Double,
            cuePointSeconds: Double = 0,
            hotCues: [Double?] = HotCueSlots.empty,
            markers: [Double] = [],
            playbackRange: PlaybackRange? = nil
        ) {
            self.duration = duration
            self.cuePointSeconds = cuePointSeconds
            self.hotCues = HotCueSlots.normalized(hotCues)
            self.markers = markers
            self.playbackRange = playbackRange
        }

        /// Nothing set: no file is kept.
        var isEmpty: Bool {
            cuePointSeconds == 0 && !hotCues.contains { $0 != nil } && markers.isEmpty && playbackRange == nil
        }

        private enum CodingKeys: String, CodingKey {
            case duration, cuePointSeconds, hotCues, markers, playbackRange
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            duration = try c.decode(Double.self, forKey: .duration)
            cuePointSeconds = max(0, try c.decodeIfPresent(Double.self, forKey: .cuePointSeconds) ?? 0)
            hotCues = HotCueSlots.normalized(try c.decodeIfPresent([Double?].self, forKey: .hotCues) ?? [])
            markers = (try c.decodeIfPresent([Double].self, forKey: .markers) ?? []).filter(\.isFinite)
            // An unreadable range must not discard the cues with it.
            playbackRange = try? c.decodeIfPresent(PlaybackRange.self, forKey: .playbackRange)
        }
    }

    private static let defaultDirectory: URL? = {
        #if VJDECK_TESTING
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "VJDeck-WebVideoStore-Tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
            isDirectory: true
        )
        #else
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VJDeck/web-videos", isDirectory: true)
        #endif
    }()

    private static let waveformExtension = "waveform"
    private static let cuesExtension = "cues.json"
    private static let beatGridExtension = "beats"

    let directory: URL?
    private let waveformLimit: Int
    private let cueLimit: Int
    private let ioQueue = DispatchQueue(label: "com.bada.VJDeck.web-video-store", qos: .utility)
    private let lock = NSLock()
    /// Cues read or written this session, so a read never sees a file a queued write replaces.
    /// An empty value records that the video has none.
    private var cuesByName: [String: Cues] = [:]
    /// Cue saves not written yet, by file. A range drag saves every frame, so writes are batched.
    private var pendingCueFiles: [String: (file: URL, cues: Cues)] = [:]
    private var isCueFlushScheduled = false
    /// Bumped by `removeAll()`: a batch scheduled before it leaves later saves to their own batch,
    /// which runs after the removal.
    private var cueBatchGeneration = 0
    /// Directory removals queued by `removeAll()` that have not run yet: files on disk until then
    /// belong to the cleared data.
    private var pendingRemovals = 0
    /// Cue files being read without the queue, by name: pruning leaves them alone.
    private var cueReadsInFlight: [String: Int] = [:]
    /// Whether the last `removeAll()` removed everything (read on `ioQueue`).
    private var lastRemovalSucceeded = true
    private static let cueWriteDelay: TimeInterval = 0.5

    init(
        directory: URL?,
        maxWaveformFiles: Int = WebBrowserVideoStore.maxWaveformFiles,
        maxCueFiles: Int = WebBrowserVideoStore.maxCueFiles
    ) {
        self.directory = directory
        waveformLimit = maxWaveformFiles
        cueLimit = maxCueFiles
    }

    // MARK: - Waveforms

    /// The first waveform saved under `keys` whose length matches `duration`. Waits for queued
    /// writes and reads the disk: call it off the main thread.
    func waveform(forKeys keys: [String], duration: Double) -> WaveformData? {
        let files = keys.compactMap { fileURL(forKey: $0, extension: Self.waveformExtension) }
        // On the queue, so a read never sees a file that a queued write or removal replaces.
        return ioQueue.sync {
            for file in files {
                guard let data = try? Data(contentsOf: file),
                      let waveform = Self.decodeWaveform(data),
                      WebBrowserWaveformService.isDurationCompatible(decoded: waveform.duration, browser: duration) else {
                    continue
                }
                Self.touch(file)
                return waveform
            }
            return nil
        }
    }

    func saveWaveform(_ waveform: WaveformData, forKey key: String) {
        guard let file = fileURL(forKey: key, extension: Self.waveformExtension),
              let data = Self.encodeWaveform(waveform) else { return }
        ioQueue.async { [self] in
            guard createDirectory() else { return }
            try? data.write(to: file, options: .atomic)
            prune(extension: Self.waveformExtension, keeping: waveformLimit)
        }
    }

    // MARK: - Beat Grids

    /// A video's beat grid, and the fingerprint of the audio it was found in
    /// (`WebBrowserWaveformService.audioFingerprint`): a video's identity can also name another
    /// video, so the grid is trusted for audio that matches.
    struct StoredBeatGrid: Codable, Equatable {
        var audioFingerprint: String
        var record: BeatGridRecord
    }

    /// The first beat grid saved under `keys` that was found in audio with `audioFingerprint`
    /// (any, when nil); one in another format counts as none. Waits for queued writes and reads
    /// the disk: call it off the main thread.
    func beatGrid(forKeys keys: [String], audioFingerprint: String? = nil) -> StoredBeatGrid? {
        keyedBeatGrid(forKeys: keys, audioFingerprint: audioFingerprint)?.grid
    }

    /// `beatGrid(forKeys:audioFingerprint:)` with the key it was saved under.
    func keyedBeatGrid(forKeys keys: [String], audioFingerprint: String? = nil) -> (key: String, grid: StoredBeatGrid)? {
        let files = keys.compactMap { key in fileURL(forKey: key, extension: Self.beatGridExtension).map { (key, $0) } }
        return ioQueue.sync {
            for (key, file) in files {
                guard let data = try? Data(contentsOf: file),
                      let stored = try? JSONDecoder().decode(StoredBeatGrid.self, from: data),
                      stored.record.version == BeatGridRecord.formatVersion,
                      audioFingerprint == nil || stored.audioFingerprint == audioFingerprint else {
                    continue
                }
                Self.touch(file)
                return (key, stored)
            }
            return nil
        }
    }

    func saveBeatGrid(_ grid: StoredBeatGrid, forKey key: String) {
        guard let file = fileURL(forKey: key, extension: Self.beatGridExtension),
              let data = try? JSONEncoder().encode(grid) else { return }
        ioQueue.async { [self] in
            guard createDirectory() else { return }
            try? data.write(to: file, options: .atomic)
            prune(extension: Self.beatGridExtension, keeping: waveformLimit)
        }
    }

    // MARK: - Cues

    /// The first cues saved under `keys` whose length matches `duration`, with the key they were
    /// found under. Reads at most one small file per key and never waits for the write queue, so
    /// it is fine on the main thread.
    func cues(forKeys keys: [String], duration: Double) -> (key: String, cues: Cues)? {
        for key in keys {
            if let cues = cues(forKey: key, duration: duration) { return (key, cues) }
        }
        return nil
    }

    private func cues(forKey key: String, duration: Double) -> Cues? {
        let name = Self.fileName(forKey: key)
        lock.lock()
        let known = cuesByName[name]
        let isClearing = pendingRemovals > 0
        let generation = cueBatchGeneration
        let readsDisk = known == nil && !isClearing
        if readsDisk { cueReadsInFlight[name, default: 0] += 1 }
        lock.unlock()

        let cues: Cues
        if let known {
            cues = known
            // Read from RAM, but still recently used.
            if !known.isEmpty, let file = fileURL(forKey: key, extension: Self.cuesExtension) {
                ioQueue.async { Self.touch(file) }
            }
        } else if isClearing {
            // The files still on disk are being removed.
            return nil
        } else {
            // Every save of this session is in `cuesByName`, so the file is never older than a
            // queued write; files are replaced atomically.
            let file = fileURL(forKey: key, extension: Self.cuesExtension)
            let loaded = file.flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode(Cues.self, from: $0) }
            if loaded != nil, let file {
                ioQueue.async { Self.touch(file) }
            }
            lock.lock()
            if let count = cueReadsInFlight[name], count > 1 {
                cueReadsInFlight[name] = count - 1
            } else {
                cueReadsInFlight.removeValue(forKey: name)
            }
            if let saved = cuesByName[name] {
                // A save that ran meanwhile is newer than the file.
                cues = saved
            } else if pendingRemovals > 0 || generation != cueBatchGeneration {
                // A clear started (or even finished) during the read: the file belongs to it.
                lock.unlock()
                return nil
            } else {
                cues = loaded ?? Cues(duration: duration)
                cuesByName[name] = cues
            }
            lock.unlock()
        }
        guard !cues.isEmpty,
              WebBrowserWaveformService.isDurationCompatible(decoded: cues.duration, browser: duration) else {
            return nil
        }
        return cues
    }

    /// Saves `cues` for `key`; empty cues remove the file.
    func saveCues(_ cues: Cues, forKey key: String) {
        let name = Self.fileName(forKey: key)
        lock.lock()
        let unchanged = cuesByName[name] == cues || (cues.isEmpty && cuesByName[name]?.isEmpty == true)
        cuesByName[name] = cues
        guard !unchanged, let file = fileURL(forKey: key, extension: Self.cuesExtension) else {
            lock.unlock()
            return
        }
        pendingCueFiles[name] = (file, cues)
        let schedules = !isCueFlushScheduled
        isCueFlushScheduled = true
        let generation = cueBatchGeneration
        lock.unlock()
        guard schedules else { return }
        ioQueue.asyncAfter(deadline: .now() + Self.cueWriteDelay) { [self] in
            writePendingCues(generation: generation)
        }
    }

    /// Writes cue saves still waiting for their batch, before the app quits.
    func flushPendingCues() {
        ioQueue.sync { writePendingCues(generation: nil) }
    }

    /// Runs on `ioQueue`. A scheduled batch passes its generation; nil writes whatever waits.
    private func writePendingCues(generation: Int?) {
        lock.lock()
        if let generation, generation != cueBatchGeneration {
            lock.unlock()
            return
        }
        let pending = pendingCueFiles
        pendingCueFiles.removeAll()
        isCueFlushScheduled = false
        lock.unlock()
        guard !pending.isEmpty else { return }
        var wroteFile = false
        for (file, cues) in pending.values {
            if cues.isEmpty {
                try? FileManager.default.removeItem(at: file)
            } else if createDirectory(), let data = try? JSONEncoder().encode(cues) {
                try? data.write(to: file, options: .atomic)
                wroteFile = true
            }
        }
        if wroteFile {
            prune(extension: Self.cuesExtension, keeping: cueLimit)
        }
    }

    // MARK: - Clearing and Size

    /// Removes every saved waveform, beat grid and cue state. Writes queued earlier are removed too.
    func removeAll() {
        lock.lock()
        cuesByName.removeAll()
        pendingCueFiles.removeAll()
        isCueFlushScheduled = false
        cueBatchGeneration += 1
        guard let directory else {
            lock.unlock()
            return
        }
        pendingRemovals += 1
        // Queued before the lock is released, so no save made after this clear can be written
        // ahead of the removal.
        defer { lock.unlock() }
        ioQueue.async { [self] in
            do {
                try FileManager.default.removeItem(at: directory)
                lastRemovalSucceeded = true
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                lastRemovalSucceeded = true
            } catch {
                lastRemovalSucceeded = !FileManager.default.fileExists(atPath: directory.path)
            }
            lock.lock()
            pendingRemovals -= 1
            lock.unlock()
        }
    }

    /// Waits for queued removals; false if the last `removeAll()` left files behind.
    func didRemoveAll() -> Bool {
        ioQueue.sync { lastRemovalSucceeded }
    }

    /// Bytes the saved files take on disk. Reads the disk: call it off the main thread.
    func allocatedSize() -> Int64 {
        ioQueue.sync {
            guard let directory else { return 0 }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys)
            )) ?? []
            return files.reduce(Int64(0)) { total, file in
                guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else {
                    return total
                }
                return total + Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            }
        }
    }

    /// Waits until queued writes and removals, and batched cue saves, have reached the disk.
    func waitForPendingWrites() {
        flushPendingCues()
    }

    // MARK: - Files

    private static func fileName(forKey key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(forKey key: String, extension fileExtension: String) -> URL? {
        directory?.appendingPathComponent("\(Self.fileName(forKey: key)).\(fileExtension)")
    }

    /// Runs on `ioQueue`.
    private func createDirectory() -> Bool {
        guard let directory else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// Runs on `ioQueue`: marks a file as just used, so pruning removes it last.
    private static func touch(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }

    /// Runs on `ioQueue`: removes the oldest-used files of one kind beyond `limit`.
    private func prune(extension fileExtension: String, keeping limit: Int) {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey]
              ) else { return }
        let matching = files.filter { $0.lastPathComponent.hasSuffix(".\(fileExtension)") }
        guard matching.count > limit else { return }
        let dated = matching.map { file in
            (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
        }
        let oldest = dated.sorted { $0.1 < $1.1 }.prefix(matching.count - limit).map(\.0)
        guard fileExtension == Self.cuesExtension else {
            for file in oldest { try? FileManager.default.removeItem(at: file) }
            return
        }
        // Under the lock, so a save or read cannot land between the check and the removal. Cues
        // read or saved this session are kept (a touch may still be queued behind this prune), and
        // so are those being read right now and those with a save waiting (the newest state).
        lock.lock()
        defer { lock.unlock() }
        for file in oldest {
            let name = String(file.lastPathComponent.dropLast(fileExtension.count + 1))
            guard pendingCueFiles[name] == nil, cuesByName[name]?.isEmpty != false,
                  cueReadsInFlight[name] == nil else { continue }
            try? FileManager.default.removeItem(at: file)
            cuesByName.removeValue(forKey: name)
        }
    }

    // MARK: - Waveform Encoding

    /// Samples and bands as raw little-endian Float32 in a binary property list: about a third the
    /// size of `WaveformData`'s JSON.
    private struct StoredWaveform: Codable {
        static let currentVersion = 1

        let version: Int
        let sampleRate: Double
        let duration: Double
        let samples: Data
        /// low, mid, high per band.
        let bands: Data
    }

    static func encodeWaveform(_ waveform: WaveformData) -> Data? {
        let bandValues = waveform.bands.flatMap { [$0.low, $0.mid, $0.high] }
        let stored = StoredWaveform(
            version: StoredWaveform.currentVersion,
            sampleRate: waveform.sampleRate,
            duration: waveform.duration,
            samples: floatData(waveform.samples),
            bands: floatData(bandValues)
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(stored)
    }

    static func decodeWaveform(_ data: Data) -> WaveformData? {
        guard let stored = try? PropertyListDecoder().decode(StoredWaveform.self, from: data),
              stored.version == StoredWaveform.currentVersion,
              stored.duration.isFinite, stored.duration > 0,
              let samples = floats(from: stored.samples), !samples.isEmpty,
              let bandValues = floats(from: stored.bands), bandValues.count % 3 == 0 else {
            return nil
        }
        let bands = stride(from: 0, to: bandValues.count, by: 3).map {
            FrequencyBand(low: bandValues[$0], mid: bandValues[$0 + 1], high: bandValues[$0 + 2])
        }
        return WaveformData(samples: samples, bands: bands, sampleRate: stored.sampleRate, duration: stored.duration)
    }

    private static func floatData(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for value in values {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func floats(from data: Data) -> [Float]? {
        guard data.count % 4 == 0 else { return nil }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 4).map { offset in
            let bits = UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
            return Float(bitPattern: bits)
        }
    }
}
