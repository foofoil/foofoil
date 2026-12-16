//  NavigatorPanelController.swift
//  foofoil
//
//  Created by tolg on 2026/8/26.

import AppKit
import Combine
import QuartzCore
import SwiftUI
import FoofoilExtensionKit

/// 伴随窗口用 NSWindow 而不是 NSPanel：NSPanel 默认 canHide=false，作子窗口会阻止宿主箔 ⌘H 隐藏，并挡住后续新建的箔。
final class NavigatorPanel: NSWindow {
    private var terminalHistoryCursor = TerminalHistoryCursor()
    weak var navigationState: AppState?
    var onDeleteSelected: (() -> Void)?
    var handleKeyDown: ((NSEvent) -> Bool)?
    /// 与导航栏宽度手柄同侧：左挂为左缘，右挂为右缘。
    var widthResizeOnLeadingEdge = true

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// addChildWindow 会把子窗口 canHide 锁成 false；强制可隐藏，否则 ⌘H 会留下宿主箔。
    override var canHide: Bool {
        get { true }
        set { super.canHide = true }
    }

    override func sendEvent(_ event: NSEvent) {
        defer {
            if navigationState?.terminalSession != nil {
                terminalHistoryCursor.update(
                    in: self, event: event,
                    suppressed: KeyboardShortcut.effectiveModifiers(for: event).contains(.command)
                )
            }
            (parent as? FloatingWindow)?.refreshWindowMoveCursor()
        }
        if (parent as? FloatingWindow)?.handleIncognitoShortcut(event) == true { return }
        if let foil = parent as? FloatingWindow {
            // 三指移箔期间不让侧栏列表同时滚动；普通双指滚动仍按原路径派发。
            if foil.shouldSuppressWindowDragEvent(event) { return }
            if event.type == .leftMouseDown { foil.resetWindowDragTouches() }
        }
        if event.type == .scrollWheel,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
           let controller = parent?.windowController as? FloatingWindowController {
            controller.handleNavigatorCommandScroll(event)
            return
        }
        if event.type == .leftMouseDown, shouldDragAttachedFoofoil(with: event) {
            dragAttachedFoofoil(with: event)
            return
        }
        prepareNavigatorFocus(for: event)
        if event.type == .keyDown, handleKeyDown?(event) == true { return }
        super.sendEvent(event)
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        synchronizeNavigatorFocus(navigationState)
        return accepted
    }

    override func becomeKey() {
        super.becomeKey()
        synchronizeNavigatorFocus(navigationState)
    }

    override func resignKey() {
        // 三指从侧栏激活父箔时，焦点交接不能中断正在进行的拖动。
        if let foil = parent as? FloatingWindow, !foil.isActivatingForWindowDrag {
            foil.resetWindowDragTouches()
        }
        super.resignKey()
        synchronizeNavigatorFocus(navigationState)
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyDown?(event) == true { return }
        if event.keyCode == 51 || event.keyCode == 117 {
            onDeleteSelected?()
            return
        }
        super.keyDown(with: event)
    }

    /// 菜单快捷键匹配前先处理列表导航与搜索键，避免被 PDF 翻页等菜单项吞掉。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if (parent as? FloatingWindow)?.handleIncognitoShortcut(event) == true { return true }
        if navigationState?.handleContentSearchKey(event) == true { return true }
        if handleKeyDown?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    private var isParentFullScreen: Bool {
        (parent?.windowController as? FloatingWindowController)?.appState.isFullScreen == true
    }

    private func shouldDragAttachedFoofoil(with event: NSEvent) -> Bool {
        guard parent != nil, !isParentFullScreen else { return false }
        let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
        let onResizeHandle = NavigatorPanelMetrics.containsWidthResizeHandle(
            x: event.locationInWindow.x,
            width: frame.width,
            draggingLeftEdge: widthResizeOnLeadingEdge
        )
        let hit = contentView?.hitTest(event.locationInWindow)
        return Self.shouldDragAttachedFoofoil(
            commandPressed: command,
            onResizeHandle: onResizeHandle,
            hitView: hit
        )
    }

    static func shouldDragAttachedFoofoil(
        commandPressed: Bool,
        onResizeHandle: Bool,
        hitView: NSView?
    ) -> Bool {
        if commandPressed { return true }
        if onResizeHandle { return false }
        guard let hitView else { return true }
        return hitView is ExplicitlyMovableWindowBackground
    }

    /// 拖父窗口，子窗口随相对位置一起走；事件坐标换算到箔片，避免 performDrag 跳一下。
    private func dragAttachedFoofoil(with event: NSEvent) {
        guard let parent else { return }
        if let foil = parent as? FloatingWindow {
            foil.activateForWindowDrag()
        } else {
            parent.makeKeyAndOrderFront(nil)
        }
        let screenPoint = convertPoint(toScreen: event.locationInWindow)
        let parentPoint = parent.convertPoint(fromScreen: screenPoint)
        guard let dragEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: parentPoint,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: parent.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure
        ) else { return }
        if let foil = parent as? FloatingWindow {
            foil.performFoilDrag(with: dragEvent)
        } else {
            parent.performDrag(with: dragEvent)
        }
    }
}

/// 桌面态使用独立伴随窗口，避免导航面板宽度进入箔片内容 frame 和比例缩放计算。
final class NavigatorPanelController: NSWindowController {
    private let appState: AppState
    private var pendingHide: DispatchWorkItem?
    private var isHiding = false
    private let slideDuration: TimeInterval = 0.25
    private var cancellables = Set<AnyCancellable>()

    init(appState: AppState) {
        self.appState = appState
        let panel = NavigatorPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: appState.navigatorPanelWidth,
                height: 400
            ),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 视图阴影会被伴随窗口边界裁切，桌面态使用系统窗口阴影。
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = true
        panel.level = .normal
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.navigationState = appState
        let hostingView = NavigatorHostingView(appState: appState)
        hostingView.wantsLayer = true
        hostingView.layer?.borderWidth = 0
        hostingView.layer?.borderColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 12
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        panel.contentView = hostingView
        super.init(window: panel)
        panel.handleKeyDown = { [weak appState] event in
            appState?.handleNavigatorKeyDown(event) == true || appState?.handleFileListKeyDown(event) == true
        }
        panel.onDeleteSelected = { [weak appState] in
            guard let appState,
                  let contribution = appState.navigatorContributions.first(where: {
                      $0.id == appState.activeNavigatorContributionID
                  }) ?? appState.navigatorContributions.first,
                  contribution.allowedActions.contains(.remove),
                  !contribution.selectedItemIDs.isEmpty else { return }
            appState.performNavigatorAction(
                NavigatorAction(
                    contributionID: contribution.id,
                    kind: .remove,
                    itemIDs: contribution.selectedItemIDs
                )
            )
        }
        // 输入框聚焦需要面板成为 key window；⌘F 从箔片触发时先取回键盘焦点。
        // 全屏时搜索栏在覆盖层内、面板隐藏，不能把键盘焦点交给不可见窗口。
        // 延后一拍，确保可见性更新已把面板 orderFront 之后再取 key。
        appState.$navigatorSearchFocusRequest
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self,
                          self.appState.isNavigatorSearchActive,
                          !self.appState.isFullScreen else { return }
                    self.window?.makeKey()
                }
            }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isVisible: Bool { window?.isVisible == true && !isHiding }

    func owns(_ candidate: NSWindow) -> Bool {
        window === candidate
    }

    func show(attachedTo parent: NSWindow) {
        guard !NSApp.isHidden, let panel = window else { return }
        let needsReveal = !isVisible
        let wasOrderedOut = !panel.isVisible
        pendingHide?.cancel()
        pendingHide = nil
        isHiding = false
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        synchronizeAppearance(with: parent)
        updateFrame(relativeTo: parent)
        // 已显示时不要再 orderFront：音频箔的 hover 监听会反复 show，否则会把旧箔抬到新建箔上面。
        if wasOrderedOut {
            panel.orderFront(nil)
        }
        if needsReveal {
            animateSlide(hidden: false, startingHidden: wasOrderedOut)
        }
    }

    func hide(animated: Bool = false) {
        guard let panel = window else { return }
        if animated {
            guard panel.isVisible, !isHiding else { return }
            isHiding = true
            animateSlide(hidden: true)
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isHiding else { return }
                self.window?.orderOut(nil)
                self.pendingHide = nil
                self.isHiding = false
            }
            pendingHide = work
            DispatchQueue.main.asyncAfter(deadline: .now() + slideDuration, execute: work)
        } else {
            pendingHide?.cancel()
            pendingHide = nil
            isHiding = false
            panel.contentView?.layer?.removeAnimation(forKey: "navigatorSlide")
            panel.orderOut(nil)
        }
    }

    /// 保持伴随窗口 frame 不变，在窗口裁剪范围内滑动内容；快速反向时从当前呈现位置继续。
    private func animateSlide(hidden: Bool, startingHidden: Bool = false) {
        guard let panel = window, let layer = panel.contentView?.layer else { return }
        let hiddenOffset = panel.frame.width * (appState.navigatorPanelSide == .left ? 1 : -1)
        let currentOffset = startingHidden ? hiddenOffset
            : (layer.presentation()?.transform.m41 ?? layer.transform.m41)
        let targetOffset: CGFloat = hidden ? hiddenOffset : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(targetOffset, 0, 0)
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = currentOffset
        animation.toValue = targetOffset
        animation.duration = slideDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "navigatorSlide")
    }

    func detachAndClose() {
        guard let panel = window else { return }
        appState.isAdjustingNavigatorPanelWidth = false
        hide()
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.close()
        panel.contentView = nil
    }

    /// ⌘H 前先拆掉子窗口关系并 orderOut。addChildWindow 会把 canHide 锁成 false，
    /// hide: 读的是 ivar 不是 getter，不拆开会把宿主箔留在桌面上。
    func detachForApplicationHide() {
        guard let panel = window else { return }
        appState.isAdjustingNavigatorPanelWidth = false
        pendingHide?.cancel()
        pendingHide = nil
        isHiding = false
        panel.contentView?.layer?.removeAnimation(forKey: "navigatorSlide")
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func synchronizeAppearance(with parent: NSWindow) {
        guard let panel = window else { return }
        panel.level = parent.level
        panel.alphaValue = parent.alphaValue
        panel.canHide = true
        // 桌面态两种显示模式都保留窗口投影；全屏覆盖层由 SwiftUI 绘制阴影。
        panel.hasShadow = true
    }

    func updateFrame(relativeTo parent: NSWindow) {
        guard let panel = window else { return }
        let width = CGFloat(NavigatorPanelMetrics.clampWidth(appState.navigatorPanelWidth))
        let gap = CGFloat(NavigatorPanelMetrics.attachmentGap)
        let x: CGFloat
        switch appState.navigatorPanelSide {
        case .left:
            x = parent.frame.minX - width - gap
        case .right:
            x = parent.frame.maxX + gap
        }
        if let panel = panel as? NavigatorPanel {
            panel.widthResizeOnLeadingEdge = appState.navigatorPanelSide == .left
        }
        let frame = NSRect(x: x, y: parent.frame.minY, width: width, height: parent.frame.height)
        // 子窗口通常已由 AppKit 跟随父窗口移动，避免重复设帧与同步显示。
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }
}
