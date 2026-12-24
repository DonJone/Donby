import SwiftUI
import Combine
import AppKit
import QuartzCore
import DonbyCore
import DonbyNetwork

public struct HomeShelfSection: Equatable {
    public enum Kind: Equatable {
        case library
        case landscape
        case poster
    }

    public let id: String
    public let title: String
    public let kind: Kind
    public let items: [EmbyItem]
    public let library: EmbyItem?
    public let countsByLibrary: [String: Int]

    public init(
        id: String,
        title: String,
        kind: Kind,
        items: [EmbyItem],
        library: EmbyItem? = nil,
        countsByLibrary: [String: Int] = [:]
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.items = items
        self.library = library
        self.countsByLibrary = countsByLibrary
    }
}

@MainActor
private final class NativeHomeShelfView: FlippedLayerHostView, NSCollectionViewDataSource, NSCollectionViewPrefetching, NativeCardActionDelegate {
    let sectionId: String
    let kind: HomeShelfSection.Kind

    private let titleLayer: CATextLayer = {
        let layer = CATextLayer()
        layer.font = NSFont.systemFont(ofSize: 17, weight: .bold)
        layer.fontSize = 17
        layer.contentsScale = 2.0
        layer.truncationMode = .end
        layer.isWrapped = false
        layer.alignmentMode = .left
        layer.isOpaque = false
        return layer
    }()

    private let moreButton = NSButton(frame: .zero)
    private let horizontalScrollView = HorizontalShelfScrollView(frame: .zero)
    private let collectionView = InteractiveCollectionView(frame: .zero)
    private var scrollButtonsController: NativeShelfScrollButtonsController?

    private var items: [EmbyItem] = []
    private var countsByLibrary: [String: Int] = [:]
    private var library: EmbyItem?
    private var cardAppearance: DonbyCardAppearance?
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]

    private var lastTitle: String?
    private var lastSurfaceStyle: DonbySurfaceStyle?
    private(set) var isViewportActive: Bool = false
    private var didPrefetchLeadingForCurrentItems: Bool = false
    private let isActivelyScrolling: () -> Bool

    var onSelectItem: ((EmbyItem) -> Void)?
    var onPlayItem: ((EmbyItem) -> Void)?
    var onOpenLibrary: ((EmbyItem) -> Void)?

    static func totalHeight(for kind: HomeShelfSection.Kind) -> CGFloat {
        switch kind {
        case .library: return 22 + 8 + 128
        case .landscape: return 22 + 8 + 198
        case .poster: return 22 + 8 + 285
        }
    }

    init(
        sectionId: String,
        kind: HomeShelfSection.Kind,
        canHover: @escaping () -> Bool,
        isActivelyScrolling: @escaping () -> Bool
    ) {
        self.sectionId = sectionId
        self.kind = kind
        self.isActivelyScrolling = isActivelyScrolling
        super.init(frame: .zero)
        wantsLayer = true

        layer?.addSublayer(titleLayer)

        moreButton.isBordered = false
        moreButton.bezelStyle = .inline
        moreButton.target = self
        moreButton.action = #selector(handleMoreTapped)
        moreButton.isHidden = true
        addSubview(moreButton)

        horizontalScrollView.drawsBackground = false
        horizontalScrollView.hasVerticalScroller = false
        horizontalScrollView.hasHorizontalScroller = false
        horizontalScrollView.autohidesScrollers = true
        horizontalScrollView.scrollerStyle = .overlay
        horizontalScrollView.verticalScrollElasticity = .none
        horizontalScrollView.horizontalScrollElasticity = .allowed
        horizontalScrollView.horizontalScroller?.isHidden = true
        horizontalScrollView.horizontalScroller?.alphaValue = 0

        let layout = FixedShelfFlowLayout()
        layout.scrollDirection = .horizontal
        layout.sectionInset = NSEdgeInsets(top: 8, left: 24, bottom: 8, right: 24)
        switch kind {
        case .library:
            layout.itemSize = NativeLibraryCollectionItem.itemSize
            layout.minimumLineSpacing = 14
            layout.minimumInteritemSpacing = 14
        case .landscape:
            layout.itemSize = NativeLandscapeCollectionItem.itemSize
            layout.minimumLineSpacing = 16
            layout.minimumInteritemSpacing = 16
        case .poster:
            layout.itemSize = NSSize(width: 152, height: 269)
            layout.minimumLineSpacing = 15
            layout.minimumInteritemSpacing = 15
        }

        collectionView.collectionViewLayout = layout
        switch kind {
        case .library:
            collectionView.register(NativeLibraryCollectionItem.self, forItemWithIdentifier: NativeLibraryCollectionItem.identifier)
        case .landscape:
            collectionView.register(NativeLandscapeCollectionItem.self, forItemWithIdentifier: NativeLandscapeCollectionItem.identifier)
        case .poster:
            collectionView.register(NativePosterCollectionItem.self, forItemWithIdentifier: NativePosterCollectionItem.identifier)
        }
        collectionView.isSelectable = false
        collectionView.allowsMultipleSelection = false
        collectionView.canHover = canHover
        collectionView.dataSource = self
        collectionView.prefetchDataSource = self

        horizontalScrollView.documentView = collectionView
        addSubview(horizontalScrollView)
        scrollButtonsController = NativeShelfScrollButtonsController(
            hostView: self,
            scrollView: horizontalScrollView,
            collectionView: collectionView,
            kind: kind
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { for (_, task) in prefetchTasks { task.cancel() } }

    func clearHover() { collectionView.clearHover() }

    func refreshLibraryCoverIfVisible(itemId: String) {
        guard kind == .library else { return }
        for visibleItem in collectionView.visibleItems() {
            guard let cell = visibleItem as? NativeLibraryCollectionItem,
                  let ip = collectionView.indexPath(for: visibleItem),
                  ip.item >= 0, ip.item < items.count,
                  items[ip.item].id == itemId else { continue }
            cell.reloadCoverFromCacheIfNeeded()
        }
    }

    func setViewportActive(_ active: Bool) {
        guard isViewportActive != active else { return }
        isViewportActive = active
        guard active else { return }
        let visible = collectionView.visibleItems()
        var maxVisibleIndex = -1
        for visibleItem in visible {
            if let ip = collectionView.indexPath(for: visibleItem) {
                maxVisibleIndex = max(maxVisibleIndex, ip.item)
            }
            switch visibleItem {
            case let cell as NativeLibraryCollectionItem: cell.startPendingArtworkLoadIfNeeded()
            case let cell as NativeLandscapeCollectionItem: cell.startPendingArtworkLoadIfNeeded()
            case let cell as NativePosterCollectionItem: cell.startPendingArtworkLoadIfNeeded()
            default: break
            }
        }
        // Only enqueue .utility lookahead once horizontalScrollView has laid out visible items,
        // so initial visible cells start their .high-priority loads without waiting behind lookahead.
        if maxVisibleIndex >= 0 {
            let lookaheadStart = maxVisibleIndex + 1
            prefetchItemRange(lookaheadStart..<min(items.count, lookaheadStart + 6))
        }
    }

    func prefetchLeadingItems(limit: Int = 8) {
        guard !didPrefetchLeadingForCurrentItems, !items.isEmpty else { return }
        didPrefetchLeadingForCurrentItems = true
        prefetchItemRange(0..<min(items.count, limit))
    }

    private func prefetchItemRange(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        let server = cardAppearance?.server
        for idx in range where prefetchTasks.count < 16 {
            let indexPath = IndexPath(item: idx, section: 0)
            guard prefetchTasks[indexPath] == nil else { continue }
            let item = items[idx]
            let (targetKind, targetWidth) = artworkTargetSpec(for: item)
            if MediaArtworkView.cachedCGImageInMemory(item: item, kind: targetKind, maxWidth: targetWidth) != nil { continue }
            prefetchTasks[indexPath] = Task(priority: .utility) { [weak self] in
                await Self.runPrefetch(server: server, item: item, kind: targetKind, maxWidth: targetWidth)
                guard !Task.isCancelled else { return }
                _ = self?.prefetchTasks.removeValue(forKey: indexPath)
            }
        }
    }

    private func artworkTargetSpec(for item: EmbyItem) -> (EmbyImageKind, Int) {
        switch kind {
        case .library: return ((item.backdropImageTags?.isEmpty == false) ? .backdrop : .primary, 440)
        case .landscape: return (.thumb, 500)
        case .poster: return (.primary, 360)
        }
    }

    @objc private func handleMoreTapped() {
        if let library {
            onOpenLibrary?(library)
        }
    }

    func configure(
        section: HomeShelfSection,
        appearance: DonbyCardAppearance,
        onSelectItem: @escaping (EmbyItem) -> Void,
        onPlayItem: @escaping (EmbyItem) -> Void,
        onOpenLibrary: @escaping (EmbyItem) -> Void
    ) {
        self.onSelectItem = onSelectItem
        self.onPlayItem = onPlayItem
        self.onOpenLibrary = onOpenLibrary

        let prevAppearance = self.cardAppearance
        let themeChanged = (lastSurfaceStyle != appearance.surfaceStyle)
        let itemsChanged = (self.items != section.items)
        let countsChanged = (self.countsByLibrary != section.countsByLibrary)
        let visualThemeMatches = prevAppearance.map { appearance.matchesCellVisualTheme(of: $0) } ?? false
        let statusIndexChanged = (prevAppearance?.downloadStatusIndex != appearance.downloadStatusIndex)

        self.library = section.library
        self.cardAppearance = appearance
        scrollButtonsController?.configure(isEnabled: appearance.showShelfScrollButtons, surfaceStyle: appearance.surfaceStyle)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if themeChanged {
            lastSurfaceStyle = appearance.surfaceStyle
            let canvasNS = NativeCardLayerCache.canvasNSColor(for: appearance.surfaceStyle)
            layer?.backgroundColor = NativeCardLayerCache.canvasCGColor(for: appearance.surfaceStyle)
            collectionView.backgroundColors = [canvasNS]
            titleLayer.foregroundColor = NativeCardLayerCache.primaryTextCGColor(isLight: appearance.isLightMode)
            updateMoreButtonStyle(isLight: appearance.isLightMode)
        }
        if lastTitle != section.title { lastTitle = section.title; titleLayer.string = section.title }
        moreButton.isHidden = (section.library == nil)
        CATransaction.commit()

        if itemsChanged || countsChanged || !visualThemeMatches {
            for (_, task) in prefetchTasks { task.cancel() }
            prefetchTasks.removeAll()
            didPrefetchLeadingForCurrentItems = false
            self.items = section.items
            self.countsByLibrary = section.countsByLibrary
            collectionView.reloadData()
            scrollButtonsController?.scheduleVisibilityRefresh()
        } else if statusIndexChanged, let prevIndex = prevAppearance?.downloadStatusIndex {
            refreshVisibleDownloadCells(prevIndex: prevIndex, appearance: appearance)
        }
    }

    func updateDownloadStatus(appearance: DonbyCardAppearance) {
        let prevIndex = cardAppearance?.downloadStatusIndex
        self.cardAppearance = appearance
        guard let prevIndex, prevIndex != appearance.downloadStatusIndex else { return }
        refreshVisibleDownloadCells(prevIndex: prevIndex, appearance: appearance)
    }

    private func refreshVisibleDownloadCells(prevIndex: DonbyDownloadStatusIndex, appearance: DonbyCardAppearance) {
        let nextIndex = appearance.downloadStatusIndex
        for visibleItem in collectionView.visibleItems() {
            guard let indexPath = collectionView.indexPath(for: visibleItem),
                  indexPath.item >= 0,
                  indexPath.item < items.count else { continue }
            let item = items[indexPath.item]
            let badgeChanged = prevIndex.badgeText(for: item) != nextIndex.badgeText(for: item)
            let downloadedChanged = prevIndex.isItemDownloaded(item) != nextIndex.isItemDownloaded(item)
            guard badgeChanged || downloadedChanged else { continue }
            switch visibleItem {
            case let cell as NativeLibraryCollectionItem:
                cell.configure(library: item, itemCount: countsByLibrary[item.id], appearance: appearance, allowAsyncLoad: isViewportActive)
            case let cell as NativeLandscapeCollectionItem:
                cell.configure(item: item, appearance: appearance, allowAsyncLoad: isViewportActive)
            case let cell as NativePosterCollectionItem:
                cell.configure(item: item, cardWidth: 152, appearance: appearance, allowAsyncLoad: isViewportActive)
            default:
                break
            }
        }
    }

    private func updateMoreButtonStyle(isLight: Bool) {
        let color = isLight ? NSColor(srgbRed: 0.42, green: 0.42, blue: 0.46, alpha: 1.0) : NSColor(white: 0.60, alpha: 1.0)
        let titleAttr = NSMutableAttributedString(
            string: L10n.t("home.native.text.001", "更多 "),
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: color
            ]
        )
        if let chevron = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold).applying(NSImage.SymbolConfiguration(paletteColors: [color]))) {
            let attachment = NSTextAttachment()
            attachment.image = chevron
            attachment.bounds = CGRect(x: 0, y: -1, width: chevron.size.width, height: chevron.size.height)
            titleAttr.append(NSAttributedString(attachment: attachment))
        }
        moreButton.attributedTitle = titleAttr
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        titleLayer.frame = CGRect(x: 24, y: 0, width: max(120, width - 110), height: 22)
        CATransaction.commit()
        moreButton.frame = NSRect(x: max(24, width - 24 - 56), y: 0, width: 56, height: 22)
        let targetScrollFrame = NSRect(x: 0, y: 30, width: width, height: max(0, height - 30))
        if horizontalScrollView.frame != targetScrollFrame { horizontalScrollView.frame = targetScrollFrame }
        scrollButtonsController?.layoutButtons(inShelfBounds: bounds)
    }

    // MARK: - NativeCardActionDelegate
    func cardDidSelect(_ item: EmbyItem) { if kind == .library { onOpenLibrary?(item) } else { onSelectItem?(item) } }
    func cardDidPlay(_ item: EmbyItem) { onPlayItem?(item) }

    // MARK: - NSCollectionViewDataSource
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = items[indexPath.item]
        switch kind {
        case .library:
            let cell = collectionView.makeItem(
                withIdentifier: NativeLibraryCollectionItem.identifier,
                for: indexPath
            ) as! NativeLibraryCollectionItem
            if let cardAppearance {
                cell.configure(library: item, itemCount: countsByLibrary[item.id], appearance: cardAppearance, allowAsyncLoad: isViewportActive)
            }
            cell.actionDelegate = self
            return cell
        case .landscape:
            let cell = collectionView.makeItem(
                withIdentifier: NativeLandscapeCollectionItem.identifier,
                for: indexPath
            ) as! NativeLandscapeCollectionItem
            if let cardAppearance {
                cell.configure(item: item, appearance: cardAppearance, allowAsyncLoad: isViewportActive)
            }
            cell.actionDelegate = self
            return cell
        case .poster:
            let cell = collectionView.makeItem(
                withIdentifier: NativePosterCollectionItem.identifier,
                for: indexPath
            ) as! NativePosterCollectionItem
            if let cardAppearance {
                cell.configure(
                    item: item,
                    cardWidth: 152,
                    appearance: cardAppearance,
                    allowAsyncLoad: isViewportActive,
                    deferTextRenderIfScrolling: isActivelyScrolling()
                )
            }
            cell.actionDelegate = self
            return cell
        }
    }

    // MARK: - NSCollectionViewPrefetching
    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard isViewportActive else { return }
        let server = cardAppearance?.server
        for indexPath in indexPaths where prefetchTasks.count < 16 {
            guard indexPath.item >= 0, indexPath.item < items.count, prefetchTasks[indexPath] == nil else { continue }
            let item = items[indexPath.item]
            let (targetKind, targetWidth) = artworkTargetSpec(for: item)
            if MediaArtworkView.cachedCGImageInMemory(item: item, kind: targetKind, maxWidth: targetWidth) != nil { continue }
            prefetchTasks[indexPath] = Task(priority: .utility) { [weak self] in
                await Self.runPrefetch(server: server, item: item, kind: targetKind, maxWidth: targetWidth)
                guard !Task.isCancelled else { return }
                _ = self?.prefetchTasks.removeValue(forKey: indexPath)
            }
        }
    }

    private nonisolated static func runPrefetch(server: EmbyServerConfig?, item: EmbyItem, kind: EmbyImageKind, maxWidth: Int) async {
        if Task.isCancelled { return }
        _ = await MediaArtworkView.loadOrFetchCGImage(server: server, item: item, kind: kind, maxWidth: maxWidth, priority: .low)
    }

    func collectionView(_ collectionView: NSCollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths { prefetchTasks.removeValue(forKey: indexPath)?.cancel() }
    }
}

public struct NativeEmbyHomeView: NSViewRepresentable {
    public let carouselItems: [EmbyItem]
    public let showCarousel: Bool
    public let isLoadingHome: Bool
    public let shelves: [HomeShelfSection]
    public let homeRevision: Int
    public let appearance: DonbyCardAppearance
    public let appState: AppState
    public let onSelectItem: (EmbyItem) -> Void
    public let onPlayItem: (EmbyItem) -> Void
    public let onOpenLibrary: (EmbyItem) -> Void

    public init(
        carouselItems: [EmbyItem], showCarousel: Bool, isLoadingHome: Bool = false,
        shelves: [HomeShelfSection], homeRevision: Int = 0, appearance: DonbyCardAppearance,
        appState: AppState, onSelectItem: @escaping (EmbyItem) -> Void,
        onPlayItem: @escaping (EmbyItem) -> Void, onOpenLibrary: @escaping (EmbyItem) -> Void
    ) {
        self.carouselItems = carouselItems; self.showCarousel = showCarousel; self.isLoadingHome = isLoadingHome
        self.shelves = shelves; self.homeRevision = homeRevision; self.appearance = appearance
        self.appState = appState; self.onSelectItem = onSelectItem; self.onPlayItem = onPlayItem; self.onOpenLibrary = onOpenLibrary
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            appState: appState,
            onSelectItem: onSelectItem,
            onPlayItem: onPlayItem,
            onOpenLibrary: onOpenLibrary
        )
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NonDraggableScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 680))
        let isFrosted = appearance.surfaceStyle.isFrosted
        let canvasNS = NativeCardLayerCache.canvasNSColor(for: appearance.surfaceStyle)
        scrollView.drawsBackground = !isFrosted
        scrollView.backgroundColor = canvasNS
        scrollView.contentView.drawsBackground = !isFrosted
        scrollView.contentView.backgroundColor = canvasNS
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.contentView.postsBoundsChangedNotifications = true

        let documentView = FlippedLayerHostView(frame: NSRect(x: 0, y: 0, width: 960, height: 680))
        documentView.wantsLayer = true
        documentView.layer?.backgroundColor = NativeCardLayerCache.canvasCGColor(for: appearance.surfaceStyle)
        scrollView.documentView = documentView

        scrollView.onWidthChanged = { [weak coordinator = context.coordinator] width in
            coordinator?.layoutDocument(width: width)
        }

        context.coordinator.attach(scrollView: scrollView, documentView: documentView)
        context.coordinator.update(
            carouselItems: carouselItems, showCarousel: showCarousel, isLoadingHome: isLoadingHome,
            shelves: shelves, homeRevision: homeRevision, appearance: appearance
        )
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.onSelectItem = onSelectItem
        context.coordinator.onPlayItem = onPlayItem
        context.coordinator.onOpenLibrary = onOpenLibrary
        context.coordinator.update(
            carouselItems: carouselItems, showCarousel: showCarousel, isLoadingHome: isLoadingHome,
            shelves: shelves, homeRevision: homeRevision, appearance: appearance
        )
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    @MainActor
    public final class Coordinator: NSObject {
        private let appState: AppState
        var onSelectItem: (EmbyItem) -> Void
        var onPlayItem: (EmbyItem) -> Void
        var onOpenLibrary: (EmbyItem) -> Void

        private weak var scrollView: NSScrollView?
        private weak var documentView: FlippedLayerHostView?
        private var carouselHostingView: CarouselHostingView?
        private let carouselSwipeSubject = PassthroughSubject<Int, Never>()
        private var shelfViewsById: [String: NativeHomeShelfView] = [:]
        private var orderedShelfViews: [NativeHomeShelfView] = []

        private var lastCarouselItems: [EmbyItem] = []
        private var lastCarouselIds: [String] = []
        private var lastShowCarousel: Bool = false
        private var lastIsLoadingHome: Bool = false
        private var lastHomeRevision: Int = -1
        private var lastAppearance: DonbyCardAppearance?
        private var currentWidth: CGFloat = 960
        private var currentCarouselHeight: CGFloat = 365

        private static func resolvedCarouselHeight(forWidth width: CGFloat) -> CGFloat {
            let bannerWidth = max(200, width - 48)
            return min(max(365, (bannerWidth * 0.36).rounded()), 540)
        }

        private var observers: [NSObjectProtocol] = []
        private var cancellables = Set<AnyCancellable>()
        private var hoverGate: ScrollHoverGate?
        private let carouselStateBox = CarouselStateBox()

        init(
            appState: AppState,
            onSelectItem: @escaping (EmbyItem) -> Void,
            onPlayItem: @escaping (EmbyItem) -> Void,
            onOpenLibrary: @escaping (EmbyItem) -> Void
        ) {
            self.appState = appState
            self.onSelectItem = onSelectItem
            self.onPlayItem = onPlayItem
            self.onOpenLibrary = onOpenLibrary
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(scrollView: NSScrollView, documentView: FlippedLayerHostView) {
            self.scrollView = scrollView
            self.documentView = documentView
            let gate = ScrollHoverGate(
                onScrollBegan: { [weak self] in
                    guard let self else { return }
                    self.carouselStateBox.isScrolling = true
                    for shelf in self.orderedShelfViews {
                        shelf.clearHover()
                    }
                },
                onScrollEnded: { [weak self] in
                    self?.carouselStateBox.isScrolling = false
                }
            )
            self.hoverGate = gate

            let nc = NotificationCenter.default
            for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
                observers.append(nc.addObserver(forName: name, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.carouselStateBox.isScrolling = true
                        self?.hoverGate?.markScrollingActivity()
                    }
                })
            }
            observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.carouselStateBox.isScrolling = false
                    self?.hoverGate?.scheduleIdleEvaluation()
                }
            })
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hoverGate?.markScrollingActivity()
                    self?.carouselStateBox.isScrolling = self?.hoverGate?.isActivelyScrolling ?? false
                    self?.updateShelfViewportVisibility()
                }
            })
            observers.append(nc.addObserver(forName: .donbyLibraryCoverDidUpdate, object: nil, queue: .main) { [weak self] note in
                let itemId = note.userInfo?["itemId"] as? String
                MainActor.assumeIsolated {
                    guard let self, let itemId else { return }
                    for shelf in self.orderedShelfViews where shelf.kind == .library { shelf.refreshLibraryCoverIfVisible(itemId: itemId) }
                }
            })

            cancellables.removeAll()
            appState.downloadStatusStore.$statusIndex
                .dropFirst()
                .sink { [weak self] nextIndex in MainActor.assumeIsolated { self?.applyDownloadStatusIndex(nextIndex) } }
                .store(in: &cancellables)
        }

        private func applyDownloadStatusIndex(_ nextIndex: DonbyDownloadStatusIndex) {
            guard let prevAppearance = lastAppearance,
                  prevAppearance.downloadStatusIndex != nextIndex else { return }
            let nextAppearance = prevAppearance.withDownloadStatusIndex(nextIndex)
            lastAppearance = nextAppearance
            for shelfView in orderedShelfViews {
                shelfView.updateDownloadStatus(appearance: nextAppearance)
            }
        }

        func update(
            carouselItems: [EmbyItem], showCarousel: Bool, isLoadingHome: Bool,
            shelves: [HomeShelfSection], homeRevision: Int, appearance rawAppearance: DonbyCardAppearance
        ) {
            let appearance = rawAppearance.withDownloadStatusIndex(appState.downloadStatusStore.statusIndex)
            let carouselIds = carouselItems.map(\.id)

            if lastHomeRevision == homeRevision && lastShowCarousel == showCarousel &&
               lastIsLoadingHome == isLoadingHome && lastCarouselIds == carouselIds && lastAppearance == appearance {
                return
            }

            let themeChanged = (lastAppearance?.surfaceStyle != appearance.surfaceStyle)
            let visualThemeChanged = lastAppearance.map { !appearance.matchesVisualTheme(of: $0) } ?? true
            let carouselChanged = (lastShowCarousel != showCarousel) || (lastIsLoadingHome != isLoadingHome) ||
                (lastCarouselItems != carouselItems) || visualThemeChanged
            let shelvesChanged = (lastHomeRevision != homeRevision) || (lastAppearance != appearance)

            if !themeChanged && !carouselChanged && !shelvesChanged {
                return
            }

            lastCarouselItems = carouselItems
            lastCarouselIds = carouselIds
            lastShowCarousel = showCarousel
            lastIsLoadingHome = isLoadingHome
            lastHomeRevision = homeRevision
            lastAppearance = appearance

            if themeChanged, let scrollView, let documentView {
                let isFrosted = appearance.surfaceStyle.isFrosted
                let canvasNS = NativeCardLayerCache.canvasNSColor(for: appearance.surfaceStyle)
                scrollView.drawsBackground = !isFrosted
                scrollView.backgroundColor = canvasNS
                scrollView.contentView.drawsBackground = !isFrosted
                scrollView.contentView.backgroundColor = canvasNS
                documentView.layer?.backgroundColor = NativeCardLayerCache.canvasCGColor(for: appearance.surfaceStyle)
            }

            if carouselChanged {
                updateCarousel(items: carouselItems, visible: showCarousel, isLoadingHome: isLoadingHome, appearance: appearance)
            }

            if shelvesChanged {
                updateShelves(shelves, appearance: appearance)
            }

            let width = max(400, scrollView?.contentView.bounds.width ?? currentWidth)
            layoutDocument(width: width)
        }

        private func updateCarousel(items: [EmbyItem], visible: Bool, isLoadingHome: Bool, appearance: DonbyCardAppearance) {
            guard let documentView else { return }
            let shouldShow = visible && (!items.isEmpty || isLoadingHome)
            if !shouldShow {
                carouselHostingView?.removeFromSuperview()
                carouselHostingView = nil
                return
            }

            let carouselHeight = Self.resolvedCarouselHeight(forWidth: max(400, scrollView?.contentView.bounds.width ?? currentWidth))
            currentCarouselHeight = carouselHeight
            carouselStateBox.items = items
            carouselStateBox.height = carouselHeight
            carouselStateBox.isLightMode = appearance.isLightMode

            if carouselHostingView == nil {
                let carouselRoot = AnyView(
                    MainCarouselView(
                        stateBox: carouselStateBox,
                        swipePublisher: carouselSwipeSubject.eraseToAnyPublisher(),
                        onPlay: { [weak self] item in self?.onPlayItem(item) },
                        onSelectDetail: { [weak self] item in self?.onSelectItem(item) }
                    )
                    .environmentObject(appState)
                )
                let hosting = CarouselHostingView(rootView: carouselRoot)
                hosting.sizingOptions = []
                hosting.layerContentsRedrawPolicy = .onSetNeedsDisplay
                hosting.onHorizontalSwipe = { [weak self] delta in
                    self?.carouselSwipeSubject.send(delta)
                }
                documentView.addSubview(hosting)
                carouselHostingView = hosting
            }
        }

        private func updateShelves(_ shelves: [HomeShelfSection], appearance: DonbyCardAppearance) {
            guard let documentView else { return }
            let newIds = Set(shelves.map(\.id))
            for (shelfId, view) in shelfViewsById where !newIds.contains(shelfId) {
                view.removeFromSuperview()
                shelfViewsById.removeValue(forKey: shelfId)
            }

            var ordered: [NativeHomeShelfView] = []
            ordered.reserveCapacity(shelves.count)

            for section in shelves {
                let shelfView: NativeHomeShelfView
                if let existing = shelfViewsById[section.id], existing.kind == section.kind {
                    shelfView = existing
                } else {
                    shelfViewsById[section.id]?.removeFromSuperview()
                    let created = NativeHomeShelfView(
                        sectionId: section.id,
                        kind: section.kind,
                        canHover: { [weak self] in self?.hoverGate?.canHover ?? true },
                        isActivelyScrolling: { [weak self] in self?.hoverGate?.isActivelyScrolling ?? false }
                    )
                    documentView.addSubview(created)
                    shelfViewsById[section.id] = created
                    shelfView = created
                }
                shelfView.configure(
                    section: section,
                    appearance: appearance,
                    onSelectItem: { [weak self] item in self?.onSelectItem(item) },
                    onPlayItem: { [weak self] item in self?.onPlayItem(item) },
                    onOpenLibrary: { [weak self] lib in self?.onOpenLibrary(lib) }
                )
                ordered.append(shelfView)
            }
            orderedShelfViews = ordered
        }

        func layoutDocument(width: CGFloat) {
            guard let documentView else { return }
            let resolvedWidth = max(400, width)
            currentWidth = resolvedWidth

            var cursorY: CGFloat = 12
            if let carousel = carouselHostingView {
                let targetCarouselHeight = Self.resolvedCarouselHeight(forWidth: resolvedWidth)
                if abs(targetCarouselHeight - currentCarouselHeight) > 1.0 {
                    currentCarouselHeight = targetCarouselHeight
                    carouselStateBox.height = targetCarouselHeight
                }
                carousel.frame = NSRect(x: 24, y: cursorY, width: max(200, resolvedWidth - 48), height: targetCarouselHeight)
                cursorY += targetCarouselHeight
                if !orderedShelfViews.isEmpty {
                    cursorY += 22
                }
            }

            for (index, shelfView) in orderedShelfViews.enumerated() {
                let shelfHeight = NativeHomeShelfView.totalHeight(for: shelfView.kind)
                shelfView.frame = NSRect(x: 0, y: cursorY, width: resolvedWidth, height: shelfHeight)
                cursorY += shelfHeight
                if index < orderedShelfViews.count - 1 {
                    cursorY += 22
                }
            }
            cursorY += 36

            let minHeight = scrollView?.contentView.bounds.height ?? 680
            let targetFrame = NSRect(x: 0, y: 0, width: resolvedWidth, height: max(cursorY, minHeight))
            if abs(documentView.frame.width - targetFrame.width) > 0.5 || abs(documentView.frame.height - targetFrame.height) > 0.5 {
                documentView.frame = targetFrame
            }
            updateShelfViewportVisibility()
        }

        private func updateShelfViewportVisibility() {
            guard let sv = scrollView else { return }
            let visible = sv.contentView.bounds
            let baseBounds = visible.width > 0 && visible.height > 0
                ? visible
                : NSRect(x: 0, y: 0, width: max(400, currentWidth), height: 900)
            let activeBounds = baseBounds.insetBy(dx: 0, dy: -360)
            let lookaheadBounds = baseBounds.insetBy(dx: 0, dy: -960)
            for shelfView in orderedShelfViews {
                if shelfView.frame.intersects(activeBounds) {
                    shelfView.setViewportActive(true)
                } else if shelfView.frame.intersects(lookaheadBounds) {
                    shelfView.prefetchLeadingItems(limit: 8)
                }
            }
        }
    }
}
