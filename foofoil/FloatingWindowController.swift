//
//  FloatingWindowController.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import Cocoa
import SwiftUI
import Combine
import AVFoundation
import QuartzCore
import FoofoilExtensionKit

/// 根内容视图作为 AppKit 拖放目标，鼠标位于任意箔片内容上时都能取得 Finder 的完整文件批次。
final class FileDropHostingView<Content: View>: NSHostingView<Content> {
    private let appState: AppState

    init(rootView: Content, appState: AppState) {
        self.appState = appState
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL, .URL, .string, .tiff, .png])
        allowedTouchTypes = [.indirect]
    }

    @available(*, unavailable)
    required init(rootView: Content) {
        fatalError("init(rootView:) has not been implemented")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 原始触摸统一交给根视图，避免网页、PDF 或终端子视图吞掉触点。
        // 鼠标、滚动和捏合仍走原有命中检测，不放置遮挡内容的覆盖层。
        if NSApp.currentEvent?.type == .gesture, !isHidden, bounds.contains(convert(point, from: superview)) {
            return self
        }
        return super.hitTest(point)
    }

    override func touchesBegan(with event: NSEvent) {
        (window as? FloatingWindow)?.handleWindowDragTouches(event, in: self)
    }

    override func touchesMoved(with event: NSEvent) {
        (window as? FloatingWindow)?.handleWindowDragTouches(event, in: self)
    }

    override func touchesEnded(with event: NSEvent) {
        (window as? FloatingWindow)?.handleWindowDragTouches(event, in: self)
    }

    override func touchesCancelled(with event: NSEvent) {
        (window as? FloatingWindow)?.resetWindowDragTouches(keepingScrollSuppression: true)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptDrop(from: sender) else { return [] }
        appState.isFileDropTargeted = true
        syncOptionKeyStateForDrag()
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptDrop(from: sender) else { return [] }
        appState.isFileDropTargeted = true
        syncOptionKeyStateForDrag()
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        appState.isFileDropTargeted = false
        // 拖拽离开后不再保留预览状态；重新进入时由 draggingEntered/Updated 刷新。
        appState.isOptionKeyPressed = false
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { appState.isFileDropTargeted = false }
        if SettingsStore.shared.appleMusicLibraryEnabled,
           let url = appleMusicURL(from: sender), let delegate = NSApp.delegate as? AppDelegate {
            appState.relinquishAgentControl(keepingPresentation: true)
            appState.currentDropGeneration &+= 1
            delegate.openAppleMusicLink(url, isIncognito: appState.isIncognito, target: appState)
            return true
        }
        let urls = droppedFileURLs(from: sender)
        if !urls.isEmpty {
            // 空箔内按住 Option 拖入文件时走显式无痕入口；当前空箔仍保持原状态。
            if appState.shouldOpenTemporarilyIncognito(optionPressed: NSEvent.modifierFlags.contains(.option)),
               let delegate = NSApp.delegate as? AppDelegate {
                delegate.openFilesInNewFoil(urls, isIncognito: true)
                return true
            }
            return appState.handleDroppedFileURLs(urls)
        }

        let providers = droppedItemProviders(from: sender)
        guard !providers.isEmpty else { return false }
        appState.handleDrop(providers: providers)
        return true
    }

    private func appleMusicURL(from sender: any NSDraggingInfo) -> URL? {
        let types: [NSPasteboard.PasteboardType] = [.URL, .string, .html]
        for item in sender.draggingPasteboard.pasteboardItems ?? [] {
            for type in types {
                if let value = item.string(forType: type), let url = AppleMusicLink.first(in: value) { return url }
            }
        }
        return nil
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        appState.isFileDropTargeted = false
        syncOptionKeyStateForDrag()
    }

    /// Finder 拖拽期间不经过本窗口的 flagsChanged；用拖拽事件同步临时无痕提示。
    private func syncOptionKeyStateForDrag() {
        guard appState.isBlank, !appState.isIncognito else { return }
        appState.isOptionKeyPressed = NSEvent.modifierFlags.contains(.option)
    }

    private func droppedFileURLs(from sender: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        return objects.compactMap { object in
            if let url = object as? URL { return url }
            if let url = object as? NSURL { return url as URL }
            return nil
        }
    }

    private func canAcceptDrop(from sender: any NSDraggingInfo) -> Bool {
        guard appState.terminalConfiguration == nil else { return false }
        if !droppedFileURLs(from: sender).isEmpty { return true }
        return sender.draggingPasteboard.canReadItem(withDataConformingToTypes: [
            NSPasteboard.PasteboardType.URL.rawValue,
            NSPasteboard.PasteboardType.string.rawValue,
            NSPasteboard.PasteboardType.tiff.rawValue,
            NSPasteboard.PasteboardType.png.rawValue
        ])
    }

    /// 非文件内容仍转回既有 NSItemProvider 管线，保留网页 URL、文字和位图拖放能力。
    private func droppedItemProviders(from sender: any NSDraggingInfo) -> [NSItemProvider] {
        (sender.draggingPasteboard.pasteboardItems ?? []).compactMap { item in
            let representations = item.types.compactMap { type -> (String, Data)? in
                guard let data = item.data(forType: type) else { return nil }
                return (type.rawValue, data)
            }
            guard !representations.isEmpty else { return nil }

            let provider = NSItemProvider()
            for (typeIdentifier, data) in representations {
                provider.registerDataRepresentation(
                    forTypeIdentifier: typeIdentifier,
                    visibility: .all
                ) { completion in
                    completion(data, nil)
                    return nil
                }
            }
            return provider
        }
    }
}

/// 置顶切换的光晕环视图：圆角描边加柔光投影，透明度做一次脉冲后保持隐藏。
private final class PinGlowView: NSView {
    /// 光晕面板比箔窗四周扩出的距离；需容纳 ringOutset + 柔光半径，避免光晕被裁切。
    static let panelPadding: CGFloat = 26
    /// 光晕环相对箔窗外缘的外扩距离。
    static let ringOutset: CGFloat = 3
    private static let strokeWidth: CGFloat = 2.5
    private static let glowRadius: CGFloat = 14
    private static let flashAnimationKey = "pinGlowFlash"

    private let glowColor: NSColor

    init(frame frameRect: NSRect, color: NSColor, cornerRadius: CGFloat) {
        glowColor = color
        super.init(frame: frameRect)
        wantsLayer = true
        if let layer {
            layer.cornerRadius = cornerRadius
            layer.borderWidth = Self.strokeWidth
            layer.borderColor = glowColor.withAlphaComponent(0.85).cgColor
            layer.shadowColor = glowColor.cgColor
            layer.shadowOpacity = 0.85
            layer.shadowRadius = Self.glowRadius
            layer.shadowOffset = .zero
            layer.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )
            layer.opacity = 0
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 透明度脉冲：快速亮起、短暂保持后淡出；结束后由控制器移除临时面板。
    func startFlash(duration: CFTimeInterval, completion: @escaping () -> Void) {
        guard let layer else {
            completion()
            return
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        let flash = CAKeyframeAnimation(keyPath: "opacity")
        flash.values = [0, 1, 1, 0]
        flash.keyTimes = [0, 0.15, 0.45, 1]
        flash.duration = duration
        flash.fillMode = .forwards
        flash.isRemovedOnCompletion = false
        layer.add(flash, forKey: Self.flashAnimationKey)
        CATransaction.commit()
    }
}

public class FloatingWindowController: NSWindowController, NSWindowDelegate {

    public let appState: AppState

    /// 切换归档条目时重新订阅正文状态；窗口、历史和目录仍订阅外层 AppState。
    private var readingStatePublisher: AnyPublisher<AppState, Never> { appState.readingStatePublisher }

    private func contentPublisher<Value>(_ keyPath: KeyPath<AppState, Published<Value>.Publisher>) -> AnyPublisher<Value, Never> {
        readingStatePublisher.map { $0[keyPath: keyPath] }.switchToLatest().eraseToAnyPublisher()
    }

    /// 新建空白箔等待异步打开结束的一次性订阅。
    var pendingBlankCloseCancellable: AnyCancellable?
    /// 由 AppDelegate 注册，箔移出窗口列表时取消菜单订阅。
    var contentModeCancellables = Set<AnyCancellable>()
    private var cancellables = Set<AnyCancellable>()
    private var isRestoringFrame = false
    private var isLiveResizing = false
    private var pendingFrameSave: DispatchWorkItem?
    private var navigatorMouseDragTimer: Timer?
    private var pendingZoomCommit: DispatchWorkItem?
    private var currentImageSize: NSSize? // 缓存当前加载的图片原始尺寸
    private var currentMediaSize: NSSize? // 缓存视频原始尺寸或音频封面/默认卡片尺寸
    private let borderedImageInset: CGFloat = 24
    private let zoomStep: Double = 1.1
    private let initialImageScreenLimit: CGFloat = 0.8
    private var isFirstImageURLChange = true
    private var isRestoringSavedImageFrame = false
    /// 正在恢复历史窗口框：跳过初始自适应，保留已保存的位置与大小。
    private var pendingSavedFrameRestore = false
    /// 正在程序化应用历史窗口框：`setFrame(from:)` 会回调 windowWillResize，期间不套用面向拖拽的约束规则。
    private var isApplyingRestoredFrame = false
    /// 正在应用的历史窗口框尺寸：`setFrame(from:)` 在从空白箔复用窗口恢复时会向
    /// windowWillResize 回传非有限尺寸（实测高度为 NaN），此时用保存的尺寸兜底而不是当前窗口尺寸。
    private var restoringFrameSize: NSSize?
    private var isFirstWebURLChange = true
    private var isRestoringSavedWebFrame = false
    private var pinchResizeInitialSize: NSSize?
    /// 图片捏合开始时的缩放，手势结束前相对此值计算。
    private var pinchImageBaseScale: Double?
    private var pdfResizeInitialSize: NSSize?
    private var pendingPDFFitWorkItem: DispatchWorkItem?
    private var currentPDFPageSize: NSSize?
    private let navigatorPanelController: NavigatorPanelController
    private var pendingNavigatorPanelHide: DispatchWorkItem?
    private var pendingNavigatorWidthCommit: DispatchWorkItem?
    private var pendingNavigatorMagnifyCommit: DispatchWorkItem?
    /// 捏合调宽的基准宽度与累积倍率；用于把 magnify 手势映射到导航面板宽度。
    private var navigatorMagnifyBaseWidth: Double?
    private var navigatorMagnifyAccumulated: CGFloat = 1
    private var pendingMediaPlaybackControlsHide: DispatchWorkItem?
    private var navigatorHoverLocalMonitor: Any?
    private var navigatorHoverGlobalMonitor: Any?
    private var pointerScrollLocalMonitor: Any?
    private var pointerScrollGlobalMonitor: Any?
    private var backgroundMagnificationObserver: UUID?
    private var isTransitioningFullScreen: Bool {
        get { appState.isTransitioningFullScreen }
        set { appState.isTransitioningFullScreen = newValue }
    }
    var usesFullScreenFrame: Bool { appState.isFullScreen || isTransitioningFullScreen }
    private var insertedResizableForFullScreen = false
    private var windowedFrameDescriptorBeforeFullScreen: String?
    /// 置顶切换光晕的临时面板；仅在做提示动画时存在。
    private var pinGlowPanel: NSWindow?
    /// 是否已收到过 isPinned 的首次发射，用于跳过订阅初始值。
    private var hasReceivedPinStateUpdate = false
    private static let pinGlowColor = NSColor.systemRed
    private static let unpinGlowColor = NSColor.systemGray
    private static let pinGlowFlashDuration: CFTimeInterval = 0.8

    public init(appState: AppState) {
        self.appState = appState
        self.navigatorPanelController = NavigatorPanelController(appState: appState)
        self.isRestoringSavedImageFrame = (appState.windowFrame != nil && appState.readingState.usesImagePresentation)
        self.isRestoringSavedWebFrame = (appState.windowFrame != nil && appState.readingState.webURL != nil)
        self.pendingSavedFrameRestore = self.isRestoringSavedImageFrame

        let defaultRect = NSRect(origin: NSPoint(x: 200, y: 200), size: Self.initialWindowSize(for: appState))
        let window = FloatingWindow(contentRect: defaultRect, defer: false)

        super.init(window: window)

        window.delegate = self
        // 固定文档外观同时覆盖窗口的 NSAppearance，保证系统文字、滚动条等与正文一致。
        window.appearance = appState.readingState.documentAppearance.nsAppearance

        // 尝试恢复上次保存的窗口位置与大小
        if let savedFrame = appState.windowFrame {
            window.setFrame(from: savedFrame)
        } else {
            window.center()
        }

        // 装载 SwiftUI 视图
        let contentView = ContentView(appState: appState)
        let hostingView = FileDropHostingView(rootView: contentView, appState: appState)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.installResizeCursorTracking(in: hostingView)

        applyWindowSizeLimits()

        // 预先缓存可能已有的图片/视频/音频展示尺寸
        if let url = appState.readingState.imageURL {
            if appState.readingState.isExternalMediaDocument {
                fetchMediaPresentationSize(for: url) { [weak self] size in
                    guard let self, self.appState.readingState.imageURL == url else { return }
                    self.currentMediaSize = size
                }
            } else if let nsImage = appState.readingState.loadImage(from: url) {
                self.currentImageSize = AudioMetadataLoader.layoutSize(nsImage)
            }
        } else if let url = appState.readingState.currentAudioPresentationURL {
            fetchMediaPresentationSize(for: url) { [weak self] size in
                guard let self, self.appState.readingState.currentAudioPresentationURL == url else { return }
                self.currentMediaSize = size
            }
        }

        // 绑定状态监听
        setupBindings()
        setupNavigatorPanelBindings()
        NotificationCenter.default.publisher(for: .imageListSlideshowIntervalDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.appState.scheduleImageListSlideshowAdvance()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .mediaPlaybackControlsAutoHideIntervalDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.appState.readingState.isMediaPlaybackControlsVisible else { return }
                // 音频控制条不做静止超时，隐藏延迟仅作用于视频。
                guard !self.appState.readingState.isAudioDocument else { return }
                self.scheduleMediaPlaybackControlsHide()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .navigatorPanelSideDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.appState.navigatorPanelSide != SettingsStore.shared.navigatorPanelSide {
                    self.appState.navigatorPanelSide = SettingsStore.shared.navigatorPanelSide
                }
            }
            .store(in: &cancellables)
    }

    /// 文件文档采用更大的阅读尺寸；笔记与网页保留各自默认大小。
    static func initialWindowSize(for appState: AppState) -> NSSize {
        if appState.terminalConfiguration != nil { return NSSize(width: 720, height: 460) }
        if appState.readingState.webURL != nil { return NSSize(width: 512, height: 512) }
        if appState.readingState.isReadOnlyTextFile || appState.readingState.isExtensionDocument || appState.readingState.isPDFDocument
            || (appState.readingState.isMarkdownDocument && appState.readingState.isMarkdownPreview) {
            return NSSize(width: 540, height: 675)
        }
        return NSSize(width: 400, height: 400)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    let controlID = AgentRunIdentity.id + ":" + UUID().uuidString
    private var terminalCloseApproved = false
    func closeWithoutTerminalPrompt() {
        terminalCloseApproved = true
        close()
    }
    public func windowShouldClose(_ sender: NSWindow) -> Bool { approveTerminalClose() }
    private func approveTerminalClose() -> Bool {
        guard !terminalCloseApproved, appState.terminalSession?.needsCloseConfirmation == true else { return true }
        terminalCloseApproved = TerminalSession.confirmTermination()
        return terminalCloseApproved
    }
    public override func close() {
        guard approveTerminalClose() else { return }
        removePointerScrollMonitor()
        navigatorPanelController.detachAndClose()
        super.close()
    }

    private var minimizeAfterFullScreenExit = false

    var canMinimizeFoil: Bool {
        guard let window else { return false }
        return window.isVisible && !NSApp.isHidden
            && !window.isMiniaturized && !isTransitioningFullScreen && window.attachedSheet == nil
    }

    func minimizeFoil() {
        guard canMinimizeFoil else { return }
        if appState.isFullScreen {
            minimizeAfterFullScreenExit = true
            toggleFullScreen()
        } else {
            window?.miniaturize(nil)
        }
    }

    /// 自动化仍可将单箔移出窗口列表，稍后通过同一控制器显示。
    func hideFoil() {
        prepareForApplicationHide()
        window?.orderOut(nil)
    }

    public override func showWindow(_ sender: Any?) {
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
    }

    func requestUserClose() {
        if let delegate = NSApp.delegate as? AppDelegate,
           !delegate.confirmClosingPlayingAudio(for: self) { return }
        close()
    }

    /// ⌘H 前停掉 hover 监听并拆掉目录伴随窗口，避免隐藏后再被 orderFront 拉回来。
    func prepareForApplicationHide() {
        (window as? FloatingWindow)?.endPointerWindowMovement()
        pendingNavigatorPanelHide?.cancel()
        pendingNavigatorPanelHide = nil
        removePinGlowPanel()
        removeNavigatorHoverMonitors()
        removePointerScrollMonitor()
        navigatorPanelController.detachForApplicationHide()
    }

    func restoreAfterApplicationUnhide() {
        updateNavigatorPanelVisibility()
    }

    private func setupBindings() {
        guard let window = window else { return }

        // 跟随系统时恢复继承应用外观；固定亮暗只覆盖当前箔及其目录伴随窗口。
        contentPublisher(\.$documentAppearance)
            .removeDuplicates()
            .sink { [weak self, weak window] mode in
                window?.appearance = mode.nsAppearance
                if let window { self?.navigatorPanelController.synchronizeAppearance(with: window) }
            }
            .store(in: &cancellables)

        // 空箔与内容箔切换时同步最小尺寸；延后读取，避开 @Published 写入前的通知时机。
        appState.objectWillChange
            .receive(on: DispatchQueue.main)
            .map { [weak self] _ in self?.appState.isBlank ?? false }
            .removeDuplicates()
            .sink { [weak self] _ in self?.applyWindowSizeLimits() }
            .store(in: &cancellables)

        // 监听图片变化以实时缓存图片/媒体原始尺寸
        contentPublisher(\.$imageURL)
            .sink { [weak self] imageURL in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    guard let url = imageURL else {
                        self.hideMediaPlaybackControls()
                        self.currentImageSize = nil
                        self.currentMediaSize = nil
                        return
                    }
                    self.applyWindowSizeLimits()
                    if self.appState.readingState.isExternalMediaDocument {
                        self.currentImageSize = nil
                        self.revealMediaPlaybackControlsIfPointerIsInside()
                        self.fetchMediaPresentationSize(for: url) { size in
                            guard self.appState.readingState.imageURL == url else { return }
                            self.currentMediaSize = size
                        }
                    } else {
                        if self.appState.readingState.isPPTXDocument {
                            self.revealMediaPlaybackControlsIfPointerIsInside()
                        } else {
                            self.hideMediaPlaybackControls()
                        }
                        self.currentMediaSize = nil
                        if let image = self.appState.readingState.loadImage(from: url) {
                            self.currentImageSize = AudioMetadataLoader.layoutSize(image)
                        } else {
                            self.currentImageSize = nil
                        }
                    }
                    // 内容类型切换后同步音频控制条对目录面板全局监听的依赖。
                    self.updateNavigatorHoverMonitors()
                }
            }
            .store(in: &cancellables)

        // 音频暂停时常显控制条；恢复播放后按箔窗/目录 hover 推导显隐。视频显隐不随播放状态变化。
        contentPublisher(\.$isMediaPlaying)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateAudioPlaybackControlsVisibility() }
            }
            .store(in: &cancellables)

        // 监听 Pin/Unpin 状态，更新窗口层级
        appState.$isPinned
            .sink { [weak self, weak window] isPinned in
                guard let self = self else { return }
                // @Published 在 willSet 同步发射，此刻读取批量更新标志可识别历史载入等程序性变更，恢复状态时不闪光晕。
                let isRestoringState = self.appState.isBatchUpdating
                let isFirstEmission = !self.hasReceivedPinStateUpdate
                self.hasReceivedPinStateUpdate = true
                DispatchQueue.main.async {
                    window?.level = self.appState.isFullScreen == true ? .normal : (isPinned ? .floating : .normal)
                    if let window { self.navigatorPanelController.synchronizeAppearance(with: window) }
                    // 仅用户主动切换置顶时在箔窗外缘闪一圈提示光晕
                    if !isFirstEmission, !isRestoringState {
                        self.flashPinGlow(pinned: isPinned)
                    }
                }
            }
            .store(in: &cancellables)

        // 监听透明度变化，更新窗口透明度
        appState.$opacity
            .sink { [weak self, weak window] opacity in
                DispatchQueue.main.async {
                    window?.alphaValue = CGFloat(opacity)
                    if let window { self?.navigatorPanelController.synchronizeAppearance(with: window) }
                }
            }
            .store(in: &cancellables)

        // 监听新图片/视频拖入或载入以进行一次自适应大小调整
        contentPublisher(\.$imageURL)
            .sink { [weak self] imageURL in
                guard let self = self, !self.appState.readingState.isCamera, let url = imageURL else { return }
                guard !self.appState.agentReadOnly else { return }
                let isFirst = self.isFirstImageURLChange
                self.isFirstImageURLChange = false

                DispatchQueue.main.async {
                    // 有边框 PDF 使用独立阅读倍率，不按窗口或首页尺寸初始化缩放。
                    if self.appState.readingState.isPDFDocument && self.appState.showBorder {
                        if !self.isRestoringFrame { self.pendingSavedFrameRestore = false }
                        return
                    }
                    if self.appState.readingState.isExternalMediaDocument {
                        self.fetchMediaPresentationSize(for: url) { size in
                            guard self.appState.readingState.imageURL == url, let size else { return }
                            // 音乐列表内切曲与图片列表切图一致：保持上一首的显示面积，按新封面比例缩放。
                            if !isFirst, self.shouldPreserveAudioListDisplayArea {
                                self.applyImageListSuccessorLayout(imageSize: size, animated: true)
                            } else {
                                self.applyMediaPresentationSize(size, animated: !isFirst)
                            }
                        }
                        return
                    }
                    // 恢复历史窗口框时不要按图片原始尺寸重算大小，但仍要按图片校正比例。
                    if self.isRestoringFrame || self.pendingSavedFrameRestore || (isFirst && self.isRestoringSavedImageFrame) {
                        if !self.isRestoringFrame {
                            self.pendingSavedFrameRestore = false
                            if let size = self.imageContentSize(at: url) {
                                self.restoreSavedMediaFrameIfNeeded(contentSize: size)
                            }
                        }
                        return
                    }
                    if let size = self.imageContentSize(at: url) {
                        if !isFirst, self.shouldPreserveImageListDisplayArea {
                            self.applyImageListSuccessorLayout(imageSize: size, animated: true)
                        } else {
                            self.initializeImageLayout(imageSize: size, animated: !isFirst)
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // 新网页保留默认的 512×512 尺寸。
        contentPublisher(\.$webURL)
            .sink { [weak self] webURL in
                guard let self = self, let _ = webURL else { return }
                let isFirst = self.isFirstWebURLChange
                self.isFirstWebURLChange = false

                DispatchQueue.main.async {
                    // 如果是正在从历史记录恢复窗口大小，或者是初次启动恢复保存的窗口大小，我们都不执行自适应大小调整，以保留关闭时的大小
                    if self.isRestoringFrame {
                        return
                    }
                    if isFirst && self.isRestoringSavedWebFrame {
                        return
                    }

                    self.setWindowSize(Self.initialWindowSize(for: self.appState), keepWidth: false, animated: !isFirst)
                }
            }
            .store(in: &cancellables)

        // 文件文档也可载入已有空白箔；首次恢复与历史恢复继续保留保存的窗口框。
        Publishers.Merge(
            contentPublisher(\.$textURL).map { $0 != nil }.removeDuplicates().dropFirst(),
            contentPublisher(\.$extensionSession).map { $0 != nil }.removeDuplicates().dropFirst()
        )
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self else { return }
                guard !self.appState.agentReadOnly else { return }
                DispatchQueue.main.async {
                    guard !self.isRestoringFrame,
                          self.appState.readingState.webURL == nil,
                          self.appState.readingState.textURL != nil || self.appState.readingState.isExtensionDocument else { return }
                    self.setWindowSize(Self.initialWindowSize(for: self.appState), keepWidth: false, animated: false)
                }
            }
            .store(in: &cancellables)

        // 文档类型变化会改变无边框判定（图片/视频/音频、网页、扩展会话），据此同步窗口阴影。
        Publishers.CombineLatest4(contentPublisher(\.$imageURL), contentPublisher(\.$webURL), contentPublisher(\.$fileList), contentPublisher(\.$extensionSession))
            .sink { [weak self] _, _, _, _ in
                DispatchQueue.main.async { self?.updateWindowShadow() }
            }
            .store(in: &cancellables)
        // 上面订阅的首次发射要等一个主线程回合，先同步应用一次，避免窗口出现时闪一下阴影。
        updateWindowShadow()

        // 监听边框显示状态变化 (通过 didSet 后的通知进行同步更新，消除闪烁)
        NotificationCenter.default.publisher(for: .showBorderDidChange)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetState = notification.object as? AppState,
                      (targetState === self.appState || targetState === self.appState.readingState) else { return }

                self.updateWindowShadow()

                // 音频封面随窗口铺满；切换边框只改变内部留白，避免重复切换时窗口尺寸累积。
                if self.appState.readingState.isAudioDocument {
                    self.applyWindowSizeLimits()
                    return
                }
                guard self.isImageMode else { return }
                let showBorder = targetState.showBorder
                // 无边框画面由窗口决定尺寸，切换前同步实际显示比例，避免跳回原图大小。
                if showBorder, !self.usesFullScreenFrame,
                   !targetState.isPDFDocument, !targetState.isExternalMediaDocument,
                   let size = self.currentContentSize(), size.width > 0,
                   let window = self.window {
                    self.appState.readingState.imageScale = Double(window.contentLayoutRect.width / size.width)
                }
                if showBorder {
                    self.window?.resizeIncrements = NSSize(width: 1.0, height: 1.0)
                }
                self.applyWindowSizeLimits()
                if targetState.isPPTXDocument {
                    if !showBorder, let size = self.currentContentSize() {
                        self.restoreSavedMediaFrameIfNeeded(contentSize: size)
                    }
                    return
                }
                // 同步调整窗口大小，使窗口物理尺寸调整与 SwiftUI 视图的最新状态在同一 RunLoop 内同步渲染完成
                self.fitWindowToCurrentImageSize(showBorderOverride: showBorder, animated: false)
            }
            .store(in: &cancellables)

        // 摄像头首帧才确定原始尺寸；复用图片布局，恢复历史时保留用户保存的窗口大小。
        contentPublisher(\.$cameraController)
            .map { controller -> AnyPublisher<NSSize?, Never> in
                controller?.$frameSize.eraseToAnyPublisher() ?? Just(nil).eraseToAnyPublisher()
            }
            .switchToLatest()
            .sink { [weak self] size in
                DispatchQueue.main.async {
                    guard let self, self.appState.readingState.isCamera, let size,
                          self.appState.readingState.cameraController?.frameSize == size else { return }
                    self.applyWindowSizeLimits()
                    if self.appState.isFullScreen || self.isTransitioningFullScreen || self.isLiveResizing { return }
                    if self.isRestoringFrame || self.pendingSavedFrameRestore {
                        self.pendingSavedFrameRestore = false
                        if !self.appState.showBorder { self.restoreSavedMediaFrameIfNeeded(contentSize: size) }
                    } else {
                        self.initializeImageLayout(imageSize: size, animated: false)
                    }
                }
            }
            .store(in: &cancellables)

        readingStatePublisher.map { $0.pptxNavigationController.$slideSize }.switchToLatest()
            .sink { [weak self] size in
                DispatchQueue.main.async {
                    guard let self, self.appState.readingState.isPPTXDocument, let size,
                          self.appState.readingState.pptxNavigationController.slideSize == size else { return }
                    self.pendingSavedFrameRestore = false
                    if !self.appState.showBorder { self.restoreSavedMediaFrameIfNeeded(contentSize: size) }
                }
            }
            .store(in: &cancellables)

        // PDF 每页的尺寸可能不同；无边框时需与当前页同步调整窗口大小。
        NotificationCenter.default.publisher(for: .pdfPageSizeDidChange)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetId = notification.userInfo?["id"] as? UUID,
                      (targetId == self.appState.id || targetId == self.appState.readingState.id),
                      let pageSize = notification.userInfo?["size"] as? NSSize else { return }

                self.currentPDFPageSize = pageSize
                self.currentImageSize = pageSize
                if !self.appState.showBorder && !self.appState.isFullScreen {
                    self.fitWindowToCurrentImageSize(animated: false)
                    // 窗口可能受屏幕或最小尺寸限制；布局完成后按实际空间重新适配页面。
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.appState.readingState.isPDFDocument,
                              !self.appState.showBorder, !self.appState.isFullScreen else { return }
                        NotificationCenter.default.post(
                            name: .shouldApplyPDFScaleToWindow,
                            object: nil,
                            userInfo: ["id": self.appState.readingState.id]
                        )
                    }
                }
            }
            .store(in: &cancellables)

        // 音频封面变化（同目录授权、用户拖入替换）后按新封面比例重算窗口。
        NotificationCenter.default.publisher(for: .mediaPresentationSizeDidChange)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetId = notification.userInfo?["id"] as? UUID,
                      (targetId == self.appState.id || targetId == self.appState.readingState.id) else { return }
                if self.appState.readingState.isVideoDocument,
                   let size = notification.userInfo?["size"] as? NSSize {
                    self.applyMediaPresentationSize(size, animated: true)
                    return
                }
                guard self.appState.readingState.isAudioDocument,
                      let url = self.appState.readingState.currentAudioPresentationURL else { return }

                let preserveDisplayArea = notification.userInfo?["preserveDisplayArea"] as? Bool == true
                if let size = notification.userInfo?["size"] as? NSSize {
                    self.applyAudioCoverPresentationSize(size, preserveDisplayArea: preserveDisplayArea)
                    return
                }
                self.fetchMediaPresentationSize(for: url) { size in
                    guard self.appState.readingState.currentAudioPresentationURL == url, let size else { return }
                    self.applyAudioCoverPresentationSize(size, preserveDisplayArea: preserveDisplayArea)
                }
            }
            .store(in: &cancellables)

        // 无边框 PDF 在缩放结束后，先将窗口比例校正为当前页比例，再缩放 PDF 填满窗口。
        NotificationCenter.default.publisher(for: .shouldMatchPDFWindowAspectRatio)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetId = notification.userInfo?["id"] as? UUID,
                      (targetId == self.appState.id || targetId == self.appState.readingState.id),
                      let pageSize = notification.userInfo?["size"] as? NSSize else { return }

                self.matchPDFWindowAspectRatio(to: pageSize)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .shouldApplyPDFScaleToWindow,
                        object: nil,
                        userInfo: ["id": self.appState.readingState.id]
                    )
                }
            }
            .store(in: &cancellables)

        // 监听并处理窗口恢复 Frame 的通知
        NotificationCenter.default.publisher(for: .shouldRestoreFrame)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetId = notification.userInfo?["id"] as? UUID,
                   (targetId == self.appState.id || targetId == self.appState.readingState.id),
                   let frameString = notification.userInfo?["frame"] as? String {
                    self.isRestoringFrame = true
                    self.pendingSavedFrameRestore = true
                    DispatchQueue.main.async {
                        self.applyRestoredWindowFrame(from: frameString)
                        // 在主线程下一个循环中重置标志位，确保只屏蔽本次因历史记录载入触发的 imageURL 自动大小调整
                        DispatchQueue.main.async {
                            self.isRestoringFrame = false
                            self.correctRestoredContentWindowAspect()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // 监听双击“适合窗口宽度”的通知
        NotificationCenter.default.publisher(for: .shouldFitImageToWindowWidth)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetId = notification.userInfo?["id"] as? UUID,
                   (targetId == self.appState.id || targetId == self.appState.readingState.id) {
                    DispatchQueue.main.async {
                        self.fitImageToWindowWidth(animated: true)
                    }
                }
            }
            .store(in: &cancellables)

        // 监听双击“放大”的通知
        NotificationCenter.default.publisher(for: .shouldZoomIn)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetId = notification.userInfo?["id"] as? UUID,
                   (targetId == self.appState.id || targetId == self.appState.readingState.id) {
                    DispatchQueue.main.async {
                        self.zoomIn()
                    }
                }
            }
            .store(in: &cancellables)

        // 监听关闭窗口的通知
        NotificationCenter.default.publisher(for: .shouldCloseWindow)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetId = notification.userInfo?["id"] as? UUID,
                   (targetId == self.appState.id || targetId == self.appState.readingState.id) {
                    DispatchQueue.main.async {
                        self.requestUserClose()
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .shouldMinimizeWindow)
            .sink { [weak self] notification in
                guard let self, let id = notification.userInfo?["id"] as? UUID,
                      id == self.appState.id || id == self.appState.readingState.id else { return }
                DispatchQueue.main.async { self.minimizeFoil() }
            }
            .store(in: &cancellables)

        // 监听手势缩放调整窗口大小的通知
        NotificationCenter.default.publisher(for: .shouldFitWindowToImage)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetId = notification.userInfo?["id"] as? UUID,
                   (targetId == self.appState.id || targetId == self.appState.readingState.id) {
                    let animated = notification.userInfo?["animated"] as? Bool ?? true
                    DispatchQueue.main.async {
                        self.fitWindowToCurrentImageSize(animated: animated)
                    }
                }
            }
            .store(in: &cancellables)

        // 笔记、Markdown 与网页模式的捏合只调整窗口尺寸，不改变内容缩放比例。
        NotificationCenter.default.publisher(for: .shouldResizeWindowWithPinch)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetId = notification.userInfo?["id"] as? UUID,
                      (targetId == self.appState.id || targetId == self.appState.readingState.id),
                      let magnification = notification.userInfo?["magnification"] as? CGFloat else { return }

                self.resizeWindowForPinch(magnification: magnification)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .shouldEndWindowPinchResize)
            .sink { [weak self] notification in
                guard let self = self,
                      let targetId = notification.userInfo?["id"] as? UUID,
                      (targetId == self.appState.id || targetId == self.appState.readingState.id) else { return }

                self.pinchResizeInitialSize = nil
                self.commitInteractiveZoom()
            }
            .store(in: &cancellables)

        // 监听重置窗口大小的通知
        NotificationCenter.default.publisher(for: .shouldResetWindowFrame)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetState = notification.object as? AppState,
                   targetState === self.appState {
                    DispatchQueue.main.async {
                        self.applyWindowSizeLimits()
                        let defaultSize = Self.initialWindowSize(for: self.appState)
                        self.setWindowSize(defaultSize, keepWidth: false, animated: true)
                    }
                }
            }
            .store(in: &cancellables)

        // 监听即将重置内容通知，保存当前窗口 frame 并同步持久化
        NotificationCenter.default.publisher(for: .willResetContent)
            .sink { [weak self] notification in
                guard let self = self else { return }
                if let targetState = notification.object as? AppState,
                   targetState === self.appState {
                    self.pendingFrameSave?.cancel()
                    if self.appState.isFullScreen || self.isTransitioningFullScreen {
                        self.appState.windowFrame = self.windowedFrameDescriptorBeforeFullScreen
                            ?? self.appState.windowFrame
                    } else if let window = self.window {
                        self.appState.windowFrame = window.frameDescriptor
                    }
                    self.appState.saveState()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .mediaPlaybackDidFinish)
            .sink { [weak self] notification in
                guard let self,
                      let id = notification.userInfo?["id"] as? UUID,
                      id == self.appState.readingState.id else { return }
                self.appState.readingState.advanceFileListAfterPlayback()
            }
            .store(in: &cancellables)

        // 终端 Shell 自行结束（例如 Ctrl+D 退出最后一层）后直接关闭箔片，不再显示已结束界面。
        appState.$terminalSession
            .compactMap { $0 }
            .sink { [weak self] session in
                session.onSessionEnded = { [weak self, weak session] in
                    guard let self, let session, self.appState.terminalSession === session else { return }
                    // 会话已经结束，没有活动任务，无需再次确认。
                    self.closeWithoutTerminalPrompt()
                }
            }
            .store(in: &cancellables)
    }

    /// 置顶切换的瞬时反馈：在箔窗外缘闪一圈光晕（开启红色，关闭灰色），动画结束后自动移除。
    private func flashPinGlow(pinned: Bool) {
        guard let window, window.isVisible else { return }
        // 快速连续切换时先撤掉上一轮光晕，避免叠加闪烁
        removePinGlowPanel()

        let padding = PinGlowView.panelPadding
        let panelFrame = window.frame.insetBy(dx: -padding, dy: -padding)
        let panel = NSWindow(
            contentRect: panelFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // 光晕纯为视觉提示：不拦截鼠标、不抢焦点，层级跟随箔窗。
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.canHide = true
        panel.level = window.level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = NSView(frame: NSRect(origin: .zero, size: panelFrame.size))
        container.wantsLayer = true
        // 光晕环贴在箔窗外缘 ringOutset 处，圆角与 ContentView 的窗口圆角规则保持一致。
        let ringRect = container.bounds.insetBy(
            dx: padding - PinGlowView.ringOutset,
            dy: padding - PinGlowView.ringOutset
        )
        let glowView = PinGlowView(
            frame: ringRect,
            color: pinned ? Self.pinGlowColor : Self.unpinGlowColor,
            cornerRadius: pinGlowWindowCornerRadius + PinGlowView.ringOutset
        )
        container.addSubview(glowView)
        panel.contentView = container

        window.addChildWindow(panel, ordered: .below)
        panel.orderFront(nil)
        pinGlowPanel = panel

        glowView.startFlash(duration: Self.pinGlowFlashDuration) { [weak self] in
            guard let self, self.pinGlowPanel === panel else { return }
            self.removePinGlowPanel()
        }
    }

    private func removePinGlowPanel() {
        guard let panel = pinGlowPanel else { return }
        pinGlowPanel = nil
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// 与 ContentView 的圆角规则保持一致：全屏或隐藏边框时窗口内容无圆角。
    private var pinGlowWindowCornerRadius: CGFloat {
        shouldHideBorder ? 0 : 12
    }

    /// 与 ContentView 的 `shouldHideBorder` 同源：全屏，或图片/视频/网页/音频箔隐藏了视觉边框。
    private var shouldHideBorder: Bool {
        appState.readingState.hidesVisualBorder(
            windowIsFullScreen: appState.isFullScreen,
            windowShowBorder: appState.showBorder
        )
    }

    /// 无边框（含全屏）时关闭系统窗口阴影：透明内容箔片上的阴影会沿内容轮廓描出一圈细黑线。
    private func updateWindowShadow() {
        window?.hasShadow = !shouldHideBorder
    }

    private func setupNavigatorPanelBindings() {
        contentPublisher(\.$pdfNavigator)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refreshNavigatorHoverFromPointer()
                    self?.updateNavigatorPanelVisibility()
                }
            }
            .store(in: &cancellables)

        contentPublisher(\.$extensionSession)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.$builtInNavigatorContributions
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    // 异步列表到达时指针可能早已在箔窗内，不能等待下一次 entered 事件。
                    self?.refreshNavigatorHoverFromPointer()
                    self?.updateNavigatorPanelVisibility()
                }
            }
            .store(in: &cancellables)

        contentPublisher(\.$fileList)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.$navigatorPanelVisibilityMode
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.$isNavigatorPanelExplicitlyVisible
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        Publishers.Merge3(
            appState.$terminalSession.map { $0 != nil }.removeDuplicates(),
            appState.$isTerminalHistoryMatchVisible,
            appState.$isTerminalHistoryConfirmationPresented
        )
        .sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshNavigatorHoverFromPointer()
                self?.updateNavigatorPanelVisibility()
            }
        }
        .store(in: &cancellables)

        appState.$isNavigatorSearchActive
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.navigatorHover.$isPanelHovered
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.navigatorHover.$isPointerInside
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateNavigatorPanelVisibility() }
            }
            .store(in: &cancellables)

        appState.$navigatorPanelSide
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, let window = self.window else { return }
                    self.navigatorPanelController.updateFrame(relativeTo: window)
                }
            }
            .store(in: &cancellables)

        appState.$navigatorPanelWidth
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, let window = self.window else { return }
                    self.navigatorPanelController.updateFrame(relativeTo: window)
                }
            }
            .store(in: &cancellables)

        // 应用失活时箔片和目录面板可能先后 resignKey；不必等下一次指针事件，立即收起 hover 侧栏。
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.appState.isNavigatorPanelHovered = false
                self.appState.isNavigatorEdgeHovered = false
                self.updateNavigatorPanelVisibility()
            }
            .store(in: &cancellables)

        updateNavigatorPanelVisibility()
    }

    private var shouldShowNavigatorPanel: Bool {
        guard appState.hasNavigatorPanel,
              !appState.isNavigatorHiddenForVideoInactivity else { return false }
        if appState.keepsTerminalHistoryVisible || appState.navigatorPanelVisibilityMode == .always { return true }
        // 不显示模式不响应悬停与边缘触发，面板只能通过切换模式出现。
        if appState.navigatorPanelVisibilityMode == .hidden { return false }
        // 调宽期间拖拽指针会随边缘移出面板，悬停判定会瞬时为 false；强制保持显示。
        if appState.isAdjustingNavigatorPanelWidth { return true }
        if appState.isNavigatorPanelExplicitlyVisible || appState.isNavigatorSearchActive { return true }
        // 后台箔不因指针掠过而展开侧栏；焦点转交给自己的目录面板时仍算激活。
        guard isNavigatorHoverActive else { return false }
        return appState.isNavigatorPanelHovered
            || appState.isNavigatorEdgeHovered
    }

    /// 只有获得键盘焦点的箔才响应 hover；目录面板取 key 时视为同一激活单元。
    /// 测试可指定焦点状态，避免窗口服务器不授予测试宿主键盘焦点。
    var navigatorHoverActiveOverride: (() -> Bool)?

    private var isNavigatorHoverActive: Bool {
        if let navigatorHoverActiveOverride { return navigatorHoverActiveOverride() }
        guard let window else { return false }
        return window.isKeyWindow || navigatorPanelController.window?.isKeyWindow == true
    }

    private func resetNavigatorHoverIfNeeded() {
        if appState.isNavigatorEdgeHovered || appState.isNavigatorPanelHovered {
            appState.isNavigatorEdgeHovered = false
            appState.isNavigatorPanelHovered = false
            updateNavigatorPanelVisibility()
        } else {
            updateNavigatorHoverMonitors()
        }
    }

    /// 全屏覆盖层下，指针落在导航栏区域内时 ⌘+滚轮改宽度而不是缩放箔片。
    func shouldCommandScrollResizeNavigator(at pointInWindow: NSPoint) -> Bool {
        guard appState.isFullScreen,
              appState.hasNavigatorPanel,
              let window,
              shouldShowNavigatorPanel else { return false }
        let width = CGFloat(NavigatorPanelMetrics.clampWidth(appState.navigatorPanelWidth))
        let overlay: NSRect
        switch appState.navigatorPanelSide {
        case .left:
            overlay = NSRect(x: 0, y: 0, width: width, height: window.frame.height)
        case .right:
            overlay = NSRect(x: window.frame.width - width, y: 0, width: width, height: window.frame.height)
        }
        return overlay.contains(pointInWindow)
    }

    /// ⌘+滚轮改导航宽度，桌面态与全屏覆盖层共用一套判定。
    /// Mac Mouse Fix 等工具会把滚轮投递给键盘焦点窗口（箔片）而非指针下的面板窗口；
    /// 因此这里以屏幕坐标判断指针是否落在伴随面板上，不依赖事件归属哪个窗口。
    func shouldCommandScrollResizeNavigator(atScreenPoint point: NSPoint) -> Bool {
        if !appState.isFullScreen,
           navigatorPanelController.isVisible,
           let panel = navigatorPanelController.window,
           panel.frame.contains(point) {
            return true
        }
        guard let window else { return false }
        return shouldCommandScrollResizeNavigator(at: window.convertPoint(fromScreen: point))
    }

    func handleNavigatorCommandScroll(_ event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
        let next = NavigatorPanelMetrics.width(
            afterScroll: appState.navigatorPanelWidth,
            delta: Double(delta),
            precise: event.hasPreciseScrollingDeltas
        )
        guard next != appState.navigatorPanelWidth else { return }
        appState.isAdjustingNavigatorPanelWidth = true
        appState.navigatorPanelWidth = next
        pendingNavigatorWidthCommit?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appState.isAdjustingNavigatorPanelWidth = false
            SettingsStore.shared.navigatorPanelWidth = self.appState.navigatorPanelWidth
            self.appState.saveState()
        }
        pendingNavigatorWidthCommit = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    /// Mac Mouse Fix 等会把 ⌘+滚轮转换成捏合(magnify)手势；指针在导航栏上时按宽度调整处理。
    func handleNavigatorWidthMagnification(_ event: NSEvent) {
        applyNavigatorWidthMagnification(magnification: event.magnification, phase: event.phase)
    }

    /// 以手势起点宽度为基准按累积倍率缩放。部分工具不发送 ended，用去抖收尾并落盘。
    func applyNavigatorWidthMagnification(magnification: CGFloat, phase: NSEvent.Phase) {
        if phase.contains(.ended) || phase.contains(.cancelled) {
            commitNavigatorMagnifyWidth()
            return
        }
        if navigatorMagnifyBaseWidth == nil || phase.contains(.began) {
            navigatorMagnifyBaseWidth = appState.navigatorPanelWidth
            navigatorMagnifyAccumulated = 1
            appState.isAdjustingNavigatorPanelWidth = true
        }
        navigatorMagnifyAccumulated += magnification
        appState.navigatorPanelWidth = NavigatorPanelMetrics.clampWidth(
            (navigatorMagnifyBaseWidth ?? appState.navigatorPanelWidth) * Double(navigatorMagnifyAccumulated)
        )
        pendingNavigatorMagnifyCommit?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.commitNavigatorMagnifyWidth() }
        pendingNavigatorMagnifyCommit = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
    }

    private func commitNavigatorMagnifyWidth() {
        pendingNavigatorMagnifyCommit?.cancel()
        pendingNavigatorMagnifyCommit = nil
        guard navigatorMagnifyBaseWidth != nil else { return }
        navigatorMagnifyBaseWidth = nil
        navigatorMagnifyAccumulated = 1
        appState.isAdjustingNavigatorPanelWidth = false
        SettingsStore.shared.navigatorPanelWidth = appState.navigatorPanelWidth
        appState.saveState()
    }

    /// 本地处理滚轮和捏合；后台普通滚轮由 AppKit 监听，MMF 手势由 Quartz tap 观察。
    /// 全局监听只有观察权限，不阻断前台应用，也不需要监听键盘或主动抢焦点。
    private func updatePointerScrollMonitor() {
        if NSApp.isHidden || window?.isVisible != true {
            removePointerScrollMonitor()
            return
        }
        guard pointerScrollLocalMonitor == nil else { return }
        pointerScrollLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
            self?.handlePointerCommandScroll(event) == true ? nil : event
        }
        pointerScrollGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            _ = self?.handlePointerCommandScroll(event)
        }
        backgroundMagnificationObserver = BackgroundMagnificationMonitor.shared.observe { [weak self] event in
            _ = self?.handlePointerCommandScroll(event)
        }
    }

    /// 只处理鼠标下最上层可见窗口，避免后台缩放穿透其他应用或重复处理同一事件。
    @discardableResult
    func handlePointerCommandScroll(_ event: NSEvent) -> Bool {
        guard (event.type == .scrollWheel && event.modifierFlags.contains(.command)) || event.type == .magnify,
              !NSApp.isHidden, let window = window as? FloatingWindow,
              window.isVisible, !window.isMiniaturized else { return false }
        let pointer = NSEvent.mouseLocation
        let hit = NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0)
        return handlePointerCommandScroll(event, at: pointer, hitWindowNumber: hit)
    }

    func handlePointerCommandScroll(_ event: NSEvent, at pointer: NSPoint, hitWindowNumber: Int) -> Bool {
        guard (event.type == .scrollWheel && event.modifierFlags.contains(.command)) || event.type == .magnify,
              !NSApp.isHidden, let window = window as? FloatingWindow,
              window.isVisible, !window.isMiniaturized else { return false }
        if navigatorPanelController.isVisible,
           let panel = navigatorPanelController.window,
           hitWindowNumber == panel.windowNumber, panel.frame.contains(pointer) {
            if event.type == .magnify {
                handleNavigatorWidthMagnification(event)
            } else {
                handleNavigatorCommandScroll(event)
            }
            return true
        }
        guard hitWindowNumber == window.windowNumber, window.frame.contains(pointer) else { return false }
        let point = window.convertPoint(fromScreen: pointer)
        handleMediaPointerActivity(at: point)
        if event.type == .magnify {
            if shouldCommandScrollResizeNavigator(at: point) {
                handleNavigatorWidthMagnification(event)
                return true
            }
            return window.handleMagnification(event)
        }
        return window.handleCommandScroll(event, at: point)
    }

    private func removePointerScrollMonitor() {
        if let backgroundMagnificationObserver {
            BackgroundMagnificationMonitor.shared.removeObserver(backgroundMagnificationObserver)
            self.backgroundMagnificationObserver = nil
        }
        if let pointerScrollLocalMonitor {
            NSEvent.removeMonitor(pointerScrollLocalMonitor)
            self.pointerScrollLocalMonitor = nil
        }
        if let pointerScrollGlobalMonitor {
            NSEvent.removeMonitor(pointerScrollGlobalMonitor)
            self.pointerScrollGlobalMonitor = nil
        }
    }

    private func updateNavigatorPanelVisibility() {
        updatePointerScrollMonitor()
        guard let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else { return }
        if appState.isFullScreen || isTransitioningFullScreen {
            pendingNavigatorPanelHide?.cancel()
            pendingNavigatorPanelHide = nil
            navigatorPanelController.hide()
            return
        }
        if shouldShowNavigatorPanel {
            pendingNavigatorPanelHide?.cancel()
            pendingNavigatorPanelHide = nil
            autoSwapNavigatorSideIfNeeded()
            navigatorPanelController.show(attachedTo: window)
            updateNavigatorHoverMonitors()
            return
        }

        pendingNavigatorPanelHide?.cancel()
        if !appState.hasNavigatorPanel {
            navigatorPanelController.hide()
            updateNavigatorHoverMonitors()
            return
        }
        // 鼠标跨过主窗口与伴随面板之间的间隙时保留短暂宽限，避免 hover 闪烁。
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.shouldShowNavigatorPanel else { return }
            self.navigatorPanelController.hide(animated: true)
            self.updateNavigatorHoverMonitors()
        }
        pendingNavigatorPanelHide = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + NavigatorPanelMetrics.hoverHideDelay, execute: workItem)
    }

    func updateNavigatorEdgeHover(at point: NSPoint?) {
        // 子窗口上的导航面板不会让箔片收到 mouseExited；以屏幕坐标核对箔片 ∪ 面板。
        refreshNavigatorHoverFromPointer(windowPoint: point)
    }

    func refreshNavigatorHoverFromPointer(windowPoint: NSPoint? = nil, screenPoint: NSPoint? = nil) {
        guard !NSApp.isHidden else { return }
        refreshWindowHoverFromPointer(windowPoint: windowPoint, screenPoint: screenPoint)
        let resolvedScreenPoint = screenPoint
            ?? windowPoint.flatMap { point in
                window.map { $0.convertToScreen(NSRect(origin: point, size: .zero)).origin }
            }
        // 导航侧栏的资格判定可以提前返回，但音频控制条仍需按指针位置统一推导显隐。
        defer {
            if appState.readingState.isAudioDocument {
                // 音频播放中从目录面板移出时没有箔窗事件可触发隐藏，由这里统一推导显隐。
                updateAudioPlaybackControlsVisibility(screenPoint: resolvedScreenPoint)
            }
        }
        // 背景箔的 tracking area 始终活跃；只有当前箔（或它自己的目录面板）获得键盘焦点时才响应 hover。
        guard isNavigatorHoverActive else {
            resetNavigatorHoverIfNeeded()
            return
        }
        guard let window, appState.hasNavigatorPanel else {
            resetNavigatorHoverIfNeeded()
            return
        }

        let pointer = screenPoint ?? NSEvent.mouseLocation
        let inWindowEvent = windowPoint.map { point in
            point.x >= 0
                && point.y >= 0
                && point.x <= window.frame.width
                && point.y <= window.frame.height
        } ?? false
        if appState.isFullScreen {
            // 嵌平时箔窗覆盖整屏：指针移入面板一侧的边缘触发带才唤出面板；出现后指针仍在
            // 面板列内保持显示，越过面板列移入内容区即隐藏。以面板列的可见状态判定，
            // 滑出动画期间的指针事件不会让已隐藏的面板复活。
            let pointerInWindow = windowPoint ?? window.convertPoint(fromScreen: pointer)
            let hover = inWindowEvent || window.frame.contains(pointer)
                ? NavigatorPanelMetrics.fullScreenNavigatorHoverState(
                    x: pointerInWindow.x,
                    windowWidth: window.frame.width,
                    side: appState.navigatorPanelSide,
                    panelWidth: CGFloat(NavigatorPanelMetrics.clampWidth(appState.navigatorPanelWidth)),
                    isPanelVisible: appState.isFullScreenNavigatorVisible
                )
                : (triggered: false, isPanelHovered: false)
            if appState.isNavigatorEdgeHovered != hover.triggered {
                appState.isNavigatorEdgeHovered = hover.triggered
            }
            if appState.isNavigatorPanelHovered != hover.isPanelHovered {
                appState.isNavigatorPanelHovered = hover.isPanelHovered
            }
        } else {
            var hoverRegion = window.frame
            if navigatorPanelController.isVisible, let panel = navigatorPanelController.window {
                hoverRegion = hoverRegion.union(panel.frame)
            }
            let inRegion = hoverRegion.contains(pointer)
            let inPanel = navigatorPanelController.isVisible
                && (navigatorPanelController.window?.frame.contains(pointer) ?? false)
            let inside = inWindowEvent || inRegion

            let wasInside = appState.isNavigatorEdgeHovered || appState.isNavigatorPanelHovered
            appState.isNavigatorEdgeHovered = inside
            appState.isNavigatorPanelHovered = inPanel
            if wasInside != inside {
                updateNavigatorPanelVisibility()
            } else {
                updateNavigatorHoverMonitors()
            }
        }
    }

    /// SwiftUI 子视图增删会改变自身 tracking area；始终以窗口坐标判断，避免 hover 瞬时丢失。
    private func refreshWindowHoverFromPointer(windowPoint: NSPoint? = nil, screenPoint: NSPoint? = nil) {
        guard let window else {
            appState.isPointerInsideWindow = false
            return
        }
        let insideFromEvent = windowPoint.map {
            $0.x >= 0 && $0.y >= 0 && $0.x <= window.frame.width && $0.y <= window.frame.height
        } ?? false
        let inside = insideFromEvent || window.frame.contains(screenPoint ?? NSEvent.mouseLocation)
        let wasInside = appState.isPointerInsideWindow
        if wasInside != inside {
            appState.isPointerInsideWindow = inside
        }
        if inside {
            if !wasInside { revealMediaPlaybackControls() }
        } else if wasInside {
            handleMediaPointerExit(screenPoint: screenPoint)
        }
    }

    /// 只由真实指针输入调用；SwiftUI tracking area 重建产生的 entered/exited 不会让控制条自行复现。
    func handleMediaPointerActivity(at point: NSPoint, autoHideInterval: TimeInterval? = nil) {
        guard let window,
              appState.readingState.usesTransientContentControls,
              point.x >= 0, point.y >= 0,
              point.x <= window.frame.width, point.y <= window.frame.height else { return }
        revealMediaPlaybackControls(autoHideInterval: autoHideInterval)
    }

    /// 离开窗口与窗口内静止采用同一延迟；重新进入前控制条仍平滑保留。
    /// 音频例外：显隐由播放状态与箔窗/目录 hover 区域推导，暂停或仍悬停在目录上时继续显示。
    func handleMediaPointerExit(autoHideInterval: TimeInterval? = nil, screenPoint: NSPoint? = nil) {
        guard appState.readingState.usesTransientContentControls,
              appState.readingState.isMediaPlaybackControlsVisible else { return }
        if appState.readingState.isAudioDocument {
            updateAudioPlaybackControlsVisibility(screenPoint: screenPoint)
        } else {
            scheduleMediaPlaybackControlsHide(after: autoHideInterval)
        }
    }

    private func revealMediaPlaybackControlsIfPointerIsInside() {
        if appState.readingState.isAudioDocument {
            // 音频显隐与指针是否在箔窗内解耦（暂停时常显），统一交给状态推导。
            updateAudioPlaybackControlsVisibility()
            return
        }
        guard appState.isPointerInsideWindow else {
            hideMediaPlaybackControls()
            return
        }
        revealMediaPlaybackControls()
    }

    private func revealMediaPlaybackControls(autoHideInterval: TimeInterval? = nil) {
        guard appState.readingState.usesTransientContentControls else {
            hideMediaPlaybackControls()
            return
        }
        appState.readingState.isMediaPlaybackControlsVisible = true
        if appState.readingState.isAudioDocument {
            // 音频：hover 期间持续显示，不做静止超时；显隐由播放状态与 hover 区域统一推导。
            pendingMediaPlaybackControlsHide?.cancel()
            pendingMediaPlaybackControlsHide = nil
        } else {
            scheduleMediaPlaybackControlsHide(after: autoHideInterval)
        }
    }

    private func scheduleMediaPlaybackControlsHide(after interval: TimeInterval? = nil) {
        pendingMediaPlaybackControlsHide?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appState.readingState.isMediaPlaybackControlsVisible = false
            self.pendingMediaPlaybackControlsHide = nil
        }
        pendingMediaPlaybackControlsHide = workItem
        let delay = interval ?? SettingsStore.shared.mediaPlaybackControlsAutoHideInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: workItem)
    }

    private func hideMediaPlaybackControls() {
        pendingMediaPlaybackControlsHide?.cancel()
        pendingMediaPlaybackControlsHide = nil
        appState.readingState.isMediaPlaybackControlsVisible = false
    }

    /// 音频控制条显隐由状态推导：暂停时常显（无论指针在哪）；播放中仅当指针位于箔窗或目录面板上时显示，不做静止超时。
    private func updateAudioPlaybackControlsVisibility(screenPoint: NSPoint? = nil) {
        guard appState.readingState.isAudioDocument else { return }
        pendingMediaPlaybackControlsHide?.cancel()
        pendingMediaPlaybackControlsHide = nil
        let shouldShow = !appState.readingState.isMediaPlaying || isPointerOverAudioHoverRegion(screenPoint: screenPoint)
        // 避免鼠标移动监听高频触发时对相同值重复发布导致内容整树重绘。
        if appState.readingState.isMediaPlaybackControlsVisible != shouldShow {
            appState.readingState.isMediaPlaybackControlsVisible = shouldShow
        }
    }

    /// 音频 hover 区域：箔窗与可见目录面板的屏幕并集。
    private func isPointerOverAudioHoverRegion(screenPoint: NSPoint? = nil) -> Bool {
        guard let window else { return false }
        var region = window.frame
        if navigatorPanelController.isVisible, let panel = navigatorPanelController.window {
            region = region.union(panel.frame)
        }
        return region.contains(screenPoint ?? NSEvent.mouseLocation)
    }

    private func updateNavigatorHoverMonitors() {
        if NSApp.isHidden || window?.isVisible != true {
            removeNavigatorHoverMonitors()
            return
        }
        // 音频播放时目录面板的进出不经过箔窗事件，需要全局监听维持控制条 hover 推导。
        let needsNavigatorHoverMonitor = appState.hasNavigatorPanel
            && appState.navigatorPanelVisibilityMode == .onHover
            && (navigatorPanelController.isVisible || appState.isFullScreen)
        let needsAudioHoverMonitor = appState.readingState.isAudioDocument && navigatorPanelController.isVisible
        let needsMonitor = !isTransitioningFullScreen && (needsNavigatorHoverMonitor || needsAudioHoverMonitor)
        if needsMonitor {
            if navigatorHoverLocalMonitor == nil {
                navigatorHoverLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                    self?.refreshNavigatorHoverFromPointer()
                    return event
                }
            }
            if navigatorHoverGlobalMonitor == nil {
                navigatorHoverGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                    self?.refreshNavigatorHoverFromPointer()
                }
            }
        } else {
            removeNavigatorHoverMonitors()
        }
    }

    private func removeNavigatorHoverMonitors() {
        if let navigatorHoverLocalMonitor {
            NSEvent.removeMonitor(navigatorHoverLocalMonitor)
            self.navigatorHoverLocalMonitor = nil
        }
        if let navigatorHoverGlobalMonitor {
            NSEvent.removeMonitor(navigatorHoverGlobalMonitor)
            self.navigatorHoverGlobalMonitor = nil
        }
    }

    func owns(_ candidate: NSWindow) -> Bool {
        window === candidate || navigatorPanelController.owns(candidate)
    }

    var isNavigatorPanelVisible: Bool {
        appState.isFullScreen ? shouldShowNavigatorPanel : navigatorPanelController.isVisible
    }

    var canShowNavigatorFromContextMenu: Bool {
        appState.hasNavigatorPanel && !isNavigatorPanelVisible
    }

    func showNavigatorFromContextMenu() {
        guard canShowNavigatorFromContextMenu else { return }
        if appState.isNavigatorHiddenForVideoInactivity {
            revealMediaPlaybackControls()
        }
        // 显式隐藏需要切换模式；自动收起时沿用原有的临时展开行为。
        switch appState.navigatorPanelVisibilityMode {
        case .hidden: appState.setNavigatorPanelVisibilityMode(.always)
        case .onHover: appState.revealNavigatorPanelAfterContentOpen()
        case .always: break
        }
        updateNavigatorPanelVisibility()
    }

    /// Space 归属策略：默认加入所有 Space 让箔片常驻浮显；其他箔片原生全屏期间退回所在
    /// Space，避免浮在该全屏箔上方。自身全屏或切换中不处理（collectionBehavior 由全屏流程接管）。
    func updateSpaceJoiningBehavior() {
        guard let window, !appState.isFullScreen, !isTransitioningFullScreen else { return }
        let otherFoilIsFullScreen = (NSApplication.shared.delegate as? AppDelegate)?
            .windowControllers
            .contains { $0 !== self && $0.appState.isFullScreen } == true
        window.collectionBehavior = otherFoilIsFullScreen
            ? [.fullScreenAuxiliary]
            : [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    /// 使用 AppKit 原生全屏 Space；每个箔片窗口独立切换，窗口态 frame 与边框偏好保持不变。
    public func toggleFullScreen() {
        guard let window, !isTransitioningFullScreen else { return }
        if !appState.isFullScreen {
            // 无边框窗口平时由应用处理缩放；原生全屏必须临时允许 AppKit 将窗口铺满屏幕。
            insertedResizableForFullScreen = !window.styleMask.contains(.resizable)
            window.styleMask.insert(.resizable)
            window.collectionBehavior = [.fullScreenPrimary]
            window.level = .normal
        }
        window.toggleFullScreen(nil)
    }

    public func zoomIn() {
        if appState.readingState.webURL != nil {
            appState.readingState.webZoom = AppState.clampWebZoom(appState.readingState.webZoom * zoomStep)
            return
        }
        if appState.readingState.isExtensionDocument {
            appState.readingState.documentZoom = AppState.clampDocumentZoom(appState.readingState.documentZoom * zoomStep)
            return
        }
        zoomContent(by: zoomStep)
    }

    public func zoomOut() {
        if appState.readingState.webURL != nil {
            appState.readingState.webZoom = AppState.clampWebZoom(appState.readingState.webZoom / zoomStep)
            return
        }
        if appState.readingState.isExtensionDocument {
            appState.readingState.documentZoom = AppState.clampDocumentZoom(appState.readingState.documentZoom / zoomStep)
            return
        }
        zoomContent(by: 1.0 / zoomStep)
    }

    public func zoomInWindow() {
        guard let window = window else { return }
        let factor: CGFloat = 1.1
        let currentSize = window.frame.size
        setWindowSize(
            NSSize(width: currentSize.width * factor, height: currentSize.height * factor),
            keepWidth: false,
            animated: true
        )
        scheduleWindowFrameSave()
    }

    public func zoomOutWindow() {
        guard let window = window else { return }
        let factor: CGFloat = 1.0 / 1.1
        let currentSize = window.frame.size
        setWindowSize(
            NSSize(width: currentSize.width * factor, height: currentSize.height * factor),
            keepWidth: false,
            animated: true
        )
        scheduleWindowFrameSave()
    }

    public func actualSize() {
        if isImageMode {
            appState.readingState.imageScale = 1.0
            if !appState.showBorder {
                fitWindowToCurrentImageSize(animated: true)
            }
        } else if appState.readingState.webURL != nil {
            appState.readingState.webZoom = 1.0
        } else if appState.readingState.isExtensionDocument {
            appState.readingState.documentZoom = 1.0
        } else {
            appState.readingState.textFontSize = AppState.defaultTextFontSize
        }
    }

    /// Cmd+滚轮缩放图片：过程中不写历史，停手后再落盘。
    func applyInteractiveImageZoom(factor: CGFloat) {
        pinchImageBaseScale = nil
        beginInteractiveZoom()
        appState.readingState.imageScale = AppState.clampImageScale(appState.readingState.imageScale * Double(factor))
        if !appState.showBorder {
            fitWindowToCurrentImageSize(animated: false)
        }
        scheduleInteractiveZoomCommit()
    }

    /// 触摸板捏合：magnification 相对手势起点，1 为开始时的大小。
    func applyInteractiveImageMagnification(_ magnification: CGFloat) {
        beginInteractiveZoom()
        if pinchImageBaseScale == nil {
            pinchImageBaseScale = appState.readingState.imageScale
        }
        appState.readingState.imageScale = AppState.clampImageScale((pinchImageBaseScale ?? 1) * Double(magnification))
        if !appState.showBorder {
            fitWindowToCurrentImageSize(animated: false)
        }
        scheduleInteractiveZoomCommit()
    }

    func finishInteractiveImageMagnification() {
        pinchImageBaseScale = nil
        commitInteractiveZoom()
    }

    private func beginInteractiveZoom() {
        appState.readingState.isInteractiveZooming = true
    }

    func commitInteractiveZoom() {
        pendingZoomCommit?.cancel()
        pendingZoomCommit = nil
        pinchImageBaseScale = nil
        appState.readingState.isInteractiveZooming = false
        if appState.isFullScreen || isTransitioningFullScreen {
            appState.windowFrame = windowedFrameDescriptorBeforeFullScreen ?? appState.windowFrame
        } else if let window = window {
            appState.windowFrame = window.frameDescriptor
        }
        appState.saveState()
    }

    func scheduleInteractiveZoomCommit() {
        pendingZoomCommit?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.commitInteractiveZoom()
        }
        pendingZoomCommit = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    public func fitWindowToCurrentImageSize(showBorderOverride: Bool? = nil, animated: Bool = true) {
        guard let contentSize = currentContentSize() else { return }
        let displaySize = displaySize(for: contentSize, scale: appState.readingState.imageScale)
        let showBorder = showBorderOverride ?? appState.showBorder
        let inset = showBorder ? borderedImageInset : 0
        setWindowSize(
            NSSize(width: displaySize.width + inset, height: displaySize.height + inset),
            keepWidth: false,
            animated: animated,
            showBorderOverride: showBorder
        )
    }

    public func fitImageToWindowWidth(animated: Bool = true) {
        guard let window = window, let contentSize = currentContentSize(), contentSize.width > 0 else { return }
        let inset = appState.showBorder ? borderedImageInset : 0
        let availableImageWidth = max(1, window.frame.width - inset)
        appState.readingState.imageScale = Double(availableImageWidth / contentSize.width)

        let displayHeight = contentSize.height * CGFloat(appState.readingState.imageScale)
        setWindowSize(
            NSSize(width: window.frame.width, height: displayHeight + inset),
            keepWidth: true,
            animated: animated
        )
    }

    private func zoomContent(by factor: Double) {
        if currentContentSize() != nil {
            appState.readingState.imageScale = AppState.clampImageScale(appState.readingState.imageScale * factor)
            if currentContentSize() != nil && !appState.showBorder {
                fitWindowToCurrentImageSize(animated: true)
            }
        } else if factor > 1.0 {
            appState.readingState.increaseTextFontSize()
        } else {
            appState.readingState.decreaseTextFontSize()
        }
    }

    private func currentImage() -> NSImage? {
        guard let url = appState.readingState.imageURL else { return nil }
        return appState.readingState.loadImage(from: url)
    }

    private func currentContentSize() -> NSSize? {
        if appState.readingState.isCamera { return appState.readingState.cameraController?.frameSize }
        if appState.readingState.isPPTXDocument {
            return appState.readingState.pptxNavigationController.slideSize
        }
        if appState.readingState.isPDFDocument, let currentPDFPageSize {
            return currentPDFPageSize
        }
        if appState.readingState.isExternalMediaDocument {
            return currentMediaSize
        }
        if let cached = currentImageSize, cached.width > 0, cached.height > 0 {
            return cached
        }
        guard let image = currentImage() else { return nil }
        return AudioMetadataLoader.layoutSize(image)
    }

    private func imageContentSize(at url: URL) -> NSSize? {
        guard let image = appState.readingState.loadImage(from: url),
              let size = AudioMetadataLoader.layoutSize(image),
              size.width > 0, size.height > 0 else { return nil }
        currentImageSize = size
        return size
    }

    /// 用户拖入的封面优先于音频内嵌/同目录封面，保证窗口比例跟正在展示的图一致。
    private func audioPresentationSize(overlaying info: AudioTrackInfo) -> NSSize {
        if let image = appState.readingState.customCoverImage,
           let size = AudioMetadataLoader.layoutSize(image) {
            return size
        }
        return AudioMetadataLoader.presentationSize(for: info)
    }

    /// 异步读取媒体展示尺寸：视频用画面尺寸，音频用用户替换封面、内嵌/同目录封面或默认卡片尺寸。
    private func fetchMediaPresentationSize(for url: URL, completion: @escaping (NSSize?) -> Void) {
        if appState.readingState.isAudioDocument {
            Task { [weak self] in
                let info = await AudioMetadataLoader.load(from: url)
                await MainActor.run {
                    guard let self else {
                        completion(nil)
                        return
                    }
                    completion(self.audioPresentationSize(overlaying: info))
                }
            }
            return
        }

        let asset = AVURLAsset.media(url: url)
        Task {
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let naturalSize = try? await track.load(.naturalSize) else {
                await MainActor.run { completion(nil) }
                return
            }
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let size = NSSize(width: abs(transformed.width), height: abs(transformed.height))
            await MainActor.run { completion(size) }
        }
    }

    private func displaySize(for imageSize: NSSize, scale: Double) -> NSSize {
        NSSize(
            width: imageSize.width * CGFloat(scale),
            height: imageSize.height * CGFloat(scale)
        )
    }

    private func initializeImageLayout(imageSize: NSSize, animated: Bool = true) {
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let inset = appState.showBorder ? borderedImageInset : 0
        let (targetWindowSize, imageScale) = initialImageWindowSize(imageSize: imageSize, inset: inset)
        appState.readingState.imageScale = Double(imageScale)
        setWindowSize(targetWindowSize, keepWidth: false, animated: animated)
    }

    private var shouldPreserveImageListDisplayArea: Bool {
        appState.readingState.fileList?.isPresentable == true
            && appState.readingState.fileList?.kind == .image
            && !appState.readingState.isExternalMediaDocument
            && !appState.readingState.isPDFDocument
    }

    /// 音乐列表内切曲与图片列表切图一致：保持上一首的显示面积，按新封面比例缩放。
    private var shouldPreserveAudioListDisplayArea: Bool {
        appState.readingState.fileList?.isPresentable == true
            && appState.readingState.fileList?.kind == .audio
            && appState.readingState.isAudioDocument
    }

    /// 列表内切图/切曲：保持上一张的显示面积，并贴导航栏所在侧垂直居中。
    private func applyImageListSuccessorLayout(imageSize: NSSize, animated: Bool) {
        guard let window = window, imageSize.width > 0, imageSize.height > 0 else {
            initializeImageLayout(imageSize: imageSize, animated: animated)
            return
        }
        let inset = appState.showBorder ? borderedImageInset : 0
        let currentFrame = window.frame
        let previousDisplay = NSSize(
            width: max(1, currentFrame.width - inset),
            height: max(1, currentFrame.height - inset)
        )
        let nextDisplay = Self.sizeMatchingContentArea(previous: previousDisplay, content: imageSize)
        appState.readingState.imageScale = AppState.clampImageScale(Double(nextDisplay.width / imageSize.width))
        let displaySize = displaySize(for: imageSize, scale: appState.readingState.imageScale)
        let alignment: WindowSizeAlignment = appState.navigatorPanelSide == .left ? .leading : .trailing
        setWindowSize(
            NSSize(width: displaySize.width + inset, height: displaySize.height + inset),
            keepWidth: false,
            animated: animated,
            alignment: alignment,
            animationDuration: ImageListSlideshow.transitionDuration
        )
    }

    /// 下一张图按自身比例缩放，使显示面积与上一张相同。
    static func sizeMatchingContentArea(previous: NSSize, content: NSSize) -> NSSize {
        guard previous.width > 0, previous.height > 0, content.width > 0, content.height > 0 else {
            return previous
        }
        let area = previous.width * previous.height
        let ratio = content.width / content.height
        return NSSize(width: sqrt(area * ratio), height: sqrt(area / ratio))
    }

    private func initialImageWindowSize(imageSize: NSSize, inset: CGFloat) -> (size: NSSize, scale: CGFloat) {
        var maximumContentWidth = imageSize.width
        var maximumContentHeight = imageSize.height
        if let screenFrame = (window?.screen ?? NSScreen.main)?.visibleFrame {
            maximumContentWidth = max(1, screenFrame.width * initialImageScreenLimit - inset)
            maximumContentHeight = max(1, screenFrame.height * initialImageScreenLimit - inset)
        }
        if appState.readingState.isVideoDocument {
            let content = Self.initialVideoContentSize(sourceSize: imageSize,
                maximumSize: NSSize(width: min(720, maximumContentWidth), height: min(480, maximumContentHeight)))
            return (NSSize(width: content.width + inset, height: content.height + inset), content.width / imageSize.width)
        }
        if appState.readingState.isAudioDocument {
            let audioContentMax = max(1, AudioTrackInfo.initialWindowMaxLength - inset)
            maximumContentWidth = min(maximumContentWidth, audioContentMax)
            maximumContentHeight = min(maximumContentHeight, audioContentMax)
        }
        let scale = min(1, maximumContentWidth / imageSize.width, maximumContentHeight / imageSize.height)

        return (
            NSSize(width: imageSize.width * scale + inset, height: imageSize.height * scale + inset),
            scale
        )
    }

    /// 与视频分辨率及解码来源无关，初始画面按统一边界保持宽高比。
    static func initialVideoContentSize(sourceSize: NSSize, maximumSize: NSSize = NSSize(width: 720, height: 480)) -> NSSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return maximumSize }
        let scale = min(maximumSize.width / sourceSize.width, maximumSize.height / sourceSize.height)
        return NSSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
    }

    enum WindowSizeAlignment {
        case center
        /// 保持左缘，垂直居中。
        case leading
        /// 保持右缘，垂直居中。
        case trailing
    }

    func setWindowSize(
        _ size: NSSize,
        keepWidth: Bool,
        animated: Bool,
        showBorderOverride: Bool? = nil,
        alignment: WindowSizeAlignment = .center,
        animationDuration: TimeInterval? = nil
    ) {
        guard let window = window else { return }
        guard !appState.isFullScreen, !isTransitioningFullScreen else { return }
        var newWidth = size.width
        var newHeight = size.height
        let minSize = minimumWindowSize(showBorderOverride: showBorderOverride)
        let maxSize: NSSize? = window.screen.map {
            NSSize(width: $0.visibleFrame.width, height: $0.visibleFrame.height)
        }
        let clamped = clampedSizePreservingAspect(
            NSSize(width: newWidth, height: newHeight),
            minSize: minSize,
            maxSize: maxSize
        )
        newWidth = clamped.width
        newHeight = clamped.height

        let currentFrame = window.frame
        if keepWidth {
            newWidth = currentFrame.width
        }

        let newFrame = Self.alignedFrame(
            current: currentFrame,
            size: NSSize(width: newWidth, height: newHeight),
            alignment: alignment
        )

        if animated, let animationDuration {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(newFrame, display: true)
            }
        } else {
            window.setFrame(newFrame, display: true, animate: animated)
        }
    }

    /// 按对齐方式计算新窗口框：列表切图时贴导航栏一侧，其余缩放仍绕中心。
    static func alignedFrame(current: NSRect, size: NSSize, alignment: WindowSizeAlignment) -> NSRect {
        let origin: NSPoint
        switch alignment {
        case .center:
            origin = NSPoint(
                x: current.midX - size.width / 2,
                y: current.midY - size.height / 2
            )
        case .leading:
            origin = NSPoint(
                x: current.minX,
                y: current.midY - size.height / 2
            )
        case .trailing:
            origin = NSPoint(
                x: current.maxX - size.width,
                y: current.midY - size.height / 2
            )
        }
        return NSRect(origin: origin, size: size)
    }

    func resizeWindowForPinch(magnification: CGFloat) {
        guard !appState.readingState.isCamera, appState.readingState.imageURL == nil || appState.readingState.isExternalMediaDocument || appState.readingState.isQuickLookDocument || appState.readingState.webURL != nil, let window = window else { return }

        if pinchResizeInitialSize == nil {
            pinchResizeInitialSize = window.frame.size
        }
        guard let initialSize = pinchResizeInitialSize else { return }

        setWindowSize(
            NSSize(width: initialSize.width * magnification, height: initialSize.height * magnification),
            keepWidth: false,
            animated: false
        )
    }

    /// 无边框 PDF 缩放时先改变窗口，避免 PDF 内容缩放与窗口尺寸调整互相竞争。
    func resizePDFWindowForMagnification(_ magnification: CGFloat) {
        guard let window = window else { return }
        if pdfResizeInitialSize == nil {
            pdfResizeInitialSize = window.frame.size
        }
        guard let initialSize = pdfResizeInitialSize else { return }
        setWindowSize(
            NSSize(width: initialSize.width * magnification, height: initialSize.height * magnification),
            keepWidth: false,
            animated: false
        )
    }

    func resizePDFWindowForScroll(factor: CGFloat) {
        guard let window = window else { return }
        let currentSize = window.frame.size
        setWindowSize(
            NSSize(width: currentSize.width * factor, height: currentSize.height * factor),
            keepWidth: false,
            animated: false
        )
        schedulePDFFitToWindow()
    }

    func finishPDFWindowResize() {
        pdfResizeInitialSize = nil
        schedulePDFFitToWindow()
    }

    private func schedulePDFFitToWindow() {
        pendingPDFFitWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            NotificationCenter.default.post(
                name: .shouldFitPDFToWindow,
                object: nil,
                userInfo: ["id": self.appState.readingState.id]
            )
            self.scheduleWindowFrameSave()
        }
        pendingPDFFitWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    private func matchPDFWindowAspectRatio(to pageSize: NSSize) {
        guard let window = window,
              pageSize.width > 0,
              pageSize.height > 0 else { return }

        let pageAspectRatio = pageSize.width / pageSize.height
        let currentSize = window.frame.size
        let sizeKeepingWidth = NSSize(
            width: currentSize.width,
            height: currentSize.width / pageAspectRatio
        )
        let sizeKeepingHeight = NSSize(
            width: currentSize.height * pageAspectRatio,
            height: currentSize.height
        )
        let targetSize = abs(sizeKeepingWidth.height - currentSize.height)
            <= abs(sizeKeepingHeight.width - currentSize.width)
            ? sizeKeepingWidth
            : sizeKeepingHeight

        guard abs(currentSize.width / currentSize.height - pageAspectRatio) > 0.001 else { return }

        var fittedSize = targetSize
        if let screen = window.screen {
            let maximumSize = NSSize(width: screen.visibleFrame.width, height: screen.visibleFrame.height)
            let scale = min(1, maximumSize.width / fittedSize.width, maximumSize.height / fittedSize.height)
            fittedSize = NSSize(width: fittedSize.width * scale, height: fittedSize.height * scale)
        }
        setWindowSize(fittedSize, keepWidth: false, animated: false)
    }

    // MARK: - NSWindowDelegate

    public func windowWillMiniaturize(_ notification: Notification) {
        // 子侧栏和置顶光晕随主窗收起，恢复时再按现有侧栏模式重建。
        prepareForApplicationHide()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        updateNavigatorPanelVisibility()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        let modifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        appState.isCommandKeyPressed = modifiers.contains(.command)
        appState.isOptionKeyPressed = modifiers.contains(.option)
        updateNavigatorPanelVisibility()
    }

    public func windowDidResignKey(_ notification: Notification) {
        appState.isCommandKeyPressed = false
        appState.isOptionKeyPressed = false
        // 焦点转给其他箔或应用时收起 hover 侧栏；转给自己的目录面板则保持。
        // key window 的切换顺序不固定，延后一拍再确认面板是否接手了焦点。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.navigatorPanelController.window?.isKeyWindow != true else { return }
            self.appState.isNavigatorPanelHovered = false
            self.appState.isNavigatorEdgeHovered = false
            self.updateNavigatorPanelVisibility()
        }
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window else { return }
        (window as? FloatingWindow)?.endPointerWindowMovement()
        isTransitioningFullScreen = true
        pendingFrameSave?.cancel()
        windowedFrameDescriptorBeforeFullScreen = window.frameDescriptor
        appState.isFullScreen = true
        appState.isNavigatorPanelHovered = false
        appState.isNavigatorEdgeHovered = false
        navigatorPanelController.hide()
        removeNavigatorHoverMonitors()
        updateWindowShadow()
        (NSApplication.shared.delegate as? AppDelegate)?.syncFoilSpaceJoining()
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        // 全屏完成后同步根画布，避免保留进入前的窗口尺寸。
        if let window, let contentView = window.contentView {
            contentView.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
            contentView.needsLayout = true
            contentView.layoutSubtreeIfNeeded()
        }
        isTransitioningFullScreen = false
        appState.isFullScreen = true
        if isScalableImage, let size = currentContentSize(), let window,
           size.width > 0, size.height > 0 {
            imageScaleBeforeFullScreen = appState.readingState.imageScale
            let viewport = window.contentLayoutRect.size
            let availableWidth = max(1, viewport.width - CGFloat(appState.fullScreenNavigatorContentInset))
            appState.readingState.imageScale = Double(min(availableWidth / size.width, viewport.height / size.height))
        }
        updateNavigatorPanelVisibility()
        (NSApplication.shared.delegate as? AppDelegate)?.syncFoilSpaceJoining()
    }

    public func windowWillExitFullScreen(_ notification: Notification) {
        isTransitioningFullScreen = true
        pendingFrameSave?.cancel()
        appState.isNavigatorPanelHovered = false
        appState.isNavigatorEdgeHovered = false
        navigatorPanelController.hide()
        removeNavigatorHoverMonitors()
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        guard let window else { return }
        isTransitioningFullScreen = false
        appState.isFullScreen = false
        if let imageScaleBeforeFullScreen {
            appState.readingState.imageScale = imageScaleBeforeFullScreen
            self.imageScaleBeforeFullScreen = nil
        }
        if insertedResizableForFullScreen { window.styleMask.remove(.resizable) }
        insertedResizableForFullScreen = false
        updateWindowShadow()
        window.level = appState.isPinned ? .floating : .normal
        // 其他箔片可能仍在全屏：按全局状态决定自身是否恢复加入所有 Space，并同步其余箔片。
        (NSApplication.shared.delegate as? AppDelegate)?.syncFoilSpaceJoining()
        if let windowedFrameDescriptorBeforeFullScreen {
            appState.windowFrame = windowedFrameDescriptorBeforeFullScreen
        }
        self.windowedFrameDescriptorBeforeFullScreen = nil
        if minimizeAfterFullScreenExit {
            minimizeAfterFullScreenExit = false
            DispatchQueue.main.async { [weak self] in self?.minimizeFoil() }
        } else {
            updateNavigatorPanelVisibility()
        }
    }

    public func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        if insertedResizableForFullScreen { window.styleMask.remove(.resizable) }
        insertedResizableForFullScreen = false
        isTransitioningFullScreen = false
        appState.isFullScreen = false
        updateWindowShadow()
        window.level = appState.isPinned ? .floating : .normal
        (NSApplication.shared.delegate as? AppDelegate)?.syncFoilSpaceJoining()
        windowedFrameDescriptorBeforeFullScreen = nil
        updateNavigatorPanelVisibility()
    }

    public func windowDidFailToExitFullScreen(_ window: NSWindow) {
        minimizeAfterFullScreenExit = false
        isTransitioningFullScreen = false
        appState.isFullScreen = true
        updateWindowShadow()
        navigatorPanelController.hide()
        (NSApplication.shared.delegate as? AppDelegate)?.syncFoilSpaceJoining()
    }

    public func windowWillStartLiveResize(_ notification: Notification) {
        guard !appState.isFullScreen, !isTransitioningFullScreen else { return }
        isLiveResizing = true
        guard let window = window else { return }
        // 不要在 live resize 开始时把 aspectRatio 设为 .zero：无边框透明窗口自由拉伸会在
        // `_adjustNeedsDisplayRegionForNewFrame` 里因空脏区触发 AppKit 断言崩溃。
        if let ratioSize = constrainedContentAspectSize() {
            window.aspectRatio = ratioSize
        }
    }

    public func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !appState.isFullScreen, !isTransitioningFullScreen else { return frameSize }
        // 程序化恢复窗口框（`setFrame(from:)` 也会回调这里）不套用面向拖拽的比例与尺寸规则。
        if isApplyingRestoredFrame {
            guard frameSize.width.isFinite, frameSize.height.isFinite,
                  frameSize.width > 0, frameSize.height > 0 else {
                // 不能用当前窗口尺寸兜底：那正是“空白箔恢复历史后沿用空白高度”的来源。
                return restoringFrameSize ?? sender.frame.size
            }
            return frameSize
        }
        return constrainedLiveResizeSize(frameSize, sender: sender, referenceSize: sender.frame.size)
    }

    func beginManualLiveResize() {
        isLiveResizing = true
    }

    func constrainedManualResizeSize(_ frameSize: NSSize, from initialSize: NSSize) -> NSSize {
        guard let window else { return frameSize }
        return constrainedLiveResizeSize(frameSize, sender: window, referenceSize: initialSize)
    }

    func endManualLiveResize() {
        finishLiveResize()
    }

    private func constrainedLiveResizeSize(
        _ frameSize: NSSize,
        sender: NSWindow,
        referenceSize: NSSize
    ) -> NSSize {
        var size = sanitizedWindowSize(frameSize, fallback: sender.frame.size)
        let minSize = minimumWindowSize()
        let maxSize = sender.screen.map {
            NSSize(width: $0.visibleFrame.width, height: $0.visibleFrame.height)
        }

        // 用户拖拽且内容锁定比例时，按画面/封面改目标尺寸。
        if isLiveResizing, let ratioSize = constrainedContentAspectSize(), ratioSize.width > 0, ratioSize.height > 0 {
            let ratio = ratioSize.width / ratioSize.height
            let dw = abs(size.width - referenceSize.width)
            let dh = abs(size.height - referenceSize.height)
            if dw >= dh {
                size.height = size.width / ratio
            } else {
                size.width = size.height * ratio
            }
        }

        // 程序化 setFrame（恢复历史、按内容初始化）保持目标自身比例，避免分别夹紧宽高把图片拉扁。
        return clampedSizePreservingAspect(size, minSize: minSize, maxSize: maxSize)
    }

    public func windowDidEndLiveResize(_ notification: Notification) {
        finishLiveResize()
    }

    private func finishLiveResize() {
        guard !appState.isFullScreen, !isTransitioningFullScreen else {
            isLiveResizing = false
            return
        }
        // 用户松开鼠标结束缩放时，通过重置 resizeIncrements 来解除宽高比锁定，为其余代码主动 setFrame 预留通路，根治死锁
        window?.resizeIncrements = NSSize(width: 1.0, height: 1.0)
        window?.aspectRatio = .zero
        if isImageMode, !appState.showBorder || appState.readingState.isAudioDocument, let window = window, let contentSize = currentContentSize(), contentSize.width > 0 {
            appState.readingState.imageScale = Double(window.frame.width / contentSize.width)
        }
        isLiveResizing = false
        scheduleWindowFrameSave()
    }

    public func windowWillMove(_ notification: Notification) {
        trackMouseDragUntilRelease()
    }

    public func windowDidMove(_ notification: Notification) {
        trackMouseDragUntilRelease()
        if !appState.isFullScreen, let window { navigatorPanelController.updateFrame(relativeTo: window) }
        autoSwapNavigatorSideIfNeeded()
        scheduleWindowFrameSave()
    }

    private func trackMouseDragUntilRelease() {
        guard !isLiveResizing, !usesFullScreenFrame, let foil = window as? FloatingWindow,
              !foil.isThreeFingerWindowDragActive, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        foil.trackBackgroundWindowDrag()
        guard navigatorMouseDragTimer == nil else { return }
        // AppKit 和 SwiftUI 的原生移窗手势可能消费 mouseUp，静止在屏幕边缘时也要等到松手。
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            timer.invalidate()
            MainActor.assumeIsolated {
                self?.navigatorMouseDragTimer = nil
                (self?.window as? FloatingWindow)?.endBackgroundWindowDrag()
                self?.autoSwapNavigatorSideIfNeeded()
            }
        }
        navigatorMouseDragTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 根据主窗口推导挂靠位置，不读取可能被 AppKit 移动或尚未同步的子窗口 frame。
    /// 另一侧必须横向完整可见，因此换边后不会立即反向触发。
    func autoSwapNavigatorSideIfNeeded() {
        guard !appState.isFullScreen,
              !isTransitioningFullScreen,
              navigatorMouseDragTimer == nil,
              appState.hasNavigatorPanel,
              appState.navigatorPanelVisibilityMode != .hidden,
              let window, (window as? FloatingWindow)?.isThreeFingerWindowDragActive != true,
              let screen = window.screen else { return }
        let width = CGFloat(NavigatorPanelMetrics.clampWidth(appState.navigatorPanelWidth))
        let gap = CGFloat(NavigatorPanelMetrics.attachmentGap)
        let x = appState.navigatorPanelSide == .left
            ? window.frame.minX - width - gap : window.frame.maxX + gap
        let panelFrame = NSRect(x: x, y: window.frame.minY, width: width, height: window.frame.height)
        guard let target = NavigatorPanelMetrics.autoSwapTargetSide(
            current: appState.navigatorPanelSide,
            panelFrame: panelFrame,
            windowFrame: window.frame,
            screenVisibleFrame: screen.visibleFrame
        ) else { return }
        appState.navigatorPanelSide = target
        navigatorPanelController.updateFrame(relativeTo: window)
        SettingsStore.shared.navigatorPanelSide = target
    }

    public func windowDidResize(_ notification: Notification) {
        autoSwapNavigatorSideIfNeeded()
        if !appState.isFullScreen, let window { navigatorPanelController.updateFrame(relativeTo: window) }
        guard !isLiveResizing else { return }
        scheduleWindowFrameSave()
    }

    public func windowWillClose(_ notification: Notification) {
        navigatorMouseDragTimer?.invalidate()
        navigatorMouseDragTimer = nil
        removePointerScrollMonitor()
        pendingBlankCloseCancellable = nil
        appState.readingState.cameraController?.stop()
        pendingFrameSave?.cancel()
        pendingZoomCommit?.cancel()
        pendingNavigatorPanelHide?.cancel()
        pendingNavigatorWidthCommit?.cancel()
        pendingMediaPlaybackControlsHide?.cancel()
        removeNavigatorHoverMonitors()
        navigatorPanelController.detachAndClose()
        pinchImageBaseScale = nil
        if appState.readingState.isInteractiveZooming {
            appState.readingState.isInteractiveZooming = false
        }
        if appState.isFullScreen, let windowedFrameDescriptorBeforeFullScreen {
            appState.windowFrame = windowedFrameDescriptorBeforeFullScreen
        } else if let window = window {
            appState.windowFrame = window.frameDescriptor
        }
        if appState.appleMusicReference != nil,
           ((NSApp.delegate as? AppDelegate)?.windowControllers.contains(where: {
               $0 !== self && $0.appState.appleMusicReference != nil
           }) ?? false) == false {
            AppleMusicPlaybackController.stopIfActive()
        }
        appState.persistTerminalThumbnailForHistory()
        appState.terminalSession?.stop()
        appState.persistManagedTextIfNeeded(createIfNeeded: !appState.isIncognito)
        // 目录预览与媒体会话释放后无法再读取最后的播放位置。
        appState.saveState()
        appState.endExtensionSessionOnWindowClose()

        // 自动从 AppDelegate 的 windowControllers 列表中移除，避免内存泄漏
        if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
            // 取色面板是应用级单例：箔窗关闭后必须收起，否则残留的取色会落到其他窗口。
            appDelegate.dismissColorPanel(ownedBy: appState)
            // 文档样式面板绑定当前箔，箔窗关闭后一并收起。
            appDelegate.dismissDocumentStylePanel(ownedBy: appState)
            appDelegate.removeWindowController(self)
        }
    }

    func scheduleWindowFrameSave() {
        pendingFrameSave?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isLiveResizing,
                  !self.appState.isFullScreen,
                  !self.isTransitioningFullScreen,
                  let window = self.window else { return }
            self.appState.windowFrame = window.frameDescriptor
        }
        pendingFrameSave = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    var isScalableImage: Bool {
        let state = appState.readingState
        return state.usesImagePresentation && state.imageURL != nil && !state.isQuickLookDocument
            && !state.isPDFDocument && !state.isExternalMediaDocument && !state.isCamera
    }

    private var imageScaleBeforeFullScreen: Double?

    private var isImageMode: Bool {
        appState.readingState.usesImagePresentation
    }

    /// 音频始终锁定封面/卡片比例；无边框图片与视频拖拽时同样整体等比缩放。
    private func constrainedContentAspectSize() -> NSSize? {
        if appState.readingState.isAudioDocument {
            if let contentSize = currentContentSize(), contentSize.width > 0, contentSize.height > 0 {
                return contentSize
            }
            // 封面尚未读到时，拖拽先按当前窗口比例锁住，避免再次自由拉扁。
            guard isLiveResizing else { return nil }
            let size = window?.frame.size ?? .zero
            return (size.width > 0 && size.height > 0) ? size : nil
        }
        guard isImageMode, !appState.showBorder, let contentSize = currentContentSize(),
              contentSize.width > 0, contentSize.height > 0 else {
            return nil
        }
        return contentSize
    }

    /// 用户拖入替换封面时带上新图尺寸：已有窗口则保持显示面积、只改比例。
    private func applyAudioCoverPresentationSize(_ size: NSSize, preserveDisplayArea: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        if preserveDisplayArea, currentMediaSize != nil,
           !isLiveResizing, !isRestoringFrame, !pendingSavedFrameRestore,
           !appState.isFullScreen, !isTransitioningFullScreen {
            currentMediaSize = size
            applyImageListSuccessorLayout(imageSize: size, animated: true)
            return
        }
        applyMediaPresentationSize(size, animated: true)
    }

    /// 把已读取的媒体尺寸套到当前窗口：恢复历史时保留已保存大小，新打开则按初始规则适配。
    /// 音乐列表内切曲（含 Hi-Fi 扩展切歌、同目录封面授权后补读）与图片列表切图一致，
    /// 保持上一首的显示面积，按新封面比例缩放。
    private func applyMediaPresentationSize(_ size: NSSize, animated: Bool) {
        let hadPreviousMediaSize = currentMediaSize != nil
        currentMediaSize = size
        guard !isLiveResizing else { return }
        if isRestoringFrame {
            return
        }
        if pendingSavedFrameRestore {
            pendingSavedFrameRestore = false
            restoreSavedMediaFrameIfNeeded(contentSize: size)
            return
        }
        if hadPreviousMediaSize, appState.readingState.isAudioDocument, !appState.readingState.isVideoDocument {
            applyImageListSuccessorLayout(imageSize: size, animated: animated)
            return
        }
        initializeImageLayout(imageSize: size, animated: animated)
    }

    /// 从历史 `frameDescriptor` 恢复窗口框。
    ///
    /// 不能只调用 `setFrame(from:)`：它会把描述符交给 AppKit 的窗口框 + 内容尺寸约束通道——按窗口
    /// 当时的 `contentMinSize`/`contentMaxSize` 夹取尺寸（从空白箔载入历史时这些约束仍来自空白视图），
    /// 并向 `windowWillResize` 回传非有限尺寸。因此先让原生恢复算出屏幕位置，再用不受内容约束的
    /// `setFrame(_:display:)` 显式落回保存的宽高；位置沿用原生结果的顶部与左右边，
    /// 并夹到窗口最小尺寸与当前屏幕内。
    /// 两次 setFrame 都会触发 windowDidResize，窗口框保存带 0.2s 去抖，不会额外落盘。
    private func applyRestoredWindowFrame(from descriptor: String) {
        guard let window else { return }
        let savedRect = NSWindow.frameRect(fromDescriptor: descriptor)
        isApplyingRestoredFrame = true
        restoringFrameSize = savedRect?.size
        defer {
            isApplyingRestoredFrame = false
            restoringFrameSize = nil
        }

        window.setFrame(from: descriptor)
        guard let savedRect else { return }

        var target = window.frame
        let minSize = minimumWindowSize()
        target.size = NSSize(
            width: max(savedRect.size.width, minSize.width),
            height: max(savedRect.size.height, minSize.height)
        )
        // 顶部沿用原生恢复的位置，避免描述符里的屏幕坐标系与当前屏幕不一致时窗口跑出屏幕。
        target.origin.y = window.frame.maxY - target.height

        guard let screen = targetScreen(for: target) else {
            window.setFrame(target, display: true)
            return
        }
        window.setFrame(window.constrainFrameRect(target, to: screen), display: true)
    }

    /// 恢复窗口框时用于约束的屏幕：优先包含目标框顶部左角的屏幕，其次窗口当前屏幕与主屏。
    private func targetScreen(for frame: NSRect) -> NSScreen? {
        let topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        return NSScreen.screens.first { $0.frame.contains(topLeft) }
            ?? window?.screen
            ?? NSScreen.main
    }

    /// 历史窗口框已经 setFrame 之后，仅在比例明显不对时按已保存尺寸就近校正。
    private func correctRestoredContentWindowAspect() {
        if appState.readingState.isCamera {
            if let size = currentContentSize() {
                pendingSavedFrameRestore = false
                if !appState.showBorder { restoreSavedMediaFrameIfNeeded(contentSize: size) }
            }
            return
        }
        if appState.readingState.isExternalMediaDocument {
            // 媒体展示尺寸异步读取，等尺寸到达后由 applyMediaPresentationSize 完成校正。
            if let size = currentMediaSize {
                pendingSavedFrameRestore = false
                restoreSavedMediaFrameIfNeeded(contentSize: size)
            }
            return
        }
        if appState.readingState.isPPTXDocument {
            pendingSavedFrameRestore = false
            if !appState.showBorder, let size = currentContentSize() {
                restoreSavedMediaFrameIfNeeded(contentSize: size)
            }
            return
        }
        // 文本、网页、PDF 与空白箔没有内容尺寸校正，恢复到此结束；残留标记会让后续拖入的图片
        // 被误判成“仍在恢复历史窗口框”而跳过自动布局。
        pendingSavedFrameRestore = false
        guard isImageMode, !appState.readingState.isPDFDocument, let url = appState.readingState.imageURL,
              let size = imageContentSize(at: url) else { return }
        restoreSavedMediaFrameIfNeeded(contentSize: size)
    }

    /// 保留已保存窗口大小；仅当宽高比与画面/封面差得太多时，沿更接近的一边改比例。
    private func restoreSavedMediaFrameIfNeeded(contentSize: NSSize) {
        guard let window = window else { return }
        let currentSize = window.frame.size
        let targetSize = Self.sizeMatchingContentAspect(current: currentSize, content: contentSize)
        guard abs(targetSize.width - currentSize.width) > 0.5 || abs(targetSize.height - currentSize.height) > 0.5 else { return }
        setWindowSize(targetSize, keepWidth: false, animated: false)
    }

    /// 已保存尺寸比例足够接近内容时原样返回；否则改成内容比例，并选择偏离当前宽高更小的一侧。
    static func sizeMatchingContentAspect(current: NSSize, content: NSSize) -> NSSize {
        guard content.width > 0, content.height > 0, current.width > 0, current.height > 0 else {
            return current
        }
        let contentRatio = content.width / content.height
        let currentRatio = current.width / current.height
        if abs(currentRatio - contentRatio) / contentRatio <= 0.02 {
            return current
        }
        let keepWidth = NSSize(width: current.width, height: current.width / contentRatio)
        let keepHeight = NSSize(width: current.height * contentRatio, height: current.height)
        let widthDelta = abs(keepWidth.height - current.height)
        let heightDelta = abs(keepHeight.width - current.width)
        return widthDelta <= heightDelta ? keepWidth : keepHeight
    }

    /// 等比缩放，避免分别夹紧宽高把封面比例拉扁。
    private func clampedSizePreservingAspect(_ size: NSSize, minSize: NSSize, maxSize: NSSize?) -> NSSize {
        var width = size.width
        var height = size.height
        if !width.isFinite || width < 1 { width = minSize.width }
        if !height.isFinite || height < 1 { height = minSize.height }

        if let maxSize, maxSize.width > 0, maxSize.height > 0, width > 0, height > 0 {
            let scale = min(1, maxSize.width / width, maxSize.height / height)
            if scale < 1 {
                width *= scale
                height *= scale
            }
        }

        if width < minSize.width || height < minSize.height, width > 0, height > 0 {
            let scale = max(minSize.width / width, minSize.height / height)
            width *= scale
            height *= scale
        } else {
            width = max(minSize.width, width)
            height = max(minSize.height, height)
        }
        let result = sanitizedWindowSize(NSSize(width: width, height: height), fallback: minSize)
        // 极端比例下最小边长可能再次撑破上限；屏幕上限优先，并保留内容比例。
        return maxSize.map { FloatingWindow.sizeFittingVisibleScreen(result, visibleSize: $0) } ?? result
    }

    private func minimumWindowLength(showBorderOverride: Bool? = nil) -> CGFloat {
        if appState.agentReadOnly { return 80 }
        // 四张 60 点历史缩略图、三处 12 点间距及两侧 16 点留白。
        if appState.isBlank { return 4 * 60 + 3 * 12 + 2 * 16 }
        let showBorder = showBorderOverride ?? appState.showBorder
        let usesCompactMinimum = (isImageMode && !showBorder) || appState.readingState.isAudioDocument
        return usesCompactMinimum ? 80 : 150
    }

    /// 音视频额外限制最小宽度，保证播放控件单行可完整显示。
    private func minimumWindowSize(showBorderOverride: Bool? = nil) -> NSSize {
        let length = minimumWindowLength(showBorderOverride: showBorderOverride)
        let width = appState.readingState.isExternalMediaDocument
            ? max(length, MediaPlaybackBarMetrics.minimumWindowWidth)
            : (appState.readingState.isPPTXDocument ? max(length, PPTXModeView.minimumWindowWidth) : length)
        return NSSize(width: width, height: length)
    }

    private func applyWindowSizeLimits() {
        guard let window = window else { return }
        let minSize = minimumWindowSize()
        window.minSize = minSize
        if window.frame.width + 0.5 < minSize.width || window.frame.height + 0.5 < minSize.height {
            setWindowSize(window.frame.size, keepWidth: false, animated: false)
        }
    }

    /// 滤掉 0 / NaN / Inf，避免无边框窗口在 AppKit 计算脏区时崩溃。
    private func sanitizedWindowSize(_ size: NSSize, fallback: NSSize) -> NSSize {
        var result = size
        if !result.width.isFinite || result.width < 1 {
            result.width = fallback.width.isFinite && fallback.width >= 1 ? fallback.width : 80
        }
        if !result.height.isFinite || result.height < 1 {
            result.height = fallback.height.isFinite && fallback.height >= 1 ? fallback.height : 80
        }
        return result
    }

    public func moveWindow(to position: WindowPosition) {
        guard let window = window else { return }
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = screen else { return }

        let screenFrame = screen.visibleFrame
        let windowSize = window.frame.size

        var targetX: CGFloat = window.frame.origin.x
        var targetY: CGFloat = window.frame.origin.y

        switch position {
        case .topLeft:
            targetX = screenFrame.minX
            targetY = screenFrame.maxY - windowSize.height
        case .top:
            targetX = screenFrame.minX + (screenFrame.width - windowSize.width) / 2.0
            targetY = screenFrame.maxY - windowSize.height
        case .topRight:
            targetX = screenFrame.maxX - windowSize.width
            targetY = screenFrame.maxY - windowSize.height
        case .left:
            targetX = screenFrame.minX
            targetY = screenFrame.minY + (screenFrame.height - windowSize.height) / 2.0
        case .center:
            targetX = screenFrame.minX + (screenFrame.width - windowSize.width) / 2.0
            targetY = screenFrame.minY + (screenFrame.height - windowSize.height) / 2.0
        case .right:
            targetX = screenFrame.maxX - windowSize.width
            targetY = screenFrame.minY + (screenFrame.height - windowSize.height) / 2.0
        case .bottomLeft:
            targetX = screenFrame.minX
            targetY = screenFrame.minY
        case .bottom:
            targetX = screenFrame.minX + (screenFrame.width - windowSize.width) / 2.0
            targetY = screenFrame.minY
        case .bottomRight:
            targetX = screenFrame.maxX - windowSize.width
            targetY = screenFrame.minY
        }

        let targetFrame = NSRect(x: targetX, y: targetY, width: windowSize.width, height: windowSize.height)
        window.setFrame(targetFrame, display: true, animate: true)
        scheduleWindowFrameSave()
    }

    public func moveToNextScreen() {
        guard let window = window else { return }
        let screens = NSScreen.screens
        guard screens.count > 1 else { return }

        let currentScreen = window.screen ?? NSScreen.main ?? screens[0]
        guard let currentIndex = screens.firstIndex(of: currentScreen) else { return }

        let nextIndex = (currentIndex + 1) % screens.count
        let targetScreen = screens[nextIndex]

        let currentVisible = currentScreen.visibleFrame
        let targetVisible = targetScreen.visibleFrame
        let windowFrame = window.frame

        let relX = (windowFrame.minX - currentVisible.minX) / max(1.0, currentVisible.width)
        let relY = (windowFrame.minY - currentVisible.minY) / max(1.0, currentVisible.height)

        let newWidth = min(windowFrame.width, targetVisible.width)
        let newHeight = min(windowFrame.height, targetVisible.height)

        var newX = targetVisible.minX + relX * targetVisible.width
        var newY = targetVisible.minY + relY * targetVisible.height

        newX = max(targetVisible.minX, min(newX, targetVisible.maxX - newWidth))
        newY = max(targetVisible.minY, min(newY, targetVisible.maxY - newHeight))

        let targetFrame = NSRect(x: newX, y: newY, width: newWidth, height: newHeight)
        window.setFrame(targetFrame, display: true, animate: true)
        scheduleWindowFrameSave()
    }
}

public enum WindowPosition {
    case topLeft
    case top
    case topRight
    case left
    case center
    case right
    case bottomLeft
    case bottom
    case bottomRight
}
