import SwiftUI

/// The blend mode pill in Master Output's title row, and its fade length; the mini deck has the
/// AppKit `ChoicePillControlButton`. The current choice in monospaced text, as wide as the longest
/// so the pill and its chevron hold still, and a click opens a menu of the choices with the current
/// one checked.
struct ChoicePillButton<Choice: Hashable>: View {
    /// What is chosen, dimmed before the choice; nil where the choices say it themselves.
    var label: String?
    let choices: [Choice]
    let title: (Choice) -> String
    /// A choice's title in the menu, where it differs.
    var menuTitle: ((Choice) -> String)?
    let selection: Choice
    let help: String
    var height: CGFloat = 24
    let onSelect: (Choice) -> Void

    var body: some View {
        ToolbarMenuButton(style: ToolbarPillButtonStyle(height: height), makeMenu: makeMenu) {
            HStack(spacing: 5) {
                Group {
                    if let label { Text(label).opacity(0.6) }
                    ZStack(alignment: .leading) {
                        ForEach(choices, id: \.self) { Text(title($0)).hidden() }
                        Text(title(selection))
                    }
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
        }
        .help(help)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for choice in choices {
            let item = NSMenuItem.webBrowserAction((menuTitle ?? title)(choice)) { onSelect(choice) }
            item.state = choice == selection ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}
