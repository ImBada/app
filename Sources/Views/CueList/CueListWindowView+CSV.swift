import AppKit
import UniformTypeIdentifiers

/// The list menu's Import CSV… and Export CSV….
extension CueListWindowView {
    private var presetNames: [CuePreset] { (presets?.presets ?? []).map { CuePreset(id: $0.id, name: $0.name) } }

    func showImportPanel(in window: NSWindow) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a CSV file. Its cues become a new list."
        panel.prompt = "Import"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.importCSV(from: url)
        }
    }

    /// Makes a new list of the file's cues, then says which rows are none and what is missing.
    func importCSV(from url: URL) {
        CueListTransfer.read(url, rate: model.timecode.rate, presets: presetNames) { [weak self] result in
            guard let self else { return }
            // A file with only its first row is an empty list.
            if case .success(let contents) = result, !contents.cues.isEmpty || contents.skipped.isEmpty {
                self.editor.commitAndEndEditing()
                self.model.importList(named: url.deletingPathExtension().lastPathComponent, cues: contents.cues)
                self.reconcile()
            }
            guard let report = CueListTransfer.Report(of: result, fileName: url.lastPathComponent) else { return }
            self.show(report.title, report.details)
        }
    }

    func showExportPanel(in window: NSWindow) {
        // As they are now: the list or the rate can change while the panel is open.
        let (list, rate, presets) = (model.list, model.timecode.rate, presetNames)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = FXPresetFile.fileName(for: list.name, fallback: "Cue List", pathExtension: CueListCSV.pathExtension)
        panel.message = "Export “\(list.name)” as CSV"
        panel.prompt = "Export"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            CueListTransfer.export(list, rate: rate, presets: presets, to: url) { error in
                guard let error else { return }
                self?.show("“\(list.name)” Could Not Be Exported", error.localizedDescription)
            }
        }
    }

    private func show(_ message: String, _ details: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = details
        alert.alertStyle = .warning
        // Return closing it must not map a waiting control.
        MIDIMappingStore.stopWaitingForInput()
        csvAlert = alert
        alert.beginSheetModal(for: window) { [weak self] _ in
            if self?.csvAlert === alert { self?.csvAlert = nil }
        }
    }
}
