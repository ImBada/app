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

/// Where a clip is in its tab.
enum ClipPlace: Hashable, Sendable {
    /// The n-th clip of a Bank, from 0.
    case bank(Int)
    /// The row of that deck or mini deck in a Matrix, and the column, from 0.
    case matrix(deck: Int, column: Int)
}

/// The clips of a Matrix that play on one deck or mini deck.
struct ClipRow: Codable, Equatable, Sendable {
    let deck: Int
    /// By column, nil where there is none.
    var clips: [Clip?]
}

/// A tab of the Clips window.
struct ClipTab: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Clips in a row that wraps, all played on one deck.
        case bank
        /// A row of places for each deck, whose columns play together.
        case matrix

        var title: String { self == .bank ? "Bank" : "Matrix" }
        var symbol: String { self == .bank ? "square.grid.2x2" : "tablecells" }
    }

    static let usualColumns = 6

    var id = UUID()
    var kind = Kind.bank
    var name: String
    /// A Bank's.
    var clips: [Clip] = []
    /// The deck or mini deck that a Bank's clips play on. Nil until there was one to choose.
    var deck: Int?
    /// A Matrix's, each of another deck, from the top as the layers lie over each other.
    private(set) var rows: [ClipRow] = []
    /// How many places every row has.
    private(set) var columns = 0

    init(kind: Kind = .bank, name: String, deck: Int? = nil, rows decks: [Int] = []) {
        self.kind = kind
        self.name = name
        self.deck = deck
        if kind == .matrix { columns = Self.usualColumns }
        for deck in decks { addRow(deck) }
    }

    private enum CodingKeys: String, CodingKey { case id, kind, name, clips, deck, rows, columns }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        name = try container.decode(String.self, forKey: .name)
        clips = try container.decodeIfPresent([Clip].self, forKey: .clips) ?? []
        deck = try container.decodeIfPresent(Int.self, forKey: .deck)
        guard kind == .matrix else { return }
        rows = try container.decodeIfPresent([ClipRow].self, forKey: .rows) ?? []
        columns = max(try container.decodeIfPresent(Int.self, forKey: .columns) ?? 0, 1)
        widen(to: rows.map(\.clips.count).max() ?? 0)
    }

    /// Only what its kind has.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(name, forKey: .name)
        switch kind {
        case .bank:
            try container.encode(clips, forKey: .clips)
            try container.encodeIfPresent(deck, forKey: .deck)
        case .matrix:
            try container.encode(rows, forKey: .rows)
            try container.encode(columns, forKey: .columns)
        }
    }

    /// Its copy, whose clips are others.
    func copy(named name: String) -> ClipTab {
        var copy = self
        copy.id = UUID()
        copy.name = name
        copy.clips = clips.map(\.copy)
        for row in rows.indices { copy.rows[row].clips = rows[row].clips.map { $0?.copy } }
        return copy
    }

    // MARK: Clips

    /// Every place with a clip, row by row.
    var placedClips: [(place: ClipPlace, clip: Clip)] {
        clips.enumerated().map { (.bank($0), $1) } + rows.flatMap { row in
            row.clips.enumerated().compactMap { column, clip in clip.map { (.matrix(deck: row.deck, column: column), $0) } }
        }
    }

    var allClips: [Clip] { clips + rows.flatMap { $0.clips.compactMap { $0 } } }

    func clip(at place: ClipPlace) -> Clip? {
        switch place {
        case .bank(let index): return clips.indices.contains(index) ? clips[index] : nil
        case .matrix(let deck, let column):
            guard let row = row(of: deck), row.clips.indices.contains(column) else { return nil }
            return row.clips[column]
        }
    }

    func place(of clip: UUID) -> ClipPlace? {
        if let index = clips.firstIndex(where: { $0.id == clip }) { return .bank(index) }
        for row in rows {
            if let column = row.clips.firstIndex(where: { $0?.id == clip }) { return .matrix(deck: row.deck, column: column) }
        }
        return nil
    }

    func row(of deck: Int) -> ClipRow? { rows.first { $0.deck == deck } }

    /// Whether clips can go there. In a Matrix they need a place, in a Bank they go to the end without one.
    func hasRoom(at place: ClipPlace?) -> Bool {
        switch (kind, place) {
        case (.bank, .bank), (.bank, nil): return true
        case (.matrix, .matrix(let deck, let column)?): return column >= 0 && row(of: deck) != nil
        default: return false
        }
    }

    /// The place itself while a Matrix has no clip there, else the next free one of its row, also in a new column.
    func freePlace(from place: ClipPlace?) -> ClipPlace? {
        guard case .matrix(let deck, var column)? = place else { return place }
        while clip(at: .matrix(deck: deck, column: column)) != nil { column += 1 }
        return .matrix(deck: deck, column: column)
    }

    /// In a Bank before the clip at `place`. In a Matrix the first takes that place, whatever was
    /// there, and the others the free ones after it, in new columns if need be.
    mutating func put(_ added: [Clip], at place: ClipPlace?) {
        guard hasRoom(at: place), let first = added.first else { return }
        guard case .matrix(let deck, var column)? = place, let row = rows.firstIndex(where: { $0.deck == deck }) else {
            var index = clips.count
            if case .bank(let place)? = place { index = min(max(place, 0), index) }
            return clips.insert(contentsOf: added, at: index)
        }
        widen(to: column + 1)
        rows[row].clips[column] = first
        for clip in added.dropFirst() {
            repeat { column += 1 } while column < columns && rows[row].clips[column] != nil
            widen(to: column + 1)
            rows[row].clips[column] = clip
        }
    }

    /// Changes the clip, or takes it away with nil: a Bank closes up, a Matrix keeps the empty place.
    mutating func set(_ clip: Clip?, at place: ClipPlace) {
        guard self.clip(at: place) != nil || kind == .matrix && hasRoom(at: place) else { return }
        switch place {
        case .bank(let index):
            if let clip { clips[index] = clip } else { clips.remove(at: index) }
        case .matrix(let deck, let column):
            guard column < columns, let row = rows.firstIndex(where: { $0.deck == deck }) else { return }
            rows[row].clips[column] = clip
        }
    }

    // MARK: Rows and columns

    /// Mini decks lie over the decks, and those with higher numbers over the others.
    mutating func addRow(_ deck: Int) {
        guard kind == .matrix, row(of: deck) == nil else { return }
        rows.insert(ClipRow(deck: deck, clips: Array(repeating: nil, count: columns)), at: rows.firstIndex { $0.deck < deck } ?? rows.count)
    }

    mutating func removeRow(_ deck: Int) { rows.removeAll { $0.deck == deck } }

    mutating func addColumn(at index: Int? = nil) {
        guard kind == .matrix else { return }
        let index = min(max(index ?? columns, 0), columns)
        columns += 1
        for row in rows.indices { rows[row].clips.insert(nil, at: index) }
    }

    /// The last one stays.
    mutating func removeColumn(_ index: Int) {
        guard columns > 1, (0..<columns).contains(index) else { return }
        columns -= 1
        for row in rows.indices { rows[row].clips.remove(at: index) }
    }

    private mutating func widen(to count: Int) {
        columns = max(columns, count)
        for row in rows.indices where rows[row].clips.count < columns {
            rows[row].clips += Array(repeating: nil, count: columns - rows[row].clips.count)
        }
    }
}

/// What an input of the Clips window drives. Clips are mapped by their place: it is the tab shown
/// that says which clip is there, so the same pads play every Bank, and every Matrix.
enum ClipMappingTarget: Hashable, Sendable {
    /// The clip at that place.
    case place(ClipPlace)
    /// A column of the Matrix shown, from 0.
    case column(Int)
    /// Shows that tab.
    case tab(UUID)
    case previousTab
    case nextTab
    /// Has the Bank shown play on that deck or mini deck.
    case deck(Int)

    /// As in "Bank · 5", in the Clips window.
    var name: String {
        switch self {
        case .place(.bank(let index)): return "Bank · \(index + 1)"
        case .place(.matrix(let deck, let column)): return "Matrix · \(MiniDeckNumbers.title(for: deck)) · \(column + 1)"
        case .column(let index): return "Matrix · Column \(index + 1)"
        case .tab(let id): return "Tab · \(ClipLibrary.shared.tab(id)?.name ?? "Deleted")"
        case .previousTab: return "Previous Tab"
        case .nextTab: return "Next Tab"
        case .deck(let number): return "To · \(MiniDeckNumbers.title(for: number))"
        }
    }

    /// The tabs that have it; nil for what is there with every tab.
    var kind: ClipTab.Kind? {
        switch self {
        case .place(.bank), .deck: return .bank
        case .place(.matrix), .column: return .matrix
        case .tab, .previousTab, .nextTab: return nil
        }
    }

    /// Whether both can have the same input: only one of them is there at a time.
    func canShareInput(with other: Self) -> Bool {
        guard let kind, let other = other.kind else { return false }
        return kind != other
    }
}

extension ClipMappingTarget: RawRepresentable, Codable, Comparable {
    /// As saved with mappings and layouts: never change one.
    var rawValue: String {
        switch self {
        case .place(.bank(let index)): return "bank/\(index)"
        case .place(.matrix(let deck, let column)): return "matrix/\(deck)/\(column)"
        case .column(let index): return "column/\(index)"
        case .tab(let id): return "tab/\(id.uuidString)"
        case .previousTab: return "previousTab"
        case .nextTab: return "nextTab"
        case .deck(let number): return "deck/\(number)"
        }
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let numbers = parts.dropFirst().compactMap { Int($0) }.filter { $0 >= 0 }
        switch (parts[0], parts.count, numbers.count) {
        case ("bank", 2, 1): self = .place(.bank(numbers[0]))
        case ("matrix", 3, 2): self = .place(.matrix(deck: numbers[0], column: numbers[1]))
        case ("column", 2, 1): self = .column(numbers[0])
        case ("deck", 2, 1): self = .deck(numbers[0])
        case ("previousTab", 1, _): self = .previousTab
        case ("nextTab", 1, _): self = .nextTab
        case ("tab", 2, _):
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .tab(id)
        default: return nil
        }
    }

    /// The order they are listed in: the places, the decks and columns, then the tabs.
    private var order: (Int, Int, Int, String) {
        switch self {
        case .place(.bank(let index)): return (0, 0, index, "")
        case .deck(let number): return (1, 0, number, "")
        case .place(.matrix(let deck, let column)): return (2, deck, column, "")
        case .column(let index): return (3, 0, index, "")
        case .previousTab: return (4, 0, 0, "")
        case .nextTab: return (5, 0, 0, "")
        case .tab(let id): return (6, 0, 0, id.uuidString)
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
}
