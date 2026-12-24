import Combine
import Foundation

/// The Dashboard's controls (#132), in one file (`dashboard.json` beside the effect chains), read
/// once and written soon after a change. A control this build cannot read, such as a later build's
/// kind, is not shown but stays in the file as it was.
final class DashboardStore: ObservableObject {
    static let shared = DashboardStore(url: FXStorage.directory.appendingPathComponent("dashboard.json"))

    let url: URL
    /// The longest a change waits to be written. A turning knob changes a hundred times a second.
    let delay: TimeInterval
    private(set) var controls: [DashboardControl] = []
    private var unreadRecords: [JSONValue] = []
    private var isScheduled = false
    #if VJDECK_TESTING
    private(set) var writeCount = 0
    #endif

    /// The file as read: each control on its own.
    private struct File: Decodable {
        var controls: [JSONValue]
    }

    /// The file as written.
    private struct Contents: Encodable, Sendable {
        let controls: [DashboardControl]
        let unreadRecords: [JSONValue]

        private enum CodingKeys: String, CodingKey { case formatVersion, controls }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(1, forKey: .formatVersion)
            var records = container.nestedUnkeyedContainer(forKey: .controls)
            for control in controls { try records.encode(control) }
            for record in unreadRecords { try records.encode(record) }
        }
    }

    init(url: URL, delay: TimeInterval = 1) {
        self.url = url
        self.delay = delay
        load()
    }

    func control(_ id: UUID) -> DashboardControl? { controls.first { $0.id == id } }

    /// Replaces the controls: an edit, not a value on the move.
    func set(_ controls: [DashboardControl]) {
        guard controls != self.controls else { return }
        objectWillChange.send()
        self.controls = controls
        scheduleSave()
    }

    /// Where a knob or fader stands now.
    func setValue(_ value: Float, of id: UUID) {
        guard let index = controls.firstIndex(where: { $0.id == id }), controls[index].value != value else { return }
        controls[index].value = value
        scheduleSave()
    }

    // MARK: - File

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            // The next change writes a new file: this one is kept beside it.
            let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: url, to: kept)
            print("[Dashboard] Could not read \(url.lastPathComponent): kept as \(kept.lastPathComponent)")
            return
        }
        var loaded: [DashboardControl] = []
        for record in file.controls {
            if let control = try? JSONDecoder().decode(DashboardControl.self, from: JSONEncoder().encode(record)) {
                loaded.append(control)
            } else {
                unreadRecords.append(record)
            }
        }
        controls = loaded.separated
    }

    private func scheduleSave() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.saveIfScheduled() }
    }

    private func saveIfScheduled() {
        guard isScheduled else { return }
        isScheduled = false
        #if VJDECK_TESTING
        writeCount += 1
        #endif
        // Off the main thread, which a knob on the move would hold up every second, and one write
        // after another, so the newest lands last.
        let contents = Contents(controls: controls, unreadRecords: unreadRecords)
        FXStorage.write(to: url) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(contents)
        }
    }

    /// Writes any pending change now and waits for it, as the app quits.
    func flush() {
        saveIfScheduled()
        FXStorage.flush()
    }
}
