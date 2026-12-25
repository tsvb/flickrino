import SwiftUI

/// Wraps children onto as many lines as they need — SwiftUI has no built-in flow layout.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    struct Cache {
        var sizes: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if cache.sizes.count != subviews.count {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        // An unbounded proposal must not become an unbounded result — returning a
        // non-finite size from here aborts the AppKit display cycle.
        let proposed = proposal.width ?? .infinity
        let width = proposed.isFinite ? max(0, proposed) : 320
        var x: CGFloat = 0
        var rowHeight: CGFloat = 0
        var total: CGFloat = 0

        for size in cache.sizes {
            let itemWidth = min(size.width, width)
            if x + itemWidth > width, x > 0 {
                total += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += itemWidth + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: total + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.sizes.count != subviews.count {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        let maxWidth = max(0, bounds.width)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size = cache.sizes[index]
            let clampedWidth = min(size.width, maxWidth)
            if x + clampedWidth > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: clampedWidth, height: size.height)
            )
            x += clampedWidth + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

extension View {
    /// Takes whatever space is offered and answers size questions without consulting the content.
    ///
    /// A window column asks its content for a minimum size on nearly every update. A scroll view can
    /// only answer by laying out what it scrolls, although that has no bearing on the column's size.
    func fillsAvailableSpace() -> some View {
        FillLayout { self }
    }
}

/// `.frame(maxWidth: .infinity)` is not enough here: SwiftUI still measures the content when it looks
/// for alignment guides, so this reports none.
private struct FillLayout: Layout {
    /// Only used where no size is offered at all.
    private static let idealSize = CGSize(width: 340, height: 480)

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: Self.idealSize)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    func explicitAlignment(
        of guide: HorizontalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? { nil }

    func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? { nil }
}

struct TagCloud: View {
    let tags: [String]
    var existing: Set<String> = []

    private var uniqueTags: [String] {
        var seen = Set<String>()
        seen.reserveCapacity(tags.count)
        var result: [String] = []
        result.reserveCapacity(tags.count)
        for tag in tags where seen.insert(tag).inserted {
            result.append(tag)
        }
        return result
    }

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(uniqueTags, id: \.self) { tag in
                let isExisting = existing.contains(tag)
                Text(tag)
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        isExisting ? Color.secondary.opacity(0.18) : Color.accentColor.opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(isExisting ? .secondary : .primary)
            }
        }
    }
}
