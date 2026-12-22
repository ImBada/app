import Foundation
import QuartzCore

/// How Auto picks the deck the BPM Clock follows. Pure rules over snapshots, so they can be
/// tested without decks or windows.
enum BeatClockSourceRules {
    /// A deck must be shown this much more than the followed one to take over: 0.45/0.55 on the
    /// A/B fader, so a hand resting near the middle does not flip the source back and forth.
    static let visibilityHysteresis: Double = 0.10
    /// With Master Output closed, a deck is followed after this long playing without a stop.
    static let minimumPlayRun: CFTimeInterval = 5

    /// One open deck, as Auto sees it.
    struct Deck: Equatable {
        let number: Int
        /// It is playing and has a beat grid, so it can give a BPM; for effects that react to
        /// the sound (`FXAudioModel`), it is playing and sounds.
        let canBeFollowed: Bool
        /// When it last started playing without a stop since; nil while it does not play.
        let playStartedAt: CFTimeInterval?
    }

    enum Role: Equatable {
        case a, b, layer
    }

    /// How much of a deck Master Output shows, 0…1, and where its layer sits.
    struct Visibility: Equatable {
        var weight: Double
        /// Smaller is higher in the layer list: the higher layer wins a tie.
        var order: Int
        var role: Role
    }

    struct Pick: Equatable {
        /// Nil: Hold.
        let deck: Int?
        let reason: String
    }

    /// The deck to follow, or Hold. `visibility` is Master Output's, or nil while it is closed:
    /// then the deck that most recently played `minimumPlayRun` without a stop is followed.
    static func autoPick(decks: [Deck], visibility: [Int: Visibility]?, current: Int?, now: CFTimeInterval,
                         minimumPlayRun: CFTimeInterval = minimumPlayRun) -> Pick {
        let eligible = decks.filter(\.canBeFollowed)
        guard let visibility else {
            let played = eligible.filter { deck in
                deck.playStartedAt.map { now - $0 >= minimumPlayRun } ?? false
            }
            // The latest to start is the latest to reach the minimum; the lower number wins a tie.
            guard let latest = played.min(by: { lhs, rhs in
                let left = lhs.playStartedAt ?? 0, right = rhs.playStartedAt ?? 0
                return left != right ? left > right : lhs.number < rhs.number
            }) else {
                return Pick(deck: nil, reason: "Hold · none played 5 s")
            }
            return Pick(deck: latest.number, reason: "Deck \(latest.number) · latest play")
        }

        let shown = eligible.compactMap { deck -> (number: Int, visibility: Visibility)? in
            guard let seen = visibility[deck.number], seen.weight > 0 else { return nil }
            return (deck.number, seen)
        }
        guard var best = shown.min(by: { lhs, rhs in
            lhs.visibility.weight != rhs.visibility.weight
                ? lhs.visibility.weight > rhs.visibility.weight
                : lhs.visibility.order < rhs.visibility.order
        }) else {
            return Pick(deck: nil, reason: "Hold · none visible")
        }
        if let current, best.number != current, let followed = shown.first(where: { $0.number == current }),
           best.visibility.weight - followed.visibility.weight <= visibilityHysteresis + 1e-6 {
            best = followed
        }
        return Pick(deck: best.number, reason: "Deck \(best.number) · \(describe(best.visibility))")
    }

    static func describe(_ visibility: Visibility) -> String {
        let percent = "\(Int((visibility.weight * 100).rounded()))%"
        switch visibility.role {
        case .a: return "A \(percent)"
        case .b: return "B \(percent)"
        case .layer: return "layer \(percent)"
        }
    }

    /// How much of each deck Master Output shows. With Layers off, A shows 1 − fader and B the
    /// fader, whatever the transition. With Layers on, a deck's layer shows its opacity times its
    /// groups', and nothing while it or a group is off; the A-B layer splits its own between A
    /// and B by the fader. Blend modes and what covers what are left out. A slot without an open
    /// deck shows nothing.
    static func visibility(layersEnabled: Bool, stack: MasterLayerStack, deckA: Int?, deckB: Int?,
                           crossfade: Double, openDecks: Set<Int>) -> [Int: Visibility] {
        let fader = min(max(crossfade.isFinite ? crossfade : 0.5, 0), 1)
        var result: [Int: Visibility] = [:]
        var order = 0
        func add(_ deck: Int?, weight: Double, role: Role) {
            defer { order += 1 }
            guard let deck, openDecks.contains(deck) else { return }
            if let existing = result[deck], existing.weight > 0 {
                result[deck]?.weight = min(1, existing.weight + weight)
            } else if result[deck] == nil || weight > 0 {
                // A layer that shows nothing (off, 0%) gives no place in the order: the first
                // one that shows the deck does.
                result[deck] = Visibility(weight: weight, order: order, role: role)
            }
        }
        func addAB(scale: Double) {
            add(deckA, weight: scale * (1 - fader), role: .a)
            add(deckB, weight: scale * fader, role: .b)
        }
        guard layersEnabled else {
            addAB(scale: 1)
            return result
        }
        func walk(_ nodes: [MasterLayerNode], scale: Double) {
            for node in nodes {
                let shown = node.enabled ? scale * Double(node.opacity) : 0
                switch node {
                case .abMixer:
                    addAB(scale: shown)
                case .regular(let layer):
                    add(layer.source.deckNumber, weight: shown, role: .layer)
                case .group(let group):
                    walk(group.children, scale: shown)
                }
            }
        }
        walk(stack.nodes, scale: 1)
        return result
    }
}
