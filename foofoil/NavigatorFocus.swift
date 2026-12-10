import AppKit
import Combine
import SwiftUI

/// 桌面伴随窗口和全屏覆盖层都使用独立的原生 responder 子树，区分正文与侧栏焦点。
final class NavigatorHostingView: NSHostingView<NavigatorPanelView> {
    let appState: AppState
    private var focusRequest: AnyCancellable?

    init(appState: AppState, isFullScreenOverlay: Bool = false) {
        self.appState = appState
        super.init(rootView: NavigatorPanelView(appState: appState, isFullScreenOverlay: isFullScreenOverlay))
        observeFocusRequests(isFullScreenOverlay: isFullScreenOverlay)
    }

    @MainActor required init(rootView: NavigatorPanelView) {
        appState = rootView.appState
        super.init(rootView: rootView)
        observeFocusRequests(isFullScreenOverlay: rootView.isFullScreenOverlay)
    }

    private func observeFocusRequests(isFullScreenOverlay: Bool) {
        allowedTouchTypes.insert(.indirect)
        focusRequest = appState.$navigatorFocusRequest.dropFirst().sink { [weak self] _ in
            // AXPress 不一定产生 mouseDown；行激活同样须把后续按键交给可见的侧栏。
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.isVisible,
                      self.appState.isFullScreen == isFullScreenOverlay else { return }
                window.makeKey()
                window.makeFirstResponder(self)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }

    /// 桌面侧栏拖动父箔；全屏覆盖层由宿主箔统一拒绝移窗。
    var windowDragTarget: FloatingWindow? {
        (window as? FloatingWindow) ?? (window?.parent as? FloatingWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 列表行、搜索框和宽度手柄上的原始触摸同样归侧栏根视图所有。
        if NSApp.currentEvent?.type == .gesture, !isHidden, bounds.contains(convert(point, from: superview)) {
            return self
        }
        return super.hitTest(point)
    }

    override func touchesBegan(with event: NSEvent) {
        windowDragTarget?.handleWindowDragTouches(event, in: self)
    }

    override func touchesMoved(with event: NSEvent) {
        windowDragTarget?.handleWindowDragTouches(event, in: self)
    }

    override func touchesEnded(with event: NSEvent) {
        windowDragTarget?.handleWindowDragTouches(event, in: self)
    }

    override func touchesCancelled(with event: NSEvent) {
        windowDragTarget?.resetWindowDragTouches(keepingScrollSuppression: true)
    }

    static func enclosing(_ responder: NSResponder?) -> NavigatorHostingView? {
        var current = responder
        var seen = Set<ObjectIdentifier>()
        while let candidate = current, seen.insert(ObjectIdentifier(candidate)).inserted {
            if let host = candidate as? NavigatorHostingView { return host }
            // AppKit 的共享 field editor 可能挂在窗口上，通过委托找回侧栏搜索框。
            if let editor = candidate as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
                current = field
                continue
            }
            if let view = candidate as? NSView { current = view.superview ?? view.nextResponder }
            else { current = candidate.nextResponder }
        }
        return nil
    }
}

struct FullScreenNavigatorHost: NSViewRepresentable {
    let appState: AppState
    func makeNSView(context: Context) -> NavigatorHostingView {
        NavigatorHostingView(appState: appState, isFullScreenOverlay: true)
    }
    func updateNSView(_ nsView: NavigatorHostingView, context: Context) {}
}

/// 侧栏是独立窗口。按钮的外观由整张箔片的焦点决定，操作仍交给宿主。
struct NavigatorWindowControls: NSViewRepresentable {
    let isFullScreen: Bool
    let isTransitioning: Bool

    func makeNSView(context: Context) -> ButtonStack {
        let stack = ButtonStack()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7

        let controls: [(NSColor, String, String, Selector)] = [
            (.systemRed, "xmark", NSLocalizedString("Close (ContextMenu)", comment: ""), #selector(Coordinator.close(_:))),
            (.systemYellow, "minus", NSLocalizedString("Minimize", comment: ""), #selector(Coordinator.minimize(_:))),
            (.systemGreen, "arrow.up.left.and.arrow.down.right", NSLocalizedString("Enter Full Screen", comment: ""),
             #selector(Coordinator.toggleFullScreen(_:)))
        ]
        for (color, symbol, label, action) in controls {
            let button = WindowButton()
            button.title = ""
            button.isBordered = false
            button.color = color
            button.symbol = symbol
            button.target = context.coordinator
            button.action = action
            button.setAccessibilityLabel(label)
            button.toolTip = label
            stack.addArrangedSubview(button)
        }
        return stack
    }

    func updateNSView(_ stack: ButtonStack, context: Context) {
        for button in stack.buttons {
            button.isEnabled = !isTransitioning || button.action == #selector(Coordinator.close(_:))
        }
        let fullscreenLabel = isFullScreen ? NSLocalizedString("Exit Full Screen", comment: "")
            : NSLocalizedString("Enter Full Screen", comment: "")
        stack.buttons.last?.symbol = isFullScreen ? "arrow.down.right.and.arrow.up.left"
            : "arrow.up.left.and.arrow.down.right"
        stack.buttons.last?.setAccessibilityLabel(fullscreenLabel)
        stack.buttons.last?.toolTip = fullscreenLabel
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class ButtonStack: NSStackView {
        private var activityObserver: AnyCancellable?
        private var hoverArea: NSTrackingArea?
        fileprivate var buttons: [WindowButton] { arrangedSubviews.compactMap { $0 as? WindowButton } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            activityObserver = nil
            guard window != nil else { return }
            let changes: [Notification.Name] = [
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification
            ]
            activityObserver = Publishers.MergeMany(changes.map { NotificationCenter.default.publisher(for: $0) })
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateActivity() }
            updateActivity()
        }

        override func viewWillDraw() {
            updateActivity()
            super.viewWillDraw()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            for button in buttons { button.showsSymbol = true }
        }

        override func mouseExited(with event: NSEvent) {
            for button in buttons { button.showsSymbol = false }
        }

        static func isFoilActive(for window: NSWindow, keyWindow: NSWindow?, isApplicationActive: Bool) -> Bool {
            let foil = window.parent ?? window
            return isApplicationActive && (keyWindow === foil || keyWindow === window)
        }

        private func updateActivity() {
            guard let window else { return }
            let isActive = Self.isFoilActive(for: window, keyWindow: NSApp.keyWindow, isApplicationActive: NSApp.isActive)
            for button in buttons { button.isFoilActive = isActive }
        }
    }

    fileprivate final class WindowButton: NSButton {
        var color: NSColor = .systemGray
        var symbol = "" { didSet { if symbol != oldValue { needsDisplay = true } } }
        var showsSymbol = false { didSet { if showsSymbol != oldValue { needsDisplay = true } } }
        var isFoilActive = false { didSet { if isFoilActive != oldValue { needsDisplay = true } } }

        override var intrinsicContentSize: NSSize { NSSize(width: 14, height: 14) }

        override func draw(_ dirtyRect: NSRect) {
            let dot = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
            let isColored = isFoilActive && isEnabled
            let fill = isColored ? color : NSColor.quaternaryLabelColor
            (isHighlighted ? fill.withAlphaComponent(0.65) : fill).setFill()
            dot.fill()
            NSColor.separatorColor.setStroke()
            dot.lineWidth = 0.5
            dot.stroke()

            guard showsSymbol, isEnabled,
                  let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 7, weight: .bold)
                        .applying(.init(paletteColors: [isColored ? .black : .secondaryLabelColor]))) else { return }
            let origin = NSPoint(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2)
            image.draw(in: NSRect(origin: origin, size: image.size), from: .zero, operation: .sourceOver,
                       fraction: 0.75, respectFlipped: true, hints: nil)
        }
    }

    final class Coordinator: NSObject {
        private func controller(for button: NSButton) -> FloatingWindowController? {
            let window = button.window
            return (window?.parent ?? window)?.windowController as? FloatingWindowController
        }

        @objc func close(_ sender: NSButton) {
            controller(for: sender)?.requestUserClose()
        }

        @objc func minimize(_ sender: NSButton) {
            controller(for: sender)?.minimizeFoil()
        }

        @objc func toggleFullScreen(_ sender: NSButton) {
            controller(for: sender)?.toggleFullScreen()
        }
    }
}

extension NSWindow {
    /// 先为侧栏行点击取得键盘焦点，再把原事件交给按钮；搜索框随后仍可取得自己的输入焦点。
    func prepareNavigatorFocus(for event: NSEvent) {
        guard event.type == .leftMouseDown else { return }
        let hit = contentView?.hitTest(event.locationInWindow)
        if let host = NavigatorHostingView.enclosing(hit) {
            makeKey()
            makeFirstResponder(host)
        } else if NavigatorHostingView.enclosing(firstResponder) != nil {
            makeFirstResponder(nil)
        }
    }

    func synchronizeNavigatorFocus(_ state: AppState?) {
        guard let state else { return }
        let focused = isKeyWindow && NavigatorHostingView.enclosing(firstResponder)?.appState === state
        if state.isNavigatorFocused != focused { state.isNavigatorFocused = focused }
    }
}
