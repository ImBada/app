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

    /// False for an empty deck.
    var hasPicture: Bool { pixelBuffer != nil || syphonTexture != nil }

    /// The picture may be transparent somewhere by itself: a still, a Syphon frame, or video with
    /// alpha. Its color is premultiplied.
    var carriesAlpha: Bool {
        if syphonTexture != nil { return true }
        guard let pixelBuffer else { return false }
        if YUVPlanes.canHold(pixelBuffer) { return YUVPlanes.hasAlpha(pixelBuffer) }
        return renderState.isStillImage || SoftwareFrameConverter.hasAlpha(pixelBuffer)
    }

    /// Its effects may leave gaps that show what is behind the deck: a keyer, or any chain that
    /// draws on an empty deck. Known before drawing, without a lock.
    var mayShowWhatIsBehind: Bool {
        guard let fxOutput else { return false }
        return fxOutput.producesAlpha || (!hasPicture && fxOutput.drawsAlone)
    }

    // Still canvases downstream must refresh when FX changes the pixels
    // without a new still, including on each animated tick.
    func sourceID(for result: DeckFXOutput.Result?) -> MediaRenderSourceID? {
        guard let result, var id = sourceID else { return sourceID }
        id.fxRevision = result.revision
        return id
    }
}
