import Combine
import Foundation

/// The open mini decks by number, for Master Layers. Numbers are taken when a mini deck window
/// is made, before its deck registers, so two windows never share one.
@MainActor
final class MiniDeckRegistry: ObservableObject {
    static let shared = MiniDeckRegistry()

    /// Registered (started) mini decks.
    @Published private(set) var decks: [Int: PlayerViewModel] = [:]
    /// Numbers held by mini deck windows, registered or not yet.
    private(set) var reservedNumbers = Set<Int>()

    var canOpenMore: Bool { reservedNumbers.count < MiniDeckNumbers.count }

    /// Takes `preferred` when it is a free mini deck number, else the lowest free one; nil when
    /// every number is taken.
    func reserveNumber(preferred: Int? = nil) -> Int? {
        if let preferred, MiniDeckNumbers.isMini(preferred), !reservedNumbers.contains(preferred) {
            reservedNumbers.insert(preferred)
            return preferred
        }
        guard let number = MiniDeckNumbers.all.first(where: { !reservedNumbers.contains($0) }) else { return nil }
        reservedNumbers.insert(number)
        return number
    }

    func releaseNumber(_ number: Int) {
        reservedNumbers.remove(number)
    }

    func register(_ number: Int, player: PlayerViewModel) {
        decks[number] = player
    }

    func unregister(_ number: Int) {
        decks.removeValue(forKey: number)
    }
}

extension MiniDeckRegistry {
    /// Decks 1–4 and the open mini decks by number, as effects see them: each has a chain.
    /// Sends whenever either changes, with the values about to be stored (`@Published`).
    static func decksAndMiniDecks(_ playlist: PlaylistViewModel? = nil,
                                  _ registry: MiniDeckRegistry? = nil) -> AnyPublisher<[Int: PlayerViewModel], Never> {
        Publishers.CombineLatest((playlist ?? .shared).$activeDecks, (registry ?? .shared).$decks)
            .map { decks, miniDecks in decks.merging(miniDecks) { deck, _ in deck } }
            .eraseToAnyPublisher()
    }
}
