import AppKit

extension FloatingWindow {
    private enum FoilCommand: Int {
        case pin, border, showNavigator, saveImage, saveAs, openPackage, reset, close, minimize
        case slideshow, copyImage, selectColor, fitWindowToImage, fitImageToWindowWidth, extractText, extractSubject
    }

    func makeImageContextMenu() -> NSMenu? {
        guard let controller = windowController as? FloatingWindowController,
              controller.isScalableImage, !controller.usesFullScreenFrame,
              !controller.appState.readingState.contentSearch.isPresented else { return nil }
        let menu = NSMenu()
        appendFoilCommands(to: menu, includesImageCommands: true)
        return menu
    }

    func appendFoilCommands(to menu: NSMenu, includesImageCommands: Bool = false) {
        guard let controller = windowController as? FloatingWindowController,
              !menu.items.contains(where: { $0.target === self && $0.action == #selector(runFoilCommand(_:)) })
        else { return }
        let windowState = controller.appState
        let readingState = windowState.readingState

        func add(_ command: FoilCommand, _ title: String, symbol: String, checked: Bool = false,
                 enabled: Bool = true, shortcut: String? = nil, key: String = "",
                 modifiers: NSEvent.ModifierFlags = []) {
            let item = NSMenuItem(title: title, action: #selector(runFoilCommand(_:)), keyEquivalent: key)
            item.target = self
            item.tag = command.rawValue
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            item.keyEquivalentModifierMask = modifiers
            if let shortcut { item.applyConfiguredShortcut(shortcut) }
            item.withSymbol(symbol)
            menu.addItem(item)
        }

        // 保留正文原有项目及其顺序，箔的命令放在单独的一组。
        if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
        add(.pin, NSLocalizedString("Toggle Pin (ContextMenu)", comment: ""), symbol: "pin",
            checked: windowState.isPinned, shortcut: "view.togglePin")
        addMouseMoveMenuItem(to: menu)
        if !controller.usesFullScreenFrame, readingState.supportsBorderToggle {
            add(.border, NSLocalizedString("Border (ContextMenu)", comment: ""), symbol: "rectangle",
                checked: readingState.showBorder, shortcut: "view.toggleBorder")
        }
        if controller.canShowNavigatorFromContextMenu {
            add(.showNavigator, NSLocalizedString("Show Navigator Panel", comment: ""), symbol: "sidebar.squares.leading")
        }
        if includesImageCommands, readingState.canToggleImageListSlideshow {
            add(.slideshow, NSLocalizedString("Slideshow (ContextMenu)", comment: ""), symbol: "play.rectangle",
                checked: readingState.fileList?.isSlideshowEnabled == true, shortcut: "view.slideshow")
        }
        if readingState.terminalConfiguration == nil {
            add(.saveImage, NSLocalizedString("Save Content Image", comment: ""), symbol: "photo",
                enabled: readingState.canSaveContentImage, key: "s", modifiers: [.command])
        }
        add(.saveAs, windowState.saveAsTitle, symbol: "square.and.arrow.down",
            enabled: windowState.canSaveAs, key: "s", modifiers: [.command, .shift])
        if readingState.packageContentsURL != nil {
            add(.openPackage, NSLocalizedString("Open Package Contents", comment: ""), symbol: "archivebox")
        }
        if includesImageCommands {
            add(.copyImage, NSLocalizedString("Copy Image", comment: ""), symbol: "photo.on.rectangle",
                key: "c", modifiers: [.command])
            if readingState.isSVG {
                add(.selectColor, NSLocalizedString("Select Color", comment: ""), symbol: "eyedropper",
                    shortcut: "view.selectColor")
            }
            if readingState.effectiveShowBorder {
                add(.fitWindowToImage, NSLocalizedString("Fit Window to Image", comment: ""),
                    symbol: "rectangle.inset.filled", shortcut: "view.fitWindowToImage")
                add(.fitImageToWindowWidth, NSLocalizedString("Fit Image to Window Width", comment: ""),
                    symbol: "arrow.left.and.right", shortcut: "view.fitImageToWindowWidth")
            }
            add(.extractText, NSLocalizedString("Extract Text", comment: ""), symbol: "text.viewfinder",
                enabled: readingState.canExtractImageText, shortcut: "edit.extractText")
            add(.extractSubject, NSLocalizedString("Extract Image Subject", comment: ""),
                symbol: "person.and.background.dotted", enabled: readingState.canExtractImageSubject,
                shortcut: "edit.extractImageSubject")
        }
        menu.addItem(.separator())
        add(.reset, NSLocalizedString("Reset to Blank Foil", comment: ""), symbol: "arrow.counterclockwise",
            enabled: !windowState.isBlank, shortcut: "file.reset")
        add(.close, NSLocalizedString("Close (ContextMenu)", comment: ""), symbol: "xmark.circle",
            key: "w", modifiers: [.command])
        add(.minimize, NSLocalizedString("Minimize", comment: ""), symbol: "minus.circle",
            enabled: controller.canMinimizeFoil, key: "m", modifiers: [.command])
    }

    @objc private func runFoilCommand(_ sender: NSMenuItem) {
        guard let command = FoilCommand(rawValue: sender.tag),
              let controller = windowController as? FloatingWindowController,
              validateFoilContextMenuItem(sender) == true else { return }
        let state = controller.appState
        let delegate = NSApp.delegate as? AppDelegate
        switch command {
        case .pin:
            state.togglePin()
        case .border:
            if !controller.usesFullScreenFrame, state.readingState.supportsBorderToggle {
                state.readingState.showBorder.toggle()
            }
        case .showNavigator:
            controller.showNavigatorFromContextMenu()
        case .saveImage:
            delegate?.saveContentImage(for: controller)
        case .saveAs:
            delegate?.saveAs(for: controller)
        case .openPackage:
            delegate?.openPackageContents(for: state.readingState)
        case .reset:
            state.resetContent()
        case .close:
            controller.requestUserClose()
        case .minimize:
            controller.minimizeFoil()
        case .slideshow:
            let reader = state.readingState
            reader.setImageListSlideshowEnabled(reader.fileList?.isSlideshowEnabled != true)
        case .copyImage:
            state.readingState.copyCurrentImageToPasteboard()
        case .selectColor:
            state.readingState.showColorPanel()
        case .fitWindowToImage, .fitImageToWindowWidth:
            let notification: Notification.Name = command == .fitWindowToImage
                ? .shouldFitWindowToImage : .shouldFitImageToWindowWidth
            NotificationCenter.default.post(name: notification, object: nil, userInfo: ["id": state.readingState.id])
        case .extractText:
            delegate?.extractTextFromImage(from: state.readingState)
        case .extractSubject:
            delegate?.extractImageSubject(from: state.readingState)
        }
    }

    func validateFoilContextMenuItem(_ item: NSMenuItem) -> Bool? {
        guard item.action == #selector(runFoilCommand(_:)) else { return nil }
        guard let controller = windowController as? FloatingWindowController,
              let command = FoilCommand(rawValue: item.tag) else { return false }
        let state = controller.appState
        switch command {
        case .showNavigator: return controller.canShowNavigatorFromContextMenu
        case .saveImage: return state.readingState.canSaveContentImage
        case .saveAs: return state.canSaveAs
        case .openPackage: return state.readingState.packageContentsURL != nil
        case .reset: return !state.isBlank
        case .minimize: return controller.canMinimizeFoil
        case .slideshow: return state.readingState.canToggleImageListSlideshow
        case .extractText: return state.readingState.canExtractImageText
        case .extractSubject: return state.readingState.canExtractImageSubject
        default: return true
        }
    }
}
