import Foundation

enum DeckAudioOutput: Hashable {
    case appDefault     // use Settings global output
    case systemDefault  // explicit system default
    /// Chosen by Core Audio UID, which survives the ID change of a Bluetooth
    /// reconnect; `name` is display-only.
    case device(uid: String, name: String)

    init(_ selection: AudioDeviceSelection) {
        switch selection {
        case .systemDefault: self = .systemDefault
        case .device(let uid, let name): self = .device(uid: uid, name: name)
        }
    }

    /// The deck's own selection; nil follows Settings.
    var selection: AudioDeviceSelection? {
        switch self {
        case .appDefault: return nil
        case .systemDefault: return .systemDefault
        case .device(let uid, let name): return .device(uid: uid, name: name)
        }
    }

    /// Devices compare by UID, like AudioDeviceSelection.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(selection)
    }
}
