//  AppDelegate+MenuSetup.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import SwiftUI
import UniformTypeIdentifiers
import Combine
import WebKit
import FoofoilExtensionKit


extension AppDelegate {
    // MARK: - Dock Menu

    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let dockMenu = NSMenu()

        // 使用当前窗口列表，保留已最小化且仍可恢复的箔片。
        for controller in windowControllers where controller.window != nil {
            let config = controller.appState.toConfig()
            let title = config.historyMenuDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let item = NSMenuItem(
                title: title.isEmpty ? NSLocalizedString("Untitled Note", comment: "") : title,
                action: #selector(activateDockFoilAction(_:)),
                keyEquivalent: ""
            )
            if controller.appState.isIncognito {
                item.withImage(IncognitoFoilIcon.menuImage)
            } else {
                item.withSymbol(config.historyMenuSymbolName)
            }
            item.representedObject = controller
            item.target = self
            dockMenu.addItem(item)
        }

        if dockMenu.numberOfItems > 0 {
            dockMenu.addItem(NSMenuItem.separator())
        }

        let overviewItem = NSMenuItem(title: NSLocalizedString("Foil Overview", comment: ""), action: #selector(showAllFoilsAction), keyEquivalent: "")
        overviewItem.withSymbol("rectangle.grid.2x2")
        overviewItem.target = self
        dockMenu.addItem(overviewItem)

        let newFoilItem = NSMenuItem(title: NSLocalizedString("New foofoil", comment: ""), action: #selector(newWindowAction), keyEquivalent: "")
        newFoilItem.withSymbol("plus.rectangle.on.rectangle")
        newFoilItem.target = self
        dockMenu.addItem(newFoilItem)

        let incognitoItem = NSMenuItem(title: NSLocalizedString("New Incognito Foil", comment: ""), action: #selector(newIncognitoWindowAction), keyEquivalent: "")
        incognitoItem.withImage(IncognitoFoilIcon.menuImage)
        incognitoItem.target = self
        dockMenu.addItem(incognitoItem)

        return dockMenu
    }

    @objc func activateDockFoilAction(_ sender: NSMenuItem) {
        guard let controller = sender.representedObject as? FloatingWindowController,
              windowControllers.contains(where: { $0 === controller }) else { return }
        activateWindow(controller)
    }

    // MARK: - Menu Bar Setup

    @objc func restoreMenuItemImages(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if notification.name == NSMenu.didBeginTrackingNotification {
            menu.restoreItemImageVisibility()
        } else if let index = notification.userInfo?["NSMenuItemIndex"] as? Int {
            menu.restoreItemImageVisibility(at: index)
        }
    }

    func installMenuImageVisibilityObservers() {
        // 除首次展开外，也覆盖 SwiftUI 在跟踪期间插入、替换或延迟设置图标的菜单项。
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(restoreMenuItemImages(_:)), name: name, object: nil)
        }
    }

    @objc func showAboutPanel(_ sender: Any?) {
        guard let source = Bundle.main.object(forInfoDictionaryKey: "FoofoilBuildSource") as? String,
              !source.isEmpty,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            NSApp.orderFrontStandardAboutPanel(sender)
            return
        }
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: "\(version) (\(source))"])
    }

    func setupMainMenu() {
        installMenuImageVisibilityObservers()
        let mainMenu = NSMenu()

        // 1. App 菜单
        let appMenu = NSMenu()
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "foofoil"
        appMenu.addItem(withTitle: String(format: NSLocalizedString("About %@", comment: ""), appName), action: #selector(showAboutPanel(_:)), keyEquivalent: "")
            .withSymbol("info.circle")
        appMenu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(
            title: NSLocalizedString("Settings...", comment: ""),
            action: #selector(showSettingsAction),
            keyEquivalent: ","
        )
        settingsItem.withSymbol("gearshape")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem.separator())

        let hideItem = NSMenuItem(
            title: String(format: NSLocalizedString("Hide %@", comment: ""), appName),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.target = NSApp
        hideItem.withSymbol("eye.slash")
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: NSLocalizedString("Hide Others", comment: ""),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.target = NSApp
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.withSymbol("eye.slash.fill")
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: NSLocalizedString("Show All", comment: ""),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAllItem.withSymbol("eye")
        appMenu.addItem(showAllItem)

        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: String(format: NSLocalizedString("Quit %@", comment: ""), appName), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            .withSymbol("power")

        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. File 菜单
        let fileMenu = NSMenu(title: NSLocalizedString("File", comment: ""))
        fileMenu.delegate = self
        self.fileMenu = fileMenu

        let newWindowItem = NSMenuItem(title: NSLocalizedString("New foofoil", comment: ""), action: #selector(newWindowAction), keyEquivalent: "n")
        newWindowItem.withSymbol("plus.rectangle.on.rectangle")
        newWindowItem.target = self
        fileMenu.addItem(newWindowItem)
        let privateItem = NSMenuItem(title: NSLocalizedString("New Incognito Foil", comment: ""), action: #selector(newIncognitoWindowAction), keyEquivalent: "n")
        privateItem.keyEquivalentModifierMask = [.command, .option]
        privateItem.representedObject = "file.newIncognito"
        privateItem.withImage(IncognitoFoilIcon.menuImage)
        privateItem.target = self
        fileMenu.addItem(privateItem)

        let toggleIncognitoItem = NSMenuItem(title: NSLocalizedString("Convert to Incognito Foil", comment: ""), action: #selector(toggleCurrentFoilIncognitoAction), keyEquivalent: "\u{1B}")
        toggleIncognitoItem.keyEquivalentModifierMask = [.option]
        toggleIncognitoItem.representedObject = "file.toggleIncognito"
        toggleIncognitoItem.withSymbol("arrow.left.arrow.right")
        toggleIncognitoItem.target = self
        fileMenu.addItem(toggleIncognitoItem)

        fileMenu.addItem(NSMenuItem.separator())

        let quickOpenItem = NSMenuItem(title: NSLocalizedString("Search History Menu Item", comment: ""), action: #selector(showHistorySearchAction), keyEquivalent: "p")
        quickOpenItem.withSymbol("bolt")
        quickOpenItem.representedObject = "history.search"
        quickOpenItem.target = self
        fileMenu.addItem(quickOpenItem)

        let openItem = NSMenuItem(title: NSLocalizedString("Open File...", comment: ""), action: #selector(openFileAction), keyEquivalent: "o")
        openItem.withSymbol("document")
        openItem.representedObject = "file.openFile"
        openItem.target = self
        fileMenu.addItem(openItem)

        let openDirectoryItem = NSMenuItem(title: NSLocalizedString("Open Directory...", comment: ""), action: #selector(openDirectoryAction), keyEquivalent: "o")
        openDirectoryItem.withSymbol("folder")
        openDirectoryItem.keyEquivalentModifierMask = [.command, .shift]
        openDirectoryItem.representedObject = "file.openDirectory"
        openDirectoryItem.target = self
        fileMenu.addItem(openDirectoryItem)

        let openWebURLItem = NSMenuItem(title: NSLocalizedString("Open URL Menu Item", comment: ""), action: #selector(openWebURLAction), keyEquivalent: "")
        openWebURLItem.withSymbol("link")
        openWebURLItem.representedObject = "file.openURL"
        openWebURLItem.target = self
        fileMenu.addItem(openWebURLItem)
        let terminalItem = NSMenuItem(title: NSLocalizedString("Open Terminal Menu Item", comment: ""), action: #selector(openTerminalAction), keyEquivalent: "")
        terminalItem.representedObject = "file.openTerminal"
        terminalItem.target = self
        terminalItem.withSymbol("terminal")
        fileMenu.addItem(terminalItem)
        let cameraItem = NSMenuItem(title: NSLocalizedString("Open Camera", comment: ""), action: #selector(openCameraAction), keyEquivalent: "")
        cameraItem.withSymbol("web.camera.fill")
        cameraItem.representedObject = "file.openCamera"
        cameraItem.target = self
        cameraItem.isHidden = !CameraCaptureController.isAvailable
        fileMenu.addItem(cameraItem)

        let musicItem = NSMenuItem(title: NSLocalizedString("Open Apple Music Library", comment: ""),
                                   action: #selector(openAppleMusicLibraryAction), keyEquivalent: "")
        musicItem.withSymbol("music.note.list")
        musicItem.target = self
        musicItem.isHidden = !SettingsStore.shared.appleMusicLibraryEnabled
        fileMenu.addItem(musicItem)

        let openClipboardContentItem = NSMenuItem(title: NSLocalizedString("Open Clipboard Content", comment: ""), action: #selector(openClipboardContentAction), keyEquivalent: "v")
        openClipboardContentItem.withSymbol("doc.on.clipboard")
        openClipboardContentItem.keyEquivalentModifierMask = [.command, .shift]
        openClipboardContentItem.representedObject = KeyboardShortcutCatalog.openClipboardContent.id
        openClipboardContentItem.target = self
        fileMenu.addItem(openClipboardContentItem)
        let privateClipboardItem = NSMenuItem(title: NSLocalizedString("Open Clipboard Incognito", comment: ""), action: #selector(openClipboardIncognitoAction), keyEquivalent: "v")
        privateClipboardItem.keyEquivalentModifierMask = [.command, .option]
        privateClipboardItem.allowsKeyEquivalentWhenHidden = true
        privateClipboardItem.representedObject = "file.openClipboardIncognito"
        privateClipboardItem.withImage(IncognitoFoilIcon.menuImage)
        privateClipboardItem.target = self
        fileMenu.addItem(privateClipboardItem)

        fileMenu.addItem(NSMenuItem.separator())

        let packageContentsItem = NSMenuItem(title: NSLocalizedString("Open Package Contents", comment: ""),
                                             action: #selector(openPackageContentsAction), keyEquivalent: "")
        packageContentsItem.withSymbol("archivebox")
        packageContentsItem.target = self
        fileMenu.addItem(packageContentsItem)

        let saveImageItem = NSMenuItem(title: NSLocalizedString("Save Content Image", comment: ""),
                                      action: #selector(saveContentImageAction), keyEquivalent: "s")
        saveImageItem.withSymbol("photo")
        saveImageItem.keyEquivalentModifierMask = [.command]
        saveImageItem.target = self
        fileMenu.addItem(saveImageItem)

        let saveAsItem = NSMenuItem(title: NSLocalizedString("Save As...", comment: ""), action: #selector(saveAsAction), keyEquivalent: "s")
        saveAsItem.withSymbol("square.and.arrow.down")
        saveAsItem.keyEquivalentModifierMask = [.command, .shift]
        saveAsItem.target = self
        fileMenu.addItem(saveAsItem)


        let openWithItem = NSMenuItem(title: NSLocalizedString("Open With", tableName: "OpenWith", comment: ""), action: nil, keyEquivalent: "")
        openWithItem.submenu = NSMenu(title: NSLocalizedString("Open With", tableName: "OpenWith", comment: ""))
        if let submenu = openWithItem.submenu { populateOpenWithMenu(submenu, url: nil) }
        openWithItem.withSymbol("arrow.up.forward.app")
        openWithItem.target = self
        fileMenu.addItem(openWithItem)

        let shareItem = NSMenuItem(title: NSLocalizedString("Share...", comment: ""), action: #selector(shareAction), keyEquivalent: "")
        shareItem.withSymbol("square.and.arrow.up")
        shareItem.representedObject = "file.share"
        shareItem.target = self
        fileMenu.addItem(shareItem)

        let openInDefaultBrowserItem = NSMenuItem(
            title: defaultBrowserInfo().itemTitle,
            action: #selector(openInDefaultBrowserAction),
            keyEquivalent: ""
        )
        openInDefaultBrowserItem.withSymbol("safari")
        openInDefaultBrowserItem.representedObject = "file.openInBrowser"
        openInDefaultBrowserItem.target = self
        fileMenu.addItem(openInDefaultBrowserItem)

        let copyWebURLItem = NSMenuItem(
            title: NSLocalizedString("Copy URL", comment: ""),
            action: #selector(copyWebURLAction),
            keyEquivalent: ""
        )
        copyWebURLItem.withSymbol("link")
        copyWebURLItem.representedObject = "file.copyURL"
        copyWebURLItem.target = self
        fileMenu.addItem(copyWebURLItem)

        fileMenu.addItem(NSMenuItem.separator())

        let informationItem = NSMenuItem(title: NSLocalizedString("Foil Information Menu", comment: ""), action: #selector(showFoilInformationAction), keyEquivalent: "")
        informationItem.withSymbol("info.circle")
        informationItem.representedObject = "file.showInformation"
        informationItem.target = self
        fileMenu.addItem(informationItem)

        let resetContentItem = NSMenuItem(title: NSLocalizedString("Reset to Blank Foil", comment: ""), action: #selector(resetContentAction), keyEquivalent: "")
        resetContentItem.withSymbol("arrow.counterclockwise")
        resetContentItem.keyEquivalentModifierMask = []
        resetContentItem.representedObject = "file.reset"
        resetContentItem.target = self
        fileMenu.addItem(resetContentItem)

        let closeWindowItem = NSMenuItem(title: NSLocalizedString("Close foofoil", comment: ""), action: #selector(closeWindowAction), keyEquivalent: "w")
        closeWindowItem.withSymbol("xmark.circle")
        closeWindowItem.target = self
        fileMenu.addItem(closeWindowItem)

        installIncognitoOpeningAlternates(in: fileMenu)

        let fileMenuItem = NSMenuItem(title: NSLocalizedString("File", comment: ""), action: nil, keyEquivalent: "")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // 2.5 Edit 菜单
        let editMenu = NSMenu(title: NSLocalizedString("Edit", comment: ""))
        editMenu.delegate = self
        self.editMenu = editMenu
        rebuildEditMenu(editMenu)

        let editMenuItem = NSMenuItem(title: NSLocalizedString("Edit", comment: ""), action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 3. Go 菜单（仅在查看 PDF 时显示）
        let goMenu = NSMenu(title: NSLocalizedString("Go", comment: ""))
        goMenu.delegate = self
        self.goMenu = goMenu

        for (title, action, identifier, tag) in [
            ("Previous Chapter", #selector(previousChapterAction), "go.previousChapter", GoMenuItemTag.chapterPrevious),
            ("Next Chapter", #selector(nextChapterAction), "go.nextChapter", GoMenuItemTag.chapterNext)
        ] {
            let item = NSMenuItem(title: NSLocalizedString(title, comment: ""), action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.representedObject = identifier
            goMenu.addItem(item)
        }

        let previousPageItem = NSMenuItem(
            title: NSLocalizedString("Previous Page", comment: ""),
            action: #selector(previousPDFPageAction),
            keyEquivalent: ""
        )
        previousPageItem.withSymbol("chevron.left")
        previousPageItem.tag = GoMenuItemTag.pdfPrevious
        previousPageItem.representedObject = "go.previousPage"
        previousPageItem.target = self
        goMenu.addItem(previousPageItem)

        let nextPageItem = NSMenuItem(
            title: NSLocalizedString("Next Page", comment: ""),
            action: #selector(nextPDFPageAction),
            keyEquivalent: ""
        )
        nextPageItem.withSymbol("chevron.right")
        nextPageItem.tag = GoMenuItemTag.pdfNext
        nextPageItem.representedObject = "go.nextPage"
        nextPageItem.target = self
        goMenu.addItem(nextPageItem)

        let previousItem = NSMenuItem(
            title: NSLocalizedString("Previous Item", comment: ""),
            action: #selector(previousFileListItemAction),
            keyEquivalent: ""
        )
        previousItem.withSymbol("chevron.left")
        previousItem.tag = GoMenuItemTag.fileListPrevious
        previousItem.representedObject = "go.previousItem"
        previousItem.target = self
        goMenu.addItem(previousItem)

        let nextItem = NSMenuItem(
            title: NSLocalizedString("Next Item", comment: ""),
            action: #selector(nextFileListItemAction),
            keyEquivalent: ""
        )
        nextItem.withSymbol("chevron.right")
        nextItem.tag = GoMenuItemTag.fileListNext
        nextItem.representedObject = "go.nextItem"
        nextItem.target = self
        goMenu.addItem(nextItem)

        func addFileListShortcut(
            title: String,
            action: Selector,
            keyEquivalent: String,
            modifiers: NSEvent.ModifierFlags
        ) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.keyEquivalentModifierMask = modifiers
            item.target = self
            item.isHidden = true
            item.tag = GoMenuItemTag.fileListExtra
            item.representedObject = keyEquivalent
            item.allowsKeyEquivalentWhenHidden = true
            goMenu.addItem(item)
        }
        addFileListShortcut(
            title: NSLocalizedString("Previous Item", comment: ""),
            action: #selector(previousFileListItemAction),
            keyEquivalent: "p",
            modifiers: [.control]
        )
        addFileListShortcut(
            title: NSLocalizedString("Next Item", comment: ""),
            action: #selector(nextFileListItemAction),
            keyEquivalent: "n",
            modifiers: [.control]
        )
        addFileListShortcut(
            title: NSLocalizedString("Previous Item", comment: ""),
            action: #selector(previousFileListItemAction),
            keyEquivalent: "b",
            modifiers: [.control]
        )
        addFileListShortcut(
            title: NSLocalizedString("Next Item", comment: ""),
            action: #selector(nextFileListItemAction),
            keyEquivalent: "f",
            modifiers: [.control]
        )

        goMenu.addItem(NSMenuItem.separator())
        let goToPageItem = NSMenuItem(title: NSLocalizedString("Go to Page Menu Item", comment: ""), action: #selector(goToPDFPageAction), keyEquivalent: "g")
        goToPageItem.withSymbol("number.square")
        goToPageItem.keyEquivalentModifierMask = [.command]
        goToPageItem.representedObject = "go.goToPage"
        goToPageItem.target = self
        goMenu.addItem(goToPageItem)

        let goMenuItem = NSMenuItem(title: NSLocalizedString("Go", comment: ""), action: nil, keyEquivalent: "")
        goMenuItem.submenu = goMenu
        self.goMenuItem = goMenuItem
        mainMenu.addItem(goMenuItem)

        // 4. View 菜单
        let viewMenu = NSMenu(title: NSLocalizedString("View", comment: ""))
        viewMenu.delegate = self
        self.viewMenu = viewMenu

        // 视图菜单键位同样由快捷键配置提供，这里只登记稳定标识；见 applyConfiguredKeyboardShortcuts()。
        let togglePinItem = NSMenuItem(title: NSLocalizedString("Toggle Pin", comment: ""), action: #selector(togglePinAction), keyEquivalent: "")
        togglePinItem.withSymbol("pin")
        togglePinItem.representedObject = "view.togglePin"
        togglePinItem.target = self
        viewMenu.addItem(togglePinItem)

        let toggleBorderItem = NSMenuItem(title: NSLocalizedString("Border", comment: ""), action: #selector(toggleShowBorderAction), keyEquivalent: "")
        toggleBorderItem.withSymbol("rectangle")
        toggleBorderItem.representedObject = "view.toggleBorder"
        toggleBorderItem.target = self
        viewMenu.addItem(toggleBorderItem)

        let slideshowItem = NSMenuItem(
            title: NSLocalizedString("Slideshow", comment: ""),
            action: #selector(toggleImageListSlideshowAction),
            keyEquivalent: ""
        )
        slideshowItem.withSymbol("play.rectangle")
        slideshowItem.representedObject = "view.slideshow"
        slideshowItem.target = self
        viewMenu.addItem(slideshowItem)

        let toggleFullScreenItem = NSMenuItem(
            title: NSLocalizedString("Enter Full Screen", comment: ""),
            action: #selector(toggleFullScreenAction),
            keyEquivalent: ""
        )
        toggleFullScreenItem.withSymbol("arrow.up.left.and.arrow.down.right")
        toggleFullScreenItem.representedObject = "view.toggleFullScreen"
        toggleFullScreenItem.target = self
        viewMenu.addItem(toggleFullScreenItem)
        viewMenu.addItem(NSMenuItem.separator())

        // 循环切换与三个缩进的单选模式位于同一级，和侧边栏右键菜单一致。
        let cycleNavigatorItem = NSMenuItem(
            title: NSLocalizedString("Cycle Navigator Visibility", comment: ""),
            action: #selector(toggleNavigatorPanelAction),
            keyEquivalent: ""
        )
        cycleNavigatorItem.withSymbol("sidebar.squares.leading")
        cycleNavigatorItem.representedObject = "view.toggleNavigator"
        cycleNavigatorItem.target = self
        viewMenu.addItem(cycleNavigatorItem)
        for mode in [NavigatorPanelVisibilityMode.always, .onHover, .hidden] {
            let modeItem = NSMenuItem(
                title: mode.localizedTitle,
                action: #selector(setNavigatorVisibilityModeAction(_:)),
                keyEquivalent: ""
            )
            modeItem.representedObject = mode.rawValue
            modeItem.target = self
            modeItem.indentationLevel = 1
            viewMenu.addItem(modeItem)
        }

        let moveNavigatorSideItem = NSMenuItem(
            title: NSLocalizedString("Move Navigator to Right Side", comment: ""),
            action: #selector(moveNavigatorToOppositeSideAction),
            keyEquivalent: ""
        )
        moveNavigatorSideItem.withSymbol("sidebar.right")
        moveNavigatorSideItem.representedObject = "view.moveNavigatorSide"
        moveNavigatorSideItem.target = self
        viewMenu.addItem(moveNavigatorSideItem)

        let reloadPageItem = NSMenuItem(title: NSLocalizedString("Reload Content", comment: ""), action: #selector(reloadPageAction), keyEquivalent: "")
        reloadPageItem.withSymbol("arrow.clockwise")
        reloadPageItem.representedObject = "view.reloadPage"
        reloadPageItem.target = self
        viewMenu.addItem(reloadPageItem)

        let terminalHistoryItem = NSMenuItem(title: NSLocalizedString("Hide Terminal History", comment: ""), action: #selector(toggleTerminalHistoryAction), keyEquivalent: "")
        terminalHistoryItem.withSymbol("clock.arrow.circlepath")
        terminalHistoryItem.target = self
        viewMenu.addItem(terminalHistoryItem)

        let clearTerminalItem = NSMenuItem(title: NSLocalizedString("Clear Terminal Content", comment: ""), action: #selector(clearTerminalContentAction), keyEquivalent: "")
        clearTerminalItem.withSymbol("clear")
        clearTerminalItem.representedObject = "terminal.clear"
        clearTerminalItem.target = self
        viewMenu.addItem(clearTerminalItem)

        // Capture Image Foofoil - 截取图片箔
        let captureImageFoofoilItem = NSMenuItem(
            title: NSLocalizedString("Capture Image foofoil", comment: ""),
            action: #selector(captureImageFoofoilAction),
            keyEquivalent: ""
        )
        captureImageFoofoilItem.withSymbol("camera.viewfinder")
        captureImageFoofoilItem.representedObject = "view.captureImage"
        captureImageFoofoilItem.target = self
        viewMenu.addItem(captureImageFoofoilItem)

        // Select Color - 选择颜色
        let selectColorItem = NSMenuItem(title: NSLocalizedString("Select Color", comment: ""), action: #selector(selectColorAction), keyEquivalent: "")
        selectColorItem.withSymbol("eyedropper")
        selectColorItem.representedObject = "view.selectColor"
        selectColorItem.target = self
        viewMenu.addItem(selectColorItem)

        viewMenu.addItem(NSMenuItem.separator())

        let zoomInItem = NSMenuItem(title: NSLocalizedString("Zoom In Content", comment: ""), action: #selector(zoomInAction), keyEquivalent: "")
        zoomInItem.withSymbol("plus.magnifyingglass")
        zoomInItem.representedObject = "view.zoomInContent"
        zoomInItem.target = self
        viewMenu.addItem(zoomInItem)

        let zoomOutItem = NSMenuItem(title: NSLocalizedString("Zoom Out Content", comment: ""), action: #selector(zoomOutAction), keyEquivalent: "")
        zoomOutItem.withSymbol("minus.magnifyingglass")
        zoomOutItem.representedObject = "view.zoomOutContent"
        zoomOutItem.target = self
        viewMenu.addItem(zoomOutItem)

        let actualSizeItem = NSMenuItem(title: NSLocalizedString("Actual Size", comment: ""), action: #selector(actualSizeAction), keyEquivalent: "")
        actualSizeItem.withSymbol("arrow.up.left.and.arrow.down.right")
        actualSizeItem.representedObject = "view.actualSize"
        actualSizeItem.target = self
        viewMenu.addItem(actualSizeItem)

        let fitWindowToImageItem = NSMenuItem(title: NSLocalizedString("Fit Window to Image", comment: ""), action: #selector(fitWindowToImageAction), keyEquivalent: "")
        fitWindowToImageItem.withSymbol("rectangle.inset.filled")
        fitWindowToImageItem.representedObject = "view.fitWindowToImage"
        fitWindowToImageItem.target = self
        viewMenu.addItem(fitWindowToImageItem)

        let fitImageToWidthItem = NSMenuItem(title: NSLocalizedString("Fit Image to Window Width", comment: ""), action: #selector(fitImageToWindowWidthAction), keyEquivalent: "")
        fitImageToWidthItem.withSymbol("arrow.left.and.right")
        fitImageToWidthItem.representedObject = "view.fitImageToWindowWidth"
        fitImageToWidthItem.target = self
        viewMenu.addItem(fitImageToWidthItem)

        // 增大/缩小箔使用 ⇧⌘+/-，避免 ⌘<（即 ⇧⌘,）与设置的 ⌘, 冲突。
        let zoomOutWindowItem = NSMenuItem(title: NSLocalizedString("Zoom Out Window", comment: ""), action: #selector(zoomOutWindowAction), keyEquivalent: "")
        zoomOutWindowItem.withSymbol("rectangle.compress.vertical")
        zoomOutWindowItem.representedObject = "view.zoomOutWindow"
        zoomOutWindowItem.target = self
        viewMenu.addItem(zoomOutWindowItem)

        let zoomInWindowItem = NSMenuItem(title: NSLocalizedString("Zoom In Window", comment: ""), action: #selector(zoomInWindowAction), keyEquivalent: "")
        zoomInWindowItem.withSymbol("rectangle.expand.vertical")
        zoomInWindowItem.representedObject = "view.zoomInWindow"
        zoomInWindowItem.target = self
        viewMenu.addItem(zoomInWindowItem)

        viewMenu.addItem(NSMenuItem.separator())

        // Document Style - 背景颜色、文字颜色、字体与间距（纯文本/Markdown/CSV/PDF/网页/电子书）
        let documentStyleItem = NSMenuItem(title: NSLocalizedString("Document Style", comment: ""), action: #selector(documentStyleAction), keyEquivalent: "i")
        documentStyleItem.keyEquivalentModifierMask = [.command]
        documentStyleItem.withSymbol("textformat")
        documentStyleItem.representedObject = "view.documentStyle"
        documentStyleItem.target = self
        viewMenu.addItem(documentStyleItem)

        // Show Line Numbers - 只读代码文件的行号开关，仅代码内容可见。
        let lineNumbersItem = NSMenuItem(
            title: NSLocalizedString("Show Line Numbers", comment: ""),
            action: #selector(toggleCodeLineNumbersAction),
            keyEquivalent: ""
        )
        lineNumbersItem.withSymbol("list.number")
        lineNumbersItem.target = self
        viewMenu.addItem(lineNumbersItem)

        let loadSubtitleItem = NSMenuItem(title: NSLocalizedString("Load Subtitle File", comment: ""),
                                          action: #selector(loadSubtitleFileAction), keyEquivalent: "")
        loadSubtitleItem.withSymbol("captions.bubble")
        loadSubtitleItem.target = self
        viewMenu.addItem(loadSubtitleItem)
        let showSubtitlesItem = NSMenuItem(title: NSLocalizedString("Show Subtitles", comment: ""),
                                           action: #selector(toggleSubtitlesAction), keyEquivalent: "")
        showSubtitlesItem.target = self
        viewMenu.addItem(showSubtitlesItem)

        // Increase Opacity - 快捷键 Command + Shift + ↑
        let increaseOpacityItem = NSMenuItem(title: NSLocalizedString("Increase Opacity", comment: ""), action: #selector(increaseOpacityAction), keyEquivalent: "")
        increaseOpacityItem.withSymbol("sun.max")
        increaseOpacityItem.representedObject = "view.increaseOpacity"
        increaseOpacityItem.target = self
        viewMenu.addItem(increaseOpacityItem)

        // Decrease Opacity - 快捷键 Command + Shift + ↓
        let decreaseOpacityItem = NSMenuItem(title: NSLocalizedString("Decrease Opacity", comment: ""), action: #selector(decreaseOpacityAction), keyEquivalent: "")
        decreaseOpacityItem.withSymbol("sun.min")
        decreaseOpacityItem.representedObject = "view.decreaseOpacity"
        decreaseOpacityItem.target = self
        viewMenu.addItem(decreaseOpacityItem)

        // Choose Opacity - 选择不透明度子菜单
        let chooseOpacitySubmenu = NSMenu(title: NSLocalizedString("Choose Opacity", comment: ""))
        for val in [1.0, 0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3] {
            let item = NSMenuItem(
                title: "\(Int(val * 100))%",
                action: #selector(chooseOpacityAction(_:)),
                keyEquivalent: ""
            )
            item.representedObject = val
            item.withSymbol("circle.lefthalf.filled")
            item.target = self
            chooseOpacitySubmenu.addItem(item)
        }

        let chooseOpacityItem = NSMenuItem(title: NSLocalizedString("Choose Opacity", comment: ""), action: nil, keyEquivalent: "")
        chooseOpacityItem.withSymbol("slider.horizontal.3")
        chooseOpacityItem.submenu = chooseOpacitySubmenu
        viewMenu.addItem(chooseOpacityItem)

        let viewMenuItem = NSMenuItem(title: NSLocalizedString("View", comment: ""), action: nil, keyEquivalent: "")
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // 扩展只能贡献值类型命令描述，原生菜单、路由、校验和快捷键归宿主所有。
        let extensionMenu = NSMenu(title: NSLocalizedString("Extension", comment: ""))
        extensionMenu.delegate = self
        self.extensionMenu = extensionMenu
        let extensionMenuItem = NSMenuItem(title: NSLocalizedString("Extension", comment: ""), action: nil, keyEquivalent: "")
        extensionMenuItem.submenu = extensionMenu
        self.extensionMenuItem = extensionMenuItem
        extensionMenuItem.isHidden = !ExtensionProductPolicy.exposesUserManagement
        mainMenu.addItem(extensionMenuItem)

        // 4.5 Window 菜单
        let windowMenu = NSMenu(title: NSLocalizedString("Window", comment: ""))
        self.windowMenu = windowMenu

        let showAllFoilsItem = NSMenuItem(
            title: NSLocalizedString("Foil Overview", comment: ""),
            action: #selector(showAllFoilsAction),
            keyEquivalent: ""
        )
        showAllFoilsItem.withSymbol("rectangle.grid.2x2")
        showAllFoilsItem.representedObject = "window.showAllFoils"
        showAllFoilsItem.target = self
        windowMenu.addItem(showAllFoilsItem)


        let minimizeItem = NSMenuItem(
            title: NSLocalizedString("Minimize", comment: ""),
            action: #selector(minimizeWindowAction),
            keyEquivalent: "m"
        )
        minimizeItem.target = self
        minimizeItem.withSymbol("minus.circle")
        windowMenu.addItem(minimizeItem)

        windowMenu.addItem(NSMenuItem.separator())

        // 键位统一由快捷键配置提供，这里只登记稳定标识；见 applyConfiguredKeyboardShortcuts()。
        let windowPositionItems: [(id: String, title: String, action: Selector, symbol: String)] = [
            ("window.moveTopLeft", NSLocalizedString("Top-Left", comment: ""), #selector(moveToTopLeftAction), "arrow.up.left"),
            ("window.moveTop", NSLocalizedString("Top", comment: ""), #selector(moveToTopAction), "arrow.up"),
            ("window.moveTopRight", NSLocalizedString("Top-Right", comment: ""), #selector(moveToTopRightAction), "arrow.up.right"),
            ("window.moveLeft", NSLocalizedString("Left", comment: ""), #selector(moveToLeftAction), "arrow.left"),
            ("window.moveCenter", NSLocalizedString("Center", comment: ""), #selector(moveToCenterAction), "scope"),
            ("window.moveRight", NSLocalizedString("Right", comment: ""), #selector(moveToRightAction), "arrow.right"),
            ("window.moveBottomLeft", NSLocalizedString("Bottom-Left", comment: ""), #selector(moveToBottomLeftAction), "arrow.down.left"),
            ("window.moveBottom", NSLocalizedString("Bottom", comment: ""), #selector(moveToBottomAction), "arrow.down"),
            ("window.moveBottomRight", NSLocalizedString("Bottom-Right", comment: ""), #selector(moveToBottomRightAction), "arrow.down.right")
        ]

        for itemInfo in windowPositionItems {
            let item = NSMenuItem(title: itemInfo.title, action: itemInfo.action, keyEquivalent: "")
            item.withSymbol(itemInfo.symbol)
            item.representedObject = itemInfo.id
            item.target = self
            windowMenu.addItem(item)
        }

        windowMenu.addItem(NSMenuItem.separator())

        let moveToNextScreenItem = NSMenuItem(
            title: NSLocalizedString("Move to Next Screen", comment: ""),
            action: #selector(moveToNextScreenAction),
            keyEquivalent: ""
        )
        moveToNextScreenItem.withSymbol("display.2")
        moveToNextScreenItem.representedObject = "window.moveToNextScreen"
        moveToNextScreenItem.target = self
        windowMenu.addItem(moveToNextScreenItem)

        applyConfiguredKeyboardShortcuts()

        let windowMenuItem = NSMenuItem(title: NSLocalizedString("Window", comment: ""), action: nil, keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // 5. History 菜单
        let historyMenuItem = NSMenuItem(title: NSLocalizedString("History", comment: ""), action: nil, keyEquivalent: "")
        let historyMenu = NSMenu(title: NSLocalizedString("History", comment: ""))
        historyMenuItem.submenu = historyMenu
        self.historyMenu = historyMenu
        historyMenu.delegate = self
        mainMenu.addItem(historyMenuItem)

        // 5. Help 菜单
        let helpMenu = NSMenu(title: NSLocalizedString("Help", comment: ""))
        let shortcutsOverviewItem = NSMenuItem(
            title: NSLocalizedString("Keyboard Shortcuts Overview", comment: ""),
            action: #selector(showKeyboardShortcutsOverviewAction),
            keyEquivalent: ""
        )
        shortcutsOverviewItem.target = self
        shortcutsOverviewItem.withSymbol("keyboard")
        helpMenu.addItem(shortcutsOverviewItem)
        let fileTypesOverviewItem = NSMenuItem(
            title: NSLocalizedString("Supported Content Overview", comment: ""),
            action: #selector(showSupportedContentOverviewAction),
            keyEquivalent: ""
        )
        fileTypesOverviewItem.target = self
        fileTypesOverviewItem.withSymbol("doc.on.doc")
        helpMenu.addItem(fileTypesOverviewItem)
        let commandsOverviewItem = NSMenuItem(title: NSLocalizedString("Foil Commands Overview", comment: ""), action: #selector(showFoilCommandsOverviewAction), keyEquivalent: "")
        commandsOverviewItem.target = self
        commandsOverviewItem.withSymbol("terminal")
        helpMenu.addItem(commandsOverviewItem)
        helpMenu.addItem(.separator())
        helpMenu.addItem(withTitle: String(format: NSLocalizedString("About %@", comment: ""), appName), action: #selector(showAboutPanel(_:)), keyEquivalent: "")
            .withSymbol("info.circle")

        let helpMenuItem = NSMenuItem(title: NSLocalizedString("Help", comment: ""), action: nil, keyEquivalent: "")
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        mainMenu.delegate = self
        NSApplication.shared.mainMenu = mainMenu
        updateGoMenuVisibility()
        updateExtensionMenuVisibility()
    }

    func rebuildExtensionMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let commands = activeReadingState?.extensionSession?.commands else { return }
        appendExtensionCommands(commands, parentID: nil, to: menu)
    }

    /// 扩展只声明稳定的父子关系，菜单对象及动作路由仍由宿主创建和持有。
    private func appendExtensionCommands(_ commands: [CommandDescriptor], parentID: String?, to menu: NSMenu) {
        for command in commands where command.parentID == parentID {
            let item = NSMenuItem(
                title: command.displayTitle ?? NSLocalizedString(command.titleLocalizationKey, comment: ""),
                action: #selector(extensionCommandAction(_:)),
                keyEquivalent: command.keyEquivalent ?? ""
            )
            item.target = self
            item.representedObject = command.id
            item.isEnabled = command.isEnabled
            item.state = command.isChecked ? .on : .off
            item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: command.modifierFlags)
            if let symbolName = command.symbolName {
                item.withSymbol(symbolName)
            }
            if commands.contains(where: { $0.parentID == command.id }) {
                let submenu = NSMenu(title: item.title)
                appendExtensionCommands(commands, parentID: command.id, to: submenu)
                item.action = nil
                item.submenu = submenu
            }
            menu.addItem(item)
        }
    }

    func rebuildEditMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        defer { applyKeyboardShortcuts(to: menu) }

        if activeReadingState?.imageURL != nil, activeReadingState?.webURL == nil, activeReadingState?.isQuickLookDocument != true {
            // 视频/音频没有“拷贝图片”能力，不提供该菜单项。
            if activeReadingState?.isExternalMediaDocument != true {
                // 不设 target，让 Cmd+C 经由 responder chain 到当前图片窗口；文本编辑器仍可优先处理复制。
                let copyImageItem = NSMenuItem(
                    title: NSLocalizedString("Copy Image", comment: ""),
                    action: #selector(EditMenuCommands.copy(_:)),
                    keyEquivalent: "c"
                )
                copyImageItem.withSymbol("photo.on.rectangle")
                menu.addItem(copyImageItem)
            } else if activeReadingState?.isAudioDocument == true {
                // 音频箔的 ⌘C 复制封面图；无封面时由 validateMenuItem 禁用。
                let copyCoverItem = NSMenuItem(
                    title: NSLocalizedString("Copy Cover", comment: ""),
                    action: #selector(EditMenuCommands.copy(_:)),
                    keyEquivalent: "c"
                )
                copyCoverItem.withSymbol("photo.on.rectangle")
                menu.addItem(copyCoverItem)
            }
            appendExtractTextMenu(to: menu)
            appendExtractImageSubjectMenu(to: menu)
            appendFindMenu(to: menu)
            return
        }

        let undoItem = NSMenuItem(title: NSLocalizedString("Undo", comment: ""), action: #selector(EditMenuCommands.undo(_:)), keyEquivalent: "z")
        undoItem.withSymbol("arrow.uturn.backward")
        menu.addItem(undoItem)

        let redoItem = NSMenuItem(title: NSLocalizedString("Redo", comment: ""), action: #selector(EditMenuCommands.redo(_:)), keyEquivalent: "z")
        redoItem.withSymbol("arrow.uturn.forward")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redoItem)

        menu.addItem(NSMenuItem.separator())

        let cutItem = NSMenuItem(title: NSLocalizedString("Cut", comment: ""), action: #selector(EditMenuCommands.cut(_:)), keyEquivalent: "x")
        cutItem.withSymbol("scissors")
        menu.addItem(cutItem)

        // 音频箔没有可复制的文本或图片内容，⌘C 改为复制当前封面；仍经由 responder chain 交给当前窗口。
        let copyTitle = activeReadingState?.isAudioDocument == true ? "Copy Cover" : "Copy"
        let copyItem = NSMenuItem(title: NSLocalizedString(copyTitle, comment: ""), action: #selector(EditMenuCommands.copy(_:)), keyEquivalent: "c")
        copyItem.withSymbol("doc.on.doc")
        menu.addItem(copyItem)

        if activeReadingState?.webURL != nil {
            let copyURLItem = NSMenuItem(
                title: NSLocalizedString("Copy URL", comment: ""),
                action: #selector(copyWebURLAction),
                keyEquivalent: "c"
            )
            copyURLItem.withSymbol("link")
            copyURLItem.keyEquivalentModifierMask = [.command, .option]
            copyURLItem.representedObject = "file.copyURL"
            copyURLItem.target = self
            menu.addItem(copyURLItem)
        }

        let pasteItem = NSMenuItem(title: NSLocalizedString("Paste", comment: ""), action: #selector(EditMenuCommands.paste(_:)), keyEquivalent: "v")
        pasteItem.withSymbol("clipboard")
        menu.addItem(pasteItem)

        let deleteItem = NSMenuItem(title: NSLocalizedString("Delete", comment: ""), action: #selector(EditMenuCommands.delete(_:)), keyEquivalent: "")
        deleteItem.withSymbol("trash")
        menu.addItem(deleteItem)

        let selectAllItem = NSMenuItem(title: NSLocalizedString("Select All", comment: ""), action: #selector(EditMenuCommands.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.withSymbol("checkmark.square")
        menu.addItem(selectAllItem)

        appendExtractTextMenu(to: menu)
        appendExtractImageSubjectMenu(to: menu)
        appendFindMenu(to: menu)
    }

    /// “提取文字”在编辑菜单与右键菜单共用；由 validateMenuItem 按图片内容启用或禁用，禁用时仍显示。
    private func appendExtractTextMenu(to menu: NSMenu) {
        if !menu.items.isEmpty {
            menu.addItem(NSMenuItem.separator())
        }

        let item = NSMenuItem(
            title: NSLocalizedString("Extract Text", comment: ""),
            action: #selector(extractTextFromImageAction),
            keyEquivalent: ""
        )
        item.withSymbol("text.viewfinder")
        // 稳定标识让键位可由快捷键设置配置；应用与内容切换时的刷新见 updateExtractTextMenuItem()。
        item.representedObject = "edit.extractText"
        item.target = self
        menu.addItem(item)
    }

    /// “提取图片主体”紧接“提取文字”：菜单项要等 Vision 检测到可与背景分离的主体才启用，未检测到时仍显示但禁用。
    private func appendExtractImageSubjectMenu(to menu: NSMenu) {
        let item = NSMenuItem(
            title: NSLocalizedString("Extract Image Subject", comment: ""),
            action: #selector(extractImageSubjectAction),
            keyEquivalent: ""
        )
        item.withSymbol("person.and.background.dotted")
        item.representedObject = "edit.extractImageSubject"
        item.target = self
        menu.addItem(item)
    }

    /// 提取文字是内容相关命令：非图片箔或图中无字时清空键位，避免禁用的菜单项吞掉配置好的快捷键。
    /// 文字检测结果在图片载入后异步写入，因此菜单打开前同样要刷新一次。
    func updateExtractTextMenuItem() {
        guard let menu = editMenu,
              let item = menu.items.first(where: { $0.action == #selector(extractTextFromImageAction) }) else {
            return
        }
        item.isHidden = activeReadingState?.isVideoDocument == true
        let isAvailable = activeReadingState?.canExtractImageText == true
        item.isEnabled = isAvailable
        let shortcut = isAvailable ? KeyboardShortcutStore.shared.shortcut(forID: "edit.extractText") : nil
        item.keyEquivalent = shortcut?.keyEquivalent ?? ""
        item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
    }

    /// 主体提取也是内容相关命令：非图片箔或还没检测到主体时清空键位，避免禁用的菜单项吞掉配置好的快捷键。
    /// 检测结果在图片载入后异步写入，因此菜单打开前同样要刷新一次。
    func updateExtractImageSubjectMenuItem() {
        guard let menu = editMenu,
              let item = menu.items.first(where: { $0.action == #selector(extractImageSubjectAction) }) else {
            return
        }
        item.isHidden = activeReadingState?.isVideoDocument == true
        let isAvailable = activeReadingState?.canExtractImageSubject == true
        item.isEnabled = isAvailable
        let shortcut = isAvailable ? KeyboardShortcutStore.shared.shortcut(forID: "edit.extractImageSubject") : nil
        item.keyEquivalent = shortcut?.keyEquivalent ?? ""
        item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
    }

    /// 列表超过阈值时提供查找定位：⌘F 进入/聚焦，⌘G / ⇧⌘G 循环定位匹配标题。
    private func appendFindMenu(to menu: NSMenu) {
        guard activeReadingState?.supportsContentSearch == true || activeAppState?.canSearchActiveNavigator == true else { return }
        menu.addItem(NSMenuItem.separator())

        let submenu = NSMenu(title: NSLocalizedString("Find", comment: ""))
        let findItem = NSMenuItem(
            title: NSLocalizedString("Find", comment: ""),
            action: #selector(findContentAction),
            keyEquivalent: "f"
        )
        findItem.withSymbol("magnifyingglass")
        findItem.target = self
        submenu.addItem(findItem)

        let findNextItem = NSMenuItem(
            title: NSLocalizedString("Find Next", comment: ""),
            action: #selector(findContentNextAction),
            keyEquivalent: "g"
        )
        findNextItem.withSymbol("chevron.down")
        findNextItem.target = self
        submenu.addItem(findNextItem)

        let findPreviousItem = NSMenuItem(
            title: NSLocalizedString("Find Previous", comment: ""),
            action: #selector(findContentPreviousAction),
            keyEquivalent: "g"
        )
        findPreviousItem.withSymbol("chevron.up")
        findPreviousItem.keyEquivalentModifierMask = [.command, .shift]
        findPreviousItem.target = self
        submenu.addItem(findPreviousItem)

        if activeAppState?.canSearchActiveNavigator == true {
            let directoryItem = NSMenuItem(title: NSLocalizedString((activeAppState?.isExtensionDocument == true || activeAppState?.activeNavigatorContribution?.id == PDFNavigator.outlineID) ? "Search Table of Contents" : "Search List", comment: ""), action: #selector(findNavigatorAction), keyEquivalent: "f")
            directoryItem.keyEquivalentModifierMask = [.command, .shift]
            directoryItem.target = self
            submenu.addItem(directoryItem)
        }

        let findMenuItem = NSMenuItem(title: NSLocalizedString("Find", comment: ""), action: nil, keyEquivalent: "")
        findMenuItem.submenu = submenu
        menu.addItem(findMenuItem)
    }
}
