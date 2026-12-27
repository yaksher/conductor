import SwiftUI

/// A photo tile keeps a steady size while the full image stays available in the preview sheet.
struct AttachmentThumbnail: View {
    let image: CGImage
    let name: String
    let height: CGFloat
    let expand: () -> Void

    var body: some View {
        Button(action: expand) {
            Color.tintPanel
                .overlay {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                }
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .contentShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expand \(name)")
        .help(name)
    }
}

/// Keep adjacent images together without filling a short message bubble or exceeding its proposed width.
struct AttachmentImageFlow: Layout {
    private let tileWidth: CGFloat = 170
    private let spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(width: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, layout.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                          anchor: .topLeading, proposal: ProposedViewSize(width: layout.tile, height: nil))
        }
    }

    private func arrangement(width: CGFloat?, subviews: Subviews) -> (size: CGSize, tile: CGFloat, origins: [CGPoint]) {
        let ideal = CGFloat(subviews.count) * (tileWidth + spacing) - spacing
        let available = min(max(0, width ?? ideal), max(0, ideal))
        let tile = min(tileWidth, available)
        var origins = [CGPoint]()
        var x: CGFloat = 0
        var y: CGFloat = 0
        var usedWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            if x > 0 && x + tile > available {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            let size = view.sizeThatFits(ProposedViewSize(width: tile, height: nil))
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x + tile)
            x += tile + spacing
        }
        return (CGSize(width: usedWidth, height: y + rowHeight), tile, origins)
    }
}
