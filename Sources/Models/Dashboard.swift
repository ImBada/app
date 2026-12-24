import Foundation

/// The cells a Dashboard control takes: whole ones, counted from the top left.
struct DashboardPlace: Hashable, Sendable {
    var x: Int
    var y: Int
    var width = 1
    var height = 1

    var maxX: Int { x + width }
    var maxY: Int { y + height }

    func overlaps(_ other: DashboardPlace) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }

    func moved(_ dx: Int, _ dy: Int) -> DashboardPlace {
        DashboardPlace(x: x + dx, y: y + dy, width: width, height: height)
    }
}

/// One thing that a Dashboard control moves or presses, and between which values. It is named as
/// input mappings name it, an effect by its kind and number: while the chain has no such effect, or
/// its window is not open, the link does nothing, and goes on when it is back.
struct DashboardLink: Equatable, Sendable {
    let target: DashboardTarget
    /// The control's value at 0% of a knob or fader, or with a button off: a slider's own value, 0
    /// or 1 for On/Off and checkboxes, an option's index for a dropdown. Nothing to what only takes
    /// a press.
    var from: Float = 0
    /// At 100%, or with a button on. Below `from`, the control moves the other way.
    var to: Float = 1

    /// The control's value with the knob or fader at `position`, 0–1.
    func value(at position: Float) -> Float {
        if position <= 0 { return from }
        if position >= 1 { return to }
        switch target.role {
        case .choice:
            // Each option gets an equal share of the travel, as on a mapped knob.
            let count = abs(to - from) + 1
            let step = min(count - 1, (position * count).rounded(.down))
            return to < from ? from - step : from + step
        case .range(_, whole: true):
            return (from + (to - from) * position).rounded()
        case .range, .onOff, nil:
            return from + (to - from) * position
        }
    }

    /// Where a knob or fader stands with the control at `value`: the nearer end outside the link's
    /// values. Nil when every position gives the same one.
    func position(of value: Float) -> Float? {
        guard from != to else { return nil }
        return min(max((value - from) / (to - from), 0), 1)
    }

    /// Whether two values of the control are the same to the eye.
    func isSame(_ lhs: Float, _ rhs: Float) -> Bool { abs(lhs - rhs) <= target.tolerance }
}

/// A knob, fader or button of the Dashboard (#132).
struct DashboardControl: Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case knob, fader, button

        var title: String {
            switch self {
            case .knob: return "Knob"
            case .fader: return "Fader"
            case .button: return "Button"
            }
        }

        /// A knob and a fader reach what has a range. On/Off, checkboxes and presses take a button.
        func canLink(_ target: DashboardTarget) -> Bool {
            switch target.role {
            case .range, .choice: return true
            case .onOff: return self == .button
            case nil: return self == .button && target.isPress
            }
        }
    }

    let id: UUID
    /// A button stays one; a knob and a fader can turn into each other.
    var kind: Kind
    var place: DashboardPlace
    /// As typed. Empty, it goes by the first control it moves (`defaultTitle`).
    var name = ""
    /// Where a knob or fader stands, 0–1.
    var value: Float = 0
    /// How a button takes a press.
    var mode: FXSwitchMode = .toggle
    var links: [DashboardLink] = []
    /// Links this build cannot read, such as a later build's, written back as they were.
    private(set) var unreadLinks: [JSONValue] = []

    init(id: UUID = UUID(), kind: Kind, place: DashboardPlace) {
        self.id = id
        self.kind = kind
        self.place = place
    }

    var title: String { name.isEmpty ? defaultTitle : name }
    var defaultTitle: String { links.first?.target.shortTitle ?? kind.title }

    /// What an input mapping drives it by.
    var mappingTarget: DashboardMappingTarget { DashboardMappingTarget(id: id, isButton: kind == .button) }

    /// The same control elsewhere.
    func copy(at place: DashboardPlace) -> DashboardControl {
        var copy = DashboardControl(kind: kind, place: place)
        copy.name = name
        copy.value = value
        copy.mode = mode
        copy.links = links
        copy.unreadLinks = unreadLinks
        return copy
    }

    /// A new link to a control that is at `value` now: a knob, fader or button moves an effect from
    /// there to its other end, so nothing jumps, and one of the app's faders its whole way. A button
    /// steps a dropdown to its next option.
    static func newLink(to target: DashboardTarget, at value: Float?, for kind: Kind) -> DashboardLink? {
        guard kind.canLink(target) else { return nil }
        guard case .effect = target, let bounds = target.bounds else { return DashboardLink(target: target) }
        switch target.role {
        case .onOff:
            return DashboardLink(target: target, from: 0, to: 1)
        case .choice:
            guard kind == .button else {
                return DashboardLink(target: target, from: bounds.lowerBound, to: bounds.upperBound)
            }
            let now = value ?? bounds.lowerBound
            return DashboardLink(target: target, from: now, to: now < bounds.upperBound ? now + 1 : bounds.lowerBound)
        case .range, nil:
            let now = value ?? bounds.lowerBound
            let isNearTop = now - bounds.lowerBound > (bounds.upperBound - bounds.lowerBound) * 0.97
            return isNearTop ? DashboardLink(target: target, from: bounds.lowerBound, to: now)
                : DashboardLink(target: target, from: now, to: bounds.upperBound)
        }
    }
}

extension FXMappingTarget {
    /// "4.0%", "On" or "Screen", as the Effects window shows the value.
    func text(for value: Float) -> String {
        switch role {
        case .onOff:
            return value > 0 ? "On" : "Off"
        case .choice(let options):
            let index = Int(value)
            return options.indices.contains(index) ? options[index] : "–"
        case .range, nil:
            if case .parameter(let id) = control, let parameter = definition?.parameters.first(where: { $0.id == id }) {
                return parameter.format.text(value)
            }
            if case .axis = control { return FXParameter.ValueFormat.decimal.text(value) }
            return FXParameter.ValueFormat.percent.text(value)
        }
    }
}

// MARK: - Input mapping

/// A Dashboard control as what a MIDI, OSC or key input drives. It carries whether that is a
/// button, which a control stays for good, so a mapping knows its inputs without looking it up.
struct DashboardMappingTarget: Hashable, Comparable, Codable, Sendable {
    let id: UUID
    let isButton: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case isButton = "button"
    }

    var title: String { DashboardStore.shared.control(id)?.title ?? "Deleted Control" }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.id.uuidString < rhs.id.uuidString }
}

// MARK: - Placing

/// Placing controls on the grid. They never overlap and never move by themselves, so gaps stay.
extension [DashboardControl] {
    /// The grid's most cells each way.
    static var gridLimit: Int { 100 }

    /// The columns and rows with controls in them, from the top left.
    var extent: (columns: Int, rows: Int) {
        (map(\.place.maxX).max() ?? 0, map(\.place.maxY).max() ?? 0)
    }

    func isFree(_ place: DashboardPlace, except ids: Set<UUID> = []) -> Bool {
        place.x >= 0 && place.y >= 0 && place.maxX <= Self.gridLimit && place.maxY <= Self.gridLimit
            && !contains { !ids.contains($0.id) && $0.place.overlaps(place) }
    }

    /// The first free place of that size, row by row, no wider than `columns` (or the controls).
    func firstFree(width: Int = 1, height: Int = 1, columns: Int) -> DashboardPlace {
        let columns = Swift.min(Swift.max(columns, extent.columns, width), Self.gridLimit)
        for y in 0...extent.rows {
            for x in 0...(columns - width) {
                let place = DashboardPlace(x: x, y: y, width: width, height: height)
                if isFree(place) { return place }
            }
        }
        return DashboardPlace(x: 0, y: extent.rows, width: width, height: height)
    }

    /// The first free cell after `cell` in its row and then in the ones below, within `columns`.
    func nextFree(after cell: DashboardPlace, in columns: Range<Int>) -> DashboardPlace? {
        for y in cell.y..<Self.gridLimit {
            for x in columns where y > cell.y || x > cell.x {
                let place = DashboardPlace(x: x, y: y)
                if isFree(place) { return place }
            }
        }
        return nil
    }

    /// Where controls dragged together would land.
    struct Landing: Equatable {
        /// Each dragged control's place.
        var places: [UUID: DashboardPlace]
        /// The control of the same size that a single one lands on: it takes the other's place.
        var swapped: UUID?
        var isAllowed: Bool
    }

    func landing(of ids: Set<UUID>, by dx: Int, _ dy: Int) -> Landing {
        let moved = filter { ids.contains($0.id) }
        let places = Dictionary(uniqueKeysWithValues: moved.map { ($0.id, $0.place.moved(dx, dy)) })
        if places.values.allSatisfy({ isFree($0, except: ids) }) { return Landing(places: places, isAllowed: true) }
        if moved.count == 1, let place = places[moved[0].id],
           let other = first(where: { $0.id != moved[0].id && $0.place == place }) {
            return Landing(places: places, swapped: other.id, isAllowed: true)
        }
        return Landing(places: places, isAllowed: false)
    }

    /// Moves the controls to where they land. False if they cannot.
    @discardableResult
    mutating func move(_ ids: Set<UUID>, by dx: Int, _ dy: Int) -> Bool {
        let landing = landing(of: ids, by: dx, dy)
        guard landing.isAllowed else { return false }
        if let swapped = landing.swapped, let from = first(where: { ids.contains($0.id) })?.place,
           let index = firstIndex(where: { $0.id == swapped }) {
            self[index].place = from
        }
        for index in indices {
            if let place = landing.places[self[index].id] { self[index].place = place }
        }
        return true
    }

    /// The nearest size to `width` × `height` that the control has room for from its top left.
    func resized(_ id: UUID, width: Int, height: Int) -> DashboardPlace? {
        guard let place = first(where: { $0.id == id })?.place else { return nil }
        let others = filter { $0.id != id }.map(\.place)
        let height = Swift.min(Swift.max(height, 1), Self.gridLimit - place.y)
        var best = DashboardPlace(x: place.x, y: place.y)
        for rows in 1...height {
            // As wide as the nearest control beside those rows leaves.
            let column = DashboardPlace(x: place.x, y: place.y, width: Self.gridLimit - place.x, height: rows)
            let room = others.filter(column.overlaps).map { $0.x - place.x }.min() ?? column.width
            guard room > 0 else { break }
            let next = DashboardPlace(x: place.x, y: place.y, width: Swift.min(Swift.max(width, 1), room), height: rows)
            if next.width + next.height > best.width + best.height { best = next }
        }
        return best
    }

    /// Copies the controls, keeping their arrangement: beside them, below, or where there is room.
    /// Returns the copies' IDs.
    mutating func duplicate(_ ids: Set<UUID>) -> Set<UUID> {
        let originals = filter { ids.contains($0.id) }
        guard let left = originals.map(\.place.x).min(), let right = originals.map(\.place.maxX).max(),
              let top = originals.map(\.place.y).min(), let bottom = originals.map(\.place.maxY).max() else { return [] }
        let room = extent
        var offsets = [(right - left, 0), (0, bottom - top)]
        for dy in 0...(Swift.max(room.rows - top, 0)) {
            for dx in 0...(Swift.max(room.columns - left, 0)) { offsets.append((dx, dy)) }
        }
        guard let (dx, dy) = offsets.first(where: { offset in
            originals.allSatisfy { isFree($0.place.moved(offset.0, offset.1)) }
        }) else { return [] }
        let copies = originals.map { $0.copy(at: $0.place.moved(dx, dy)) }
        append(contentsOf: copies)
        return Set(copies.map(\.id))
    }

    /// The controls with none on top of another, for a file that was changed elsewhere.
    var separated: [DashboardControl] {
        var result: [DashboardControl] = []
        for var control in self where !result.contains(where: { $0.id == control.id }) {
            if !result.isFree(control.place) {
                let limit = 16
                control.place = result.firstFree(width: Swift.min(control.place.width, limit),
                                                 height: Swift.min(control.place.height, limit), columns: limit)
            }
            result.append(control)
        }
        return result
    }
}

// MARK: - Storage

extension DashboardLink: Codable {
    private enum CodingKeys: String, CodingKey { case effect, app, preset, from, to }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.app) {
            target = .app(try container.decode(AppControlTarget.self, forKey: .app))
        } else if container.contains(.preset) {
            target = .preset(try container.decode(FXPresetTarget.self, forKey: .preset))
        } else {
            target = .effect(try container.decode(FXMappingTarget.self, forKey: .effect))
        }
        guard !target.isPress else { return }
        from = try container.decode(Float.self, forKey: .from)
        to = try container.decode(Float.self, forKey: .to)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch target {
        case .effect(let target): try container.encode(target, forKey: .effect)
        case .app(let target): try container.encode(target, forKey: .app)
        case .preset(let target): try container.encode(target, forKey: .preset)
        }
        guard !target.isPress else { return }
        try container.encode(from, forKey: .from)
        try container.encode(to, forKey: .to)
    }
}

extension DashboardControl: Codable {
    private enum CodingKeys: String, CodingKey { case id, kind, x, y, width, height, name, value, mode, links }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        place = DashboardPlace(x: try container.decode(Int.self, forKey: .x), y: try container.decode(Int.self, forKey: .y),
                               width: max(try container.decode(Int.self, forKey: .width), 1),
                               height: max(try container.decode(Int.self, forKey: .height), 1))
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        value = min(max(try container.decodeIfPresent(Float.self, forKey: .value) ?? 0, 0), 1)
        mode = try container.decodeIfPresent(FXSwitchMode.self, forKey: .mode) ?? .toggle
        for record in try container.decodeIfPresent([JSONValue].self, forKey: .links) ?? [] {
            if let link = try? JSONDecoder().decode(DashboardLink.self, from: JSONEncoder().encode(record)) {
                // One link for each control, as the window makes them.
                if !links.contains(where: { $0.target == link.target }) { links.append(link) }
            } else {
                unreadLinks.append(record)
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(place.x, forKey: .x)
        try container.encode(place.y, forKey: .y)
        try container.encode(place.width, forKey: .width)
        try container.encode(place.height, forKey: .height)
        if !name.isEmpty { try container.encode(name, forKey: .name) }
        if kind == .button {
            try container.encode(mode, forKey: .mode)
        } else {
            try container.encode(value, forKey: .value)
        }
        var records = container.nestedUnkeyedContainer(forKey: .links)
        for link in links { try records.encode(link) }
        for link in unreadLinks { try records.encode(link) }
    }
}
