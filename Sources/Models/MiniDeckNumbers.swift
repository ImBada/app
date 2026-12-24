import Foundation

/// Mini decks are numbered apart from decks 1–4: mini deck 1 is 101, up to `count` of them.
/// The number is the deck's key wherever decks are keyed by number (Master Layers, input
/// mappings), so it never meets a deck's 1–4 or a mapping surface's 5–11 (`MappingSurface`).
enum MiniDeckNumbers {
    static let first = 101
    static let count = 8
    static let all: ClosedRange<Int> = first...(first + count - 1)

    static func isMini(_ number: Int) -> Bool { all.contains(number) }

    /// 1 for the first mini deck.
    static func index(of number: Int) -> Int { number - first + 1 }

    /// "Mini 1", or "Deck 3" for a deck.
    static func title(for number: Int) -> String {
        isMini(number) ? "Mini \(index(of: number))" : "Deck \(number)"
    }

    /// "M1", or "D3" for a deck.
    static func badge(for number: Int) -> String {
        isMini(number) ? "M\(index(of: number))" : "D\(number)"
    }
}
