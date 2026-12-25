import Foundation

/// What the decks, mini decks and Master Output have where they show no picture, or a transparent
/// part of one.
enum OutputBackground: String, CaseIterable, Codable, Sendable {
    /// Nothing: their Syphon outputs carry the transparency, and the app's own windows show a
    /// checkerboard there. A screen cannot, so the fullscreen output is black. The default.
    case transparent
    /// Black, and the Syphon outputs are opaque.
    case black

    static let defaultsKey = "outputBackground"
    static let standard = OutputBackground.transparent

    /// The stored background, or the default when none is stored or it is unknown.
    static func stored(in defaults: UserDefaults = .standard) -> OutputBackground {
        defaults.string(forKey: defaultsKey).flatMap(OutputBackground.init(rawValue:)) ?? standard
    }
}
