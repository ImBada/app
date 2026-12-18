import SwiftUI

/// The blend mode pill, shared by Master Output's title row and the mini deck's: the current
/// mode in monospaced text, as wide as the longest mode so the pill and its chevron hold still,
/// and a click opens a menu of the modes with the current one checked.
struct BlendModePillButton<Mode: Hashable>: View {
    let modes: [Mode]
    let title: (Mode) -> String
    let selection: Mode
    var height: CGFloat = 24
    let onSelect: (Mode) -> Void

    var body: some View {
        ToolbarMenuButton(style: ToolbarPillButtonStyle(height: height), makeMenu: makeMenu) {
            HStack(spacing: 5) {
                ZStack(alignment: .leading) {
                    ForEach(modes, id: \.self) { Text(title($0)).hidden() }
                    Text(title(selection))
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
        }
        .help("Blend Mode")
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for mode in modes {
            let item = NSMenuItem.webBrowserAction(title(mode)) { onSelect(mode) }
            item.state = mode == selection ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}
