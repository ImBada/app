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
    // Dual Deck: BEAT SYNC for whichever deck is on that side
    case beatSyncA = "Beat Sync A"
    case beatSyncB = "Beat Sync B"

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

    /// Position in `allCases`.
    fileprivate var order: Int { Self.orders[self] ?? Self.allCases.count }
    private static let orders = Dictionary(uniqueKeysWithValues: zip(allCases, 0...))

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
        case dualDeck = "Dual Deck"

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
            case .cueList: return [.cueArmed, .cueGo, .restart]
            // What only the Dual Deck window has. The rest of it is its decks' and Master Output's.
            case .dualDeck: return [.beatSyncA, .beatSyncB]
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
/// effect control, loading an effect preset, a Dashboard control, or a place in the
/// Clips window. Learning, conflicts and storage work the same for all.
enum MappingTarget: Hashable {
    case action(MIDIAction)
    case effect(FXMappingTarget)
    /// A button that loads a preset into a deck's or Master's chain.
    case preset(FXPresetTarget)
    /// A knob, fader or button of the Dashboard (#132).
    case dashboard(DashboardMappingTarget)
    /// A clip's place, a column, a tab or a deck in the Clips window.
    case clip(ClipMappingTarget)

    var action: MIDIAction? {
        if case .action(let action) = self { return action }
        return nil
    }
    var effect: FXMappingTarget? {
        if case .effect(let effect) = self { return effect }
        return nil
    }
    var preset: FXPresetTarget? {
        if case .preset(let preset) = self { return preset }
        return nil
    }
    var dashboard: DashboardMappingTarget? {
        if case .dashboard(let control) = self { return control }
        return nil
    }
    var clip: ClipMappingTarget? {
        if case .clip(let clip) = self { return clip }
        return nil
    }

    var id: String {
        switch self {
        case .action(let action): return action.rawValue
        case .effect(let effect): return "fx:" + effect.oscAddress
        case .preset(let preset): return "fx-preset:\(preset.scope.path)/\(preset.id.uuidString)"
        case .dashboard(let control): return "dashboard:\(control.id.uuidString)"
        case .clip(let clip): return "clip:\(clip.rawValue)"
        }
    }

    var title: String {
        switch self {
        case .action(let action): return action.rawValue
        case .effect(let effect): return effect.title
        case .preset(let preset): return preset.title
        case .dashboard(let control): return control.title
        case .clip(let clip): return "Clips · \(clip.name)"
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
        case .preset, .clip: return false
        case .dashboard(let control): return !control.isButton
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
        case .preset, .clip: return true
        case .dashboard(let control): return control.isButton
        }
    }

    var acceptsOSC: Bool {
        switch self {
        case .action(let action): return action.acceptsOSC
        case .effect: return isMappable
        case .preset, .dashboard, .clip: return true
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
        case .preset, .clip: return false
        case .dashboard(let control): return !control.isButton
        }
    }

    /// Jog wheels learn a calibrated relative encoding.
    var requiresRelativeMode: Bool {
        if case .action(let action) = self { return action.isRelative }
        return false
    }

    /// Jog wheels, and effect sliders and Dashboard knobs whose CC is set to an encoder format in
    /// Settings.
    var allowsRelativeMode: Bool {
        switch self {
        case .action(let action): return action.isRelative
        case .effect(let effect):
            if case .range = effect.role { return true }
            return false
        case .preset, .clip: return false
        case .dashboard(let control): return !control.isButton
        }
    }
}

/// The order mappings are stored in, and claim their inputs in at launch: actions in
/// `MIDIAction` order, then effects, then presets. The Dashboard's and the Clips window's have lists
/// of their own.
extension MappingTarget: Comparable {
    static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.action(let lhs), .action(let rhs)): return lhs.order < rhs.order
        case (.effect(let lhs), .effect(let rhs)): return lhs < rhs
        case (.preset(let lhs), .preset(let rhs)): return lhs < rhs
        case (.dashboard(let lhs), .dashboard(let rhs)): return lhs < rhs
        case (.clip(let lhs), .clip(let rhs)): return lhs < rhs
        default: return lhs.kindOrder < rhs.kindOrder
        }
    }

    private var kindOrder: Int {
        switch self {
        case .action: return 0
        case .effect: return 1
        case .preset: return 2
        case .dashboard: return 3
        case .clip: return 4
        }
    }
}

/// A single input → action, effect or Dashboard mapping.
struct MIDIMap: Codable, Identifiable {
    static let allDevicesID: Int32 = 0
    static let allDevicesName = "All"

    var id: String { "\(target.id)-\(kind.rawValue)" }
    private(set) var target: MappingTarget
    var action: MIDIAction? { target.action }
    var effect: FXMappingTarget? { target.effect }
    var preset: FXPresetTarget? { target.preset }
    var dashboard: DashboardMappingTarget? { target.dashboard }
    var clip: ClipMappingTarget? { target.clip }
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
        case action, effect, preset, dashboard, clip, inputKind, channel, group, noteOrCC, isCC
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
        } else if container.contains(.dashboard) {
            target = .dashboard(try container.decode(DashboardMappingTarget.self, forKey: .dashboard))
        } else if container.contains(.clip) {
            target = .clip(try container.decode(ClipMappingTarget.self, forKey: .clip))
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
        case .dashboard(let control): try container.encode(control, forKey: .dashboard)
        case .clip(let clip): try container.encode(clip, forKey: .clip)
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
        if let clip, let other = other.clip, clip.canShareInput(with: other) { return false }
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

/// Persistent store for input mappings, keyed by deck number. The windows with mappings of their
/// own have numbers too (`MappingSurface`).
/// The Effects window is one more mapping surface, `effectsDeck`, whose store
/// holds effect and preset mappings instead of actions. So is each of the Dashboard's profiles, with
/// mappings to its own controls.
final class MIDIMappingStore: ObservableObject {
    static let masterDeck = 5
    static let browserDeck = 6
    static let effectsDeck = 7
    static let clockDeck = 8
    static let timecodeDeck = 9
    static let cueListDeck = 10
    /// The Dashboard's first profile. Those added after it count on from `addedDashboards` (#334).
    static let dashboardDeck = 11
    static let dualDeckDeck = 12
    /// The first Clips. Those added after it count on from `addedClips`.
    static let clipsDeck = 13
    static let addedDashboards = 201...1000
    static let addedClips = 1001...

    static func isDashboard(_ number: Int) -> Bool { number == dashboardDeck || addedDashboards ~= number }
    static func isClips(_ number: Int) -> Bool { number == clipsDeck || addedClips ~= number }

    /// One store per deck (1-4), mini deck (101-108) and mapping surface (the rest), and one per
    /// profile of the Dashboard and per Clips once that is there (`addProfiles`).
    static private(set) var shared: [Int: MIDIMappingStore] = {
        var stores: [Int: MIDIMappingStore] = [:]
        for i in Array(1...4) + MappingSurface.all.map(\.id) + Array(MiniDeckNumbers.all) {
            stores[i] = MIDIMappingStore(deck: i)
        }
        deduplicateMappings(in: stores)
        return stores
    }()

    static var master: MIDIMappingStore { shared[masterDeck]! }
    static var browser: MIDIMappingStore { shared[browserDeck]! }
    static var effects: MIDIMappingStore { shared[effectsDeck]! }

    /// Makes the stores of these profiles of the Dashboard, or of these Clips.
    static func addProfiles(_ numbers: [Int]) {
        for number in numbers where shared[number] == nil { shared[number] = MIDIMappingStore(deck: number) }
        deduplicateMappings(in: shared)
    }

    /// The profile is deleted, and its mappings with it.
    static func removeProfile(_ number: Int) {
        guard isDashboard(number) || isClips(number), let store = shared.removeValue(forKey: number) else { return }
        store.clearPendingTargets()
        store.isMappingMode = false
        store.mappings = [:]
        for list in store.storedLists { UserDefaults.standard.removeObject(forKey: list.key) }
    }

    static func forDeck(_ deck: Int) -> MIDIMappingStore {
        guard let store = shared[deck] ?? shared[1] else {
            fatalError("MIDIMappingStore.shared not initialized")
        }
        return store
    }

    /// The stores one window has in mapping mode: one, or the Dual Deck window's two decks and
    /// Master Output.
    private static var mappingDecks: Set<Int> = []

    /// Make one window's decks the sole mapping-mode owners. Mapping mode itself is UI
    /// state, so stale pending selections in other persistent stores must not
    /// keep capturing input after the user moves to another window.
    static func prepareForMapping(onDecks decks: Set<Int>) {
        mappingDecks = decks
        for (otherDeck, store) in shared where !decks.contains(otherDeck) {
            store.clearPendingTargets()
            store.isMappingMode = false
        }
    }

    /// Make one deck the only one that waits for input. Those in mapping mode with it stay in it.
    static func prepareForInput(onDeck deck: Int) {
        guard mappingDecks.contains(deck) else { return prepareForMapping(onDecks: [deck]) }
        for (otherDeck, store) in shared where otherDeck != deck {
            store.clearPendingTargets()
            if !mappingDecks.contains(otherDeck) { store.isMappingMode = false }
        }
    }

    static func isWaitingForMappingInput(onDeck deck: Int) -> Bool {
        guard let store = shared[deck] else { return false }
        return store.isWaitingForTouch || store.isMappingMode
            && store.pendingTarget != nil
    }

    /// A learned mapping on an address takes it over from the fixed effect addresses.
    static func hasLearnedOSCAddress(_ address: String) -> Bool {
        shared.values.contains { $0.isOn && $0.oscIndex[address] != nil }
    }

    let deck: Int
    var isDashboard: Bool { Self.isDashboard(deck) }
    var isClips: Bool { Self.isClips(deck) }

    /// Several windows of a kind, each with inputs of its own. The same one can be used in any of them.
    private enum Family { case dashboards, clips }
    private var family: Family? { isDashboard ? .dashboards : isClips ? .clips : nil }

    /// While off, inputs find no mapping here. They can still be learned, and stay taken for other
    /// decks and effects. Only a Dashboard profile is ever off (`DashboardModel.setOn`).
    var isOn = true

    /// The kind of tab that the Clips window shows. A Bank and a Matrix can use the same input: only
    /// what is in sight takes it.
    var clipKind = ClipTab.Kind.bank

    private func isInSight(_ map: MIDIMap) -> Bool { map.clip?.kind.map { $0 == clipKind } ?? true }

    typealias MappingTable = [MappingTarget: [MIDIMap]]

    /// One mapping per input kind and target. `canStore` says which targets this store holds.
    @Published var mappings: MappingTable = [:] {
        didSet {
            indexMappings()
            guard !isLoading else { return }
            save()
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
    /// The control waiting for input, in the Dashboard's store.
    @Published var pendingDashboard: DashboardMappingTarget?
    /// The place, tab or deck waiting for input, in the Clips window's store.
    @Published var pendingClip: ClipMappingTarget?
    /// Whichever of these it is.
    var pendingTarget: MappingTarget? {
        pendingAction.map(MappingTarget.action)
            ?? pendingEffect.map(MappingTarget.effect)
            ?? pendingPreset.map(MappingTarget.preset)
            ?? pendingDashboard.map(MappingTarget.dashboard)
            ?? pendingClip.map(MappingTarget.clip)
    }
    /// A Dashboard profile in edit mode makes a control of whatever input is touched (#336). Not a
    /// part of mapping mode.
    @Published var isWaitingForTouch = false
    /// Device scope applied to the next MIDI assignments. This is session-only
    /// UI state; every deck starts in the safe, device-agnostic mode.
    @Published private(set) var mappingTargetDeviceID = MIDIMap.allDevicesID
    @Published private(set) var mappingTargetDeviceName = MIDIMap.allDevicesName

    /// Effect mappings of every input kind. Builds before them never read this
    /// key, so they keep decoding the action keys.
    static let effectStorageKey = "FXMappings"
    static let dashboardStorageKey = "DashboardMappings"
    static let clipsStorageKey = "ClipMappings"
    /// The Effects store, the Dashboard's and the Clips window's have one list and no action keys. The others keep OSC
    /// assignments under their own key so that builds without OSC support can still decode the MIDI
    /// and keyboard assignments.
    private var storedLists: [StoredMappingList]
    private var isLoading = false

    private struct MIDIInputKey: Hashable {
        let isCC: Bool
        let number: UInt8
    }
    /// Lookups for every incoming message, rebuilt when mappings change.
    private var midiIndex: [MIDIInputKey: [MIDIMap]] = [:]
    private var oscIndex: [String: [MIDIMap]] = [:]
    private var keyboardMaps: [MIDIMap] = []

    private init(deck: Int) {
        self.deck = deck
        let ownKey: String? = switch deck {
        case Self.effectsDeck: Self.effectStorageKey
        case Self.dashboardDeck: Self.dashboardStorageKey
        case Self.clipsDeck: Self.clipsStorageKey
        default: Self.isDashboard(deck) ? "\(Self.dashboardStorageKey)_\(deck)"
            : Self.isClips(deck) ? "\(Self.clipsStorageKey)_\(deck)" : nil
        }
        storedLists = ownKey.map { [StoredMappingList(key: $0, kinds: [.midi, .keyboard, .osc])] }
            ?? [StoredMappingList(key: "MIDIMappings_deck\(deck)", kinds: [.midi, .keyboard]),
                StoredMappingList(key: "OSCMappings_deck\(deck)", kinds: [.osc])]
        load()
    }

    func mappings(for target: MappingTarget) -> [MIDIMap] {
        Self.sorted(mappings[target] ?? [])
    }

    func hasMapping(for target: MappingTarget) -> Bool {
        !(mappings[target] ?? []).isEmpty
    }

    func displayString(for target: MappingTarget) -> String? {
        let maps = mappings(for: target)
        guard !maps.isEmpty else { return nil }
        return maps.map(\.displayString).joined(separator: " / ")
    }

    // Decks, Playlist, Master and the Web Browser name their actions directly.
    func mappings(for action: MIDIAction) -> [MIDIMap] { mappings(for: .action(action)) }
    func hasMapping(for action: MIDIAction) -> Bool { hasMapping(for: .action(action)) }
    func displayString(for action: MIDIAction) -> String? { displayString(for: .action(action)) }
    func removeMapping(for action: MIDIAction, kind: MappingInputKind) { removeMapping(for: .action(action), kind: kind) }

    func midiMapping(for action: MIDIAction) -> MIDIMap? {
        mappings(for: action).first { $0.isMIDI }
    }

    func oscMapping(for action: MIDIAction) -> MIDIMap? {
        mappings(for: action).first { $0.isOSC }
    }

    /// Every mapping, in the order they are stored.
    var sortedMappings: [MIDIMap] {
        mappings.keys.sorted().flatMap { mappings(for: $0) }
    }

    /// Nothing waits for input any more.
    func clearPendingTargets() {
        pendingAction = nil
        pendingEffect = nil
        pendingPreset = nil
        pendingDashboard = nil
        if pendingClip != nil { pendingClip = nil }
        if isWaitingForTouch { isWaitingForTouch = false }
    }

    /// Nothing waits for input in any window, before a sheet that takes keys: they would be learned
    /// or swallowed instead.
    static func stopWaitingForInput() {
        for store in shared.values { store.clearPendingTargets() }
    }

    /// Stores a learned or edited mapping. Any other mapping with the same
    /// input, on any deck or effect, is removed: one input drives one target,
    /// and the last one learned wins. Only the Dashboard's profiles leave each other's alone, and so do
    /// several Clips: each can use the same knob its own way.
    @discardableResult
    func setMapping(_ map: MIDIMap) -> Bool {
        guard canStore(map) else { return false }
        for store in Self.shared.values where competesForInputs(with: store) { store.removeConflictingMappings(with: map) }
        var nextMappings = mappings
        Self.upsert(map, into: &nextMappings)
        mappings = nextMappings
        return true
    }

    func removeMapping(for target: MappingTarget, kind: MappingInputKind) {
        let maps = mappings(for: target).filter { $0.kind != kind }
        mappings[target] = maps.isEmpty ? nil : maps
    }

    /// Removes every input that loads a deleted preset, in any scope. Returns how many.
    @discardableResult
    func removePresetMappings(_ id: UUID) -> Int {
        let count = presetMappingCount(id)
        guard count > 0 else { return 0 }
        mappings = mappings.filter { $0.key.preset?.id != id }
        return count
    }

    /// How many inputs load the preset, in any scope.
    func presetMappingCount(_ id: UUID) -> Int {
        mappings.reduce(0) { $0 + ($1.key.preset?.id == id ? $1.value.count : 0) }
    }

    /// Removes every input of Dashboard controls that are deleted.
    func removeDashboardMappings(of ids: Set<UUID>) {
        let kept = mappings.filter { target, _ in target.dashboard.map { !ids.contains($0.id) } ?? true }
        if kept.count != mappings.count { mappings = kept }
    }

    /// Removes the inputs that show a tab that is deleted.
    func removeClipTabMappings(of id: UUID) {
        if hasMapping(for: .clip(.tab(id))) { mappings[.clip(.tab(id))] = nil }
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

    private static func sorted(_ maps: [MIDIMap]) -> [MIDIMap] {
        maps.sorted { lhs, rhs in
            guard lhs.kind == rhs.kind else {
                return lhs.kind.sortRank < rhs.kind.sortRank
            }
            return lhs.displayString < rhs.displayString
        }
    }

    /// Effect and preset mappings belong to the Effects store, those of the Dashboard's controls to
    /// its profiles', those of a Clips window to its own, and actions to the others.
    private func canStore(_ map: MIDIMap) -> Bool {
        guard map.isValidForAction else { return false }
        switch map.target {
        case .action: return !hasOneList
        case .effect, .preset: return deck == Self.effectsDeck
        case .dashboard: return isDashboard
        case .clip: return isClips
        }
    }

    /// Whether it holds something else than actions.
    private var hasOneList: Bool { deck == Self.effectsDeck || family != nil }

    /// Whether an input can have only one target in this store and `other` together.
    private func competesForInputs(with other: MIDIMappingStore) -> Bool {
        other === self || family == nil || family != other.family
    }

    /// Whether `map` can be stored here without taking its input from another mapping.
    func isInputFree(_ map: MIDIMap) -> Bool {
        !Self.shared.values.contains { store in
            competesForInputs(with: store) && store.mappings.values.joined().contains { $0.conflicts(with: map) }
        }
    }

    /// A mapping and the number of the store it is in.
    struct InputUser {
        let deck: Int
        let map: MIDIMap
    }

    /// What uses the input of `map` elsewhere, and would lose it with `map` stored here.
    func otherUsers(of map: MIDIMap) -> [InputUser] {
        Self.shared.filter { $0.value !== self && competesForInputs(with: $0.value) }.sorted { $0.key < $1.key }
            .flatMap { deck, store in store.sortedMappings.filter { $0.conflicts(with: map) }.map { InputUser(deck: deck, map: $0) } }
    }

    /// Lower deck numbers win. The Dashboard's stores come after the mini decks' too, then the effects store,
    /// so actions keep an input over a Dashboard control, and both over an effect. Those of the Clips come last:
    /// a build without that window does not know them, so what was mapped there since took its input from them.
    private static func deduplicateMappings(in stores: [Int: MIDIMappingStore]) {
        var claimedMaps: [MIDIMap] = []
        for (deck, store) in stores.sorted(by: { $0.key < $1.key }) where deck != effectsDeck && store.family == nil {
            store.removeDuplicateMappings(claimedBy: &claimedMaps)
        }
        func claim(_ family: Family) {
            let othersMaps = claimedMaps
            for store in stores.values where store.family == family {
                var ownMaps = othersMaps
                store.removeDuplicateMappings(claimedBy: &ownMaps)
                claimedMaps += ownMaps.dropFirst(othersMaps.count)
            }
        }
        claim(.dashboards)
        stores[effectsDeck]?.removeDuplicateMappings(claimedBy: &claimedMaps)
        claim(.clips)
    }

    private func removeConflictingMappings(with map: MIDIMap) {
        guard mappings.values.joined().contains(where: { $0.conflicts(with: map) }) else { return }
        mappings = mappings.compactMapValues { maps in
            let keptMaps = maps.filter { !$0.conflicts(with: map) }
            return keptMaps.isEmpty ? nil : keptMaps
        }
    }

    private func removeDuplicateMappings(claimedBy claimedMaps: inout [MIDIMap]) {
        var nextMappings: MappingTable = [:]
        var changed = false
        for target in mappings.keys.sorted() {
            let maps = mappings(for: target)
            let keptMaps = maps.filter { map in
                guard canStore(map), !claimedMaps.contains(where: { $0.conflicts(with: map) }) else { return false }
                claimedMaps.append(map)
                return true
            }
            changed = changed || keptMaps.count != maps.count
            if !keptMaps.isEmpty { nextMappings[target] = keptMaps }
        }
        if changed {
            mappings = nextMappings
        }
    }

    /// Returns whether `map` replaced one of its kind on the same target.
    @discardableResult
    private static func upsert(_ map: MIDIMap, into table: inout MappingTable) -> Bool {
        let maps = table[map.target] ?? []
        let otherMaps = maps.filter { $0.kind != map.kind }
        table[map.target] = sorted(otherMaps + [map])
        return otherMaps.count != maps.count
    }

    /// The mapping for a CC or note-on message. Knobs send hundreds of
    /// messages a second, so this reads an index and allocates nothing.
    func mapping(forMessage msg: MIDIMessageWithSource) -> MIDIMap? {
        guard isOn, !midiIndex.isEmpty else { return nil }
        let statusType = msg.status & 0xF0
        let isCC = statusType == 0xB0
        guard isCC || (statusType == 0x90 && msg.data2 > 0) else { return nil }
        guard let maps = midiIndex[MIDIInputKey(isCC: isCC, number: msg.data1)] else { return nil }
        let channel = msg.status & 0x0F
        for map in maps {
            guard map.deviceID == 0 || map.deviceID == msg.sourceID,
                  map.group == nil || map.group == msg.group,
                  map.channel == 255 || map.channel == channel, isInSight(map) else { continue }
            return map
        }
        return nil
    }

    func mapping(forOSCAddress address: String) -> MIDIMap? {
        isOn ? oscIndex[address]?.first(where: isInSight) : nil
    }

    func mapping(forKeyboardInput input: KeyboardInput) -> MIDIMap? {
        isOn ? keyboardMaps.first { $0.keyboardInput?.matches(input) == true && isInSight($0) } : nil
    }

    private func indexMappings() {
        midiIndex.removeAll()
        oscIndex.removeAll()
        keyboardMaps.removeAll()
        for map in mappings.values.joined() {
            switch map.kind {
            case .midi: midiIndex[MIDIInputKey(isCC: map.isCC, number: map.noteOrCC), default: []].append(map)
            case .osc: if let address = map.oscAddress { oscIndex[address, default: []].append(map) }
            case .keyboard: keyboardMaps.append(map)
            }
        }
    }

    // MARK: - Layout presets

    /// Whether a layout says that it knew this store also when it has no mappings: the Dashboard's
    /// profiles and all Clips but the first, which come and go.
    private var isKnownToLayouts: Bool { isDashboard || Self.addedClips ~= deck }

    /// Every store's mappings by store number, as a layout preset keeps them. Stores without any
    /// are left out, but not those of `isKnownToLayouts`.
    static func allMappings() -> [Int: [MIDIMap]] {
        shared.compactMapValues { store in
            let maps = store.sortedMappings
            return maps.isEmpty && !store.isKnownToLayouts ? nil : maps
        }
    }

    /// Replaces every store's mappings with `maps` (a layout preset's), after ending mapping
    /// mode everywhere. A store missing from `maps` ends up with none, but a Dashboard profile or Clips added
    /// since the layout was saved keeps its own, except the inputs the layout uses. Inputs that load an effect
    /// preset that is gone (`hasPreset` false) are left out, as deleting the preset would have, and
    /// so are those of a Dashboard control that is gone (`hasControl`).
    static func replaceAllMappings(with maps: [Int: [MIDIMap]], hasControl: (UUID) -> Bool = { _ in true },
                                   hasPreset: (UUID) -> Bool) {
        for store in shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
        }
        for (deck, store) in shared where maps[deck] != nil || !store.isKnownToLayouts {
            store.replaceMappings(with: maps[deck] ?? [], hasControl: hasControl, hasPreset: hasPreset)
        }
        for (deck, store) in shared where maps[deck] == nil && store.isKnownToLayouts {
            for (number, other) in shared where maps[number] != nil && store.competesForInputs(with: other) {
                for map in other.sortedMappings { store.removeConflictingMappings(with: map) }
            }
        }
        // One input drives one target, as when mappings load at launch.
        deduplicateMappings(in: shared)
    }

    private func replaceMappings(with maps: [MIDIMap], hasControl: (UUID) -> Bool, hasPreset: (UUID) -> Bool) {
        var nextMappings: MappingTable = [:]
        for map in maps where canStore(map) {
            if let preset = map.preset, !hasPreset(preset.id) { continue }
            if let control = map.dashboard, !hasControl(control.id) { continue }
            Self.upsert(map, into: &nextMappings)
        }
        mappings = nextMappings
    }

    // MARK: - Persistence

    private func save() {
        let maps = sortedMappings
        for index in storedLists.indices {
            do {
                try storedLists[index].write(maps)
            } catch {
                print("[MIDI] Failed to save \(storedLists[index].key): \(error)")
            }
        }
    }

    private func load() {
        var loadedMappings: MappingTable = [:]
        var cleaned = false
        for index in storedLists.indices {
            // An effect, Dashboard or Clips mapping this store cannot use may be of a later build's effect
            // or control, so it stays stored. Such an action mapping is dropped.
            let maps = storedLists[index].read { hasOneList && !canStore($0) }
            for map in maps where !canStore(map) || Self.upsert(map, into: &loadedMappings) {
                cleaned = true
            }
        }

        isLoading = true
        mappings = loadedMappings
        isLoading = false

        // Action keys with something unreadable in them stay as they are until the next change:
        // what looks invalid here may be fine for the build that wrote them.
        if cleaned && (hasOneList || storedLists.allSatisfy(\.isReadable)) { save() }
    }

    #if DEBUG || VJDECK_TESTING
    func reloadForTesting() {
        load()
    }
    #endif
}
