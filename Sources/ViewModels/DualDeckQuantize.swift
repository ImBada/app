import Combine
import Foundation

/// The Dual Deck window's Q: whether jumps in its decks go on with the beat and points are set on
/// beats (`PlayerViewModel.isQuantized`). Kept for the next launch, and in layouts. The BPM Clock's
/// Quantize is another one: that makes effects and Master wait for a beat.
@MainActor
final class DualDeckQuantize: ObservableObject {
    static let shared = DualDeckQuantize()
    nonisolated static let defaultsKey = "dualDeckQuantizes"
    /// Only where decks can have a beat grid.
    nonisolated static var isSupported: Bool { BetaFeature.dualDeck.isEnabled && BeatAnalyzers.isSupported }

    let isAvailable: Bool
    @Published private(set) var isOn: Bool

    init(isAvailable: Bool = DualDeckQuantize.isSupported) {
        self.isAvailable = isAvailable
        isOn = isAvailable && Self.isKeptOn
    }

    /// As the user left it, also where it is not available.
    nonisolated static var isKeptOn: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.defaultsKey)
        guard isAvailable, isOn != on else { return }
        isOn = on
    }

    func toggle() {
        if isAvailable { set(!isOn) }
    }
}
