//
//  FloatingWindow.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import Cocoa
import PDFKit
import SwiftUI
import WebKit
import QuartzCore

public class FloatingWindow: NSWindow {
    struct ResizeEdges: OptionSet {
        let rawValue: UInt8

        static let left = ResizeEdges(rawValue: 1 << 0)
        static let right = ResizeEdges(rawValue: 1 << 1)
        static let bottom = ResizeEdges(rawValue: 1 << 2)
        static let top = ResizeEdges(rawValue: 1 << 3)
    }

    private var threeFingerWindowDrag = ThreeFingerWindowDrag()
    private var threeFingerCursorAnchor: (position: CGPoint, windowOrigin: NSPoint)?
    private var pendingThreeFingerOrigin: NSPoint?
    private var threeFingerDisplayLink: CADisplayLink?
    private(set) var isThreeFingerWindowDragActive = false

    // DisplayLink 持有 target；弱引用窗口，避免手势中关闭窗口时形成保留环。
    private final class DragDisplayTarget: NSObject {
        weak var window: FloatingWindow?

        init(window: FloatingWindow) { self.window = window }

        @objc func update(_ link: CADisplayLink) {
            guard let window else { link.invalidate(); return }
            window.flushPendingWindowDrag()
        }
    }
    private var isCommandDragCursorVisible = false
    private var isCommandWindowDragInProgress = false
    private var isPerformingWindowDrag = false
    private var isBackgroundWindowDragActive = false
    private var cursorBeforeWindowMove: NSCursor?
    private(set) var isActivatingForWindowDrag = false
    private var isEdgeResizeCursorVisible = false
    private var terminalHistoryCursor = TerminalHistoryCursor()
    private weak var resizeCursorTrackingView: NSView?
    private var resizeCursorTrackingArea: NSTrackingArea?
    private var currentAccumulatedMagnification: CGFloat = 1.0
    private var mouseMoveAnchor: (pointer: NSPoint, origin: NSPoint)?
    private var mouseMoveLocalMonitor: Any?
    private var mouseMoveGlobalMonitor: Any?
    private var mouseMoveStopButton: Int?
    static let resizeHitThickness: CGFloat = 8
    private static let resizeCornerExtent: CGFloat = 20
    private static let windowMoveCursor: NSCursor = {
        let closedHand = NSCursor.closedHand
        if closedHand.image.isValid { return closedHand }
        guard let arrows = NSImage(systemSymbolName: "arrow.up.and.down.and.arrow.left.and.right",
                                   accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) else {
            return .crosshair
        }
        return NSCursor(image: arrows, hotSpot: NSPoint(x: arrows.size.width / 2, y: arrows.size.height / 2))
    }()

    private var isMovingWithPointer: Bool {
        mouseMoveAnchor != nil || isThreeFingerWindowDragActive || isPerformingWindowDrag || isBackgroundWindowDragActive
    }

    public init(contentRect: NSRect, defer deferCreation: Bool) {
        super.init(
            contentRect: contentRect,
            // 缩放统一由下方命中检测处理，避免 AppKit 的外沿热区和角部范围与之冲突。
            styleMask: [.borderless, .miniaturizable],
            backing: .buffered,
            defer: deferCreation
        )

        // 设置无边框透明窗口
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true

        // 允许通过点击背景拖拽移动窗口
        self.isMovableByWindowBackground = true
        self.acceptsMouseMovedEvents = true

        // 确保在多个 Space (虚拟桌面) 中都可见，且支持全屏辅助模式
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // 默认普通层级
        self.level = .normal

    }

    public override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        synchronizeNavigatorFocus((windowController as? FloatingWindowController)?.appState)
        return accepted
    }

    public override func becomeKey() {
        super.becomeKey()
        synchronizeNavigatorFocus((windowController as? FloatingWindowController)?.appState)
    }

    public override func resignKey() {
        resetWindowDragTouches()
        super.resignKey()
        synchronizeNavigatorFocus((windowController as? FloatingWindowController)?.appState)
    }

    public override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        let controller = windowController as? FloatingWindowController
        guard !styleMask.contains(.fullScreen), controller?.usesFullScreenFrame != true,
              let screen = screen ?? NSScreen.main else {
            super.setFrame(frameRect, display: flag)
            return
        }
        // 所有尺寸入口统一遵守可用屏幕上限，历史恢复和程序化缩放也不能绕过。
        let size = Self.sizeFittingVisibleScreen(frameRect.size, visibleSize: screen.visibleFrame.size)
        var target = frameRect
        target.origin.y += frameRect.height - size.height
        target.size = size
        super.setFrame(target, display: flag)
    }

    nonisolated static func sizeFittingVisibleScreen(_ size: NSSize, visibleSize: NSSize) -> NSSize {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              visibleSize.width > 0, visibleSize.height > 0 else { return size }
        let scale = min(1, visibleSize.width / size.width, visibleSize.height / size.height)
        return NSSize(width: min(visibleSize.width, size.width * scale),
                      height: min(visibleSize.height, size.height * scale))
    }

    // 【重点说明】
    // 默认情况下，.borderless 窗口无法成为 key 窗口或 main 窗口，
    // 这会导致无法接受键盘事件（比如 TextEditor 无法打字，Cmd+W / Cmd+Q 快捷键失效）。
    // 因此必须重写以下两个属性并返回 true。

    public override var canBecomeKey: Bool {
        return true
    }

    public override var canBecomeMain: Bool {
        return true
    }

    /// 子窗口被 addChildWindow 后宿主 canHide 也可能被锁死；⌘H 必须仍能收起箔。
    public override var canHide: Bool {
        get { true }
        set { super.canHide = true }
    }

    public override func mouseEntered(with event: NSEvent) {
        (windowController as? FloatingWindowController)?.updateNavigatorEdgeHover(at: event.locationInWindow)
        super.mouseEntered(with: event)
    }

    func installResizeCursorTracking(in view: NSView) {
        if let resizeCursorTrackingArea, let resizeCursorTrackingView {
            resizeCursorTrackingView.removeTrackingArea(resizeCursorTrackingArea)
        }

        // acceptsMouseMovedEvents 不保证鼠标越界后还能收到最后一个 mouseMoved，显式跟踪整个内容区以可靠接收 mouseExited。
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        view.addTrackingArea(trackingArea)
        resizeCursorTrackingView = view
        resizeCursorTrackingArea = trackingArea
    }

    func shouldSuppressWindowDragEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .scrollWheel:
            return threeFingerWindowDrag.shouldSuppressScroll(
                phase: event.phase, momentumPhase: event.momentumPhase,
                hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas)
        case .swipe:
            return threeFingerWindowDrag.suppressesScrolling
        default:
            return false
        }
    }

    func resetWindowDragTouches(keepingScrollSuppression: Bool = false) {
        finishWindowDragUpdates()
        isThreeFingerWindowDragActive = false
        threeFingerWindowDrag.reset(keepingScrollSuppression: keepingScrollSuppression)
        threeFingerCursorAnchor = nil
        refreshWindowMoveCursor()
    }

    public override func close() {
        endPointerWindowMovement()
        super.close()
        // 等关窗通知保存完状态再卸下正文，避免 AppKit 当前事件延长内容视图的生命周期。
        contentView = nil
    }

    public override func orderOut(_ sender: Any?) {
        endPointerWindowMovement()
        super.orderOut(sender)
    }

    func endPointerWindowMovement() {
        endMouseMove()
        resetWindowDragTouches()
        endBackgroundWindowDrag()
    }

    private var canMoveWithMouse: Bool {
        isVisible && !NSApp.isHidden && !styleMask.contains(.fullScreen)
            && (windowController as? FloatingWindowController)?.usesFullScreenFrame != true
    }

    func addMouseMoveMenuItem(to menu: NSMenu) {
        guard canMoveWithMouse, !menu.items.contains(where: {
            $0.target === self && $0.action == #selector(beginMouseMove)
        }) else { return }
        let item = NSMenuItem(
            title: NSLocalizedString("Move (ContextMenu)", comment: ""),
            action: #selector(beginMouseMove),
            keyEquivalent: ""
        )
        item.target = self
        item.withSymbol("arrow.up.and.down.and.arrow.left.and.right")
        menu.addItem(item)
    }

    @objc func beginMouseMove() {
        startMouseMove(at: NSEvent.mouseLocation)
        // 菜单退出跟踪时可能重置指针，回到窗口事件循环后重新应用。
        DispatchQueue.main.async { [weak self] in self?.refreshWindowMoveCursor() }
    }

    func startMouseMove(at pointer: NSPoint) {
        guard canMoveWithMouse, mouseMoveAnchor == nil else { return }
        resetWindowDragTouches()
        // 从菜单关闭时的指针位置算位移，窗口不会跳到鼠标下。
        mouseMoveAnchor = (pointer, frame.origin)
        refreshWindowMoveCursor()
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let events = buttons.union(.mouseMoved)

        mouseMoveLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self, self.handleMouseMoveEvent(event.type, at: NSEvent.mouseLocation),
                  event.window === self else { return event }
            // 点在箔内时，这次点击只负责放下窗口。
            self.mouseMoveStopButton = event.buttonNumber
            return nil
        }
        // 指针离开箔或进入其他应用时，仍可移动和放下窗口。
        mouseMoveGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            _ = self?.handleMouseMoveEvent(event.type, at: NSEvent.mouseLocation)
        }
    }

    /// 返回这次事件是否是用于放下窗口的鼠标按下。
    @discardableResult
    func handleMouseMoveEvent(_ type: NSEvent.EventType, at pointer: NSPoint) -> Bool {
        guard let anchor = mouseMoveAnchor else { return false }
        switch type {
        case .mouseMoved:
            guard canMoveWithMouse else {
                endMouseMove()
                return false
            }
            let origin = NSPoint(
                x: anchor.origin.x + (pointer.x - anchor.pointer.x),
                y: anchor.origin.y + (pointer.y - anchor.pointer.y)
            )
            if origin != frame.origin { setFrameOrigin(origin) }
            refreshWindowMoveCursor()
            return false
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            endMouseMove()
            return true
        default:
            return false
        }
    }

    private func endMouseMove() {
        mouseMoveAnchor = nil
        if let mouseMoveLocalMonitor {
            NSEvent.removeMonitor(mouseMoveLocalMonitor)
            self.mouseMoveLocalMonitor = nil
        }
        if let mouseMoveGlobalMonitor {
            NSEvent.removeMonitor(mouseMoveGlobalMonitor)
            self.mouseMoveGlobalMonitor = nil
        }
        refreshWindowMoveCursor()
    }

    private func finishWindowDragUpdates() {
        flushPendingWindowDrag()
        threeFingerDisplayLink?.invalidate()
        threeFingerDisplayLink = nil
    }

    func flushPendingWindowDrag() {
        threeFingerDisplayLink?.isPaused = true
        guard let origin = pendingThreeFingerOrigin else { return }
        pendingThreeFingerOrigin = nil
        guard origin != frame.origin else { return }
        setFrameOrigin(origin)
        if let anchor = threeFingerCursorAnchor {
            // 用起始锚点避免像素取整累积漂移；Warp 不派发正文鼠标事件。
            let target = ThreeFingerWindowDrag.cursorPosition(
                anchor.position, followingWindowFrom: anchor.windowOrigin, to: frame.origin)
            _ = CGWarpMouseCursorPosition(target)
        }
        refreshWindowMoveCursor()
    }

    func handleWindowDragTouches(_ event: NSEvent, in sourceView: NSView) {
        guard !styleMask.contains(.fullScreen),
              (windowController as? FloatingWindowController)?.appState.isFullScreen != true,
              sourceView.window === self || sourceView.window?.parent === self else {
            resetWindowDragTouches()
            return
        }
        // 侧栏触点锁定在伴随窗口的视图上，不能用父箔的 contentView 查询。
        let touches = event.touches(matching: .touching, in: sourceView)
            .filter { $0.type == .indirect && !$0.isResting }
        let contacts = touches.compactMap { touch -> ThreeFingerWindowDrag.Contact? in
            guard let identity = touch.identity as? AnyHashable else { return nil }
            return .init(identity: identity,
                         position: NSPoint(x: touch.normalizedPosition.x * touch.deviceSize.width,
                                           y: touch.normalizedPosition.y * touch.deviceSize.height))
        }
        handleWindowDragContacts(contacts)
    }

    func handleWindowDragContacts(_ contacts: [ThreeFingerWindowDrag.Contact]) {
        let wasDragging = threeFingerWindowDrag.isDragging
        let origin = threeFingerWindowDrag.update(
            contacts: contacts, windowOrigin: pendingThreeFingerOrigin ?? frame.origin)
        guard threeFingerWindowDrag.isTracking else {
            finishWindowDragUpdates()
            threeFingerCursorAnchor = nil
            if isThreeFingerWindowDragActive {
                isThreeFingerWindowDragActive = false
                refreshWindowMoveCursor()
                (windowController as? FloatingWindowController)?.autoSwapNavigatorSideIfNeeded()
            }
            return
        }
        if !threeFingerWindowDrag.isDragging {
            finishWindowDragUpdates()
            threeFingerCursorAnchor = CGEvent(source: nil).map { ($0.location, frame.origin) }
        }
        if let origin {
            isThreeFingerWindowDragActive = true
            if !wasDragging {
                activateForWindowDrag()
                refreshWindowMoveCursor()
                pendingThreeFingerOrigin = origin
                flushPendingWindowDrag()
            } else {
                // 一帧内只提交最新触点位置，避免堆积窗口/侧栏移动与指针同步。
                pendingThreeFingerOrigin = origin
                if threeFingerDisplayLink == nil {
                    let target = DragDisplayTarget(window: self)
                    let link = displayLink(target: target, selector: #selector(DragDisplayTarget.update(_:)))
                    threeFingerDisplayLink = link
                    link.add(to: .main, forMode: .common)
                }
                threeFingerDisplayLink?.isPaused = false
            }
        }
    }

    func activateForWindowDrag() {
        // ⌘ 移窗和三指移窗绕过普通点击派发，需在开始移动时显式激活目标箔。
        isActivatingForWindowDrag = true
        defer { isActivatingForWindowDrag = false }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    func performFoilDrag(with event: NSEvent) {
        isPerformingWindowDrag = true
        refreshWindowMoveCursor()
        defer {
            isPerformingWindowDrag = false
            refreshWindowMoveCursor()
        }
        performDrag(with: event)
    }

    func trackBackgroundWindowDrag() {
        if !isPerformingWindowDrag, mouseMoveAnchor == nil {
            isBackgroundWindowDragActive = true
        }
        refreshWindowMoveCursor()
    }

    func endBackgroundWindowDrag() {
        guard isBackgroundWindowDragActive else { return }
        isBackgroundWindowDragActive = false
        refreshWindowMoveCursor()
    }

    func refreshWindowMoveCursor() {
        let cursor = Self.windowMoveCursor
        if isMovingWithPointer {
            if cursorBeforeWindowMove == nil { cursorBeforeWindowMove = NSCursor.current }
            if NSCursor.current !== cursor { cursor.set() }
        } else if let previous = cursorBeforeWindowMove {
            cursorBeforeWindowMove = nil
            // 指针离开箔后，保留其他视图已经设置的光标。
            if NSCursor.current === cursor { previous.set() }
        }
    }

    public override func sendEvent(_ event: NSEvent) {
        if let button = mouseMoveStopButton {
            switch event.type {
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                if event.buttonNumber == button {
                    mouseMoveStopButton = nil
                    return
                }
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                if event.buttonNumber == button { return }
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if event.buttonNumber == button { mouseMoveStopButton = nil }
            default:
                break
            }
        }
        let modifiers = KeyboardShortcut.effectiveModifiers(for: event)
        if event.type == .keyDown, handleIncognitoShortcut(event) { return }
        // 三指序列期间不把同一动作解释为正文滚动或网页后退。
        if shouldSuppressWindowDragEvent(event) { return }
        if event.type == .leftMouseDown { resetWindowDragTouches() }

        // ⌘ 拖窗的整段鼠标序列归窗口所有；否则残余 dragged 会让终端凭空建立文字选区。
        // performDrag 可能已消费 mouseUp，下一次 mouseDown 也要清除状态。
        if event.type == .leftMouseDown { isCommandWindowDragInProgress = false }
        if isCommandWindowDragInProgress,
           event.type == .leftMouseDragged || event.type == .leftMouseUp {
            if event.type == .leftMouseUp { isCommandWindowDragInProgress = false }
            return
        }

        let isContextClick = event.type == .rightMouseDown
            || (event.type == .leftMouseDown && modifiers.contains(.control) && !modifiers.contains(.command))
        if isContextClick, let contentView, let menu = makeImageContextMenu() {
            // 让 AppKit 按屏幕可用空间放置原生右键菜单，并跟踪原始点击的按下和释放。
            NSMenu.popUpContextMenu(menu, with: event, for: contentView)
            return
        }

        // 内容视图可能在 mouseMoved/Entered 中设置文本光标；派发结束后再恢复边缘光标。
        // 子视图的 mouseExited 不代表离开窗口，始终按当前指针位置重新判断。
        defer {
            if isMovingWithPointer {
                refreshWindowMoveCursor()
            } else {
                if (windowController as? FloatingWindowController)?.appState.terminalSession != nil {
                    terminalHistoryCursor.update(in: self, event: event, suppressed: modifiers.contains(.command))
                }
                switch event.type {
                case .mouseEntered, .mouseMoved, .mouseExited, .cursorUpdate, .flagsChanged:
                    if !modifiers.contains(.command) {
                        let point = convertPoint(fromScreen: NSEvent.mouseLocation)
                        if !updateEdgeResizeCursor(at: point),
                           let state = (windowController as? FloatingWindowController)?.appState {
                            state.readingState.contentSearch.cursor(at: point, in: self)?.set()
                        }
                    }
                default:
                    break
                }
            }
        }

        if event.type == .flagsChanged {
            let isCommandPressed = modifiers.contains(.command)
            updateCommandDragCursor(isCommandPressed: isCommandPressed)
            if let controller = self.windowController as? FloatingWindowController {
                controller.appState.isCommandKeyPressed = isCommandPressed
                controller.appState.isOptionKeyPressed = modifiers.contains(.option)
            }
        }

        if event.type == .mouseMoved
            || event.type == .leftMouseDragged
            || event.type == .leftMouseDown
            || event.type == .scrollWheel {
            (windowController as? FloatingWindowController)?.handleMediaPointerActivity(at: event.locationInWindow)
        }

        if event.type == .mouseEntered || event.type == .mouseMoved || event.type == .cursorUpdate {
            if let controller = self.windowController as? FloatingWindowController {
                controller.updateNavigatorEdgeHover(at: event.locationInWindow)
            }
            let onResizeEdge = !modifiers.contains(.command)
                && updateEdgeResizeCursor(at: event.locationInWindow)
            // 只拦截 cursorUpdate 以保持缩放光标。mouseEntered/Moved 必须下发：
            // 从箔外再进入时指针必经 8pt 热区，若此处 return，窗口内 tracking area 会卡在 exited。
            if onResizeEdge, !Self.shouldDeliverToViews(eventType: event.type, isOnResizeEdge: true) {
                return
            }
        }

        if event.type == .mouseExited {
            if let controller = self.windowController as? FloatingWindowController {
                controller.updateNavigatorEdgeHover(at: nil)
            }
            resetEdgeResizeCursor()
        }

        // 透明全尺寸内容视图会让部分 macOS 版本的上下边缘命中落到内容层，窗口级处理可保证四边均可缩放。
        if event.type == .leftMouseDown,
           !modifiers.contains(.command),
           (windowController as? FloatingWindowController)?.appState.isFullScreen != true,
           let edges = resizeEdges(at: event.locationInWindow) {
            performEdgeResize(with: event, edges: edges)
            return
        }

        // Command + 拖拽始终交由 AppKit 移动整个窗口，并屏蔽内容视图的默认交互。
        if event.type == .leftMouseDown,
           modifiers.contains(.command),
           (windowController as? FloatingWindowController)?.appState.isFullScreen != true {
            updateCommandDragCursor(isCommandPressed: true)
            isCommandWindowDragInProgress = true
            activateForWindowDrag()
            performFoilDrag(with: event)
            updateCommandDragCursor(isCommandPressed: NSEvent.modifierFlags.contains(.command))
            return
        }

        if !modifiers.contains(.command),
           let terminal = (windowController as? FloatingWindowController)?.appState.terminalSession?.view,
           terminal.window === self,
           (terminal.hasLocalSelectionGesture && [.leftMouseDragged, .leftMouseUp, .mouseMoved].contains(event.type)
            || contentView?.hitTest(event.locationInWindow) === terminal) {
            // 终端事件在窗口层截获，不能依赖 AppKit 的默认点击激活流程。
            if event.type == .leftMouseDown, !isKeyWindow {
                activateForWindowDrag()
            }
            if terminal.handleTerminalPointerEvent(event) { return }
        }

        if event.type == .keyDown,
           (windowController as? FloatingWindowController)?.appState.terminalConfiguration != nil,
           !modifiers.contains(.command) {
            if let session = (windowController as? FloatingWindowController)?.appState.terminalSession,
               firstResponder === session.view {
                // Control 窗口布局键仍优先，其余输入统一经过终端的协商编码入口。
                if modifiers.contains(.control) { _ = performKeyEquivalent(with: event) }
                else { session.view.handleTerminalKeyDown(with: event) }
                return
            }
            super.sendEvent(event)
            return
        }

        prepareNavigatorFocus(for: event)
        if event.type == .keyDown,
           let state = (windowController as? FloatingWindowController)?.appState,
           state.handleNavigatorKeyDown(event) { return }

        // 不可编辑正文的上下键滚动内容，先于列表切项处理；搜索输入中仍交给导航搜索。
        if event.type == .keyDown,
           let controller = self.windowController as? FloatingWindowController,
           controller.appState.verticalArrowsScrollContent,
           !controller.appState.isNavigatorSearchActive,
           !controller.appState.readingState.contentSearch.isPresented,
           KeyboardShortcut.effectiveModifiers(for: event).isEmpty,
           event.keyCode == 125 || event.keyCode == 126 {
            scrollReadOnlyContent(by: event.keyCode == 125 ? 1 : -1, isExtensionDocument: controller.appState.readingState.isExtensionDocument)
            return
        }

        if event.type == .keyDown,
           let controller = self.windowController as? FloatingWindowController,
           (controller.appState.handleNavigatorKeyDown(event) || controller.appState.handleChapterKeyDown(event) || controller.appState.handleFileListKeyDown(event)) {
            return
        }

        // PDF 翻页使用窗口级键盘事件，避免焦点落在 PDFView 的子视图时快捷键失效。
        if event.type == .keyDown,
           let controller = self.windowController as? FloatingWindowController,
           controller.appState.readingState.isPDFDocument {
            let notificationName: Notification.Name?
            if KeyboardShortcutStore.shared.matches(event, identifier: "go.previousPage") {
                notificationName = .shouldGoToPreviousPDFPage
            } else if KeyboardShortcutStore.shared.matches(event, identifier: "go.nextPage") {
                notificationName = .shouldGoToNextPDFPage
            } else {
                notificationName = nil
            }

            if let notificationName {
                NotificationCenter.default.post(
                    name: notificationName,
                    object: nil,
                    userInfo: ["id": controller.appState.readingState.id]
                )
                return
            }
            // 清除或改写翻页键后，不能再由 PDFKit 的原生方向键处理恢复旧行为。
            if modifiers.isEmpty {
                let identifier = event.keyCode == 123 ? "go.previousPage" : event.keyCode == 124 ? "go.nextPage" : nil
                if let identifier, !KeyboardShortcutStore.shared.usesDefault(identifier) { return }
            }
        }

        if event.type == .keyDown, handleMediaShortcut(event) { return }

        if event.type == .scrollWheel, modifiers.contains(.command) {
            if !handleCommandScroll(event, at: event.locationInWindow) {
                super.sendEvent(event)
            }
            return
        }

        if event.type == .magnify {
            if !handleMagnification(event) { super.sendEvent(event) }
            return
        }

        // 无边框 PDF 普通滚轮仍不滚动正文；缩放后的内容由 PDFKit 适配。
        if event.type == .scrollWheel,
           let controller = windowController as? FloatingWindowController,
           controller.appState.readingState.isPDFDocument,
           !controller.appState.isFullScreen, !controller.appState.showBorder { return }

        super.sendEvent(event)
    }

    /// 复用原有捏合行为处理本地与后台事件；Mac Mouse Fix 的合成事件可能不带 ⌘。
    @discardableResult
    func handleMagnification(_ event: NSEvent) -> Bool {
        guard event.type == .magnify,
              let controller = windowController as? FloatingWindowController else { return false }
        let state = controller.appState
        let isPDF = state.readingState.isPDFDocument && !state.showBorder && !state.isFullScreen
        let isImage = state.isFullScreen ? controller.isScalableImage
            : state.readingState.usesImagePresentation
                && !state.readingState.isExternalMediaDocument
                && !state.readingState.isPDFDocument
                && !state.readingState.isQuickLookDocument
        let isWindow = !state.isFullScreen && (state.readingState.imageURL == nil
            || state.readingState.isExternalMediaDocument
            || state.readingState.isQuickLookDocument
            || state.readingState.webURL != nil)
        guard isPDF || isImage || isWindow else { return false }
        let phase = event.phase
        if phase.contains(.began) {
            currentAccumulatedMagnification = 1
        }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            if isPDF {
                controller.finishPDFWindowResize()
            } else if isImage {
                controller.finishInteractiveImageMagnification()
            } else {
                NotificationCenter.default.post(name: .shouldEndWindowPinchResize, object: nil,
                                                userInfo: ["id": state.id])
            }
            currentAccumulatedMagnification = 1
        } else if phase.contains(.changed) || phase.isEmpty || (state.isFullScreen && phase.contains(.began)) {
            currentAccumulatedMagnification += event.magnification
            if isPDF {
                controller.resizePDFWindowForMagnification(currentAccumulatedMagnification)
            } else if isImage {
                controller.applyInteractiveImageMagnification(currentAccumulatedMagnification)
            } else {
                NotificationCenter.default.post(name: .shouldResizeWindowWithPinch, object: nil,
                                                userInfo: ["id": state.id, "magnification": currentAccumulatedMagnification])
            }
        }
        return true
    }

    /// 本地派发与后台监听共用缩放入口；不激活窗口，也不改变键盘焦点。
    /// PDF 原生缩放及非图片全屏交互仍由 AppKit 内容视图处理。
    @discardableResult
    func handleCommandScroll(_ event: NSEvent, at point: NSPoint) -> Bool {
        guard event.type == .scrollWheel,
              event.modifierFlags.contains(.command),
              let controller = windowController as? FloatingWindowController else { return false }
        if controller.shouldCommandScrollResizeNavigator(at: point) {
            controller.handleNavigatorCommandScroll(event)
            return true
        }
        let state = controller.appState
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
        let factor = 1 + delta * (event.hasPreciseScrollingDeltas ? 0.003 : 0.03)
        if state.isFullScreen {
            guard controller.isScalableImage else { return false }
            controller.applyInteractiveImageZoom(factor: factor)
        } else if state.readingState.isPDFDocument {
            guard !state.showBorder else { return false }
            controller.resizePDFWindowForScroll(factor: factor)
        } else if state.readingState.usesImagePresentation
                    && !state.readingState.isQuickLookDocument
                    && !state.readingState.isAudioDocument
                    && !(state.readingState.isVideoDocument && state.showBorder) {
            controller.applyInteractiveImageZoom(factor: factor)
        } else {
            controller.setWindowSize(NSSize(width: frame.width * factor, height: frame.height * factor),
                                     keepWidth: false, animated: false)
            controller.scheduleInteractiveZoomCommit()
        }
        return true
    }

    /// 上下键每次滚动约一行正文。EPUB 页面脚本被禁用，但宿主求值仍可用于滚动。
    private func scrollReadOnlyContent(by direction: Int, isExtensionDocument: Bool) {
        let step: CGFloat = 40
        if isExtensionDocument {
            guard let webView = Self.descendant(of: contentView, as: WKWebView.self) else { return }
            webView.evaluateJavaScript("window.scrollBy(0, \(CGFloat(direction) * step));")
            return
        }
        // 代码预览是专用 WebKit 视图，不能按通用 WKWebView 处理（网页与 EPUB 保持原行为）。
        if let codeView = Self.descendant(of: contentView, as: CodePreviewWebView.self) {
            codeView.scrollContent(by: CGFloat(direction) * step)
            return
        }
        // 只滚动只读文本视图；可编辑编辑器保留原生光标与上下移动。
        guard let scrollView = Self.descendant(of: contentView, as: NSScrollView.self, where: {
            ($0.documentView as? NSTextView)?.isEditable == false
        }) else { return }
        let clipView = scrollView.contentView
        var origin = clipView.bounds.origin
        origin.y += CGFloat(direction) * step
        clipView.scroll(to: clipView.constrainBoundsRect(NSRect(origin: origin, size: clipView.bounds.size)).origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    private static func descendant<T: NSView>(
        of view: NSView?,
        as type: T.Type,
        where predicate: (T) -> Bool = { _ in true }
    ) -> T? {
        guard let view else { return nil }
        if let match = view as? T, predicate(match) { return match }
        for subview in view.subviews {
            if let match = descendant(of: subview, as: type, where: predicate) { return match }
        }
        return nil
    }

    /// 播放控制在内容视图前匹配，设置变更后旧键位不再触发。
    private func handleMediaShortcut(_ event: NSEvent) -> Bool {
        guard let controller = windowController as? FloatingWindowController,
              controller.appState.readingState.isExternalMediaDocument else { return false }
        let shortcuts = KeyboardShortcutStore.shared
        if shortcuts.matches(event, identifier: "playback.toggle") {
            if !event.isARepeat {
                NotificationCenter.default.post(name: .shouldToggleVideoPlayback, object: nil,
                                                userInfo: ["id": controller.appState.readingState.id])
            }
            return true
        }
        for (identifier, keyCode) in [("playback.backward", UInt16(123)), ("playback.forward", UInt16(124))] {
            if shortcuts.matches(event, identifier: identifier) {
                postMediaSeek(keyCode: keyCode, for: controller.appState.readingState)
                return true
            }
        }
        // AVPlayerView 也有原生空格与方向键处理，改键后截住旧默认键。
        if KeyboardShortcut.effectiveModifiers(for: event).isEmpty {
            let identifier: String?
            switch event.keyCode {
            case 49: identifier = "playback.toggle"
            case 123: identifier = "playback.backward"
            case 124: identifier = "playback.forward"
            default: identifier = nil
            }
            if let identifier, !shortcuts.usesDefault(identifier) { return true }
        }
        return false
    }

    /// 事件是否为 ⌘1-9（打开最近历史）；仅在空白箔窗口内消费，不作为可配置快捷键。
    static func matchedRecentHistoryIndex(_ event: NSEvent) -> Int? {
        guard KeyboardShortcut.effectiveModifiers(for: event) == [.command],
              let chars = event.charactersIgnoringModifiers, chars.count == 1,
              let digit = Int(chars), (1...9).contains(digit) else { return nil }
        return digit
    }

    /// 左右方向键快退/快进：步长实时读取设置，通知由当前窗口的媒体控制器消费。
    private func postMediaSeek(keyCode: UInt16, for appState: AppState) {
        let step = SettingsStore.shared.mediaSeekStepInterval
        NotificationCenter.default.post(
            name: .shouldSeekMediaPlayback,
            object: nil,
            userInfo: [
                "id": appState.id,
                "delta": keyCode == 123 ? -step : step
            ]
        )
    }

    /// 边缘缩放只拦截 cursorUpdate。进入/移动事件交给视图，否则离开箔再进入后 hover 会失效。
    static func shouldDeliverToViews(eventType: NSEvent.EventType, isOnResizeEdge: Bool) -> Bool {
        if !isOnResizeEdge { return true }
        return eventType != .cursorUpdate
    }

    static func resizeEdges(at point: NSPoint, in size: NSSize) -> ResizeEdges? {
        let bounds = NSRect(origin: .zero, size: size)
        // 窗口外坐标不能继续命中最近的边，否则离开窗口后会残留甚至切换成错误方向的缩放光标。
        guard point.x >= bounds.minX,
              point.x < bounds.maxX,
              point.y >= bounds.minY,
              point.y < bounds.maxY else {
            return nil
        }

        var edges: ResizeEdges = []
        let nearLeft = point.x <= resizeHitThickness
        let nearRight = point.x >= bounds.maxX - resizeHitThickness
        let nearBottom = point.y <= resizeHitThickness
        let nearTop = point.y >= bounds.maxY - resizeHitThickness

        if nearLeft { edges.insert(.left) }
        if nearRight { edges.insert(.right) }
        if nearBottom { edges.insert(.bottom) }
        if nearTop { edges.insert(.top) }

        // 四角沿两条相邻边扩大命中范围，确保角拖拽始终同时改变宽高。
        if nearLeft || nearRight {
            if point.y <= resizeCornerExtent { edges.insert(.bottom) }
            if point.y >= bounds.maxY - resizeCornerExtent { edges.insert(.top) }
        }
        if nearBottom || nearTop {
            if point.x <= resizeCornerExtent { edges.insert(.left) }
            if point.x >= bounds.maxX - resizeCornerExtent { edges.insert(.right) }
        }
        return edges.isEmpty ? nil : edges
    }

    private func resizeEdges(at point: NSPoint) -> ResizeEdges? {
        guard (windowController as? FloatingWindowController)?.appState.isFullScreen != true else {
            return nil
        }
        return Self.resizeEdges(at: point, in: frame.size)
    }

    private func updateEdgeResizeCursor(at point: NSPoint) -> Bool {
        guard !isMovingWithPointer else { return false }
        guard let edges = resizeEdges(at: point) else {
            resetEdgeResizeCursor()
            return false
        }

        cursor(for: edges).set()
        isEdgeResizeCursorVisible = true
        return true
    }

    private func resetEdgeResizeCursor() {
        guard isEdgeResizeCursorVisible else { return }
        isEdgeResizeCursorVisible = false
        if !isCommandDragCursorVisible, !isMovingWithPointer {
            NSCursor.arrow.set()
        }
    }

    public override func mouseExited(with event: NSEvent) {
        (windowController as? FloatingWindowController)?.updateNavigatorEdgeHover(at: nil)
        resetEdgeResizeCursor()
        super.mouseExited(with: event)
    }

    private func cursor(for edges: ResizeEdges) -> NSCursor {
        let position: NSCursor.FrameResizePosition
        switch (edges.contains(.left), edges.contains(.right), edges.contains(.bottom), edges.contains(.top)) {
        case (true, false, false, true): position = .topLeft
        case (false, true, false, true): position = .topRight
        case (true, false, true, false): position = .bottomLeft
        case (false, true, true, false): position = .bottomRight
        case (true, false, false, false): position = .left
        case (false, true, false, false): position = .right
        case (false, false, true, false): position = .bottom
        default: position = .top
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }

    private func performEdgeResize(with event: NSEvent, edges: ResizeEdges) {
        guard let controller = windowController as? FloatingWindowController else { return }

        let initialFrame = frame
        let initialMouseLocation = NSEvent.mouseLocation
        controller.beginManualLiveResize()
        defer {
            controller.endManualLiveResize()

            let mouseLocationInWindow = convertPoint(fromScreen: NSEvent.mouseLocation)
            _ = updateEdgeResizeCursor(at: mouseLocationInWindow)
        }

        while let nextEvent = NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            if nextEvent.type == .leftMouseUp { break }

            let mouseLocation = NSEvent.mouseLocation
            let offset = NSPoint(
                x: mouseLocation.x - initialMouseLocation.x,
                y: mouseLocation.y - initialMouseLocation.y
            )
            let rawSize = Self.edgeResizeSize(initialFrame: initialFrame, offset: offset, edges: edges)
            let constrainedSize = controller.constrainedManualResizeSize(rawSize, from: initialFrame.size)
            let resizedFrame = Self.edgeResizeFrame(
                initialFrame: initialFrame,
                constrainedSize: constrainedSize,
                edges: edges
            )
            setFrame(resizedFrame, display: true)
        }
    }

    static func edgeResizeSize(initialFrame: NSRect, offset: NSPoint, edges: ResizeEdges) -> NSSize {
        var width = initialFrame.width
        var height = initialFrame.height
        if edges.contains(.left) { width -= offset.x }
        if edges.contains(.right) { width += offset.x }
        if edges.contains(.bottom) { height -= offset.y }
        if edges.contains(.top) { height += offset.y }
        return NSSize(width: max(1, width), height: max(1, height))
    }

    static func edgeResizeFrame(initialFrame: NSRect, constrainedSize: NSSize, edges: ResizeEdges) -> NSRect {
        let originX = edges.contains(.left) ? initialFrame.maxX - constrainedSize.width : initialFrame.minX
        let originY = edges.contains(.bottom) ? initialFrame.maxY - constrainedSize.height : initialFrame.minY
        return NSRect(origin: NSPoint(x: originX, y: originY), size: constrainedSize)
    }

    private func updateCommandDragCursor(isCommandPressed: Bool) {
        guard isCommandDragCursorVisible != isCommandPressed else { return }

        isCommandDragCursorVisible = isCommandPressed
        (isCommandPressed ? NSCursor.openHand : NSCursor.arrow).set()
    }

    @objc public func copy(_ sender: Any?) {
        guard let controller = windowController as? FloatingWindowController else { return }
        if controller.appState.readingState.isQuickLookDocument {
            // 文档复制只面向选择的文字，不落入图片快照路径。
            if let textView = contentView?.findSubview(ofType: NSTextView.self), textView.selectedRange().length > 0 {
                textView.copy(sender)
            }
        } else if controller.appState.readingState.isPDFDocument,
           let pdfView = contentView?.findSubview(ofType: PDFView.self) {
            if let selection = pdfView.currentSelection,
               let text = selection.string,
               !text.isEmpty {
                pdfView.copy(sender)
            } else {
                pdfView.copyCurrentPageToPasteboard()
            }
        } else if controller.appState.readingState.isCamera {
            controller.appState.readingState.copyCameraFrameToPasteboard()
        } else if controller.appState.readingState.isAudioDocument {
            controller.appState.readingState.copyAudioCoverToPasteboard()
        } else if !controller.appState.readingState.isExternalMediaDocument {
            controller.appState.readingState.copyCurrentImageToPasteboard()
        }
    }

    public override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let enabled = validateFoilContextMenuItem(menuItem) { return enabled }
        if menuItem.action == #selector(FloatingWindow.copy(_:)) {
            guard let controller = windowController as? FloatingWindowController else { return false }
            if controller.appState.readingState.isQuickLookDocument {
                return (contentView?.findSubview(ofType: NSTextView.self)?.selectedRange().length ?? 0) > 0
            }
            if controller.appState.readingState.isAudioDocument {
                return controller.appState.readingState.audioCoverImage != nil
            }
            return controller.appState.readingState.isCamera
                ? controller.appState.readingState.cameraController?.hasFrame == true
                : controller.appState.readingState.imageURL != nil && controller.appState.readingState.webURL == nil && !controller.appState.readingState.isExternalMediaDocument
        }
        return super.validateMenuItem(menuItem)
    }

    // 重写 performKeyEquivalent(with:)：默认键位下保留既有的窗口直属处理；改键后的可配置命令统一走主菜单。
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleIncognitoShortcut(event) { return true }
        if let controller = windowController as? FloatingWindowController,
           controller.appState.handleContentSearchKey(event) { return true }

        if event.modifierFlags.contains(.control), !event.modifierFlags.contains(.command),
           let session = (windowController as? FloatingWindowController)?.appState.terminalSession,
           firstResponder === session.view {
            // 窗口布局命令先走当前菜单键位，避免被终端的 Control 输入截获。
            if KeyboardShortcutCatalog.window.contains(where: {
                $0.id.hasPrefix("window.") && KeyboardShortcutStore.shared.matches(event, identifier: $0.id)
            }), NSApplication.shared.mainMenu?.performKeyEquivalent(with: event) == true {
                return true
            }
            session.view.handleTerminalKeyDown(with: event)
            return true
        }
        // 列表切项必须赶在主菜单匹配 PDF 翻页方向键之前处理。
        if let controller = windowController as? FloatingWindowController,
           (controller.appState.handleNavigatorKeyDown(event) || controller.appState.handleChapterKeyDown(event) || controller.appState.handleFileListKeyDown(event)) {
            return true
        }

        let modifiers = KeyboardShortcut.effectiveModifiers(for: event)
        let delegate = NSApplication.shared.delegate as? AppDelegate

        // ⌘1-9 打开最近历史仅在空白箔有效：菜单不再绑定该键，改由空白箔窗口直属处理。
        if let controller = windowController as? FloatingWindowController,
           controller.appState.canOpenRecentHistory,
           let index = Self.matchedRecentHistoryIndex(event),
           let config = HistoryManager.shared.historyConfigs.filter({ SettingsStore.shared.appleMusicLibraryEnabled || $0.appleMusicReference == nil }).dropFirst(index - 1).first {
            withAnimation(.easeInOut(duration: 0.35)) {
                _ = controller.appState.loadConfig(config)
                controller.appState.startTerminalForExplicitOpen()
            }
            return true
        }

        if handleMediaShortcut(event) { return true }

        // 默认全屏键 ⌃⌘F：保持窗口直属切换，避免内容视图吞键。
        if delegate?.isUsingDefaultShortcut("view.toggleFullScreen") == true,
           modifiers == [.command, .control],
           event.charactersIgnoringModifiers?.lowercased() == "f",
           let controller = windowController as? FloatingWindowController {
            controller.toggleFullScreen()
            return true
        }

        // 默认增大箔键 ⇧⌘+：保持窗口直属处理，确保各内容模式都可响应。
        if delegate?.isUsingDefaultShortcut("view.zoomInWindow") == true,
           modifiers == [.command, .shift],
           let chars = event.charactersIgnoringModifiers,
           chars == "+" || chars == "=" {
            delegate?.zoomInWindowAction()
            return true
        }

        // 默认适配图片键 ⌘[ / ⌘]：仅在图片有边框时生效。
        if modifiers == .command,
           let chars = event.charactersIgnoringModifiers,
           chars == "[" || chars == "]" {
            let identifier = chars == "[" ? "view.fitWindowToImage" : "view.fitImageToWindowWidth"
            if delegate?.isUsingDefaultShortcut(identifier) == true,
               let controller = windowController as? FloatingWindowController {
                let isImageMode = controller.appState.readingState.usesImagePresentation
                if isImageMode && controller.appState.showBorder {
                    if chars == "[" {
                        controller.fitWindowToCurrentImageSize()
                    } else {
                        controller.fitImageToWindowWidth()
                    }
                    return true
                }
            }
        }

        // ⌘, 打开设置；内容视图（尤其是网页）不得吞掉该系统偏好快捷键。
        if modifiers == .command,
           event.charactersIgnoringModifiers == "," {
            delegate?.showSettingsAction()
            return true
        }

        // 两种保存命令优先于网页和文档内的按键处理；禁用时也不让网页执行自己的保存。
        if event.charactersIgnoringModifiers?.lowercased() == "s",
           modifiers == .command || modifiers == [.command, .shift] {
            if modifiers == .command { delegate?.saveContentImageAction() }
            else { delegate?.saveAsAction() }
            return true
        }

        // 可配置的菜单快捷键优先交由主菜单处理，避免被网页等内容视图吞掉。
        if delegate?.matchesConfigurableShortcut(event) == true {
            if let mainMenu = NSApplication.shared.mainMenu, mainMenu.performKeyEquivalent(with: event) {
                return true
            }
        }

        // 内容放大同时接受不带 Shift 的 ⌘=，与菜单里的 ⌘+ 互补。
        if delegate?.isUsingDefaultShortcut("view.zoomInContent") == true,
           modifiers == .command,
           event.charactersIgnoringModifiers == "=",
           let controller = windowController as? FloatingWindowController {
            controller.zoomIn()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    /// Option-Esc 可能先被文本补全或终端消费，必须在送入内容控件前处理当前配置。
    func handleIncognitoShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              KeyboardShortcutStore.shared.matches(event, identifier: "file.toggleIncognito"),
              let controller = windowController as? FloatingWindowController else { return false }
        guard attachedSheet == nil else { return true }
        if !event.isARepeat, controller.appState.toggleIncognitoMode() {
            (NSApp.delegate as? AppDelegate)?.updateHistoryMenu()
        }
        return true
    }



}

extension NSView {
    func findSubview<T: NSView>(ofType type: T.Type) -> T? {
        if let typed = self as? T {
            return typed
        }
        for subview in subviews {
            if let found = subview.findSubview(ofType: type) {
                return found
            }
        }
        return nil
    }
}
