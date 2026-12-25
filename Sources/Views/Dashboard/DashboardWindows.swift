import AppKit

/// The Dashboard's windows (#334): one for each profile that is open, and what the menu of the
/// name in their headers does.
@MainActor
final class DashboardWindows {
    let dashboards: Dashboards
    private var controllers: [Int: DashboardWindowController] = [:]

    init(dashboards: Dashboards) {
        self.dashboards = dashboards
        dashboards.showWindow = { [weak self] in self?.show($0) }
    }

    /// The window of a profile that is there, made on first use.
    func controller(_ id: Int) -> DashboardWindowController {
        if let controller = controllers[id] { return controller }
        let controller = DashboardWindowController(model: dashboards.model(id), dashboards: dashboards)
        controller.makeProfileMenu = { [weak self] in self?.makeMenu(for: id) ?? NSMenu() }
        controllers[id] = controller
        return controller
    }

    /// The profiles with a window, the one used last at the end.
    var open: [Int] { dashboards.recent.filter { controllers[$0]?.openWindow != nil } }

    /// Opens the window of the profile used last, or brings it forward. Without one, a new profile's.
    func showFront() { show(dashboards.frontOrNew.profile.id) }

    func show(_ id: Int) { controller(id).showWindow() }

    // MARK: - The menu of the name

    /// What the name in the window of profile `id` opens.
    func makeMenu(for id: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = open
        for profile in dashboards.store.profiles {
            let item = DeckClosureMenuItem(title: profile.name) { [weak self] in self?.choose(profile.id, in: id) }
            if profile.id == id { item.state = .on }
            let badges = [profile.id != id && open.contains(profile.id) ? "Open" : nil, profile.isOn ? nil : "OFF"].compactMap { $0 }
            if !badges.isEmpty { item.badge = NSMenuItemBadge(string: badges.joined(separator: " · ")) }
            menu.addItem(item)
        }
        guard let name = dashboards.store.profile(id)?.name else { return menu }
        menu.addItem(.separator())
        menu.addItem(DeckClosureMenuItem(title: "New Profile") { [weak self] in
            guard let self else { return }
            showWindow(of: dashboards.add(), beside: id)
        })
        menu.addItem(DeckClosureMenuItem(title: "Duplicate “\(name)”") { [weak self] in
            guard let self, let copy = dashboards.duplicate(id) else { return }
            showWindow(of: copy, beside: id)
        })
        menu.addItem(DeckClosureMenuItem(title: "Rename “\(name)”…") { [weak self] in self?.rename(id) })
        menu.addItem(DeckClosureMenuItem(title: "Delete “\(name)”…") { [weak self] in self?.confirmDelete(id) })
        menu.addItem(.separator())
        menu.addItem(DeckClosureMenuItem(title: "New Window") { [weak self] in self?.openAnother(from: id) })
        return menu
    }

    /// The window of profile `current` shows `id` instead. One that is open elsewhere comes forward.
    func choose(_ id: Int, in current: Int) {
        guard id != current else { return }
        if open.contains(id) { show(id) } else { controller(id).replace(controller(current)) }
    }

    /// Opens a window with the first profile that has none, or with a new one.
    func openAnother(from current: Int) {
        let open = open
        showWindow(of: dashboards.store.profiles.first { !open.contains($0.id) }?.id ?? dashboards.add(), beside: current)
    }

    /// Opens the window of a profile that has none. The one of profile `current` stays as it is.
    private func showWindow(of id: Int, beside current: Int) {
        guard let frame = controller(current).layoutFrame else { return show(id) }
        controller(id).showWindow(near: frame, beside: open.compactMap { controllers[$0]?.layoutFrame })
    }

    private func rename(_ id: Int) {
        guard let window = controller(id).openWindow, let profile = dashboards.store.profile(id) else { return }
        MIDIMappingStore.stopWaitingForInput()
        let sheet = FXPresetNameSheet(title: "Rename Profile", confirm: "Rename", name: profile.name, placeholder: "Profile Name", kind: "profile",
                                      problem: { [store = dashboards.store] in store.problem(with: $0, renaming: id) })
        sheet.begin(in: window) { [weak dashboards] in dashboards?.rename(id, to: $0) }
    }

    private func confirmDelete(_ id: Int) {
        guard let window = controller(id).openWindow, let profile = dashboards.store.profile(id) else { return }
        MIDIMappingStore.stopWaitingForInput()
        let count = profile.controls.count
        let alert = NSAlert()
        alert.messageText = "Delete “\(profile.name)”?"
        alert.informativeText = count == 0 ? "It has no controls."
            : count == 1 ? "Its control and input mappings go with it." : "Its \(count) controls and their input mappings go with it."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            // The window closes: once the sheet is off it.
            DispatchQueue.main.async { [weak self] in self?.delete(id) }
        }
    }

    /// Deletes the profile. Its window goes on with the first one that has none, else it closes.
    func delete(_ id: Int) {
        let profiles = dashboards.store.profiles
        guard profiles.contains(where: { $0.id == id }) else { return }
        let open = open
        if open.contains(id), let next = profiles.first(where: { !open.contains($0.id) })?.id {
            controller(next).replace(controller(id))
        }
        closeForGood(id)
        dashboards.delete(id)
    }

    private func closeForGood(_ id: Int) {
        let controller = controllers.removeValue(forKey: id)
        controller?.openWindow?.close()
        controller?.forgetFrames()
    }

    // MARK: - Launch and layouts

    /// Reopens the windows that were open at the last quit, the one used last in front.
    func restore() {
        for id in dashboards.recent { controller(id).restoreWindow(savedForKey: DashboardWindowController.stateKey(id)) }
    }

    func saveState() {
        for controller in controllers.values { controller.saveState() }
    }

    /// The open windows by profile, as a layout keeps them. Nil without any.
    var layout: [WindowLayout.Deck]? {
        let windows = open.compactMap { id in controllers[id]?.layoutFrame.map { WindowLayout.Deck(number: id, frame: $0) } }
        return windows.isEmpty ? nil : windows
    }

    /// Makes the profiles those of a layout, and closes the windows of the others. Its own windows
    /// come with `applyLayout`.
    func restore(_ profiles: [LayoutState.Dashboard]) {
        for profile in dashboards.store.profiles where !profiles.contains(where: { $0.id == profile.id }) { closeForGood(profile.id) }
        dashboards.restore(profiles)
    }

    /// Opens a layout's windows and closes the rest, the one used last at the end. A profile that is
    /// gone is left out.
    func applyLayout(_ windows: [WindowLayout.Deck]) {
        let windows = windows.compactMap { window in window.number.map { (id: $0, frame: window.frame) } }
            .filter { dashboards.store.profile($0.id) != nil }
        for (id, frame) in windows { controller(id).applyLayout(frame: DashboardWindowController.atLeastMinimum(frame)) }
        for id in open where !windows.contains(where: { $0.id == id }) { controllers[id]?.applyLayout(frame: nil) }
        // Also of those that were open already.
        for (id, _) in windows { dashboards.windowDidOpen(id) }
    }
}
