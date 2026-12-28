import Combine
import CoreGraphics
import XCTest

/// Pictures of clips, read without a player.
final class ClipPictureTests: XCTestCase {
    private func color(_ picture: CGImage, x: Double = 0.5, y: Double = 0.5) throws -> (red: Int, green: Int, blue: Int) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let size = CGSize(width: picture.width, height: picture.height)
        context.draw(picture, in: CGRect(x: -x * size.width, y: -y * size.height, width: size.width, height: size.height))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    private let size = CGSize(width: 432, height: 243)

    func testAVideoHasItsPicture() throws {
        let red = try color(try XCTUnwrap(ClipPictureReader.picture(of: TestPaths.fixture("core-red-silent.mp4"), at: nil, fitting: size)))
        XCTAssertGreaterThan(red.red, 180)
        XCTAssertLessThan(max(red.green, red.blue), 80)
        let blue = try color(try XCTUnwrap(ClipPictureReader.picture(of: TestPaths.fixture("core-blue-silent.mp4"), at: 0, fitting: size)))
        XCTAssertGreaterThan(blue.blue, 180)
    }

    func testEveryKindOfPictureCanBeRead() throws {
        for name in ["core-10-bit.mp4", "core-alpha.mov", "core-long-gop.mp4", "core-green-audio.mp4"] {
            let picture = try XCTUnwrap(ClipPictureReader.picture(of: TestPaths.fixture(name), at: nil, fitting: size), name)
            XCTAssertLessThanOrEqual(CGFloat(picture.width), size.width, name)
            XCTAssertLessThanOrEqual(CGFloat(picture.height), size.height, name)
        }
    }

    func testAnImageHasItsPicture() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("still.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let picture = try XCTUnwrap(ClipPictureReader.picture(of: url, at: nil, fitting: size))
        XCTAssertEqual(picture.width, 432)
        XCTAssertEqual(picture.height, 216)
        XCTAssertGreaterThan(try color(picture).green, 200)
    }

    func testWhatHasNoPictureHasNone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        XCTAssertNil(ClipPictureReader.picture(of: url, at: nil, fitting: size), "Gone")
        try Data(repeating: 7, count: 4000).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(ClipPictureReader.picture(of: url, at: nil, fitting: size), "Damaged")
    }

    func testAStripGoesThroughTheWholeVideoInOrder() {
        for name in ["core-long-gop.mp4", "core-long-silent.mp4", "core-red-silent.mp4"] {
            var times: [Double] = []
            var indexes: [Int] = []
            ClipPictureReader.strip(of: TestPaths.fixture(name), count: 8, fitting: size, isWanted: { true }) { index, time, _ in
                indexes.append(index)
                times.append(time)
            }
            XCTAssertEqual(indexes, Array(0..<8), name)
            XCTAssertEqual(times, times.sorted(), name)
        }
        var count = 0
        ClipPictureReader.strip(of: TestPaths.fixture("core-long-gop.mp4"), count: 8, fitting: size, isWanted: { count < 3 }) { _, _, _ in count += 1 }
        XCTAssertEqual(count, 3, "Stops when the pointer is gone")
    }

    /// The decoder is needed for playback: only a short video is read through.
    func testTheStripOfALongVideoIsMadeOfItsKeyframes() throws {
        func times(_ longest: Double) -> [Double] {
            var times: [Double] = []
            ClipPictureReader.strip(of: TestPaths.fixture("core-long-gop.mp4"), count: 8, fitting: size, longestReadThrough: longest, isWanted: { true }) { _, time, _ in times.append(time) }
            return times
        }
        XCTAssertEqual(Set(times(.infinity)).count, 8)
        let keyframes = times(0)
        XCTAssertEqual(keyframes.count, 8)
        XCTAssertLessThan(Set(keyframes).count, 8)
        XCTAssertEqual(try XCTUnwrap(keyframes.first), 0, accuracy: 0.001)
    }

    /// The frame of a video whose frame n is the gray 20 + n.
    private func frame(_ picture: CGImage) throws -> Int { Int((Double(try color(picture).green) * 219 / 255 + 16 - 20).rounded()) }

    /// Their index has the time a keyframe is decoded, which is before the one it is shown at.
    func testPicturesOfVideosWithFramesOutOfOrder() throws {
        for name in ["core-b-frames.mp4", "core-open-gop.mp4", "core-b-frames.ts", "core-mpeg2.ts"] {
            let url = TestPaths.fixture(name)
            let usual = try XCTUnwrap(ClipPictureReader.picture(of: url, at: nil, fitting: size))
            // The first keyframe after 0.6 s; those of MPEG-2 are not known in this kind of file.
            XCTAssertEqual(Double(try frame(usual)), name == "core-mpeg2.ts" ? 20 : 60, accuracy: 2.5, name)
            // The middles of 46 parts come close to every keyframe.
            for (count, longest) in [(24, 30.0), (46, 30), (24, 0)] {
                var last = -1.0
                var times: Set<Double> = []
                var frames: [(Double, CGImage)] = []
                ClipPictureReader.strip(of: url, count: count, fitting: size, longestReadThrough: longest, isWanted: { true }) { _, time, picture in frames.append((time, picture)) }
                XCTAssertEqual(frames.count, count)
                for (time, picture) in frames {
                    XCTAssertGreaterThanOrEqual(time, last, "\(name): never back")
                    last = time
                    times.insert(time)
                    XCTAssertEqual(Double(try frame(picture)), time * 30, accuracy: 2.5, "\(name) at \(time)")
                    let chosen = try XCTUnwrap(ClipPictureReader.picture(of: url, at: time, fitting: size))
                    XCTAssertEqual(Double(try frame(chosen)), time * 30, accuracy: 2.5, "\(name) chosen at \(time)")
                }
                if longest == 0 { XCTAssertGreaterThan(times.count, 1, name) } else { XCTAssertGreaterThan(times.count, count - 3, name) }
            }
        }
    }

    /// Such a file lists its keyframes only once they are looked for.
    func testTheStripOfAMatroskaVideoGoesThroughIt() throws {
        let url = TestPaths.fixture("core-b-frames.mkv")
        for (longest, count) in [(0.0, 3), (30, 24)] {
            var times: Set<Double> = []
            ClipPictureReader.strip(of: url, count: 24, fitting: size, longestReadThrough: longest, isWanted: { true }) { _, time, _ in times.insert(time) }
            XCTAssertEqual(times.count, count)
        }
        XCTAssertEqual(Double(try frame(try XCTUnwrap(ClipPictureReader.picture(of: url, at: nil, fitting: size)))), 60, accuracy: 2)
    }

    /// Many clips may be waiting for theirs.
    func testTheUsualPictureIsTheNextKeyframeIfThereIsOne() throws {
        for name in ["core-long-gop.mp4", "core-long-silent.mp4"] {
            let url = TestPaths.fixture(name)
            let duration = try XCTUnwrap(MediaDurationProbe.duration(of: url))
            let usual = ClipPictureReader.usualTime(duration: duration)
            var keyframes: [Double] = []
            ClipPictureReader.strip(of: url, count: 200, fitting: size, longestReadThrough: 0, isWanted: { true }) { _, time, _ in keyframes.append(time) }
            let time = keyframes.first { $0 >= usual && $0 <= duration * 0.9 } ?? usual
            let expected = try XCTUnwrap(ClipPictureReader.picture(of: url, at: time, fitting: size))
            let picture = try XCTUnwrap(ClipPictureReader.picture(of: url, at: nil, fitting: size))
            XCTAssertEqual(picture.dataProvider?.data as Data?, expected.dataProvider?.data as Data?, "\(name) at \(time)")
        }
    }

    /// As when it is taken from the strip as the clip's picture.
    func testAPictureOfTheStripIsTheOneAtItsTime() throws {
        for name in ["core-long-gop.mp4", "core-long-silent.mp4"] {
            var frames: [(Double, CGImage)] = []
            ClipPictureReader.strip(of: TestPaths.fixture(name), count: 5, fitting: size, isWanted: { true }) { _, time, picture in frames.append((time, picture)) }
            XCTAssertEqual(frames.count, 5)
            for (time, picture) in frames {
                let same = try XCTUnwrap(ClipPictureReader.picture(of: TestPaths.fixture(name), at: time, fitting: size))
                XCTAssertEqual(picture.dataProvider?.data as Data?, same.dataProvider?.data as Data?, "\(name) at \(time)")
            }
        }
    }

    /// Asked for again after each one, as the window does.
    @MainActor
    func testMorePicturesInSightThanAreKeptAreReadOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let first = directory.appendingPathComponent("0.png")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(first as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let keys = try (0..<200).map { index in
            let url = directory.appendingPathComponent("\(index).png")
            if index > 0 { try FileManager.default.copyItem(at: first, to: url) }
            return ClipPictures.Key(url: url)
        }
        let pictures = ClipPictures()
        var count = 0
        let subscription = pictures.changes.sink {
            count += 1
            pictures.want(keys, for: self)
        }
        defer { subscription.cancel() }
        pictures.want(keys, for: self)
        for _ in 0..<1000 where count < 200 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(count, 200)
        XCTAssertTrue(keys.allSatisfy { pictures.picture($0) != nil })

        // Out of sight, the oldest go for one more.
        let one = ClipPictures.Key(url: TestPaths.fixture("core-red-silent.mp4"))
        subscription.cancel()
        pictures.want(Array(keys[100...]), for: self)
        pictures.want([one], for: self)
        for _ in 0..<500 where pictures.picture(one) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(keys.filter { pictures.picture($0) != nil }.count, 159)
        XCTAssertTrue(keys[100...].allSatisfy { pictures.picture($0) != nil })
    }

    @MainActor
    func testPicturesAreReadOnceAndTheOnesThatFailAreTriedAgainLater() async throws {
        let pictures = ClipPictures()
        let there = ClipPictures.Key(url: TestPaths.fixture("core-red-silent.mp4"))
        let gone = ClipPictures.Key(url: URL(fileURLWithPath: "/nowhere.mp4"))
        pictures.want([there, gone], for: self)
        for _ in 0..<500 where pictures.picture(there) == nil || !pictures.hasFailed(gone) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(pictures.picture(there))
        XCTAssertTrue(pictures.hasFailed(gone))
        pictures.retry()
        XCTAssertFalse(pictures.hasFailed(gone))

        pictures.wantStrip(of: there, for: self)
        for _ in 0..<500 where pictures.stripFrame(of: there, at: 0) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(pictures.stripFrame(of: there, at: 1))
    }

    @MainActor
    func testPicturesAreThereAgainAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipPictureStore(folder: directory.appendingPathComponent("pictures"))
        let clip = directory.appendingPathComponent("clip.mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-red-silent.mp4"), to: clip)
        let date = Date(timeIntervalSinceReferenceDate: 1000.25)
        func read(_ key: ClipPictures.Key) async throws -> CGImage? {
            let pictures = ClipPictures(store: store)
            pictures.want([key], for: self)
            for _ in 0..<500 where pictures.picture(key) == nil && !pictures.hasFailed(key) { try await Task.sleep(for: .milliseconds(10)) }
            return pictures.picture(key)
        }
        var saved: [String] { (try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? [] }

        let key = ClipPictures.Key(url: clip, modified: date)
        _ = try await read(key)
        XCTAssertEqual(saved.count, 1)
        // Not read from the video any more.
        try Data().write(to: clip)
        let again = try await read(key)
        let red = try color(try XCTUnwrap(again))
        XCTAssertGreaterThan(red.red, 180)
        XCTAssertLessThan(max(red.green, red.blue), 80)

        // Another file at the same place, and another time, have their own.
        try FileManager.default.removeItem(at: clip)
        try FileManager.default.copyItem(at: TestPaths.fixture("core-blue-silent.mp4"), to: clip)
        let changed = try await read(.init(url: clip, modified: date.addingTimeInterval(0.5)))
        XCTAssertGreaterThan(try color(try XCTUnwrap(changed)).blue, 180)
        let chosen = try await read(.init(url: clip, modified: date, time: 0.1))
        XCTAssertGreaterThan(try color(try XCTUnwrap(chosen)).blue, 180)
        XCTAssertEqual(saved.count, 3)

        // A damaged one is made again.
        let file = store.url(of: clip, modified: date, time: 0.1)
        try Data([1, 2, 3]).write(to: file)
        let repaired = try await read(.init(url: clip, modified: date, time: 0.1))
        XCTAssertNotNil(repaired)
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 100)
    }

    func testOnlyTheSavedPicturesThatWereUsedLastStay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipPictureStore(folder: directory, limit: 2)
        let picture = try XCTUnwrap(ClipPictureReader.picture(of: TestPaths.fixture("core-alpha.mov"), at: nil, fitting: size))
        let files = (0..<4).map { store.url(of: URL(fileURLWithPath: "/\($0).mp4"), modified: .distantPast, time: nil) }
        for (index, file) in files.enumerated() {
            store.save(picture, to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index) * 60 - 3600)], ofItemAtPath: file.path)
        }
        XCTAssertNotNil(store.picture(at: files[0]))
        store.trim()
        XCTAssertEqual(files.map { FileManager.default.fileExists(atPath: $0.path) }, [true, false, false, true])
    }
}
