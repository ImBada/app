import AppKit

/// Which of several profiles have a window open, and which was used last.
@MainActor
final class RecentProfiles {
    private let key: String
    private let defaults: UserDefaults
    /// Every profile, the one whose window was used last at the end. New ones come first.
    private(set) var ids: [Int]
    /// Those with a window.
    private var open: Set<Int> = []

    /// `all`: the profiles that are there. `key`: where the order is kept for the next launch.
    init(_ all: [Int], key: String, defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
        let saved = defaults.array(forKey: key) as? [Int] ?? []
        ids = all.reversed().filter { !saved.contains($0) } + saved.filter(all.contains)
    }

    /// The one used last, of those with a window if any has one. Nil without profiles.
    var front: Int? { ids.last(where: open.contains) ?? ids.last }

    func windowDidOpen(_ id: Int) {
        open.insert(id)
        set(ids.filter { $0 != id } + [id])
    }

    func windowDidBecomeKey(_ id: Int) {
        guard open.contains(id) else { return }
        set(ids.filter { $0 != id } + [id])
    }

    func windowDidClose(_ id: Int) { open.remove(id) }

    func add(_ new: [Int]) { set(new.reversed() + ids) }
    func remove(_ id: Int) { set(ids.filter { $0 != id }) }

    private func set(_ ids: [Int]) {
        guard ids != self.ids else { return }
        self.ids = ids
        defaults.set(ids, forKey: key)
    }
}

/// What `ProfileWindows` shows, each in a window of its own: the Dashboard's profiles, or every Clips.
@MainActor
protocol WindowProfiles: AnyObject {
    /// In the order the menu lists them.
    var names: [(id: Int, name: String)] { get }
    var recent: RecentProfiles { get }
    /// Why `name` cannot name a new one, or `id` renamed.
    func problem(with name: String, renaming id: Int?) -> FXPresetNameProblem?
    func add() -> Int
    func duplicate(_ id: Int) -> Int?
    func rename(_ id: Int, to name: String)
    /// Its window is closed.
    func delete(_ id: Int)
}

/// The window of one profile. `ProfileWindows` has them all.
@MainActor
class ProfileWindowController: ToolWindowController, LayoutWindowController {
    /// The menu of the profile's name in the header.
    var makeProfileMenu: () -> NSMenu = { NSMenu() }

    /// The window's content at its smallest.
    var minimumSize: NSSize { .zero }
    /// Another profile takes the window's place now.
    func willBeReplaced() {}

    var layoutFrame: NSRect? { openWindow.map(savedFrame) }

    /// `frame` with room for the header, from its top left. One that was saved before the header had
    /// this much can be narrower, and `setFrame` does not keep to `contentMinSize`.
    func atLeastMinimum(_ frame: NSRect) -> NSRect { SavedWindowFrame.grown(frame, toAtLeast: minimumSize) }

    override func move(_ window: NSWindow, to frame: NSRect) {
        super.move(window, to: atLeastMinimum(frame))
    }

    // MARK: - Taking another's place

    /// Opens this closed window where `other` is, as large as it last was, and closes that one.
    func replace(_ other: ProfileWindowController) {
        other.willBeReplaced()
        guard let old = other.openWindow else { return showWindow() }
        let window = loadWindow()
        let behaviors = (old.animationBehavior, window.animationBehavior)
        // One turns into the other: neither zooms in or out.
        old.animationBehavior = .none
        window.animationBehavior = .none
        present(at: Self.frame((lastFrame ?? old.frame).size, from: old.frame, in: old.screen), makeKey: true)
        old.close()
        (old.animationBehavior, window.animationBehavior) = behaviors
    }

    /// Opens this closed window where it last was, or on `frame`, and further down to the right while
    /// one of `others` has its corner there. Up or to the left where the screen ends: AppKit moves a
    /// window it opens inside the screen, which could put it on top of the other.
    func showWindow(near frame: NSRect, beside others: [NSRect]) {
        var frame = lastFrame ?? frame
        func area(_ rect: NSRect) -> CGFloat { rect.width * rect.height }
        let visible = NSScreen.screens.map(\.visibleFrame).filter { $0.intersects(frame) }
            .max { area($0.intersection(frame)) < area($1.intersection(frame)) } ?? .infinite
        frame.origin.x = max(min(frame.minX, visible.maxX - frame.width), visible.minX)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        let step = NSSize(width: frame.maxX + 30 > visible.maxX ? -30 : 30, height: frame.minY - 30 < visible.minY ? 30 : -30)
        while others.contains(where: { abs($0.minX - frame.minX) < 15 && abs($0.maxY - frame.maxY) < 15 }) {
            frame.origin.x += step.width
            frame.origin.y = min(frame.minY + step.height, visible.maxY - frame.height)
        }
        present(at: frame, makeKey: true)
    }

    /// `size` with the top left of `frame`, moved up as far as it takes to show its bottom, and to the
    /// left to reach no further over that edge than `frame` does.
    static func frame(_ size: NSSize, from frame: NSRect, in screen: NSScreen?) -> NSRect {
        var result = NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        guard let visible = screen?.visibleFrame else { return result }
        result.origin.x = max(min(result.minX, max(visible.maxX, frame.maxX) - size.width), min(visible.minX, frame.minX))
        result.origin.y = min(max(result.minY, visible.minY), max(visible.maxY, frame.maxY) - size.height)
        return result
    }
}

/// The windows of several profiles (#334): one for each that is open, and what the menu of the name in
/// their headers does.
@MainActor
class ProfileWindows<Profiles: WindowProfiles, Controller: ProfileWindowController> {
    let profiles: Profiles
    private var controllers: [Int: Controller] = [:]

    init(profiles: Profiles) { self.profiles = profiles }

    // MARK: - What each kind does its own way

    /// What one is called in the menu and the sheets.
    var kind: String { "Profile" }
    /// The same inside of a sentence.
    var noun: String { kind.lowercased() }
    func makeController(_ id: Int) -> Controller { fatalError("makeController(_:) has not been implemented") }
    /// Where its window's frame is saved while it is open.
    func stateKey(_ id: Int) -> String { fatalError("stateKey(_:) has not been implemented") }
    /// What the menu says about it, besides that it is open.
    func badge(of id: Int) -> String? { nil }
    /// What goes with it, for the question before it is deleted.
    func losses(of id: Int) -> String { "" }

    // MARK: - Windows

    /// The window of a profile that is there, made on first use.
    func controller(_ id: Int) -> Controller {
        if let controller = controllers[id] { return controller }
        let controller = makeController(id)
        controller.makeProfileMenu = { [weak self] in self?.makeMenu(for: id) ?? NSMenu() }
        controllers[id] = controller
        return controller
    }

    /// The profiles with a window, the one used last at the end.
    var open: [Int] { profiles.recent.ids.filter { controllers[$0]?.openWindow != nil } }

    private func isThere(_ id: Int) -> Bool { profiles.names.contains { $0.id == id } }
    private var firstWithoutWindow: Int? {
        let open = open
        return profiles.names.first { !open.contains($0.id) }?.id
    }

    /// Opens the window of the profile used last, or brings it forward. Without one, a new profile's.
    func showFront() { show(profiles.recent.front ?? profiles.add()) }

    func show(_ id: Int) { controller(id).showWindow() }

    // MARK: - The menu of the name

    /// What the name in the window of profile `id` opens.
    func makeMenu(for id: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = open
        for profile in profiles.names {
            let item = DeckClosureMenuItem(title: profile.name) { [weak self] in self?.choose(profile.id, in: id) }
            if profile.id == id { item.state = .on }
            let badges = [profile.id != id && open.contains(profile.id) ? "Open" : nil, badge(of: profile.id)].compactMap { $0 }
            if !badges.isEmpty { item.badge = NSMenuItemBadge(string: badges.joined(separator: " · ")) }
            menu.addItem(item)
        }
        guard let name = name(id) else { return menu }
        menu.addItem(.separator())
        menu.addItem(DeckClosureMenuItem(title: "New \(kind)") { [weak self] in
            guard let self else { return }
            showWindow(of: profiles.add(), beside: id)
        })
        menu.addItem(DeckClosureMenuItem(title: "Duplicate “\(name)”") { [weak self] in
            guard let self, let copy = profiles.duplicate(id) else { return }
            showWindow(of: copy, beside: id)
        })
        menu.addItem(DeckClosureMenuItem(title: "Rename “\(name)”…") { [weak self] in self?.rename(id) })
        menu.addItem(DeckClosureMenuItem(title: "Delete “\(name)”…") { [weak self] in self?.confirmDelete(id) })
        menu.addItem(.separator())
        menu.addItem(DeckClosureMenuItem(title: "New Window") { [weak self] in self?.openAnother(from: id) })
        return menu
    }

    private func name(_ id: Int) -> String? { profiles.names.first { $0.id == id }?.name }

    /// The window of profile `current` shows `id` instead. One that is open elsewhere comes forward.
    func choose(_ id: Int, in current: Int) {
        guard id != current else { return }
        if open.contains(id) { show(id) } else { controller(id).replace(controller(current)) }
    }

    /// Opens a window with the first profile that has none, or with a new one.
    func openAnother(from current: Int) {
        showWindow(of: firstWithoutWindow ?? profiles.add(), beside: current)
    }

    /// Opens the window of a profile that has none. The one of profile `current` stays as it is.
    private func showWindow(of id: Int, beside current: Int) {
        guard let frame = controller(current).layoutFrame else { return show(id) }
        controller(id).showWindow(near: frame, beside: open.compactMap { controllers[$0]?.layoutFrame })
    }

    private func rename(_ id: Int) {
        guard let window = controller(id).openWindow, let name = name(id) else { return }
        MIDIMappingStore.stopWaitingForInput()
        let sheet = FXPresetNameSheet(title: "Rename \(kind)", confirm: "Rename", name: name, placeholder: "\(kind) Name", kind: noun,
                                      problem: { [weak profiles] in profiles?.problem(with: $0, renaming: id) })
        sheet.begin(in: window) { [weak profiles] in profiles?.rename(id, to: $0) }
    }

    private func confirmDelete(_ id: Int) {
        guard let window = controller(id).openWindow, let name = name(id) else { return }
        MIDIMappingStore.stopWaitingForInput()
        let alert = NSAlert()
        alert.messageText = "Delete “\(name)”?"
        alert.informativeText = losses(of: id)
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
        guard isThere(id) else { return }
        if open.contains(id), let next = firstWithoutWindow { controller(next).replace(controller(id)) }
        closeForGood(id)
        profiles.delete(id)
    }

    /// Before a layout replaces the profiles: those not in `ids` go.
    func closeAll(but ids: [Int]) {
        for profile in profiles.names where !ids.contains(profile.id) { closeForGood(profile.id) }
    }

    private func closeForGood(_ id: Int) {
        let controller = controllers.removeValue(forKey: id)
        controller?.openWindow?.close()
        controller?.forgetFrames()
    }

    // MARK: - Launch and layouts

    /// Reopens the windows that were open at the last quit, the one used last in front.
    func restore() {
        for id in profiles.recent.ids { controller(id).restoreWindow(savedForKey: stateKey(id)) }
    }

    func saveState() {
        for controller in controllers.values { controller.saveState() }
    }

    /// The open windows by profile, as a layout keeps them. Nil without any.
    var layout: [WindowLayout.Deck]? {
        let windows = open.compactMap { id in controllers[id]?.layoutFrame.map { WindowLayout.Deck(number: id, frame: $0) } }
        return windows.isEmpty ? nil : windows
    }

    /// Opens a layout's windows and closes the rest, the one used last at the end. A profile that is
    /// gone is left out.
    func applyLayout(_ windows: [WindowLayout.Deck]) {
        let windows = windows.compactMap { window in window.number.map { (id: $0, frame: window.frame) } }.filter { isThere($0.id) }
        for (id, frame) in windows {
            let controller = controller(id)
            controller.applyLayout(frame: controller.atLeastMinimum(frame))
        }
        for id in open where !windows.contains(where: { $0.id == id }) { controllers[id]?.applyLayout(frame: nil) }
        // Also of those that were open already.
        for (id, _) in windows { profiles.recent.windowDidOpen(id) }
    }
}
