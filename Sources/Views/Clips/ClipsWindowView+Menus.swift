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

    /// Beside a Bank's clips and at the place for its next one, or at an empty place of a Matrix.
    func emptyMenu(at place: ClipPlace? = nil) -> NSMenu {
        var place = place
        if case .bank? = place { place = nil }
        // A mapped pad can show another tab while the menu is open.
        let tab = model.library.selectedID
        return menu([
            item("Add Files…") { [weak self, place] in self?.chooseFiles(for: tab, at: place) },
            item("Add Web Link…") { [weak self, place] in self?.askForLink(for: tab, at: place) },
            item("Paste", isEnabled: model.canPaste(), key: "v") { [model, place] in model.paste(to: tab, at: place) },
        ])
    }

    func placeMenu(_ target: ClipMappingTarget) -> NSMenu {
        menu([item("Clear Mapping", isEnabled: model.midi.store.hasMapping(for: .clip(target))) { [model] in model.clearInputs(of: target) }])
    }

    private func chooseFiles(for tab: UUID, at place: ClipPlace?) {
        guard let window else { return }
        MIDIMappingStore.stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Select videos, images, PDFs, or folders of them"
        panel.allowedContentTypes = MediaFileSupport.pickerContentTypes
        panel.beginSheetModal(for: window) { [weak model] response in
            if response == .OK { model?.add(panel.urls, to: tab, at: place) }
        }
    }

    private func chooseFile(for id: UUID, keepsName: Bool) {
        guard let window else { return }
        MIDIMappingStore.stopWaitingForInput()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaFileSupport.pickerContentTypes
        if keepsName, let name = model.library.clip(id)?.file?.name { panel.message = "Find “\(name)”" }
        panel.beginSheetModal(for: window) { [weak model] response in
            if response == .OK, let url = panel.url { model?.setFile(url, of: id, keepsName: keepsName) }
        }
    }

    private func askForLink(for tab: UUID, at place: ClipPlace?) {
        guard let window else { return }
        MIDIMappingStore.stopWaitingForInput()
        ClipLinkSheet().begin(in: window) { [weak model] in model?.add([$0], to: tab, at: place) }
    }

    // MARK: A Matrix's rows and columns

    /// The decks that have no row yet. One that is closed opens with it.
    func newRowMenu() -> NSMenu {
        let tab = model.library.selected
        let numbers = (Array(BeatClockModel.deckNumbers) + Array(MiniDeckNumbers.all)).filter { tab.row(of: $0) == nil }
        var items = numbers.map { number in
            let title = MiniDeckNumbers.title(for: number)
            let isOpen = model.decks[number] != nil
            return item(isOpen ? title : "Open \(title)") { [weak self] in
                guard let self else { return }
                self.model.library.addRow(number, to: tab.id)
                guard !isOpen else { return }
                self.showDeck(number)
                self.window?.makeKeyAndOrderFront(nil)
            }
        }
        if let first = numbers.firstIndex(where: MiniDeckNumbers.isMini), first > 0 { items.insert(.separator(), at: first) }
        return menu(items)
    }

    func rowMenu(_ number: Int) -> NSMenu {
        let (library, tab) = (model.library, model.library.selected)
        let title = MiniDeckNumbers.title(for: number)
        let places = tab.placedClips.map(\.place).filter { if case .matrix(number, _) = $0 { true } else { false } }
        return menu([
            item(model.decks[number] == nil ? "Open \(title)" : "Show \(title) Window") { [showDeck] in showDeck(number) },
            .separator(),
            item("Clear Clips in Row", isEnabled: !places.isEmpty) { [weak self] in
                self?.confirm("Clear the row of \(title)?", "Clear", losing: places.count) { library.clear(places, of: tab.id) }
            },
            item("Remove Row", isRed: true) { [weak self] in
                self?.confirm("Remove the row of \(title)?", "Remove", losing: places.count) { library.removeRow(number, from: tab.id) }
            },
        ])
    }

    func columnMenu(_ column: Int) -> NSMenu {
        let (library, tab) = (model.library, model.library.selected)
        let places = tab.placedClips.map(\.place).filter { if case .matrix(_, column) = $0 { true } else { false } }
        return menu([
            item("Insert Column Before") { library.addColumn(to: tab.id, at: column) },
            .separator(),
            item("Clear Clips in Column", isEnabled: !places.isEmpty) { [weak self] in
                self?.confirm("Clear column \(column + 1)?", "Clear", losing: places.count) { library.clear(places, of: tab.id) }
            },
            item("Remove Column", isEnabled: tab.columns > 1, isRed: true) { [weak self] in
                self?.confirm("Remove column \(column + 1)?", "Remove", losing: places.count) { library.removeColumn(column, from: tab.id) }
            },
        ])
    }

    /// There is no way back, so it asks when clips go too.
    private func confirm(_ question: String, _ button: String, losing count: Int, action: @escaping () -> Void) {
        guard count > 0 else { return action() }
        guard let window else { return }
        MIDIMappingStore.stopWaitingForInput()
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = count == 1 ? "Its clip is removed. The file stays where it is."
            : "Its \(count) clips are removed. The files stay where they are."
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { action() } }
    }

    // MARK: A Bank's rows

    func perRowMenu() -> NSMenu {
        menu([.sectionHeader(title: "Clips per Row")] + ClipsModel.perRowCounts.map { count in
            let item = item("\(count)") { [model] in model.setPerRow(count) }
            item.state = count == model.perRow ? .on : .off
            return item
        })
    }

    // MARK: A tab

    func newTabMenu() -> NSMenu {
        menu([ClipTab.Kind.bank, .matrix].map { kind in
            let item = item("New \(kind.title)") { [weak self] in
                guard let self else { return }
                self.renameTab(self.model.addTab(kind))
            }
            item.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)
            return item
        })
    }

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

    private func deleteTab(_ id: UUID) {
        guard let tab = model.library.tab(id) else { return }
        confirm("Delete “\(tab.name)”?", "Delete", losing: tab.allClips.count) { [weak model] in model?.deleteTab(id) }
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
