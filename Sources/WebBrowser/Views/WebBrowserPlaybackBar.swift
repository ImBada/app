import SwiftUI

/// Shared dark hardware icon button with consistent hover and active states for Web Browser controls.
struct WebBrowserIconButton: View {
    let icon: String
    var isActive: Bool = false
    var activeColor: Color = .cyan
    var disabled: Bool = false
    var width: CGFloat = 26
    var height: CGFloat = 24
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    private var fillColor: Color {
        if isActive && !disabled {
            return activeColor.opacity(isHovering ? 0.24 : 0.16)
        }
        if isHovering && !disabled {
            return Color.white.opacity(0.12)
        }
        return Color.white.opacity(0.06)
    }

    private var strokeColor: Color {
        if isActive && !disabled {
            return activeColor.opacity(isHovering ? 0.65 : 0.45)
        }
        if isHovering && !disabled {
            return Color.white.opacity(0.16)
        }
        return Color.white.opacity(0.08)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(
                    disabled ? .white.opacity(0.22)
                        : isActive ? activeColor : .white.opacity(isHovering ? 0.95 : 0.82)
                )
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: 5).fill(fillColor))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(strokeColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

// MARK: - Input Mapping

extension View {
    /// Lets a playback-bar control be assigned to MIDI, OSC or a key, like the Deck's controls.
    func webBrowserMappable(_ action: MIDIAction, midi: MIDIViewModel, cornerRadius: CGFloat = 5) -> some View {
        modifier(WebBrowserMappableControl(action: action, midi: midi, cornerRadius: cornerRadius))
    }
}

/// In mapping mode, covers the control so a click picks its action for assignment instead of
/// operating it (disabled controls included), colored like the Deck's mappable buttons.
private struct WebBrowserMappableControl: ViewModifier {
    let action: MIDIAction
    @ObservedObject var midi: MIDIViewModel
    let cornerRadius: CGFloat

    @State private var isHovering = false

    private var isPending: Bool { midi.pendingAction == action }
    private var hasMapping: Bool { midi.store.hasMapping(for: action) }

    func body(content: Content) -> some View {
        content.overlay {
            if midi.isMappingMode {
                let shape = RoundedRectangle(cornerRadius: cornerRadius)
                shape
                    .fill(fillColor)
                    .overlay(shape.stroke(borderColor, lineWidth: isPending ? 2 : 1))
                    .contentShape(shape)
                    .onTapGesture { midi.selectActionForMapping(action) }
                    .onHover { isHovering = $0 }
                    .help(helpText)
            }
        }
    }

    private var fillColor: Color {
        if isPending { return .orange.opacity(0.3) }
        if hasMapping { return .green.opacity(isHovering ? 0.25 : 0.12) }
        return .orange.opacity(isHovering ? 0.15 : 0.08)
    }

    private var borderColor: Color {
        if isPending { return .orange }
        if hasMapping { return .green.opacity(0.6) }
        return .orange.opacity(0.4)
    }

    private var helpText: String {
        let inputs = action.requiresMIDICC ? "MIDI CC/OSC" : "MIDI/OSC/Key"
        if isPending {
            return action.requiresMIDICC
                ? "Move a MIDI CC or OSC control to assign..."
                : "Press a MIDI button, OSC control, or keyboard key to assign..."
        }
        if let displayString = midi.store.displayString(for: action) {
            return "\(action.rawValue) — \(displayString). Click to assign another \(inputs)"
        }
        return "Click to assign \(inputs) → \(action.rawValue)"
    }
}

// MARK: - Bottom Dock: Deck-Style Playback Control Bar

struct WebBrowserPlaybackBar: View {
    @ObservedObject var tab: WebBrowserTab
    /// The browser's own mappings; in mapping mode a click on a control picks its action.
    let midi: MIDIViewModel

    private var video: WebBrowserDetectedMedia? {
        guard let media = tab.detectedMedia, media.sourceMode == .video else { return nil }
        return media
    }

    private var hasVideo: Bool { video != nil }
    private var isSeekable: Bool { video?.isSeekable == true }
    private var isPlaying: Bool { video?.isPlaying == true }
    private var isLoopPausedForAd: Bool { tab.isLooping && video?.isAdPlaying == true }

    var body: some View {
        HStack(spacing: 8) {
            transportCluster
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            WebBrowserSeekBar(tab: tab, video: video, time: tab.mediaTime)
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            // Sized before the seek bar, so the timeline narrows to its minimum before the speed
            // buttons give up their labels.
            WebBrowserRateControl(tab: tab, midi: midi, isEnabled: hasVideo)
                .layoutPriority(1)
            Divider().frame(height: 16).overlay(Color.white.opacity(0.12))
            WebBrowserVolumeControl(tab: tab, midi: midi)
        }
        // The same 8 pt inset as the browser's top area.
        .padding(8)
        .background(WebBrowserChromePalette.background)
    }

    private var transportCluster: some View {
        HStack(spacing: 4) {
            WebBrowserIconButton(
                icon: isPlaying ? "pause.fill" : "play.fill",
                isActive: isPlaying,
                disabled: !hasVideo,
                help: isPlaying ? "Pause" : "Play"
            ) {
                tab.togglePlayPause()
            }
            .webBrowserMappable(.playPause, midi: midi)

            WebBrowserCueButton(
                tabID: tab.id,
                isActive: tab.isCueHeld,
                isEnabled: isSeekable,
                cuePointFormatted: TimeFormatter.format(seconds: tab.cuePointSeconds),
                onPress: { tab.cuePress() },
                onRelease: { tab.cueRelease() },
                onSetCueHere: { tab.setCuePointHere() }
            )
            .webBrowserMappable(.cue, midi: midi)

            WebBrowserIconButton(
                icon: "repeat",
                isActive: tab.isLooping,
                activeColor: isLoopPausedForAd ? .yellow : .cyan,
                disabled: !isSeekable,
                help: isLoopPausedForAd
                    ? "Loop temporarily paused during ad — resumes automatically for main video (Click to disable)"
                    : (tab.isLooping ? "Loop ON (Click to disable)" : "Loop OFF (Click to enable)")
            ) {
                tab.toggleLoop()
            }
            .webBrowserMappable(.loopToggle, midi: midi)

            WebBrowserIconButton(
                icon: "gobackward.5",
                disabled: !isSeekable,
                help: "Back 5s"
            ) {
                tab.seekBy(-WebBrowserMIDIController.seekStep)
            }
            .webBrowserMappable(.seekBackward, midi: midi)

            WebBrowserIconButton(
                icon: "goforward.5",
                disabled: !isSeekable,
                help: "Forward 5s"
            ) {
                tab.seekBy(WebBrowserMIDIController.seekStep)
            }
            .webBrowserMappable(.seekForward, midi: midi)
        }
    }
}
