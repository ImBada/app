import AppKit

/// The window's menus and what they ask for.
extension ClipsWindowView {
    private func item(_ title: String, isEnabled: Bool = true, key: String = "", modifiers: NSEvent.ModifierFlags = .command, isRed: Bool = false,
                      action: @escaping () -> Void) -> NSMenuItem {
        let item = PlaylistMenuItem(title, action: action)
        item.isEnabled = isEnabled
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        if isRed, isEnabled {
            item.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
        }
        return item
    }

    private func menu(_ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        return menu
    }

    // MARK: A clip

    /// `frameTime`: the second of the video that the pointer shows.
    func clipMenu(_ id: UUID, frameTime: Double?) -> NSMenu? {
        guard let clip = model.library.clip(id) else { return nil }
        let state = model.state(of: clip)
        let isReady = state == .ready
        let isStill = model.isStill(clip)
        let library = model.library

        let play = NSMenuItem(title: "Play on", action: nil, keyEquivalent: "")
        play.submenu = menu(model.decks.keys.sorted().map { number in
            item(MiniDeckNumbers.title(for: number), isEnabled: !isStill || !MiniDeckNumbers.isMini(number)) { [model] in model.press(id, on: number) }
        })
        play.isEnabled = isReady && !model.decks.isEmpty
        let loop = item("Loop", isEnabled: !isStill) { [model] in model.setLooping(id, !clip.isLooping) }
        loop.state = clip.isLooping && !isStill ? .on : .off
        var items = [
            play, loop,
            item("Set Thumbnail to This Frame", isEnabled: isReady && frameTime != nil) { library.editClip(id) { $0.pictureTime = frameTime } },
            .separator(),
            item("Rename") { [grid] in grid.beginRenaming(id) },
            item("Cut", key: "x") { [grid] in grid.cut(nil) },
            item("Copy", key: "c") { [grid] in grid.copy(nil) },
            .separator(),
        ]
        if case .failed = state { items.append(item("Try Again") { [model] in model.retryDownload(of: clip) }) }
        if !clip.isWeb {
            let isMissing = state == .missing
            items.append(item(isMissing ? "Locate File…" : "Replace File…") { [weak self] in self?.chooseFile(for: id, keepsName: isMissing) })
            items.append(item("Show in Finder", isEnabled: model.url(of: clip) != nil) { [model] in
                if let url = model.url(of: clip) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            })
        } else if let openLink, let link = clip.webURL {
            items.append(item("Open Link in Web Browser") { openLink(link) })
        }
        items += [.separator(), item("Remove", key: "\u{8}", modifiers: [], isRed: true) { library.remove(id) }]
        return menu(items)
    }

    /// Beside the clips, and at the place for the next one.
    func emptyMenu() -> NSMenu {
        menu([
            item("Add Files…") { [weak self] in self?.chooseFiles() },
            item("Add Web Link…") { [weak self] in self?.askForLink() },
            item("Paste", isEnabled: model.canPaste(), key: "v") { [model] in model.paste(to: model.library.selectedID) },
        ])
    }

    func placeMenu(_ target: ClipMappingTarget) -> NSMenu {
        menu([item("Clear Mapping", isEnabled: model.midi.store.hasMapping(for: .clip(target))) { [model] in model.clearInputs(of: target) }])
    }

    private func chooseFiles() {
        guard let window else { return }
        let tab = model.library.selectedID
        MIDIMappingStore.stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = MediaFileSupport.pickerContentTypes
        panel.beginSheetModal(for: window) { [model] response in
            if response == .OK { model.add(panel.urls, to: tab) }
        }
    }

    private func chooseFile(for id: UUID, keepsName: Bool) {
        guard let window else { return }
        MIDIMappingStore.stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaFileSupport.pickerContentTypes
        if keepsName, let name = model.library.clip(id)?.file?.name { panel.message = "Find “\(name)”" }
        panel.beginSheetModal(for: window) { [model] response in
            if response == .OK, let url = panel.url { model.setFile(url, of: id, keepsName: keepsName) }
        }
    }

    private func askForLink() {
        guard let window else { return }
        let tab = model.library.selectedID
        MIDIMappingStore.stopWaitingForInput()
        ClipLinkSheet().begin(in: window) { [model] in model.add([$0], to: tab) }
    }

    // MARK: A tab

    func tabMenu(_ id: UUID) -> NSMenu {
        let library = model.library
        return menu([
            item("Rename") { [weak self] in self?.renameTab(id) },
            item("Duplicate") { library.duplicateTab(id) },
            .separator(),
            item("Delete \(library.tab(id)?.kind.title ?? "")", isEnabled: library.tabs.count > 1, isRed: true) { [weak self] in self?.deleteTab(id) },
        ])
    }

    /// In its row, as in the Playlist.
    func renameTab(_ id: UUID) {
        model.setSidebarVisible(true)
        model.library.select(id)
        reconcile()
        sidebar.beginRenaming(id)
    }

    func showTakenName() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Duplicate Name"
        alert.informativeText = "An item with this name already exists."
        alert.beginSheetModal(for: window)
    }

    /// One without clips goes at once.
    private func deleteTab(_ id: UUID) {
        guard let window, let tab = model.library.tab(id) else { return }
        guard !tab.clips.isEmpty else { return model.deleteTab(id) }
        MIDIMappingStore.stopWaitingForInput()
        let alert = NSAlert()
        alert.messageText = "Delete “\(tab.name)”?"
        alert.informativeText = tab.clips.count == 1 ? "Its clip is removed too. The file stays where it is."
            : "Its \(tab.clips.count) clips are removed too. The files stay where they are."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [model] in if $0 == .alertFirstButtonReturn { model.deleteTab(id) } }
    }
}

/// Asks for the link of a web video. One on the pasteboard is there already.
@MainActor
final class ClipLinkSheet: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let field = NSTextField(string: "")

    init(pasteboard: NSPasteboard = .general) {
        super.init()
        alert.messageText = "Add Web Link"
        alert.informativeText = "The video is downloaded now, so that it plays at once later."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        field.placeholderString = "https://"
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 22)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        if let text = pasteboard.string(forType: .string), Self.link(in: text) != nil { field.stringValue = text }
        alert.accessoryView = field
        validate()
    }

    private static func link(in text: String) -> URL? { try? WebVideoURLValidator.validate(text).sourceURL }

    func controlTextDidChange(_ obj: Notification) { validate() }
    private func validate() { alert.buttons[0].isEnabled = Self.link(in: field.stringValue) != nil }

    func begin(in window: NSWindow, completion: @escaping (URL) -> Void) {
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            // The block keeps this alive until it closes.
            guard response == .alertFirstButtonReturn, let link = Self.link(in: self.field.stringValue) else { return }
            completion(link)
        }
    }
}
