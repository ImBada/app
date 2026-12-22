import AppKit

/// Saves the open windows and every input mapping as a named layout preset, and brings one back.
@MainActor
enum WindowLayouts {
    /// The windows as they are now, each as saved for launch.
    static func current() -> WindowLayout {
        let master = MasterOutputWindowController.shared
        let effects = EffectsWindowController.loaded
        let effectsFrame = effects?.layoutFrame
        return WindowLayout(
            decks: AppDelegate.openDecks(),
            miniDecks: MiniDeckWindows.openMiniDecks(),
            playlist: PlaylistWindowController.shared.layoutFrame,
            masterOutput: master.layoutFrame,
            // Layers controls Master Output only, and opens only with it.
            layers: master.openWindow == nil ? nil : LayersWindowController.shared.layoutFrame,
            effects: effectsFrame,
            effectsTab: effectsFrame == nil ? nil : effects?.model.selection.path,
            webBrowser: WebBrowserWindowController.shared.layoutFrame,
            bpmClock: BeatClockWindowController.loaded?.layoutFrame,
            timecode: TimecodeWindowController.loaded?.layoutFrame,
            cueList: CueListWindowController.loaded?.layoutFrame
        )
    }

    /// Whether a layout is being applied: the windows closing on the way are not the user's last.
    private(set) static var isApplying = false

    /// Opens the preset's windows at their frames and closes the rest. Every deck and mini deck
    /// closes, videos and all, and the preset's open again, empty, under the numbers they had.
    /// The preset's mappings replace every mapping.
    static func apply(_ preset: LayoutPreset) {
        let layout = preset.windows
        isApplying = true
        // A deferred last-window check must still see the flag.
        defer { DispatchQueue.main.async { MainActor.assumeIsolated { isApplying = false } } }
        // Held inputs are let go too: a button held from before must not end, on release, what
        // the layout's mappings start (a Hold effect is told apart by target and input kind only).
        endMapping(releasingHeldInputs: true)

        // The preset's single windows open or move first; the others close last.
        let playlist = PlaylistWindowController.shared
        let master = MasterOutputWindowController.shared
        let browser = WebBrowserWindowController.shared
        if let frame = layout.playlist { playlist.applyLayout(frame: frame) }
        if let frame = layout.masterOutput {
            // Layers opens as the preset has it, not with Master Output at its last place.
            master.forgetLayersReopen()
            master.applyLayout(frame: frame)
            LayersWindowController.shared.applyLayout(frame: layout.layers)
        }
        if let frame = layout.webBrowser { browser.applyLayout(frame: frame) }

        // A and B come back when their decks do: closing a deck takes it out of A/B.
        let deckA = master.viewModel.deckA
        let deckB = master.viewModel.deckB
        // Closing decks leave their LEDs lit: their decks reopen stopped and empty, if at all.
        for window in AppDelegate.deckWindows() {
            (window.contentView as? DeckWindowRootView)?.deck.midi.turnOffStateFeedback()
        }
        for window in MiniDeckWindows.all() {
            (window.contentView as? MiniDeckWindowRootView)?.deck.midi.turnOffStateFeedback()
        }
        AppDelegate.closeAllDecks()
        MiniDeckWindows.closeAll()
        // A link waiting for a deck must not load into the layout's empty decks.
        PlaylistViewModel.shared.discardPendingDeepLinks()
        // The decks are closed; the handlers that stay keep their controllers' LEDs in step.
        let stayingHandlers = [
            PlaylistViewModel.shared.midiViewModel,
            master.midiViewModel,
            browser.midiController.midi,
        ] + Self.clockHandlers
        let feedbackInputs = stayingHandlers.map { $0.stateFeedbackInputs() }
        MIDIMappingStore.replaceAllMappings(with: preset.mappings) {
            FXPresetLibrary.shared.preset(id: $0) != nil
        }
        for (handler, inputs) in zip(stayingHandlers, feedbackInputs) {
            handler.releaseReplacedInputs(from: inputs)
        }
        // Every old input is off before any new one lights: an input may have moved between them.
        for handler in stayingHandlers { handler.requestFeedbackSync() }
        AppDelegate.openDecks(layout.decks)
        // The last deck opened stays key, as at launch.
        MiniDeckWindows.open(layout.miniDecks, makeKey: layout.decks.isEmpty)
        let reopened = master.viewModel.availableDeckNumbers
        if let deckA, reopened.contains(deckA) { master.viewModel.setDeckA(deckA) }
        if let deckB, reopened.contains(deckB) { master.viewModel.setDeckB(deckB) }

        // After the decks, so the saved tab finds its deck.
        if layout.effects != nil {
            EffectsWindowController.shared.applyLayout(frame: layout.effects, tab: layout.effectsTab)
        } else {
            EffectsWindowController.loaded?.applyLayout(frame: nil, tab: nil)
        }
        if layout.playlist == nil { playlist.applyLayout(frame: nil) }
        // Closing Master Output closes Layers too.
        if layout.masterOutput == nil { master.applyLayout(frame: nil) }
        if layout.webBrowser == nil { browser.applyLayout(frame: nil) }
        if Ver2Features.isEnabled, let frame = layout.bpmClock {
            BeatClockWindowController.shared.applyLayout(frame: frame)
        } else {
            BeatClockWindowController.loaded?.applyLayout(frame: nil)
        }
        if Ver2Features.isEnabled, let frame = layout.timecode {
            TimecodeWindowController.shared.applyLayout(frame: frame)
        } else {
            TimecodeWindowController.loaded?.applyLayout(frame: nil)
        }
        if Ver2Features.isEnabled, let frame = layout.cueList {
            CueListWindowController.shared.applyLayout(frame: frame)
        } else {
            CueListWindowController.loaded?.applyLayout(frame: nil)
        }
    }

    /// The BPM Clock's, Timecode's and Cue List's mappings handlers, in builds that have them.
    private static var clockHandlers: [MIDIViewModel] {
        guard Ver2Features.isEnabled else { return [] }
        return [BeatClockModel.shared.midi, TimecodeModel.shared.midi, CueListModel.shared.midi].compactMap { $0 }
    }

    /// Ends input learning wherever it waits, so the alerts' keys and the mappings about to change
    /// are not learned. Before an alert, only handlers that are learning (`releasingHeldInputs`
    /// false): cancelling lets go of every held input, and a CUE or a Hold effect held through a
    /// cancelled alert must stay held.
    static func endMapping(releasingHeldInputs: Bool = false) {
        var handlers = [
            PlaylistViewModel.shared.midiViewModel,
            MasterOutputWindowController.shared.midiViewModel,
            WebBrowserWindowController.shared.midiController.midi,
            FXMappingEngine.shared.midi,
        ]
        handlers += clockHandlers
        handlers += AppDelegate.deckWindows().compactMap { ($0.contentView as? DeckWindowRootView)?.deck.midi }
        handlers += MiniDeckWindows.all().compactMap { ($0.contentView as? MiniDeckWindowRootView)?.deck.midi }
        for handler in handlers where releasingHeldInputs || handler.isMappingMode {
            handler.cancelMapping()
        }
    }
}

/// The Layout menu: Save Layout…, the saved presets (choosing one loads it), and submenus to
/// overwrite, rename and delete them. Rebuilt each time it opens.
@MainActor
final class LayoutMenuController: NSObject, NSMenuDelegate {
    let menu = NSMenu(title: "Layout")
    private let library: LayoutPresetLibrary

    init(library: LayoutPresetLibrary = .shared) {
        self.library = library
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        rebuild()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild()
    }

    private func rebuild() {
        menu.removeAllItems()
        menu.addItem(item("Save Layout…", action: #selector(saveLayout(_:))))
        menu.addItem(.separator())
        let presets = library.presets
        if presets.isEmpty {
            let none = NSMenuItem(title: "No Saved Layouts", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for preset in presets {
            menu.addItem(item(preset.name, action: #selector(loadLayout(_:)), preset: preset.id))
        }
        menu.addItem(.separator())
        menu.addItem(submenu("Overwrite", presets: presets, action: #selector(overwriteLayout(_:))))
        menu.addItem(submenu("Rename", presets: presets, action: #selector(renameLayout(_:))))
        menu.addItem(submenu("Delete", presets: presets, action: #selector(deleteLayout(_:))))
    }

    private func item(_ title: String, action: Selector, preset: UUID? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = preset
        return item
    }

    private func submenu(_ title: String, presets: [LayoutPreset], action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        for preset in presets {
            submenu.addItem(item(preset.name, action: action, preset: preset.id))
        }
        parent.submenu = submenu
        parent.isEnabled = !presets.isEmpty
        return parent
    }

    private func preset(for sender: NSMenuItem) -> LayoutPreset? {
        (sender.representedObject as? UUID).flatMap(library.preset(id:))
    }

    // MARK: - Commands

    @objc private func saveLayout(_ sender: NSMenuItem) {
        WindowLayouts.endMapping()
        let sheet = FXPresetNameSheet(title: "Save Layout", confirm: "Save", name: "", placeholder: "Layout Name",
                                      problem: { [library] in library.problem(with: $0) })
        sheet.alert.informativeText = "The layout keeps the open windows and every MIDI, OSC and keyboard mapping."
        guard hasWindowsToSave() else { return }
        guard let name = sheet.runModal() else { return }
        do {
            try library.save(named: name, windows: WindowLayouts.current(), mappings: MIDIMappingStore.allMappings())
        } catch {
            NSSound.beep()
        }
    }

    @objc private func loadLayout(_ sender: NSMenuItem) {
        guard let preset = preset(for: sender) else { return }
        WindowLayouts.endMapping()
        let alert = NSAlert()
        alert.messageText = "Load “\(preset.name)”?"
        alert.informativeText = "Open decks and mini decks close and their videos unload; the layout's "
            + "decks open empty. Windows not in the layout close, and every mapping is replaced by the layout's."
        alert.addButton(withTitle: "Load")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        WindowLayouts.apply(preset)
    }

    @objc private func overwriteLayout(_ sender: NSMenuItem) {
        guard let preset = preset(for: sender) else { return }
        WindowLayouts.endMapping()
        guard hasWindowsToSave() else { return }
        let alert = NSAlert()
        alert.messageText = "Overwrite “\(preset.name)”?"
        alert.informativeText = "The layout will hold the open windows and the current mappings."
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        library.overwrite(preset.id, windows: WindowLayouts.current(), mappings: MIDIMappingStore.allMappings())
    }

    /// A layout holds at least one window: with only Settings open there is nothing to save, and
    /// loading such a layout would leave nothing on screen. Says so when there is none.
    private func hasWindowsToSave() -> Bool {
        guard WindowLayouts.current().isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "No Windows to Save"
        alert.informativeText = "Open a deck or another window first. Settings is not part of a layout."
        alert.runModal()
        return false
    }

    @objc private func renameLayout(_ sender: NSMenuItem) {
        guard let preset = preset(for: sender) else { return }
        WindowLayouts.endMapping()
        let sheet = FXPresetNameSheet(title: "Rename “\(preset.name)”", confirm: "Rename", name: preset.name,
                                      placeholder: "Layout Name",
                                      problem: { [library] in library.problem(with: $0, renaming: preset.id) })
        guard let name = sheet.runModal() else { return }
        do { try library.rename(preset.id, to: name) } catch { NSSound.beep() }
    }

    @objc private func deleteLayout(_ sender: NSMenuItem) {
        guard let preset = preset(for: sender) else { return }
        WindowLayouts.endMapping()
        let alert = NSAlert()
        alert.messageText = "Delete “\(preset.name)”?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        library.delete(preset.id)
    }
}
