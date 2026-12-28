import Foundation

/// A video, image or PDF in the Clips window.
struct Clip: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    /// Shown under its picture. Empty until a web video has told its title.
    var name: String
    /// Nil for a web video that was not downloaded yet.
    var file: CueFile?
    /// The link of a web video. Its `file` is in the web video cache.
    var webURL: URL?
    var isLooping = true
    /// Where its picture is from, in seconds. Nil: near its start.
    var pictureTime: Double?

    init(name: String, file: CueFile?, webURL: URL? = nil) {
        self.name = name
        self.file = file
        self.webURL = webURL
    }

    /// A file. Reads the disk: not for the main thread.
    init(file url: URL) {
        self.init(name: url.deletingPathExtension().lastPathComponent, file: CueFile.of(url))
    }

    init(webURL url: URL) {
        self.init(name: "", file: nil, webURL: url)
    }

    var isWeb: Bool { webURL != nil }
    var title: String { name.isEmpty ? webURL?.host() ?? "Web Video" : name }

    /// The same clip once more.
    var copy: Clip {
        var copy = self
        copy.id = UUID()
        return copy
    }

    private enum CodingKeys: String, CodingKey { case id, name, file, webURL, isLooping, pictureTime }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        file = try container.decodeIfPresent(CueFile.self, forKey: .file)
        webURL = try container.decodeIfPresent(URL.self, forKey: .webURL)
        isLooping = try container.decodeIfPresent(Bool.self, forKey: .isLooping) ?? true
        pictureTime = try container.decodeIfPresent(Double.self, forKey: .pictureTime)
    }
}

extension CueFile {
    /// The file, also one that is not there now. Reads the disk: not for the main thread.
    static func of(_ url: URL) -> CueFile { (try? CueFile(url: url)) ?? CueFile(missing: url) }
}

/// A tab of the Clips window.
struct ClipTab: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Clips in a row that wraps, all played on one deck.
        case bank

        var title: String { "Bank" }
        var symbol: String { "square.grid.2x2" }
    }

    var id = UUID()
    var kind = Kind.bank
    var name: String
    var clips: [Clip] = []
    /// The deck or mini deck that its clips play on. Nil until there was one to choose.
    var deck: Int?

    /// Its copy, whose clips are others.
    func copy(named name: String) -> ClipTab {
        ClipTab(kind: kind, name: name, clips: clips.map(\.copy), deck: deck)
    }
}

/// What an input of the Clips window drives. Clips are mapped by their place: it is the tab shown
/// that says which clip is there, so the same pads play every Bank.
enum ClipMappingTarget: Hashable, Sendable {
    /// The n-th clip of the Bank shown, from 0.
    case bank(Int)
    /// Shows that tab.
    case tab(UUID)
    case previousTab
    case nextTab
    /// Has the Bank shown play on that deck or mini deck.
    case deck(Int)

    /// As in "Bank · 5", in the Clips window.
    var name: String {
        switch self {
        case .bank(let index): return "Bank · \(index + 1)"
        case .tab(let id): return "Tab · \(ClipLibrary.shared.tab(id)?.name ?? "Deleted")"
        case .previousTab: return "Previous Tab"
        case .nextTab: return "Next Tab"
        case .deck(let number): return "To · \(MiniDeckNumbers.title(for: number))"
        }
    }
}

extension ClipMappingTarget: RawRepresentable, Codable, Comparable {
    /// As saved with mappings and layouts: never change one.
    var rawValue: String {
        switch self {
        case .bank(let index): return "bank/\(index)"
        case .tab(let id): return "tab/\(id.uuidString)"
        case .previousTab: return "previousTab"
        case .nextTab: return "nextTab"
        case .deck(let number): return "deck/\(number)"
        }
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        switch (parts[0], parts.count) {
        case ("bank", 2):
            guard let index = Int(parts[1]), index >= 0 else { return nil }
            self = .bank(index)
        case ("tab", 2):
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .tab(id)
        case ("previousTab", 1): self = .previousTab
        case ("nextTab", 1): self = .nextTab
        case ("deck", 2):
            guard let number = Int(parts[1]) else { return nil }
            self = .deck(number)
        default: return nil
        }
    }

    /// The order they are listed in: the places, the decks, then the tabs.
    private var order: (Int, Int, String) {
        switch self {
        case .bank(let index): return (0, index, "")
        case .deck(let number): return (1, number, "")
        case .previousTab: return (2, 0, "")
        case .nextTab: return (3, 0, "")
        case .tab(let id): return (4, 0, id.uuidString)
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
}
