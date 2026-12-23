import CoreVideo
import XCTest

final class HEVCConfigurationTests: XCTestCase {
    /// The header of a unit of `type` in `layer`, and `size` bytes after it.
    private func unit(_ type: UInt8, layer: UInt8, size: Int) -> [UInt8] {
        [type << 1 | layer >> 5, layer << 3 | 1] + [UInt8](repeating: 0xAB, count: size)
    }

    private func configuration(_ arrays: [[[UInt8]]]) -> [UInt8] {
        [1] + [UInt8](repeating: 7, count: 21) + [UInt8(arrays.count)] + arrays.flatMap { units in
            [0x80 | units[0][0] >> 1, 0, UInt8(units.count)] + units.flatMap { [0, UInt8($0.count)] + $0 }
        }
    }

    private func withoutUpperLayers(_ bytes: [UInt8]) -> [UInt8]? {
        bytes.withUnsafeBufferPointer(HEVCConfiguration.withoutUpperLayers)
    }

    func testKeepsOnlyTheUnitsOfThePicture() {
        let vps = unit(32, layer: 0, size: 9), sps = unit(33, layer: 0, size: 12), pps = unit(34, layer: 0, size: 5)
        let whole = configuration([
            [vps],
            [sps, unit(33, layer: 1, size: 30)],
            [unit(34, layer: 1, size: 4), pps, unit(34, layer: 32, size: 4)],
            [unit(39, layer: 1, size: 3)],
        ])
        let picture = configuration([[vps], [sps], [pps]])
        XCTAssertEqual(withoutUpperLayers(whole), picture)
        XCTAssertNil(withoutUpperLayers(picture))
        for count in 0..<whole.count {
            XCTAssertNil(withoutUpperLayers(Array(whole.prefix(count))), "cut to \(count) bytes")
        }
        XCTAssertNil(withoutUpperLayers([0, 0, 0, 1] + whole.dropFirst(4)), "not a configuration")
    }

    /// White is 235 and not 216, as VideoToolbox gives it with the alpha layer's units.
    func testTheAlphaLayerLeavesTheBrightnessAlone() throws {
        let context = try XCTUnwrap(AuxiliaryDecodeContext.open(url: TestPaths.fixture("core-alpha.mov")))
        defer { context.close() }
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
        }
        while avcodec_receive_frame(context.codecCtx, frame) != 0 {
            guard av_read_frame(context.formatCtx, packet) >= 0 else {
                avcodec_send_packet(context.codecCtx, nil)
                guard avcodec_receive_frame(context.codecCtx, frame) == 0 else { return XCTFail("No picture") }
                break
            }
            if packet?.pointee.stream_index == context.streamIdx { avcodec_send_packet(context.codecCtx, packet) }
            av_packet_unref(packet)
        }
        guard let picture = frame?.pointee, picture.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let data = picture.data.3 else {
            throw XCTSkip("No VideoToolbox decoder for HEVC with alpha")
        }
        let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(data).takeUnretainedValue()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).load(as: UInt8.self)
        XCTAssertEqual(Double(luma), 235, accuracy: 3)
    }
}
