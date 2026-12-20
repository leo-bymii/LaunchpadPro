import AppKit
import Observation
import QuartzCore
import SwiftUI

/// Only the tile being moved observes its position. Pointer samples never
/// invalidate the grid or replace the hosting view that owns the gesture.
@MainActor @Observable
final class PageIconMotion {
    var center: CGPoint?
    var lifted = false
    var inFront = false
    var isFolderTarget = false
}

@MainActor
final class PageDragMotion {
    private struct Move {
        let x: SnapSpring
        let y: SnapSpring

        init(from: CGPoint, to: CGPoint, velocity: CGPoint, time: TimeInterval) {
            let tuning = PagerTuning(stiffness: 680, dampingRatio: 0.82)
            x = SnapSpring(from: from.x, to: to.x, velocity: velocity.x, time: time, tuning: tuning)
            y = SnapSpring(from: from.y, to: to.y, velocity: velocity.y, time: time, tuning: tuning)
        }
    }

    private var icons: [String: PageIconMotion] = [:]
    private var moves: [String: Move] = [:]
    private(set) var draggedID: String?
    private var grabOffset = CGSize.zero
    private(set) var pointer = CGPoint.zero
    private var pendingGap: (time: TimeInterval, open: () -> Void)?

    var folderTargetID: String? {
        didSet {
            if let oldValue { icons[oldValue]?.isFolderTarget = false }
            if let folderTargetID { icons[folderTargetID]?.isFolderTarget = true }
        }
    }
    var needsFrames: Bool { draggedID != nil || !moves.isEmpty }

    func icon(for id: String) -> PageIconMotion {
        if let icon = icons[id] { return icon }
        let icon = PageIconMotion()
        icons[id] = icon
        return icon
    }

    func retainEntries(_ entries: [PlacedEntry]) {
        let ids = Set(entries.map(\.id))
        icons = icons.filter { ids.contains($0.key) }
        moves = moves.filter { ids.contains($0.key) }
    }

    func begin(id: String, center: CGPoint, start: CGPoint, stripX: CGFloat) {
        let icon = icon(for: id)
        let origin = icon.center ?? center
        moves[id] = nil
        draggedID = id
        grabOffset = CGSize(width: origin.x - start.x, height: origin.y - start.y)
        icon.inFront = true
        icon.lifted = true
        track(CGPoint(x: start.x - stripX, y: start.y), stripX: stripX)
    }

    // Approaching an icon along its centerline must leave it available
    // for a folder drop. Open a gap when the pointer rests between icons.
    func openGapOnPause(at time: TimeInterval, _ open: @escaping () -> Void) {
        if pendingGap == nil { pendingGap = (time, open) }
    }

    func track(_ point: CGPoint, stripX: CGFloat) {
        if point != pointer { pendingGap = nil }
        pointer = point
        guard let draggedID else { return }
        let center = CGPoint(x: point.x + stripX + grabOffset.width, y: point.y + grabOffset.height)
        let icon = icons[draggedID]
        if icon?.center != center { icon?.center = center }
    }

    /// Retarget from the last displayed position, carrying the current
    /// velocity across reversals. A drop also animates an unchanged slot.
    func reflow(from old: [[LaunchEntry]], to new: [[LaunchEntry]], geometry: PageGridGeometry,
                releasing: Bool = false, time: TimeInterval) {
        let before = PageStripReordering.locations(in: old)
        let after = PageStripReordering.locations(in: new)
        let releasedID = releasing ? draggedID : nil
        if releasing {
            pendingGap = nil
            if let draggedID { icons[draggedID]?.lifted = false }
            draggedID = nil
            folderTargetID = nil
        }
        for (id, destination) in after {
            guard id != draggedID, let origin = before[id], let icon = icons[id],
                  origin != destination || id == releasedID else { continue }
            let start = icon.center ?? geometry.center(page: origin.page, index: origin.index)
            let end = geometry.center(page: destination.page, index: destination.index)
            let previous = moves[id]
            let velocity = CGPoint(x: previous?.x.sample(at: time).velocity ?? 0,
                                   y: previous?.y.sample(at: time).velocity ?? 0)
            icon.center = start
            moves[id] = Move(from: start, to: end, velocity: velocity, time: time)
        }
    }

    func tick(time: TimeInterval, stripX: CGFloat) {
        if draggedID != nil { track(pointer, stripX: stripX) }
        if let pendingGap, time - pendingGap.time >= 0.065 {
            self.pendingGap = nil
            pendingGap.open()
        }
        for (id, move) in moves {
            let x = move.x.sample(at: time)
            let y = move.y.sample(at: time)
            if move.x.isSettled(x), move.y.isSettled(y) {
                icons[id]?.center = nil
                icons[id]?.inFront = false
                moves[id] = nil
            } else {
                icons[id]?.center = CGPoint(x: x.position, y: y.position)
            }
        }
    }

    func cancel() {
        pendingGap = nil
        folderTargetID = nil
        if let draggedID {
            icons[draggedID]?.center = nil
            icons[draggedID]?.lifted = false
            icons[draggedID]?.inFront = false
        }
        draggedID = nil
        for id in moves.keys {
            icons[id]?.center = nil
            icons[id]?.inFront = false
        }
        moves.removeAll()
    }
}

struct PageStripEntryPlacement: ViewModifier {
    let position: CGPoint
    let motion: PageIconMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(motion.lifted ? 1.10 : 1)
            .shadow(color: .black.opacity(motion.lifted ? 0.32 : 0), radius: 12, y: 7)
            .animation(.spring(response: 0.19, dampingFraction: 0.82), value: motion.lifted)
            .position(motion.center ?? position)
            .zIndex(motion.inFront ? 2 : 1)
            .transition(.identity)
            .transaction { $0.animation = nil }
    }
}

enum PageStripWindow {
    static func entries(
        from entries: [PlacedEntry],
        activeLocations: [String: PageStripReordering.Location],
        restingPage: Int,
        draggingID: String?
    ) -> [PlacedEntry] {
        let pages = (restingPage - 2)...(restingPage + 2)
        return entries.filter { placed in
            if placed.id == draggingID || pages.contains(placed.page) { return true }
            guard let active = activeLocations[placed.id] else { return false }
            return pages.contains(active.page)
        }
    }
}

@MainActor
final class PageStripContainerView: NSView {
    var hitTestingEnabled = true
    var excludedRects: [CGRect] = []
    private(set) var hostingView: StripHostingView?
    var lastSignature: PageStripContent.RenderSignature?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {}

    private(set) var store: PageStripStore?

    func install(content: PageStripContent, size: CGSize) {
        let store = PageStripStore(content: content)
        self.store = store
        let host = StripHostingView(rootView: PageStripRoot(store: store))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: size)
        addSubview(host)
        hostingView = host
    }

    func setStripX(_ x: CGFloat) {
        guard bounds.origin.x != x else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setBoundsOrigin(CGPoint(x: x, y: 0))
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hitTestingEnabled else { return nil }
        let local = convert(point, from: superview)
        let viewport = CGPoint(x: local.x - bounds.origin.x, y: local.y - bounds.origin.y)
        guard CGRect(origin: .zero, size: bounds.size).contains(viewport),
              !excludedRects.contains(where: { $0.contains(viewport) }) else { return nil }
        return super.hitTest(point)
    }
}

/// The strip's hosting view is created once; later content arrives through this
/// store so SwiftUI diffs it as an ordinary in-graph update instead of a
/// rootView replacement (which cut in-flight reflow springs).
@MainActor
final class PageStripStore: ObservableObject {
    @Published var content: PageStripContent
    init(content: PageStripContent) { self.content = content }
}

struct PageStripRoot: View {
    @ObservedObject var store: PageStripStore
    var body: some View { store.content }
}

@MainActor
final class StripHostingView: NSHostingView<PageStripRoot> {
    override var acceptsFirstResponder: Bool { false }
}

struct PageStripRepresentable: NSViewRepresentable {
    let pager: PagerController
    let size: CGSize
    let pageCount: Int
    let hitTestingEnabled: Bool
    let excludedRects: [CGRect]
    var content: PageStripContent

    func makeCoordinator() -> PagerController { pager }

    func makeNSView(context: Context) -> PageStripContainerView {
        let view = PageStripContainerView(frame: CGRect(origin: .zero, size: size))
        var root = content
        root.dimAnimated = !context.transaction.disablesAnimations
        view.install(content: root, size: stripSize)
        view.lastSignature = root.renderSignature
        view.hitTestingEnabled = hitTestingEnabled
        view.excludedRects = excludedRects
        pager.attach(view)
        return view
    }

    func updateNSView(_ view: PageStripContainerView, context: Context) {
        view.hostingView?.frame = CGRect(origin: .zero, size: stripSize)
        view.hitTestingEnabled = hitTestingEnabled
        view.excludedRects = excludedRects
        var root = content
        root.dimAnimated = !context.transaction.disablesAnimations
        // Only hand over content when something the strip renders has changed.
        let signature = root.renderSignature
        guard signature != view.lastSignature else { return }
        root.drag.retainEntries(root.entries)
        view.lastSignature = signature
        withTransaction(context.transaction) {
            view.store?.content = root
        }
    }

    static func dismantleNSView(_ view: PageStripContainerView, coordinator: PagerController) {
        coordinator.detach(view)
    }

    private var stripSize: CGSize {
        CGSize(width: CGFloat(max(1, pageCount)) * size.width, height: size.height)
    }
}

struct PageStripContent: View {
    let model: LaunchModel
    let entries: [PlacedEntry]
    let appNames: [String: String]
    let positions: [String: CGPoint]
    let drag: PageDragMotion
    let size: CGSize
    let geometry: PageGridGeometry
    private var cell: CGSize { geometry.cell }
    let dragEnabled: Bool
    let folderProgress: CGFloat
    var dimAnimated = true
    var onLaunch: (String) -> Void
    var onDismiss: () -> Void
    var onDragChanged: (LaunchEntry, CGPoint, CGPoint) -> Void
    var onDragEnded: (CGPoint) -> Void

    struct RenderSignature: Equatable {
        // Committing a preview changes storage order, but the mounted
        // tiles already have the right coordinates. Keep their graph intact.
        let entries: Set<LaunchEntry>
        let positions: [String: CGPoint]
        let appNames: [String: String]
        let dragEnabled: Bool
        let folderProgress: CGFloat
        let size: CGSize
        let cell: CGSize
        let dimAnimated: Bool
    }

    var renderSignature: RenderSignature {
        RenderSignature(
            entries: Set(entries.map(\.entry)),
            positions: positions,
            appNames: appNames,
            dragEnabled: dragEnabled,
            folderProgress: folderProgress,
            size: size,
            cell: cell,
            dimAnimated: dimAnimated
        )
    }

    var body: some View {
        let _ = FrameMeter.noteBody(.strip)
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }

            ForEach(entries) { placed in
                let motion = drag.icon(for: placed.id)
                LauncherEntryView(
                    model: model,
                    entry: placed.entry,
                    appName: appNames[placed.id],
                    cell: cell,
                    isDragging: false,
                    isFolderTarget: motion.isFolderTarget,
                    onLaunch: onLaunch
                )
                .equatable()
                .highPriorityGesture(dragGesture(placed.entry), including: dragEnabled ? .all : .none)
                .frame(width: cell.width, height: cell.height)
                .modifier(PageStripEntryPlacement(
                    position: positions[placed.id] ?? geometry.center(page: placed.page, index: placed.index),
                    motion: motion
                ))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(name: "page-strip")
        .blur(radius: 18 * folderProgress)
        .saturation(Double(1 - 0.28 * folderProgress))
        .brightness(Double(-0.16 * folderProgress))
        .opacity(Double(1 - 0.58 * folderProgress))
        .animation(dimAnimated ? .easeInOut(duration: 0.20) : nil, value: folderProgress)
        .ignoresSafeArea()
    }

    private func dragGesture(_ entry: LaunchEntry) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("page-strip"))
            .onChanged { onDragChanged(entry, $0.startLocation, $0.location) }
            .onEnded { onDragEnded($0.location) }
    }
}

struct PageDotsView: View {
    let state: PagerState
    let pageCount: Int
    let navigablePageCount: Int
    var onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<navigablePageCount, id: \.self) { index in
                Circle()
                    .fill(.white.opacity(index == state.targetPage ? 0.94 : (index >= pageCount ? 0.18 : 0.36)))
                    .frame(width: 7, height: 7)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelect(index) }
            }
        }
    }
}
