import AppKit

/// Asks for a preset name: an effect preset's, a layout preset's, or a cue list's. The confirm button
/// stays off while the name is empty or another of its kind has it, so the sheet never returns one.
@MainActor
final class FXPresetNameSheet: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let field = NSTextField(string: "")
    let problemLabel = NSTextField(labelWithString: "")
    private let kind: String
    private let problem: (String) -> FXPresetNameProblem?

    init(title: String, confirm: String, name: String, placeholder: String = "Preset Name", kind: String = "preset",
         problem: @escaping (String) -> FXPresetNameProblem?) {
        self.kind = kind
        self.problem = problem
        super.init()
        alert.messageText = title
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        field.placeholderString = placeholder
        field.stringValue = name
        field.frame = NSRect(x: 0, y: 20, width: 260, height: 22)
        field.delegate = self
        problemLabel.font = .systemFont(ofSize: 11)
        problemLabel.textColor = .systemRed
        problemLabel.lineBreakMode = .byTruncatingTail
        problemLabel.frame = NSRect(x: 0, y: 0, width: 260, height: 16)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 42))
        accessory.addSubview(field)
        accessory.addSubview(problemLabel)
        alert.accessoryView = accessory
        validate()
    }

    var confirmButton: NSButton { alert.buttons[0] }

    func controlTextDidChange(_ obj: Notification) { validate() }

    func validate() {
        let problem = problem(field.stringValue)
        confirmButton.isEnabled = problem == nil
        // An empty field needs no words: the disabled button says enough.
        problemLabel.stringValue = problem.map { $0 == .empty ? "" : $0.message(for: kind) } ?? ""
    }

    func begin(in window: NSWindow, completion: @escaping (String) -> Void) {
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            // The block keeps the sheet alive until it closes.
            guard response == .alertFirstButtonReturn, self.problem(self.field.stringValue) == nil else { return }
            completion(self.field.stringValue)
        }
    }

    /// As a window of its own, for a menu bar command: the name, or nil when cancelled.
    func runModal() -> String? {
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, problem(field.stringValue) == nil else { return nil }
        return field.stringValue
    }
}
