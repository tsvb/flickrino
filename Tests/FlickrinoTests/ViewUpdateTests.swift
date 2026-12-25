import AppKit
import FlickrKit
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import Flickrino

@MainActor
@Suite("View updates")
struct ViewUpdateTests {
    @Test("hasSelection follows the selection but only notifies when it flips")
    func hasSelectionNotifiesOnFlip() {
        let model = AppModel(libraryIndex: LibraryIndex(inMemory: true))
        #expect(!model.hasSelection)
        model.selection = ["1"]
        #expect(model.hasSelection)

        let notified = Mutex(false)
        withObservationTracking { _ = model.hasSelection } onChange: { notified.withLock { $0 = true } }
        model.selection = ["2"]
        model.selection.insert("3")
        #expect(model.hasSelection)
        #expect(!notified.withLock { $0 })

        model.selection = []
        #expect(!model.hasSelection)
        #expect(notified.withLock { $0 })
    }

    @Test("A column that fills its space never measures its content to find its own size")
    func fillingColumnSkipsContent() {
        let plain = Mutex(0)
        let filling = Mutex(0)
        _ = NSHostingView(rootView: MeasureProbe(onMeasure: { plain.withLock { $0 += 1 } }) { Color.clear }.frame(maxWidth: .infinity)).fittingSize
        _ = NSHostingView(rootView: MeasureProbe(onMeasure: { filling.withLock { $0 += 1 } }) { Color.clear }.fillsAvailableSpace()).fittingSize
        #expect(plain.withLock { $0 } > 0)
        #expect(filling.withLock { $0 } == 0)
    }

    @Test("A column that fills its space still gives its content all of it")
    func fillingColumnPlacesContent() {
        let size = Mutex(CGSize.zero)
        let host = NSHostingView(rootView: Color.clear
            .onGeometryChange(for: CGSize.self) { $0.size } action: { new in size.withLock { $0 = new } }
            .fillsAvailableSpace())
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        host.layoutSubtreeIfNeeded()
        #expect(size.withLock { $0 } == CGSize(width: 320, height: 500))
    }
}

private struct MeasureProbe: Layout {
    let onMeasure: @Sendable () -> Void

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        onMeasure()
        return CGSize(width: 50, height: 50)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
}
