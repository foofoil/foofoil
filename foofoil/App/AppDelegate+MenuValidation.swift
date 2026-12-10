//  AppDelegate+MenuValidation.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import SwiftUI
import UniformTypeIdentifiers
import Combine
import WebKit
import FoofoilExtensionKit

enum GoMenuItemTag {
    static let chapterPrevious = 806
    static let chapterNext = 807
    static let pdfPrevious = 801
    static let pdfNext = 802
    static let fileListPrevious = 803
    static let fileListNext = 804
    static let fileListExtra = 805
}

extension AppDelegate: NSMenuItemValidation, NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        updateGoMenuVisibility()

        if let editMenu, menu === editMenu {
            rebuildEditMenu(menu)
            updateExtractTextMenuItem()
            updateExtractImageSubjectMenuItem()
        } else if let fileMenu, menu === fileMenu {
            updateFileMenu(menu)
            menu.items.first { $0.representedObject as? String == "file.openCamera.incognito" }?.isHidden = !CameraCaptureController.isAvailable
            setMenuItem(withAction: #selector(openCameraAction), in: menu, isHidden: !CameraCaptureController.isAvailable)
        } else if let goMenu, menu === goMenu {
            updateGoMenu(goMenu)
        } else if let viewMenu, menu === viewMenu {
            updateViewMenu(menu)
        } else if let historyMenu, menu === historyMenu {
            HistoryManager.shared.checkFileReferences()
            updateHistoryMenu()
        } else if let extensionMenu, menu === extensionMenu {
            rebuildExtensionMenu(menu)
        }
    }

    func updateExtensionMenuVisibility() {
        extensionMenuItem?.isHidden = !ExtensionProductPolicy.exposesUserManagement
            || activeReadingState?.extensionSession?.commands.isEmpty != false
    }

    func updateFileMenu(_ menu: NSMenu) {
        if let submenu = menu.items.first(where: { $0.submenu?.title == NSLocalizedString("Open With", tableName: "OpenWith", comment: "") })?.submenu {
            populateOpenWithMenu(submenu, url: openWithURL)
        }
        let isWebMode = activeReadingState?.webURL != nil
        setMenuItem(withAction: #selector(openInDefaultBrowserAction), in: menu, isHidden: !isWebMode)
        setMenuItem(withAction: #selector(copyWebURLAction), in: menu, isHidden: !isWebMode)
    }

    func updateGoMenu(_ menu: NSMenu) {
        let isPDFDocument = activeReadingState?.isPDFDocument == true
        let hasFileList = activeReadingState?.supportsItemNavigation == true
        for item in menu.items {
            if item.tag == GoMenuItemTag.chapterPrevious || item.tag == GoMenuItemTag.chapterNext {
                item.isHidden = activeReadingState?.chapterNavigatorContribution == nil
                item.isEnabled = activeReadingState?.adjacentChapterID(delta: item.tag == GoMenuItemTag.chapterPrevious ? -1 : 1) != nil
            } else if item.action == #selector(previousFileListItemAction)
                || item.action == #selector(nextFileListItemAction) {
                let isPrimaryArrow = item.tag == GoMenuItemTag.fileListPrevious
                    || item.tag == GoMenuItemTag.fileListNext
                item.isHidden = !hasFileList || !isPrimaryArrow
                item.isEnabled = hasFileList
            } else if item.isSeparatorItem {
                item.isHidden = !isPDFDocument && !hasFileList
            } else {
                item.isHidden = !isPDFDocument
                item.isEnabled = isPDFDocument
            }
        }
        syncGoMenuKeyEquivalents()
    }

    /// “前往”在 PDF 翻页或文件列表切项时显示。
    func updateGoMenuVisibility() {
        let appState = activeReadingState
        goMenuItem?.isHidden = appState?.isPDFDocument != true
            && appState?.supportsItemNavigation != true
            && appState?.chapterNavigatorContribution == nil
        syncGoMenuKeyEquivalents()
    }

    /// AppKit 会在窗口 `keyDown` 之前匹配菜单快捷键；禁用项仍会吞掉对应按键。
    /// PDF 翻页用左右键；文件列表切项的主键位是上下键（音视频的左右键留给快退/快进），因此只给当前内容模式绑定。
    func syncGoMenuKeyEquivalents() {
        guard let menu = goMenu else { return }
        Self.syncGoMenuKeyEquivalents(
            in: menu,
            isPDFDocument: activeReadingState?.isPDFDocument == true,
            hasFileList: activeReadingState?.supportsItemNavigation == true,
            verticalArrowsScrollContent: activeReadingState?.verticalArrowsScrollContent == true,
            hasChapters: activeReadingState?.chapterNavigatorContribution != nil
        )
    }

    /// 独立成静态方法便于直接验证键位策略：主键位（菜单里展示的那个）与隐藏备用键位一起刷新。
    /// 只读正文用上下方向键滚动，此时主键位若是上下方向键则不绑定菜单键位。
    static func syncGoMenuKeyEquivalents(
        in menu: NSMenu,
        isPDFDocument: Bool,
        hasFileList: Bool,
        verticalArrowsScrollContent: Bool = false,
        hasChapters: Bool = false
    ) {
        for item in menu.items {
            let identifier: String
            let isActive: Bool
            switch item.tag {
            case GoMenuItemTag.chapterPrevious:
                identifier = "go.previousChapter"
                isActive = hasChapters
            case GoMenuItemTag.chapterNext:
                identifier = "go.nextChapter"
                isActive = hasChapters
            case GoMenuItemTag.pdfPrevious:
                identifier = "go.previousPage"
                isActive = isPDFDocument
            case GoMenuItemTag.pdfNext:
                identifier = "go.nextPage"
                isActive = isPDFDocument
            case GoMenuItemTag.fileListPrevious:
                identifier = "go.previousItem"
                isActive = hasFileList
            case GoMenuItemTag.fileListNext:
                identifier = "go.nextItem"
                isActive = hasFileList
            case GoMenuItemTag.fileListExtra:
                let assigned = item.representedObject as? String ?? ""
                let primary = ["p", "b"].contains(assigned) ? "go.previousItem" : "go.nextItem"
                item.keyEquivalent = hasFileList && KeyboardShortcutStore.shared.usesDefault(primary) ? assigned : ""
                continue
            default:
                guard item.action == #selector(goToPDFPageAction) else { continue }
                identifier = "go.goToPage"
                isActive = isPDFDocument
            }
            var shortcut = isActive ? KeyboardShortcutStore.shared.shortcut(forID: identifier) : nil
            if verticalArrowsScrollContent, ["\u{F700}", "\u{F701}"].contains(shortcut?.keyEquivalent ?? "") {
                shortcut = nil
            }
            item.keyEquivalent = shortcut?.keyEquivalent ?? ""
            item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
        }
    }

    func updateViewMenu(_ menu: NSMenu) {
        guard let appState = activeReadingState else {
            // 没有活跃窗口时，默认隐藏图片专用和网页专用菜单项
            setMenuItem(withAction: #selector(toggleShowBorderAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(toggleImageListSlideshowAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(reloadPageAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(captureImageFoofoilAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(documentStyleAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(toggleCodeLineNumbersAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(loadSubtitleFileAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(toggleSubtitlesAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(selectColorAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(fitWindowToImageAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(fitImageToWindowWidthAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(zoomOutWindowAction), in: menu, isHidden: true)
            setMenuItem(withAction: #selector(zoomInWindowAction), in: menu, isHidden: true)
            setNavigatorItemsHidden(true, in: menu)
            setMenuItem(withAction: #selector(moveNavigatorToOppositeSideAction), in: menu, isHidden: true)
            return
        }

        let isImageMode = appState.usesImagePresentation
        let isWebMode = appState.webURL != nil
        // 导航显示方式与换边项随导航内容显隐。
        let navigatorItemsHidden = activeAppState?.navigatorContributions.isEmpty != false
        setNavigatorItemsHidden(navigatorItemsHidden, in: menu)
        setMenuItem(withAction: #selector(moveNavigatorToOppositeSideAction), in: menu, isHidden: navigatorItemsHidden)

        // 图片、网页、摄像头和音频箔均可切换视觉边框。
        setMenuItem(
            withAction: #selector(toggleShowBorderAction),
            in: menu,
            isHidden: appState.isFullScreen || !(isImageMode || isWebMode || appState.isCamera || appState.isAudioDocument)
        )

        setMenuItem(
            withAction: #selector(toggleImageListSlideshowAction),
            in: menu,
            isHidden: !appState.canToggleImageListSlideshow
        )

        // 1.5 网页与本地文件共用刷新命令
        setMenuItem(withAction: #selector(reloadPageAction), in: menu, isHidden: !appState.canReloadContent)

        // 1.6 Capture Image Foofoil 菜单项
        setMenuItem(withAction: #selector(captureImageFoofoilAction), in: menu, isHidden: !(isWebMode || appState.isCamera))

        // 2. Select Color 菜单项 (仅在 SVG 且为图片模式下有用)
        let isSVG = isImageMode && appState.isSVG
        setMenuItem(withAction: #selector(selectColorAction), in: menu, isHidden: !isSVG)

        setMenuItem(withAction: #selector(loadSubtitleFileAction), in: menu, isHidden: !appState.isVideoDocument)
        setMenuItem(withAction: #selector(toggleSubtitlesAction), in: menu, isHidden: !appState.isVideoDocument || !appState.subtitles.hasLoadedSubtitle)

        // 2.5 Document Style 菜单项 - 有可调样式的文档箔可用：文字颜色/字体/间距只对无排版文档内容开放，
        // 面板内部按同一组判定逐段显隐。
        setMenuItem(
            withAction: #selector(documentStyleAction),
            in: menu,
            isHidden: !(appState.isVideoDocument || appState.supportsContentBackgroundColor || appState.supportsDocumentTextStyling || appState.supportsContentSearch)
        )

        setMenuItem(withAction: #selector(toggleCodeLineNumbersAction), in: menu, isHidden: appState.codeLanguageID == nil)

        // 3. Fit Window to Image & Fit Image to Window Width 菜单项 - 仅图片且有边框时可见
        let showFitOptions = isImageMode && appState.effectiveShowBorder
        setMenuItem(withAction: #selector(fitWindowToImageAction), in: menu, isHidden: !showFitOptions)
        setMenuItem(withAction: #selector(fitImageToWindowWidthAction), in: menu, isHidden: !showFitOptions)

        // 4. Zoom Out Window & Zoom In Window 菜单项 (增大/缩小箔) - 始终可见
        setMenuItem(withAction: #selector(zoomOutWindowAction), in: menu, isHidden: appState.isFullScreen)
        setMenuItem(withAction: #selector(zoomInWindowAction), in: menu, isHidden: appState.isFullScreen)
    }

    func setMenuItem(withAction action: Selector, in menu: NSMenu, isHidden: Bool) {
        if let item = menu.items.first(where: { $0.action == action }) {
            item.isHidden = isHidden
        }
    }

    /// 侧边栏的切换项和三种模式统一显隐。
    func setNavigatorItemsHidden(_ isHidden: Bool, in menu: NSMenu) {
        for item in menu.items where item.action == #selector(toggleNavigatorPanelAction) || item.action == #selector(setNavigatorVisibilityModeAction(_:)) {
            item.isHidden = isHidden
        }
    }
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleCurrentFoilFavoriteAction) {
            return updateCurrentFoilFavoriteMenuItem(menuItem)
        }
        if menuItem.action == #selector(toggleCurrentFoilIncognitoAction) {
            guard let state = activeAppState else { return false }
            menuItem.title = NSLocalizedString(state.isIncognito ? "Convert to Regular Foil" : "Convert to Incognito Foil", comment: "")
            return true
        }
        if menuItem.action == #selector(showFoilInformationAction) {
            return activeWindowController?.appState.isBlank == false
                && activeWindowController?.window?.isVisible == true
                && activeWindowController?.window?.attachedSheet == nil
        }
        if menuItem.action == #selector(resetContentAction) {
            return activeAppState?.isBlank == false
        }
        if menuItem.action == #selector(minimizeWindowAction) {
            if let controller = activeWindowController { return controller.canMinimizeFoil }
            return NSApp.keyWindow?.standardWindowButton(.miniaturizeButton)?.isEnabled == true
        }

        if menuItem.action == #selector(moveToNextScreenAction) {
            return NSScreen.screens.count > 1
        }

        // 无箔片窗口时也保持可用：覆盖层会显示“新建空白箔”占位卡。
        if menuItem.action == #selector(showAllFoilsAction) {
            return true
        }

        if menuItem.action == #selector(openInDefaultBrowserAction) {
            menuItem.title = defaultBrowserInfo().itemTitle
            return activeReadingState?.webURL != nil
        }

        if menuItem.action == #selector(copyWebURLAction) {
            return activeReadingState?.webURL != nil
        }

        if menuItem.action == #selector(captureVideoFrameAction) {
            return activeReadingState?.isVideoDocument == true
        }
        if menuItem.action == #selector(saveContentImageAction) {
            return activeReadingState?.canSaveContentImage == true
        }
        if menuItem.action == #selector(openPackageContentsAction) {
            return activeReadingState?.packageContentsURL != nil
        }
        if menuItem.action == #selector(saveAsAction) {
            menuItem.title = activeAppState?.saveAsTitle ?? NSLocalizedString("Save As...", comment: "")
            return activeAppState?.canSaveAs == true
        }

        if menuItem.action == #selector(openWithAction) {
            return openWithURL != nil
        }

        if menuItem.action == #selector(shareAction) {
            guard let appState = activeAppState else { return false }
            return !sharingItems(for: appState).isEmpty
        }

        if menuItem.action == #selector(selectColorAction) {
            return activeReadingState?.isSVG == true
        }

        if menuItem.action == #selector(extractTextFromImageAction) {
            return activeReadingState?.canExtractImageText == true
        }

        if menuItem.action == #selector(extractImageSubjectAction) {
            return activeReadingState?.canExtractImageSubject == true
        }

        if menuItem.action == #selector(toggleSubtitlesAction) {
            guard let state = activeReadingState, state.isVideoDocument, state.subtitles.hasLoadedSubtitle else { return false }
            menuItem.state = state.subtitles.isHidden ? .off : .on
            return true
        }
        if menuItem.action == #selector(loadSubtitleFileAction) {
            return activeReadingState?.isVideoDocument == true
        }

        if menuItem.action == #selector(toggleTerminalHistoryAction) {
            let session = activeReadingState?.terminalSession
            menuItem.title = NSLocalizedString(session?.isPreviousOutputHidden == true
                ? "Show Terminal History" : "Hide Terminal History", comment: "")
            return session?.previousOutput != nil
        }

        if menuItem.action == #selector(clearTerminalContentAction) {
            return activeReadingState?.terminalSession != nil
        }

        if menuItem.action == #selector(documentStyleAction) {
            guard let appState = activeReadingState else { return false }
            menuItem.title = NSLocalizedString(appState.isVideoDocument ? "Subtitle Style" : "Document Style", comment: "")
            return appState.isVideoDocument || appState.supportsContentBackgroundColor || appState.supportsDocumentTextStyling || appState.supportsContentSearch
        }

        if menuItem.action == #selector(toggleCodeLineNumbersAction) {
            guard let appState = activeReadingState, appState.codeLanguageID != nil else {
                menuItem.state = .off
                return false
            }
            menuItem.state = appState.showCodeLineNumbers ? .on : .off
            return true
        }

        if menuItem.action == #selector(openIncognitoContentAction(_:)) {
            if menuItem.representedObject as? String == "file.openCamera.incognito" { return CameraCaptureController.isAvailable }
            if menuItem.representedObject as? String == "file.openClipboardContent.incognito" {
                return hasOpenableClipboardContent(using: activeAppState)
            }
            return true
        }

        if menuItem.action == #selector(openClipboardContentAction) || menuItem.action == #selector(openClipboardIncognitoAction) {
            // 菜单跟踪期间 key window 可能不可用：没有活跃箔片时仍按剪贴板本身判断可用性。
            return hasOpenableClipboardContent(using: activeAppState)
        }

        if menuItem.action == #selector(toggleShowBorderAction) {
            // 音频也走通用视觉边框，包括无磁盘路径的资料库内容。
            guard let appState = activeReadingState,
                  !appState.isFullScreen,
                  appState.supportsBorderToggle else {
                menuItem.state = .off
                return false
            }
            menuItem.state = appState.showBorder ? .on : .off
            return true
        }


        if menuItem.action == #selector(toggleFullScreenAction) {
            guard let appState = activeAppState else { return false }
            menuItem.title = NSLocalizedString(
                appState.isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                comment: ""
            )
            return true
        }

        if menuItem.action == #selector(togglePinAction) {
            if let appState = activeAppState {
                menuItem.state = appState.isPinned ? .on : .off
                return true
            }
            return false
        }

        // 循环切换项不是勾选项，当前模式由下方单选项表示。
        if menuItem.action == #selector(toggleNavigatorPanelAction) {
            guard let appState = activeAppState, !appState.navigatorContributions.isEmpty else { return false }
            menuItem.state = .off
            return true
        }

        if menuItem.action == #selector(setNavigatorVisibilityModeAction(_:)) {
            guard let appState = activeAppState, !appState.navigatorContributions.isEmpty else { return false }
            menuItem.state = menuItem.representedObject as? String == appState.navigatorPanelVisibilityMode.rawValue ? .on : .off
            return true
        }

        // 换边单项：标题随当前侧动态显示目标侧，与面板右键菜单共用同一组文案键。
        if menuItem.action == #selector(moveNavigatorToOppositeSideAction) {
            guard let appState = activeAppState, !appState.navigatorContributions.isEmpty else { return false }
            menuItem.title = NSLocalizedString(
                appState.navigatorPanelSide == .left
                    ? "Move Navigator to Right Side"
                    : "Move Navigator to Left Side",
                comment: ""
            )
            menuItem.withSymbol(appState.navigatorPanelSide == .left ? "sidebar.right" : "sidebar.left")
            return true
        }


        if menuItem.action == #selector(fitWindowToImageAction) ||
            menuItem.action == #selector(fitImageToWindowWidthAction) {
            guard let appState = activeReadingState else { return false }
            let isImageMode = appState.usesImagePresentation
            return isImageMode && appState.showBorder
        }

        if menuItem.action == #selector(zoomOutWindowAction) ||
            menuItem.action == #selector(zoomInWindowAction) {
            return activeAppState?.isFullScreen == false
        }

        if menuItem.action == #selector(actualSizeAction) {
            return activeAppState != nil
        }

        if menuItem.action == #selector(reloadPageAction) {
            return activeReadingState.map { $0.canReloadContent && !$0.isLoading } ?? false
        }

        if menuItem.action == #selector(previousChapterAction) || menuItem.action == #selector(nextChapterAction) {
            return activeReadingState?.adjacentChapterID(delta: menuItem.action == #selector(previousChapterAction) ? -1 : 1) != nil
        }

        if menuItem.action == #selector(previousPDFPageAction) ||
            menuItem.action == #selector(nextPDFPageAction) ||
            menuItem.action == #selector(goToPDFPageAction) {
            return activeReadingState?.isPDFDocument == true
        }

        if menuItem.action == #selector(previousFileListItemAction) ||
            menuItem.action == #selector(nextFileListItemAction) {
            return activeReadingState?.supportsItemNavigation == true
        }

        if menuItem.action == #selector(findContentAction) { return activeReadingState?.supportsContentSearch == true }
        if menuItem.action == #selector(findContentNextAction) || menuItem.action == #selector(findContentPreviousAction) {
            guard let search = activeReadingState?.contentSearch else { return false }
            return search.isPresented && search.count > 0 && !search.isSearching
        }
        if menuItem.action == #selector(findNavigatorAction) {
            return activeAppState?.canSearchActiveNavigator == true
        }

        if menuItem.action == #selector(findNavigatorNextAction) ||
            menuItem.action == #selector(findNavigatorPreviousAction) {
            guard let appState = activeAppState, appState.isNavigatorSearchActive else { return false }
            return !appState.navigatorSearchMatchIDs().isEmpty
        }

        if menuItem.action == #selector(toggleImageListSlideshowAction) {
            guard let appState = activeAppState, appState.canToggleImageListSlideshow else {
                menuItem.state = .off
                return false
            }
            menuItem.state = appState.fileList?.isSlideshowEnabled == true ? .on : .off
            return true
        }



        if menuItem.action == #selector(chooseOpacityAction(_:)) {
            guard let appState = activeAppState else {
                menuItem.state = .off
                return false
            }
            if let val = menuItem.representedObject as? Double {
                menuItem.state = abs(appState.opacity - val) < 0.05 ? .on : .off
            } else {
                menuItem.state = .off
            }
            return true
        }

        if menuItem.action == #selector(increaseOpacityAction) ||
            menuItem.action == #selector(decreaseOpacityAction) {
            return activeAppState != nil
        }

        return true
    }
}
