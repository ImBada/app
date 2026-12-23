import Foundation

/// The chain that takes over from the one it is set with, at a beat (#243): what an effect or a
/// preset waiting for Quantize will change it to.
struct FXChainNext: Sendable {
    let chain: FXChain
    let moment: BeatMoment
}

/// A chain and the one waiting to take over, as the renderer holds them.
struct FXChainTurn: Sendable {
    private(set) var chain: FXChain
    private(set) var next: FXChainNext?

    init(_ chain: FXChain = FXChain(), next: FXChainNext? = nil) {
        self.chain = chain
        self.next = next
    }

    /// The chain a frame that shows at `time` runs. Views show at different times, so around the
    /// moment one may still run the chain before it. Where either must run in playback order
    /// (`FXChain.runsInOrder`), the first frame of the next chain ends the one before for good:
    /// going back would lose the trail or the stored frames just begun.
    mutating func chain(at time: TimeInterval) -> FXChain {
        guard let next, next.moment.hasCome(at: time) else { return chain }
        if chain.runsInOrder || next.chain.runsInOrder { self = FXChainTurn(next.chain) }
        return next.chain
    }

    /// Both chains together, for what must be ready for either.
    var sourceDecks: UInt64 { chain.sourceDecks | (next?.chain.sourceDecks ?? 0) }
    var producesAlpha: Bool { chain.producesAlpha || next?.chain.producesAlpha == true }
    var drawsAlone: Bool { chain.drawsAlone || next?.chain.drawsAlone == true }
    var isEmpty: Bool { chain.steps.isEmpty && next?.chain.steps.isEmpty != false }
}
