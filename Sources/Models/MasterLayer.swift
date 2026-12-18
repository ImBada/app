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
        children = (try? c.decodeIfPresent([MasterLayerNode].self, forKey: .children)) ?? []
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

/// Saved per-deck layer preferences remembered when a deck temporarily enters A/B or closes.
struct MasterRememberedDeckLayer: Equatable, Sendable {
    var name: String
    var style: MasterLayerStyle
    var parentGroupID: UUID?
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

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, isEnabled, nodes
    }

    init(isEnabled: Bool = false, nodes: [MasterLayerNode]? = nil) {
        self.isEnabled = isEnabled
        self.nodes = nodes ?? [.abMixer(MasterABLayer())]
        ensureABLayerExists()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? false
        nodes = (try? container.decodeIfPresent([MasterLayerNode].self, forKey: .nodes)) ?? []
        ensureABLayerExists()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(nodes, forKey: .nodes)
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
        let removed = Self.removeNode(id: id, deleteChildren: deleteChildren, from: &nodes)
        if removed { ensureABLayerExists() }
        return removed
    }

    /// Synchronizes deck-backed regular layers so they mirror `openDecks` excluding `abDecks`.
    /// Non-deck regular layers (for future independent sources) are left untouched.
    @discardableResult
    mutating func syncDecks(
        openDecks: [Int],
        abDecks: Set<Int>,
        remembered: inout [Int: MasterRememberedDeckLayer]
    ) -> Bool {
        let before = nodes
        let eligibleOrdered = openDecks.filter { !abDecks.contains($0) }
        let eligibleSet = Set(eligibleOrdered)

        var keptDecks = Set<Int>()
        Self.pruneDeckLayers(
            in: &nodes,
            parentGroupID: nil,
            eligible: eligibleSet,
            keptDecks: &keptDecks,
            remembered: &remembered
        )

        for deck in eligibleOrdered where !keptDecks.contains(deck) {
            let saved = remembered[deck]
            var layer = MasterRegularLayer(name: saved?.name ?? "Deck \(deck)", source: .deck(deck))
            if let style = saved?.style { layer.style = style }
            let node = MasterLayerNode.regular(layer)
            if let groupID = saved?.parentGroupID,
               Self.appendNode(node, intoGroup: groupID, in: &nodes) {
                // Restored into its previous group
            } else {
                nodes.append(node)
            }
            keptDecks.insert(deck)
        }

        ensureABLayerExists()
        return nodes != before
    }

    private static func pruneDeckLayers(
        in list: inout [MasterLayerNode],
        parentGroupID: UUID?,
        eligible: Set<Int>,
        keptDecks: inout Set<Int>,
        remembered: inout [Int: MasterRememberedDeckLayer]
    ) {
        var idx = 0
        while idx < list.count {
            switch list[idx] {
            case .abMixer:
                idx += 1
            case .regular(let layer):
                guard layer.source.isDeckManaged else {
                    idx += 1
                    continue
                }
                guard let deck = layer.source.deckNumber else {
                    list.remove(at: idx)
                    continue
                }
                if !eligible.contains(deck) {
                    remembered[deck] = MasterRememberedDeckLayer(
                        name: layer.name,
                        style: layer.style,
                        parentGroupID: parentGroupID
                    )
                    list.remove(at: idx)
                    continue
                }
                if keptDecks.contains(deck) {
                    list.remove(at: idx)
                    continue
                }
                keptDecks.insert(deck)
                idx += 1
            case .group(var group):
                pruneDeckLayers(
                    in: &group.children,
                    parentGroupID: group.id,
                    eligible: eligible,
                    keptDecks: &keptDecks,
                    remembered: &remembered
                )
                list[idx] = .group(group)
                idx += 1
            }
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
