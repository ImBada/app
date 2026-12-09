import CoreGraphics

/// At most two single-line tag rows; reserve an ellipsis when tags overflow.
enum PlaylistSearchTagLayout {
    struct Arrangement: Equatable {
        /// One frame per tag; nil for tags that do not fit.
        var tags: [CGRect?]
        /// Where the ellipsis goes, when tags were left out.
        var marker: CGRect?
        var size: CGSize
    }

    /// Places tags of the given sizes in `width`, the last of `sizes` being the ellipsis.
    static func arrange(sizes: [CGSize], marker: CGSize, width: CGFloat, spacing: CGFloat) -> Arrangement {
        let width = max(0, width)
        let sizes = sizes + [marker]
        let tagCount = sizes.count - 1
        var frames = [CGRect?](repeating: nil, count: sizes.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        var row = 1

        func place(_ index: Int, width available: CGFloat) {
            let size = CGSize(width: max(0, min(sizes[index].width, available)), height: sizes[index].height)
            frames[index] = CGRect(x: x, y: y, width: size.width, height: size.height)
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }

        for index in 0..<tagCount {
            let ideal = sizes[index]
            if row == 1 && x > 0 && x + ideal.width > width {
                row = 2
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            if row == 2 {
                let remainingWidth = sizes[index..<tagCount].reduce(CGFloat.zero) { $0 + $1.width }
                    + CGFloat(tagCount - index - 1) * spacing
                if x + remainingWidth > width && index < tagCount - 1 {
                    let available = width - x - marker.width - spacing
                    if available < min(ideal.width, 20) {
                        place(tagCount, width: width - x)
                        break
                    }
                    place(index, width: available)
                    if ideal.width > available {
                        place(tagCount, width: width - x)
                        break
                    }
                    continue
                }
            }
            place(index, width: width - x)
        }
        return Arrangement(tags: Array(frames.prefix(tagCount)), marker: frames[tagCount],
                           size: CGSize(width: width.isFinite ? width : usedWidth, height: y + rowHeight))
    }
}
