import SwiftUI

// Keep WaveformShape for potential reuse
struct WaveformShape: Shape {
    let samples: [Float]

    func path(in rect: CGRect) -> Path {
        guard samples.count > 1 else { return Path() }

        var path = Path()
        let midY = rect.midY
        let stepWidth = rect.width / CGFloat(samples.count - 1)

        path.move(to: CGPoint(x: 0, y: midY - CGFloat(samples[0]) * midY))
        for i in 1..<samples.count {
            let x = CGFloat(i) * stepWidth
            let amplitude = CGFloat(samples[i]) * midY
            path.addLine(to: CGPoint(x: x, y: midY - amplitude))
        }

        for i in stride(from: samples.count - 1, through: 0, by: -1) {
            let x = CGFloat(i) * stepWidth
            let amplitude = CGFloat(samples[i]) * midY
            path.addLine(to: CGPoint(x: x, y: midY + amplitude))
        }

        path.closeSubpath()
        return path
    }
}
