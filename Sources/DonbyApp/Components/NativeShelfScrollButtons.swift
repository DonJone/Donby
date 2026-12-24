import AppKit
import QuartzCore
import DonbyCore

/// AppKit layer-backed optical-glass edge pill button for horizontal home shelves.
/// Renders zero-plastic smoked/crystal glass with directional Fresnel rim at 120Hz with zero SwiftUI overhead.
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

    private let containerLayer = CALayer()
    private let baseGradientLayer = CAGradientLayer()
    private let topSheenLayer = CAGradientLayer()
    private let rimGradientLayer = CAGradientLayer()
    private let rimMaskLayer = CAShapeLayer()
    private let outerHairlineLayer = CAShapeLayer()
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
        layer?.masksToBounds = false

        containerLayer.masksToBounds = false
        containerLayer.shadowOpacity = 1.0
        layer?.addSublayer(containerLayer)

        baseGradientLayer.masksToBounds = true
        baseGradientLayer.cornerCurve = .continuous
        baseGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        baseGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        containerLayer.addSublayer(baseGradientLayer)

        topSheenLayer.masksToBounds = true
        topSheenLayer.cornerCurve = .continuous
        topSheenLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        topSheenLayer.endPoint = CGPoint(x: 0.5, y: 0.62)
        baseGradientLayer.addSublayer(topSheenLayer)

        rimGradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        rimGradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        rimMaskLayer.fillColor = nil
        rimMaskLayer.strokeColor = NSColor.white.cgColor
        rimMaskLayer.lineWidth = 0.9
        rimGradientLayer.mask = rimMaskLayer
        containerLayer.addSublayer(rimGradientLayer)

        outerHairlineLayer.fillColor = nil
        outerHairlineLayer.lineWidth = 0.5
        containerLayer.addSublayer(outerHairlineLayer)

        iconLayer.contentsGravity = .center
        iconLayer.contentsScale = 2.0
        containerLayer.addSublayer(iconLayer)

        applyVisualStyle(animated: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        containerLayer.bounds = CGRect(origin: .zero, size: b.size)
        containerLayer.position = CGPoint(x: b.midX, y: b.midY)
        baseGradientLayer.frame = b
        baseGradientLayer.cornerRadius = radius
        topSheenLayer.frame = b
        topSheenLayer.cornerRadius = radius
        rimGradientLayer.frame = b
        rimMaskLayer.frame = b
        rimMaskLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(0, radius - 0.5),
            cornerHeight: max(0, radius - 0.5),
            transform: nil
        )
        outerHairlineLayer.frame = b
        outerHairlineLayer.path = CGPath(
            roundedRect: b,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        containerLayer.shadowPath = CGPath(
            roundedRect: b,
            cornerWidth: radius,
            cornerHeight: radius,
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
        let isFrosted = surfaceStyle.isFrosted
        let lit = isHovered || isPressed

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.14)

        if isLight {
            let topAlpha: CGFloat = isFrosted ? (lit ? 0.88 : 0.72) : (lit ? 0.98 : 0.92)
            let midAlpha: CGFloat = isFrosted ? (lit ? 0.70 : 0.52) : (lit ? 0.94 : 0.86)
            let botAlpha: CGFloat = isFrosted ? (lit ? 0.78 : 0.62) : (lit ? 0.96 : 0.90)
            baseGradientLayer.colors = [
                NSColor(white: 1.0, alpha: topAlpha).cgColor,
                NSColor(white: 0.98, alpha: midAlpha).cgColor,
                NSColor(white: 0.99, alpha: botAlpha).cgColor
            ]
            baseGradientLayer.locations = [0.0, 0.52, 1.0]
            topSheenLayer.colors = [
                NSColor(white: 1.0, alpha: lit ? 0.56 : 0.40).cgColor,
                NSColor(white: 1.0, alpha: 0.0).cgColor
            ]
            rimGradientLayer.colors = [
                NSColor(white: 1.0, alpha: 0.98).cgColor,
                NSColor(white: 1.0, alpha: 0.34).cgColor,
                NSColor(white: 1.0, alpha: 0.16).cgColor,
                NSColor(white: 1.0, alpha: 0.58).cgColor
            ]
            rimGradientLayer.locations = [0.0, 0.32, 0.68, 1.0]
            outerHairlineLayer.strokeColor = NSColor(white: 0.0, alpha: lit ? 0.15 : 0.10).cgColor
            containerLayer.shadowColor = NSColor(white: 0.0, alpha: lit ? 0.22 : 0.14).cgColor
            containerLayer.shadowRadius = lit ? 8 : 5
            containerLayer.shadowOffset = CGSize(width: 0, height: 2)
        } else {
            let topAlpha: CGFloat = isFrosted ? (lit ? 0.78 : 0.64) : (lit ? 0.92 : 0.80)
            let botAlpha: CGFloat = isFrosted ? (lit ? 0.86 : 0.74) : (lit ? 0.96 : 0.88)
            baseGradientLayer.colors = [
                NSColor(srgbRed: 0.13, green: 0.14, blue: 0.175, alpha: topAlpha).cgColor,
                NSColor(srgbRed: 0.045, green: 0.05, blue: 0.072, alpha: botAlpha).cgColor
            ]
            baseGradientLayer.locations = [0.0, 1.0]
            topSheenLayer.colors = [
                NSColor(white: 1.0, alpha: lit ? 0.24 : 0.14).cgColor,
                NSColor(white: 1.0, alpha: 0.0).cgColor
            ]
            rimGradientLayer.colors = [
                NSColor(white: 1.0, alpha: lit ? 0.56 : 0.38).cgColor,
                NSColor(white: 1.0, alpha: lit ? 0.20 : 0.11).cgColor,
                NSColor(white: 1.0, alpha: 0.03).cgColor,
                NSColor(white: 1.0, alpha: lit ? 0.24 : 0.14).cgColor
            ]
            rimGradientLayer.locations = [0.0, 0.30, 0.68, 1.0]
            outerHairlineLayer.strokeColor = NSColor(white: 0.0, alpha: 0.52).cgColor
            containerLayer.shadowColor = NSColor(white: 0.0, alpha: lit ? 0.48 : 0.34).cgColor
            containerLayer.shadowRadius = lit ? 9 : 6
            containerLayer.shadowOffset = CGSize(width: 0, height: 2.5)
        }

        let iconColor = isLight
            ? NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: lit ? 1.0 : 0.86)
            : NSColor(white: 1.0, alpha: lit ? 1.0 : 0.90)
        iconLayer.contents = Self.renderChevronCGImage(symbolName: direction.symbolName, color: iconColor)

        let scale: CGFloat = isPressed ? 0.95 : (isHovered ? 1.04 : 1.0)
        containerLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        CATransaction.commit()
    }

    private static func renderChevronCGImage(symbolName: String, color: NSColor) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)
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
