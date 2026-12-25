/// Every effect, in the picker's order within each category.
///
/// Adding an effect:
/// 1. In its category's folder, `FX<Name>.swift` defines it in an `extension FXDefinition`
///    as `static let <name> = FXDefinition(...)`, and `FX<Name>.metal` holds its fragment
///    functions (the final one, and any scratch passes). Parameter IDs are camelCase and
///    never change: saved chains, presets and mappings keep values by ID. An effect has
///    at most `FX_PARAMETER_COUNT` (9) parameters. An `animated` one also sets
///    `previewLoop`, the picker's loop of it.
/// 2. The fragments read the parameters from `constant FX<Name>Parameters &params [[buffer(1)]]`,
///    one `FX_SLOT` field per parameter, in order, named by its ID (FXCommon.h). Conditions
///    such as `identityWhen` read them by ID too: `values.float("radius")`. Animated fragments
///    read the clock through `fxPhase` and `fxTick`, which stay precise at any uptime.
/// 3. List it below and run `xcodegen generate`, which adds the new files to the project.
/// 4. Draw its picker preview, and its loop if any: run FXPreviewsTests with
///    `TEST_RUNNER_VJDECK_WRITE_FX_PREVIEWS=1`. Until then that test fails. If the
///    defaults show little, give it values in `FXPreviewsTests.showcase`.
///
/// A new category is a case of `FXDefinition.Category` and a folder here; the picker
/// adds its chip and section. FXLibraryTests checks that the shaders' fields match each
/// definition's parameters, that the conditions only name parameters the definition
/// has, and that every animated effect has a preview loop.
extension FXDefinition {
    static let all: [FXDefinition] = [
        // Color
        .colorAdjust, .duotone, .invert, .posterize, .lumaKey, .chromaKey,
        // Geometry
        .transform, .crop, .mirror, .kaleidoscope, .tile, .waveWarp, .displace,
        // Stylize
        .pixelate, .asciiArt, .halftone,
        // Blur · Light
        .blur, .glow, .edgeDetect,
        // Glitch · Motion
        .rgbShift, .glitch, .timeGlitch, .vhs, .feedback, .echo, .strobe,
        // Scene
        .countdown, .clock, .timeLeft, .title,
    ] + (WebBrowserFeature.isEnabled ? [.browserSource] : [])

    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}
