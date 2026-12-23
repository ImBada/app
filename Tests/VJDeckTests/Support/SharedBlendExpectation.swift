/// What the blend modes the effects and the Master layers share (BlendModes.h) should give, worked
/// out from their formulas outside the shader. Pixels are BGRA.
struct SharedBlendExpectation {
    let mode: MasterLayerBlendMode
    /// The result over a color, then with black and with white laid over black, gray and white.
    let color: [UInt8], underBlack: [UInt8], underWhite: [UInt8]

    var cases: [(base: [UInt8], top: [UInt8], result: [UInt8])] {
        [([32, 96, 192, 255], [192, 96, 224, 255], color + [255]),
         ([0, 128, 255, 255], [0, 0, 0, 255], underBlack + [255]),
         ([0, 128, 255, 255], [255, 255, 255, 255], underWhite + [255])]
    }

    static let all = [
        SharedBlendExpectation(mode: .colorBurn, color: [0, 0, 183], underBlack: [0, 0, 255], underWhite: [0, 128, 255]),
        SharedBlendExpectation(mode: .softLight, color: [60, 81, 214], underBlack: [0, 64, 255], underWhite: [0, 181, 255]),
        SharedBlendExpectation(mode: .hardLight, color: [145, 72, 240], underBlack: [0, 0, 0], underWhite: [255, 255, 255]),
        SharedBlendExpectation(mode: .difference, color: [160, 0, 32], underBlack: [0, 128, 255], underWhite: [255, 127, 0]),
        SharedBlendExpectation(mode: .exclusion, color: [176, 120, 79], underBlack: [0, 128, 255], underWhite: [255, 127, 0]),
        SharedBlendExpectation(mode: .subtract, color: [0, 0, 0], underBlack: [0, 128, 255], underWhite: [0, 0, 0]),
        SharedBlendExpectation(mode: .divide, color: [43, 255, 219], underBlack: [0, 255, 255], underWhite: [0, 128, 255]),
    ]
}
