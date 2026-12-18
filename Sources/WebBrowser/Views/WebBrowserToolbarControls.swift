import AppKit
import SwiftUI

// MARK: - Palette

/// Shared palette for the Web Browser chrome (top bar, playback bar and sidebars), matching
/// the Deck window's dark background.
enum WebBrowserChromePalette {
    static let background = Color(red: 0.07, green: 0.07, blue: 0.09)
    static let backgroundNSColor = NSColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1)
    static let separator = Color.white.opacity(0.10)
    /// Address bar and selected tab.
    static let field = Color.white.opacity(0.10)
    static let fieldHover = Color.white.opacity(0.135)
    static let fieldFocused = Color.black.opacity(0.35)
    static let tabHover = Color.white.opacity(0.05)
    /// The routing row's Deck buttons, status and source switch: quieter than the address bar.
    static let control = Color.white.opacity(0.06)
    static let controlHover = Color.white.opacity(0.12)

    /// One corner radius for the address bar, tabs and button highlights.
    static let cornerRadius = ToolbarButtonLook.cornerRadius
    static let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    /// For the small buttons inside a tab (speaker, close).
    static let smallShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
}

// MARK: - Toolbar Button

/// Borderless icon button with a rounded hover and pressed highlight.
struct WebBrowserToolbarButton: View {
    let icon: String
    var iconSize: CGFloat = 14
    var isActive: Bool = false
    var activeColor: Color = .cyan
    var height: CGFloat = 28
    var disabled: Bool = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .regular))
        }
        .buttonStyle(WebBrowserToolbarButtonStyle(isActive: isActive, activeColor: activeColor, height: height))
        .disabled(disabled)
        .help(help)
    }
}

struct WebBrowserToolbarButtonStyle: ButtonStyle {
    var isActive: Bool = false
    var activeColor: Color = .cyan
    var width: CGFloat = ToolbarButtonLook.width
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        ToolbarButtonBody(configuration: configuration, isActive: isActive, activeColor: activeColor, width: width, height: height)
    }
}

private struct ToolbarButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isActive: Bool
    let activeColor: Color
    let width: CGFloat
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isToolbarMenuOpen) private var isMenuOpen
    @State private var isHovering = false

    private let look = ToolbarButtonLook.self

    private var fill: Color {
        guard isEnabled else { return .clear }
        if configuration.isPressed || isMenuOpen { return Color.white.opacity(look.pressedFillAlpha) }
        if isActive { return activeColor.opacity(isHovering ? look.activeHoverFillAlpha : look.activeFillAlpha) }
        return isHovering ? Color.white.opacity(look.hoverFillAlpha) : .clear
    }

    private var foreground: Color {
        guard isEnabled else { return .white.opacity(look.disabledIconAlpha) }
        return isActive ? activeColor : .white.opacity(look.iconAlpha)
    }

    var body: some View {
        configuration.label
            .foregroundColor(foreground)
            .frame(width: width, height: height)
            .background(WebBrowserChromePalette.shape.fill(fill))
            .contentShape(WebBrowserChromePalette.shape)
            .onHover { isHovering = $0 }
    }
}

// MARK: - Pill Button

/// A text control with a quiet rounded fill, like the routing row's source switch: for
/// controls whose label is text, which a borderless toolbar button would leave unmarked.
struct ToolbarPillButtonStyle: ButtonStyle {
    var height: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, height: height)
    }
}

private struct PillButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isToolbarMenuOpen) private var isMenuOpen
    @State private var isHovering = false

    private var fill: Color {
        if configuration.isPressed || isMenuOpen { return Color.white.opacity(ToolbarButtonLook.pressedFillAlpha) }
        return isHovering && isEnabled ? WebBrowserChromePalette.controlHover : WebBrowserChromePalette.control
    }

    var body: some View {
        configuration.label
            .foregroundColor(.white.opacity(isEnabled ? 0.8 : ToolbarButtonLook.disabledIconAlpha))
            .padding(.horizontal, 8)
            .frame(height: height)
            .background(WebBrowserChromePalette.shape.fill(fill))
            .contentShape(WebBrowserChromePalette.shape)
            .onHover { isHovering = $0 }
    }
}

// MARK: - Menu Button

/// A button that pops up an AppKit menu below itself and stays lit while it is open, as the
/// AppKit `ToolbarControlButton` does: `.trailing` right-aligns it, like Chrome's app menu. The menu is built on each click and is not attached to any view while
/// closed, so its key equivalents are only labels and never compete with the window's
/// shortcut handling. A SwiftUI `Menu` would draw its own indicator and drop the label's
/// background on macOS.
struct ToolbarMenuButton<Label: View, Style: ButtonStyle>: View {
    enum Alignment { case leading, trailing }

    let style: Style
    var alignment: Alignment = .leading
    let makeMenu: () -> NSMenu
    @ViewBuilder let label: () -> Label

    @State private var anchor = MenuAnchor()
    @State private var isMenuOpen = false

    var body: some View {
        Button(action: showMenu, label: label)
            .buttonStyle(style)
            .environment(\.isToolbarMenuOpen, isMenuOpen)
            .background(MenuAnchorView(anchor: anchor))
    }

    private func showMenu() {
        guard let view = anchor.view else { return }
        let menu = makeMenu()
        let x = alignment == .trailing ? view.bounds.maxX - menu.size.width : view.bounds.minX
        let y = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
        // Lit first: the menu tracks the mouse until it closes, so the light has to be drawn
        // on the turn before it opens.
        isMenuOpen = true
        DispatchQueue.main.async {
            menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)
            isMenuOpen = false
        }
    }
}

private struct ToolbarMenuOpenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the toolbar button's menu is open: its style draws the pressed fill meanwhile.
    var isToolbarMenuOpen: Bool {
        get { self[ToolbarMenuOpenKey.self] }
        set { self[ToolbarMenuOpenKey.self] = newValue }
    }
}

/// "⋮" button that pops up the Web Browser's menu, right-aligned like Chrome's app menu.
struct WebBrowserOverflowMenuButton: View {
    let help: String
    let makeMenu: () -> NSMenu

    var body: some View {
        ToolbarMenuButton(style: WebBrowserToolbarButtonStyle(), alignment: .trailing, makeMenu: makeMenu) {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .bold))
                .rotationEffect(.degrees(90))
        }
        .help(help)
    }
}

private final class MenuAnchor {
    weak var view: NSView?
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}

extension NSMenuItem {
    /// A menu item that runs `action` when chosen. The item keeps its target alive.
    static func webBrowserAction(
        _ title: String,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let target = MenuActionTarget(action)
        let item = NSMenuItem(title: title, action: #selector(MenuActionTarget.invoke(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        item.target = target
        item.representedObject = target
        item.isEnabled = isEnabled
        return item
    }
}

private final class MenuActionTarget: NSObject {
    private let action: () -> Void

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    @objc func invoke(_ sender: Any?) {
        action()
    }
}

// MARK: - Titlebar Drag Area

/// Background for empty toolbar, tab strip and routing row space: drags the window, and a double-click runs the
/// system titlebar action (zoom or minimize), as the native titlebar would. `WindowHeaderDrag` moves the window and
/// snaps it, as in every window.
struct WebBrowserTitlebarDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TitlebarDragView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class TitlebarDragView: NSView {
    private var drag = WindowHeaderDrag()

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        drag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        _ = drag.mouseDragged(with: event, in: window)
    }

    override func mouseUp(with event: NSEvent) {
        _ = drag.mouseUp()
    }
}
