import SwiftUI

/// Source picker for files, online video URLs and live Syphon inputs.
struct LocalInputMenu: View, Equatable {
    private struct ServerIdentity: Equatable {
        let id: String
        let appName: String
        let serverName: String
    }

    private let playerIdentity: ObjectIdentifier
    private let syphonInputActive: Bool
    private let browserInputActive: Bool
    private let syphonInputServerUUID: String?
    private let syphonFullName: String
    private let isURLImportPresented: Bool
    /// nil when idle; a fraction for determinate downloads, -1 for indeterminate work.
    private let webVideoLoadProgress: Double?
    let servers: [SyphonServerInfo]
    private let serverIdentities: [ServerIdentity]
    private let openFile: () -> Void
    private let connectSyphonInput: (SyphonServerInfo) -> Void
    private let disconnectSyphonInput: () -> Void
    private let disconnectBrowserInput: () -> Void
    private let toggleURLImport: () -> Void

    @State private var isHovering = false

    init(
        playerViewModel: PlayerViewModel,
        servers: [SyphonServerInfo],
        isURLImportPresented: Bool,
        toggleURLImport: @escaping () -> Void
    ) {
        playerIdentity = ObjectIdentifier(playerViewModel)
        syphonInputActive = playerViewModel.syphonInputActive
        browserInputActive = playerViewModel.browserInputActive
        syphonInputServerUUID = playerViewModel.syphonInputServerUUID
        syphonFullName = playerViewModel.syphonFullName
        self.isURLImportPresented = isURLImportPresented
        switch playerViewModel.webVideoDownloadState {
        case .downloading(let progress) where progress.fractionCompleted != nil:
            webVideoLoadProgress = min(max(progress.fractionCompleted ?? 0, 0), 1)
        case .validating, .downloading, .processing:
            webVideoLoadProgress = -1
        case .idle, .failed:
            webVideoLoadProgress = nil
        }
        self.toggleURLImport = toggleURLImport
        self.servers = servers
        serverIdentities = servers.map {
            ServerIdentity(id: $0.id, appName: $0.appName, serverName: $0.serverName)
        }
        openFile = { [weak playerViewModel] in
            playerViewModel?.openFile()
        }
        connectSyphonInput = { [weak playerViewModel] server in
            playerViewModel?.connectSyphonInput(server)
        }
        disconnectSyphonInput = { [weak playerViewModel] in
            playerViewModel?.disconnectSyphonInput()
        }
        disconnectBrowserInput = { [weak playerViewModel] in
            playerViewModel?.disconnectBrowserInput()
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playerIdentity == rhs.playerIdentity
            && lhs.syphonInputActive == rhs.syphonInputActive
            && lhs.browserInputActive == rhs.browserInputActive
            && lhs.syphonInputServerUUID == rhs.syphonInputServerUUID
            && lhs.syphonFullName == rhs.syphonFullName
            && lhs.isURLImportPresented == rhs.isURLImportPresented
            && lhs.webVideoLoadProgress == rhs.webVideoLoadProgress
            && lhs.serverIdentities == rhs.serverIdentities
    }

    private var isHighlighted: Bool {
        syphonInputActive || browserInputActive || isURLImportPresented
            || webVideoLoadProgress != nil
    }

    /// Servers filtered to exclude this deck's own output and Master.
    private var visibleServers: [SyphonServerInfo] {
        let ownApp = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "VJDeck"
        let ownName = syphonFullName
        return servers.filter { server in
            guard server.appName == ownApp else { return true }
            return server.serverName != ownName && server.serverName != "Master"
        }
    }

    var body: some View {
        Menu {
            Button {
                openFile()
            } label: {
                Label("Open File…", systemImage: "doc")
            }
            .keyboardShortcut("o", modifiers: .command)

            Button {
                toggleURLImport()
            } label: {
                Label("Open URL…", systemImage: "link")
            }

            if browserInputActive {
                Button {
                    disconnectBrowserInput()
                } label: {
                    Label("Disconnect Web Browser", systemImage: "globe")
                }
            }

            Divider()

            Menu {
                if visibleServers.isEmpty {
                    Text("No Syphon servers")
                }

                ForEach(visibleServers) { server in
                    Button {
                        if isConnected(to: server) {
                            disconnectSyphonInput()
                        } else {
                            connectSyphonInput(server)
                        }
                    } label: {
                        HStack {
                            Text(server.displayName)
                            if isConnected(to: server) {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }

                if syphonInputActive {
                    Divider()
                    Button("Disconnect") {
                        disconnectSyphonInput()
                    }
                }
            } label: {
                Label {
                    Text("Syphon")
                } icon: {
                    Image("SyphonIcon")
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "folder")
                    .font(.system(size: 13, weight: .medium))

                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundColor(isHighlighted ? .cyan : .white.opacity(0.8))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 32, height: 26)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isHovering ? Color.white.opacity(0.12) : Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(
                    isHighlighted
                        ? Color.cyan.opacity(0.4)
                        : Color.white.opacity(0.08),
                    lineWidth: 1
                )
        )
        .overlay {
            if webVideoLoadProgress != nil {
                loadProgressBar
            }
        }
        .onHover { h in isHovering = h }
        .help("Open File, URL or Syphon")
    }

    /// Menu labels only render text and images on macOS, so download
    /// progress sits in a non-interactive overlay along the button's bottom.
    private var loadProgressBar: some View {
        GeometryReader { geo in
            let inset: CGFloat = 4
            let width = geo.size.width - inset * 2
            let fraction = webVideoLoadProgress ?? 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.15))
                Capsule()
                    .fill(Color.cyan)
                    .frame(width: fraction >= 0 ? width * fraction : width)
                    // Validating/processing have no fraction: show a dimmed full bar.
                    .opacity(fraction >= 0 ? 1 : 0.45)
                    .animation(.linear(duration: 0.2), value: fraction)
            }
            .frame(width: width, height: 2)
            .position(x: geo.size.width / 2, y: geo.size.height - 3)
        }
        .allowsHitTesting(false)
    }

    private func isConnected(to server: SyphonServerInfo) -> Bool {
        syphonInputServerUUID == server.id
    }
}
