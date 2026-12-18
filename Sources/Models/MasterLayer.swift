import Foundation

/// How a Master Layer (or Group Layer) blends over the layers beneath it.
enum MasterLayerBlendMode: Int32, CaseIterable, Identifiable, Codable, Sendable {
    case normal = 0
    case add = 1
    case screen = 2
    case multiply = 3

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .normal:   return "Normal"
        case .add:      return "Add"
        case .screen:   return "Screen"
        case .multiply: return "Multiply"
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
/// to put it back as the same layer (same id, name and style) in the same place.
struct MasterRememberedDeckLayer: Codable, Equatable, Sendable {
    var deck: Int
    var id: UUID
    var name: String
    var style: MasterLayerStyle
    /// Group the layer sat in; nil for the top level.
    var parentGroupID: UUID?
    /// Position among its siblings when it was taken out.
    var index: Int
    /// Siblings directly above and below it when it was taken out.
    var previousSiblingID: UUID?
    var nextSiblingID: UUID?

    private enum CodingKeys: String, CodingKey {
        case deck, id, name, parentGroupID, index, previousSiblingID, nextSiblingID
    }

    init(
        deck: Int,
        id: UUID,
        name: String,
        style: MasterLayerStyle,
        parentGroupID: UUID?,
        index: Int,
        previousSiblingID: UUID?,
        nextSiblingID: UUID?
    ) {
        self.deck = deck
        self.id = id
        self.name = name
        self.style = style
        self.parentGroupID = parentGroupID
        self.index = index
        self.previousSiblingID = previousSiblingID
        self.nextSiblingID = nextSiblingID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deck = try c.decode(Int.self, forKey: .deck)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Deck \(deck)"
        style = try MasterLayerStyle.decode(from: decoder)
        parentGroupID = (try? c.decodeIfPresent(UUID.self, forKey: .parentGroupID)) ?? nil
        index = max(0, (try? c.decodeIfPresent(Int.self, forKey: .index)) ?? Int.max)
        previousSiblingID = (try? c.decodeIfPresent(UUID.self, forKey: .previousSiblingID)) ?? nil
        nextSiblingID = (try? c.decodeIfPresent(UUID.self, forKey: .nextSiblingID)) ?? nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deck, forKey: .deck)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try style.encodeFields(into: encoder)
        try c.encodeIfPresent(parentGroupID, forKey: .parentGroupID)
        try c.encode(index, forKey: .index)
        try c.encodeIfPresent(previousSiblingID, forKey: .previousSiblingID)
        try c.encodeIfPresent(nextSiblingID, forKey: .nextSiblingID)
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
    /// Schema the stack was decoded from (`currentSchemaVersion` for new stacks). A newer
    /// version means some nodes may have been skipped; encoding always writes the current one,
    /// because only what this version understood is written back.
    private(set) var schemaVersion: Int

    var isFromNewerSchema: Bool { schemaVersion > Self.currentSchemaVersion }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isEnabled, nodes, rememberedDecks
    }

    init(isEnabled: Bool = false, nodes: [MasterLayerNode]? = nil) {
        self.isEnabled = isEnabled
        self.nodes = nodes ?? [.abMixer(MasterABLayer())]
        self.rememberedDeckLayers = [:]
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
        ensureABLayerExists()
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
    }

    /// The decoded schema version is bookkeeping, not layer content.
    static func == (lhs: MasterLayerStack, rhs: MasterLayerStack) -> Bool {
        lhs.isEnabled == rhs.isEnabled
            && lhs.nodes == rhs.nodes
            && lhs.rememberedDeckLayers == rhs.rememberedDeckLayers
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
        let node = MasterLayerNode.regular(layer)
        if let groupID, Self.appendNode(node, intoGroup: groupID, in: &nodes) {
            return layer.id
        }
        nodes.append(node)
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
        let node = MasterLayerNode.group(group)
        if let groupID, Self.appendNode(node, intoGroup: groupID, in: &nodes) {
            return group.id
        }
        nodes.append(node)
        return group.id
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
        let location = Self.location(of: id, in: nodes, parentID: nil)
        let removedGroup: MasterGroupLayer?
        if case .group(let group) = node(for: id) { removedGroup = group } else { removedGroup = nil }
        let removed = Self.removeNode(id: id, deleteChildren: deleteChildren, from: &nodes)
        guard removed else { return false }
        if let removedGroup, let location {
            rehomeRememberedLayers(afterRemoving: removedGroup, at: location, childrenPromoted: !deleteChildren)
        }
        ensureABLayerExists()
        return true
    }

    /// Where a node sits: its parent group (nil for the top level), its index and its siblings.
    private struct NodeLocation {
        let parentID: UUID?
        let index: Int
        let siblings: [MasterLayerNode]
    }

    private static func location(of id: UUID, in list: [MasterLayerNode], parentID: UUID?) -> NodeLocation? {
        for (idx, node) in list.enumerated() {
            if node.id == id { return NodeLocation(parentID: parentID, index: idx, siblings: list) }
            if case .group(let group) = node,
               let found = location(of: id, in: group.children, parentID: group.id) {
                return found
            }
        }
        return nil
    }

    /// Remembered deck layers that pointed into (or at) a removed group follow its children:
    /// to the group's former position when they were promoted, next to it when they were deleted.
    private mutating func rehomeRememberedLayers(
        afterRemoving group: MasterGroupLayer,
        at location: NodeLocation,
        childrenPromoted: Bool
    ) {
        let before = location.index > 0 ? location.siblings[location.index - 1].id : nil
        let after = location.index + 1 < location.siblings.count ? location.siblings[location.index + 1].id : nil
        let firstPromoted = childrenPromoted ? group.children.first?.id : nil
        let lastPromoted = childrenPromoted ? group.children.last?.id : nil
        for (deck, var entry) in rememberedDeckLayers {
            if entry.parentGroupID == group.id {
                entry.parentGroupID = location.parentID
                if childrenPromoted {
                    entry.index = location.index + min(entry.index, group.children.count)
                    if entry.previousSiblingID == nil { entry.previousSiblingID = before }
                    if entry.nextSiblingID == nil { entry.nextSiblingID = after }
                } else {
                    entry.index = location.index
                    entry.previousSiblingID = before
                    entry.nextSiblingID = after
                }
            } else {
                if entry.previousSiblingID == group.id { entry.previousSiblingID = lastPromoted ?? before }
                if entry.nextSiblingID == group.id { entry.nextSiblingID = firstPromoted ?? after }
            }
            rememberedDeckLayers[deck] = entry
        }
    }

    /// Synchronizes deck-backed regular layers so they mirror `openDecks` excluding `abDecks`.
    /// Layers leaving the tree are remembered and come back with the same id, name, style and
    /// place. With `keepUnopenedDecks` (while decks are still being restored at launch) layers of
    /// decks that have not opened yet stay where they are instead of being taken out.
    /// Non-deck regular layers (for future independent sources) are left untouched.
    @discardableResult
    mutating func syncDecks(
        openDecks: [Int],
        abDecks: Set<Int>,
        keepUnopenedDecks: Bool = false
    ) -> Bool {
        let beforeNodes = nodes
        let beforeRemembered = rememberedDeckLayers
        let eligibleOrdered = openDecks.filter { !abDecks.contains($0) }
        let eligibleSet = Set(eligibleOrdered)
        let openSet = Set(openDecks)

        var keptDecks = Set<Int>()
        // Layers already out of the tree: a layer leaving next to one of them anchors to it, so
        // layers leaving one after another still come back in their original order.
        let ghosts = rememberedDeckLayers.values.filter { node(for: $0.id) == nil }
        Self.pruneDeckLayers(
            in: &nodes,
            parentGroupID: nil,
            shouldKeep: { deck in eligibleSet.contains(deck) || (keepUnopenedDecks && !openSet.contains(deck)) },
            ghosts: ghosts,
            keptDecks: &keptDecks,
            remembered: &rememberedDeckLayers
        )
        for deck in keptDecks {
            rememberedDeckLayers.removeValue(forKey: deck)
        }

        let missing = eligibleOrdered.filter { !keptDecks.contains($0) }
        var pendingRemembered = missing.compactMap { rememberedDeckLayers[$0] }
        while !pendingRemembered.isEmpty {
            // Anchored layers first, so adjacent layers coming back together keep their order;
            // otherwise the one that sat highest goes back by index and becomes an anchor itself.
            let pick = pendingRemembered.firstIndex { anchorPlacement(for: $0) != nil }
                ?? pendingRemembered.indices.min { pendingRemembered[$0].index < pendingRemembered[$1].index }!
            let entry = pendingRemembered.remove(at: pick)
            restoreRememberedLayer(entry)
            rememberedDeckLayers.removeValue(forKey: entry.deck)
            keptDecks.insert(entry.deck)
        }
        for deck in missing where !keptDecks.contains(deck) {
            nodes.append(.regular(MasterRegularLayer(name: "Deck \(deck)", source: .deck(deck))))
            keptDecks.insert(deck)
        }

        ensureABLayerExists()
        return nodes != beforeNodes || rememberedDeckLayers != beforeRemembered
    }

    private enum AnchorPlacement {
        case after(UUID)
        case before(UUID)
    }

    /// The remembered layer's parent group still exists (or it sat at the top level).
    private func isParentAvailable(_ entry: MasterRememberedDeckLayer) -> Bool {
        guard let parentID = entry.parentGroupID else { return true }
        if case .group = node(for: parentID) { return true }
        return false
    }

    private func siblings(inGroup parentID: UUID?) -> [MasterLayerNode]? {
        guard let parentID else { return nodes }
        if case .group(let group) = node(for: parentID) { return group.children }
        return nil
    }

    /// A neighbour the layer can go back next to: in its own parent when that still exists,
    /// anywhere in the tree when the parent is gone. A neighbour that is itself still out of the
    /// tree is passed over to its own neighbour on the same side, so layers that left one after
    /// another keep their order whichever comes back first.
    private func anchorPlacement(for entry: MasterRememberedDeckLayer) -> AnchorPlacement? {
        let parentAvailable = isParentAvailable(entry)
        let list = parentAvailable ? (siblings(inGroup: entry.parentGroupID) ?? []) : []
        let isPlaceable: (UUID) -> Bool = { anchor in
            parentAvailable ? list.contains { $0.id == anchor } : self.node(for: anchor) != nil
        }
        let sides: [(UUID?, KeyPath<MasterRememberedDeckLayer, UUID?>, (UUID) -> AnchorPlacement)] = [
            (entry.previousSiblingID, \.previousSiblingID, AnchorPlacement.after),
            (entry.nextSiblingID, \.nextSiblingID, AnchorPlacement.before),
        ]
        // Direct neighbours first, then through neighbours that are still out of the tree.
        for (anchor, _, placement) in sides {
            if let anchor, isPlaceable(anchor) { return placement(anchor) }
        }
        for (anchor, side, placement) in sides {
            var current = anchor
            var visited: Set<UUID> = [entry.id]
            while let id = current, visited.insert(id).inserted {
                if isPlaceable(id) { return placement(id) }
                guard let ghost = rememberedGhost(id: id),
                      !parentAvailable || ghost.parentGroupID == entry.parentGroupID else { break }
                current = ghost[keyPath: side]
            }
        }
        return nil
    }

    /// A remembered layer that is still out of the tree.
    private func rememberedGhost(id: UUID) -> MasterRememberedDeckLayer? {
        guard node(for: id) == nil else { return nil }
        return rememberedDeckLayers.values.first { $0.id == id }
    }

    private mutating func restoreRememberedLayer(_ entry: MasterRememberedDeckLayer) {
        let id = node(for: entry.id) == nil ? entry.id : UUID()
        var layer = MasterRegularLayer(id: id, name: entry.name, source: .deck(entry.deck))
        layer.style = entry.style
        let node = MasterLayerNode.regular(layer)

        switch anchorPlacement(for: entry) {
        case .after(let anchor):
            if Self.insertNode(node, relativeTo: anchor, after: true, in: &nodes) { return }
        case .before(let anchor):
            if Self.insertNode(node, relativeTo: anchor, after: false, in: &nodes) { return }
        case nil:
            break
        }
        // No neighbour left: back at its old index, without expanding a collapsed group.
        if isParentAvailable(entry) {
            if let parentID = entry.parentGroupID {
                if Self.withChildren(ofGroup: parentID, in: &nodes, { children in
                    children.insert(node, at: min(entry.index, children.count))
                }) { return }
            } else {
                nodes.insert(node, at: min(entry.index, nodes.count))
                return
            }
        }
        nodes.append(node)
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

    private static func pruneDeckLayers(
        in list: inout [MasterLayerNode],
        parentGroupID: UUID?,
        shouldKeep: (Int) -> Bool,
        ghosts: [MasterRememberedDeckLayer],
        keptDecks: inout Set<Int>,
        remembered: inout [Int: MasterRememberedDeckLayer]
    ) {
        // Neighbours are read from the list as it was, so layers leaving together can anchor
        // to each other and come back in their original order.
        let original = list
        let siblingGhosts = ghosts.filter { $0.parentGroupID == parentGroupID }
        var removeIndices = IndexSet()
        for idx in original.indices {
            switch original[idx] {
            case .abMixer:
                break
            case .regular(let layer):
                guard layer.source.isDeckManaged else { break }
                guard let deck = layer.source.deckNumber else {
                    removeIndices.insert(idx)
                    break
                }
                if keptDecks.contains(deck) {
                    removeIndices.insert(idx)
                } else if !shouldKeep(deck) {
                    let others = siblingGhosts.filter { $0.deck != deck && $0.id != layer.id }
                    let previous = idx > 0 ? original[idx - 1].id : nil
                    let next = idx + 1 < original.count ? original[idx + 1].id : nil
                    remembered[deck] = MasterRememberedDeckLayer(
                        deck: deck,
                        id: layer.id,
                        name: layer.name,
                        style: layer.style,
                        parentGroupID: parentGroupID,
                        index: idx,
                        previousSiblingID: adjacentGhost(
                            of: layer.id, treeNeighbour: previous, among: others,
                            towards: \.nextSiblingID, away: \.previousSiblingID
                        ) ?? previous,
                        nextSiblingID: adjacentGhost(
                            of: layer.id, treeNeighbour: next, among: others,
                            towards: \.previousSiblingID, away: \.nextSiblingID
                        ) ?? next
                    )
                    removeIndices.insert(idx)
                } else {
                    keptDecks.insert(deck)
                }
            case .group(var group):
                pruneDeckLayers(
                    in: &group.children,
                    parentGroupID: group.id,
                    shouldKeep: shouldKeep,
                    ghosts: ghosts,
                    keptDecks: &keptDecks,
                    remembered: &remembered
                )
                list[idx] = .group(group)
            }
        }
        for idx in removeIndices.reversed() {
            list.remove(at: idx)
        }
    }

    /// The remembered layer that sat directly between a leaving layer and its neighbour in the tree
    /// on one side: it names the leaving layer as its neighbour (`towards`), and following its
    /// other side (`away`) through layers still out of the tree reaches that same tree neighbour.
    /// Of several, the one closest to the leaving layer: no other one names it on the `away` side.
    private static func adjacentGhost(
        of layerID: UUID,
        treeNeighbour: UUID?,
        among ghosts: [MasterRememberedDeckLayer],
        towards: KeyPath<MasterRememberedDeckLayer, UUID?>,
        away: KeyPath<MasterRememberedDeckLayer, UUID?>
    ) -> UUID? {
        let byID = Dictionary(ghosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func reachesTreeNeighbour(_ ghost: MasterRememberedDeckLayer) -> Bool {
            var current = ghost[keyPath: away]
            var visited: Set<UUID> = [layerID, ghost.id]
            while let id = current, let next = byID[id], visited.insert(id).inserted {
                current = next[keyPath: away]
            }
            return current == treeNeighbour
        }
        let candidates = ghosts
            .filter { $0[keyPath: towards] == layerID && reachesTreeNeighbour($0) }
            .sorted { $0.deck < $1.deck }
        let closest = candidates.first { candidate in
            !candidates.contains { $0.id != candidate.id && $0[keyPath: away] == candidate.id }
        }
        return (closest ?? candidates.first)?.id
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

        let snapshot = nodes
        guard let extracted = Self.extractNode(id: sourceID, from: &nodes) else { return false }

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
            nodes = snapshot
            return false
        }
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
