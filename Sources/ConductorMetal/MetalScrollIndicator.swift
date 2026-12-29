import AppKit

/// Position in a top-origin document. The units can be pixels or fractional rows.
struct MetalScrollIndicator {
    let start: CGFloat
    let visible: CGFloat
    let total: CGFloat

    func frame(in viewport: Rect) -> Rect? {
        let track = viewport.height - 8
        guard track >= 12, viewport.width >= 9, start.isFinite, visible > 0,
              total.isFinite, total > visible else { return nil }
        let height = min(track - 4, max(24, track * visible / total))
        let fraction = min(1, max(0, start / (total - visible)))
        return Rect(x: viewport.maxX - 9, y: viewport.minY + 4 + fraction * (track - height),
                    width: 4, height: height)
    }
}

extension Canvas {
    func scrollIndicator(in viewport: Rect, offset: CGFloat, limit: CGFloat) {
        let position = MetalScrollIndicator(start: offset, visible: viewport.height, total: viewport.height + limit)
        if let frame = position.frame(in: viewport) { box(frame, faint, 2) }
    }
}
