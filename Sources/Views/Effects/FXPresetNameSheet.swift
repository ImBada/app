import AppKit

/// Asks for a preset name. The confirm button stays off while the name is
/// empty or another preset has it, so the sheet never returns one.
@MainActor
final class FXPresetNameSheet: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let field = NSTextField(string: "")
    let problemLabel = NSTextField(labelWithString: "")
    private let problem: (String) -> FXPresetNameProblem?

    init(title: String, confirm: String, name: String, problem: @escaping (String) -> FXPresetNameProblem?) {
        self.problem = problem
        super.init()
        alert.messageText = title
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        field.placeholderString = "Preset Name"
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
        problemLabel.stringValue = problem.map { $0 == .empty ? "" : $0.message } ?? ""
    }

    func begin(in window: NSWindow, completion: @escaping (String) -> Void) {
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            // The block keeps the sheet alive until it closes.
            guard response == .alertFirstButtonReturn, self.problem(self.field.stringValue) == nil else { return }
            completion(self.field.stringValue)
        }
    }
}
