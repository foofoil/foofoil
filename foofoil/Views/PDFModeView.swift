//
//  PDFModeView.swift
//  foofoil
//

import SwiftUI
import PDFKit
import Combine

/// 采用系统 PDFKit 渲染 PDF，以保留多页文档的翻页能力。
struct PDFModeView: NSViewRepresentable {
    @ObservedObject var appState: AppState
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(appState: appState)
    }

    func makeNSView(context: Context) -> PDFView {
        let pdfView = FoofoilPDFView()
        pdfView.autoScales = false
        Self.applyDisplayMode(to: pdfView, showBorder: appState.showBorder)
        pdfView.document = PDFDocument(url: url)
        pdfView.scaleFactor = CGFloat(appState.imageScale)
        context.coordinator.defaultBackgroundColor = pdfView.backgroundColor
        applyBackgroundColor(to: pdfView, defaultColor: context.coordinator.defaultBackgroundColor)
        pdfView.contextMenuProvider = { [weak coordinator = context.coordinator] in
            coordinator?.makeContextMenu()
        }
        context.coordinator.pdfView = pdfView
        context.coordinator.loadedURL = url
        context.coordinator.installNavigator()
        context.coordinator.restoreReadingPosition()
        context.coordinator.postCurrentPageSize()
        return pdfView
    }

    /// 有框阅读使用 PDFKit 连续布局；切换边框时保留当前页和页内位置。
    static func applyDisplayMode(to view: PDFView, showBorder: Bool) {
        let mode: PDFDisplayMode = showBorder ? .singlePageContinuous : .singlePage
        guard view.displayMode != mode || view.displayDirection != .vertical else { return }
        let destination = view.currentDestination
        view.displayMode = mode
        view.displayDirection = .vertical
        view.displaysPageBreaks = showBorder
        if let destination { view.go(to: destination) }
    }

    static func displayedPageSize(_ page: PDFPage, box: PDFDisplayBox) -> NSSize {
        let size = page.bounds(for: box).size
        let rotation = ((page.rotation % 360) + 360) % 360
        return rotation == 90 || rotation == 270
            ? NSSize(width: size.height, height: size.width) : size
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        Self.applyDisplayMode(to: pdfView, showBorder: appState.showBorder)
        if context.coordinator.loadedURL != url {
            context.coordinator.loadedURL = url
            pdfView.document = PDFDocument(url: url)
            context.coordinator.installNavigator()
            context.coordinator.restoreReadingPosition()
            context.coordinator.postCurrentPageSize()
        }
        context.coordinator.isApplyingScale = true
        Self.applyScale(to: pdfView, scale: CGFloat(appState.imageScale),
                        autoFit: appState.isFullScreen && !appState.showBorder)
        context.coordinator.isApplyingScale = false
        applyBackgroundColor(to: pdfView, defaultColor: context.coordinator.defaultBackgroundColor)
    }

    static func applyScale(to view: PDFView, scale: CGFloat, autoFit: Bool) {
        // 有边框阅读保留用户倍率，窗口和全屏尺寸变化都不触发自动适配。
        view.autoScales = autoFit
        if !autoFit, abs(view.scaleFactor - scale) > 0.0001 {
            view.scaleFactor = scale
        }
    }

    private func applyBackgroundColor(to pdfView: PDFView, defaultColor: NSColor?) {
        if let hex = appState.contentBackgroundHex,
           let color = NSColor(hex: hex) {
            pdfView.backgroundColor = color
        } else if let defaultColor {
            // 重置时恢复 PDFKit 创建视图时的默认背景色。
            pdfView.backgroundColor = defaultColor
        }
    }

    final class Coordinator: NSObject {
        weak var pdfView: PDFView?
        var loadedURL: URL?
        var defaultBackgroundColor: NSColor?
        var isApplyingScale = false
        private let appState: AppState
        private var observers: [NSObjectProtocol] = []

        init(appState: AppState) {
            self.appState = appState
            super.init()
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: .shouldGoToPreviousPDFPage, object: nil, queue: .main) { [weak self] in self?.navigate($0, previous: true) },
                center.addObserver(forName: .shouldGoToNextPDFPage, object: nil, queue: .main) { [weak self] in self?.navigate($0, previous: false) },
                center.addObserver(forName: .shouldPromptForPDFPage, object: nil, queue: .main) { [weak self] in self?.promptForPage($0) },
                center.addObserver(forName: .PDFViewPageChanged, object: nil, queue: .main) { [weak self] in self?.handlePageChange($0) },
                center.addObserver(forName: .PDFViewScaleChanged, object: nil, queue: .main) { [weak self] in self?.handleScaleChange($0) },
                center.addObserver(forName: .shouldFitPDFToWindow, object: nil, queue: .main) { [weak self] in self?.beginFitToWindow($0) },
                center.addObserver(forName: .shouldApplyPDFScaleToWindow, object: nil, queue: .main) { [weak self] in self?.applyFitToWindow($0) }
            ]
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        private func isForCurrentDocument(_ notification: Notification) -> Bool {
            notification.userInfo?["id"] as? UUID == appState.id
        }

        private func navigate(_ notification: Notification, previous: Bool) {
            guard isForCurrentDocument(notification) else { return }
            if previous {
                pdfView?.goToPreviousPage(nil)
            } else {
                pdfView?.goToNextPage(nil)
            }
        }

        private func beginFitToWindow(_ notification: Notification) {
            guard isForCurrentDocument(notification),
                  let pdfView,
                  let currentPage = pdfView.currentPage,
                  !appState.showBorder else { return }
            NotificationCenter.default.post(
                name: .shouldMatchPDFWindowAspectRatio,
                object: nil,
                userInfo: ["id": appState.id, "size": PDFModeView.displayedPageSize(currentPage, box: pdfView.displayBox)]
            )
        }

        private func applyFitToWindow(_ notification: Notification) {
            guard isForCurrentDocument(notification),
                  let pdfView,
                  !appState.showBorder else { return }
            pdfView.autoScales = false
            let fittedScale = pdfView.scaleFactorForSizeToFit
            pdfView.scaleFactor = fittedScale
            appState.imageScale = Double(fittedScale)
        }

        func installNavigator() {
            guard let pdfView, let loadedURL else { return }
            DispatchQueue.main.async { [weak self, weak pdfView] in
                guard let self, let pdfView, self.loadedURL == loadedURL else { return }
                let navigator = PDFNavigator(view: pdfView, url: loadedURL)
                self.appState.pdfNavigator = navigator
                self.appState.activeNavigatorContributionID = pdfView.document?.outlineRoot == nil
                    ? PDFNavigator.pagesID : PDFNavigator.outlineID
            }
        }

        func restoreReadingPosition() {
            guard let pdfView, let document = pdfView.document,
                  let saved = appState.documentReadingPositions[appState.readingPositionKey("pdf")],
                  let index = saved.page, let page = document.page(at: min(max(0, index), document.pageCount - 1)) else { return }
            pdfView.go(to: PDFDestination(page: page, at: NSPoint(x: saved.x, y: saved.y)))
        }

        private func handlePageChange(_ notification: Notification) {
            guard notification.object as? PDFView === pdfView else { return }
            if let pdfView, let document = pdfView.document, let destination = pdfView.currentDestination, let page = destination.page {
                appState.noteReadingPosition(.init(x: max(0, destination.point.x), y: max(0, destination.point.y),
                    page: document.index(for: page)), key: appState.readingPositionKey("pdf"))
            }
            postCurrentPageSize()
            postPageIndicator()
        }

        private func handleScaleChange(_ notification: Notification) {
            guard let pdfView, notification.object as? PDFView === pdfView,
                  appState.showBorder, !pdfView.autoScales, !isApplyingScale else { return }
            let scale = Double(pdfView.scaleFactor)
            guard scale.isFinite, scale > 0, abs(appState.imageScale - scale) > 0.0001 else { return }
            // PDFKit 的捏合和原生缩放绕过应用的缩放命令；刷新视图前须保存其倍率。
            appState.imageScale = scale
        }

        func postCurrentPageSize() {
            guard let page = pdfView?.currentPage else { return }
            let pageSize = PDFModeView.displayedPageSize(page, box: pdfView?.displayBox ?? .cropBox)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                NotificationCenter.default.post(
                    name: .pdfPageSizeDidChange,
                    object: nil,
                    userInfo: ["id": self.appState.id, "size": pageSize]
                )
            }
        }

        private func postPageIndicator() {
            guard let pdfView,
                  let document = pdfView.document,
                  let currentPage = pdfView.currentPage else { return }
            let pageIndex = document.index(for: currentPage)
            guard pageIndex != NSNotFound else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.appState.objectWillChange.send()
                NotificationCenter.default.post(
                    name: .pdfPageDidChange,
                    object: nil,
                    userInfo: [
                        "id": self.appState.id,
                        "currentPage": pageIndex + 1,
                        "pageCount": document.pageCount
                    ]
                )
            }
        }

        func makeContextMenu() -> NSMenu? {
            let menu = NSMenu()

            let pinItem = NSMenuItem(
                title: NSLocalizedString("Toggle Pin (ContextMenu)", comment: ""),
                action: #selector(togglePinAction(_:)),
                keyEquivalent: "t"
            )
            pinItem.withSymbol("pin")
            pinItem.keyEquivalentModifierMask = [.command]
            pinItem.applyConfiguredShortcut("view.togglePin")
            pinItem.target = self
            pinItem.state = appState.isPinned ? .on : .off
            menu.addItem(pinItem)

            (pdfView?.window as? FloatingWindow)?.addMouseMoveMenuItem(to: menu)

            if !appState.isFullScreen {
                let borderItem = NSMenuItem(
                    title: NSLocalizedString("Border (ContextMenu)", comment: ""),
                    action: #selector(toggleBorderAction(_:)),
                    keyEquivalent: "b"
                )
                borderItem.withSymbol("rectangle")
                borderItem.keyEquivalentModifierMask = [.command]
                borderItem.applyConfiguredShortcut("view.toggleBorder")
                borderItem.target = self
                borderItem.state = appState.showBorder ? .on : .off
                menu.addItem(borderItem)
            }

            menu.addItem(NSMenuItem.separator())

            let previousPageItem = NSMenuItem(
                title: NSLocalizedString("Previous Page", comment: ""),
                action: #selector(previousPageAction(_:)),
                keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            )
            previousPageItem.withSymbol("chevron.left")
            previousPageItem.keyEquivalentModifierMask = []
            previousPageItem.applyConfiguredShortcut("go.previousPage")
            previousPageItem.target = self
            menu.addItem(previousPageItem)

            let nextPageItem = NSMenuItem(
                title: NSLocalizedString("Next Page", comment: ""),
                action: #selector(nextPageAction(_:)),
                keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!)
            )
            nextPageItem.withSymbol("chevron.right")
            nextPageItem.keyEquivalentModifierMask = []
            nextPageItem.applyConfiguredShortcut("go.nextPage")
            nextPageItem.target = self
            menu.addItem(nextPageItem)

            let goToPageItem = NSMenuItem(
                title: NSLocalizedString("Go to Page Menu Item", comment: ""),
                action: #selector(goToPageAction(_:)),
                keyEquivalent: "g"
            )
            goToPageItem.withSymbol("number.square")
            goToPageItem.keyEquivalentModifierMask = [.command]
            goToPageItem.applyConfiguredShortcut("go.goToPage")
            goToPageItem.target = self
            menu.addItem(goToPageItem)

            menu.addItem(NSMenuItem.separator())

            let copyItem = NSMenuItem(
                title: NSLocalizedString("Copy Image", comment: ""),
                action: #selector(copyAction(_:)),
                keyEquivalent: "c"
            )
            copyItem.withSymbol("photo.on.rectangle")
            copyItem.keyEquivalentModifierMask = [.command]
            copyItem.target = self
            menu.addItem(copyItem)

            let resetItem = NSMenuItem(
                title: NSLocalizedString("Reset to Blank Foil", comment: ""),
                action: #selector(resetAction(_:)),
                keyEquivalent: ""
            )
            resetItem.withSymbol("arrow.counterclockwise")
            resetItem.keyEquivalentModifierMask = []
            resetItem.applyConfiguredShortcut("file.reset")
            resetItem.target = self
            menu.addItem(resetItem)

            let closeItem = NSMenuItem(
                title: NSLocalizedString("Close (ContextMenu)", comment: ""),
                action: #selector(closeAction(_:)),
                keyEquivalent: "w"
            )
            closeItem.withSymbol("xmark.circle")
            closeItem.keyEquivalentModifierMask = [.command]
            closeItem.target = self
            menu.addItem(closeItem)

            menu.addItem(NSMenuItem.separator())

            // 与系统 ⌘H 一致：隐藏整个应用。
            let hideItem = NSMenuItem(
                title: NSLocalizedString("Hide", comment: ""),
                action: #selector(NSApplication.hide(_:)),
                keyEquivalent: "h"
            )
            hideItem.withSymbol("eye.slash")
            hideItem.keyEquivalentModifierMask = [.command]
            menu.addItem(hideItem)

            return menu
        }

        @objc private func togglePinAction(_ sender: Any?) {
            appState.togglePin()
        }

        @objc private func toggleBorderAction(_ sender: Any?) {
            guard !appState.isFullScreen else { return }
            appState.showBorder.toggle()
        }

        @objc private func previousPageAction(_ sender: Any?) {
            pdfView?.goToPreviousPage(nil)
        }

        @objc private func nextPageAction(_ sender: Any?) {
            pdfView?.goToNextPage(nil)
        }

        @objc private func goToPageAction(_ sender: Any?) {
            promptForPage(Notification(name: .shouldPromptForPDFPage, userInfo: ["id": appState.id]))
        }

        @objc private func copyAction(_ sender: Any?) {
            pdfView?.copyCurrentPageToPasteboard()
        }

        @objc private func resetAction(_ sender: Any?) {
            appState.resetContent()
        }

        @objc private func closeAction(_ sender: Any?) {
            NotificationCenter.default.post(
                name: .shouldCloseWindow,
                object: nil,
                userInfo: ["id": appState.id]
            )
        }

        private func promptForPage(_ notification: Notification) {
            guard isForCurrentDocument(notification),
                  let pdfView,
                  let document = pdfView.document else { return }

            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Go to Page", comment: "")
            alert.informativeText = String(format: NSLocalizedString("Enter a page number between 1 and %ld.", comment: ""), document.pageCount)
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            field.placeholderString = "1"
            let currentPageIndex = pdfView.currentPage.map(document.index(for:)) ?? 0
            field.stringValue = "\(currentPageIndex + 1)"
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: NSLocalizedString("Go", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

            guard alert.runModal() == .alertFirstButtonReturn,
                  let pageNumber = Int(field.stringValue),
                  (1...document.pageCount).contains(pageNumber),
                  let page = document.page(at: pageNumber - 1) else { return }
            pdfView.go(to: page)
        }
    }
}

private final class FoofoilPDFView: PDFView {
    var contextMenuProvider: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }

    override func copy(_ sender: Any?) {
        if let selection = currentSelection,
           let text = selection.string,
           !text.isEmpty {
            super.copy(sender)
        } else {
            copyCurrentPageToPasteboard()
        }
    }
}

extension PDFView {
    func copyCurrentPageToPasteboard() {
        guard let page = currentPage else { return }
        let pageBounds = page.bounds(for: .mediaBox)
        let scale = scaleFactor
        let rotation = page.rotation
        let isRotated = (rotation == 90 || rotation == 270)
        let width = isRotated ? pageBounds.height : pageBounds.width
        let height = isRotated ? pageBounds.width : pageBounds.height
        
        let backingScale = window?.backingScaleFactor ?? 1.0
        let targetSize = NSSize(width: width * scale * backingScale, height: height * scale * backingScale)
        let image = page.thumbnail(of: targetSize, for: .mediaBox)
        
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.writeObjects([image]) {
            if let window = self.window,
               let controller = window.windowController as? FloatingWindowController {
                NotificationCenter.default.post(
                    name: Notification.Name("flashWindow_\(controller.appState.id.uuidString)"),
                    object: nil
                )
            }
        }
    }
}
