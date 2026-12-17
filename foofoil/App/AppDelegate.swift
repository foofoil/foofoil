//  AppDelegate.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import OSLog
import SwiftUI
import UniformTypeIdentifiers
import Combine
import WebKit
import FoofoilExtensionKit


public class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var agentTerminal = AgentTerminal(delegate: self)
    lazy var applicationControl = ApplicationControlService(delegate: self)
    var controlSocket: AgentSocketServer?
    func startControlSocketIfNeeded() {
        guard controlSocket == nil else { return }
        controlSocket = try? AgentSocketServer { [weak self] request, reply in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.agentTerminal.receive(request, delivered: []) { reply($0) }
            }
        }
    }
    var agentEnvelopeCount = 0
    public var windowControllers: [FloatingWindowController] = []
    var historyMenu: NSMenu?
    var editMenu: NSMenu?
    var fileMenu: NSMenu?
    var goMenu: NSMenu?
    var goMenuItem: NSMenuItem?
    var viewMenu: NSMenu?
    var extensionMenu: NSMenu?
    var extensionMenuItem: NSMenuItem?
    var windowMenu: NSMenu?
    var appleMusicLinkTask: Task<Void, Never>?
    var didOpenFiles = false
    private var didFinishStartup = false
    private var pendingBackgroundShortcuts: [BackgroundShortcutAction] = []
    private var isTerminating = false
    var isShuttingDown: Bool { isTerminating }
    /// hide: 漏掉的箔窗，在 didHide 里补 orderOut，unhide 时再还原。
    private var windowsLeftVisibleAfterHide: [NSWindow] = []

    public override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(updateAppleMusicAvailability), name: .appleMusicSearchDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleFileOpenFeedback(_:)), name: .fileOpenFeedback, object: nil)
    }

    /// 活跃窗口解析入口：正常运行取系统 key window；测试可注入固定窗口，避免依赖应用激活状态。
    var activeWindowProvider: () -> NSWindow? = { NSApplication.shared.keyWindow }

    /// 非激活面板可能让 AppKit 误以为应用已在前台，直接向系统请求进程激活。
    var requestApplicationActivation: () -> Void = { NSRunningApplication.current.activate() }

    // 获取当前活跃（Key）窗口对应的 AppState
    var activeWindowController: FloatingWindowController? {
        guard let keyWindow = activeWindowProvider() else { return nil }
        return windowControllers.first { $0.owns(keyWindow) }
    }

    var activeAppState: AppState? {
        return activeWindowController?.appState
    }

    /// 当前活跃箔片是否为无痕箔；无活跃箔片（例如总览、搜索窗口或系统面板）时为 false。
    var isActiveFoilIncognito: Bool {
        activeWindowController?.appState.isIncognito == true
    }

    /// 自动接管仅限普通空箔；无痕空箔不是普通打开操作的候选目标。
    var availableBlankWindowController: FloatingWindowController? {
        blankWindowController(isIncognito: false)
    }

    func blankWindowController(isIncognito: Bool) -> FloatingWindowController? {
        // 明确的无痕打开始终创建新箔，不自动占用任何现有空箔。
        guard !isIncognito else { return nil }
        if let activeWindowController, isBlank(activeWindowController.appState),
           !activeWindowController.appState.isIncognito { return activeWindowController }
        return windowControllers.first { isBlank($0.appState) && !$0.appState.isIncognito }
    }

    func isBlank(_ appState: AppState) -> Bool {
        appState.terminalConfiguration == nil && appState.archiveSession == nil && !appState.isFileOpenFeedback && appState.appleMusicReference == nil && !appState.isCamera && appState.imageURL == nil
            && appState.webURL == nil
            && appState.textURL == nil
            && appState.extensionSession == nil
            && appState.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func activateWindow(_ controller: FloatingWindowController) {
        guard let window = controller.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // 非激活总览拿到键盘焦点时 NSApp.isActive 也会为真，需确认进程确实在前台。
        if NSApp.isActive && NSRunningApplication.current.isActive {
            window.makeKeyAndOrderFront(nil)
        } else {
            // 先指定要接收焦点的箔片，避免应用激活时把上次的主窗口也带到前面。
            window.orderFrontRegardless()
            window.makeKey()
            window.makeMain()
            requestApplicationActivation()
        }
    }

    /// 有箔片处于原生全屏时，其余箔片退出 all-spaces 常驻，避免浮在全屏箔的 Space 上方；
    /// 全屏结束后恢复常驻。窗口增删与箔片进出全屏时都会调用。
    func syncFoilSpaceJoining() {
        windowControllers.forEach { $0.updateSpaceJoiningBehavior() }
    }

    // 处理文件关联打开事件 (右键 "打开方式" 或者双击文件)
    // 始终新建箔片打开，避免替换当前箔片正在查看的内容。
    public func application(_ sender: NSApplication, openFiles filenames: [String]) {
        didOpenFiles = true
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        ShareDiagnostics.logger.notice("File receive: \(urls.count, privacy: .public) files, staged=\(urls.contains(where: ShareStaging.isStaged), privacy: .public)")
        if urls.contains(where: ShareStaging.isStaged) {
            Task { @MainActor [weak self] in
                do {
                    for isIncognito in [false, true] {
                        let batch = urls.filter { ShareStaging.isIncognito($0) == isIncognito }
                        guard !batch.isEmpty else { continue }
                        let imported = try await Task.detached { try SharedFileImport.persist(batch, isIncognito: isIncognito) }.value
                        ShareDiagnostics.logger.notice("Import complete: \(imported.count, privacy: .public) files, incognito=\(isIncognito, privacy: .public)")
                        self?.openFilesInNewFoil(imported, isIncognito: isIncognito)
                    }
                } catch {
                    ShareDiagnostics.logger.error("Import failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                    let alert = NSAlert()
                    alert.messageText = NSLocalizedString("Share Import Failed", comment: "")
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        } else { openFilesInNewFoil(urls) }
    }

    /// 先建好新箔片作为目标，再走拖放管线：多文件分组时首个分组落入该箔片，
    /// 其余分组各自另开箔片，避免直接传 nil 目标时多出一扇空箔。
    func openFilesInNewFoil(_ urls: [URL], isIncognito: Bool = false) {
        let state = AppState(isIncognito: isIncognito)
        let remaining = state.filterFileOpenFailures(urls)
        ShareDiagnostics.logger.notice("File open: \(remaining.count, privacy: .public) of \(urls.count, privacy: .public) accepted, incognito=\(isIncognito, privacy: .public)")
        guard !remaining.isEmpty else { return }
        state.closesEmptyWindowAfterFileOpenFailure = true
        let controller = showNewWindow(with: state)
        openDroppedFiles(remaining, into: state, feedbackBatchID: state.fileOpenFeedbackBatchID)
        // 没有可打开的文件时收回空白箔；目录扫描与音视频可播性判定是异步的，
        // 完成前状态为空但不能关，等在途打开结束后再判定，避免关掉在途内容或留下空箔。
        closeFoilIfStillBlank(controller, for: state)
    }

    func closeFoilIfStillBlank(_ controller: FloatingWindowController, for state: AppState) {
        guard state.pendingContentOpenCount == 0 else {
            // 订阅随窗口释放，首个完成通知后自动取消，避免闭包捕获后再修改观察令牌。
            controller.pendingBlankCloseCancellable = NotificationCenter.default
                .publisher(for: .contentOpenDidSettle, object: state)
                .first()
                .sink { [weak self, weak controller, weak state] _ in
                    guard let self, let controller, let state else { return }
                    controller.pendingBlankCloseCancellable = nil
                    self.closeFoilIfStillBlank(controller, for: state)
                }
            return
        }
        // 目录扫描在途时保持现状：与既有行为一致，扫描结果自行决定是否呈现内容。
        guard state.activeDirectoryDropScan == nil, isBlank(state) else { return }
        controller.close()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 安装应用后的首次启动补齐通用 Skill；文件检查与写入不阻塞窗口启动。
        Task.detached(priority: .utility) {
            do {
                if let code = try AgentIntegration().initializeDefaultSharedSkill() {
                    NSLog("foofoil default Skill installation: %@", code)
                }
            } catch { NSLog("foofoil default Skill installation failed: %@", String(describing: error)) }
        }

        startControlSocketIfNeeded()
        // 活跃窗口切换时立即同步 PDF 专用菜单，避免等待用户打开任意菜单后才更新。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyWindowChanged),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyWindowChanged),
            name: NSWindow.didResignKeyNotification,
            object: nil
        )

        // 注册截屏新窗口通知
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCreateNewFoofoilFromImage(_:)),
            name: .createNewFoofoilFromImage,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOpenGroupedFiles(_:)),
            name: .openGroupedFiles,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardShortcutsDidChange),
            name: .keyboardShortcutsDidChange,
            object: nil
        )

        // 注册后系统可立即投递服务请求，因此先完成打开流程依赖的通知注册。
        NSApp.servicesProvider = self

        let launchedByHelper = CommandLine.arguments.contains(BackgroundShortcutLaunch.argument)
        let launchedForShortcut = launchedByHelper || !pendingBackgroundShortcuts.isEmpty

        // 1. 启动时，如果尚未通过打开文件创建过窗口，且当前窗口列表为空，按启动行为偏好处理
        if !didOpenFiles && windowControllers.isEmpty {
            switch SettingsStore.shared.startupBehavior {
            case .newWindow where !launchedForShortcut:
                let state = AppState()
                let controller = FloatingWindowController(appState: state)
                addWindowController(controller)
                controller.showWindow(nil)
            case .restoreWindows:
                let savedConfigs = SettingsStore.shared.lastOpenWindowConfigs.filter { SettingsStore.shared.appleMusicLibraryEnabled || $0.appleMusicReference == nil }
                if !savedConfigs.isEmpty {
                    for var config in savedConfigs {
                        // 崩溃前的周期输出快照可能比上次退出保存的窗口配置更新。
                        if config.terminalConfiguration != nil,
                           let latest = HistoryRepository.shared.config(id: config.id) {
                            config.terminalScrollback = latest.terminalScrollback
                            config.terminalHistory = latest.terminalHistory
                        }
                        if SettingsStore.shared.automaticallyRemoveMissingHistory, config.resolvingFileReferences().missing {
                            HistoryManager.shared.removeFromHistory(config, preservingLegacyBody: true)
                            continue
                        }
                        let state = AppState()
                        guard state.loadConfig(config) else { continue }
                        let controller = FloatingWindowController(appState: state)
                        if config.windowFrame == nil { controller.window?.center() }
                        addWindowController(controller)
                        controller.showWindow(nil)
                    }
                } else if !launchedForShortcut {
                    let state = AppState()
                    let controller = FloatingWindowController(appState: state)
                    addWindowController(controller)
                    controller.showWindow(nil)
                }
            case .newWindow, .nothing:
                break
            }
        }

        // 2. 动态创建 macOS 菜单项 (延时到主线程下一个循环，确保在 SwiftUI 初始化菜单之后执行)
        // 全局热键 ⌃⇧⎋ 在启动时注册，浮箔未激活时也能唤起“浮箔总览”。
        let backgroundHelper = launchedByHelper ? nil : BackgroundGlobalShortcuts.stopOnLaunch()
        FoilExposeController.shared.installGlobalHotKey(afterStopping: backgroundHelper)
        DispatchQueue.main.async {
            self.setupMainMenu()
            self.updateHistoryMenu()
            self.didFinishStartup = true
            let actions = self.pendingBackgroundShortcuts
            self.pendingBackgroundShortcuts.removeAll()
            for action in actions { self.performBackgroundShortcut(action) }
            if ExtensionProductPolicy.exposesUserManagement, SettingsStore.shared.extensionAutoCheckUpdates {
                Task {
                    await ExtensionHost.shared.manager.refreshCatalog()
                }
            }
        }
    }

    func performBackgroundShortcut(_ action: BackgroundShortcutAction) {
        guard !isShuttingDown else { return }
        guard didFinishStartup else {
            pendingBackgroundShortcuts.append(action)
            return
        }

        switch action {
        case .overview:
            FoilExposeController.shared.show()
        case .clipboard:
            FoilExposeController.shared.openClipboard()
        case .incognitoClipboard:
            FoilExposeController.shared.openClipboard(isIncognito: true)
        case .history(let id):
            guard HistoryRepository.shared.globalShortcuts()?.contains(where: { $0.id == id }) == true else { return }
            HistoryGlobalShortcuts.shared.summon(id: id)
        }
    }

    /// 无痕箔仅活在本次运行中，不参与退出时的窗口恢复快照。
    var restorableWindowConfigs: [WindowConfig] {
        windowControllers.filter { !$0.appState.isFileOpenFeedback && !$0.appState.isIncognito && !$0.appState.isArchivePreview && $0.appState.archiveSession?.hasTemporarySource != true && !HistoryRepository.shared.wasDeleted($0.appState.id) }.map { $0.appState.toConfig() }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        if windowControllers.contains(where: { $0.appState.terminalSession?.needsCloseConfirmation == true }),
           !TerminalSession.confirmTermination() { return .terminateCancel }
        isTerminating = true
        // 保存当前活跃窗口配置，用于下次启动恢复
        for controller in windowControllers { controller.appState.persistManagedTextIfNeeded(createIfNeeded: true) }
        ContentCache.shared.flushBodyWrites()
        let activeConfigs = restorableWindowConfigs
        SettingsStore.shared.lastOpenWindowConfigs = activeConfigs

        // 即使启动偏好不恢复窗口，直接重开媒体也应取得退出时的进度。
        HistoryManager.shared.flushPendingListSaves(finalMediaConfigs: activeConfigs)
        ContentCache.shared.flushBodyWrites()
        // 进程退出只会自动归还 hog，不会恢复采样率；先停 PCM 引擎，再等待扩展恢复设备。
        AppleMusicPlaybackController.stopIfActive()
        AudioPlaybackController.stopAllOutputsForTermination()
        let terminalClosures = windowControllers.compactMap { controller in
            controller.appState.persistTerminalThumbnailForHistory()
            return controller.appState.terminalSession?.stop()
        }
        Task { @MainActor in
            for task in terminalClosures { await task.value }
            await ExtensionHost.shared.shutdownAndWait()
            await BackgroundGlobalShortcuts.startAfterQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) { controlSocket?.stop() }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 最后一个窗口关闭后，不要退出应用，保持无窗口活动状态
        return false
    }

    /// hide: 不会收起 canHide ivar 为 false 的子窗口；音频箔的 hover 监听还可能在隐藏后把箔再 orderFront 回来。
    public func applicationWillHide(_ notification: Notification) {
        for controller in windowControllers {
            controller.prepareForApplicationHide()
        }
    }

    public func applicationDidHide(_ notification: Notification) {
        windowsLeftVisibleAfterHide = NSApp.windows.filter { $0.isVisible && !$0.isMiniaturized }
        for window in windowsLeftVisibleAfterHide {
            window.orderOut(nil)
        }
    }

    public func applicationDidUnhide(_ notification: Notification) {
        let extra = windowsLeftVisibleAfterHide
        windowsLeftVisibleAfterHide.removeAll()
        for window in extra where !window.isVisible && !window.isMiniaturized {
            window.orderFront(nil)
        }
        for controller in windowControllers {
            controller.restoreAfterApplicationUnhide()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 已最小化的箔仍是打开的窗口，Dock 可用系统行为恢复。
        if !flag && !windowControllers.contains(where: { $0.window?.isMiniaturized == true }) {
            newWindowAction()
        }
        return true
    }

    public func removeWindowController(_ controller: FloatingWindowController) {
        guard let index = windowControllers.firstIndex(where: { $0 === controller }) else { return }
        ContentCache.shared.retire(controller.appState.cachedContentPaths)
        controller.contentModeCancellables.removeAll()
        windowControllers.remove(at: index)
        ContentCache.shared.protect(Set(windowControllers.map { $0.appState.id }), paths: Set(windowControllers.flatMap { $0.appState.cachedContentPaths }))
        syncFoilSpaceJoining()
    }

    /// 取色面板是应用级单例：记录它当前服务的那扇箔，关闭该箔时一并收起，避免取色落到其他窗口。
    weak var colorPanelOwner: AppState?

    /// 收起属于该箔的文档样式面板；面板不属于它时不动。
    func dismissDocumentStylePanel(ownedBy appState: AppState) {
        DocumentStylePanelController.shared.dismiss(ownedBy: appState)
        SubtitleStylePanelController.shared.dismiss(ownedBy: appState)
    }

    /// 收起属于该箔的取色面板；面板不属于它时不动（可能正被另一扇箔使用）。
    func dismissColorPanel(ownedBy appState: AppState) {
        guard colorPanelOwner === appState else { return }
        colorPanelOwner = nil
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.accessoryView = nil
        panel.close()
    }

    func addWindowController(_ controller: FloatingWindowController) {
        windowControllers.append(controller)
        ContentCache.shared.protect(Set(windowControllers.map { $0.appState.id }), paths: Set(windowControllers.flatMap { $0.appState.cachedContentPaths }))
        syncFoilSpaceJoining()

        // 内容在当前窗口内切换时（例如通过“打开”或拖放）也立即更新 PDF 专用菜单。
        controller.appState.$imageURL
            .sink { [weak self, weak controller] _ in
                guard let self, let controller, self.activeWindowController === controller else { return }
                self.updateGoMenuVisibility()
                self.updateExtractTextMenuItem()
                self.updateExtractImageSubjectMenuItem()
            }
            .store(in: &controller.contentModeCancellables)

        controller.appState.$fileList
            .sink { [weak self, weak controller] _ in
                guard let self, let controller, self.activeWindowController === controller else { return }
                self.updateGoMenuVisibility()
                self.updateExtractTextMenuItem()
                self.updateExtractImageSubjectMenuItem()
            }
            .store(in: &controller.contentModeCancellables)

        controller.appState.$extensionSession
            .sink { [weak self, weak controller] _ in
                guard let self, let controller, self.activeWindowController === controller else { return }
                self.updateExtensionMenuVisibility()
                self.updateExtractTextMenuItem()
                self.updateExtractImageSubjectMenuItem()
            }
            .store(in: &controller.contentModeCancellables)

        // 只读正文与可编辑文本的切换决定上下键归属（滚动或切项），需同步“前往”菜单键位。
        Publishers.Merge(controller.appState.$textURL.map { _ in () }, controller.appState.$isMarkdownPreview.map { _ in () })
            .sink { [weak self, weak controller] _ in
                DispatchQueue.main.async {
                    guard let self, let controller, self.activeWindowController === controller else { return }
                    self.updateGoMenuVisibility()
                }
            }
            .store(in: &controller.contentModeCancellables)

        // MusicKit 队列异步投影完成后刷新通用导航快捷键；@Published 发出时状态尚未提交。
        controller.appState.$builtInNavigatorContributions
            .sink { [weak self, weak controller] _ in
                DispatchQueue.main.async {
                    guard let self, let controller, self.activeWindowController === controller else { return }
                    self.updateGoMenuVisibility()
                }
            }
            .store(in: &controller.contentModeCancellables)

        // PPT 目录在后台读取完后才可翻页，提交页列表后再同步图片共用的“前往”菜单。
        controller.appState.pptxNavigationController.$slides
            .sink { [weak self, weak controller] _ in
                DispatchQueue.main.async {
                    guard let self, let controller, self.activeWindowController === controller else { return }
                    self.updateGoMenuVisibility()
                }
            }
            .store(in: &controller.contentModeCancellables)

        // 主体检测要等图片载入后才有结论：结论落地时刷新菜单项的可用性与键位。
        controller.appState.$hasExtractableImageSubject
            .sink { [weak self, weak controller] _ in
                guard let self, let controller, self.activeWindowController === controller else { return }
                self.updateExtractImageSubjectMenuItem()
            }
            .store(in: &controller.contentModeCancellables)

        // 文字检测同样在图片载入后才出结论：结论落地时刷新"提取文字"的可用性与键位。
        controller.appState.$hasExtractableImageText
            .sink { [weak self, weak controller] _ in
                guard let self, let controller, self.activeWindowController === controller else { return }
                self.updateExtractTextMenuItem()
            }
            .store(in: &controller.contentModeCancellables)
    }

    @objc func handleKeyWindowChanged(_ notification: Notification) {
        // 交由下一轮事件循环执行，确保 AppKit 已更新 keyWindow。
        DispatchQueue.main.async { [weak self] in
            self?.updateGoMenuVisibility()
            self?.updateExtensionMenuVisibility()
            self?.updateExtractTextMenuItem()
            self?.updateExtractImageSubjectMenuItem()
        }
    }
}
