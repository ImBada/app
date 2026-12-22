import AppKit
import Dispatch
import Foundation

/// Identifiers for mappable actions.
enum MIDIAction: String, CaseIterable, Codable, Identifiable {
    case playPause = "Play/Pause"
    case cue = "Cue"
    case hotCue1 = "Hot Cue 1"
    case hotCue2 = "Hot Cue 2"
    case hotCue3 = "Hot Cue 3"
    case hotCue4 = "Hot Cue 4"
    case hotCue5 = "Hot Cue 5"
    case hotCue6 = "Hot Cue 6"
    case hotCue7 = "Hot Cue 7"
    case hotCue8 = "Hot Cue 8"
    case hotCueShift = "Hot Cue Shift"
    case stop = "Stop"
    case loopToggle = "Loop"
    case muteToggle = "Mute"
    case autoSync = "Auto Sync"
    case openFile = "Open File"
    case nudgeSlow = "Slow"
    case jogWheel = "Jog Wheel"
    case jogRing = "Jog Ring"
    case nudgeFast = "Fast"
    case volume = "Volume"
    case playbackRate = "Rate Fader"
    case playbackRateReset = "Rate Reset"
    case seekBackward = "Back 5s"
    case seekForward = "Forward 5s"
    /// A mini deck's jump to the start of its playback range, and the timecode's to 00:00:00:00.
    case restart = "Restart"
    /// A mini deck's Master Layers layer: its opacity and whether it shows.
    case layerOpacity = "Layer Opacity"
    case layerVisible = "Layer Show/Hide"
    case playlistNext = "Next"
    case playlistPrev = "Prev"
    case playlistLoadDeck1 = "→ Deck 1"
    case playlistLoadDeck2 = "→ Deck 2"
    case playlistLoadDeck3 = "→ Deck 3"
    case playlistLoadDeck4 = "→ Deck 4"
    // Master output
    case masterCrossfade = "Crossfade"
    case masterCrossfadeA = "→ A"
    case masterCrossfadeB = "→ B"
    case masterOpacity = "Opacity"
    case masterToggle = "On/Off"
    // BPM Clock. The raw values name saved mappings: never change them.
    case clockTap = "Tap Tempo"
    case clockHalf = "Half BPM"
    case clockDouble = "Double BPM"
    case clockDown = "BPM Down"
    case clockUp = "BPM Up"
    case clockResync = "Resync"
    case clockQuantize = "Quantize"
    // Cue List
    case cueArmed = "Cue List Armed"
    case cueGo = "Cue List Go"

    var id: String { rawValue }

    static let hotCueActions: [MIDIAction] = [
        .hotCue1, .hotCue2, .hotCue3, .hotCue4,
        .hotCue5, .hotCue6, .hotCue7, .hotCue8,
    ]

    /// Zero-based slot index. Shift is a modifier, not a cue slot.
    var hotCueIndex: Int? { Self.hotCueActions.firstIndex(of: self) }

    /// Fader-style actions that expect a continuous 0–1 value.
    /// All others are treated as momentary buttons (press on value>0, release on value==0).
    var isContinuous: Bool {
        switch self {
        case .volume, .playbackRate, .masterCrossfade, .masterOpacity, .layerOpacity:
            return true
        default:
            return false
        }
    }

    /// Encoder-style actions that report movement relative to a neutral value.
    var isRelative: Bool {
        self == .jogWheel || self == .jogRing
    }

    /// Actions that cannot be driven by notes or keyboard keys.
    var requiresMIDICC: Bool {
        isContinuous || isRelative
    }

    /// OSC carries button presses and 0–1 fader values. Jog wheels depend on
    /// MIDI relative encodings that have no common OSC equivalent.
    var acceptsOSC: Bool {
        !isRelative
    }

    func centeredJogSpeed(for delta: Int) -> Double {
        guard isRelative, delta != 0 else { return 0 }
        let magnitude = Double(min(63, abs(delta)))
        let minimumSpeed = self == .jogRing ? 0.5 : 0.06
        let speed = minimumSpeed + (4.0 - minimumSpeed) * (magnitude - 1.0) / 62.0
        return delta < 0 ? -speed : speed
    }

    var scratchesDuringPlayback: Bool {
        self == .jogWheel
    }

    enum Category: String, CaseIterable {
        case transport = "Transport"
        case playlist = "Playlist"
        case master = "Master"
        case browser = "Browser"
        case miniDeck = "Mini Deck"
        case clock = "BPM Clock"
        case timecode = "Timecode"
        case cueList = "Cue List"

        var actions: [MIDIAction] {
            switch self {
            case .transport:
                return [
                    .playPause, .cue, .stop, .loopToggle, .muteToggle,
                    .volume, .playbackRate, .playbackRateReset,
                    .autoSync, .openFile, .nudgeSlow, .jogWheel, .jogRing, .nudgeFast,
                ] + MIDIAction.hotCueActions + [.hotCueShift]
            case .playlist: return [.playlistPrev, .playlistNext, .playlistLoadDeck1, .playlistLoadDeck2, .playlistLoadDeck3, .playlistLoadDeck4]
            case .master: return [.masterCrossfade, .masterCrossfadeA, .masterCrossfadeB, .masterOpacity, .masterToggle]
            // The Web Browser playback bar, left to right.
            case .browser:
                return [
                    .playPause, .cue, .loopToggle, .seekBackward, .seekForward,
                    .nudgeSlow, .playbackRateReset, .nudgeFast, .playbackRate,
                    .muteToggle, .volume,
                ]
            // The mini deck's mappable controls: the controls row, the audio over the video, then
            // its layer beside the video.
            case .miniDeck:
                return [.playPause, .restart, .playbackRate, .muteToggle, .volume, .layerOpacity, .layerVisible]
            // The BPM Clock window's bottom row, left to right.
            case .clock:
                return [.clockTap, .clockHalf, .clockDouble, .clockDown, .clockUp, .clockResync, .clockQuantize]
            // The Timecode window's buttons, left to right.
            case .timecode: return [.restart, .playPause]
            // The Cue List window's bottom row, left to right.
            case .cueList: return [.cueArmed, .cueGo]
            }
        }
    }
}

/// MIDI value formats commonly used by DJ jog wheels.
enum MIDIRelativeMode: String, CaseIterable, Codable {
    /// 64 is neutral; 65/63 are one step clockwise/counter-clockwise.
    case binaryOffset
    /// 0 is neutral; 1/127 are one step clockwise/counter-clockwise.
    case twosComplement
    /// 0/64 are neutral; 1/65 are one positive/negative step.
    case signedBit
    /// 64 is stopped; distance from center is the controller-reported speed.
    case centeredVelocity
    /// The controller reports a wrapping 0...127 platter position.
    case absolute

    var displayName: String {
        switch self {
        case .binaryOffset: return "Relative 64 (65 / 63)"
        case .twosComplement: return "Relative 0 (1 / 127)"
        case .signedBit: return "Signed Bit (1 / 65)"
        case .centeredVelocity: return "Centered Velocity 64 (CDJ)"
        case .absolute: return "Absolute (0…127)"
        }
    }

    func calibrationDirection(from values: [UInt8]) -> Int8? {
        let deltas: [Int]
        switch self {
        case .absolute:
            deltas = zip(values, values.dropFirst()).map {
                Self.wrappedDifference(from: $0.0, to: $0.1)
            }.filter { $0 != 0 }
        case .binaryOffset, .twosComplement, .signedBit, .centeredVelocity:
            deltas = values.map { delta(for: $0) }.filter { $0 != 0 }
        }

        let recentDeltas = Array(deltas.suffix(4))
        guard recentDeltas.count == 4,
              Self.hasConsistentDirection(recentDeltas) else { return nil }
        // Calibration explicitly asks for a slow turn. Reject large status-like
        // CC values so meter/heartbeat traffic cannot win the MIDI-learn race.
        let maximumCalibrationMagnitude = self == .absolute ? 8 : 32
        guard recentDeltas.allSatisfy({ abs($0) <= maximumCalibrationMagnitude }) else {
            return nil
        }
        return Self.directionMultiplier(for: recentDeltas)
    }

    func delta(for value: UInt8) -> Int {
        switch self {
        case .binaryOffset:
            return Int(value) - 64
        case .twosComplement:
            if value == 0 || value == 64 { return 0 }
            return value < 64 ? Int(value) : Int(value) - 128
        case .signedBit:
            if value == 0 || value == 64 { return 0 }
            return value < 64 ? Int(value) : -(Int(value) - 64)
        case .centeredVelocity:
            return Int(value) - 64
        case .absolute:
            return 0
        }
    }

    static func wrappedDifference(from previous: UInt8, to current: UInt8) -> Int {
        var difference = Int(current) - Int(previous)
        if difference > 64 { difference -= 128 }
        if difference < -64 { difference += 128 }
        return difference
    }

    private static func hasConsistentDirection(_ deltas: [Int]) -> Bool {
        guard let first = deltas.first else { return false }
        return deltas.allSatisfy { $0.signum() == first.signum() }
    }

    private static func directionMultiplier(for deltas: [Int]) -> Int8 {
        let direction = deltas.reduce(0, +)
        return direction < 0 ? -1 : 1
    }
}

enum MappingInputKind: String, Codable {
    case midi
    case keyboard
    case osc

    var badge: String {
        switch self {
        case .midi: return "MIDI"
        case .keyboard: return "KEY"
        case .osc: return "OSC"
        }
    }

    fileprivate var sortRank: Int {
        switch self {
        case .midi: return 0
        case .osc: return 1
        case .keyboard: return 2
        }
    }
}

/// MIDI message plus source device metadata.
struct MIDIMessageWithSource {
    let status: UInt8
    let data1: UInt8
    let data2: UInt8
    let sourceID: Int32  // MIDIUniqueID of the source endpoint, 0 = unknown
    let sourceName: String
    let group: UInt8
    let receivedAtNanoseconds: UInt64

    init(
        status: UInt8,
        data1: UInt8,
        data2: UInt8,
        sourceID: Int32,
        sourceName: String,
        group: UInt8 = 0,
        receivedAtNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.status = status
        self.data1 = data1
        self.data2 = data2
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.group = group
        self.receivedAtNanoseconds = receivedAtNanoseconds
    }
}

/// A keyboard shortcut mapped to an action.
struct KeyboardInput: Codable, Hashable {
    var keyCode: UInt16
    var characters: String
    var modifiers: UInt

    private static let supportedModifierMask: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift,
    ]

    init(keyCode: UInt16, characters: String, modifiers: UInt) {
        self.keyCode = keyCode
        self.characters = characters
        self.modifiers = modifiers
    }

    init(event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.supportedModifierMask)
        self.keyCode = event.keyCode
        self.characters = event.charactersIgnoringModifiers ?? event.characters ?? ""
        self.modifiers = flags.rawValue
    }

    func matches(_ other: KeyboardInput) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }

    var hasOnlySupportedModifiers: Bool {
        modifiers & ~Self.supportedModifierMask.rawValue == 0
    }

    var displayString: String {
        "Key \(modifierDisplay)\(keyDisplay)"
    }

    private var modifierDisplay: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var parts: [String] = []
        if flags.contains(.command) { parts.append("Cmd") }
        if flags.contains(.option) { parts.append("Opt") }
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.shift) { parts.append("Shift") }
        return parts.isEmpty ? "" : parts.joined(separator: "+") + "+"
    }

    private var keyDisplay: String {
        switch keyCode {
        case 36: return "Return"
        case 48: return "Tab"
        case 49: return "Space"
        case 51: return "Delete"
        case 53: return "Esc"
        case 76: return "Enter"
        case 115: return "Home"
        case 116: return "Page Up"
        case 117: return "Forward Delete"
        case 119: return "End"
        case 121: return "Page Down"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 106: return "F16"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        default:
            let trimmed = characters.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "KeyCode \(keyCode)" : trimmed.uppercased()
        }
    }
}

/// What an input drives: a deck, Playlist, Master or Web Browser action, an
/// effect control, or loading an effect preset. Learning, conflicts and storage
/// work the same for all.
enum MappingTarget: Hashable {
    case action(MIDIAction)
    case effect(FXMappingTarget)
    /// A button that loads a preset into a deck's or Master's chain.
    case preset(FXPresetTarget)

    var id: String {
        switch self {
        case .action(let action): return action.rawValue
        case .effect(let effect): return "fx:" + effect.oscAddress
        case .preset(let preset): return "fx-preset:\(preset.scope.path)/\(preset.id.uuidString)"
        }
    }

    var title: String {
        switch self {
        case .action(let action): return action.rawValue
        case .effect(let effect): return effect.title
        case .preset(let preset): return preset.title
        }
    }

    /// False for effect controls this build cannot drive, such as colors.
    var isMappable: Bool {
        if case .effect(let effect) = self { return effect.role != nil }
        return true
    }

    /// A learned CC acts as a fader: every value applies, including 0. Otherwise
    /// a CC is a button that presses above 0 and releases at 0.
    var learnsCCAsFader: Bool {
        switch self {
        case .action(let action): return action.isContinuous
        case .effect(let effect):
            switch effect.role {
            case .range, .choice: return true
            case .onOff, nil: return false
            }
        case .preset: return false
        }
    }

    /// Notes and keys can drive it.
    var acceptsButtons: Bool {
        switch self {
        case .action(let action): return !action.requiresMIDICC
        case .effect(let effect):
            switch effect.role {
            case .onOff, .choice: return true
            case .range, nil: return false
            }
        case .preset: return true
        }
    }

    var acceptsOSC: Bool {
        switch self {
        case .action(let action): return action.acceptsOSC
        case .effect: return isMappable
        case .preset: return true
        }
    }

    /// OSC messages must carry a value, as for faders. Dropdowns also step on a
    /// message without one.
    var oscRequiresValue: Bool {
        switch self {
        case .action(let action): return action.isContinuous
        case .effect(let effect):
            if case .range = effect.role { return true }
            return false
        case .preset: return false
        }
    }

    /// Jog wheels learn a calibrated relative encoding.
    var requiresRelativeMode: Bool {
        if case .action(let action) = self { return action.isRelative }
        return false
    }

    /// Jog wheels, and effect sliders whose CC is set to an encoder format in Settings.
    var allowsRelativeMode: Bool {
        switch self {
        case .action(let action): return action.isRelative
        case .effect(let effect):
            if case .range = effect.role { return true }
            return false
        case .preset: return false
        }
    }
}

/// A single input → action or effect mapping.
struct MIDIMap: Codable, Identifiable {
    static let allDevicesID: Int32 = 0
    static let allDevicesName = "All"

    var id: String { "\(target.id)-\(kind.rawValue)" }
    let target: MappingTarget
    var action: MIDIAction? {
        if case .action(let action) = target { return action }
        return nil
    }
    var effect: FXMappingTarget? {
        if case .effect(let effect) = target { return effect }
        return nil
    }
    var preset: FXPresetTarget? {
        if case .preset(let preset) = target { return preset }
        return nil
    }
    var inputKind: MappingInputKind?
    var channel: UInt8       // 0-15, or 255 = any
    var group: UInt8?        // 0-15, nil = any (legacy mappings)
    var noteOrCC: UInt8      // note number or CC number
    var isCC: Bool           // true = CC, false = Note On
    var deviceID: Int32      // MIDIUniqueID of source device (0 = any)
    var deviceName: String   // human-readable device name
    var keyboardInput: KeyboardInput?
    var oscAddress: String?
    var relativeMode: MIDIRelativeMode?
    var relativeDirection: Int8
    /// For effect On/Off and checkboxes. Action mappings never store it.
    var switchMode: FXSwitchMode = .toggle
    /// For effect dropdowns mapped to a CC or OSC address. Action mappings never store it.
    var choiceMode: FXChoiceMode = .position

    private enum CodingKeys: String, CodingKey {
        case action, effect, preset, inputKind, channel, group, noteOrCC, isCC
        case deviceID, deviceName, keyboardInput, oscAddress, relativeMode, relativeDirection
        case switchMode, choiceMode
    }

    var isOSC: Bool {
        inputKind == .osc
    }

    /// Whether both take the same MIDI note or CC from the same device scope.
    func hasSameMIDIInput(as other: MIDIMap) -> Bool {
        isMIDI && other.isMIDI && noteOrCC == other.noteOrCC && isCC == other.isCC
            && channel == other.channel && group == other.group && deviceID == other.deviceID
    }

    var isKeyboard: Bool {
        !isOSC && (inputKind == .keyboard || keyboardInput != nil)
    }

    var isMIDI: Bool {
        !isOSC && !isKeyboard
    }

    var kind: MappingInputKind {
        if isOSC { return .osc }
        return isKeyboard ? .keyboard : .midi
    }

    /// Valid for its action or effect control, which includes effect controls
    /// this build has.
    var isValidForAction: Bool {
        guard target.isMappable else { return false }
        if isOSC {
            guard keyboardInput == nil, let oscAddress else { return false }
            return target.acceptsOSC && OSCAddress.isValidMappingAddress(oscAddress)
        }

        if isKeyboard {
            return oscAddress == nil
                && keyboardInput?.hasOnlySupportedModifiers == true
                && target.acceptsButtons
        }

        guard keyboardInput == nil,
              oscAddress == nil,
              channel <= 15 || channel == 255,
              group.map({ $0 <= 15 }) ?? true,
              noteOrCC <= 127 else { return false }
        if target.requiresRelativeMode {
            return isCC && relativeMode != nil && abs(Int(relativeDirection)) == 1
        }
        if action == nil, relativeMode != nil {
            return isCC && target.allowsRelativeMode && abs(Int(relativeDirection)) == 1
        }
        return target.acceptsButtons || isCC
    }

    init(
        action: MIDIAction,
        channel: UInt8,
        noteOrCC: UInt8,
        isCC: Bool,
        deviceID: Int32,
        deviceName: String,
        group: UInt8? = nil,
        relativeMode: MIDIRelativeMode? = nil,
        relativeDirection: Int8 = 1
    ) {
        self.init(
            target: .action(action), channel: channel, noteOrCC: noteOrCC, isCC: isCC,
            deviceID: deviceID, deviceName: deviceName, group: group,
            relativeMode: relativeMode, relativeDirection: relativeDirection
        )
    }

    init(action: MIDIAction, keyboardInput: KeyboardInput) {
        self.init(target: .action(action), keyboardInput: keyboardInput)
    }

    init(action: MIDIAction, oscAddress: String) {
        self.init(target: .action(action), oscAddress: oscAddress)
    }

    init(
        target: MappingTarget,
        channel: UInt8,
        noteOrCC: UInt8,
        isCC: Bool,
        deviceID: Int32,
        deviceName: String,
        group: UInt8? = nil,
        relativeMode: MIDIRelativeMode? = nil,
        relativeDirection: Int8 = 1
    ) {
        self.target = target
        self.inputKind = .midi
        self.channel = channel
        self.group = group
        self.noteOrCC = noteOrCC
        self.isCC = isCC
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.keyboardInput = nil
        self.oscAddress = nil
        self.relativeMode = relativeMode
        self.relativeDirection = relativeDirection
    }

    init(target: MappingTarget, keyboardInput: KeyboardInput) {
        self.target = target
        self.inputKind = .keyboard
        self.channel = 0
        self.group = nil
        self.noteOrCC = 0
        self.isCC = false
        self.deviceID = 0
        self.deviceName = "Keyboard"
        self.keyboardInput = keyboardInput
        self.oscAddress = nil
        self.relativeMode = nil
        self.relativeDirection = 1
    }

    init(target: MappingTarget, oscAddress: String) {
        self.target = target
        self.inputKind = .osc
        self.channel = 0
        self.group = nil
        self.noteOrCC = 0
        self.isCC = false
        self.deviceID = 0
        self.deviceName = "OSC"
        self.keyboardInput = nil
        self.oscAddress = oscAddress
        self.relativeMode = nil
        self.relativeDirection = 1
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.action) {
            target = .action(try container.decode(MIDIAction.self, forKey: .action))
        } else if container.contains(.preset) {
            target = .preset(try container.decode(FXPresetTarget.self, forKey: .preset))
        } else {
            target = .effect(try container.decode(FXMappingTarget.self, forKey: .effect))
        }
        inputKind = try container.decodeIfPresent(MappingInputKind.self, forKey: .inputKind)
        channel = try container.decode(UInt8.self, forKey: .channel)
        group = try container.decodeIfPresent(UInt8.self, forKey: .group)
        noteOrCC = try container.decode(UInt8.self, forKey: .noteOrCC)
        isCC = try container.decode(Bool.self, forKey: .isCC)
        // Early development builds predated device-scoped mappings. Preserve
        // those entries as wildcard mappings instead of discarding the blob.
        deviceID = try container.decodeIfPresent(Int32.self, forKey: .deviceID) ?? 0
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName) ?? "Unknown"
        keyboardInput = try container.decodeIfPresent(KeyboardInput.self, forKey: .keyboardInput)
        oscAddress = try container.decodeIfPresent(String.self, forKey: .oscAddress)
        relativeMode = try container.decodeIfPresent(MIDIRelativeMode.self, forKey: .relativeMode)
        relativeDirection = try container.decodeIfPresent(Int8.self, forKey: .relativeDirection) ?? 1
        switchMode = try container.decodeIfPresent(FXSwitchMode.self, forKey: .switchMode) ?? .toggle
        choiceMode = try container.decodeIfPresent(FXChoiceMode.self, forKey: .choiceMode) ?? .position
    }

    /// Action mappings keep the format that builds before effect mappings read.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch target {
        case .action(let action): try container.encode(action, forKey: .action)
        case .effect(let effect): try container.encode(effect, forKey: .effect)
        case .preset(let preset): try container.encode(preset, forKey: .preset)
        }
        try container.encodeIfPresent(inputKind, forKey: .inputKind)
        try container.encode(channel, forKey: .channel)
        try container.encodeIfPresent(group, forKey: .group)
        try container.encode(noteOrCC, forKey: .noteOrCC)
        try container.encode(isCC, forKey: .isCC)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(deviceName, forKey: .deviceName)
        try container.encodeIfPresent(keyboardInput, forKey: .keyboardInput)
        try container.encodeIfPresent(oscAddress, forKey: .oscAddress)
        try container.encodeIfPresent(relativeMode, forKey: .relativeMode)
        try container.encode(relativeDirection, forKey: .relativeDirection)
        if effect != nil, switchMode != .toggle {
            try container.encode(switchMode, forKey: .switchMode)
        }
        if effect != nil, choiceMode != .position {
            try container.encode(choiceMode, forKey: .choiceMode)
        }
    }

    /// A dropdown mapping in Step mode: CC and OSC values are button presses.
    var stepsThroughChoices: Bool {
        guard choiceMode == .step, case .choice? = effect?.role else { return false }
        return true
    }

    var displayString: String {
        switch kind {
        case .osc:
            return "OSC \(inputDisplayString)"
        case .keyboard:
            return inputDisplayString
        case .midi:
            return "\(inputDisplayString) — \(deviceDisplayName)"
        }
    }

    var inputDisplayString: String {
        guard !isOSC else {
            return oscAddress ?? "/"
        }
        guard !isKeyboard else {
            return keyboardInput?.displayString ?? "Key"
        }

        let type = isCC ? "CC" : "Note"
        let ch = channel == 255 ? "Any" : "Ch\(channel + 1)"
        let groupText = group.map { "G\($0 + 1), " } ?? ""
        let modeText = target.allowsRelativeMode
            ? relativeMode.map { " [\($0.displayName)]" } ?? ""
            : ""
        return "\(type) \(noteOrCC) (\(groupText)\(ch))\(modeText)"
    }

    var deviceDisplayName: String {
        deviceID == Self.allDevicesID ? Self.allDevicesName : deviceName
    }

    func relativeDelta(for value: UInt8, previousValue: UInt8? = nil) -> Int? {
        guard target.allowsRelativeMode, isCC, let relativeMode else { return nil }
        let rawDelta: Int
        switch relativeMode {
        case .absolute:
            guard let previousValue else { return nil }
            rawDelta = MIDIRelativeMode.wrappedDifference(from: previousValue, to: value)
        case .binaryOffset, .twosComplement, .signedBit, .centeredVelocity:
            rawDelta = relativeMode.delta(for: value)
        }
        return rawDelta * Int(relativeDirection)
    }

    func conflicts(with other: MIDIMap) -> Bool {
        switch (kind, other.kind) {
        case (.keyboard, .keyboard):
            guard let lhs = keyboardInput, let rhs = other.keyboardInput else { return false }
            return lhs.matches(rhs)
        case (.osc, .osc):
            // OSC addresses are case-sensitive.
            guard let lhs = oscAddress, let rhs = other.oscAddress else { return false }
            return lhs == rhs
        case (.midi, .midi):
            return isCC == other.isCC
                && noteOrCC == other.noteOrCC
                && Self.groupsOverlap(group, other.group)
                && Self.channelsOverlap(channel, other.channel)
                && Self.devicesOverlap(deviceID, other.deviceID)
        default:
            return false
        }
    }

    private static func channelsOverlap(_ lhs: UInt8, _ rhs: UInt8) -> Bool {
        lhs == 255 || rhs == 255 || lhs == rhs
    }

    private static func groupsOverlap(_ lhs: UInt8?, _ rhs: UInt8?) -> Bool {
        lhs == nil || rhs == nil || lhs == rhs
    }

    private static func devicesOverlap(_ lhs: Int32, _ rhs: Int32) -> Bool {
        lhs == 0 || rhs == 0 || lhs == rhs
    }
}

/// Persistent store for input mappings, keyed by deck number (0 = playlist).
/// The Effects window is one more mapping surface, `effectsDeck`, whose store
/// holds effect mappings instead of actions.
final class MIDIMappingStore: ObservableObject {
    static let masterDeck = 5
    static let browserDeck = 6
    static let effectsDeck = 7
    static let clockDeck = 8
    static let timecodeDeck = 9
    static let cueListDeck = 10

    /// Per-deck stores (deck 0=playlist, 1-4=decks, 5=master output, 6=web browser, 7=effects,
    /// 8=BPM Clock, 9=Timecode, 10=Cue List, 101-108=mini decks)
    static let shared: [Int: MIDIMappingStore] = {
        var stores: [Int: MIDIMappingStore] = [:]
        stores[0] = MIDIMappingStore(deck: 0) // Playlist
        for i in 1...4 { stores[i] = MIDIMappingStore(deck: i) }
        stores[masterDeck] = MIDIMappingStore(deck: masterDeck)
        stores[browserDeck] = MIDIMappingStore(deck: browserDeck)
        stores[effectsDeck] = MIDIMappingStore(deck: effectsDeck)
        stores[clockDeck] = MIDIMappingStore(deck: clockDeck)
        stores[timecodeDeck] = MIDIMappingStore(deck: timecodeDeck)
        stores[cueListDeck] = MIDIMappingStore(deck: cueListDeck)
        for i in MiniDeckNumbers.all { stores[i] = MIDIMappingStore(deck: i) }
        deduplicateMappings(in: stores)
        return stores
    }()

    static var master: MIDIMappingStore { shared[masterDeck]! }
    static var browser: MIDIMappingStore { shared[browserDeck]! }
    static var effects: MIDIMappingStore { shared[effectsDeck]! }
    static var clock: MIDIMappingStore { shared[clockDeck]! }
    static var timecode: MIDIMappingStore { shared[timecodeDeck]! }
    static var cueList: MIDIMappingStore { shared[cueListDeck]! }

    static func forDeck(_ deck: Int) -> MIDIMappingStore {
        guard let store = shared[deck] ?? shared[1] else {
            fatalError("MIDIMappingStore.shared not initialized")
        }
        return store
    }

    static var playlist: MIDIMappingStore { shared[0]! }

    /// Make one deck the sole mapping-mode owner. Mapping mode itself is UI
    /// state, so stale pending selections in other persistent stores must not
    /// keep capturing input after the user moves to another window.
    static func prepareForMapping(onDeck deck: Int) {
        for (otherDeck, store) in shared where otherDeck != deck {
            store.clearPendingTargets()
            store.isMappingMode = false
        }
    }

    static func isWaitingForMappingInput(onDeck deck: Int) -> Bool {
        guard let store = shared[deck] else { return false }
        return store.isMappingMode
            && (store.pendingAction != nil || store.pendingEffect != nil || store.pendingPreset != nil)
    }

    /// A learned mapping on an address takes it over from the fixed effect addresses.
    static func hasLearnedOSCAddress(_ address: String) -> Bool {
        shared.values.contains { $0.oscAddresses.contains(address) }
    }

    let deck: Int

    @Published var mappings: [MIDIAction: [MIDIMap]] = [:] {
        didSet {
            indexOSCAddresses()
            guard !isLoading else { return }
            save()
        }
    }

    /// Only the Effects store has these, one mapping per input kind and control.
    @Published var effectMappings: [FXMappingTarget: [MIDIMap]] = [:] {
        didSet {
            indexEffectMappings()
            indexOSCAddresses()
            guard !isLoading else { return }
            saveEffects()
        }
    }

    /// Inputs that load presets, also only in the Effects store.
    @Published var presetMappings: [FXPresetTarget: [MIDIMap]] = [:] {
        didSet {
            indexEffectMappings()
            indexOSCAddresses()
            guard !isLoading else { return }
            saveEffects()
        }
    }

    /// True when in mapping mode (waiting for MIDI, OSC, or keyboard input to assign)
    @Published var isMappingMode = false
    /// The action currently waiting for input assignment
    @Published var pendingAction: MIDIAction?
    /// The effect control waiting for input, in the Effects store.
    @Published var pendingEffect: FXMappingTarget?
    /// The preset load waiting for input, in the Effects store.
    @Published var pendingPreset: FXPresetTarget?
    /// Device scope applied to the next MIDI assignments. This is session-only
    /// UI state; every deck starts in the safe, device-agnostic mode.
    @Published private(set) var mappingTargetDeviceID = MIDIMap.allDevicesID
    @Published private(set) var mappingTargetDeviceName = MIDIMap.allDevicesName

    private var storageKey: String { "MIDIMappings_deck\(deck)" }
    /// OSC assignments live under their own key so that builds without OSC
    /// support can still decode the MIDI and keyboard assignments.
    private var oscStorageKey: String { "OSCMappings_deck\(deck)" }
    /// Effect mappings of every input kind. Builds before them never read this
    /// key, so they keep decoding the action keys above.
    static let effectStorageKey = "FXMappings"
    private var isLoading = false
    /// Set while the stored OSC blob cannot be decoded, for example after a
    /// downgrade. It is kept until there are OSC assignments to replace it.
    private var preservesUnreadableOSCStorage = false
    /// Stored effect records this build cannot use, such as a later build's
    /// preset mappings or effects. They are written back unchanged.
    private var unreadableEffectRecords: [Any] = []
    /// Set while the effect blob is not a JSON array, until mappings replace it.
    private var preservesUnreadableEffectStorage = false

    private struct MIDIInputKey: Hashable {
        let isCC: Bool
        let number: UInt8
    }
    /// Effect lookups for every incoming message, rebuilt when mappings change.
    private var effectMIDIIndex: [MIDIInputKey: [MIDIMap]] = [:]
    private var effectOSCIndex: [String: MIDIMap] = [:]
    private var effectKeyboardMaps: [MIDIMap] = []
    private var oscAddresses = Set<String>()

    private init(deck: Int) {
        self.deck = deck
        load()
    }

    func mappings(for action: MIDIAction) -> [MIDIMap] {
        sortedMappings(mappings[action] ?? [])
    }

    func midiMapping(for action: MIDIAction) -> MIDIMap? {
        mappings(for: action).first { $0.isMIDI }
    }

    func oscMapping(for action: MIDIAction) -> MIDIMap? {
        mappings(for: action).first { $0.isOSC }
    }

    func hasMapping(for action: MIDIAction) -> Bool {
        !(mappings[action] ?? []).isEmpty
    }

    func displayString(for action: MIDIAction) -> String? {
        let maps = mappings(for: action)
        guard !maps.isEmpty else { return nil }
        return maps.map(\.displayString).joined(separator: " / ")
    }

    /// Nothing waits for input any more.
    func clearPendingTargets() {
        pendingAction = nil
        pendingEffect = nil
        pendingPreset = nil
    }

    func mappings(for effect: FXMappingTarget) -> [MIDIMap] {
        sortedMappings(effectMappings[effect] ?? [])
    }

    func hasMapping(for effect: FXMappingTarget) -> Bool {
        !(effectMappings[effect] ?? []).isEmpty
    }

    func displayString(for effect: FXMappingTarget) -> String? {
        let maps = mappings(for: effect)
        guard !maps.isEmpty else { return nil }
        return maps.map(\.displayString).joined(separator: " / ")
    }

    /// Every effect mapping, in the Effects window's order.
    var sortedEffectMappings: [MIDIMap] {
        effectMappings.keys.sorted().flatMap { mappings(for: $0) }
    }

    func mappings(for preset: FXPresetTarget) -> [MIDIMap] {
        sortedMappings(presetMappings[preset] ?? [])
    }

    func hasMapping(for preset: FXPresetTarget) -> Bool {
        !(presetMappings[preset] ?? []).isEmpty
    }

    private var sortedPresetMappings: [MIDIMap] {
        presetMappings.keys.sorted().flatMap { mappings(for: $0) }
    }

    /// Stores a learned or edited mapping. Any other mapping with the same
    /// input, on any deck or effect, is removed: one input drives one target,
    /// and the last one learned wins.
    @discardableResult
    func setMapping(_ map: MIDIMap) -> Bool {
        guard canStore(map) else { return false }
        Self.removeConflictingMappings(with: map)
        switch map.target {
        case .action:
            var nextMappings = mappings
            upsert(map, into: &nextMappings)
            mappings = nextMappings
        case .effect:
            var nextMappings = effectMappings
            upsert(map, into: &nextMappings)
            effectMappings = nextMappings
        case .preset:
            var nextMappings = presetMappings
            upsert(map, into: &nextMappings)
            presetMappings = nextMappings
        }
        return true
    }

    func removeMapping(for action: MIDIAction, kind: MappingInputKind) {
        var actionMappings = mappings[action] ?? []
        actionMappings.removeAll { $0.kind == kind }
        if actionMappings.isEmpty {
            mappings.removeValue(forKey: action)
        } else {
            mappings[action] = sortedMappings(actionMappings)
        }
    }

    func removeMapping(for effect: FXMappingTarget, kind: MappingInputKind) {
        var maps = effectMappings[effect] ?? []
        maps.removeAll { $0.kind == kind }
        if maps.isEmpty {
            effectMappings.removeValue(forKey: effect)
        } else {
            effectMappings[effect] = sortedMappings(maps)
        }
    }

    func removeMapping(for preset: FXPresetTarget, kind: MappingInputKind) {
        var maps = presetMappings[preset] ?? []
        maps.removeAll { $0.kind == kind }
        presetMappings[preset] = maps.isEmpty ? nil : sortedMappings(maps)
    }

    /// Removes every input that loads a deleted preset, in any scope. Returns how many.
    @discardableResult
    func removePresetMappings(_ id: UUID) -> Int {
        let removed = presetMappings.filter { $0.key.id == id }
        guard !removed.isEmpty else { return 0 }
        presetMappings = presetMappings.filter { $0.key.id != id }
        return removed.values.reduce(0) { $0 + $1.count }
    }

    /// How many inputs load the preset, in any scope.
    func presetMappingCount(_ id: UUID) -> Int {
        presetMappings.reduce(0) { $0 + ($1.key.id == id ? $1.value.count : 0) }
    }

    func setMappingTargetDevice(deviceID: Int32, deviceName: String) {
        mappingTargetDeviceID = deviceID
        mappingTargetDeviceName = deviceID == MIDIMap.allDevicesID
            ? MIDIMap.allDevicesName
            : deviceName
    }

    @discardableResult
    func setDevice(
        for action: MIDIAction,
        deviceID: Int32,
        deviceName: String
    ) -> Bool {
        guard var map = midiMapping(for: action) else { return false }
        map.deviceID = deviceID
        map.deviceName = deviceID == MIDIMap.allDevicesID
            ? MIDIMap.allDevicesName
            : deviceName
        return setMapping(map)
    }

    private func sortedMappings(_ maps: [MIDIMap]) -> [MIDIMap] {
        maps.sorted { lhs, rhs in
            guard lhs.kind == rhs.kind else {
                return lhs.kind.sortRank < rhs.kind.sortRank
            }
            return lhs.displayString < rhs.displayString
        }
    }

    /// Effect and preset mappings belong to the Effects store and actions to the others.
    private func canStore(_ map: MIDIMap) -> Bool {
        map.isValidForAction && (map.action == nil) == (deck == Self.effectsDeck)
    }

    private static func removeConflictingMappings(with map: MIDIMap) {
        for store in shared.values {
            store.removeConflictingMappings(with: map)
        }
    }

    /// Lower deck numbers win, and the effects store comes last, after the mini decks' too, so
    /// actions keep an input over an effect.
    private static func deduplicateMappings(in stores: [Int: MIDIMappingStore]) {
        var claimedMaps: [MIDIMap] = []
        let order = { (deck: Int) in deck == effectsDeck ? Int.max : deck }
        for deck in stores.keys.sorted(by: { order($0) < order($1) }) {
            guard let store = stores[deck] else { continue }
            store.removeDuplicateMappings(claimedBy: &claimedMaps)
        }
    }

    private func removeConflictingMappings(with map: MIDIMap) {
        if let next = Self.removing(map, from: mappings) { mappings = next }
        if let next = Self.removing(map, from: effectMappings) { effectMappings = next }
        if let next = Self.removing(map, from: presetMappings) { presetMappings = next }
    }

    /// The table without mappings that conflict with `map`, or nil if none do.
    private static func removing<Key>(_ map: MIDIMap, from table: [Key: [MIDIMap]]) -> [Key: [MIDIMap]]? {
        var nextMappings = table
        var changed = false
        for (key, maps) in table {
            let filteredMaps = maps.filter { !$0.conflicts(with: map) }
            if filteredMaps.count != maps.count {
                changed = true
                nextMappings[key] = filteredMaps.isEmpty ? nil : filteredMaps
            }
        }
        return changed ? nextMappings : nil
    }

    private func removeDuplicateMappings(claimedBy claimedMaps: inout [MIDIMap]) {
        var nextMappings: [MIDIAction: [MIDIMap]] = [:]
        var changed = false

        for action in MIDIAction.allCases {
            let maps = mappings(for: action)
            guard !maps.isEmpty else { continue }

            var keptMaps: [MIDIMap] = []
            for map in maps {
                guard canStore(map) else {
                    changed = true
                    continue
                }

                if claimedMaps.contains(where: { $0.conflicts(with: map) }) {
                    changed = true
                    continue
                }

                keptMaps.append(map)
                claimedMaps.append(map)
            }

            if !keptMaps.isEmpty {
                nextMappings[action] = keptMaps
            }
        }

        if changed {
            mappings = nextMappings
        }

        var nextEffects: [FXMappingTarget: [MIDIMap]] = [:]
        var effectsChanged = false
        for effect in effectMappings.keys.sorted() {
            let kept = mappings(for: effect).filter { map in
                guard !claimedMaps.contains(where: { $0.conflicts(with: map) }) else { return false }
                claimedMaps.append(map)
                return true
            }
            effectsChanged = effectsChanged || kept.count != effectMappings[effect]?.count
            if !kept.isEmpty { nextEffects[effect] = kept }
        }
        if effectsChanged {
            effectMappings = nextEffects
        }

        var nextPresets: [FXPresetTarget: [MIDIMap]] = [:]
        var presetsChanged = false
        for preset in presetMappings.keys.sorted() {
            let kept = mappings(for: preset).filter { map in
                guard !claimedMaps.contains(where: { $0.conflicts(with: map) }) else { return false }
                claimedMaps.append(map)
                return true
            }
            presetsChanged = presetsChanged || kept.count != presetMappings[preset]?.count
            if !kept.isEmpty { nextPresets[preset] = kept }
        }
        if presetsChanged {
            presetMappings = nextPresets
        }
    }

    private func upsert(_ map: MIDIMap, into table: inout [MIDIAction: [MIDIMap]]) {
        guard let action = map.action else { return }
        var actionMappings = table[action] ?? []
        actionMappings.removeAll { $0.kind == map.kind }
        actionMappings.append(map)
        table[action] = sortedMappings(actionMappings)
    }

    private func upsert(_ map: MIDIMap, into table: inout [FXMappingTarget: [MIDIMap]]) {
        guard let effect = map.effect else { return }
        var maps = table[effect] ?? []
        maps.removeAll { $0.kind == map.kind }
        maps.append(map)
        table[effect] = sortedMappings(maps)
    }

    private func upsert(_ map: MIDIMap, into table: inout [FXPresetTarget: [MIDIMap]]) {
        guard let preset = map.preset else { return }
        var maps = table[preset] ?? []
        maps.removeAll { $0.kind == map.kind }
        maps.append(map)
        table[preset] = sortedMappings(maps)
    }

    /// Find the action mapped to a given MIDI message from a specific device.
    func action(forMessage msg: MIDIMessageWithSource) -> MIDIAction? {
        let statusType = msg.status & 0xF0
        let channel = msg.status & 0x0F
        let isNoteOn = statusType == 0x90 && msg.data2 > 0
        let isCC = statusType == 0xB0

        for map in mappings.values.flatMap({ $0 }) {
            guard map.isMIDI, let action = map.action else { continue }
            guard !action.requiresMIDICC || map.isCC else { continue }
            guard map.deviceID == 0 || map.deviceID == msg.sourceID else { continue }
            guard map.group == nil || map.group == msg.group else { continue }
            if map.isCC && isCC && map.noteOrCC == msg.data1 {
                if map.channel == 255 || map.channel == channel { return action }
            }
            if !map.isCC && isNoteOn && map.noteOrCC == msg.data1 {
                if map.channel == 255 || map.channel == channel { return action }
            }
        }
        return nil
    }

    /// Find the action mapped to an exact OSC address.
    func action(forOSCAddress address: String) -> MIDIAction? {
        for map in mappings.values.flatMap({ $0 }) {
            guard map.isOSC, let action = map.action, action.acceptsOSC else { continue }
            if map.oscAddress == address { return action }
        }
        return nil
    }

    /// Find the action mapped to a keyboard shortcut.
    func action(forKeyboardInput input: KeyboardInput) -> MIDIAction? {
        for map in mappings.values.flatMap({ $0 }) {
            guard let action = map.action, !action.requiresMIDICC else { continue }
            guard let keyboardInput = map.keyboardInput else { continue }
            if keyboardInput.matches(input) { return action }
        }
        return nil
    }

    /// The effect mapping for a CC or note-on message. Knobs send hundreds of
    /// messages a second, so this reads an index and allocates nothing.
    func effectMapping(forMessage msg: MIDIMessageWithSource) -> MIDIMap? {
        guard !effectMIDIIndex.isEmpty else { return nil }
        let statusType = msg.status & 0xF0
        let isCC = statusType == 0xB0
        guard isCC || (statusType == 0x90 && msg.data2 > 0) else { return nil }
        guard let maps = effectMIDIIndex[MIDIInputKey(isCC: isCC, number: msg.data1)] else { return nil }
        let channel = msg.status & 0x0F
        for map in maps {
            guard map.deviceID == 0 || map.deviceID == msg.sourceID,
                  map.group == nil || map.group == msg.group,
                  map.channel == 255 || map.channel == channel else { continue }
            return map
        }
        return nil
    }

    func effectMapping(forOSCAddress address: String) -> MIDIMap? {
        effectOSCIndex.isEmpty ? nil : effectOSCIndex[address]
    }

    func effectMapping(forKeyboardInput input: KeyboardInput) -> MIDIMap? {
        effectKeyboardMaps.first { $0.keyboardInput?.matches(input) == true }
    }

    private func indexEffectMappings() {
        effectMIDIIndex.removeAll()
        effectOSCIndex.removeAll()
        effectKeyboardMaps.removeAll()
        for maps in Array(effectMappings.values) + Array(presetMappings.values) {
            for map in maps {
                switch map.kind {
                case .midi: effectMIDIIndex[MIDIInputKey(isCC: map.isCC, number: map.noteOrCC), default: []].append(map)
                case .osc: map.oscAddress.map { effectOSCIndex[$0] = map }
                case .keyboard: effectKeyboardMaps.append(map)
                }
            }
        }
    }

    private func indexOSCAddresses() {
        oscAddresses = Set(mappings.values.joined().compactMap(\.oscAddress))
            .union(effectMappings.values.joined().compactMap(\.oscAddress))
            .union(presetMappings.values.joined().compactMap(\.oscAddress))
    }

    // MARK: - Layout presets

    /// Every store's mappings by store number, as a layout preset keeps them. Stores without any
    /// are left out.
    static func allMappings() -> [Int: [MIDIMap]] {
        shared.compactMapValues { store in
            let maps = MIDIAction.allCases.flatMap { store.mappings(for: $0) }
                + store.sortedEffectMappings + store.sortedPresetMappings
            return maps.isEmpty ? nil : maps
        }
    }

    /// Replaces every store's mappings with `maps` (a layout preset's), after ending mapping
    /// mode everywhere. A store missing from `maps` ends up with none. Inputs that load an effect
    /// preset that is gone (`hasPreset` false) are left out, as deleting the preset would have.
    static func replaceAllMappings(with maps: [Int: [MIDIMap]], hasPreset: (UUID) -> Bool) {
        for store in shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
        }
        for (deck, store) in shared {
            store.replaceMappings(with: maps[deck] ?? [], hasPreset: hasPreset)
        }
        // One input drives one target, as when mappings load at launch.
        deduplicateMappings(in: shared)
    }

    private func replaceMappings(with maps: [MIDIMap], hasPreset: (UUID) -> Bool) {
        var actions: [MIDIAction: [MIDIMap]] = [:]
        var effects: [FXMappingTarget: [MIDIMap]] = [:]
        var presets: [FXPresetTarget: [MIDIMap]] = [:]
        for map in maps where canStore(map) {
            switch map.target {
            case .action: upsert(map, into: &actions)
            case .effect: upsert(map, into: &effects)
            case .preset(let preset): if hasPreset(preset.id) { upsert(map, into: &presets) }
            }
        }
        if deck == Self.effectsDeck {
            effectMappings = effects
            presetMappings = presets
        } else {
            mappings = actions
        }
    }

    // MARK: - Persistence

    private func save() {
        // The Effects store has no actions; never create action keys for it.
        guard deck != Self.effectsDeck else { return }
        do {
            let currentMaps = MIDIAction.allCases.flatMap { mappings(for: $0) }
            let oscMaps = currentMaps.filter(\.isOSC)
            let data = try JSONEncoder().encode(currentMaps.filter { !$0.isOSC })
            UserDefaults.standard.set(data, forKey: storageKey)
            if oscMaps.isEmpty {
                if !preservesUnreadableOSCStorage {
                    UserDefaults.standard.removeObject(forKey: oscStorageKey)
                }
            } else {
                UserDefaults.standard.set(try JSONEncoder().encode(oscMaps), forKey: oscStorageKey)
                preservesUnreadableOSCStorage = false
            }
        } catch {
            print("[MIDI] Failed to save mappings for deck \(deck): \(error)")
        }
    }

    private func saveEffects() {
        guard deck == Self.effectsDeck else { return }
        let key = Self.effectStorageKey
        do {
            let maps = sortedEffectMappings + sortedPresetMappings
            if maps.isEmpty && unreadableEffectRecords.isEmpty {
                if !preservesUnreadableEffectStorage { UserDefaults.standard.removeObject(forKey: key) }
                return
            }
            let records = try JSONSerialization.jsonObject(with: JSONEncoder().encode(maps)) as? [Any] ?? []
            let data = try JSONSerialization.data(withJSONObject: records + unreadableEffectRecords)
            UserDefaults.standard.set(data, forKey: key)
            preservesUnreadableEffectStorage = false
        } catch {
            print("[MIDI] Failed to save effect mappings: \(error)")
        }
    }

    private func load() {
        if deck == Self.effectsDeck {
            loadEffects()
            return
        }
        let storedMaps = [storageKey, oscStorageKey].map(decodeStoredMaps(forKey:))
        let decodedMaps = storedMaps.compactMap { $0 }.flatMap { $0 }
        preservesUnreadableOSCStorage = storedMaps[1] == nil
        // Load-time cleanup never rewrites storage while a blob is unreadable.
        let canRewriteStorage = !storedMaps.contains { $0 == nil }
        guard !decodedMaps.isEmpty else { return }

        var loadedMappings: [MIDIAction: [MIDIMap]] = [:]
        var cleanedInvalidMappings = false
        for map in decodedMaps {
            guard canStore(map), let action = map.action else {
                cleanedInvalidMappings = true
                continue
            }
            if loadedMappings[action]?.contains(where: { $0.kind == map.kind }) == true {
                cleanedInvalidMappings = true
            }
            upsert(map, into: &loadedMappings)
        }

        isLoading = true
        mappings = loadedMappings
        isLoading = false

        if cleanedInvalidMappings && canRewriteStorage {
            save()
        }
    }

    /// Records are read one by one. One this build cannot use is kept as it was
    /// stored, instead of failing the whole list.
    private func loadEffects() {
        unreadableEffectRecords = []
        preservesUnreadableEffectStorage = false
        var loaded: [FXMappingTarget: [MIDIMap]] = [:]
        var loadedPresets: [FXPresetTarget: [MIDIMap]] = [:]
        var cleaned = false
        if let data = UserDefaults.standard.data(forKey: Self.effectStorageKey) {
            guard let records = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                print("[MIDI] Failed to load \(Self.effectStorageKey)")
                preservesUnreadableEffectStorage = true
                isLoading = true
                effectMappings = [:]
                presetMappings = [:]
                isLoading = false
                return
            }
            for record in records {
                guard JSONSerialization.isValidJSONObject(record),
                      let recordData = try? JSONSerialization.data(withJSONObject: record),
                      let map = try? JSONDecoder().decode(MIDIMap.self, from: recordData),
                      map.action == nil, canStore(map) else {
                    unreadableEffectRecords.append(record)
                    continue
                }
                if let preset = map.preset {
                    if loadedPresets[preset]?.contains(where: { $0.kind == map.kind }) == true { cleaned = true }
                    upsert(map, into: &loadedPresets)
                    continue
                }
                guard let effect = map.effect else { continue }
                if loaded[effect]?.contains(where: { $0.kind == map.kind }) == true { cleaned = true }
                upsert(map, into: &loaded)
            }
        }
        isLoading = true
        effectMappings = loaded
        presetMappings = loadedPresets
        isLoading = false
        if cleaned { saveEffects() }
    }

    #if DEBUG || VJDECK_TESTING
    func reloadForTesting() {
        load()
    }
    #endif

    /// Returns nil when stored data exists but cannot be decoded.
    private func decodeStoredMaps(forKey key: String) -> [MIDIMap]? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        do {
            return try JSONDecoder().decode([MIDIMap].self, from: data)
        } catch {
            print("[MIDI] Failed to load \(key): \(error)")
            return nil
        }
    }
}
