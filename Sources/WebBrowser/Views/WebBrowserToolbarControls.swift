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
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        ToolbarButtonBody(configuration: configuration, isActive: isActive, activeColor: activeColor, height: height)
    }
}

private struct ToolbarButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isActive: Bool
    let activeColor: Color
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    private let look = ToolbarButtonLook.self

    private var fill: Color {
        guard isEnabled else { return .clear }
        if configuration.isPressed { return Color.white.opacity(look.pressedFillAlpha) }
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
            .frame(width: look.width, height: height)
            .background(WebBrowserChromePalette.shape.fill(fill))
            .contentShape(WebBrowserChromePalette.shape)
            .onHover { isHovering = $0 }
    }
}

// MARK: - Overflow Menu

/// "⋮" button that pops up an AppKit menu below itself, right-aligned like Chrome's app menu.
/// The menu is built on each click and is not attached to any view while closed, so its key
/// equivalents are only labels and never compete with the window's shortcut handling.
struct WebBrowserOverflowMenuButton: View {
    let help: String
    let makeMenu: () -> NSMenu

    @State private var anchor = MenuAnchor()

    var body: some View {
        Button(action: showMenu) {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .bold))
                .rotationEffect(.degrees(90))
        }
        .buttonStyle(WebBrowserToolbarButtonStyle())
        .background(MenuAnchorView(anchor: anchor))
        .help(help)
    }

    private func showMenu() {
        guard let view = anchor.view else { return }
        let menu = makeMenu()
        let x = view.bounds.maxX - menu.size.width
        let y = view.isFlipped ? view.bounds.maxY + 4 : view.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)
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
/// system titlebar action (zoom or minimize), as the native titlebar would.
struct WebBrowserTitlebarDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TitlebarDragView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class TitlebarDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize":
                window.performMiniaturize(nil)
            case "None":
                break
            default:
                window.performZoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}
