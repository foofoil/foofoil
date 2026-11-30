import AppKit
import SwiftUI
import Combine

final class HistorySearchPanel: NSPanel {
    weak var searchModel: HistorySearchViewModel?
    var dismissSearch: (() -> Void)?
    var pasteContent: (() -> Bool)?
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if Self.isSearchPaste(event), (firstResponder as? NSTextView)?.isEditable == true,
           pasteContent?() == true { return }
        guard let model = searchModel,
              Self.handleSearchKey(event, model: model, dismiss: { self.dismissSearch?() }) else {
            super.sendEvent(event)
            return
        }
    }

    static func shouldOpenPastedContent(_ pasteboard: NSPasteboard) -> Bool {
        let fileOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if !(pasteboard.readObjects(forClasses: [NSURL.self], options: fileOptions) ?? []).isEmpty { return true }
        if NSImage(pasteboard: pasteboard) != nil { return true }
        guard let text = pasteboard.string(forType: .string) else { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 100 || trimmed.rangeOfCharacter(from: .newlines) != nil
    }

    static func isSearchPaste(_ event: NSEvent) -> Bool {
        event.type == .keyDown && !event.isARepeat
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "v"
            && (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    /// 两种搜索入口共用按键路由，并保留输入法组合输入。
    static func handleSearchKey(_ event: NSEvent, model: HistorySearchViewModel, preservesIncognitoShortcut: Bool = false, dismiss: () -> Void) -> Bool {
        guard event.type == .keyDown else { return false }
        // 空箔的无痕切换先交回窗口，避免 ⌥Esc 被当作清空查询。
        if preservesIncognitoShortcut, KeyboardShortcutStore.shared.matches(event, identifier: "file.toggleIncognito") {
            return false
        }
        let hasMarkedText = (event.window?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        if hasMarkedText { return false }
        if event.keyCode == 53 { dismiss(); return true }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "w" { dismiss(); return true }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isControlOnly = modifiers.contains(.control) && !modifiers.contains(.command) && !modifiers.contains(.option)
        let keyChar = event.charactersIgnoringModifiers?.lowercased()
        let isDown = event.keyCode == 125 || (isControlOnly && (keyChar == "n" || (model.isInlineOpeningScope && keyChar == "f") || event.keyCode == 45))
        let isUp = event.keyCode == 126 || (isControlOnly && (keyChar == "p" || (model.isInlineOpeningScope && keyChar == "b") || event.keyCode == 35))
        if model.isPickingScope {
            if event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 48 {
                model.selectHighlightedScope()
                return true
            }
            if isDown {
                model.moveScopeSelection(by: 1)
                return true
            }
            if isUp {
                model.moveScopeSelection(by: -1)
                return true
            }
        }
        if event.keyCode == 51 && model.query.isEmpty && model.activeScope != nil {
            model.clearActiveScope()
            return true
        }
        if model.isInlineOpeningScope && (event.keyCode == 123 || event.keyCode == 124) {
            model.moveSelection(by: event.keyCode == 123 ? -1 : 1)
            return true
        }
        if isDown { model.moveSelection(by: 1); return true }
        if isUp { model.moveSelection(by: -1); return true }
        if (event.keyCode == 36 || event.keyCode == 76) && !hasMarkedText { model.openSelected(); return true }
        return false
    }
}

@MainActor
final class HistorySearchWindowController: ObservableObject {
    let window: NSWindow?
    private var windowDelegate: HistorySearchWindowDelegate?
    private let embedded: Bool
    private var keyMonitor: Any?
    private var focusCancellable: AnyCancellable?
    static let shared = HistorySearchWindowController()
    let model = HistorySearchViewModel()
    private(set) var openingIsIncognito = false
    private var openingTarget: AppState?
    private var sizeCancellable: AnyCancellable?
    private var isResizeScheduled = false
    private var isOpeningFile = false
    private var openingTask: Task<Void, Never>?

    init(embedded: Bool = false) {
        self.embedded = embedded
        let panel = embedded ? nil : HistorySearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 74),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        if let panel {
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.hidesOnDeactivate = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isMovableByWindowBackground = true
            panel.searchModel = model
            panel.contentViewController = NSHostingController(rootView: HistorySearchView(model: model))
        }
        window = panel
        if let panel {
            let delegate = HistorySearchWindowDelegate(owner: self)
            windowDelegate = delegate
            panel.delegate = delegate
        }
        panel?.dismissSearch = { [weak self] in self?.dismiss() }
        panel?.pasteContent = { [weak self] in self?.openPastedContent() == true }
        model.enableFileSearch = { [weak self] in self?.enableFileSearch() }
        model.openMusicLink = { [weak self] url in (NSApp.delegate as? AppDelegate)?.openAppleMusicLink(url, isIncognito: self?.openingIsIncognito == true) }
        model.openMusic = { [weak self] item in (NSApp.delegate as? AppDelegate)?.openAppleMusic(item, isIncognito: self?.openingIsIncognito == true) }
        model.enableMusicSearch = { [weak self] in
            guard let self, SettingsStore.shared.appleMusicLibraryEnabled else { return }
            self.isOpeningFile = true
            self.model.stop()
            Task { [weak self] in
                await AppleMusicLibrary.shared.authorize()
                guard let self else { return }
                self.isOpeningFile = false
                if !AppleMusicLibrary.shared.isAuthorized {
                    self.model.openError = NSLocalizedString("Music Authorization Denied", comment: "")
                    AppleMusicLibraryWindowController.shared.show()
                    self.dismiss()
                } else { self.restoreSearch() }
            }
        }
        model.openFile = { [weak self] url in self?.openFile(url) }
        model.openClipboardEntry = { [weak self] entry in
            guard let self, let delegate = NSApp.delegate as? AppDelegate else { return }
            if delegate.openClipboardSearchEntry(entry, isIncognito: self.openingIsIncognito) { self.dismiss() }
            else { self.model.openError = NSLocalizedString("Clipboard History Open Failed", comment: "") }
        }
        model.openResult = { [weak self] id in
            (NSApp.delegate as? AppDelegate)?.openSearchResultInNewWindow(id: id, isIncognito: self?.openingIsIncognito == true, target: self?.openingTarget)
        }
        model.openCommand = { [weak self] scope in
            guard let self, let delegate = NSApp.delegate as? AppDelegate else { return }
            let isIncognito = self.openingIsIncognito
            let target = self.openingTarget
            self.dismiss()
            if scope == .clipboard {
                if let target, let controller = delegate.windowControllers.first(where: { $0.appState === target }) {
                    delegate.activateWindow(controller)
                }
                _ = delegate.openClipboardContentInNewWindow(isIncognito: isIncognito)
            } else if scope == .terminal {
                delegate.openTerminal(isIncognito: isIncognito)
            } else if scope == .camera {
                delegate.openCamera(isIncognito: isIncognito)
            }
        }
        model.openCamera = { [weak self] in
            (NSApp.delegate as? AppDelegate)?.openCamera(isIncognito: self?.openingIsIncognito == true)
        }
        model.openWebURL = { [weak self] url in
            guard let self, let delegate = NSApp.delegate as? AppDelegate else { return }
            if let target = self.openingTarget ?? (self.openingIsIncognito ? AppState(isIncognito: true) : nil) {
                delegate.openWebURL(url, into: target)
                self.dismiss()
            } else { delegate.openWebURLInPreferredWindow(url) }
        }
        sizeCancellable = model.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            if self?.embedded == false { self?.scheduleResizeToFit() }
        }
    }


    /// 空箔沿用面板的模型与打开流程，搜索文字不进入正文或历史。
    func beginEmbeddedSearch(target: AppState) {
        configureOpening(isIncognito: target.isIncognito, target: target)
        model.canMaintainInputFocus = { [weak target] in
            guard let target, target.isBlank,
                  let window = NSApp.keyWindow as? FloatingWindow,
                  (window.windowController as? FloatingWindowController)?.appState === target,
                  window.attachedSheet == nil else { return false }
            return true
        }
        model.reset()
        focusCancellable = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak target] notification in
                guard let target, target.isBlank,
                      let window = notification.object as? FloatingWindow,
                      (window.windowController as? FloatingWindowController)?.appState === target,
                      window.attachedSheet == nil else { return }
                self?.model.focusInput()
            }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self, weak target] event in
            guard let self, let target, target.isBlank,
                  let window = event.window as? FloatingWindow,
                  (window.windowController as? FloatingWindowController)?.appState === target,
                  window.isKeyWindow, window.attachedSheet == nil else { return event }
            if event.type == .leftMouseUp {
                DispatchQueue.main.async { [weak self, weak target, weak window] in
                    guard target?.isBlank == true, window?.isKeyWindow == true,
                          window?.attachedSheet == nil else { return }
                    self?.model.focusInput()
                }
                return event
            }
            guard (window.firstResponder as? NSTextView)?.isEditable == true else { return event }
            if HistorySearchPanel.isSearchPaste(event), self.openPastedContent() { return nil }
            if event.modifierFlags.contains(.command) { return event }
            return HistorySearchPanel.handleSearchKey(event, model: self.model, preservesIncognitoShortcut: true, dismiss: {
                self.model.reset()
            }) ? nil : event
        }
    }

    private func openPastedContent() -> Bool {
        guard HistorySearchPanel.shouldOpenPastedContent(.general),
              let delegate = NSApp.delegate as? AppDelegate else { return false }
        if let target = openingTarget,
           let controller = delegate.windowControllers.first(where: { $0.appState === target }) {
            delegate.activateWindow(controller)
        }
        guard delegate.openClipboardContentInNewWindow(isIncognito: openingIsIncognito) else { return false }
        dismiss()
        return true
    }

    func endEmbeddedSearch() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        focusCancellable = nil
        model.canMaintainInputFocus = { false }
        openingTarget = nil
        dismiss()
    }

    func show(isIncognito: Bool = false, target: AppState? = nil) {
        configureOpening(isIncognito: isIncognito, target: target)
        show(mode: .history)
    }

    func showURLInput(target: AppState? = nil) {
        configureOpening(isIncognito: target?.isIncognito == true, target: target)
        show(mode: .history, scope: .url)
    }

    // 模式在入口处固定，文件授权面板与异步搜索不会改变本次打开的隐私属性。
    func configureOpening(isIncognito: Bool, target: AppState? = nil) {
        openingIsIncognito = isIncognito
        openingTarget = target?.isIncognito == isIncognito ? target : nil
        model.opensIncognito = isIncognito
    }

    private func show(mode: HistorySearchMode, initialQuery: String? = nil, scope: SearchScope? = nil) {
        HistoryManager.shared.checkFileReferences()
        guard let panel = window else { return }

        let activeWindow: NSWindow? = {
            if let key = NSApp.keyWindow, key !== panel {
                return key
            }
            let delegate = NSApplication.shared.delegate as? AppDelegate
            return delegate?.windowControllers.first(where: { $0.window?.isKeyWindow == true })?.window
                ?? delegate?.windowControllers.first(where: { $0.window?.isVisible == true })?.window
        }()

        if SettingsStore.shared.appleMusicLibraryEnabled { AppleMusicLibrary.shared.refreshAuthorization() }
        model.reset(mode: mode, initialQuery: initialQuery)
        if let scope { model.selectScope(scope) }
        NSApp.activate(ignoringOtherApps: true)

        let screen = activeWindow?.screen
            ?? NSApp.keyWindow?.screen
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main

        let panelWidth = panel.frame.width
        let panelHeight = panel.frame.height

        var originX: CGFloat
        var originY: CGFloat

        if let activeWindow {
            let activeFrame = activeWindow.frame
            originX = activeFrame.midX - panelWidth / 2
            let activeMidY = activeFrame.midY
            let offset = activeFrame.height * 0.18
            originY = activeMidY + offset - panelHeight / 2
        } else if let visible = screen?.visibleFrame {
            originX = visible.midX - panelWidth / 2
            originY = visible.maxY - panelHeight - visible.height * 0.18
        } else {
            originX = 100
            originY = 100
        }

        if let visible = screen?.visibleFrame {
            let minX = visible.minX
            let maxX = max(minX, visible.maxX - panelWidth)
            let minY = visible.minY
            let maxY = max(minY, visible.maxY - panelHeight)

            originX = min(max(originX, minX), maxX)
            originY = min(max(originY, minY), maxY)
        }

        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
        panel.makeKeyAndOrderFront(nil)
        resizeToFit()
    }

    func dismiss() {
        openingTask?.cancel()
        if embedded, openingTarget?.isBlank == true {
            model.reset()
            return
        }
        model.stop()
        // 搜索面板是单例；关闭后释放来源箔，避免额外保留无痕会话。
        openingTarget = nil
        openingIsIncognito = false
        model.opensIncognito = false
        window?.orderOut(nil)
    }

    /// 索引命中不等于文件授权；只在真正打开时尝试读取，失败再由系统面板授予访问。
    private func openFile(_ url: URL) {
        guard !isOpeningFile else { return }
        isOpeningFile = true
        model.stop()
        openingTask = Task { [self] in
            let result = await SpotlightFileOpener.fileAccess(url)
            guard !Task.isCancelled else { isOpeningFile = false; return }
            switch result {
            case .readable:
                acceptFile(url)
                isOpeningFile = false
            case .needsPermission:
                requestFileAccess(for: url)
            case .notDownloaded, .unavailable:
                restoreSearch()
                model.openError = NSLocalizedString(result == .notDownloaded ? "Search File Not Downloaded" : "Search File Open Failed", comment: "")
                isOpeningFile = false
            }
        }
    }

    /// 缺少权限时用系统面板补授权：选择其他文件时按实际选择处理，取消则恢复搜索面板。
    private func requestFileAccess(for url: URL) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        picker.directoryURL = url.deletingLastPathComponent()
        picker.nameFieldStringValue = url.lastPathComponent
        picker.message = NSLocalizedString("Search File Access Message", comment: "")
        picker.begin { [weak self] response in
            guard let self else { return }
            if response == .OK, let selected = picker.url {
                self.acceptFile(selected)
            } else {
                self.restoreSearch()
            }
            self.isOpeningFile = false
        }
    }

    private func acceptFile(_ url: URL) {
        guard SpotlightFileOpener.openInFoil(url, isIncognito: openingIsIncognito, target: openingTarget) else {
            restoreSearch()
            model.openError = NSLocalizedString("Search File Open Failed", comment: "")
            return
        }
        dismiss()
    }

    /// 开启后立即查询；受保护文件的访问仍由系统隐私控制决定。
    private func enableFileSearch() {
        LocalFileSearchSettings.shared.isEnabled = true
        model.resume()
    }

    private func restoreSearch() {
        NSApp.activate(ignoringOtherApps: true)
        if !embedded { window?.makeKeyAndOrderFront(nil) }
        model.resume()
    }

    private func resizeToFit() {
        guard let panel = window, let contentView = panel.contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        let height = min(650, max(74, contentView.fittingSize.height))
        var frame = panel.frame
        let top = frame.maxY
        frame.size = NSSize(width: 620, height: height)
        frame.origin.y = top - height

        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            let minX = visible.minX
            let maxX = max(minX, visible.maxX - frame.width)
            let minY = visible.minY
            let maxY = max(minY, visible.maxY - frame.height)

            frame.origin.x = min(max(frame.origin.x, minX), maxX)
            frame.origin.y = min(max(frame.origin.y, minY), maxY)
        }

        guard abs(panel.frame.height - frame.height) > 0.5 || panel.frame != frame else { return }
        panel.setFrame(frame, display: true, animate: false)
    }

    /// 合并同一轮状态更新产生的多次布局请求，避免搜索框获得焦点时连续调整窗口位置。
    private func scheduleResizeToFit() {
        guard !isResizeScheduled else { return }
        isResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isResizeScheduled = false
            self.resizeToFit()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard window?.attachedSheet == nil else { return }
        // 系统授权面板接管焦点时保留待打开操作，其余隐藏路径正常取消查询。
        if isOpeningFile { model.stop(); window?.orderOut(nil) }
        else { dismiss() }
    }
}

/// AppKit 只持有轻量代理；搜索模型由 Swift 对象释放，避免 Objective-C 析构跨越 actor 生命周期。
@MainActor
private final class HistorySearchWindowDelegate: NSObject, NSWindowDelegate {
    weak var owner: HistorySearchWindowController?

    init(owner: HistorySearchWindowController) {
        self.owner = owner
    }

    func windowDidResignKey(_ notification: Notification) {
        owner?.windowDidResignKey(notification)
    }
}
