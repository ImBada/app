import SwiftUI

struct SettingsMappingSectionView: View {
    @ObservedObject var settings: AppSettings
    @Binding var selectedDeck: Int
    @ObservedObject private var dashboard = DashboardStore.shared

    private var deckStore: MIDIMappingStore { .forDeck(selectedDeck) }

    private var category: MIDIAction.Category {
        if MiniDeckNumbers.isMini(selectedDeck) { return .miniDeck }
        return MappingSurface.all.first { $0.id == selectedDeck }?.category ?? .transport
    }

    /// Deck 1 once the Dashboard profile that was picked is deleted.
    private var selection: Binding<Int> {
        Binding(get: { deckStore.deck }, set: { selectedDeck = $0 })
    }

    var body: some View {
        Form {
            OSCInputSettingsSection(settings: settings)

            Section("Target") {
                Picker(selection: selection) {
                    ForEach(1...4, id: \.self) { Text("Deck \($0)").tag($0) }
                    Divider()
                    if Ver2Features.isEnabled {
                        ForEach(Array(MiniDeckNumbers.all), id: \.self) { Text(MiniDeckNumbers.title(for: $0)).tag($0) }
                        Divider()
                    }
                    ForEach(MappingSurface.all.filter(\.isAvailable)) { Text($0.title).tag($0.id) }
                    if Ver2Features.isEnabled {
                        Divider()
                        ForEach(dashboard.profiles, id: \.id) { Text($0.title).tag($0.id) }
                    }
                } label: {
                    Text("Mapping Target")
                    Text("Deck or surface the assignments below control")
                }

                MIDIMappingTargetDevicePicker(deckStore: deckStore)
            }

            if selectedDeck == MIDIMappingStore.effectsDeck {
                FXMappingAssignmentsSection(store: deckStore)
            } else if deckStore.isDashboard {
                DashboardMappingAssignmentsSection(store: deckStore)
            } else {
                MIDIMappingAssignmentsSection(
                    deckStore: deckStore,
                    category: category
                )
            }
        }
        .formStyle(.grouped)
    }
}

private struct MIDIMappingTargetDevicePicker: View {
    @ObservedObject var deckStore: MIDIMappingStore
    @ObservedObject private var midiService = MIDIService.shared

    private var availableDevices: [MIDIDeviceOption] {
        midiDeviceOptions(from: midiService.availableSources)
    }

    var body: some View {
        Picker(selection: mappingTargetBinding) {
            Text(MIDIMap.allDevicesName).tag(MIDIMap.allDevicesID)
            ForEach(availableDevices) { device in
                Text(device.name).tag(device.id)
            }
            if deckStore.mappingTargetDeviceID != MIDIMap.allDevicesID,
               !availableDevices.contains(where: { $0.id == deckStore.mappingTargetDeviceID }) {
                Text("\(deckStore.mappingTargetDeviceName) (Disconnected)")
                    .tag(deckStore.mappingTargetDeviceID)
            }
        } label: {
            Text("MIDI Device")
            Text("Applied when learning a new assignment")
        }
    }

    private var mappingTargetBinding: Binding<Int32> {
        Binding(
            get: { deckStore.mappingTargetDeviceID },
            set: { deviceID in
                let deviceName = availableDevices.first { $0.id == deviceID }?.name
                    ?? deckStore.mappingTargetDeviceName
                deckStore.setMappingTargetDevice(
                    deviceID: deviceID,
                    deviceName: deviceName
                )
            }
        )
    }
}

private struct MIDIMappingAssignmentsSection: View {
    @ObservedObject var deckStore: MIDIMappingStore
    @ObservedObject private var midiService = MIDIService.shared
    let category: MIDIAction.Category

    private var availableDevices: [MIDIDeviceOption] {
        midiDeviceOptions(from: midiService.availableSources)
    }

    var body: some View {
        Section {
            ForEach(category.actions) { action in
                MIDIMappingRow(
                    action: action,
                    deckStore: deckStore,
                    availableDevices: availableDevices
                )
            }
        } header: {
            Text("Assignments")
        } footer: {
            Text("New MIDI assignments use the selected target device; existing assignments can be changed individually.")
        }
    }
}

private struct MIDIDeviceOption: Identifiable {
    let id: Int32
    let name: String
}

private func midiDeviceOptions(from sources: [MIDIDeviceInfo]) -> [MIDIDeviceOption] {
    let sourcesByID = Dictionary(
        grouping: sources.filter { $0.uniqueID != MIDIMap.allDevicesID },
        by: \.uniqueID
    )
    return sourcesByID.compactMap { id, matchingSources in
        matchingSources.first.map { MIDIDeviceOption(id: id, name: $0.name) }
    }
    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

/// Effect assignments, learned with the Effects window's link button.
private struct FXMappingAssignmentsSection: View {
    @ObservedObject var store: MIDIMappingStore
    @ObservedObject private var midiService = MIDIService.shared
    /// Preset rows show and sort by name, which a rename changes.
    @ObservedObject private var presetLibrary = FXPresetLibrary.shared

    var body: some View {
        let presets = store.mappings.keys.compactMap(\.preset).sorted { lhs, rhs in
            lhs.scope == rhs.scope
                ? lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                : FXScope.all.firstIndex(of: lhs.scope) ?? 0 < FXScope.all.firstIndex(of: rhs.scope) ?? 0
        }
        let effects = store.mappings.keys.compactMap(\.effect).sorted()
        let targets = effects.map(MappingTarget.effect) + presets.map(MappingTarget.preset)
        Section {
            if targets.isEmpty {
                Text("No effect assignments. Turn on mapping with the link button in the Effects window, then click a control or choose a preset.")
                    .foregroundStyle(.secondary)
            }
            ForEach(targets, id: \.self) { target in
                FXMappingRow(
                    target: target,
                    store: store,
                    availableDevices: midiDeviceOptions(from: midiService.availableSources)
                )
            }
        } header: {
            Text("Assignments")
        } footer: {
            Text(
                "An assignment follows the effect's kind and number in its chain, such as Blur 2. "
                    + "Toggle flips On/Off on each press; Hold keeps it on while held and then restores it. "
                    + "A dropdown on a CC or OSC control picks by Position; choose Step for a pad or push button. "
                    + "A preset assignment loads its preset on each press. "
                    + "Fixed OSC addresses such as /deck1/fx/blur/radius and /deck1/fx/preset \"Name\" work without learning."
            )
        }
    }
}

/// The assignments of a Dashboard profile, learned with its window's link button.
private struct DashboardMappingAssignmentsSection: View {
    @ObservedObject var store: MIDIMappingStore
    @ObservedObject private var midiService = MIDIService.shared
    /// The rows show the controls' names.
    @ObservedObject private var dashboard = DashboardStore.shared

    var body: some View {
        let targets = store.mappings.keys.compactMap(\.dashboard).sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs < rhs : order == .orderedAscending
        }
        Section {
            if targets.isEmpty {
                Text("No assignments in this profile. Turn on mapping with the link button in its Dashboard window, then click a control.")
                    .foregroundStyle(.secondary)
            }
            ForEach(targets, id: \.self) { target in
                FXMappingRow(
                    target: .dashboard(target),
                    store: store,
                    availableDevices: midiDeviceOptions(from: midiService.availableSources)
                )
            }
        } header: {
            Text("Assignments")
        } footer: {
            Text(
                "Each Dashboard profile has assignments of its own. While it is ON they work with its window closed too. "
                    + "Whether a button toggles or holds is set in the Dashboard, for all of its inputs."
            )
        }
    }
}

private struct FXMappingRow: View {
    /// An effect control, a preset load or a Dashboard control.
    let target: MappingTarget
    @ObservedObject var store: MIDIMappingStore
    let availableDevices: [MIDIDeviceOption]

    private var role: FXControlRole? {
        if case .effect(let effect) = target { return effect.role }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(target.title)
                .lineLimit(1)
                .truncationMode(.middle)
            ForEach(store.mappings(for: target)) { map in
                HStack(spacing: 6) {
                    Text(map.kind.badge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(badgeColor(for: map.kind))
                        .frame(width: 30, alignment: .leading)

                    Text(map.inputDisplayString)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(map.inputDisplayString)

                    if role == .onOff {
                        Picker("Mode", selection: switchModeBinding(map)) {
                            ForEach(FXSwitchMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 84)
                        .help("Toggle flips On/Off on each press. Hold keeps it on while held, then restores it.")
                    }

                    if case .choice = role, map.isOSC || (map.isMIDI && map.isCC) {
                        Picker("Mode", selection: choiceModeBinding(map)) {
                            ForEach(FXChoiceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 84)
                        .help("Position picks the option at a knob's position. Step moves to the next option on each press of a pad or button.")
                    }

                    if map.isMIDI, map.isCC, map.target.allowsRelativeMode {
                        Picker("Encoding", selection: relativeBinding(map)) {
                            Text("Absolute (0…127)").tag(MIDIRelativeMode?.none)
                            ForEach(Self.relativeModes, id: \.self) { Text($0.displayName).tag(Optional($0)) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 136)
                        .help("How the knob sends its value. Endless encoders send relative steps.")
                    }

                    if map.isMIDI {
                        Picker("Device", selection: deviceBinding(map)) {
                            Text(MIDIMap.allDevicesName).tag(MIDIMap.allDevicesID)
                            ForEach(availableDevices) { device in
                                Text(device.name).tag(device.id)
                            }
                            if map.deviceID != MIDIMap.allDevicesID,
                               !availableDevices.contains(where: { $0.id == map.deviceID }) {
                                Text("\(map.deviceName) (Disconnected)").tag(map.deviceID)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 136)
                        .help("Limit this assignment to a MIDI device")
                    }

                    Button(role: .destructive) {
                        store.removeMapping(for: target, kind: map.kind)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove assignment")
                }
            }
        }
    }

    /// Relative encodings for knobs; `.absolute` belongs to jog rings.
    private static let relativeModes: [MIDIRelativeMode] = [.binaryOffset, .twosComplement, .signedBit, .centeredVelocity]

    private func switchModeBinding(_ map: MIDIMap) -> Binding<FXSwitchMode> {
        Binding(
            get: { map.switchMode },
            set: { mode in
                var next = map
                next.switchMode = mode
                store.setMapping(next)
            }
        )
    }

    private func choiceModeBinding(_ map: MIDIMap) -> Binding<FXChoiceMode> {
        Binding(
            get: { map.choiceMode },
            set: { mode in
                var next = map
                next.choiceMode = mode
                store.setMapping(next)
            }
        )
    }

    private func deviceBinding(_ map: MIDIMap) -> Binding<Int32> {
        Binding(
            get: { map.deviceID },
            set: { deviceID in
                var next = map
                next.deviceID = deviceID
                next.deviceName = deviceID == MIDIMap.allDevicesID
                    ? MIDIMap.allDevicesName
                    : availableDevices.first { $0.id == deviceID }?.name ?? map.deviceName
                store.setMapping(next)
            }
        )
    }

    private func relativeBinding(_ map: MIDIMap) -> Binding<MIDIRelativeMode?> {
        Binding(
            get: { map.relativeMode },
            set: { mode in
                var next = map
                next.relativeMode = mode
                next.relativeDirection = 1
                store.setMapping(next)
            }
        )
    }
}

private func badgeColor(for kind: MappingInputKind) -> Color {
    switch kind {
    case .midi: return .secondary
    case .osc: return .mint
    case .keyboard: return .orange
    }
}

private struct MIDIMappingRow: View {
    let action: MIDIAction
    @ObservedObject var deckStore: MIDIMappingStore
    let availableDevices: [MIDIDeviceOption]

    var body: some View {
        let maps = deckStore.mappings(for: action)

        HStack(alignment: .center, spacing: 10) {
            Text(action.rawValue)
                .foregroundStyle(maps.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .frame(width: 108, alignment: .leading)

            if maps.isEmpty {
                Spacer(minLength: 0)
                Text("—")
                    .foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(maps) { map in
                        HStack(spacing: 6) {
                            Text(map.kind.badge)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(badgeColor(for: map.kind))
                                .frame(width: 30, alignment: .leading)

                            Text(map.inputDisplayString)
                                .font(.system(.callout, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help(map.inputDisplayString)

                            if map.isMIDI {
                                Picker("Device", selection: deviceBinding(for: map)) {
                                    Text(MIDIMap.allDevicesName)
                                        .tag(MIDIMap.allDevicesID)
                                    ForEach(availableDevices) { device in
                                        Text(device.name).tag(device.id)
                                    }
                                    if map.deviceID != MIDIMap.allDevicesID,
                                       !availableDevices.contains(where: { $0.id == map.deviceID }) {
                                        Text("\(map.deviceName) (Disconnected)")
                                            .tag(map.deviceID)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(width: 136)
                                .help("Limit this assignment to a MIDI device")
                            }

                            Button(role: .destructive) {
                                deckStore.removeMapping(for: action, kind: map.kind)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(map.kind.badge) assignment for \(action.rawValue)")
                            .help("Remove assignment")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func deviceBinding(for map: MIDIMap) -> Binding<Int32> {
        Binding(
            get: {
                deckStore.midiMapping(for: action)?.deviceID ?? map.deviceID
            },
            set: { deviceID in
                let deviceName = availableDevices.first { $0.id == deviceID }?.name
                    ?? map.deviceName
                deckStore.setDevice(
                    for: action,
                    deviceID: deviceID,
                    deviceName: deviceName
                )
            }
        )
    }
}

/// Global OSC receiver settings. Kept separate so frequent message updates
/// only redraw this section.
private struct OSCInputSettingsSection: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var service = OSCService.shared
    @State private var portText: String
    @State private var allowedSendersText: String
    @State private var invalidSenders: [String] = []
    @State private var localAddresses: [String]
    @State private var portCommitterID = UUID()
    @State private var sendersCommitterID = UUID()
    @FocusState private var isPortFocused: Bool
    @FocusState private var isAllowedSendersFocused: Bool

    init(settings: AppSettings) {
        self.settings = settings
        _portText = State(initialValue: String(settings.oscPort))
        _allowedSendersText = State(initialValue: settings.oscAllowedSenders)
        _localAddresses = State(initialValue: OSCService.localIPv4Addresses())
    }

    private var failureReason: String? {
        if case .failed(_, let reason) = service.status { return reason }
        return nil
    }

    var body: some View {
        Section {
            Toggle(isOn: $settings.oscEnabled) {
                Text("Receive OSC")
                Text("Map buttons and faders from TouchOSC and other OSC apps")
            }

            LabeledContent {
                HStack(spacing: 10) {
                    statusView
                    TextField("", text: $portText)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .monospacedDigit()
                        .frame(width: 72)
                        .focused($isPortFocused)
                        .onSubmit(applyPort)
                        .onAppear {
                            SettingsNavigation.shared.registerPendingEditCommitter(id: portCommitterID) {
                                if portText != String(settings.oscPort) {
                                    applyPort()
                                }
                            }
                        }
                        .onDisappear {
                            SettingsNavigation.shared.unregisterPendingEditCommitter(id: portCommitterID)
                            if portText != String(settings.oscPort) {
                                applyPort()
                            }
                        }
                        .help("\(OSCService.allowedPorts.lowerBound)–\(OSCService.allowedPorts.upperBound)")
                }
            } label: {
                Text("UDP Port")
                if let failureReason {
                    Text(failureReason)
                        .foregroundStyle(.red)
                }
            }

            LabeledContent {
                TextField("", text: $allowedSendersText, prompt: Text("Any device"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(width: 220)
                    .focused($isAllowedSendersFocused)
                    .onSubmit(applyAllowedSenders)
                    .onAppear {
                        SettingsNavigation.shared.registerPendingEditCommitter(id: sendersCommitterID) {
                            if allowedSendersText != settings.oscAllowedSenders {
                                applyAllowedSenders()
                            }
                        }
                    }
                    .onDisappear {
                        SettingsNavigation.shared.unregisterPendingEditCommitter(id: sendersCommitterID)
                        if allowedSendersText != settings.oscAllowedSenders {
                            applyAllowedSenders()
                        }
                    }
            } label: {
                Text("Allow From")
                if !invalidSenders.isEmpty {
                    Text("Not an IP address: " + invalidSenders.joined(separator: ", "))
                        .foregroundStyle(.red)
                } else {
                    Text("Comma-separated IPs; leave empty for any device")
                }
            }

            if case .listening(let port) = service.status, !localAddresses.isEmpty {
                LabeledContent("Send To") {
                    VStack(alignment: .trailing, spacing: 2) {
                        ForEach(localAddresses, id: \.self) { address in
                            Text(verbatim: "\(address):\(port)")
                                .font(.system(.callout, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if settings.oscEnabled, let lastMessage = service.lastMessageDescription {
                LabeledContent("Last Message") {
                    Text(lastMessage)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("OSC Input")
        } footer: {
            Text(
                "Buttons press above 0 and release at 0; a message without a value taps once. "
                    + "Faders expect 0.0–1.0. Jog wheels require MIDI."
            )
        }
        .onAppear {
            localAddresses = OSCService.localIPv4Addresses()
        }
        .onChange(of: settings.oscPort) { _, port in
            if !isPortFocused { portText = String(port) }
        }
        .onChange(of: settings.oscAllowedSenders) { _, senders in
            if !isAllowedSendersFocused && invalidSenders.isEmpty {
                allowedSendersText = senders
            }
        }
        .onChange(of: isPortFocused) { _, isFocused in
            if !isFocused { applyPort() }
        }
        .onChange(of: isAllowedSendersFocused) { _, isFocused in
            if !isFocused { applyAllowedSenders() }
        }
        .onChange(of: service.status) { _, _ in
            localAddresses = OSCService.localIPv4Addresses()
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch service.status {
        case .stopped:
            statusLabel("Off", color: .secondary)
        case .listening(let port):
            statusLabel("Listening on \(port)", color: .green)
        case .failed:
            Button("Retry") { service.retry() }
                .controlSize(.small)
        }
    }

    private func statusLabel(_ text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption)
                .foregroundStyle(color == .secondary ? .secondary : .primary)
        }
    }

    private func applyPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(trimmed), OSCService.allowedPorts.contains(port) else {
            portText = String(settings.oscPort)
            return
        }
        if settings.oscPort != port {
            settings.oscPort = port
        }
        portText = String(port)
    }

    /// Invalid entries stay in the field with an error and are not saved.
    private func applyAllowedSenders() {
        let parsed = OSCService.parseAllowedSenders(allowedSendersText)
        invalidSenders = parsed.invalid
        guard parsed.invalid.isEmpty else { return }
        let normalized = parsed.hosts.joined(separator: ", ")
        if settings.oscAllowedSenders != normalized {
            settings.oscAllowedSenders = normalized
        }
        allowedSendersText = normalized
    }
}
