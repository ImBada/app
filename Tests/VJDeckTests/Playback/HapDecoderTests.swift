import CoreMedia
import CoreVideo
import IOSurface
import Metal
import XCTest

final class HapDecoderTests: XCTestCase {
    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice()?.supportsBCTextureCompression == true else {
            throw XCTSkip("This GPU has no BC textures, as in a virtual machine")
        }
    }

    // MARK: Packets

    private func section(_ type: UInt8, _ content: [UInt8], isLong: Bool = false) -> [UInt8] {
        let size = withUnsafeBytes(of: UInt32(content.count).littleEndian, Array.init)
        return isLong || content.isEmpty ? [0, 0, 0, type] + size + content : size.prefix(3) + [type] + content
    }

    /// The first and last pixel, as BGRA, and whether the picture is marked to have alpha.
    private func decode(_ packet: [UInt8], width: Int = 8, height: Int = 4) throws -> (first: [Int], last: [Int], hasAlpha: Bool)? {
        let decoder = try XCTUnwrap(HapDecoder(width: width, height: height))
        guard let picture = packet.withUnsafeBytes({ decoder.picture(from: $0) }) else { return nil }
        XCTAssertEqual(CVPixelBufferGetWidth(picture), width)
        XCTAssertEqual(CVPixelBufferGetHeight(picture), height)
        return (HapClip.pixel(of: picture, x: 0, y: 0), HapClip.pixel(of: picture, x: width - 1, y: height - 1),
                SoftwareFrameConverter.hasAlpha(picture))
    }

    private func check(_ actual: [Int]?, _ expected: [Int], file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { return XCTFail("No picture", file: file, line: line) }
        for (value, wanted) in zip(actual, expected) {
            XCTAssertEqual(value, wanted, accuracy: 2, "\(actual) is not \(expected)", file: file, line: line)
        }
    }

    /// Two blocks: red, then green.
    private let bc1: [UInt8] = [0x00, 0xF8, 0, 0, 0, 0, 0, 0] + [0xE0, 0x07, 0, 0, 0, 0, 0, 0]
    private func bc3(alpha: UInt8, _ color: [UInt8] = [0x00, 0xF8]) -> [UInt8] {
        let block = [alpha, alpha, 0, 0, 0, 0, 0, 0] + color + [0, 0, 0, 0, 0, 0]
        return block + block
    }

    func testEveryKindOfTexture() throws {
        // Hap has no alpha, and its picture is not marked as if it had.
        let hap = try XCTUnwrap(decode(section(0xAB, bc1)))
        check(hap.first, [0, 0, 255, 255])
        check(hap.last, [0, 255, 0, 255])
        XCTAssertFalse(hap.hasAlpha)

        // The color of Hap Alpha is not multiplied yet.
        let alpha = try XCTUnwrap(decode(section(0xAE, bc3(alpha: 128))))
        check(alpha.first, [0, 0, 128, 128])
        XCTAssertTrue(alpha.hasAlpha)

        // Hap Q: luma in alpha, Co and Cg around 128, and a scale of 1 for a blue of 0.
        // Luma 128, Co 132 - 128 (a red of 16 in 5 bits), Cg 130 - 128 (a green of 32 in 6 bits).
        let q = try XCTUnwrap(decode(section(0xAF, bc3(alpha: 128, [0x00, 0x84]))))
        check(q.first, [128 - 4 - 2, 128 + 2, 128 + 4 - 2, 255])
        XCTAssertFalse(q.hasAlpha)

        // Hap Q Alpha: the alpha is the second texture.
        let block: [UInt8] = [64, 64, 0, 0, 0, 0, 0, 0]
        let qAlpha = try XCTUnwrap(decode(section(0x0D, section(0xAF, bc3(alpha: 128, [0x00, 0x84])) + section(0xA1, block + block))))
        check(qAlpha.first, [31, 33, 32, 64])
        XCTAssertTrue(qAlpha.hasAlpha)

        // Hap Alpha-Only, shown in gray.
        try check(decode(section(0xA1, block + block))?.first, [64, 64, 64, 255])

        // Hap R. Mode 6: 7 bits for both ends of red, green, blue and alpha, then their lowest bits.
        var low: UInt64 = 1 << 6
        for (index, value) in [127, 127, 0, 0, 0, 0, 64, 64].enumerated() { low |= UInt64(value) << (7 + 7 * index) }
        let r = withUnsafeBytes(of: low.littleEndian, Array.init) + [UInt8](repeating: 0, count: 8)
        let hapR = try XCTUnwrap(decode(section(0xAC, r + r)))
        check(hapR.first, [0, 0, 127, 128])
        XCTAssertTrue(hapR.hasAlpha)
    }

    func testChunksAndLongSections() throws {
        let snappy: [UInt8] = [8, 7 << 2] + bc1[0..<8]
        func packet(sizes: [Int], _ tables: [UInt8] = [], data: [UInt8]) -> [UInt8] {
            let sizes = sizes.flatMap { withUnsafeBytes(of: UInt32($0).littleEndian, Array.init) }
            return section(0xCB, section(0x01, section(0x02, [0x0B, 0x0A]) + section(0x03, sizes) + tables) + data, isLong: true)
        }
        let picture = try XCTUnwrap(decode(packet(sizes: [snappy.count, 8], data: snappy + bc1[8...])))
        check(picture.first, [0, 0, 255, 255])
        check(picture.last, [0, 255, 0, 255])

        // Not in a row.
        let offsets = section(0x04, [UInt8(8), 0, 0, 0, 0, 0, 0, 0])
        let turned = try XCTUnwrap(decode(packet(sizes: [snappy.count, 8], offsets, data: bc1[8...] + snappy)))
        check(turned.first, [0, 0, 255, 255])
        check(turned.last, [0, 255, 0, 255])

        XCTAssertNil(try decode(packet(sizes: [snappy.count, 9], data: snappy + bc1[8...])))
        XCTAssertNil(try decode(packet(sizes: [Int(UInt32.max), 8], data: snappy + bc1[8...])))
    }

    func testADamagedPacketGivesNoPicture() throws {
        for packet in [[], [1], section(0xAB, []), section(0xAB, Array(bc1.dropLast())), section(0xAB, bc1 + [0]),
                       Array(section(0xAB, bc1).dropLast()), section(0x9B, bc1), section(0xA2, bc1), section(0x0D, []), section(0xCB, bc1)] as [[UInt8]] {
            XCTAssertNil(try decode(packet), "\(packet)")
        }
        // Whatever the bytes are, it stays within them.
        let context = try XCTUnwrap(AuxiliaryDecodeContext.open(url: HapClip.url))
        defer { context.close() }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        XCTAssertGreaterThanOrEqual(av_read_frame(context.formatCtx, packet), 0)
        let read = try XCTUnwrap(packet).pointee
        let good = Array(UnsafeBufferPointer(start: read.data, count: Int(read.size)))
        let decoder = try XCTUnwrap(HapDecoder(width: 62, height: 34))
        XCTAssertNotNil(good.withUnsafeBytes { decoder.picture(from: $0) })
        var random = SystemRandomNumberGenerator()
        for _ in 0..<500 {
            var damaged = good
            // Mostly the tables and the Snappy part, in the first bytes.
            for _ in 0..<3 { damaged[Int.random(in: 0..<60, using: &random)] = .random(in: 0...255, using: &random) }
            if Bool.random(using: &random) { damaged.removeLast(.random(in: 1..<good.count, using: &random)) }
            _ = damaged.withUnsafeBytes { decoder.picture(from: $0) }
        }
    }

    func testFreesThePicturesNoOneUses() async throws {
        let decoder = try XCTUnwrap(HapDecoder(width: 8, height: 4))
        let packet = section(0xAB, bc1)
        func decode() throws -> CVPixelBuffer { try XCTUnwrap(packet.withUnsafeBytes { decoder.picture(from: $0) }) }
        var picture: CVPixelBuffer? = try decode()
        let id = try IOSurfaceGetID(XCTUnwrap(CVPixelBufferGetIOSurface(picture)).takeUnretainedValue())
        decoder.releaseUnusedPictures()
        XCTAssertNotNil(IOSurfaceLookup(id))
        picture = nil
        try await wait { IOSurfaceLookup(id) == nil }
        XCTAssertNoThrow(try decode())
    }

    // MARK: Snappy

    private func unsnap(_ bytes: [UInt8]) -> [UInt8]? {
        let size = VJDeckSnappyDecodedSize(bytes, bytes.count)
        guard size >= 0, size < 1 << 20 else { return nil }
        // Bytes around it that must stay as they are.
        var output = [UInt8](repeating: 0xEE, count: Int(size) + 32)
        let isWhole = output.withUnsafeMutableBufferPointer {
            VJDeckSnappyDecode(bytes, bytes.count, $0.baseAddress! + 16, Int(size))
        }
        XCTAssertEqual(output.prefix(16) + output.suffix(16), [UInt8](repeating: 0xEE, count: 32)[...])
        return isWhole ? Array(output[16..<16 + Int(size)]) : nil
    }

    func testSnappyCopies() {
        // Copies that repeat what they write, for every distance and length around the steps they take.
        for offset in 1...20 {
            let start = (0..<UInt8(offset)).map { $0 + 1 }
            for length in [1, 4, 7, 8, 15, 16, 17, 33, 64] {
                for rest in [0, 3, 40] {
                    let total = offset + length + rest
                    let tail = [UInt8](repeating: 0x77, count: rest)
                    var packed = total > 127 ? [UInt8(total & 127) | 128, UInt8(total >> 7)] : [UInt8(total)]
                    packed += [UInt8(offset - 1) << 2] + start + [UInt8(length - 1) << 2 | 2, UInt8(offset), 0]
                    if rest > 0 { packed += [UInt8(rest - 1) << 2] + tail }
                    let expected = start + (0..<length).map { start[$0 % offset] } + tail
                    XCTAssertEqual(unsnap(packed), expected, "\(length) from \(offset) back")
                }
            }
        }
        // The one byte and four byte distances, and a literal with its length in the next bytes.
        XCTAssertEqual(unsnap([8, 3 << 2, 1, 2, 3, 4, 0x01, 4]), [1, 2, 3, 4, 1, 2, 3, 4])
        XCTAssertEqual(unsnap([8, 3 << 2, 1, 2, 3, 4, 3 << 2 | 3, 4, 0, 0, 0]), [1, 2, 3, 4, 1, 2, 3, 4])
        let long = (0..<300).map { UInt8($0 & 255) }
        XCTAssertEqual(unsnap([0xAC, 0x02, 61 << 2, 0x2B, 0x01] + long), long)
        XCTAssertEqual(unsnap([0]), [])
    }

    func testDamagedSnappy() {
        for bytes in [[], [0x80], [4, 3 << 2, 1, 2], [4, 0x01, 1], [5, 3 << 2, 1, 2, 3, 4], [3, 3 << 2, 1, 2, 3, 4],
                      [8, 3 << 2, 1, 2, 3, 4, 0x01, 5], [8, 3 << 2, 1, 2, 3, 4, 0x01, 0], [4, 63 << 2, 255, 255, 255, 255, 1],
                      [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 1]] as [[UInt8]] {
            XCTAssertNil(unsnap(bytes), "\(bytes)")
        }
    }

    // MARK: Files

    func testReadsAFile() throws {
        let context = try XCTUnwrap(AuxiliaryDecodeContext.open(url: HapClip.url))
        defer { context.close() }
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
        }
        let decoded = try XCTUnwrap(frame)
        var count = 0
        while av_read_frame(context.formatCtx, packet) >= 0 {
            context.decoder.send(packet)
            av_packet_unref(packet)
            XCTAssertTrue(context.decoder.receive(decoded))
            XCTAssertFalse(context.decoder.receive(decoded))
            XCTAssertEqual(Double(decoded.pointee.pts) * av_q2d(context.timeBase), Double(count) / 30, accuracy: 1e-6)
            // Another reference keeps the picture after the first is gone.
            var kept = av_frame_clone(decoded)
            av_frame_unref(decoded)
            let picture = try Unmanaged<CVPixelBuffer>.fromOpaque(XCTUnwrap(kept?.pointee.data.3)).takeUnretainedValue()
            av_frame_free(&kept)
            HapClip.check(picture, is: count)
            count += 1
        }
        XCTAssertEqual(count, 30)
    }

    func testLeavesOutWhatAnEditListCutsOff() throws {
        let context = try XCTUnwrap(AuxiliaryDecodeContext.open(url: HapClip.editedURL))
        defer { context.close() }
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
        }
        let decoded = try XCTUnwrap(frame)
        var expected = Array(3...12) + Array(18...27)
        while av_read_frame(context.formatCtx, packet) >= 0 {
            context.decoder.send(packet)
            av_packet_unref(packet)
            guard context.decoder.receive(decoded) else { continue }
            guard !expected.isEmpty else { return XCTFail("Too many frames") }
            try HapClip.check(Unmanaged<CVPixelBuffer>.fromOpaque(XCTUnwrap(decoded.pointee.data.3)).takeUnretainedValue(),
                              is: expected.removeFirst())
            av_frame_unref(decoded)
        }
        XCTAssertEqual(expected, [])
    }

    func testKnowsAllFramesOfAFile() throws {
        func timestamps(_ url: URL) throws -> [Int64]? {
            let context = try XCTUnwrap(AuxiliaryDecodeContext.open(url: url))
            defer { context.close() }
            return HapDecoder.frameTimestamps(of: context.formatCtx.pointee.streams[Int(context.streamIdx)]!)
        }
        XCTAssertEqual(try timestamps(HapClip.url), (0..<30).map { $0 * 1000 })
        XCTAssertNil(try timestamps(HapClip.editedURL))
        XCTAssertNil(try timestamps(TestPaths.fixture("core-red-silent.mp4")))
    }

    func testEveryFrameIsAKeyframe() async throws {
        let index = KeyframeIndex()
        defer { index.cancel() }
        index.start(url: HapClip.url)
        try await wait { index.timesForTesting.count == 30 }
        XCTAssertEqual(try XCTUnwrap(index.keyframe(before: 0.5, fps: 30)), 14.0 / 30, accuracy: 1e-6)
    }

    func testTheTimelinePreviewSkipsWhatItDoesNotKeep() async throws {
        let preview = TimelinePreview(budgetMB: 500)
        defer { XCTAssertTrue(preview.stop(timeout: .seconds(5))) }
        preview.configure(width: 62, height: 34, durationSec: 1)
        let before = HapClip.decodedCount
        preview.start(url: HapClip.url)
        try await wait { !preview.isDecodingForTesting }
        // At most 12 a second.
        XCTAssertEqual(preview.pictureCountForTesting, 12, accuracy: 1)
        XCTAssertEqual(HapClip.decodedCount - before, 12, accuracy: 2)
    }

    @MainActor
    func testAClipsPicture() throws {
        let picture = try XCTUnwrap(ClipPictureReader.picture(of: HapClip.url, at: 0.5, fitting: CGSize(width: 31, height: 17)))
        XCTAssertEqual(picture.width, 30)
        XCTAssertEqual(picture.height, 16)
    }

    private func wait(_ isDone: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isDone() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// `core-hap.mov`: frame n is red 8n, green 255 - 8n and half transparent.
enum HapClip {
    static var url: URL { TestPaths.fixture("core-hap.mov") }
    /// Its frames 3 to 12 and 18 to 27.
    static var editedURL: URL { TestPaths.fixture("core-hap-edited.mov") }

    static var decodedCount: Int { HapDecoder.pictureCountForTesting.withLock { $0 } }

    static func pixel(of picture: CVPixelBuffer, x: Int, y: Int) -> [Int] {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(picture) else { return [] }
        let start = y * CVPixelBufferGetBytesPerRow(picture) + x * 4
        return (0..<4).map { Int(base.assumingMemoryBound(to: UInt8.self)[start + $0]) }
    }

    static func check(_ picture: CVPixelBuffer, is frame: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(SoftwareFrameConverter.hasAlpha(picture), file: file, line: line)
        for (x, y) in [(0, 0), (31, 17), (61, 33)] {
            let pixel = pixel(of: picture, x: x, y: y)
            guard pixel.count == 4 else { return XCTFail("No pixels", file: file, line: line) }
            // 5 bits of red and 6 of green, times the alpha. The next frame is 4 away.
            let red = Double((8 * frame) >> 3) / 31, green = Double((255 - 8 * frame) >> 2) / 63
            for (value, wanted) in zip(pixel, [0, green * 128, red * 128, 128]) {
                XCTAssertEqual(Double(value), wanted, accuracy: 1, "frame \(frame) at \(x), \(y): \(pixel)", file: file, line: line)
            }
        }
    }
}

/// The player on a HAP file: scrubbing on a paused deck, and reverse playback.
@MainActor
final class HapPlaybackTests: XCTestCase {
    private final class Delegate: VideoPlayerServiceDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _shown: [CVPixelBuffer] = []
        var shown: [CVPixelBuffer] {
            get { lock.withLock { _shown } }
            set { lock.withLock { _shown = newValue } }
        }
        private(set) var firstFrame: CVPixelBuffer?

        func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, saved: SavedMedia?, loadID: Int) { self.firstFrame = firstFrame }
        func playerDidUpdateTime(_ time: CMTime, loadID: Int) {}
        func playerDidChangeState(_ state: PlaybackState, loadID: Int) {}
        #if DEBUG
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {
            shown.append(pixelBuffer)
        }
        #else
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {
            shown.append(pixelBuffer)
        }
        #endif
        func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {}
        func playerWillStartSound(loadID: Int) {}
    }

    private let service = VideoPlayerService()
    private let delegate = Delegate()

    override func tearDown() async throws {
        service.cleanup()
        try await super.tearDown()
    }

    private func load(_ url: URL) async throws {
        guard MTLCreateSystemDefaultDevice()?.supportsBCTextureCompression == true else { throw XCTSkip("No BC textures") }
        service.delegate = delegate
        try await service.loadVideo(
            url: url, kind: .video, loadID: 1,
            settingsSnapshot: AppSettingsSnapshot(normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
                                                  frameCacheMB: 32, timelinePreviewCacheMB: 500),
            outputDevice: .systemDefault
        )
    }

    /// Waits until a paused deck has decoded the frames around the position, and checks that it then rests.
    private func waitForRest(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await Task.sleep(for: .milliseconds(500))
        let count = HapClip.decodedCount
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(HapClip.decodedCount, count, file: file, line: line)
    }

    /// The cache drops the frames farthest from the position that decoding ahead gives it.
    func testDecodesAheadFromWhereItIsPaused() async throws {
        guard MTLCreateSystemDefaultDevice()?.supportsBCTextureCompression == true else { throw XCTSkip("No BC textures") }
        let player = FFmpegInProcessPlayer(loadID: 1, settingsSnapshot: AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault, frameCacheMB: 32, timelinePreviewCacheMB: 500
        ))
        defer { player.cleanup() }
        try await player.loadVideo(url: HapClip.url)
        player.seek(to: CMTime(value: 1, timescale: 2))
        player.play()
        try await Task.sleep(for: .milliseconds(150))
        player.pause()
        // So that all of them are decoded ahead, and none a second time.
        player.bidirectionalCache.flush()
        try await waitForRest()
        XCTAssertGreaterThan(player.bidirectionalCache.currentPosition, 0.55)

        // At rest, the pictures the cache gives up are freed.
        let surfaces = player.bidirectionalCache.framesInRange(from: 0, to: 1).compactMap { $0.toPixelBuffer(pool: nil) }
            .compactMap { CVPixelBufferGetIOSurface($0).map { IOSurfaceGetID($0.takeUnretainedValue()) } }
        XCTAssertGreaterThan(surfaces.count, 20)
        player.bidirectionalCache.flush()
        try await waitForRest()
        XCTAssertLessThan(surfaces.filter { IOSurfaceLookup($0) != nil }.count, 5)
    }

    /// Its frames are not all listed, so the file is read around the position.
    func testRestsOnAFileThatIsRead() async throws {
        try await load(HapClip.editedURL)
        try HapClip.check(XCTUnwrap(delegate.firstFrame), is: 3)
        // A deck decodes ahead from its first pause on.
        service.play()
        try await Task.sleep(for: .milliseconds(100))
        service.pause()
        let before = HapClip.decodedCount
        try await waitForRest()
        XCTAssertGreaterThan(HapClip.decodedCount - before, 10)
        // Frames 3 and 18 start at 0 and 10.
        for (frame, start) in [(8, 5.2), (23, 15.2), (5, 2.2)] {
            delegate.shown = []
            service.seek(to: CMTime(seconds: start / 30, preferredTimescale: 600))
            try await waitForRest()
            try HapClip.check(XCTUnwrap(delegate.shown.last), is: frame)
        }
    }

    func testPlaysAndScrubs() async throws {
        try await load(HapClip.url)
        try HapClip.check(XCTUnwrap(delegate.firstFrame), is: 0)
        service.play()
        try await Task.sleep(for: .milliseconds(400))
        service.pause()
        XCTAssertGreaterThan(delegate.shown.count, 5)
        // The frames around the position are decoded meanwhile, so that each is there at once.
        try await waitForRest()
        for frame in [3, 10, 25] {
            delegate.shown = []
            service.seek(to: CMTime(value: Int64(frame), timescale: 30))
            try HapClip.check(XCTUnwrap(delegate.shown.first), is: frame)
        }

        // Backwards, one keyframe interval, which is one frame, after the other.
        delegate.shown = []
        service.startScrub(rate: -1)
        try await Task.sleep(for: .milliseconds(500))
        service.stopScrub()
        let last = try XCTUnwrap(delegate.shown.last)
        XCTAssertEqual(255 - HapClip.pixel(of: last, x: 0, y: 0)[1] * 2, (25 - 15) * 8, accuracy: 6 * 8)
    }
}
