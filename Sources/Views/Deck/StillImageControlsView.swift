import SwiftUI

struct StillImageControlsView: View {
    @ObservedObject var playerViewModel: PlayerViewModel

    private var rotationPeriod: Binding<Double> {
        Binding(
            get: { playerViewModel.stillImageRotationPeriod },
            set: { playerViewModel.setStillImageRotationPeriod($0) }
        )
    }

    private var zoomPercent: Binding<Double> {
        Binding(
            get: { playerViewModel.stillImageZoomPercent },
            set: { playerViewModel.setStillImageZoomPercent($0) }
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "rotate.right")
                    Text("ROTATE")
                    Spacer(minLength: 2)
                    Text(String(format: "%.1f s/turn", playerViewModel.stillImageRotationPeriod))
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.9))
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.white.opacity(0.55))

                Slider(value: rotationPeriod, in: 0.5...30, step: 0.5)
                    .controlSize(.mini)
                    .tint(.cyan)
                    .help("Rotation time per 360° turn")
            }
            .frame(minWidth: 90)

            Divider()
                .overlay(Color.white.opacity(0.08))

            Button {
                playerViewModel.toggleStillImageMirror()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.system(size: 14, weight: .medium))
                    Text("FLIP")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundColor(
                    playerViewModel.stillImageIsMirrored ? .cyan : .white.opacity(0.65)
                )
                .frame(minWidth: 38, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Flip horizontally")

            Divider()
                .overlay(Color.white.opacity(0.08))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                    Text("ZOOM")
                    Spacer(minLength: 2)
                    Text("\(Int(playerViewModel.stillImageZoomPercent.rounded()))%")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.9))
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.white.opacity(0.55))

                Slider(value: zoomPercent, in: 25...300, step: 5)
                    .controlSize(.mini)
                    .tint(.cyan)
                    .help("Image zoom percentage")
            }
            .frame(minWidth: 90)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.black.opacity(0.22))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
    }
}

struct PDFPageControlsView: View {
    @ObservedObject var playerViewModel: PlayerViewModel

    var body: some View {
        HStack(spacing: 4) {
            pageButton(
                icon: "chevron.left",
                help: "Previous PDF page",
                isEnabled: playerViewModel.canShowPreviousPDFPage,
                action: playerViewModel.showPreviousPDFPage
            )

            Group {
                if playerViewModel.isPDFPageLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("\(playerViewModel.pdfPageIndex + 1)/\(playerViewModel.pdfPageCount)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.9))
                }
            }
            .frame(minWidth: 36)

            pageButton(
                icon: "chevron.right",
                help: "Next PDF page",
                isEnabled: playerViewModel.canShowNextPDFPage,
                action: playerViewModel.showNextPDFPage
            )
        }
    }

    private func pageButton(
        icon: String,
        help: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.3)
        .help(help)
    }
}
