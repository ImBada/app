import Foundation

/// How a Master Layer (or Group Layer) blends over the layers beneath it.
enum MasterLayerBlendMode: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case normal = 0
    case add = 1
    case screen = 2
    case multiply = 3
    // Numbered as in FXBlendMode: both shaders share these (BlendModes.h).
    case colorBurn = 4
    case softLight = 5
    case hardLight = 6
    case difference = 7
    case exclusion = 8
    case subtract = 9
    case divide = 10

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .normal:     return "Normal"
        case .add:        return "Add"
        case .screen:     return "Screen"
        case .multiply:   return "Multiply"
        case .colorBurn:  return "Color Burn"
        case .softLight:  return "Soft Light"
        case .hardLight:  return "Hard Light"
        case .difference: return "Difference"
        case .exclusion:  return "Exclusion"
        case .subtract:   return "Subtract"
        case .divide:     return "Divide"
        }
    }
}

/// How transparent areas (alpha < 1) of a layer or group are composited.
enum MasterLayerAlphaMode: Int32, CaseIterable, Identifiable, Codable, Sendable {
    /// Transparent pixels remain transparent so layers beneath show through.
    case transparent = 0
    /// Transparent pixels are filled with opaque black, occluding layers beneath.
    case black = 1

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .transparent: return "Transparent"
        case .black:       return "Black"
        }
    }

    var toggled: Self {
        self == .transparent ? .black : .transparent
    }
}

/// Shared compositing attributes common to every Master Layer node (AB, Regular, Group).
/// Encodes and decodes flat fields for backward/forward compatibility across app versions:
/// unknown future enum raw values safely fall back to `.normal` / `.transparent`.
struct MasterLayerStyle: Equatable, Sendable {
    var enabled: Bool
    var opacity: Float {
        didSet { opacity = Self.clampOpacity(opacity) }
    }
    var blendMode: MasterLayerBlendMode
    var alphaMode: MasterLayerAlphaMode

    init(
        enabled: Bool = true,
        opacity: Float = 1.0,
        blendMode: MasterLayerBlendMode = .normal,
        alphaMode: MasterLayerAlphaMode = .transparent
    ) {
        self.enabled = enabled
        self.opacity = Self.clampOpacity(opacity)
        self.blendMode = blendMode
        self.alphaMode = alphaMode
    }

    static func clampOpacity(_ value: Float) -> Float {
        value.isFinite ? min(max(value, 0), 1) : 1
    }

    enum FieldKey: String, CodingKey {
        case enabled, opacity, blendMode, alphaMode
    }

    static func decode(from decoder: Decoder) throws -> MasterLayerStyle {
        let c = try decoder.container(keyedBy: FieldKey.self)
        let enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        let opacity = clampOpacity((try? c.decodeIfPresent(Float.self, forKey: .opacity)) ?? 1.0)
        // Forward-compatible enum decoding: unknown raw values fall back instead of failing the stack.
        let blendMode: MasterLayerBlendMode
        if let raw = try? c.decodeIfPresent(Int32.self, forKey: .blendMode),
           let known = MasterLayerBlendMode(rawValue: raw) {
            blendMode = known
        } else {
            blendMode = .normal
        }
        let alphaMode: MasterLayerAlphaMode
        if let raw = try? c.decodeIfPresent(Int32.self, forKey: .alphaMode),
           let known = MasterLayerAlphaMode(rawValue: raw) {
            alphaMode = known
        } else {
            alphaMode = .transparent
        }
        return MasterLayerStyle(enabled: enabled, opacity: opacity, blendMode: blendMode, alphaMode: alphaMode)
    }

    func encodeFields(into encoder: Encoder) throws {
        var c = encoder.container(keyedBy: FieldKey.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(opacity, forKey: .opacity)
        try c.encode(blendMode, forKey: .blendMode)
        try c.encode(alphaMode, forKey: .alphaMode)
    }
}

/// Source video feed for a regular Master Layer.
enum MasterLayerSource: Codable, Equatable, Hashable, Sendable {
    case deck(Int?)

    var deckNumber: Int? {
        switch self {
        case .deck(let number): return number
        }
    }

    /// True when this source is managed by automatic open-deck synchronization.
    var isDeckManaged: Bool {
        switch self {
        case .deck: return true
        }
    }
}

/// The single A-B Mixer layer representing Master Output's A ↔ B crossfade output.
/// Starts at the top of the stack by default, can be freely moved anywhere (including
/// inside groups), and cannot be deleted.
struct MasterABLayer: Codable, Equatable, Sendable {
    let id: UUID
    var style: MasterLayerStyle

    var enabled: Bool {
        get { style.enabled }
        set { style.enabled = newValue }
    }
    var opacity: Float {
        get { style.opacity }
        set { style.opacity = newValue }
    }
    var blendMode: MasterLayerBlendMode {
        get { style.blendMode }
        set { style.blendMode = newValue }
    }
    var alphaMode: MasterLayerAlphaMode {
        get { style.alphaMode }
        set { style.alphaMode = newValue }
    }

    private enum CodingKeys: String, CodingKey { case id }

    init(
        id: UUID = UUID(),
        enabled: Bool = true,
        opacity: Float = 1.0,
        blendMode: MasterLayerBlendMode = .normal,
        alphaMode: MasterLayerAlphaMode = .transparent
    ) {
        self.id = id
        self.style = MasterLayerStyle(enabled: enabled, opacity: opacity, blendMode: blendMode, alphaMode: alphaMode)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        style = try MasterLayerStyle.decode(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try style.encodeFields(into: encoder)
    }
}

/// A single source layer synchronized with an open Deck (or future independent source).
struct MasterRegularLayer: Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var source: MasterLayerSource
    var style: MasterLayerStyle

    var enabled: Bool {
        get { style.enabled }
        set { style.enabled = newValue }
    }
    var opacity: Float {
        get { style.opacity }
        set { style.opacity = newValue }
    }
    var blendMode: MasterLayerBlendMode {
        get { style.blendMode }
        set { style.blendMode = newValue }
    }
    var alphaMode: MasterLayerAlphaMode {
        get { style.alphaMode }
        set { style.alphaMode = newValue }
    }

    private enum CodingKeys: String, CodingKey { case id, name, source }

    init(
        id: UUID = UUID(),
        name: String,
        source: MasterLayerSource = .deck(nil),
        enabled: Bool = true,
        opacity: Float = 1.0,
        blendMode: MasterLayerBlendMode = .normal,
        alphaMode: MasterLayerAlphaMode = .transparent
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.style = MasterLayerStyle(enabled: enabled, opacity: opacity, blendMode: blendMode, alphaMode: alphaMode)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Layer"
        source = (try? c.decodeIfPresent(MasterLayerSource.self, forKey: .source)) ?? .deck(nil)
        style = try MasterLayerStyle.decode(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(source, forKey: .source)
        try style.encodeFields(into: encoder)
    }
}

/// A folder-style group layer that bundles child layers (including nested groups and/or the AB layer).
struct MasterGroupLayer: Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var style: MasterLayerStyle
    var isExpanded: Bool
    var children: [MasterLayerNode]

    var enabled: Bool {
        get { style.enabled }
        set { style.enabled = newValue }
    }
    var opacity: Float {
        get { style.opacity }
        set { style.opacity = newValue }
    }
    var blendMode: MasterLayerBlendMode {
        get { style.blendMode }
        set { style.blendMode = newValue }
    }
    var alphaMode: MasterLayerAlphaMode {
        get { style.alphaMode }
        set { style.alphaMode = newValue }
    }

    private enum CodingKeys: String, CodingKey { case id, name, isExpanded, children }

    init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        opacity: Float = 1.0,
        blendMode: MasterLayerBlendMode = .normal,
        alphaMode: MasterLayerAlphaMode = .transparent,
        isExpanded: Bool = true,
        children: [MasterLayerNode] = []
    ) {
        self.id = id
        self.name = name
        self.style = MasterLayerStyle(enabled: enabled, opacity: opacity, blendMode: blendMode, alphaMode: alphaMode)
        self.isExpanded = isExpanded
        self.children = children
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Group"
        style = try MasterLayerStyle.decode(from: decoder)
        isExpanded = (try? c.decodeIfPresent(Bool.self, forKey: .isExpanded)) ?? true
        children = c.decodeLossyArray(MasterLayerNode.self, forKey: .children)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try style.encodeFields(into: encoder)
        try c.encode(isExpanded, forKey: .isExpanded)
        try c.encode(children, forKey: .children)
    }
}

/// One node in the Master Layers tree. Top-to-bottom order equals front-to-back visual order.
enum MasterLayerNode: Identifiable, Codable, Equatable, Sendable {
    case abMixer(MasterABLayer)
    case regular(MasterRegularLayer)
    case group(MasterGroupLayer)

    var id: UUID {
        switch self {
        case .abMixer(let layer): return layer.id
        case .regular(let layer): return layer.id
        case .group(let group):   return group.id
        }
    }

    var isABMixer: Bool {
        if case .abMixer = self { return true }
        return false
    }

    var isGroup: Bool {
        if case .group = self { return true }
        return false
    }

    var style: MasterLayerStyle {
        get {
            switch self {
            case .abMixer(let l): return l.style
            case .regular(let l): return l.style
            case .group(let g):   return g.style
            }
        }
        set {
            switch self {
            case .abMixer(var l): l.style = newValue; self = .abMixer(l)
            case .regular(var l): l.style = newValue; self = .regular(l)
            case .group(var g):   g.style = newValue; self = .group(g)
            }
        }
    }

    var enabled: Bool {
        get { style.enabled }
        set { style.enabled = newValue }
    }

    var opacity: Float {
        get { style.opacity }
        set { style.opacity = newValue }
    }

    var blendMode: MasterLayerBlendMode {
        get { style.blendMode }
        set { style.blendMode = newValue }
    }

    var alphaMode: MasterLayerAlphaMode {
        get { style.alphaMode }
        set { style.alphaMode = newValue }
    }

    var displayName: String {
        switch self {
        case .abMixer:        return "A-B Mix"
        case .regular(let l): return l.name
        case .group(let g):   return g.name
        }
    }

    var canRename: Bool { !isABMixer }
    var canDelete: Bool { isGroup }
}

/// Flattened row representation for the Layers window list view.
struct MasterLayerRow: Equatable, Sendable {
    let node: MasterLayerNode
    let depth: Int
    let parentID: UUID?
    /// False if this row or any ancestor group is disabled.
    let effectivelyEnabled: Bool
    /// Direct child count for group rows, 0 otherwise.
    let childCount: Int

    var id: UUID { node.id }
}

/// Decodes one element on its own, so a node from a newer app version (or a corrupt one)
/// is skipped instead of failing — and emptying — the whole list it sits in.
private struct LossyDecoded<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension KeyedDecodingContainer {
    /// Decodes an array element by element, dropping the elements that fail to decode.
    func decodeLossyArray<Value: Decodable>(_ type: Value.Type, forKey key: Key) -> [Value] {
        guard let elements = try? decodeIfPresent([LossyDecoded<Value>].self, forKey: key) else { return [] }
        return elements.compactMap(\.value)
    }
}

/// A deck layer taken out of the tree while its deck sits in A/B or is closed: everything needed
/// to put it back as the same layer (same id, name and style). Where it goes back is its slot in
/// `MasterLayerStack.slotOrders`.
struct MasterRememberedDeckLayer: Codable, Equatable, Sendable {
    var deck: Int
    var id: UUID
    var name: String
    var style: MasterLayerStyle
    /// Group the layer sat in; nil for the top level.
    var parentGroupID: UUID?

    private enum CodingKeys: String, CodingKey {
        case deck, id, name, parentGroupID
    }

    init(deck: Int, id: UUID, name: String, style: MasterLayerStyle, parentGroupID: UUID?) {
        self.deck = deck
        self.id = id
        self.name = name
        self.style = style
        self.parentGroupID = parentGroupID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deck = try c.decode(Int.self, forKey: .deck)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? MiniDeckNumbers.title(for: deck)
        style = try MasterLayerStyle.decode(from: decoder)
        parentGroupID = (try? c.decodeIfPresent(UUID.self, forKey: .parentGroupID)) ?? nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deck, forKey: .deck)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try style.encodeFields(into: encoder)
        try c.encodeIfPresent(parentGroupID, forKey: .parentGroupID)
    }
}

/// Where a remembered layer sat, as saved before slot orders existed: its index among its
/// siblings and the siblings directly above and below it. Read once to build the slot orders.
private struct LegacyRememberedPlacement: Decodable {
    let deck: Int
    let index: Int
    let previousSiblingID: UUID?
    let nextSiblingID: UUID?

    private enum CodingKeys: String, CodingKey {
        case deck, index, previousSiblingID, nextSiblingID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deck = try c.decode(Int.self, forKey: .deck)
        index = max(0, (try? c.decodeIfPresent(Int.self, forKey: .index)) ?? Int.max)
        previousSiblingID = (try? c.decodeIfPresent(UUID.self, forKey: .previousSiblingID)) ?? nil
        nextSiblingID = (try? c.decodeIfPresent(UUID.self, forKey: .nextSiblingID)) ?? nil
    }
}

/// One parent's slot order as saved: the parent group (nil for the top level) and its ids.
private struct SavedSlotOrder: Codable {
    let parent: UUID?
    let order: [UUID]

    private enum CodingKeys: String, CodingKey { case parent, order }

    init(parent: UUID?, order: [UUID]) {
        self.parent = parent
        self.order = order
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        parent = try c.decodeIfPresent(UUID.self, forKey: .parent)
        order = c.decodeLossyArray(UUID.self, forKey: .order)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(parent, forKey: .parent)
        try c.encode(order, forKey: .order)
    }
}

/// Complete Master Layers configuration (mode toggle + ordered node tree).
struct MasterLayerStack: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    enum MoveDestination: Equatable, Sendable {
        case before(UUID)
        case after(UUID)
        case intoGroup(UUID, at: Int? = nil)
        case topLevel(at: Int)
    }

    /// Layers Mode toggle. When false, Master Output bypasses the layer stack and renders A-B directly.
    var isEnabled: Bool
    /// Top-to-bottom (front-to-back) tree of layers. Always contains exactly one `.abMixer` node.
    var nodes: [MasterLayerNode]
    /// Deck layers currently out of the tree (deck in A/B or closed), keyed by deck number,
    /// so they come back as the same layer in the same place — also after a relaunch.
    var rememberedDeckLayers: [Int: MasterRememberedDeckLayer]
    /// Logical order of each parent's children (key nil for the top level, else the group's id)
    /// that holds a remembered layer: its live children's ids in tree order with the remembered
    /// layers' ids left in the slots they were taken out of. A layer that comes back goes into
    /// its own slot, and moving a live layer moves only that id, so the slots of layers that are
    /// out never follow another layer. Parents without remembered layers have no entry.
    private(set) var slotOrders: [UUID?: [UUID]]
    /// Schema the stack was decoded from (`currentSchemaVersion` for new stacks). A newer
    /// version means some nodes may have been skipped; encoding always writes the current one,
    /// because only what this version understood is written back.
    private(set) var schemaVersion: Int

    var isFromNewerSchema: Bool { schemaVersion > Self.currentSchemaVersion }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isEnabled, nodes, rememberedDecks, slotOrders
    }

    init(isEnabled: Bool = false, nodes: [MasterLayerNode]? = nil) {
        self.isEnabled = isEnabled
        self.nodes = nodes ?? [.abMixer(MasterABLayer())]
        self.rememberedDeckLayers = [:]
        self.slotOrders = [:]
        self.schemaVersion = Self.currentSchemaVersion
        ensureABLayerExists()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A missing, malformed or non-positive version is treated as the current schema.
        let version = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? nil
        schemaVersion = version.flatMap { $0 >= 1 ? $0 : nil } ?? Self.currentSchemaVersion
        isEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? false
        nodes = container.decodeLossyArray(MasterLayerNode.self, forKey: .nodes)
        var remembered: [Int: MasterRememberedDeckLayer] = [:]
        for entry in container.decodeLossyArray(MasterRememberedDeckLayer.self, forKey: .rememberedDecks) {
            remembered[entry.deck] = entry
        }
        rememberedDeckLayers = remembered
        slotOrders = [:]
        ensureABLayerExists()
        if container.contains(.slotOrders) {
            for saved in container.decodeLossyArray(SavedSlotOrder.self, forKey: .slotOrders) {
                slotOrders[saved.parent] = saved.order
            }
        } else if !remembered.isEmpty {
            // Saved before slot orders existed: rebuild them from each layer's old neighbours.
            var placements: [Int: LegacyRememberedPlacement] = [:]
            for placement in container.decodeLossyArray(LegacyRememberedPlacement.self, forKey: .rememberedDecks) {
                placements[placement.deck] = placement
            }
            buildSlotOrders(fromLegacy: placements)
        }
        reconcileSlotOrders(keepingEveryParent: false)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(nodes, forKey: .nodes)
        if !rememberedDeckLayers.isEmpty {
            let entries = rememberedDeckLayers.keys.sorted().compactMap { rememberedDeckLayers[$0] }
            try container.encode(entries, forKey: .rememberedDecks)
        }
        if !slotOrders.isEmpty {
            // Top level first, then by group id, so the same stack always encodes the same way.
            let parents = slotOrders.keys.sorted { lhs, rhs in
                guard let lhs else { return rhs != nil }
                guard let rhs else { return false }
                return lhs.uuidString < rhs.uuidString
            }
            let saved = parents.map { SavedSlotOrder(parent: $0, order: slotOrders[$0] ?? []) }
            try container.encode(saved, forKey: .slotOrders)
        }
    }

    /// The decoded schema version is bookkeeping, not layer content.
    static func == (lhs: MasterLayerStack, rhs: MasterLayerStack) -> Bool {
        lhs.isEnabled == rhs.isEnabled
            && lhs.nodes == rhs.nodes
            && lhs.rememberedDeckLayers == rhs.rememberedDeckLayers
            && lhs.slotOrders == rhs.slotOrders
    }

    /// Ensures exactly one `.abMixer` node exists in the tree. If missing, inserts one at index 0.
    mutating func ensureABLayerExists() {
        var found = false
        Self.deduplicateABMixer(in: &nodes, found: &found)
        if !found {
            nodes.insert(.abMixer(MasterABLayer()), at: 0)
        }
    }

    private static func deduplicateABMixer(in list: inout [MasterLayerNode], found: inout Bool) {
        var idx = 0
        while idx < list.count {
            switch list[idx] {
            case .abMixer:
                if found {
                    list.remove(at: idx)
                    continue
                }
                found = true
            case .group(var group):
                deduplicateABMixer(in: &group.children, found: &found)
                list[idx] = .group(group)
            case .regular:
                break
            }
            idx += 1
        }
    }

    // MARK: - Queries

    func node(for id: UUID) -> MasterLayerNode? {
        Self.findNode(id, in: nodes)
    }

    private static func findNode(_ id: UUID, in list: [MasterLayerNode]) -> MasterLayerNode? {
        for node in list {
            if node.id == id { return node }
            if case .group(let group) = node, let found = findNode(id, in: group.children) {
                return found
            }
        }
        return nil
    }

    func flattenedRows() -> [MasterLayerRow] {
        var rows: [MasterLayerRow] = []
        Self.appendFlattenedRows(from: nodes, depth: 0, parentID: nil, parentEnabled: true, into: &rows)
        return rows
    }

    private static func appendFlattenedRows(
        from list: [MasterLayerNode],
        depth: Int,
        parentID: UUID?,
        parentEnabled: Bool,
        into rows: inout [MasterLayerRow]
    ) {
        for node in list {
            let effective = parentEnabled && node.enabled
            let childCount: Int
            if case .group(let group) = node {
                childCount = group.children.count
            } else {
                childCount = 0
            }
            rows.append(MasterLayerRow(
                node: node,
                depth: depth,
                parentID: parentID,
                effectivelyEnabled: effective,
                childCount: childCount
            ))
            if case .group(let group) = node, group.isExpanded {
                appendFlattenedRows(
                    from: group.children,
                    depth: depth + 1,
                    parentID: group.id,
                    parentEnabled: effective,
                    into: &rows
                )
            }
        }
    }

    /// The layer that shows `deck`, wherever it is in the tree.
    func regularLayer(forDeck deck: Int) -> MasterRegularLayer? {
        Self.findRegularLayer(forDeck: deck, in: nodes)
    }

    private static func findRegularLayer(forDeck deck: Int, in list: [MasterLayerNode]) -> MasterRegularLayer? {
        for node in list {
            switch node {
            case .regular(let layer) where layer.source.deckNumber == deck:
                return layer
            case .group(let group):
                if let found = findRegularLayer(forDeck: deck, in: group.children) { return found }
            default:
                break
            }
        }
        return nil
    }

    /// Deck numbers referenced by effectively visible regular layers (enabled & opacity > 0).
    func activeRegularDeckNumbers() -> Set<Int> {
        var result = Set<Int>()
        Self.collectActiveDecks(in: nodes, into: &result)
        return result
    }

    private static func collectActiveDecks(in list: [MasterLayerNode], into result: inout Set<Int>) {
        for node in list {
            guard node.enabled && node.opacity > 0 else { continue }
            switch node {
            case .abMixer:
                break
            case .regular(let layer):
                if let deck = layer.source.deckNumber {
                    result.insert(deck)
                }
            case .group(let group):
                collectActiveDecks(in: group.children, into: &result)
            }
        }
    }

    /// The layer that shows A and B.
    var abLayer: MasterABLayer? { Self.findABMixer(in: nodes) }

    /// True if the A-B Mixer layer's own visibility toggle is ON (independent of ancestor groups).
    var isABMixerEnabled: Bool {
        Self.findABMixer(in: nodes)?.enabled ?? false
    }

    private static func findABMixer(in list: [MasterLayerNode]) -> MasterABLayer? {
        for node in list {
            switch node {
            case .abMixer(let ab):
                return ab
            case .group(let group):
                if let found = findABMixer(in: group.children) { return found }
            case .regular:
                break
            }
        }
        return nil
    }

    /// True if the A-B Mixer layer and every ancestor group are enabled with opacity > 0.
    var isABMixerEffectivelyVisible: Bool {
        Self.findABMixerVisible(in: nodes)
    }

    private static func findABMixerVisible(in list: [MasterLayerNode]) -> Bool {
        for node in list {
            guard node.enabled && node.opacity > 0 else { continue }
            switch node {
            case .abMixer:
                return true
            case .group(let group):
                if findABMixerVisible(in: group.children) { return true }
            case .regular:
                break
            }
        }
        return false
    }

    /// All deck numbers currently assigned to any regular layer (visible or hidden).
    func allAssignedRegularDeckNumbers() -> Set<Int> {
        var result = Set<Int>()
        Self.collectAllAssignedDecks(in: nodes, into: &result)
        return result
    }

    private static func collectAllAssignedDecks(in list: [MasterLayerNode], into result: inout Set<Int>) {
        for node in list {
            switch node {
            case .abMixer:
                break
            case .regular(let layer):
                if let deck = layer.source.deckNumber { result.insert(deck) }
            case .group(let group):
                collectAllAssignedDecks(in: group.children, into: &result)
            }
        }
    }

    /// True if `candidateID` is `ancestorID` itself or nested anywhere inside it.
    func isSameOrDescendant(_ candidateID: UUID, of ancestorID: UUID) -> Bool {
        guard let ancestor = node(for: ancestorID) else { return false }
        return Self.subtreeContains(candidateID, in: ancestor)
    }

    private static func subtreeContains(_ targetID: UUID, in node: MasterLayerNode) -> Bool {
        if node.id == targetID { return true }
        if case .group(let group) = node {
            return group.children.contains { subtreeContains(targetID, in: $0) }
        }
        return false
    }

    func nextDefaultGroupName() -> String {
        let existing = allNames(in: nodes)
        var n = 1
        while existing.contains("Group \(n)") { n += 1 }
        return "Group \(n)"
    }

    private func allNames(in list: [MasterLayerNode]) -> Set<String> {
        var names = Set<String>()
        for node in list {
            names.insert(node.displayName)
            if case .group(let group) = node {
                names.formUnion(allNames(in: group.children))
            }
        }
        return names
    }

    // MARK: - Mutations

    /// Appends a regular layer (used for tests and future non-deck sources).
    @discardableResult
    mutating func addRegularLayer(
        name: String,
        source: MasterLayerSource = .deck(nil),
        intoGroup groupID: UUID? = nil
    ) -> UUID {
        let layer = MasterRegularLayer(name: name, source: source)
        append(.regular(layer), intoGroup: groupID)
        return layer.id
    }

    /// Appends a new group layer at the bottom of the top-level list or target parent group.
    @discardableResult
    mutating func addGroupLayer(
        name: String? = nil,
        intoGroup groupID: UUID? = nil
    ) -> UUID {
        let resolvedName = name ?? nextDefaultGroupName()
        let group = MasterGroupLayer(name: resolvedName)
        append(.group(group), intoGroup: groupID)
        return group.id
    }

    private mutating func append(_ node: MasterLayerNode, intoGroup groupID: UUID?) {
        if let groupID, Self.appendNode(node, intoGroup: groupID, in: &nodes) {
            // Appended inside the group.
        } else {
            nodes.append(node)
        }
        reconcileSlotOrders(keepingEveryParent: false)
    }

    private static func appendNode(_ node: MasterLayerNode, intoGroup groupID: UUID, in list: inout [MasterLayerNode]) -> Bool {
        for idx in list.indices {
            if case .group(var group) = list[idx] {
                if group.id == groupID {
                    group.isExpanded = true
                    group.children.append(node)
                    list[idx] = .group(group)
                    return true
                }
                if appendNode(node, intoGroup: groupID, in: &group.children) {
                    list[idx] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    /// Removes a group (promoting its children in place by default) or a regular layer.
    /// The A-B Mixer layer can never be removed; if `deleteChildren` is true on a group,
    /// any nested A-B Mixer is preserved at the group's position.
    @discardableResult
    mutating func remove(id: UUID, deleteChildren: Bool = false) -> Bool {
        guard let target = node(for: id), !target.isABMixer,
              let parent = Self.parent(of: id, in: nodes, parentID: nil) else { return false }
        reconcileSlotOrders(keepingEveryParent: true)
        guard Self.removeNode(id: id, deleteChildren: deleteChildren, from: &nodes) else {
            reconcileSlotOrders(keepingEveryParent: false)
            return false
        }
        if case .group(let group) = target {
            promoteSlots(ofRemovedGroup: group, into: parent.id, childrenDeleted: deleteChildren)
        }
        ensureABLayerExists()
        reconcileSlotOrders(keepingEveryParent: false)
        return true
    }

    /// The group a node sits in (`id` nil for the top level).
    private struct NodeParent {
        let id: UUID?
    }

    private static func parent(of id: UUID, in list: [MasterLayerNode], parentID: UUID?) -> NodeParent? {
        for node in list {
            if node.id == id { return NodeParent(id: parentID) }
            if case .group(let group) = node,
               let found = parent(of: id, in: group.children, parentID: group.id) {
                return found
            }
        }
        return nil
    }

    /// A removed group's slot is taken by its own slots: its children promoted in place with the
    /// remembered layers between them kept in their slots, or — when the children were deleted —
    /// the A-B Mixer and the remembered layers of the group and its nested groups, in order.
    /// Those remembered layers now belong to the group's parent.
    private mutating func promoteSlots(
        ofRemovedGroup group: MasterGroupLayer,
        into parentID: UUID?,
        childrenDeleted: Bool
    ) {
        var replacement: [UUID] = []
        var removedGroups: Set<UUID?> = [group.id]
        if childrenDeleted {
            collectSurvivingSlots(of: group, into: &replacement, removedGroups: &removedGroups)
        } else {
            replacement = slotOrders[group.id] ?? group.children.map(\.id)
        }
        for (deck, var entry) in rememberedDeckLayers where removedGroups.contains(entry.parentGroupID) {
            entry.parentGroupID = parentID
            rememberedDeckLayers[deck] = entry
        }
        var order = slotOrders[parentID] ?? []
        if let slot = order.firstIndex(of: group.id) {
            order.replaceSubrange(slot...slot, with: replacement)
        } else {
            order.append(contentsOf: replacement)
        }
        slotOrders[parentID] = order
        for removed in removedGroups {
            slotOrders.removeValue(forKey: removed)
        }
    }

    private func collectSurvivingSlots(
        of group: MasterGroupLayer,
        into result: inout [UUID],
        removedGroups: inout Set<UUID?>
    ) {
        removedGroups.insert(group.id)
        let children = Dictionary(group.children.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in slotOrders[group.id] ?? group.children.map(\.id) {
            switch children[id] {
            case .abMixer?:
                result.append(id)
            case .group(let nested)?:
                collectSurvivingSlots(of: nested, into: &result, removedGroups: &removedGroups)
            case .regular?:
                break
            case nil:
                // A remembered layer's slot.
                result.append(id)
            }
        }
    }

    /// Synchronizes deck-backed regular layers so they mirror `openDecks` excluding `abDecks`.
    /// Layers leaving the tree are remembered, keep their slot and come back into it with the
    /// same id, name and style. With `keepUnopenedDecks` (while decks are still being restored at
    /// launch) layers of decks that have not opened yet stay where they are instead of being
    /// taken out. Non-deck regular layers (for future independent sources) are left untouched.
    @discardableResult
    mutating func syncDecks(
        openDecks: [Int],
        abDecks: Set<Int>,
        keepUnopenedDecks: Bool = false
    ) -> Bool {
        let before = self
        let eligibleOrdered = openDecks.filter { !abDecks.contains($0) }
        let eligibleSet = Set(eligibleOrdered)
        let openSet = Set(openDecks)

        // Every parent gets a slot order first, so a layer taken out keeps its slot.
        reconcileSlotOrders(keepingEveryParent: true)
        var keptDecks = Set<Int>()
        Self.pruneDeckLayers(
            in: &nodes,
            parentGroupID: nil,
            shouldKeep: { deck in eligibleSet.contains(deck) || (keepUnopenedDecks && !openSet.contains(deck)) },
            keptDecks: &keptDecks,
            remembered: &rememberedDeckLayers
        )
        for deck in keptDecks {
            rememberedDeckLayers.removeValue(forKey: deck)
        }

        let missing = eligibleOrdered.filter { !keptDecks.contains($0) }
        // Each remembered layer has its own slot, so the order they come back in does not matter.
        for deck in missing {
            if let entry = rememberedDeckLayers.removeValue(forKey: deck) {
                restoreRememberedLayer(entry)
                keptDecks.insert(deck)
            }
        }
        for deck in missing where !keptDecks.contains(deck) {
            nodes.append(.regular(MasterRegularLayer(name: MiniDeckNumbers.title(for: deck), source: .deck(deck))))
            keptDecks.insert(deck)
        }

        ensureABLayerExists()
        reconcileSlotOrders(keepingEveryParent: false)
        return self != before
    }

    /// Puts a remembered layer back as the same layer into its slot, without expanding a collapsed
    /// group. Without a slot (its id is in the tree again) it goes to the end of its parent.
    private mutating func restoreRememberedLayer(_ entry: MasterRememberedDeckLayer) {
        let isOut = node(for: entry.id) == nil
        var layer = MasterRegularLayer(id: isOut ? entry.id : UUID(), name: entry.name, source: .deck(entry.deck))
        layer.style = entry.style
        let restored = MasterLayerNode.regular(layer)
        let order = slotOrders[entry.parentGroupID] ?? []
        let slot = isOut ? order.firstIndex(of: entry.id) : nil

        if let parentID = entry.parentGroupID {
            if Self.withChildren(ofGroup: parentID, in: &nodes, { children in
                children.insert(restored, at: Self.liveIndex(forSlot: slot, in: order, liveChildren: children))
            }) { return }
            nodes.append(restored)
        } else {
            nodes.insert(restored, at: Self.liveIndex(forSlot: slot, in: order, liveChildren: nodes))
        }
    }

    /// Where a slot falls among the live children: after every live child whose slot is before it.
    private static func liveIndex(forSlot slot: Int?, in order: [UUID], liveChildren: [MasterLayerNode]) -> Int {
        guard let slot else { return liveChildren.count }
        let live = Set(liveChildren.map(\.id))
        return order[..<slot].reduce(0) { live.contains($1) ? $0 + 1 : $0 }
    }

    /// Runs `body` on a group's children in place, leaving the group's expanded state alone.
    private static func withChildren(
        ofGroup groupID: UUID,
        in list: inout [MasterLayerNode],
        _ body: (inout [MasterLayerNode]) -> Void
    ) -> Bool {
        for idx in list.indices {
            guard case .group(var group) = list[idx] else { continue }
            if group.id == groupID {
                body(&group.children)
                list[idx] = .group(group)
                return true
            }
            if withChildren(ofGroup: groupID, in: &group.children, body) {
                list[idx] = .group(group)
                return true
            }
        }
        return false
    }

    /// Takes out deck layers whose deck should not show as a layer, remembering each with its
    /// parent; its id stays in the parent's slot order. Duplicate layers of one deck are dropped.
    private static func pruneDeckLayers(
        in list: inout [MasterLayerNode],
        parentGroupID: UUID?,
        shouldKeep: (Int) -> Bool,
        keptDecks: inout Set<Int>,
        remembered: inout [Int: MasterRememberedDeckLayer]
    ) {
        var kept: [MasterLayerNode] = []
        for node in list {
            switch node {
            case .abMixer:
                kept.append(node)
            case .regular(let layer):
                guard layer.source.isDeckManaged else {
                    kept.append(node)
                    continue
                }
                guard let deck = layer.source.deckNumber, !keptDecks.contains(deck) else { continue }
                if shouldKeep(deck) {
                    keptDecks.insert(deck)
                    kept.append(node)
                } else {
                    remembered[deck] = MasterRememberedDeckLayer(
                        deck: deck,
                        id: layer.id,
                        name: layer.name,
                        style: layer.style,
                        parentGroupID: parentGroupID
                    )
                }
            case .group(var group):
                pruneDeckLayers(
                    in: &group.children,
                    parentGroupID: group.id,
                    shouldKeep: shouldKeep,
                    keptDecks: &keptDecks,
                    remembered: &remembered
                )
                kept.append(.group(group))
            }
        }
        list = kept
    }

    /// Keeps remembered layers of `other` that this stack does not have (its own win), each in
    /// the slot it had there: after its nearest slot neighbour above that is also here, else
    /// before its nearest one below, else at the end of its parent.
    mutating func adoptRememberedLayers(from other: MasterLayerStack) {
        reconcileSlotOrders(keepingEveryParent: true)
        var children: [UUID?: [UUID]] = [:]
        Self.collectChildren(of: nil, in: nodes, into: &children)
        let liveIDs = Set(children.values.joined())
        for deck in other.rememberedDeckLayers.keys.sorted() where rememberedDeckLayers[deck] == nil {
            guard var entry = other.rememberedDeckLayers[deck], !liveIDs.contains(entry.id) else { continue }
            let source = other.slotOrders[entry.parentGroupID] ?? []
            if children[entry.parentGroupID] == nil { entry.parentGroupID = nil }
            rememberedDeckLayers[deck] = entry
            var order = slotOrders[entry.parentGroupID] ?? []
            if let slot = source.firstIndex(of: entry.id) {
                if let above = source[..<slot].last(where: order.contains), let at = order.firstIndex(of: above) {
                    order.insert(entry.id, at: at + 1)
                } else if let below = source[(slot + 1)...].first(where: order.contains),
                          let at = order.firstIndex(of: below) {
                    order.insert(entry.id, at: at)
                } else {
                    order.append(entry.id)
                }
            } else {
                order.append(entry.id)
            }
            slotOrders[entry.parentGroupID] = order
        }
        reconcileSlotOrders(keepingEveryParent: false)
    }

    // MARK: - Slot orders

    /// Brings the slot orders in line with the tree. Ids that are neither a live child nor a
    /// remembered layer of that parent are dropped; remembered layers stay in their slots (those
    /// without one go to the end); live children keep their slots as long as their tree order
    /// agrees, and any other (moved or new) live child goes right before its next live sibling,
    /// or to the end. Remembered layers whose group is gone move to the top level. With
    /// `keepingEveryParent` every parent gets an order; otherwise only parents holding a
    /// remembered layer keep one.
    private mutating func reconcileSlotOrders(keepingEveryParent: Bool) {
        var children: [UUID?: [UUID]] = [:]
        Self.collectChildren(of: nil, in: nodes, into: &children)
        let liveIDs = Set(children.values.joined())
        var outByParent: [UUID?: [UUID]] = [:]
        for deck in rememberedDeckLayers.keys.sorted() {
            guard var entry = rememberedDeckLayers[deck], !liveIDs.contains(entry.id) else { continue }
            if children[entry.parentGroupID] == nil {
                entry.parentGroupID = nil
                rememberedDeckLayers[deck] = entry
            }
            outByParent[entry.parentGroupID, default: []].append(entry.id)
        }
        var reconciled: [UUID?: [UUID]] = [:]
        for (parent, live) in children {
            let out = outByParent[parent] ?? []
            guard keepingEveryParent || !out.isEmpty else { continue }
            reconciled[parent] = Self.reconciledSlotOrder(slotOrders[parent] ?? live, live: live, out: out)
        }
        slotOrders = reconciled
    }

    /// Every parent's (nil for the top level) child ids in tree order.
    private static func collectChildren(
        of parentID: UUID?,
        in list: [MasterLayerNode],
        into result: inout [UUID?: [UUID]]
    ) {
        result[parentID] = list.map(\.id)
        for node in list {
            if case .group(let group) = node {
                collectChildren(of: group.id, in: group.children, into: &result)
            }
        }
    }

    private static func reconciledSlotOrder(_ stored: [UUID], live liveChildren: [UUID], out: [UUID]) -> [UUID] {
        var seenLive = Set<UUID>()
        let live = liveChildren.filter { seenLive.insert($0).inserted }
        let outSet = Set(out)
        var seen = Set<UUID>()
        var order = stored.filter { (seenLive.contains($0) || outSet.contains($0)) && seen.insert($0).inserted }
        order.append(contentsOf: out.filter { seen.insert($0).inserted })

        let position = Dictionary(uniqueKeysWithValues: live.enumerated().map { ($1, $0) })
        let staying = longestOrderedRun(order.filter { seenLive.contains($0) }, by: position)
        order.removeAll { seenLive.contains($0) && !staying.contains($0) }
        for idx in live.indices.reversed() where !staying.contains(live[idx]) {
            if idx + 1 < live.count, let next = order.firstIndex(of: live[idx + 1]) {
                order.insert(live[idx], at: next)
            } else {
                order.append(live[idx])
            }
        }
        return order
    }

    /// The largest set of `ids` whose order already agrees with `position`
    /// (a longest increasing subsequence of their positions).
    private static func longestOrderedRun(_ ids: [UUID], by position: [UUID: Int]) -> Set<UUID> {
        let ranks = ids.map { position[$0] ?? 0 }
        guard ranks != ranks.sorted() else { return Set(ids) }
        var length = [Int](repeating: 1, count: ranks.count)
        var previous = [Int](repeating: -1, count: ranks.count)
        for i in ranks.indices {
            for j in 0..<i where ranks[j] < ranks[i] && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        guard var cursor = length.indices.max(by: { length[$0] < length[$1] }) else { return [] }
        var result = Set<UUID>()
        while cursor >= 0 {
            result.insert(ids[cursor])
            cursor = previous[cursor]
        }
        return result
    }

    /// Slot orders for remembered layers saved with their old neighbours and index (before slot
    /// orders existed): each goes next to a neighbour already in the order — live, or a remembered
    /// layer placed before it — else, the one that sat highest first, back at its old index.
    private mutating func buildSlotOrders(fromLegacy placements: [Int: LegacyRememberedPlacement]) {
        var children: [UUID?: [UUID]] = [:]
        Self.collectChildren(of: nil, in: nodes, into: &children)
        let liveIDs = Set(children.values.joined())
        var pendingByParent: [UUID?: [MasterRememberedDeckLayer]] = [:]
        for deck in rememberedDeckLayers.keys.sorted() {
            guard let entry = rememberedDeckLayers[deck], !liveIDs.contains(entry.id) else { continue }
            let parent = children[entry.parentGroupID] == nil ? nil : entry.parentGroupID
            pendingByParent[parent, default: []].append(entry)
        }
        for (parent, entries) in pendingByParent {
            let live = children[parent] ?? []
            var order = live
            var pending = entries
            while !pending.isEmpty {
                let anchored = pending.indices.lazy.compactMap { idx -> (Int, Int)? in
                    let placement = placements[pending[idx].deck]
                    if let above = placement?.previousSiblingID, let at = order.firstIndex(of: above) {
                        return (idx, at + 1)
                    }
                    if let below = placement?.nextSiblingID, let at = order.firstIndex(of: below) {
                        return (idx, at)
                    }
                    return nil
                }.first
                if let (idx, at) = anchored {
                    order.insert(pending.remove(at: idx).id, at: at)
                    continue
                }
                let index: (MasterRememberedDeckLayer) -> Int = { placements[$0.deck]?.index ?? .max }
                let idx = pending.indices.min { index(pending[$0]) < index(pending[$1]) }!
                let entry = pending.remove(at: idx)
                let liveIndex = index(entry)
                if liveIndex < live.count, let at = order.firstIndex(of: live[liveIndex]) {
                    order.insert(entry.id, at: at)
                } else {
                    order.append(entry.id)
                }
            }
            slotOrders[parent] = order
        }
    }

    private static func removeNode(id: UUID, deleteChildren: Bool, from list: inout [MasterLayerNode]) -> Bool {
        for idx in list.indices {
            if list[idx].id == id {
                switch list[idx] {
                case .abMixer:
                    return false
                case .regular:
                    list.remove(at: idx)
                    return true
                case .group(let group):
                    if deleteChildren {
                        var preservedAB: [MasterLayerNode] = []
                        extractABMixers(from: group.children, into: &preservedAB)
                        list.replaceSubrange(idx...idx, with: preservedAB)
                    } else {
                        list.replaceSubrange(idx...idx, with: group.children)
                    }
                    return true
                }
            }
            if case .group(var group) = list[idx] {
                if removeNode(id: id, deleteChildren: deleteChildren, from: &group.children) {
                    list[idx] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    private static func extractABMixers(from list: [MasterLayerNode], into result: inout [MasterLayerNode]) {
        for node in list {
            switch node {
            case .abMixer:
                result.append(node)
            case .group(let group):
                extractABMixers(from: group.children, into: &result)
            case .regular:
                break
            }
        }
    }

    /// Moves any layer (including the A-B Mixer or nested groups) to a new position in the tree.
    /// Rejects dropping a group into itself or one of its own descendants.
    @discardableResult
    mutating func move(id sourceID: UUID, destination: MoveDestination) -> Bool {
        switch destination {
        case .before(let targetID), .after(let targetID):
            if sourceID == targetID || isSameOrDescendant(targetID, of: sourceID) { return false }
        case .intoGroup(let groupID, _):
            if sourceID == groupID || isSameOrDescendant(groupID, of: sourceID) { return false }
            guard case .group = node(for: groupID) else { return false }
        case .topLevel:
            break
        }

        let snapshot = self
        guard let sourceParent = Self.parent(of: sourceID, in: nodes, parentID: nil) else { return false }
        reconcileSlotOrders(keepingEveryParent: true)
        guard let extracted = Self.extractNode(id: sourceID, from: &nodes) else {
            self = snapshot
            return false
        }

        let inserted: Bool
        switch destination {
        case .before(let targetID):
            inserted = Self.insertNode(extracted, relativeTo: targetID, after: false, in: &nodes)
        case .after(let targetID):
            inserted = Self.insertNode(extracted, relativeTo: targetID, after: true, in: &nodes)
        case .intoGroup(let groupID, let index):
            inserted = Self.insertNode(extracted, intoGroup: groupID, at: index, in: &nodes)
        case .topLevel(let index):
            let clamped = min(max(index, 0), nodes.count)
            nodes.insert(extracted, at: clamped)
            inserted = true
        }

        if !inserted {
            self = snapshot
            return false
        }
        // Only the moved layer changes slot; the slots of layers that are out stay where they are.
        // It leaves its old parent's order and goes right after `targetID` for `.after`, else right
        // before its next live sibling (or to the end), where the reconcile puts a new child.
        slotOrders[sourceParent.id]?.removeAll { $0 == sourceID }
        if case .after(let targetID) = destination,
           let parent = Self.parent(of: sourceID, in: nodes, parentID: nil),
           let at = slotOrders[parent.id]?.firstIndex(of: targetID) {
            slotOrders[parent.id]?.insert(sourceID, at: at + 1)
        }
        reconcileSlotOrders(keepingEveryParent: false)
        return true
    }

    private static func extractNode(id: UUID, from list: inout [MasterLayerNode]) -> MasterLayerNode? {
        for idx in list.indices {
            if list[idx].id == id {
                return list.remove(at: idx)
            }
            if case .group(var group) = list[idx] {
                if let extracted = extractNode(id: id, from: &group.children) {
                    list[idx] = .group(group)
                    return extracted
                }
            }
        }
        return nil
    }

    private static func insertNode(
        _ node: MasterLayerNode,
        relativeTo targetID: UUID,
        after: Bool,
        in list: inout [MasterLayerNode]
    ) -> Bool {
        for idx in list.indices {
            if list[idx].id == targetID {
                list.insert(node, at: after ? idx + 1 : idx)
                return true
            }
            if case .group(var group) = list[idx] {
                if insertNode(node, relativeTo: targetID, after: after, in: &group.children) {
                    list[idx] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    private static func insertNode(
        _ node: MasterLayerNode,
        intoGroup groupID: UUID,
        at index: Int?,
        in list: inout [MasterLayerNode]
    ) -> Bool {
        for idx in list.indices {
            if case .group(var group) = list[idx] {
                if group.id == groupID {
                    group.isExpanded = true
                    let targetIdx = index.map { min(max($0, 0), group.children.count) } ?? group.children.count
                    group.children.insert(node, at: targetIdx)
                    list[idx] = .group(group)
                    return true
                }
                if insertNode(node, intoGroup: groupID, at: index, in: &group.children) {
                    list[idx] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    mutating func update(id: UUID, _ mutate: (inout MasterLayerNode) -> Void) -> Bool {
        Self.updateNode(id: id, in: &nodes, mutate)
    }

    private static func updateNode(
        id: UUID,
        in list: inout [MasterLayerNode],
        _ mutate: (inout MasterLayerNode) -> Void
    ) -> Bool {
        for idx in list.indices {
            if list[idx].id == id {
                mutate(&list[idx])
                return true
            }
            if case .group(var group) = list[idx] {
                if updateNode(id: id, in: &group.children, mutate) {
                    list[idx] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    mutating func toggleGroupExpanded(id: UUID) -> Bool {
        update(id: id) { node in
            if case .group(var group) = node {
                group.isExpanded.toggle()
                node = .group(group)
            }
        }
    }

    @discardableResult
    mutating func rename(id: UUID, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return update(id: id) { node in
            switch node {
            case .abMixer:
                break
            case .regular(var layer):
                layer.name = trimmed
                node = .regular(layer)
            case .group(var group):
                group.name = trimmed
                node = .group(group)
            }
        }
    }
}
