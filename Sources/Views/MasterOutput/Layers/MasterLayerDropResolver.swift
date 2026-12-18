import Foundation

/// Visual highlight shown on a row during drag-and-drop.
enum MasterLayerDropHighlight: Equatable, Sendable {
    case none
    case before
    case after
    /// Insertion line under an expanded group's header, indented one level: the drop becomes the group's first child.
    case firstChild
    case intoGroup
}

/// Resolved drop target for a layer drag operation.
struct MasterLayerDropProposal: Equatable, Sendable {
    let destination: MasterLayerStack.MoveDestination
    let highlightedRowID: UUID?
    let highlight: MasterLayerDropHighlight
    let atBottom: Bool
}

/// Pure drag-and-drop target resolver for the Master Layers list.
/// Separated from AppKit view coordinates so drag edge cases can be unit-tested directly.
enum MasterLayerDropResolver {
    /// Resolves a drop over a specific row (`rowIndex`, with normalized vertical position `relativeY` in 0...1),
    /// or below the last row when `rowIndex == nil && isBelowLastRow`.
    static func resolve(
        sourceID: UUID,
        in stack: MasterLayerStack,
        rows: [MasterLayerRow],
        rowIndex: Int?,
        relativeY: Double,
        isBelowLastRow: Bool
    ) -> MasterLayerDropProposal? {
        // The dragged layer can vanish mid-drag (its deck closed, or it moved into A-B Mix).
        guard stack.node(for: sourceID) != nil else { return nil }
        guard let rowIndex else {
            guard isBelowLastRow, !rows.isEmpty else { return nil }
            return MasterLayerDropProposal(
                destination: .topLevel(at: stack.nodes.count),
                highlightedRowID: nil,
                highlight: .none,
                atBottom: true
            )
        }

        guard rows.indices.contains(rowIndex) else { return nil }
        let target = rows[rowIndex]
        if sourceID == target.id || stack.isSameOrDescendant(target.id, of: sourceID) {
            return nil
        }

        if target.node.isGroup {
            if relativeY < 0.25 {
                return MasterLayerDropProposal(
                    destination: .before(target.id),
                    highlightedRowID: target.id,
                    highlight: .before,
                    atBottom: false
                )
            } else if relativeY > 0.75 {
                // An expanded group's children are drawn right below its header, so `.after(group)`
                // (which lands past every descendant) would not match a line under the header.
                // There the bottom quarter inserts the layer as the group's first child instead.
                if case .group(let group) = target.node, group.isExpanded, target.childCount > 0 {
                    return MasterLayerDropProposal(
                        destination: .intoGroup(target.id, at: 0),
                        highlightedRowID: target.id,
                        highlight: .firstChild,
                        atBottom: false
                    )
                }
                return MasterLayerDropProposal(
                    destination: .after(target.id),
                    highlightedRowID: target.id,
                    highlight: .after,
                    atBottom: false
                )
            } else {
                return MasterLayerDropProposal(
                    destination: .intoGroup(target.id, at: nil),
                    highlightedRowID: target.id,
                    highlight: .intoGroup,
                    atBottom: false
                )
            }
        } else if relativeY < 0.5 {
            return MasterLayerDropProposal(
                destination: .before(target.id),
                highlightedRowID: target.id,
                highlight: .before,
                atBottom: false
            )
        } else {
            return MasterLayerDropProposal(
                destination: .after(target.id),
                highlightedRowID: target.id,
                highlight: .after,
                atBottom: false
            )
        }
    }
}
