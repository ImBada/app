import Foundation

/// The mappings kept as one JSON array under one UserDefaults key. Records are read one by one,
/// and one this build cannot use, such as a later build's action, effect or preset, is written
/// back as it was stored instead of failing the whole list.
struct StoredMappingList {
    let key: String
    /// The kinds of input kept under this key.
    let kinds: Set<MappingInputKind>
    /// Records this build cannot use. A layout preset does not replace them either.
    private var unreadableRecords: [Any] = []
    /// The stored value when it is not a JSON array. It stays where it is until there are
    /// mappings to store, and then moves to `unreadableKey`.
    private var unreadableValue: Any?

    /// Holds the last value of `key` that was not a JSON array. Nothing reads it back.
    private var unreadableKey: String { key + ".unreadable" }

    var isReadable: Bool { unreadableRecords.isEmpty && unreadableValue == nil }

    init(key: String, kinds: Set<MappingInputKind>) {
        self.key = key
        self.kinds = kinds
    }

    /// The stored mappings, in order. One that decodes and that `keepsUnread` picks stays stored
    /// as it is too, instead of being returned.
    mutating func read(keepsUnread: (MIDIMap) -> Bool) -> [MIDIMap] {
        unreadableRecords = []
        unreadableValue = nil
        guard let value = UserDefaults.standard.object(forKey: key) else { return [] }
        guard let data = value as? Data,
              let records = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            print("[MIDI] Failed to load \(key)")
            unreadableValue = value
            return []
        }
        return records.compactMap { record in
            guard JSONSerialization.isValidJSONObject(record),
                  let recordData = try? JSONSerialization.data(withJSONObject: record),
                  let map = try? JSONDecoder().decode(MIDIMap.self, from: recordData),
                  !keepsUnread(map) else {
                unreadableRecords.append(record)
                return nil
            }
            return map
        }
    }

    /// Stores the mappings of this list's kinds, followed by the records it could not read.
    mutating func write(_ maps: [MIDIMap]) throws {
        let maps = maps.filter { kinds.contains($0.kind) }
        if maps.isEmpty && unreadableRecords.isEmpty {
            if unreadableValue == nil { UserDefaults.standard.removeObject(forKey: key) }
            return
        }
        let records = try JSONSerialization.jsonObject(with: JSONEncoder().encode(maps)) as? [Any] ?? []
        let data = try JSONSerialization.data(withJSONObject: records + unreadableRecords)
        if let unreadableValue { UserDefaults.standard.set(unreadableValue, forKey: unreadableKey) }
        UserDefaults.standard.set(data, forKey: key)
        unreadableValue = nil
    }
}
