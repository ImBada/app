import CoreMedia
import CoreVideo
import QuartzCore
import XCTest

final class DeckFrameOutputTests: XCTestCase {
    private let media = VideoItem(url: TestPaths.fixture("core-red-silent.mp4"),
                                  duration: CMTime(seconds: 10, preferredTimescale: 600))

    private func output() -> DeckFrameOutput {
        DeckFrameOutput(playerService: VideoPlayerService(), renderer: nil, syphonService: nil, fxAudio: FXAudioListener())
    }

    private func picture() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer)
        return try XCTUnwrap(buffer)
    }

    private func show(_ picture: CVPixelBuffer, loadID: Int, on output: DeckFrameOutput) {
        output.setExpectedCallbackLoadID(loadID)
        XCTAssertTrue(output.showLoadedMedia(media, firstFrame: picture, loadID: loadID))
    }

    /// Renderers keep a still's canvas by it.
    func testAPicturesOwnerIsItsDeck() throws {
        let first = output(), second = output()
        show(try picture(), loadID: 1, on: first)
        show(try picture(), loadID: 1, on: second)
        let owner = try XCTUnwrap(first.copyMediaFrameSnapshot().sourceID).owner
        XCTAssertNotEqual(second.copyMediaFrameSnapshot().sourceID?.owner, owner)
        show(try picture(), loadID: 2, on: first)
        XCTAssertEqual(first.copyMediaFrameSnapshot().sourceID?.owner, owner)
    }

    /// Once a load is no longer expected, a frame of it that was on its way must not replace the
    /// picture held for the next file.
    func testNoLateFrameReplacesAHeldPicture() throws {
        let output = output()
        let pictures = [try picture(), try picture()]
        let isDone = NSLock()
        var done = false
        let decoder = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: decoder) {
            var frame = 0
            while !isDone.withLock({ done }) {
                _ = output.storeOutputPixelBuffer(pictures[frame % 2], at: .zero, loadID: 1)
                frame += 1
            }
        }
        for turn in 0..<20_000 {
            show(pictures[0], loadID: 1, on: output)
            output.setExpectedCallbackLoadID(nil)
            output.clearMedia(holdsPicture: true, wasPlaying: true)
            let held = output.copyMediaFrameSnapshot().pixelBuffer
            guard held != nil, (0..<20).allSatisfy({ _ in output.copyMediaFrameSnapshot().pixelBuffer === held }) else {
                XCTFail("the held picture changed (\(turn))")
                break
            }
        }
        isDone.withLock { done = true }
        decoder.wait()
    }

    /// Everything a deck draws with goes once it is closed and let go, though its effects ask it for
    /// frames for other decks.
    @MainActor
    func testAClosedDeckIsReleased() async throws {
        weak var releasedDeck: PlayerViewModel?
        weak var releasedOutput: DeckFrameOutput?
        weak var releasedEffects: DeckFXOutput?
        weak var releasedRenderer: MetalRenderer?
        weak var releasedPlayer: VideoPlayerService?
        weak var releasedSyphon: SyphonOutputService?
        do {
            let deck = PlayerViewModel(miniDeckNumber: 108)
            var isClosed = false
            defer { if !isClosed { deck.cleanup() } }
            XCTAssertTrue(deck.loadVideo(url: media.url))
            try await waitUntil("its picture") { deck.frameOutput.copyMediaFrameSnapshot().pixelBuffer != nil }
            deck.setFXChain(FXChain([FXInstance(.invert)]))
            deck.setFXSourceNumber(8)
            try autoreleasepool {
                let layer = CAMetalLayer()
                layer.device = try XCTUnwrap(deck.renderer).device
                layer.drawableSize = CGSize(width: 16, height: 9)
                XCTAssertTrue(deck.frameOutput.renderToLayer(layer, targetTimestamp: 1))
                releasedEffects = try XCTUnwrap(deck.frameOutput.copySourceFrame(at: 1)?.fxOutput)
            }
            XCTAssertNotNil(releasedEffects?.frameSource?(1)?.pixelBuffer)
            releasedDeck = deck
            releasedOutput = deck.frameOutput
            releasedRenderer = deck.renderer
            releasedPlayer = deck.playerService
            releasedSyphon = deck.syphonService

            deck.setFXSourceNumber(nil)
            deck.cleanup()
            isClosed = true
            XCTAssertNil(deck.frameOutput.copyMediaFrameSnapshot().pixelBuffer)
            XCTAssertEqual(releasedSyphon?.isActive, false)
        }
        try await waitUntil("the release") {
            releasedDeck == nil && releasedOutput == nil && releasedEffects == nil && releasedRenderer == nil
                && releasedPlayer == nil && releasedSyphon == nil
        }
    }

    @MainActor
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while CACurrentMediaTime() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(what) did not happen within five seconds")
    }
}
