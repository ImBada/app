import AppKit
import SwiftUI

/// The same slot colors are used by buttons, the overview, and the Metal waveform.
/// Reserve red for the playhead, green for markers, and white for the CUE point.
enum HotCuePalette {
    static let slotCount = 8
    private static let colors: [SIMD3<Float>] = [
        SIMD3(0.76, 0.52, 0.98), // Lilac
        SIMD3(1.00, 0.56, 0.04), // Orange
        SIMD3(1.00, 0.91, 0.20), // Yellow
        SIMD3(1.00, 0.23, 0.66), // Hot pink
        SIMD3(0.10, 0.92, 1.00), // Cyan
        SIMD3(0.24, 0.46, 0.96), // Blue
        SIMD3(0.78, 0.51, 0.29), // Copper
        SIMD3(0.53, 0.59, 0.66)  // Slate
    ]

    static func rgb(for index: Int) -> SIMD3<Float> {
        colors[max(0, min(index, slotCount - 1))]
    }

    static func color(for index: Int) -> Color {
        let rgb = rgb(for: index)
        return Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}

extension HotCuePalette {
    static func nsColor(for index: Int) -> NSColor {
        let rgb = rgb(for: index)
        return NSColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
    }
}
