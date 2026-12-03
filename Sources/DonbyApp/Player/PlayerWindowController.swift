import SwiftUI
import AppKit
import DonbyCore

/// Dedicated macOS player window with transparent full-size titlebar, always-dark appearance,
/// traffic-light auto-hide support, and always-on-top pinning.
public final class DonbyPlayerWindow: NSWindow {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }

    private var trafficLightsVisible: Bool = true
    private var isPinnedOnTop: Bool = false

    public func setTrafficLightsVisible(_ visible: Bool, animated: Bool = true) {
        guard !styleMask.contains(.fullScreen) else { return }
        guard trafficLightsVisible != visible || !animated else { return }
        trafficLightsVisible = visible

        let buttons: [NSButton] = [
            standardWindowButton(.closeButton),
            standardWindowButton(.miniaturizeButton),
            standardWindowButton(.zoomButton)
        ].compactMap { $0 }

        if visible {
            for btn in buttons {
                btn.isHidden = false
            }
        }

        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = visible ? 0.18 : 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for btn in buttons {
                    btn.animator().alphaValue = visible ? 1.0 : 0.0
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.trafficLightsVisible, !self.styleMask.contains(.fullScreen) else { return }
                    for btn in [
                        self.standardWindowButton(.closeButton),
                        self.standardWindowButton(.miniaturizeButton),
                        self.standardWindowButton(.zoomButton)
                    ].compactMap({ $0 }) {
                        btn.isHidden = true
                    }
                }
            })
        } else {
            for btn in buttons {
                btn.alphaValue = visible ? 1.0 : 0.0
                btn.isHidden = !visible
            }
        }
    }

    public func setPinned(_ pinned: Bool) {
        isPinnedOnTop = pinned
        if !styleMask.contains(.fullScreen) {
            level = pinned ? .floating : .normal
        }
    }

    public func restorePinLevelAfterFullScreenExit() {
        level = isPinnedOnTop ? .floating : .normal
    }
}

/// Manages the lifecycle of the standalone player window decoupled from the main library window.
@MainActor
public final class PlayerWindowController: NSObject, NSWindowDelegate {
    public static let shared = PlayerWindowController()

    private var window: DonbyPlayerWindow?
    private weak var appState: AppState?
    private var isClosingProgrammatically: Bool = false
    private var isPinned: Bool = false

    /// Registered by the active `PlayerView` so red-button / Cmd+W close runs full teardown
    /// (progress save, Emby stop report, kernel stop) before closing.
    public var onWindowCloseRequested: (() -> Void)?

    public var playerWindow: DonbyPlayerWindow? { window }
    public var isPinnedOnTop: Bool { isPinned }

    private override init() {
        super.init()
    }

    public func present(appState: AppState) {
        self.appState = appState
        if let existing = window {
            existing.setTrafficLightsVisible(true, animated: false)
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let initialRect = defaultPlayerWindowRect()
        let win = DonbyPlayerWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Donby"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        if #available(macOS 11.0, *) {
            win.titlebarSeparatorStyle = .none
        }
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        win.collectionBehavior = [.fullScreenPrimary, .managed]
        win.appearance = NSAppearance(named: .darkAqua)
        win.minSize = NSSize(width: 640, height: 360)
        win.delegate = self

        let restored = win.setFrameAutosaveName("DonbyPlayerWindowFrame")
        if !restored {
            win.setFrame(initialRect, display: false)
        }

        let rootView = PlayerWindowRootView(appState: appState)
            .environmentObject(appState)
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
            .tint(appState.accentColor)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.black.cgColor
        win.contentView = hostingView

        self.window = win
        win.setPinned(isPinned)
        win.setTrafficLightsVisible(true, animated: false)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func closeIfNeeded() {
        guard let win = window else { return }
        isPinned = false
        win.setPinned(false)
        NSCursor.setHiddenUntilMouseMoves(false)
        if win.isVisible || win.isMiniaturized {
            isClosingProgrammatically = true
            win.close()
            isClosingProgrammatically = false
        }
        window = nil
        onWindowCloseRequested = nil
    }

    public func setTrafficLightsVisible(_ visible: Bool, animated: Bool = true) {
        window?.setTrafficLightsVisible(visible, animated: animated)
    }

    public func setPinned(_ pinned: Bool) {
        isPinned = pinned
        window?.setPinned(pinned)
    }

    @discardableResult
    public func togglePinned() -> Bool {
        setPinned(!isPinned)
        return isPinned
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isClosingProgrammatically {
            return true
        }
        if let closeHandler = onWindowCloseRequested {
            onWindowCloseRequested = nil
            closeHandler()
            return false
        }
        return true
    }

    public func windowWillClose(_ notification: Notification) {
        NSCursor.setHiddenUntilMouseMoves(false)
        isPinned = false
        onWindowCloseRequested = nil
        if !isClosingProgrammatically, appState?.activePlayback != nil {
            appState?.activePlayback = nil
        }
        window = nil
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        window?.setTrafficLightsVisible(true, animated: false)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        window?.restorePinLevelAfterFullScreenExit()
        window?.setTrafficLightsVisible(true, animated: false)
    }

    private func defaultPlayerWindowRect() -> NSRect {
        let targetScreen = NSApp.mainWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(1152, max(800, (visibleFrame.width * 0.72).rounded()))
        let height = min(visibleFrame.height * 0.82, (width * 9.0 / 16.0).rounded())
        let originX = visibleFrame.midX - width * 0.5
        let originY = visibleFrame.midY - height * 0.5
        return NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)
    }
}

private struct PlayerWindowRootView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            if let playback = appState.activePlayback {
                PlayerView(session: playback)
                    .id(playback.id)
                    .ignoresSafeArea()
            }

            DonbyToastOverlayView(
                store: appState.toastStore,
                isLightMode: false
            )
            .zIndex(100)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

/// Deterministic dark-only frosted glass backdrop for player HUD surfaces.
/// Explicitly pins `NSAppearance(.darkAqua)` so macOS Light Mode can never bleach HUD chrome.
struct PlayerDarkCinemaBlurView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = PlayerNonDraggableVisualEffectView()
        view.appearance = NSAppearance(named: .darkAqua)
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.appearance?.name != .darkAqua {
            nsView.appearance = NSAppearance(named: .darkAqua)
        }
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != .active {
            nsView.state = .active
        }
    }
}

private final class PlayerNonDraggableVisualEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Prevents AppKit window-background drag when interacting with HUD sliders or buttons.
struct PlayerNonDraggableBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        PlayerNonDraggableNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class PlayerNonDraggableNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}
