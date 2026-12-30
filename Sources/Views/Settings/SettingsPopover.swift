import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    nonisolated static let windowTitle = "Settings"

    private var window: NSWindow?

    /// Opens the Settings window, or brings it to the front. With a `section`, shows that section;
    /// otherwise a newly opened window starts at General and an open one keeps its section.
    func showWindow(section: SettingsSection? = nil) {
        if let section {
            SettingsNavigation.shared.section = section
        } else if window == nil {
            SettingsNavigation.shared.section = .general
        }
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        window.toolbar = NSToolbar(identifier: "SettingsToolbar")
        window.toolbarStyle = .unifiedCompact
        WindowChrome.hideZoomButton(window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .windowBackgroundColor

        let hostingView = NSHostingView(
            rootView: SettingsView()
                .preferredColorScheme(.dark)
        )
        hostingView.sizingOptions = [.minSize]
        window.contentView = hostingView
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 440)
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        if let closingWindow = notification.object as? NSWindow {
            // End any active AppKit field editor so SwiftUI receives the latest text before committing.
            closingWindow.makeFirstResponder(nil)
        }
        SettingsNavigation.shared.commitPendingEdits()
        window = nil
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case playback = "Playback"
    case output = "Output"
    case cache = "Cache"
    case browser = "Browser"
    case audio = "Audio"
    case mapping = "Mapping"

    var id: Self { self }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .playback: return "play.circle"
        case .output: return "display"
        case .cache: return "internaldrive"
        case .browser: return "globe"
        case .audio: return "speaker.wave.2"
        case .mapping: return "slider.horizontal.3"
        }
    }
}

/// The Settings window's selected section, shared so other windows can open a given section.
@MainActor
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var section: SettingsSection = .general

    private var pendingEditCommitters: [UUID: () -> Void] = [:]

    func registerPendingEditCommitter(id: UUID, commit: @escaping () -> Void) {
        pendingEditCommitters[id] = commit
    }

    func unregisterPendingEditCommitter(id: UUID) {
        pendingEditCommitters.removeValue(forKey: id)
    }

    func commitPendingEdits() {
        for commit in pendingEditCommitters.values {
            commit()
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updater = AppUpdater.shared
    @ObservedObject private var navigation = SettingsNavigation.shared
    @ObservedObject private var audioDevices = AudioDeviceMonitor.shared
    @ObservedObject private var midiClock = MIDIClockOutput.shared

    @State private var selectedDeck: Int = 1
    @State private var webVideoCacheUsage: WebVideoCacheUsage = .empty
    @State private var isWebVideoCacheBusy = false
    @State private var isClearCacheConfirmationPresented = false
    @State private var webVideoCacheMessage: String?

    private var selectedSection: SettingsSection {
        get { navigation.section }
        nonmutating set { navigation.section = newValue }
    }

    private var sidebarSelection: Binding<SettingsSection?> {
        Binding(
            get: { navigation.section },
            set: { if let newValue = $0 { navigation.section = newValue } }
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let titlebarHeight = max(proxy.safeAreaInsets.top, 40)

            HStack(spacing: 0) {
                sidebar(titlebarHeight: titlebarHeight)

                Divider()

                VStack(spacing: 0) {
                    detailHeader(titlebarHeight: titlebarHeight)

                    Divider()

                    selectedSectionView
                        .id(selectedSection)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .frame(minWidth: 640, minHeight: 440)
        .task {
            // The monitor follows device changes on its own queue; this only
            // makes sure the lists are fresh when Settings opens.
            audioDevices.refresh()
            webVideoCacheUsage = await WebVideoCache.shared.usage()
        }
        .alert("Clear Web Video Cache?", isPresented: $isClearCacheConfirmationPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) {
                clearWebVideoCache()
            }
        } message: {
            Text(clearCacheConfirmationMessage)
        }
        .onChange(of: settings.isFXDisabled) { _, isDisabled in
            // The mapping section no longer lists it.
            if isDisabled, selectedDeck == MIDIMappingStore.effectsDeck { selectedDeck = 1 }
        }
        .onChange(of: settings.webVideoCacheLimitGB) { _, _ in
            enforceWebVideoCacheLimit()
        }
    }

    // MARK: - Sidebar

    private func sidebar(titlebarHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            WindowDragArea {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: titlebarHeight)
            }

            List(SettingsSection.allCases.filter { WebBrowserFeature.isEnabled || $0 != .browser },
                 selection: sidebarSelection) { section in
                Label(section.rawValue, systemImage: section.icon)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            if let version = updater.availableVersion {
                Divider()
                Button {
                    selectedSection = .general
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(updater.readyVersion != nil ? "Update Ready" : "Update Available")
                                .font(.caption.weight(.medium))
                            Text("Version \(version)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 190)
        .background(VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow))
    }

    private func detailHeader(titlebarHeight: CGFloat) -> some View {
        WindowDragArea {
            HStack {
                // The drag area beneath takes presses on the title too.
                Text(selectedSection.rawValue)
                    .font(.headline)
                    .allowsHitTesting(false)
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(height: titlebarHeight)
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var selectedSectionView: some View {
        switch selectedSection {
        case .general:
            generalSection
        case .playback:
            playbackSection
        case .output:
            outputSection
        case .cache:
            cacheSection
        case .browser:
            SettingsBrowserSectionView(settings: settings)
        case .audio:
            audioSection
        case .mapping:
            SettingsMappingSectionView(
                settings: settings,
                selectedDeck: $selectedDeck
            )
        }
    }

    private var generalSection: some View {
        Form {
            Section("Advanced Features") {
                Toggle(isOn: $settings.isFXDisabled) {
                    Text("Disable FX")
                    Text("Turns off every effect and hides the FX buttons. Your effects come back when you turn this off.")
                }
            }

            Section("Help") {
                LabeledContent {
                    Button("Show Tutorial") {
                        UserDefaults.standard.removeObject(forKey: DeckTutorialState.shownKey)
                        NotificationCenter.default.post(name: .showWaveformHint, object: nil)
                    }
                } label: {
                    Text("Tutorial")
                    Text("Show the waveform guidance again")
                }
            }

            SettingsUpdateSection(updater: updater)
        }
        .formStyle(.grouped)
    }

    private var playbackSection: some View {
        Form {
            Section("Rate Fader") {
                Picker(selection: $settings.playbackRateRangePercent) {
                    ForEach(DeckPlaybackRate.rangeOptions, id: \.self) { percent in
                        Text(Self.rateRangeLabel(percent)).tag(percent)
                    }
                } label: {
                    Text("Range")
                    Text("How far the Deck rate fader reaches from 0%")
                }
                Picker(selection: $settings.miniDeckPlaybackRateRangePercent) {
                    ForEach(DeckPlaybackRate.rangeOptions, id: \.self) { percent in
                        Text(Self.rateRangeLabel(percent)).tag(percent)
                    }
                } label: {
                    Text("Mini Deck Range")
                    Text("How far a mini deck's rate bar reaches from 0%")
                }
            }

            Section("Speed Control") {
                LabeledContent("Slow") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: slowRateBinding, in: 0.5...0.95, step: 0.05)
                            .frame(width: 200)
                        Text(String(format: "%.2fx", settings.slowRate))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }

                LabeledContent("Fast") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: fastRateBinding, in: 1.05...2.0, step: 0.05)
                            .frame(width: 200)
                        Text(String(format: "%.2fx", settings.fastRate))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }

            Section("Waveform") {
                Picker(selection: $settings.waveformColorStyle) {
                    Text("3Band").tag(WaveformColorStyle.threeBand)
                    Text("Energy").tag(WaveformColorStyle.energy)
                    Text("Classic").tag(WaveformColorStyle.classic)
                } label: {
                    Text("Colors")
                    Text(waveformColorStyleDescription)
                }

                Toggle(isOn: $settings.smoothWaveform) {
                    Text("Smooth Waveform")
                    Text("Softer outline without the finest spikes")
                }

                Picker(selection: $settings.waveformPlayheadPosition) {
                    Text("Left").tag(WaveformPlayheadPosition.left)
                    Text("Center").tag(WaveformPlayheadPosition.center)
                } label: {
                    Text("Playhead")
                    Text(waveformPlayheadPositionDescription)
                }
            }

            Section("Behavior") {
                Toggle(isOn: $settings.markerMagnetic) {
                    Text("Marker Magnetic")
                    Text("Snap playback position to nearby markers")
                }

                Toggle(isOn: $settings.masterTempo) {
                    Text("Master Tempo")
                    Text("Keep pitch when changing speed")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var outputSection: some View {
        Form {
            Section("Syphon Output") {
                LabeledContent("Name") {
                    TextField("", text: $settings.syphonBaseName, prompt: Text("Server name"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(width: 220)
                }
            }

            Section {
                LabeledContent("Background") {
                    Picker("Background", selection: $settings.outputBackground) {
                        Text("Transparent").tag(OutputBackground.transparent)
                        Text("Black").tag(OutputBackground.black)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            } header: {
                Text("Decks and Master Output")
            } footer: {
                Text("Transparent: the Syphon outputs are transparent where there is no picture. VJDeck shows a checkerboard there, and the fullscreen output shows black.")
            }

            Section {
                LabeledContent("Resolution") {
                    Picker("Resolution", selection: $settings.masterResolution) {
                        Text("480p").tag(480)
                        Text("720p").tag(720)
                        Text("1080p").tag(1080)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }

                LabeledContent("Frame Rate") {
                    Picker("Frame Rate", selection: $settings.masterFrameRate) {
                        Text("24 fps").tag(24)
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            } header: {
                Text("Master Output")
            } footer: {
                Text(verbatim: "Changes apply immediately to Master Output (\(settings.masterWidth) × \(settings.masterResolution)).")
            }

            Section {
                LabeledContent("Offset") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: displayTimingOffsetMsBinding, in: -100...100, step: 1)
                            .frame(width: 200)
                        Text(displayTimingOffsetText)
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }
            } header: {
                Text("Display Timing")
            } footer: {
                Text("Video, waveforms and the BPM Clock are drawn for the moment each frame reaches the screen, measured as they draw; web tab video shows as the page draws it. If beats still show after you hear them, raise the offset (+); if before, lower it (−).")
            }

            Section {
                LabeledContent("Offset") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: automationOffsetMsBinding, in: -100...100, step: 1)
                            .frame(width: 200)
                        Text(Self.offsetText(settings.automationOffset))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }
            } header: {
                Text("Automation Timing")
            } footer: {
                Text("Effects that follow the beat or the sound, Quantize and MIDI Clock act this long before (−) or after (+) the beat is heard. A little early looks on the beat. The BPM Clock window stays with the sound.")
            }

            Section {
                Toggle(isOn: Binding(get: { midiClock.isOn }, set: { midiClock.setOn($0) })) {
                    Text("Send MIDI Clock")
                    Text("Other apps follow the BPM Clock through the MIDI port “VJDeck”")
                }
                LabeledContent("Extra Offset") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: midiClockOffsetMsBinding, in: -100...100, step: 1)
                            .frame(width: 200)
                        Text(Self.offsetText(midiClock.offset))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }
                .disabled(!midiClock.isOn)
            } header: {
                Text("MIDI Clock")
            } footer: {
                Text("MIDI Clock moves with Automation Timing. If the receiving app is still behind VJDeck’s effects, lower the extra offset (−); if ahead, raise it (+). An app opened after VJDeck may wait for Start: turn this off and on to send it again.")
            }
        }
        .formStyle(.grouped)
    }

    private var cacheSection: some View {
        let nv12Frames1080 = max(0, settings.frameCacheMB - 20) * 1024 * 1024 / (1920 * 1080 * 3 / 2)
        let previewFrames1080 = settings.timelinePreviewCacheMB * 1024 * 1024 / (1920 * 1080 * 3)

        return Form {
            Section {
                LabeledContent("Playback") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: frameCacheBinding, in: 50...1000, step: 50)
                            .frame(width: 200)
                        Text(verbatim: "\(settings.frameCacheMB) MB")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }

                LabeledContent("Preview") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: previewCacheBinding, in: 500...4000, step: 100)
                            .frame(width: 200)
                        Text(verbatim: "\(settings.timelinePreviewCacheMB) MB")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }
            } header: {
                Text("Video Cache")
            } footer: {
                Text(verbatim: "Playback ≈ \(nv12Frames1080) frames; preview ≈ \(previewFrames1080) full-res frames at 1080p per deck.")
            }

            Section {
                Picker("Limit", selection: $settings.webVideoCacheLimitGB) {
                    ForEach(WebVideoCachePolicy.allowedLimitGB, id: \.self) { limitGB in
                        Text(limitGB == 0 ? "Unlimited" : "\(limitGB) GB")
                            .tag(limitGB)
                    }
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        if isWebVideoCacheBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Show in Finder") {
                            revealWebVideoCacheInFinder()
                        }
                        Button("Clear All…", role: .destructive) {
                            isClearCacheConfirmationPresented = true
                        }
                        .disabled(isWebVideoCacheBusy || webVideoCacheUsage.totalBytes == 0)
                    }
                } label: {
                    Text(Self.byteCount(webVideoCacheUsage.totalBytes))
                    Text("\(webVideoCacheUsage.entryCount) cached video\(webVideoCacheUsage.entryCount == 1 ? "" : "s")")
                }
            } header: {
                Text("Web Video Cache")
            } footer: {
                Text(webVideoCacheMessage ?? "Downloaded web videos are reused across decks.")
            }
        }
        .formStyle(.grouped)
    }

    private var audioSection: some View {
        Form {
            Section {
                LabeledContent("Latency") {
                    HStack(spacing: 10) {
                        SteppedSlider(value: latencyMsBinding, in: -400...400, step: 10)
                            .frame(width: 200)
                        Text(latencyDisplayText)
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 66, alignment: .trailing)
                    }
                }
            } header: {
                Text("Synchronization")
            } footer: {
                Text("Adjust if sync consistently leads (+) or lags (−).")
            }

            Section("Processing") {
                Toggle(isOn: $settings.normalizeAudio) {
                    Text("Normalize Audio")
                    Text("Peak-normalize audio to 0 dB")
                }
            }

            Section("Devices") {
                Picker("Input", selection: $settings.selectedInputDevice) {
                    ForEach(AudioDevicePickerOption.options(
                        devices: audioDevices.snapshot?.inputDevices,
                        keeping: settings.selectedInputDevice,
                        marksBluetooth: true
                    )) { option in
                        Text(option.title).tag(option.selection)
                    }
                }

                Picker("Output", selection: $settings.selectedOutputDevice) {
                    ForEach(AudioDevicePickerOption.options(
                        devices: audioDevices.snapshot?.outputDevices,
                        keeping: settings.selectedOutputDevice
                    )) { option in
                        Text(option.title).tag(option.selection)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Bindings

    private var latencyDisplayText: String {
        let ms = (settings.latencyOffset * 1000).rounded()
        if ms == 0 { return "0 ms" }
        return String(format: "%+.0f ms", ms)
    }

    private var displayTimingOffsetText: String { Self.offsetText(settings.displayTimingOffset) }

    private static func offsetText(_ seconds: Double) -> String {
        let ms = (seconds * 1000).rounded()
        if ms == 0 { return "0 ms" }
        return String(format: "%+.0f ms", ms)
    }

    private static func rateRangeLabel(_ percent: Int) -> String {
        let range = DeckPlaybackRate.Range(percent: percent)
        let rates = String(format: "%.2f× – %.2f×", range.minimum, range.maximum)
        return "\(DeckPlaybackRate.reachLabel(for: range))  (\(rates))"
    }

    private var waveformColorStyleDescription: String {
        switch settings.waveformColorStyle {
        case .threeBand: "Bass, mids and highs as their own layers: blue, amber and white"
        case .energy: "Hue from bass, mids and highs; brightness from loudness"
        case .classic: "Bass, mids and highs as red, green and blue"
        }
    }

    private var waveformPlayheadPositionDescription: String {
        switch settings.waveformPlayheadPosition {
        case .left: "Toward the left, like a CDJ: more of what is coming is in view"
        case .center: "In the middle: as much behind as ahead"
        }
    }

    private var slowRateBinding: Binding<Float> {
        Binding(
            get: { settings.slowRate },
            set: {
                let snapped = ($0 * 20).rounded() / 20
                if settings.slowRate != snapped {
                    settings.slowRate = snapped
                }
            }
        )
    }

    private var fastRateBinding: Binding<Float> {
        Binding(
            get: { settings.fastRate },
            set: {
                let snapped = ($0 * 20).rounded() / 20
                if settings.fastRate != snapped {
                    settings.fastRate = snapped
                }
            }
        )
    }

    private var frameCacheBinding: Binding<Double> {
        Binding(
            get: { Double(settings.frameCacheMB) },
            set: {
                let snapped = Int(($0 / 50).rounded() * 50)
                if settings.frameCacheMB != snapped {
                    settings.frameCacheMB = snapped
                }
            }
        )
    }

    private var previewCacheBinding: Binding<Double> {
        Binding(
            get: { Double(settings.timelinePreviewCacheMB) },
            set: {
                let snapped = Int(($0 / 100).rounded() * 100)
                if settings.timelinePreviewCacheMB != snapped {
                    settings.timelinePreviewCacheMB = snapped
                }
            }
        )
    }

    private var latencyMsBinding: Binding<Double> {
        Binding(
            get: { settings.latencyOffset * 1000 },
            set: {
                let snappedMs = ($0 / 10).rounded() * 10
                let seconds = snappedMs == 0 ? 0 : snappedMs / 1000
                if settings.latencyOffset != seconds {
                    settings.latencyOffset = seconds
                }
            }
        )
    }

    private var displayTimingOffsetMsBinding: Binding<Double> {
        Binding(
            get: { settings.displayTimingOffset * 1000 },
            set: {
                let seconds = $0.rounded() / 1000
                if settings.displayTimingOffset != seconds {
                    settings.displayTimingOffset = seconds
                }
            }
        )
    }

    private var automationOffsetMsBinding: Binding<Double> {
        Binding(
            get: { settings.automationOffset * 1000 },
            set: {
                let seconds = $0.rounded() / 1000
                if settings.automationOffset != seconds { settings.automationOffset = seconds }
            }
        )
    }

    private var midiClockOffsetMsBinding: Binding<Double> {
        Binding(
            get: { midiClock.offset * 1000 },
            set: { midiClock.setOffset($0.rounded() / 1000) }
        )
    }

    // MARK: - Web Video Cache Actions

    private var protectedWebVideoCacheURLs: Set<URL> {
        Set(PlaylistViewModel.shared.deckLoadedURLs.values)
    }

    private var clearCacheConfirmationMessage: String {
        "The cache currently uses \(Self.byteCount(webVideoCacheUsage.totalBytes)) across \(webVideoCacheUsage.entryCount) video\(webVideoCacheUsage.entryCount == 1 ? "" : "s"). Cached videos loaded in decks and active downloads will be kept."
    }

    private func revealWebVideoCacheInFinder() {
        Task { @MainActor in
            do {
                let directory = try await WebVideoCache.shared.ensureRootDirectory()
                NSWorkspace.shared.activateFileViewerSelecting([directory])
                webVideoCacheMessage = nil
            } catch {
                webVideoCacheMessage = "Could not open the cache folder"
            }
        }
    }

    private func clearWebVideoCache() {
        let protectedURLs = protectedWebVideoCacheURLs
        isWebVideoCacheBusy = true
        webVideoCacheMessage = nil
        Task { @MainActor in
            defer { isWebVideoCacheBusy = false }
            do {
                let result = try await WebVideoCache.shared.clearCache(
                    excluding: protectedURLs
                )
                webVideoCacheUsage = await WebVideoCache.shared.usage()
                let removed = Self.byteCount(result.removedBytes)
                var retained: [String] = []
                if result.protectedEntryCount > 0 {
                    retained.append("\(result.protectedEntryCount) in-use video\(result.protectedEntryCount == 1 ? "" : "s")")
                }
                if result.activeAttemptCount > 0 {
                    retained.append("\(result.activeAttemptCount) active download\(result.activeAttemptCount == 1 ? "" : "s")")
                }
                if retained.isEmpty {
                    webVideoCacheMessage = "Cleared \(removed)"
                } else {
                    webVideoCacheMessage = "Cleared \(removed); kept " + retained.joined(separator: " and ")
                }
            } catch {
                webVideoCacheUsage = await WebVideoCache.shared.usage()
                webVideoCacheMessage = "Some cached files could not be removed"
            }
        }
    }

    private func enforceWebVideoCacheLimit() {
        let protectedURLs = protectedWebVideoCacheURLs
        let limitGB = settings.webVideoCacheLimitGB
        let maximumBytes = WebVideoCachePolicy.maximumBytes(for: limitGB)
        isWebVideoCacheBusy = true
        webVideoCacheMessage = nil
        Task { @MainActor in
            defer { isWebVideoCacheBusy = false }
            do {
                let result = try await WebVideoCache.shared.enforceLimit(
                    maximumBytes: maximumBytes,
                    excluding: protectedURLs
                )
                webVideoCacheUsage = await WebVideoCache.shared.usage()
                if limitGB == 0 {
                    webVideoCacheMessage = "Automatic cleanup disabled"
                } else if result.removedEntryCount > 0 {
                    webVideoCacheMessage = "Auto-cleared \(Self.byteCount(result.removedBytes)) from \(result.removedEntryCount) old video\(result.removedEntryCount == 1 ? "" : "s")"
                } else if let maximumBytes,
                          result.remainingBytes > maximumBytes,
                          result.protectedEntryCount > 0 {
                    webVideoCacheMessage = "Limit temporarily exceeded by in-use videos"
                } else {
                    webVideoCacheMessage = "Cache limit set to \(limitGB) GB"
                }
            } catch {
                webVideoCacheUsage = await WebVideoCache.shared.usage()
                webVideoCacheMessage = "Automatic cache cleanup failed"
            }
        }
    }

    private static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Renders a smooth, tick-free macOS slider visually while preserving exact
/// stepped increments for VoiceOver and accessibility adjustments.
private struct SteppedSlider<V: BinaryFloatingPoint>: View where V.Stride: BinaryFloatingPoint {
    @Binding var value: V
    let bounds: ClosedRange<V>
    let step: V.Stride

    init(value: Binding<V>, in bounds: ClosedRange<V>, step: V.Stride) {
        _value = value
        self.bounds = bounds
        self.step = step
    }

    var body: some View {
        Slider(value: $value, in: bounds)
            .labelsHidden()
            .accessibilityRepresentation {
                Slider(value: $value, in: bounds, step: step)
                    .labelsHidden()
            }
    }
}
