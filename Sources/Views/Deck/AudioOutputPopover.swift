import SwiftUI

/// The deck's audio output picker: the app's or the system's default, or one of the devices.
struct AudioOutputPopover: View {
    @Binding var selection: DeckAudioOutput
    let dismiss: () -> Void
    @ObservedObject private var audioDevices = AudioDeviceMonitor.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                audioOutputRow("App Default", output: .appDefault)
                audioOutputRow("System Default", output: .systemDefault)

                Divider()
                    .padding(.vertical, 2)

                // The monitor's list, so opening the menu makes no Core Audio call.
                ForEach(AudioDevicePickerOption.deviceOptions(
                    devices: audioDevices.snapshot?.outputDevices,
                    keeping: selection.selection ?? .systemDefault
                )) { option in
                    audioOutputRow(option.title, output: DeckAudioOutput(option.selection))
                }
            }
            .padding(6)
        }
        .frame(minWidth: 190, maxHeight: 260, alignment: .topLeading)
        // Catches devices whose streams appeared after the last list change.
        .onAppear { audioDevices.refresh() }
    }

    private func audioOutputRow(_ title: String, output: DeckAudioOutput) -> some View {
        Button {
            selection = output
            dismiss()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
                    .opacity(selection == output ? 1 : 0)
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 12)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
