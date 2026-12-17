//
//  FoilExposeShortcutTests.swift
//  foofoil
//
//  Created by tolg on 2026/9/14.
//

import AppKit
import Testing
@testable import foofoil

@Suite(.sharedApplicationState)
struct FoilExposeShortcutTests {
    @Test @MainActor func backspacePreservesScopeUntilCompositionEnds() throws {
        let controller = FoilExposeController.shared
        let previous = controller.model
        let model = FoilExposeModel(items: [], historyItems: [], fileSearch: { _, _ in },
                                    cancelFiles: {}, musicEnabled: { false })
        model.selectScope(.history)
        let panel = FoilExposeController.makePanel(for: try #require(NSScreen.main), model: model)
        let view = try #require(panel.contentViewController as? FoilExposeViewController)
        controller.model = model
        defer {
            view.prepareForDismissal(); panel.close(); model.stopFileSearch()
            controller.model = previous
        }
        panel.makeKeyAndOrderFront(nil)
        view.synchronize()
        let editor = try #require(view.searchField.currentEditor() as? NSTextView)
        let backspace = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))

        // 未上屏的拼音不进入查询；退格必须先交给输入法，不能清除类别。
        editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        #expect(model.searchText.isEmpty)
        #expect(controller.handleKeyEvent(backspace) === backspace)
        #expect(model.activeScope == .history)

        editor.deleteBackward(nil)
        #expect(editor.string == "pi")
        #expect(model.activeScope == .history)

        editor.unmarkText()
        editor.string = ""
        model.searchText = ""
        #expect(controller.handleKeyEvent(backspace) == nil)
        #expect(model.activeScope == nil)
    }

    @Test @MainActor func tabKeepsSearchFocusAndReturnOpensHighlightedResult() throws {
        let controller = FoilExposeController.shared
        let previous = controller.model
        let item = FoilExposeItem(id: UUID(), controller: nil, isHistoryEntry: true,
                                 title: "Note", symbolName: "note.text", contentKind: .note, thumbnailPath: nil)
        let model = FoilExposeModel(items: [], historyItems: [item], clipboardContent: .init(.image),
                                   fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        let panel = FoilExposeController.makePanel(for: try #require(NSScreen.main), model: model)
        let view = try #require(panel.contentViewController as? FoilExposeViewController)
        controller.model = model
        defer {
            view.prepareForDismissal(); panel.close(); model.stopFileSearch()
            controller.model = previous
        }
        panel.makeKeyAndOrderFront(nil)
        view.synchronize()
        let editor = try #require(view.searchField.currentEditor() as? NSTextView)
        var openedClipboard = false
        var openedResult = false
        model.onOpenClipboard = { openedClipboard = true }
        model.onSelect = { openedResult = $0.id == item.id }
        func event(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        for modifiers in [NSEvent.ModifierFlags(), .shift] {
            #expect(controller.handleKeyEvent(try event(48, modifiers: modifiers)) == nil)
            view.synchronize()
            #expect(panel.firstResponder === editor)
            #expect(model.highlightedItem?.id == item.id)
        }
        #expect(controller.handleKeyEvent(try event(36)) == nil)
        #expect(openedResult && !openedClipboard)
        // 输入法的 Tab 候选操作必须仍能到达共享编辑器。
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let composingTab = try event(48)
        #expect(controller.handleKeyEvent(composingTab) === composingTab)
        editor.unmarkText()
    }

    @Test @MainActor func overviewReclaimsFocusAfterFoilBecomesKey() async throws {
        let controller = FoilExposeController.shared
        #expect(!controller.isShowing)
        let screen = try #require(NSScreen.screens.last)
        let foil = FloatingWindow(contentRect: NSRect(x: screen.frame.minX + 40, y: screen.frame.minY + 40,
                                                      width: 300, height: 200), defer: false)
        foil.isReleasedWhenClosed = false
        defer { controller.dismiss(); foil.close() }
        NSApp.activate(ignoringOtherApps: true)
        foil.makeKeyAndOrderFront(nil)
        for _ in 0..<100 {
            if NSApp.isActive && NSApp.keyWindow === foil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.show()
        for _ in 0..<50 {
            if NSApp.isActive && NSApp.keyWindow is FoilExposePanel { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let panel = try #require(NSApp.keyWindow as? FoilExposePanel)
        let view = try #require(panel.contentViewController as? FoilExposeViewController)
        #expect(view.searchField.currentEditor() === panel.firstResponder)
        // 模拟应用激活后的迟到窗口排序：即使箔片在另一块屏幕，也必须交回总览。
        foil.makeKeyAndOrderFront(nil)
        for _ in 0..<50 {
            if NSApp.keyWindow === panel { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(NSApp.keyWindow === panel)
        #expect(view.searchField.currentEditor() != nil)
        #expect(view.searchField.currentEditor() === panel.firstResponder)
    }

    @Test @MainActor func backgroundOverviewSelectionRequestsActivationForChosenFoil() async throws {
        let overview = FoilExposeController.shared
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let target = FloatingWindowController(appState: AppState(isIncognito: true))
        delegate.addWindowController(target)
        let other = FloatingWindowController(appState: AppState(isIncognito: true))
        delegate.addWindowController(other)
        target.showWindow(nil)
        other.showWindow(nil)
        defer { overview.dismiss(); other.close(); target.close() }
        let window = try #require(target.window)
        // 后台显示总览时，只有非激活面板接收输入。
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        NSApp.yieldActivation(to: finder)
        finder.activate()
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(10))
            if !NSApp.isActive { break }
        }
        try #require(!NSApp.isActive)
        overview.show()
        let model = try #require(overview.model)
        let item = try #require(model.currentItems.first { $0.controller === target })
        for _ in 0..<100 {
            if NSApp.keyWindow is FoilExposePanel { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(NSApp.keyWindow is FoilExposePanel)
        try #require(!NSRunningApplication.current.isActive)
        // 系统可能拒绝无用户输入的测试进程抢占前台，验证选择时确实发出了激活请求。
        let activate = delegate.requestApplicationActivation
        defer { delegate.requestApplicationActivation = activate }
        var requestedActivation = false
        delegate.requestApplicationActivation = {
            requestedActivation = true
            activate()
        }
        model.activateItem(item)
        #expect(!overview.isShowing)
        #expect(requestedActivation)
        #expect(NSApp.orderedWindows.first { $0 is FloatingWindow } === window)
    }

    @Test @MainActor func controlNavigationMovesHighlightBeforeLetterSelection() throws {
        let controller = FoilExposeController.shared
        let previousModel = controller.model
        let items = (0..<35).map { index in
            FoilExposeItem(id: UUID(), controller: nil, isHistoryEntry: false,
                           title: "Match \(index)", symbolName: "doc", contentKind: .text, thumbnailPath: nil)
        }
        let model = FoilExposeModel(items: items, historyItems: [], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        controller.model = model
        defer { controller.model = previousModel }
        model.searchText = "Match"
        model.columnCount = 4
        var activated = false
        model.onSelect = { _ in activated = true }
        for (key, index) in [("n", 4), ("f", 5), ("p", 1), ("b", 0), ("p", 0), ("b", 0)] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
                                                    timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: key, charactersIgnoringModifiers: key,
                                                    isARepeat: false, keyCode: 0))
            #expect(controller.handleKeyEvent(event) == nil)
            #expect(model.selectedIndex == index)
            #expect(model.searchText == "Match")
            #expect(controller.model === model)
            #expect(!activated)
        }
    }

    @Test @MainActor func controlAAndEMoveHighlightToRowEdges() throws {
        let controller = FoilExposeController.shared
        let previousModel = controller.model
        let items = (0..<8).map { index in
            FoilExposeItem(id: UUID(), controller: nil, isHistoryEntry: false,
                           title: "Match \(index)", symbolName: "doc", contentKind: .text, thumbnailPath: nil)
        }
        let model = FoilExposeModel(items: items, historyItems: [], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        controller.model = model
        defer { controller.model = previousModel }
        model.searchText = "Match"
        model.columnCount = 4
        var activated = false
        model.onSelect = { _ in activated = true }
        func press(_ key: String) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         characters: key, charactersIgnoringModifiers: key,
                                         isARepeat: false, keyCode: 0))
        }
        // 第二行（下标 4-7）：⌃A 到行首 4，⌃E 到行尾 7。
        model.selectedIndex = 6
        #expect(controller.handleKeyEvent(try press("a")) == nil)
        #expect(model.selectedIndex == 4)
        #expect(controller.handleKeyEvent(try press("e")) == nil)
        #expect(model.selectedIndex == 7)
        // 第一行（下标 0-3）：⌃A 到 0，⌃E 到 3；均不触发条目选择。
        model.selectedIndex = 2
        #expect(controller.handleKeyEvent(try press("A")) == nil)
        #expect(model.selectedIndex == 0)
        #expect(controller.handleKeyEvent(try press("E")) == nil)
        #expect(model.selectedIndex == 3)
        #expect(!activated)
        #expect(model.searchText == "Match")
    }

    @Test @MainActor func overviewFavoriteFilterFollowsConfiguredShortcut() throws {
        let store = KeyboardShortcutStore.shared
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "history.filterFavorites"))
        let previous = store.shortcut(for: definition)
        let customized = store.isCustomized(definition)
        let controller = FoilExposeController.shared
        let previousModel = controller.model
        let model = FoilExposeModel(items: [], historyItems: [], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        controller.model = model
        defer {
            controller.model = previousModel
            if customized { store.setShortcut(previous, for: definition) }
            else { store.reset(definition) }
        }
        func event(_ key: String, modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         characters: key, charactersIgnoringModifiers: key,
                                         isARepeat: false, keyCode: 0))
        }
        store.reset(definition)
        #expect(controller.handleKeyEvent(try event("d", modifiers: [.command, .shift])) == nil)
        #expect(model.pinnedOnly)
        #expect(controller.handleKeyEvent(try event("d", modifiers: [.command, .shift])) == nil)
        #expect(!model.pinnedOnly)

        store.setShortcut(KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .option]), for: definition)
        #expect(controller.handleKeyEvent(try event("d", modifiers: [.command, .shift])) != nil)
        #expect(!model.pinnedOnly)
        #expect(controller.handleKeyEvent(try event("j", modifiers: [.command, .option])) == nil)
        #expect(model.pinnedOnly)
        store.setShortcut(nil, for: definition)
        #expect(controller.handleKeyEvent(try event("j", modifiers: [.command, .option])) != nil)
        #expect(model.pinnedOnly)
    }

    @Test @MainActor func highlightedHistoryReceivesItemShortcuts() throws {
        let controller = FoilExposeController.shared
        let previous = controller.model
        let item = FoilExposeItem(id: UUID(), controller: nil, isHistoryEntry: true,
                                  title: "History", symbolName: "note.text", contentKind: .note, thumbnailPath: nil,
                                  hasHistoryRecord: true)
        let model = FoilExposeModel(items: [], historyItems: [item], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        controller.model = model
        defer { controller.model = previous }
        var actions: [String] = []
        model.onTogglePinned = { _ in actions.append("favorite") }
        model.onRenameItem = { _ in actions.append("rename") }
        model.onShowInformation = { _ in actions.append("info") }
        model.onClearHistoryItem = { _ in actions.append("delete") }
        func event(_ key: String, modifiers: NSEvent.ModifierFlags = .command, code: UInt16 = 0, repeating: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         characters: key, charactersIgnoringModifiers: key, isARepeat: repeating, keyCode: code))
        }
        for key in ["d", "e", "i"] { #expect(controller.handleKeyEvent(try event(key)) == nil) }
        #expect(controller.handleKeyEvent(try event("\u{8}", modifiers: [], code: 51)) != nil)
        #expect(actions == ["favorite", "rename", "info"])
        #expect(controller.handleKeyEvent(try event("\u{8}", code: 51)) == nil)
        #expect(actions == ["favorite", "rename", "info", "delete"])
        _ = controller.handleKeyEvent(try event("\u{8}", code: 51, repeating: true))
        #expect(actions.count == 4)
        model.searchText = "/"
        #expect(controller.handleKeyEvent(try event("e")) != nil)
        #expect(actions.count == 4)
    }

    @Test @MainActor func openFoilCommandBackspaceClosesWindowAndKeepsHistorySeparate() throws {
        let controller = FoilExposeController.shared
        let previous = controller.model
        let foilController = FloatingWindowController(appState: AppState(config: WindowConfig(id: UUID(), text: "Body")))
        let item = FoilExposeItem(id: foilController.appState.id, controller: foilController, isHistoryEntry: false,
                                 title: "Open note", symbolName: "note.text", contentKind: .note, thumbnailPath: nil,
                                 hasHistoryRecord: true)
        let model = FoilExposeModel(items: [item], historyItems: [], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        controller.model = model
        defer {
            controller.model = previous
            model.stopFileSearch()
            foilController.close()
            HistoryManager.shared.removeFromHistory(foilController.appState.toConfig())
        }
        var actions: [String] = []
        model.onTogglePinned = { _ in actions.append("favorite") }
        model.onRenameItem = { _ in actions.append("rename") }
        model.onShowInformation = { _ in actions.append("info") }
        model.onCloseItem = { _ in actions.append("close") }
        model.onClearHistoryItem = { _ in actions.append("delete") }
        func event(_ key: String, modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 0, repeating: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: repeating, keyCode: code))
        }
        let favorite = try #require(KeyboardShortcutStore.shared.shortcut(forID: "history.toggleFavorite"))
        #expect(controller.handleKeyEvent(try event(favorite.keyEquivalent, modifiers: favorite.modifiers)) == nil)
        for key in ["e", "i"] { #expect(controller.handleKeyEvent(try event(key, modifiers: .command)) == nil) }
        model.searchText = "Open"
        let backspace = try event("\u{7f}", code: 51)
        let close = try event("\u{7f}", modifiers: .command, code: 51)
        #expect(controller.handleKeyEvent(backspace) === backspace)
        #expect(actions == ["favorite", "rename", "info"])
        #expect(controller.handleKeyEvent(close) == nil)
        #expect(controller.handleKeyEvent(try event("\u{7f}", modifiers: .command, code: 51, repeating: true)) == nil)
        #expect(actions == ["favorite", "rename", "info", "close"])
        model.searchText = ""
        #expect(controller.handleKeyEvent(backspace) === backspace)
        #expect(controller.handleKeyEvent(close) == nil)
        #expect(actions == ["favorite", "rename", "info", "close", "close"])
        model.searchText = "/"
        #expect(controller.handleKeyEvent(close) === close)
        #expect(actions.count == 5)
    }

    @Test @MainActor func overviewCloseRemovesWindowControllerAndPreservesHistoryRecord() throws {
        let overview = FoilExposeController.shared
        #expect(!overview.isShowing)
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let state = AppState(config: WindowConfig(id: UUID(), text: "Overview close regression"))
        let foil = FloatingWindowController(appState: state)
        delegate.windowControllers.append(foil)
        state.saveState()
        defer {
            overview.dismiss()
            foil.close()
            HistoryManager.shared.removeFromHistory(state.toConfig())
        }
        overview.show()
        let model = try #require(overview.model)
        let item = try #require(model.currentItems.first { $0.id == state.id && !$0.isHistoryEntry })
        #expect(HistoryRepository.shared.config(id: state.id) != nil)
        model.onCloseItem(item)
        #expect(!delegate.windowControllers.contains { $0 === foil })
        #expect(HistoryRepository.shared.config(id: state.id) != nil)
        #expect(!model.currentItems.contains { $0.id == state.id && !$0.isHistoryEntry })
        #expect(model.currentItems.contains { $0.id == state.id && $0.isHistoryEntry })
        #expect(overview.isShowing)
    }

    @Test @MainActor func boundHistoryKeepsItsOverviewNumberAndSummonsExistingFoil() throws {
        let repository = HistoryRepository.shared
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let config = WindowConfig(id: UUID(), text: "Bound history selection regression")
        let next = FoilExposeItem(id: UUID(), controller: nil, isHistoryEntry: true,
                                  title: "Next", symbolName: "note.text", contentKind: .note, thumbnailPath: nil)
        let shortcut = KeyboardShortcut(keyEquivalent: "9", modifiers: [.control, .option, .shift])
        let store = HistoryGlobalShortcuts.shared
        defer {
            delegate.windowControllers.filter { $0.appState.id == config.id }.forEach { $0.close() }
            if let saved = repository.config(id: config.id) { HistoryManager.shared.removeFromHistory(saved) }
            store.reload()
        }
        #expect(repository.upsert(config))
        #expect(store.update(shortcut, for: config.id) == nil)
        #expect(store.shortcuts[config.id] == shortcut)
        #expect(!store.unavailableIDs.contains(config.id))

        let bound = FoilExposeItem(id: config.id, controller: nil, isHistoryEntry: true,
                                   title: "Bound", symbolName: "note.text", contentKind: .note, thumbnailPath: nil,
                                   hasHistoryRecord: true)
        let model = FoilExposeModel(items: [], historyItems: [bound, next], fileSearch: { _, _ in },
                                    cancelFiles: {}, musicEnabled: { false })
        model.selectScope(.history)
        #expect(model.item(forKey: "1")?.id == bound.id)
        #expect(model.item(forKey: "2")?.id == next.id)

        delegate.performBackgroundShortcut(.history(config.id))
        let opened = try #require(delegate.windowControllers.first { $0.appState.id == config.id })
        delegate.summonHistoryItem(id: config.id)
        let matching = delegate.windowControllers.filter { $0.appState.id == config.id }
        #expect(matching.count == 1)
        #expect(matching.first === opened)
        opened.close()
        delegate.summonHistoryItem(id: config.id)
        let reopened = try #require(delegate.windowControllers.first { $0.appState.id == config.id })
        #expect(reopened !== opened)
        #expect(reopened.appState.text == config.text)
    }

    @Test @MainActor func overviewAlertsKeepBackgroundVisibleAndCompleteAsSheets() async throws {
        let screen = try #require(NSScreen.main)
        let model = FoilExposeModel(items: [], historyItems: [], fileSearch: { _, _ in }, cancelFiles: {}, musicEnabled: { false })
        let panel = FoilExposeController.makePanel(for: screen, model: model)
        panel.makeKeyAndOrderFront(nil)
        defer { panel.close() }
        let clear = NSAlert()
        clear.messageText = "Clear"
        clear.addButton(withTitle: "Cancel")
        clear.addButton(withTitle: "Clear")
        let failure = NSAlert()
        failure.messageText = "Failure"
        for alert in [HistoryManager.pinnedDeletionAlert(), FoilTitleEditing.makeAlert(title: "Title"), clear, failure] {
            let presentation = Task { await FoilExposeController.presentAlert(alert, on: panel) }
            for _ in 0..<100 where panel.attachedSheet == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(panel.attachedSheet === alert.window)
            #expect(alert.window.sheetParent === panel)
            #expect(panel.isVisible)
            #expect(alert.window.level.rawValue >= panel.level.rawValue)
            panel.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
            #expect(await presentation.value == .alertFirstButtonReturn)
            #expect(panel.isVisible)
        }
        panel.orderOut(nil)
        #expect(await FoilExposeController.presentAlert(NSAlert(), on: panel) == .cancel)
    }

    @Test @MainActor func historyInformationUsesSnapshotWithoutRestoringFoil() async throws {
        let delegate = AppDelegate()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
            window.close()
        }
        var config = WindowConfig(id: UUID(), text: "Saved body")
        config.customTitle = "Snapshot history"
        config.windowFrame = NSStringFromRect(NSRect(x: 0, y: 0, width: 320, height: 240))
        delegate.showFoilInformation(config: config, state: nil, window: window)
        for _ in 0..<100 where window.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sheet = try #require(window.attachedSheet)
        func text(in view: NSView) -> [String] {
            (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap { text(in: $0) }
        }
        let values = text(in: try #require(sheet.contentView))
        #expect(values.contains("Snapshot history"))
        #expect(values.contains("320 × 240 pt"))
        #expect(delegate.windowControllers.isEmpty)
    }

    @Test @MainActor func helpDocumentsReuseTheirOpenFoilsAndRefreshContent() throws {
        let delegate = AppDelegate()
        defer {
            for controller in delegate.windowControllers {
                HistoryManager.shared.removeFromHistory(controller.appState.toConfig())
                controller.close()
            }
        }
        delegate.showKeyboardShortcutsOverviewAction()
        let shortcuts = try #require(delegate.windowControllers.first)
        let shortcutsID = shortcuts.appState.id
        delegate.showSupportedContentOverviewAction()
        let content = try #require(delegate.windowControllers.last)
        let contentID = content.appState.id
        #expect(shortcuts !== content)
        #expect(delegate.windowControllers.count == 2)
        shortcuts.appState.text = "Outdated shortcuts"
        shortcuts.hideFoil()
        delegate.showKeyboardShortcutsOverviewAction()
        #expect(delegate.windowControllers.count == 2)
        #expect(shortcuts.appState.id == shortcutsID)
        #expect(shortcuts.appState.text == KeyboardShortcutsOverview.markdown())
        #expect(shortcuts.window?.isVisible == true)
        content.appState.text = "Outdated content"
        content.hideFoil()
        delegate.showSupportedContentOverviewAction()
        #expect(delegate.windowControllers.count == 2)
        #expect(content.appState.id == contentID)
        #expect(content.appState.text == SupportedContentOverview.markdown())
        #expect(content.window?.isVisible == true)
    }

    @Test @MainActor func supportedContentShowsCurrentOpeningShortcuts() {
        let custom = KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .option])
        let text = SupportedContentOverview.markdown { definition in
            definition.id == "file.openClipboardContent" ? custom : definition.defaultShortcut
        }
        #expect(!text.contains("⌘L"))
        #expect(text.components(separatedBy: "⌥⌘J").count == 4)
        #expect(!text.contains("{{"))
        let disabled = SupportedContentOverview.markdown { _ in nil }
        #expect(!disabled.contains("⌘L"))
        #expect(!disabled.contains("⌥⌘J"))
        #expect(!disabled.contains("()"))
        #expect(!disabled.contains("（）"))
        #expect(!disabled.contains("{{"))
        let camera = SupportedContentOverview.markdown { definition in
            definition.id == "file.openCamera" ? custom : nil
        }
        #expect(camera.components(separatedBy: "⌥⌘J").count == 2)
    }

    @Test @MainActor func supportedContentOverviewRestoresLatestDocument() {
        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openSupportedContentOverview()
        var config = state.toConfig()
        #expect(HistoryManager.shared.historyConfigs.contains { $0.id == config.id })
        #expect(config.sourceFingerprint == SupportedContentOverview.sourceFingerprint)
        #expect(state.isMarkdownPreview)
        #expect(state.text.contains(".epub"))
        #expect(state.text.contains(".swift"))
        #expect(!state.text.contains("{{"))
        config.originalImageName = "Old title.md"
        config.text = "Outdated document"
        let restored = AppState(config: config)
        #expect(restored.originalImageName == NSLocalizedString("Supported Content Overview", comment: "") + ".md")
        #expect(restored.text == SupportedContentOverview.markdown())
        #expect(restored.isMarkdownPreview)
        #expect(restored.id == config.id)
        state.loadConfig(config)
        #expect(state.text == SupportedContentOverview.markdown())
    }

    @Test @MainActor func menuImagesRemainVisibleOnMacOS27() {
        guard #available(macOS 27.0, *) else { return }
        let symbolItem = NSMenuItem(title: "Symbol", action: nil, keyEquivalent: "").withSymbol("folder")
        #expect(symbolItem.image != nil)
        #expect(symbolItem.preferredImageVisibility == .visible)

        let menu = NSMenu()
        let submenu = NSMenu()
        let parent = NSMenuItem(title: "Submenu", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.addItem(parent)
        let generatedItem = NSMenuItem(title: "Generated", action: nil, keyEquivalent: "")
        generatedItem.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        submenu.addItem(generatedItem)
        let delegate = AppDelegate()
        delegate.restoreMenuItemImages(Notification(name: NSMenu.didBeginTrackingNotification, object: menu))
        #expect(generatedItem.preferredImageVisibility == .visible)
        #expect(parent.preferredImageVisibility == .automatic)
    }

    @Test @MainActor func menuImagesAddedOrUpdatedAfterTrackingRemainVisible() {
        guard #available(macOS 27.0, *) else { return }
        let delegate = AppDelegate()
        delegate.installMenuImageVisibilityObservers()
        defer { NotificationCenter.default.removeObserver(delegate) }
        let menu = NSMenu()
        let favorite = NSMenuItem(title: "Favorite", action: nil, keyEquivalent: "")
        menu.addItem(favorite)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(favorite.preferredImageVisibility == .automatic)
        // 菜单开始跟踪时没有 image，随后由 SwiftUI 的更新过程补齐。
        favorite.image = NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)
        #expect(favorite.preferredImageVisibility == .visible)
        let rename = NSMenuItem(title: "Rename", action: nil, keyEquivalent: "")
        rename.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
        menu.addItem(rename)
        #expect(rename.preferredImageVisibility == .visible)
        // 同一菜单重用时图标和可见性可能被重新配置。
        favorite.preferredImageVisibility = .automatic
        favorite.image = NSImage(systemSymbolName: "bookmark.slash.fill", accessibilityDescription: nil)
        #expect(favorite.preferredImageVisibility == .visible)
        // 动态子菜单中的延迟图标也走同一修正入口。
        let submenu = NSMenu()
        rename.submenu = submenu
        let child = NSMenuItem(title: "Child", action: nil, keyEquivalent: "")
        submenu.addItem(child)
        child.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
        #expect(child.preferredImageVisibility == .visible)
        delegate.restoreMenuItemImages(Notification(name: NSMenu.didChangeItemNotification, object: menu,
                                                    userInfo: ["NSMenuItemIndex": -1]))
        #expect(favorite.preferredImageVisibility == .visible)
    }

    @Test @MainActor func globalIncognitoClipboardShortcutCanBeConfiguredIndependently() throws {
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "global.openClipboardIncognito"))
        let store = KeyboardShortcutStore.shared
        let previous = store.shortcut(for: definition)
        let customized = store.isCustomized(definition)
        let ordinary = store.shortcut(forID: "global.openClipboardContent")
        defer {
            if customized { store.setShortcut(previous, for: definition) }
            else { store.reset(definition) }
        }
        #expect(definition.defaultShortcut == nil)
        #expect(store.reset(definition))
        #expect(store.shortcut(for: definition) == nil)
        let custom = KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .control, .shift, .option])
        #expect(store.setShortcut(custom, for: definition))
        #expect(store.shortcut(for: definition) == custom)
        #expect(store.shortcut(forID: "global.openClipboardContent") == ordinary)
        #expect(store.validationMessage(IncognitoOpening.clipboardShortcut, for: definition) == nil)
        #expect(KeyboardShortcutsOverview.markdown().contains(custom.displayString))
        #expect(store.setShortcut(nil, for: definition))
        #expect(store.shortcut(for: definition) == nil)
        #expect(store.reset(definition))
        #expect(store.shortcut(for: definition) == nil)
    }

    @Test func globalAndFileShortcutGroups() throws {
        #expect(KeyboardShortcutCatalog.sections.prefix(2) == [.global, .opening])
        #expect(KeyboardShortcutCatalog.global.map(\.id) == ["window.showAllFoils", "global.openClipboardContent", "global.openClipboardIncognito"])
        #expect(KeyboardShortcutCatalog.global.last?.defaultShortcut == nil)
        #expect(!KeyboardShortcutCatalog.window.contains { $0.id == "window.showAllFoils" })
        #expect(KeyboardShortcutCatalog.openClipboardContent.defaultShortcut ==
                KeyboardShortcut(keyEquivalent: "v", modifiers: [.command, .shift]))
        let ids = KeyboardShortcutCatalog.sections.flatMap { $0.definitions.map(\.id) }
        #expect(Set(ids).count == ids.count)
        let camera = try #require(KeyboardShortcutCatalog.definition(withID: "file.openCamera"))
        #expect(camera.titleKey == "Open Camera")
        #expect(camera.defaultShortcut == nil)
        #expect(KeyboardShortcutCatalog.opening.contains { $0.id == "file.openCamera" })
    }

    @Test func shortcutsAreGroupedByPurpose() {
        #expect(KeyboardShortcutCatalog.sections == [.global, .opening, .file, .go, .view, .image, .web, .playback, .window, .history])
        #expect(KeyboardShortcutCatalog.image.map(\.id) == [
            "edit.extractText", "edit.extractImageSubject", "view.selectColor", "view.slideshow",
            "view.fitWindowToImage", "view.fitImageToWindowWidth"
        ])
        #expect(KeyboardShortcutCatalog.web.map(\.id) == [
            "file.openInBrowser", "file.copyURL", "view.captureImage"
        ])
        #expect(KeyboardShortcutCatalog.go.suffix(2).map(\.id) == ["view.toggleNavigator", "view.moveNavigatorSide"])
        #expect(KeyboardShortcutCatalog.definition(withID: "view.toggleFullScreen")?.titleKey == "Shortcut Toggle Full Screen")
        #expect(KeyboardShortcutCatalog.definition(withID: "edit.extractImageSubject")?.noteKey == "Shortcut Scope Detected Image Subject")
    }

    @MainActor
    @Test func hidingOneFoilKeepsOtherFoilsVisibleAndCanBeRestored() throws {
        let first = FloatingWindowController(appState: AppState())
        let second = FloatingWindowController(appState: AppState())
        defer { first.close(); second.close() }
        let firstWindow = try #require(first.window)
        let secondWindow = try #require(second.window)
        firstWindow.orderFront(nil)
        secondWindow.orderFront(nil)
        first.hideFoil()
        #expect(!firstWindow.isVisible)
        #expect(secondWindow.isVisible)
        first.showWindow(nil)
        firstWindow.makeKeyAndOrderFront(nil)
        #expect(firstWindow.isVisible)
    }

    @MainActor
    @Test func shortcutOverviewRegeneratesOnHistoryRestore() async throws {
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "file.openClipboardContent"))
        let store = KeyboardShortcutStore.shared
        let previous = store.shortcut(for: definition)
        let customized = store.isCustomized(definition)
        let state = AppState()
        defer {
            if customized { store.setShortcut(previous, for: definition) }
            else { store.reset(definition) }
            HistoryManager.shared.removeFromHistory(state.toConfig())
        }
        store.reset(definition)
        state.openKeyboardShortcutsOverview()
        let config = state.toConfig()
        #expect(config.sourceFingerprint == KeyboardShortcutsOverview.sourceFingerprint)
        #expect(HistoryManager.shared.historyConfigs.contains { $0.id == config.id })
        store.setShortcut(KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .control]), for: definition)
        let restored = AppState(config: config)
        #expect(restored.text.contains("| ⇧⌘V | \(KeyboardShortcutsOverview.changedKeyStart)⌃⌘J\(KeyboardShortcutsOverview.changedKeyEnd) |"))
        #expect(restored.isMarkdownPreview)
        #expect(restored.id == config.id)
        store.setShortcut(nil, for: definition)
        state.loadConfig(config)
        #expect(state.text != restored.text)
        #expect(!state.text.contains("| ⇧⌘V | ⌃⌘J |"))
        let none = NSLocalizedString("Shortcut Overview Unassigned", comment: "")
        #expect(state.text.contains("| ⇧⌘V | \(KeyboardShortcutsOverview.changedKeyStart)\(none)\(KeyboardShortcutsOverview.changedKeyEnd) |"))
        store.setShortcut(definition.defaultShortcut, for: definition)
        #expect(KeyboardShortcutsOverview.markdown().contains("| ⇧⌘V | ⇧⌘V |"))
        restored.updateRenderedMarkdown()
        for _ in 0..<200 {
            if restored.renderedMarkdown.string.contains("⌃⌘J") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let keyRange = (restored.renderedMarkdown.string as NSString).range(of: "⌃⌘J")
        #expect(keyRange.location != NSNotFound)
        let color = try #require(restored.renderedMarkdown.attribute(.foregroundColor, at: keyRange.location, effectiveRange: nil) as? NSColor)
        #expect(color == NSColor.systemRed)
        #expect(!restored.renderedMarkdown.string.contains(KeyboardShortcutsOverview.changedKeyStart))
        #expect(state.text.contains("⌘W"))
        #expect(!state.text.contains("{{"))
    }

    @Test func indicesZeroThroughNineMapToDigits() {
        #expect(FoilExposeShortcut.key(forIndex: 0) == "1")
        #expect(FoilExposeShortcut.key(forIndex: 4) == "5")
        #expect(FoilExposeShortcut.key(forIndex: 8) == "9")
        #expect(FoilExposeShortcut.key(forIndex: 9) == "0")
    }

    @Test func indicesTenThroughTwentyNineMapToLettersSkippingNavigationKeys() {
        #expect(FoilExposeShortcut.key(forIndex: 10) == "C")
        #expect(FoilExposeShortcut.key(forIndex: 11) == "D")
        #expect(FoilExposeShortcut.key(forIndex: 17) == "L")
        #expect(FoilExposeShortcut.key(forIndex: 19) == "O")
        #expect(FoilExposeShortcut.key(forIndex: 20) == "Q")
        #expect(FoilExposeShortcut.key(forIndex: 29) == "Z")
        for index in 10..<30 {
            let key = FoilExposeShortcut.key(forIndex: index)?.lowercased() ?? ""
            #expect(!FoilExposeShortcut.reservedLetters.contains(key))
        }
    }

    @Test func indexThirtyAndBeyondHaveNoShortcut() {
        #expect(FoilExposeShortcut.key(forIndex: 30) == nil)
        #expect(FoilExposeShortcut.key(forIndex: 100) == nil)
    }

    @Test func negativeIndicesHaveNoShortcut() {
        #expect(FoilExposeShortcut.key(forIndex: -1) == nil)
        #expect(FoilExposeShortcut.key(forIndex: -9) == nil)
    }

    @Test func allAssignedShortcutsAreUnique() {
        let keys = (0..<30).compactMap { FoilExposeShortcut.key(forIndex: $0) }
        #expect(keys.count == 30)
        #expect(Set(keys).count == 30)
    }

    @Test @MainActor func returnOpensDirectPathAndURLFromTheScopeDropdown() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("expose-return-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Return Target.txt")
        try Data("path".utf8).write(to: file)

        let controller = FoilExposeController.shared
        let previousModel = controller.model
        defer { controller.model = previousModel }
        let model = FoilExposeModel(items: [], historyItems: [], fileSearch: { _, _ in },
                                    cancelFiles: {}, cameraAvailable: { false }, musicEnabled: { false })
        controller.model = model

        var openedFile: URL?
        var openedURL: URL?
        var selectedItem = false
        model.onOpenFile = { openedFile = $0 }
        model.onOpenURL = { openedURL = $0 }
        model.onSelect = { _ in selectedItem = true }

        let returnEvent = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        model.searchText = "'\(file.path)'"
        #expect(controller.handleKeyEvent(returnEvent) == nil)
        #expect(openedFile?.path == file.path)
        #expect(!selectedItem)

        model.searchText = "example.com"
        #expect(controller.handleKeyEvent(returnEvent) == nil)
        #expect(openedURL?.absoluteString == "https://example.com")
        #expect(!selectedItem)
        model.stopFileSearch()
    }
}
