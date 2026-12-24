import SwiftUI

/// An effect's page in its tab.
struct WebBrowserLivePageView: NSViewRepresentable {
    let page: FXLivePage

    func makeNSView(context: Context) -> FXLivePageView { FXLivePageView(page: page) }
    func updateNSView(_ view: FXLivePageView, context: Context) {}
}

/// Says whose page the tab shows, in place of the Decks that another tab can feed.
struct WebBrowserLivePageBar: View {
    let page: FXLivePage
    @State private var state: FXLivePage.State

    init(page: FXLivePage) {
        self.page = page
        _state = State(initialValue: page.state)
    }

    private var owner: String {
        (["Browser Source"] + (state.scopes.isEmpty ? [] : [state.scopes.map(\.title).joined(separator: ", ")])).joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(state.isOn ? Color.cyan : Color.white.opacity(0.3))
                    .frame(width: 6, height: 6)
                Text(state.isOn ? "On" : "Off")
                    .foregroundColor(state.isOn ? .cyan : .white.opacity(0.5))
            }
            .padding(.leading, 4)
            .help(state.isOn ? "The effect is on" : "The effect is off, and nobody but you sees the page")
            Text(owner)
                .foregroundColor(.white.opacity(0.78))
            Spacer(minLength: 4)
            Text(verbatim: "\(state.width) × \(state.height)")
                .foregroundColor(.white.opacity(0.5))
                .padding(.trailing, 4)
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .lineLimit(1)
        .onReceive(page.$state) { state = $0 }
    }
}
