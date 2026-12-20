import SwiftUI

struct PlacedEntry: Identifiable {
    let page: Int
    let index: Int
    let entry: LaunchEntry

    var id: String { entry.id }
}

struct PageGridGeometry {
    let size: CGSize
    let cell: CGSize
    let columns: Int
    let topInset: CGFloat
    let sidePadding: CGFloat
    let columnGap: CGFloat
    let rowGap: CGFloat

    func center(page: Int, index: Int) -> CGPoint {
        let row = index / columns
        let column = index % columns
        let pageOffset = CGFloat(page) * size.width
        return CGPoint(
            x: pageOffset + sidePadding + CGFloat(column) * (cell.width + columnGap) + cell.width / 2,
            y: topInset + CGFloat(row) * (cell.height + rowGap) + cell.height / 2
        )
    }

    func position(for placed: PlacedEntry, indexMap: [String: PageStripReordering.Location]) -> CGPoint {
        if let location = indexMap[placed.id] {
            return center(page: location.page, index: location.index)
        }
        return center(page: placed.page, index: placed.index)
    }

    /// A slot is centered on its icon. Keep the current gap open through
    /// small reversals near a boundary, including the gap between two rows.
    func insertionIndex(at point: CGPoint, count: Int, rows: Int, previous: Int?) -> Int {
        let dx = cell.width + columnGap
        let dy = cell.height + rowGap
        let first = center(page: 0, index: 0)
        let row = min(max(Int(((point.y - first.y) / dy).rounded()), 0), rows - 1)
        let column = min(max(Int(((point.x - first.x) / dx).rounded()), 0), columns - 1)
        if let previous {
            let current = center(page: 0, index: previous)
            if abs(point.x - current.x) <= dx * 0.56 && abs(point.y - current.y) <= dy * 0.56 {
                return previous
            }
        }
        return min(row * columns + column, count)
    }
}

enum PageStripReordering {
    struct Location: Equatable {
        let page: Int
        let index: Int
    }

    static func locations(in pages: [[LaunchEntry]]) -> [String: Location] {
        var result: [String: Location] = [:]
        result.reserveCapacity(pages.reduce(0) { $0 + $1.count })
        for (page, entries) in pages.enumerated() {
            for (index, entry) in entries.enumerated() {
                result[entry.id] = Location(page: page, index: index)
            }
        }
        return result
    }

    static func preview(
        pages: [[LaunchEntry]], draggingID: String, target: (page: Int, index: Int), perPage: Int
    ) -> [[LaunchEntry]] {
        var result = pages
        guard let source = locations(in: pages)[draggingID] else { return result }
        let entry = result[source.page].remove(at: source.index)
        while target.page >= result.count { result.append([]) }
        let index = min(max(target.index, 0), result[target.page].count)
        result[target.page].insert(entry, at: index)
        cascadeOverflow(&result, perPage: perPage)
        return result
    }

    static func cascadeOverflow(_ layout: inout [[LaunchEntry]], perPage: Int) {
        var page = 0
        while page < layout.count {
            while layout[page].count > perPage {
                let overflow = layout[page].removeLast()
                if page + 1 >= layout.count { layout.append([]) }
                layout[page + 1].insert(overflow, at: 0)
            }
            page += 1
        }
    }
}

private struct FolderPanelMetrics {
    let cell: CGSize
    let columns: Int
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat
    let panelWidth: CGFloat
    let naturalPanelHeight: CGFloat
    let visiblePanelHeight: CGFloat

    var needsScroll: Bool {
        naturalPanelHeight > visiblePanelHeight + 0.5
    }
}

struct PagedLauncherView: View {
    @ObservedObject var model: LaunchModel
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var bus = LauncherBus.shared

    let pager: PagerController
    let size: CGSize
    let topInset: CGFloat
    var onLaunch: (String) -> Void
    var onDismiss: () -> Void

    @State private var pages: [[LaunchEntry]] = []
    @State private var previewPages: [[LaunchEntry]]?
    @State private var dragSource: PlacedEntry?
    private var draggingID: String? { dragSource?.id }
    @State private var lastPreview: PageStripReordering.Location?
    @State private var lastEdgeFlip = Date.distantPast

    @State private var presentedFolderID: String?
    @State private var folderReveal: CGFloat = 0
    @State private var folderSourceFrame: CGRect?
    @State private var folderDragID: String?
    @State private var folderDragPoint: CGPoint = .zero
    @State private var folderEjecting = false
    @State private var closingFromFolderEject = false
    @State private var lastFolderEjectPreviewKey: String?
    @State private var folderFrames: [String: CGRect] = [:]
    @State private var titleDraft = ""
    @State private var editingFolderTitle = false
    @FocusState private var folderTitleFocused: Bool

    private let sidePadding: CGFloat = 52
    private let columnGap: CGFloat = 16
    private let rowGap: CGFloat = 20
    private let canvasSpace = "paged-launcher"
    private let folderOpenAnimation = Animation.interpolatingSpring(mass: 0.82, stiffness: 250, damping: 28, initialVelocity: 0.14)
    private let folderCloseAnimation = Animation.interpolatingSpring(mass: 0.90, stiffness: 330, damping: 34, initialVelocity: 0)

    private var columns: Int { max(1, settings.columns) }
    private var rows: Int { max(1, settings.rows) }
    private var perPage: Int { max(1, columns * rows) }
    private var cellWidth: CGFloat {
        max(68, (size.width - 2 * sidePadding - CGFloat(columns - 1) * columnGap) / CGFloat(columns))
    }
    private var cellHeight: CGFloat {
        settings.iconSize + (settings.showLabels ? 36 : 10)
    }
    private var activePages: [[LaunchEntry]] { previewPages ?? pages }
    private var gridGeometry: PageGridGeometry {
        PageGridGeometry(size: size, cell: CGSize(width: cellWidth, height: cellHeight),
                         columns: columns, topInset: topInset, sidePadding: sidePadding,
                         columnGap: columnGap, rowGap: rowGap)
    }
    private var pageCount: Int { max(1, activePages.count) }
    private var navigablePageCount: Int {
        max(pageCount, pages.count + (draggingID == nil ? 0 : 1), 1)
    }
    // Reserve the edge-drop page without resizing the hosting view on pickup.
    private var stripPageCount: Int { max(pageCount, pages.count + 1) }
    private var clampedPage: Int {
        min(max(pager.state.targetPage, 0), navigablePageCount - 1)
    }

    private var placedEntries: [PlacedEntry] {
        pages.enumerated().flatMap { pageIndex, entries in
            entries.enumerated().map { itemIndex, entry in
                PlacedEntry(page: pageIndex, index: itemIndex, entry: entry)
            }
        }
    }

    var body: some View {
        let _ = FrameMeter.noteBody(.paged)
        let grid = gridGeometry
        let indexMap = PageStripReordering.locations(in: activePages)
        let entries = PageStripWindow.entries(
            from: placedEntries,
            activeLocations: indexMap,
            restingPage: pager.state.restingPage,
            draggingID: draggingID
        )
        let positions = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.id, grid.position(for: $0, indexMap: indexMap))
        })
        let folderProgress = effectiveFolderReveal

        ZStack(alignment: .topLeading) {
            PageStripRepresentable(
                pager: pager,
                size: size,
                pageCount: stripPageCount,
                hitTestingEnabled: model.openFolderID == nil && presentedFolderID == nil,
                excludedRects: [
                    CGRect(x: 0, y: 0, width: size.width, height: max(0, topInset - 4)),
                    CGRect(x: 0, y: size.height - 32, width: size.width, height: 32)
                ],
                content: PageStripContent(
                    model: model,
                    entries: entries,
                    appNames: Dictionary(uniqueKeysWithValues: entries.compactMap { placed in
                        placed.entry.appID.map { (placed.id, model.displayName(for: $0)) }
                    }),
                    positions: positions,
                    drag: pager.drag,
                    size: CGSize(width: CGFloat(stripPageCount) * size.width, height: size.height),
                    geometry: grid,
                    dragEnabled: model.openFolderID == nil && presentedFolderID == nil,
                    folderProgress: folderProgress,
                    onLaunch: onLaunch,
                    onDismiss: onDismiss,
                    onDragChanged: { entry, start, stripPoint in
                        let point = pager.viewportPoint(fromStrip: stripPoint)
                        if draggingID == nil { beginDrag(entry, start: start) }
                        updateDrag(at: point)
                    },
                    onDragEnded: { finishDrag(at: pager.viewportPoint(fromStrip: $0)) }
                )
            )
            .frame(width: size.width, height: size.height)
            .zIndex(0)

            if navigablePageCount > 1 {
                PageDotsView(state: pager.state, pageCount: pageCount, navigablePageCount: navigablePageCount,
                             onSelect: { pager.snap(to: $0) })
                    .position(x: size.width / 2, y: size.height - 16)
                    .zIndex(10)
                    .blur(radius: 8 * folderProgress)
                    .opacity(Double(1 - 0.82 * folderProgress))
                    .animation(.easeInOut(duration: 0.18), value: folderProgress)
            }

            if let folderID = presentedFolderID,
               let folder = currentFolder(folderID) {
                folderLayer(folder)
                    .zIndex(200)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .coordinateSpace(name: canvasSpace)
        .onAppear {
            pages = buildPages()
            previewPages = nil
            configurePager()
            updatePagerLock()
        }
        .onChange(of: model.displayEntries) { _, _ in
            guard draggingID == nil else { return }
            pages = buildPages()
            previewPages = nil
            configurePager()
        }
        .onChange(of: settings.columns) { _, _ in rebuildForGridChange() }
        .onChange(of: settings.rows) { _, _ in rebuildForGridChange() }
        .onChange(of: bus.resetTick) { _, _ in
            cancelDrag()
            pages = buildPages()
            configurePager()
            pager.jump(to: 0)
        }
        .onChange(of: size) { _, _ in configurePager() }
        .onChange(of: navigablePageCount) { _, _ in configurePager() }
        .onChange(of: draggingID) { _, _ in updatePagerLock() }
        .onChange(of: presentedFolderID) { _, _ in updatePagerLock() }
        .onChange(of: model.openFolderID) { _, newValue in
            if let newValue {
                presentFolder(newValue)
            } else {
                dismissPresentedFolder()
            }
            cancelDrag()
            updatePagerLock()
        }
    }

    private func configurePager() {
        pager.configure(pageWidth: size.width, pageCount: navigablePageCount)
    }

    private func updatePagerLock() {
        pager.isLocked = draggingID != nil
            || presentedFolderID != nil || model.openFolderID != nil
    }

    private func beginDrag(_ entry: LaunchEntry, start: CGPoint) {
        guard model.openFolderID == nil, presentedFolderID == nil,
              let location = locate(entry.id, in: pages) else { return }
        let center = gridGeometry.center(page: location.page, index: location.index)
        pager.beginDrag(id: entry.id, center: center, start: start)
        dragSource = PlacedEntry(page: location.page, index: location.index, entry: entry)
        lastPreview = .init(page: location.page, index: location.index)
        lastEdgeFlip = .distantPast
        configurePager()
        updatePagerLock()
    }

    private func updateDrag(at point: CGPoint, releasing: Bool = false) {
        guard let dragSource else { return }
        let previousPoint = pager.drag.pointer
        pager.trackDrag(at: point)
        if !releasing {
            let edgeMargin: CGFloat = 54
            if point.x < edgeMargin {
                flipPage(direction: -1)
            } else if point.x > size.width - edgeMargin {
                flipPage(direction: 1)
            }
        }

        let page = clampedPage
        let count = page < pages.count ? pages[page].count : 0
        let previous = lastPreview?.page == page ? lastPreview?.index : nil
        let grid = gridGeometry
        let index = grid.insertionIndex(at: point, count: count - (dragSource.page == page ? 1 : 0),
                                        rows: rows, previous: previous)
        let target = PageStripReordering.Location(page: page, index: index)
        let hover = folderHover(at: point, from: previousPoint, page: page, source: dragSource)
        if pager.drag.folderTargetID != hover.id { pager.drag.folderTargetID = hover.id }
        guard hover.id == nil, target != lastPreview else { return }

        if hover.approaching && !releasing {
            pager.drag.openGapOnPause(at: CACurrentMediaTime()) {
                previewInsertion(of: dragSource.id, at: target)
            }
        } else {
            previewInsertion(of: dragSource.id, at: target)
        }
    }

    private func previewInsertion(of draggingID: String, at target: PageStripReordering.Location) {
        lastPreview = target
        let preview = PageStripReordering.preview(pages: pages, draggingID: draggingID,
                                                   target: (target.page, target.index), perPage: perPage)
        pager.reflow(from: activePages, to: preview, geometry: gridGeometry)
        previewPages = preview
    }

    private func finishDrag(at point: CGPoint) {
        guard let draggingID else { return }
        // Mouse-up may arrive in a different cell from the last drag sample.
        updateDrag(at: point, releasing: true)
        let committed: [[LaunchEntry]]
        if let target = pager.drag.folderTargetID, commitMergeToModel(draggingID: draggingID, targetID: target) {
            committed = buildPages()
        } else {
            committed = clean(activePages)
            if committed != pages { model.commitPages(committed) }
        }
        pager.reflow(from: activePages, to: committed, geometry: gridGeometry, releasing: true)
        pages = committed
        previewPages = nil
        dragSource = nil
        lastPreview = nil
        configurePager()
        updatePagerLock()
    }

    private func cancelDrag() {
        pager.drag.cancel()
        dragSource = nil
        previewPages = nil
        lastPreview = nil
    }

    private var clampedFolderReveal: CGFloat {
        guard presentedFolderID != nil else { return 0 }
        return min(max(folderReveal, 0), 1)
    }

    private var effectiveFolderReveal: CGFloat {
        (folderEjecting || closingFromFolderEject) ? 0 : clampedFolderReveal
    }

    private func presentFolder(_ folderID: String) {
        folderDragID = nil
        folderEjecting = false
        closingFromFolderEject = false
        lastFolderEjectPreviewKey = nil
        editingFolderTitle = false
        folderSourceFrame = sourceFrame(forFolderID: folderID)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentedFolderID = folderID
            folderReveal = 0
        }

        DispatchQueue.main.async {
            guard presentedFolderID == folderID, model.openFolderID == folderID else { return }
            withAnimation(folderOpenAnimation) {
                folderReveal = 1
            }
        }
    }

    private func dismissPresentedFolder() {
        let closeFromEject = folderEjecting || closingFromFolderEject
        folderDragID = nil
        lastFolderEjectPreviewKey = nil
        editingFolderTitle = false

        guard let closingID = presentedFolderID else {
            folderEjecting = false
            closingFromFolderEject = false
            folderReveal = 0
            folderSourceFrame = nil
            return
        }

        if closeFromEject {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                folderReveal = 0
            }
        } else {
            folderEjecting = false
            withAnimation(folderCloseAnimation) {
                folderReveal = 0
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + (closeFromEject ? 0.18 : 0.34)) {
            guard model.openFolderID == nil, presentedFolderID == closingID else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                presentedFolderID = nil
                folderSourceFrame = nil
                folderReveal = 0
                folderEjecting = false
                closingFromFolderEject = false
                folderFrames = [:]
            }
        }
    }

    private func sourceFrame(forFolderID folderID: String) -> CGRect {
        let entryID = "folder:" + folderID
        if let located = locate(entryID, in: pages) {
            let center = gridGeometry.center(page: located.page, index: located.index)
            return pager.viewportRect(fromStrip: CGRect(
                x: center.x - cellWidth / 2,
                y: center.y - cellHeight / 2,
                width: cellWidth,
                height: cellHeight
            ))
        }
        return fallbackFolderSourceFrame
    }

    private var fallbackFolderSourceFrame: CGRect {
        CGRect(x: size.width / 2 - 40, y: size.height / 2 - 40, width: 80, height: 80)
    }

    private func flipPage(direction: Int) {
        guard Date().timeIntervalSince(lastEdgeFlip) > 0.55 else { return }
        let next = min(max(clampedPage + direction, 0), navigablePageCount - 1)
        guard next != clampedPage else { return }
        pager.snap(to: next)
        lastEdgeFlip = Date()
    }

    private func targetSlot(for point: CGPoint) -> (page: Int, index: Int) {
        let page = clampedPage
        let column = min(max(Int((point.x - sidePadding + columnGap / 2) / (cellWidth + columnGap)), 0), columns - 1)
        let row = min(max(Int((point.y - topInset) / (cellHeight + rowGap)), 0), rows - 1)
        let slot = row * columns + column
        let count = page < activePages.count ? activePages[page].count : 0
        return (page, min(slot, count))
    }

    private func folderHover(at point: CGPoint, from previous: CGPoint, page: Int, source: PlacedEntry)
        -> (id: String?, approaching: Bool) {
        guard case .app = source.entry, activePages.indices.contains(page) else { return (nil, false) }
        let grid = gridGeometry
        let entries = activePages[page]
        let index = grid.insertionIndex(at: point, count: entries.count, rows: rows, previous: nil)
        guard index < entries.count, entries[index].id != source.id else { return (nil, false) }
        let center = grid.center(page: 0, index: index)
        let radius = settings.iconSize * 0.40
        let dx = point.x - center.x
        let dy = point.y - center.y + (settings.showLabels ? 12 : 0)
        if abs(dx) < radius && abs(dy) < radius { return (entries[index].id, false) }
        // A reversal away from the icon should open the gap immediately.
        let approaching = point == previous
            || abs(dy) < radius && dx * (point.x - previous.x) < 0
            || abs(dx) < radius && dy * (point.y - previous.y) < 0
        return (nil, approaching)
    }

    private func commitMergeToModel(draggingID: String, targetID: String) -> Bool {
        guard let draggedAppID = appID(from: draggingID), draggedAppID != appID(from: targetID) else {
            return false
        }

        if let targetAppID = appID(from: targetID) {
            return model.createFolder(appID: draggedAppID, with: targetAppID)
        }

        if let targetFolderID = folderID(from: targetID) {
            return model.addApp(draggedAppID, toFolder: targetFolderID)
        }

        return false
    }

    private func appID(from entryID: String) -> String? {
        guard entryID.hasPrefix("app:") else { return nil }
        return String(entryID.dropFirst(4))
    }

    private func folderID(from entryID: String) -> String? {
        guard entryID.hasPrefix("folder:") else { return nil }
        return String(entryID.dropFirst(7))
    }

    private func removeEntry(_ id: String, from pages: inout [[LaunchEntry]]) -> LaunchEntry? {
        for pageIndex in pages.indices {
            if let entryIndex = pages[pageIndex].firstIndex(where: { $0.id == id }) {
                return pages[pageIndex].remove(at: entryIndex)
            }
        }
        return nil
    }

    private func locate(_ id: String, in layout: [[LaunchEntry]]) -> (page: Int, index: Int)? {
        for pageIndex in layout.indices {
            if let entryIndex = layout[pageIndex].firstIndex(where: { $0.id == id }) {
                return (pageIndex, entryIndex)
            }
        }
        return nil
    }

    private func cascadeOverflow(_ layout: inout [[LaunchEntry]]) {
        PageStripReordering.cascadeOverflow(&layout, perPage: perPage)
    }

    private func clean(_ layout: [[LaunchEntry]]) -> [[LaunchEntry]] {
        var result = layout.filter { !$0.isEmpty }
        if result.isEmpty { result = [[]] }
        cascadeOverflow(&result)
        return result
    }

    private func buildPages() -> [[LaunchEntry]] {
        let visible = model.displayEntries
        let byID = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        var used = Set<String>()
        var result: [[LaunchEntry]] = []

        for ids in model.pageArrangement {
            var page: [LaunchEntry] = []
            for id in ids where !used.contains(id) {
                if let entry = byID[id] {
                    page.append(entry)
                    used.insert(id)
                }
            }
            if !page.isEmpty {
                result.append(page)
            }
        }

        for entry in visible where !used.contains(entry.id) {
            if result.isEmpty || result[result.count - 1].count >= perPage {
                result.append([])
            }
            result[result.count - 1].append(entry)
            used.insert(entry.id)
        }

        return clean(result)
    }

    private func rebuildForGridChange() {
        guard draggingID == nil else { return }
        pages = buildPages()
        previewPages = nil
        configurePager()
    }

    private func currentFolder(_ id: String) -> FolderRecord? {
        model.entries.compactMap(\.folder).first { $0.id == id }
    }

    // MARK: - Folder Layer

    @ViewBuilder private func folderLayer(_ folder: FolderRecord) -> some View {
        let apps = model.apps(in: folder)
        let metrics = folderPanelMetrics(appCount: apps.count)
        let progress = effectiveFolderReveal
        let sourceFrame = folderSourceFrame ?? fallbackFolderSourceFrame
        let targetCenter = CGPoint(x: size.width / 2, y: size.height / 2)
        let sourceCenter = CGPoint(x: sourceFrame.midX, y: sourceFrame.midY)
        let contentHeight = metrics.visiblePanelHeight + 42
        let initialScale = min(
            0.22,
            max(0.075, min(sourceFrame.width / max(metrics.panelWidth, 1), sourceFrame.height / max(contentHeight, 1)))
        )
        let zoomScale = initialScale + (1 - initialScale) * progress
        let zoomOffset = CGSize(
            width: (sourceCenter.x - targetCenter.x) * (1 - progress),
            height: (sourceCenter.y - targetCenter.y) * (1 - progress)
        )
        let panelOpacity = min(1, progress * 1.35)

        ZStack {
            Color.black.opacity(Double(0.62 * progress))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { closeFolder() }
                .animation(.easeOut(duration: 0.18), value: folderEjecting)

            VStack(spacing: 16) {
                folderTitle(folder)

                GlassEffectContainer(spacing: 0) {
                    ScrollView(.vertical, showsIndicators: metrics.needsScroll) {
                        folderGrid(apps: apps, folder: folder, metrics: metrics)
                    }
                    .frame(width: metrics.panelWidth, height: metrics.visiblePanelHeight)
                    .clipped()
                    .glassEffect(.regular.tint(Color.black.opacity(0.18)).interactive(false), in: .rect(cornerRadius: 28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.58),
                                        Color.white.opacity(0.18),
                                        Color.black.opacity(0.24)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 2.2)
                            .blur(radius: 1.3)
                            .mask(
                                LinearGradient(
                                    colors: [.white, .clear],
                                    startPoint: .topLeading,
                                    endPoint: .center
                                )
                            )
                    )
                    .shadow(color: .white.opacity(0.12), radius: 2, y: -1)
                    .shadow(color: .black.opacity(0.46), radius: 34, y: 16)
                }
            }
            .padding(.horizontal, 56)
            .opacity(Double(panelOpacity))
            .scaleEffect(zoomScale, anchor: .center)
            .offset(zoomOffset)
            .animation(.easeOut(duration: 0.18), value: folderEjecting)
            .animation(.easeOut(duration: 0.18), value: closingFromFolderEject)

            if let folderDragID {
                AppIconView(model: model, appID: folderDragID, onLaunch: { _ in })
                    .frame(width: metrics.cell.width, height: metrics.cell.height)
                    .scaleEffect(1.16)
                    .shadow(color: .black.opacity(0.46), radius: 16, y: 8)
                    .position(folderDragPoint)
                    .allowsHitTesting(false)
            }
        }
        .onPreferenceChange(CellFramePreference.self) { folderFrames = $0 }
    }

    private func folderPanelMetrics(appCount: Int) -> FolderPanelMetrics {
        let icon = min(settings.iconSize, 86)
        let cell = CGSize(width: icon + 26, height: icon + 38)
        let columns = min(10, max(1, appCount))
        let rows = max(1, Int(ceil(Double(appCount) / Double(columns))))
        let horizontalSpacing: CGFloat = 18
        let verticalSpacing: CGFloat = 18
        let panelWidth = min(
            size.width - 112,
            max(560, CGFloat(columns) * cell.width + CGFloat(columns - 1) * horizontalSpacing + 54)
        )
        let naturalPanelHeight = CGFloat(rows) * cell.height + CGFloat(rows - 1) * verticalSpacing + 42
        let maxPanelHeight = max(240, size.height - 220)
        let visiblePanelHeight = min(naturalPanelHeight, maxPanelHeight)

        return FolderPanelMetrics(
            cell: cell,
            columns: columns,
            horizontalSpacing: horizontalSpacing,
            verticalSpacing: verticalSpacing,
            panelWidth: panelWidth,
            naturalPanelHeight: naturalPanelHeight,
            visiblePanelHeight: visiblePanelHeight
        )
    }

    private func folderGrid(apps: [AppRecord], folder: FolderRecord, metrics: FolderPanelMetrics) -> some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.fixed(metrics.cell.width), spacing: metrics.horizontalSpacing),
                count: metrics.columns
            ),
            spacing: metrics.verticalSpacing
        ) {
            ForEach(apps, id: \.id) { app in
                folderAppCell(app: app, folder: folder, cell: metrics.cell)
            }
        }
        .padding(.horizontal, 27)
        .padding(.vertical, 21)
        .frame(width: metrics.panelWidth)
    }

    private func currentExpandedFolderPanelRect() -> CGRect? {
        guard let folderID = presentedFolderID,
              let folder = currentFolder(folderID) else { return nil }
        let metrics = folderPanelMetrics(appCount: model.apps(in: folder).count)
        return CGRect(
            x: (size.width - metrics.panelWidth) / 2,
            y: (size.height - metrics.visiblePanelHeight) / 2,
            width: metrics.panelWidth,
            height: metrics.visiblePanelHeight
        )
    }

    private func currentCollapsedFolderHitRect() -> CGRect? {
        guard let folderID = presentedFolderID else { return nil }
        let source = folderSourceFrame ?? sourceFrame(forFolderID: folderID)
        let side = max(44, settings.iconSize)
        return CGRect(
            x: source.midX - side / 2,
            y: source.midY - side / 2,
            width: side,
            height: side
        )
    }

    @ViewBuilder private func folderTitle(_ folder: FolderRecord) -> some View {
        if editingFolderTitle {
            TextField("", text: $titleDraft)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
                .frame(width: 230)
                .focused($folderTitleFocused)
                .onAppear { folderTitleFocused = true }
                .onSubmit {
                    model.renameFolder(folder.id, to: titleDraft)
                    editingFolderTitle = false
                }
        } else {
            Text(folder.name)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
                .shadow(color: .black.opacity(0.42), radius: 6, y: 2)
                .onTapGesture {
                    titleDraft = folder.name
                    editingFolderTitle = true
                }
        }
    }

    private func folderAppCell(app: AppRecord, folder: FolderRecord, cell: CGSize) -> some View {
        AppIconView(model: model, appID: app.id, onLaunch: onLaunch)
            .frame(width: cell.width, height: cell.height)
            .opacity(folderDragID == app.id ? 0.28 : 1)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: CellFramePreference.self,
                        value: ["app:" + app.id: proxy.frame(in: .named(canvasSpace))]
                    )
                }
            )
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named(canvasSpace))
                    .onChanged { value in
                        folderDragID = app.id
                        folderDragPoint = value.location
                        let shouldEject = !isInsideFolderPanel(value.location)
                        if shouldEject != folderEjecting {
                            withAnimation(.easeOut(duration: 0.18)) {
                                folderEjecting = shouldEject
                            }
                        }
                        updateFolderEjectPreview(appID: app.id, at: value.location)
                    }
                    .onEnded { value in
                        finishFolderDrag(appID: app.id, folder: folder, at: value.location)
                    }
            )
            .contextMenu {
                Button("打开") { onLaunch(app.id) }
                Button("移出文件夹") {
                    model.removeFromFolder(appID: app.id, folderID: folder.id)
                    pages = buildPages()
                    if model.apps(in: folder).count <= 1 { closeFolder() }
                }
            }
    }

    private func isInsideFolderCells(_ point: CGPoint) -> Bool {
        folderFrames.contains { key, rect in
            key.hasPrefix("app:") && rect.insetBy(dx: -48, dy: -48).contains(point)
        }
    }

    private func isInsideFolderPanel(_ point: CGPoint) -> Bool {
        if folderEjecting || closingFromFolderEject || effectiveFolderReveal < 0.5 {
            guard let collapsed = currentCollapsedFolderHitRect() else {
                return isInsideFolderCells(point)
            }
            return collapsed.contains(point)
        }

        guard let panel = currentExpandedFolderPanelRect() else {
            return isInsideFolderCells(point)
        }
        return panel.insetBy(dx: -30, dy: -58).contains(point)
    }

    private func finishFolderDrag(appID: String, folder: FolderRecord, at point: CGPoint) {
        defer {
            folderDragID = nil
            if !closingFromFolderEject {
                folderEjecting = false
            }
            lastFolderEjectPreviewKey = nil
        }

        let sourceKey = "app:" + appID
        if isInsideFolderPanel(point),
           let hit = folderFrames.first(where: {
               $0.key.hasPrefix("app:") && $0.key != sourceKey && $0.value.contains(point)
           }) {
            previewPages = nil
            let targetID = String(hit.key.dropFirst(4))
            guard let source = folder.appIDs.firstIndex(of: appID),
                  let target = folder.appIDs.firstIndex(of: targetID) else { return }
            let insertAfter = point.x > hit.value.midX
            model.reorderInFolder(folder.id, from: source, to: insertAfter ? target + 1 : target)
            return
        }

        if isInsideFolderPanel(point) {
            previewPages = nil
            return
        }

        model.detachFromFolderForLayout(appID: appID, folderID: folder.id)
        closingFromFolderEject = true
        model.openFolderID = nil
        pages = buildPages()

        var layout = pages
        let entry = LaunchEntry.app(appID)

        var target = targetSlot(for: point)
        while target.page >= layout.count { layout.append([]) }
        target.index = min(max(target.index, 0), layout[target.page].count)
        layout[target.page].insert(entry, at: target.index)
        cascadeOverflow(&layout)
        let committed = clean(layout)
        pages = committed
        previewPages = nil
        model.commitPages(committed)
    }

    private func updateFolderEjectPreview(appID: String, at point: CGPoint) {
        guard folderDragID == appID else { return }

        if isInsideFolderPanel(point) {
            previewPages = nil
            lastFolderEjectPreviewKey = nil
            return
        }

        let target = targetSlot(for: point)
        let key = "\(target.page):\(target.index)"
        guard key != lastFolderEjectPreviewKey else { return }
        lastFolderEjectPreviewKey = key

        var layout = pages
        _ = removeEntry("app:" + appID, from: &layout)
        while target.page >= layout.count { layout.append([]) }
        let insertIndex = min(max(target.index, 0), layout[target.page].count)
        layout[target.page].insert(.app(appID), at: insertIndex)
        cascadeOverflow(&layout)

        let preview = clean(layout)
        pager.reflow(from: activePages, to: preview, geometry: gridGeometry)
        previewPages = preview
    }

    private func closeFolder() {
        model.openFolderID = nil
    }
}
