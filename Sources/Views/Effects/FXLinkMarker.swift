import AppKit

/// While a control of a Dashboard is being edited (#132), covers an effect control that it can
/// move, like an input mapping marker in purple: a click links the two, or takes the link away.
/// One that is linked shows the Dashboard control's name.
final class FXLinkMarker: RoundedControlButton {
    let mappingTarget: FXMappingTarget
    private let dashboards: Dashboards
    private(set) var isLinked = false

    init(target: FXMappingTarget, dashboards: Dashboards) {
        mappingTarget = target
        self.dashboards = dashboards
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 4
        cell?.lineBreakMode = .byTruncatingTail
        onPress = {
            guard let model = dashboards.linking, let control = model.linkingControl else { return }
            model.toggleLink(to: .effect(target), of: control.id)
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hoverDidChange() { refresh() }

    /// Follows the Dashboard's selected control; hidden when it cannot move this one.
    func refresh() {
        guard let control = dashboards.linking?.linkingControl, control.kind.canLink(.effect(mappingTarget)) else {
            isHidden = true
            return
        }
        isHidden = false
        isLinked = control.links.contains { $0.target == .effect(mappingTarget) }
        fillColor = DashboardLook.blend(DashboardLook.purple, isLinked ? (isHovering ? 0.52 : 0.42) : (isHovering ? 0.24 : 0.08))
        borderColor = isLinked ? DashboardLook.selection : DashboardLook.purple.withAlphaComponent(0.42)
        // On/Off is too narrow for a name.
        let text = !isLinked ? "+" : bounds.width >= 50 ? control.title : "✓"
        setText(text, font: .systemFont(ofSize: isLinked ? 9 : 11, weight: isLinked ? .semibold : .medium),
                color: isLinked || isHovering ? .white : DashboardLook.paleLink.withAlphaComponent(0.55))
        let help = isLinked ? "Unlink from \(control.title)" : "Link to \(control.title)"
        if toolTip != help { toolTip = help }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { refresh() }
    }
}

extension EffectsViewModel {
    /// Whether the Dashboard waits for a control to link to. The window's own modes come first.
    var isLinking: Bool { dashboards?.linking != nil && !isAutomating && !engine.midi.isMappingMode }

    /// "Add to Dashboard" for the control's own menu: a new control that moves it, in the profile
    /// used last, or in a new one without any.
    func dashboardItem(for target: FXMappingTarget) -> NSMenuItem? {
        guard let dashboards else { return nil }
        let several = dashboards.store.profiles.count > 1
        let place = several ? dashboards.front?.profile.title ?? DashboardProfile.firstName : DashboardProfile.firstName
        let title = target.control.axisName.map { "Add \($0) to \(place)" } ?? "Add to \(place)"
        let kinds = [DashboardControl.Kind.knob, .fader, .button].filter { $0.canLink(.effect(target)) }
        guard kinds.count > 1 else {
            return kinds.first.map { kind in DeckClosureMenuItem(title: title) { dashboards.frontOrNew.add(kind, linkedTo: target) } }
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for kind in kinds {
            menu.addItem(DeckClosureMenuItem(title: "New \(kind.title)") { dashboards.frontOrNew.add(kind, linkedTo: target) })
        }
        item.submenu = menu
        return item
    }
}
