import Foundation

/// Drawn LFO shapes that several controls share: linked ones have the same `FXAutomation.link`, and
/// each keeps the shape itself, so it stays when another leaves. The controls of closed decks take
/// part too, in their kept chains.
extension FXMappingEngine {
    /// A control with a drawn shape, also one that is off or moves with something else now.
    struct DrawnControl {
        let target: FXMappingTarget
        let effect: UUID
        let shape: FXDrawnShape
        let link: UUID?
    }

    /// The controls with a drawn shape: by deck, Master last, then as their rows and the rows' controls.
    var drawnControls: [DrawnControl] {
        var controls: [DrawnControl] = []
        for scope in FXScope.all {
            guard let chain = chainOrKept(for: scope) else { continue }
            var numbers: [String: Int] = [:]
            for effect in chain.effects {
                let number = numbers[effect.kindID, default: 0] + 1
                numbers[effect.kindID] = number
                var drawn: [DrawnControl] = []
                for (control, automation) in effect.automations {
                    guard let shape = automation.drawing else { continue }
                    let target = FXMappingTarget(scope: scope, kindID: effect.kindID, number: number, control: control)
                    drawn.append(DrawnControl(target: target, effect: effect.id, shape: shape, link: automation.link))
                }
                controls += drawn.sorted { $0.target < $1.target }
            }
        }
        return controls
    }

    /// The link that others join to share the control's shape, made if it has none. Nil when the
    /// control or its shape is gone.
    func link(of drawn: DrawnControl) -> (link: UUID, shape: FXDrawnShape)? {
        flush()
        var joined: (link: UUID, shape: FXDrawnShape)?
        editChain(of: drawn.target.scope) { effect in
            guard effect.id == drawn.effect, var automation = effect.automations[drawn.target.control],
                  let shape = automation.drawing else { return false }
            let link = automation.link ?? UUID()
            joined = (link, shape)
            guard automation.link == nil else { return false }
            automation.share(link)
            effect.automations[drawn.target.control] = automation
            return true
        }
        return joined
    }

    /// Gives every control with the link the shape.
    func show(_ shape: FXDrawnShape, on link: UUID) {
        flush()
        for scope in FXScope.all {
            editChain(of: scope) { effect in
                var hasChanged = false
                for (control, var automation) in effect.automations where automation.link == link && automation.drawing != shape {
                    automation.follow(shape)
                    effect.automations[control] = automation
                    hasChanged = true
                }
                return hasChanged
            }
        }
    }

    private func chainOrKept(for scope: FXScope) -> FXChain? { chain(for: scope) ?? autosave?.chains[scope] }

    /// Publishes the chain, or keeps a closed deck's, if `change` returns true for one of its effects.
    private func editChain(of scope: FXScope, _ change: (inout FXInstance) -> Bool) {
        guard var chain = chainOrKept(for: scope) else { return }
        var effects = chain.effects
        var hasChanged = false
        for index in effects.indices where change(&effects[index]) { hasChanged = true }
        guard hasChanged else { return }
        chain.effects = effects
        if self.chain(for: scope) != nil {
            set(chain, for: scope)
            published.send(scope)
        } else {
            autosave?.remember(chain, for: scope)
            autosave?.chainDidChange()
        }
    }
}
