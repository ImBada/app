/// Every effect, in the picker's order within each category.
///
/// Adding an effect:
/// 1. In its category's folder, `FX<Name>.swift` defines it in an `extension FXDefinition`
///    as `static let <name> = FXDefinition(...)`, and `FX<Name>.metal` holds its fragment
///    functions (the final one, and any scratch passes). Parameter IDs are camelCase and
///    never change: saved chains, presets and mappings keep values by ID.
/// 2. The fragments read the parameters from `constant FX<Name>Parameters &params [[buffer(1)]]`,
///    one `FX_SLOT` field per parameter, in order, named by its ID (FXCommon.h). Conditions
///    such as `identityWhen` read them by ID too: `values.float("radius")`.
/// 3. List it below and run `xcodegen generate`, which adds the new files to the project.
///
/// FXLibraryTests checks that the shaders' fields match each definition's parameters and
/// that the conditions only name parameters the definition has.
extension FXDefinition {
    static let all: [FXDefinition] = [
        // Color
        .colorAdjust, .duotone, .invert, .posterize, .lumaKey,
        // Geometry
        .transform, .mirror, .kaleidoscope, .tile, .waveWarp, .pixelate,
        // Blur · Light
        .blur, .glow, .edgeDetect,
        // Glitch · Motion
        .rgbShift, .glitch, .vhs, .feedback, .strobe,
    ]

    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}
