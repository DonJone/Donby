import AppKit
import QuartzCore
import DonbyCore

/// AppKit flat within-window frosted edge pill button for horizontal home shelves.
/// Uses native `NSVisualEffectView(.withinWindow)` + single flat tint & 0.5pt hairline with zero drop shadow or gloss.
@MainActor
final class NativeShelfEdgeScrollButton: NSView {
    enum Direction {
        case left
        case right

        var symbolName: String {
            switch self {
            case .left: return "chevron.left"
            case .right: return "chevron.right"
            }
        }
    }

    let direction: Direction
    var onClick: (() -> Void)?
    var onForwardScrollWheel: ((NSEvent) -> Void)?

    private let effectView = NSVisualEffectView()
    private let chromeView = NSView()
    private let tintLayer = CALayer()
    private let borderLayer = CAShapeLayer()
    private let iconLayer = CALayer()

    private var surfaceStyle: DonbySurfaceStyle = .dark
    private var isHovered: Bool = false
    private var isPressed: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(direction: Direction) {
        self.direction = direction
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous

        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.masksToBounds = true
        effectView.layer?.cornerCurve = .continuous
        addSubview(effectView)

        chromeView.wantsLayer = true
        chromeView.layer?.masksToBounds = true
        chromeView.layer?.cornerCurve = .continuous
        addSubview(chromeView)

        tintLayer.masksToBounds = true
        tintLayer.cornerCurve = .continuous
        chromeView.layer?.addSublayer(tintLayer)

        borderLayer.fillColor = nil
        borderLayer.lineWidth = 0.5
        chromeView.layer?.addSublayer(borderLayer)

        iconLayer.contentsGravity = .center
        iconLayer.contentsScale = 2.0
        chromeView.layer?.addSublayer(iconLayer)

        applyVisualStyle(animated: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            iconLayer.contentsScale = scale
        }
    }

    func updateSurfaceStyle(_ style: DonbySurfaceStyle) {
        guard surfaceStyle != style else { return }
        surfaceStyle = style
        applyVisualStyle(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }
        let radius = min(b.width * 0.5, b.height * 0.5)
        let scale = window?.backingScaleFactor ?? 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = radius
        effectView.frame = b
        effectView.layer?.cornerRadius = radius
        chromeView.frame = b
        chromeView.layer?.cornerRadius = radius
        tintLayer.frame = b
        tintLayer.cornerRadius = radius
        borderLayer.frame = b
        borderLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 0.25, dy: 0.25),
            cornerWidth: max(0, radius - 0.25),
            cornerHeight: max(0, radius - 0.25),
            transform: nil
        )
        iconLayer.frame = b
        iconLayer.contentsScale = scale
        CATransaction.commit()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        applyVisualStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        applyVisualStyle(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        applyVisualStyle(animated: true)
        let pt = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(pt) {
            onClick?()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        onForwardScrollWheel?(event)
    }

    private func applyVisualStyle(animated: Bool) {
        let isLight = surfaceStyle.isLight
        let lit = isHovered || isPressed

        let desiredMaterial: NSVisualEffectView.Material = isLight ? .popover : .hudWindow
        if effectView.material != desiredMaterial {
            effectView.material = desiredMaterial
        }
        let desiredAppearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
        if effectView.appearance?.name != desiredAppearance?.name {
            effectView.appearance = desiredAppearance
        }

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.12)

        if isLight {
            let alpha: CGFloat = isPressed ? 0.50 : (isHovered ? 0.42 : 0.24)
            tintLayer.backgroundColor = NSColor(white: 1.0, alpha: alpha).cgColor
            borderLayer.strokeColor = NSColor(white: 0.0, alpha: lit ? 0.14 : 0.08).cgColor
        } else {
            let alpha: CGFloat = isPressed ? 0.16 : (isHovered ? 0.12 : 0.05)
            tintLayer.backgroundColor = NSColor(white: 1.0, alpha: alpha).cgColor
            borderLayer.strokeColor = NSColor(white: 1.0, alpha: lit ? 0.24 : 0.14).cgColor
        }

        let iconColor = isLight
            ? NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: lit ? 1.0 : 0.85)
            : NSColor(white: 1.0, alpha: lit ? 1.0 : 0.88)
        iconLayer.contents = Self.renderChevronCGImage(symbolName: direction.symbolName, color: iconColor)
        CATransaction.commit()
    }

    private static func renderChevronCGImage(symbolName: String, color: NSColor) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return nil }
        var rect = NSRect(origin: .zero, size: symbol.size)
        return symbol.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}

/// Manages left/right edge pagination buttons overlaid on a `NativeHomeShelfView`.
@MainActor
final class NativeShelfScrollButtonsController {
    private weak var scrollView: HorizontalShelfScrollView?
    private weak var collectionView: InteractiveCollectionView?
    private let kind: HomeShelfSection.Kind
    private let leftButton = NativeShelfEdgeScrollButton(direction: .left)
    private let rightButton = NativeShelfEdgeScrollButton(direction: .right)
    private var boundsObserver: NSObjectProtocol?
    private var isEnabled: Bool = false

    init(
        hostView: NSView,
        scrollView: HorizontalShelfScrollView,
        collectionView: InteractiveCollectionView,
        kind: HomeShelfSection.Kind
    ) {
        self.scrollView = scrollView
        self.collectionView = collectionView
        self.kind = kind

        leftButton.isHidden = true
        rightButton.isHidden = true
        leftButton.onClick = { [weak self] in self?.scrollByPage(direction: -1) }
        rightButton.onClick = { [weak self] in self?.scrollByPage(direction: 1) }
        leftButton.onForwardScrollWheel = { [weak scrollView] event in scrollView?.scrollWheel(with: event) }
        rightButton.onForwardScrollWheel = { [weak scrollView] event in scrollView?.scrollWheel(with: event) }

        hostView.addSubview(leftButton)
        hostView.addSubview(rightButton)

        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateButtonVisibility()
            }
        }
    }

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    func configure(isEnabled: Bool, surfaceStyle: DonbySurfaceStyle) {
        self.isEnabled = isEnabled
        leftButton.updateSurfaceStyle(surfaceStyle)
        rightButton.updateSurfaceStyle(surfaceStyle)
        updateButtonVisibility()
    }

    func layoutButtons(inShelfBounds bounds: NSRect) {
        let (buttonSize, artworkCenterY): (CGSize, CGFloat) = switch kind {
        case .library: (CGSize(width: 32, height: 46), 30 + 8 + 56)
        case .landscape: (CGSize(width: 34, height: 52), 30 + 8 + 70)
        case .poster: (CGSize(width: 34, height: 56), 30 + 8 + 114)
        }
        let y = (artworkCenterY - buttonSize.height * 0.5).rounded()
        let edgeInset: CGFloat = 10
        leftButton.frame = NSRect(x: edgeInset, y: y, width: buttonSize.width, height: buttonSize.height)
        rightButton.frame = NSRect(
            x: max(edgeInset, bounds.width - edgeInset - buttonSize.width),
            y: y,
            width: buttonSize.width,
            height: buttonSize.height
        )
        updateButtonVisibility()
    }

    func scheduleVisibilityRefresh() {
        updateButtonVisibility()
        DispatchQueue.main.async { [weak self] in
            self?.updateButtonVisibility()
        }
    }

    func updateButtonVisibility() {
        guard isEnabled, let scrollView else {
            if !leftButton.isHidden { leftButton.isHidden = true }
            if !rightButton.isHidden { rightButton.isHidden = true }
            return
        }
        let visibleBounds = scrollView.contentView.bounds
        let docWidth = scrollView.documentView?.frame.width ?? 0
        let canScrollLeft = visibleBounds.origin.x > 4
        let canScrollRight = (visibleBounds.origin.x + visibleBounds.width) < (docWidth - 4)
        if leftButton.isHidden == canScrollLeft { leftButton.isHidden = !canScrollLeft }
        if rightButton.isHidden == canScrollRight { rightButton.isHidden = !canScrollRight }
    }

    private func scrollByPage(direction: CGFloat) {
        guard let scrollView else { return }
        collectionView?.clearHover()
        let clipView = scrollView.contentView
        let visibleWidth = clipView.bounds.width
        let docWidth = scrollView.documentView?.frame.width ?? 0
        let maxX = max(0, docWidth - visibleWidth)
        guard maxX > 1 else { return }

        let stride: CGFloat = switch kind {
        case .library: NativeLibraryCollectionItem.itemSize.width + 14
        case .landscape: NativeLandscapeCollectionItem.itemSize.width + 16
        case .poster: 152 + 15
        }
        let cardsPerPage = max(1, floor((visibleWidth - 48) / stride))
        let delta = cardsPerPage * stride * direction
        let targetX = min(maxX, max(0, (clipView.bounds.origin.x + delta).rounded()))
        guard abs(targetX - clipView.bounds.origin.x) > 1 else { return }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            clipView.animator().setBoundsOrigin(NSPoint(x: targetX, y: clipView.bounds.origin.y))
        } completionHandler: { [weak self, weak scrollView] in
            Task { @MainActor in
                scrollView?.reflectScrolledClipView(clipView)
                self?.updateButtonVisibility()
            }
        }
    }
}
