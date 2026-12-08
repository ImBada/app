import SwiftUI

struct SettingsBrowserSectionView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var browsingData = WebBrowserBrowsingData.shared
    @State private var browsingDataToConfirm: BrowsingDataKind = .cookies
    @State private var isBrowsingDataConfirmationPresented = false

    var body: some View {
        Form {
            WebBrowserHomePageSection(settings: settings)

            WebBrowserHistorySettingsSection(settings: settings)

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if browsingData.clearingKind == .cookies {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Delete Cookies…", role: .destructive) {
                            confirmBrowsingDataClear(.cookies)
                        }
                        .disabled(browsingData.isBusy)
                    }
                } label: {
                    Text("Cookies")
                    Text("Signs you out of most websites in the Web Browser")
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        if browsingData.clearingKind == .cache {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Clear Cache…", role: .destructive) {
                            confirmBrowsingDataClear(.cache)
                        }
                        .disabled(browsingData.isBusy || browsingData.diskCacheBytes == 0)
                    }
                } label: {
                    Text("Cached Images and Files")
                    Text(browsingData.diskCacheBytes.map { "Using \(Self.byteCount($0))" } ?? "Calculating size…")
                }
            } header: {
                Text("Browsing Data")
            } footer: {
                Text(browsingData.resultMessage ?? "Applies to all Web Browser tabs. Bookmarks are kept.")
            }
        }
        .formStyle(.grouped)
        .task {
            await browsingData.refreshDiskCacheSize()
        }
        .alert(
            browsingDataConfirmationTitle,
            isPresented: $isBrowsingDataConfirmationPresented,
            presenting: browsingDataToConfirm
        ) { kind in
            Button("Cancel", role: .cancel) {}
            Button(kind == .cookies ? "Delete Cookies" : "Clear Cache", role: .destructive) {
                browsingData.clear(kind)
            }
        } message: { kind in
            Text(browsingDataConfirmationMessage(for: kind))
        }
    }

    private func confirmBrowsingDataClear(_ kind: BrowsingDataKind) {
        browsingDataToConfirm = kind
        isBrowsingDataConfirmationPresented = true
    }

    private var browsingDataConfirmationTitle: String {
        switch browsingDataToConfirm {
        case .cookies: return "Delete Web Browser Cookies?"
        case .cache: return "Clear Web Browser Cache?"
        }
    }

    private func browsingDataConfirmationMessage(for kind: BrowsingDataKind) -> String {
        switch kind {
        case .cookies:
            return "You will be signed out of most websites in the Web Browser. Sites that keep sign-in data elsewhere may stay signed in. Reload open pages to see the change."
        case .cache:
            let size = browsingData.diskCacheBytes.map { " (\(Self.byteCount($0)))" } ?? ""
            return "Cached images and files\(size) will be removed, along with the saved waveforms, CUE points, hot cues, markers and playback ranges of web videos. Pages may load more slowly the next time you visit them."
        }
    }

    private static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Edits the page a new Web Browser tab opens. The address is applied on Return or when the
/// field loses focus; anything that is not a web address is rejected and the field reverts.
private struct WebBrowserHomePageSection: View {
    @ObservedObject var settings: AppSettings
    @State private var text: String
    @State private var isInvalid = false
    @State private var committerID = UUID()
    @FocusState private var isFocused: Bool

    init(settings: AppSettings) {
        self.settings = settings
        _text = State(initialValue: settings.webBrowserHomePage)
    }

    private var defaultAddress: String { WebBrowserURLResolver.defaultHomeURL.absoluteString }

    var body: some View {
        Section {
            LabeledContent("New Tab Opens") {
                HStack(spacing: 8) {
                    TextField("", text: $text, prompt: Text(defaultAddress))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(width: 260)
                        .focused($isFocused)
                        .onSubmit(apply)
                        .onAppear {
                            SettingsNavigation.shared.registerPendingEditCommitter(id: committerID) {
                                apply()
                            }
                        }
                        .onDisappear {
                            SettingsNavigation.shared.unregisterPendingEditCommitter(id: committerID)
                            apply()
                        }

                    Button("Reset") {
                        isInvalid = false
                        settings.webBrowserHomePage = defaultAddress
                        text = defaultAddress
                    }
                    .disabled(settings.webBrowserHomePage == defaultAddress && text == defaultAddress)
                }
            }
        } header: {
            Text("Home Page")
        } footer: {
            if isInvalid {
                Text("Enter a web address, such as youtube.com or https://vimeo.com")
                    .foregroundStyle(.red)
            } else {
                Text("The page each new tab opens.")
            }
        }
        .onChange(of: settings.webBrowserHomePage) { _, address in
            if !isFocused { text = address }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { apply() }
        }
    }

    private func apply() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            isInvalid = false
            settings.webBrowserHomePage = defaultAddress
            text = defaultAddress
            return
        }
        guard let url = WebBrowserURLResolver.resolveWebAddress(trimmed) else {
            isInvalid = true
            text = settings.webBrowserHomePage
            return
        }
        isInvalid = false
        settings.webBrowserHomePage = url.absoluteString
        text = url.absoluteString
    }
}

/// Turns history on or off, sets how long it is kept, and clears it. The history file is opened
/// only to clear it or to delete what a shorter retention no longer keeps.
private struct WebBrowserHistorySettingsSection: View {
    @ObservedObject var settings: AppSettings
    @State private var isClearConfirmationPresented = false
    @State private var isClearing = false
    @State private var resultMessage: String?

    var body: some View {
        Section {
            Toggle(isOn: $settings.webBrowserHistoryEnabled) {
                Text("Save Browsing History")
                Text("When off, new visits are not saved. History already saved is kept.")
            }

            Picker(selection: $settings.webBrowserHistoryRetention) {
                ForEach(WebBrowserHistoryRetention.allCases) { retention in
                    Text(retention.title).tag(retention)
                }
            } label: {
                Text("Keep History For")
                Text("Choosing a shorter time deletes older visits right away.")
            }

            LabeledContent {
                HStack(spacing: 8) {
                    if isClearing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button("Clear History…", role: .destructive) {
                        isClearConfirmationPresented = true
                    }
                    .disabled(isClearing)
                }
            } label: {
                Text("Browsing History")
                Text("Pages visited in the Web Browser")
            }
        } header: {
            Text("History")
        } footer: {
            Text(resultMessage ?? "Bookmarks are kept.")
        }
        .alert("Clear Web Browser History?", isPresented: $isClearConfirmationPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive, action: clear)
        } message: {
            Text("Every page visited in the Web Browser will be removed from History. Bookmarks are kept.")
        }
    }

    private func clear() {
        isClearing = true
        resultMessage = nil
        Task {
            await WebBrowserHistoryStore.shared.deleteAll()
            isClearing = false
            resultMessage = "History cleared."
        }
    }
}
