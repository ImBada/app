import CoreVideo
import Metal

/// One deck's picture for a frame, as the renderers draw it: the decoded pixels or a Syphon
/// texture, how to place them, and the deck's FX output.
struct MediaFrameSnapshot {
    let pixelBuffer: CVPixelBuffer?
    let renderState: MediaRenderState
    let sourceID: MediaRenderSourceID?
    var syphonTexture: MTLTexture?
    var syphonFrameID: UInt64 = 0
    var fxOutput: DeckFXOutput?

    // Still canvases downstream must refresh when FX changes the pixels
    // without a new still, including on each animated tick.
    func sourceID(for result: DeckFXOutput.Result?) -> MediaRenderSourceID? {
        guard let result, var id = sourceID else { return sourceID }
        id.fxRevision = result.revision
        return id
    }
}
