import AppKit
import Testing
import Darwin
import SwiftTerm
@testable import foofoil

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct TerminalFoilTests {
    @Test func terminalThumbnailCapturesOnlyAfterVisualChanges() throws {
        let view = FoilTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        #expect(view.thumbnail() == nil)
        let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }

        let first = try #require(view.thumbnail())
        #expect(max(first.width, first.height) == HistoryThumbnailGenerator.pixelSize)
        #expect(view.thumbnail() === first)

        view.dataReceived(slice: Array("foofoil thumbnail".utf8)[...])
        view.dataReceived(slice: Array(" updated".utf8)[...])
        let updated = try #require(view.thumbnail())
        #expect(updated !== first)
        #expect(updated.dataProvider?.data != first.dataProvider?.data)
        #expect(view.thumbnail() === updated)

        view.setFrameSize(NSSize(width: 600, height: 460))
        let resized = try #require(view.thumbnail())
        #expect(resized.width == 600)
        #expect(view.thumbnail() === resized)

        let lines = (0..<100).map { "line \($0)\r\n" }.joined()
        view.dataReceived(slice: Array(lines.utf8)[...])
        let bottom = try #require(view.thumbnail())
        view.scroll(toPosition: 0)
        let scrolled = try #require(view.thumbnail())
        #expect(scrolled.dataProvider?.data != bottom.dataProvider?.data)
        #expect(view.thumbnail() === scrolled)
    }

    @Test(arguments: [false, true])
    func closingTerminalSavesThumbnailOnlyForRegularHistory(isIncognito: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(isIncognito: isIncognito)
        let thumbnailURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil/Thumbnails/\(state.id.uuidString).heic")
        defer {
            if let config = HistoryRepository.shared.config(id: state.id) {
                HistoryManager.shared.removeFromHistory(config)
            }
            try? FileManager.default.removeItem(at: thumbnailURL)
        }
        state.prepareTerminal(.init(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "printf terminal-thumbnail-ready"), start: true)
        let session = try #require(state.terminalSession)
        defer { session.stop() }
        let controller = FloatingWindowController(appState: state)
        let window = try #require(controller.window)
        window.contentView = session.view
        try await waitFor {
            String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self)
                .contains("terminal-thumbnail-ready")
        }

        #expect(!FileManager.default.fileExists(atPath: thumbnailURL.path))
        controller.closeWithoutTerminalPrompt()
        await session.stop().value

        let path = HistoryRepository.shared.config(id: state.id)?.thumbnailPath
        if isIncognito {
            #expect(path == nil)
            #expect(!FileManager.default.fileExists(atPath: thumbnailURL.path))
        } else {
            #expect(path == thumbnailURL.path)
            let savedPath = try #require(path)
            let image = try #require(NSImage(contentsOfFile: savedPath))
            #expect(image.size.width > 0)
        }
    }

    @Test func ordinaryShellWheelStillScrollsLocalHistory() throws {
        let view = FoilTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        view.feed(text: (0..<100).map { "line \($0)\r\n" }.joined())
        let before = view.getTerminal().getTopVisibleRow()
        let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
            wheel1: 1, wheel2: 0, wheel3: 0))
        #expect(view.handleTerminalPointerEvent(try #require(NSEvent(cgEvent: cg))))
        #expect(view.getTerminal().getTopVisibleRow() < before)
    }

    @Test func tuiWheelReportsBothDirectionsThroughPTY() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let captured = root.appendingPathComponent("mouse-bytes")
        let session = TerminalSession(configuration: .init(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "stty raw -echo; printf '\\033[?1049h\\033[?1003h\\033[?1006hMOUSE_READY'; cat > \(TerminalBootstrap.quote(captured.path))"))
        defer { session.stop() }
        session.start()
        try await waitFor { String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains("MOUSE_READY") }
        func wheel(_ delta: Int32, shift: Bool = false) throws -> NSEvent {
            let cg = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                wheel1: delta, wheel2: 0, wheel3: 0))
            if shift { cg.flags = .maskShift }
            return try #require(NSEvent(cgEvent: cg))
        }
        #expect(session.view.handleTerminalPointerEvent(try wheel(1)))
        #expect(session.view.handleTerminalPointerEvent(try wheel(-1)))
        try await waitFor { ((try? Data(contentsOf: captured).count) ?? 0) >= 18 }
        let bytes = try String(contentsOf: captured, encoding: .utf8)
        #expect(bytes.contains("\u{1b}[<64;"))
        #expect(bytes.contains("\u{1b}[<65;"))
        #expect(bytes.filter { $0 == "M" }.count == 2)
        let before = try Data(contentsOf: captured)
        #expect(session.view.handleTerminalPointerEvent(try wheel(1, shift: true)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(try Data(contentsOf: captured) == before)
        session.view.feed(text: "\u{1b}[?1002h")
        let drag = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 20, y: 20),
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(session.view.handleTerminalPointerEvent(drag))
        try await waitFor { (try? String(contentsOf: captured, encoding: .utf8).contains("\u{1b}[<32;")) == true }
    }

    @Test func shiftSelectionSurvivesModifierReleaseAndRemoteClipboardWorks() throws {
        let state = AppState(isIncognito: true)
        state.prepareTerminal(.init(), start: false)
        let controller = FloatingWindowController(appState: state)
        defer { controller.closeWithoutTerminalPrompt() }
        let view = try #require(state.terminalSession?.view)
        let window = try #require(controller.window)
        window.contentView = view
        defer { window.contentView = nil }
        view.feed(text: "copy this terminal text\r\n\u{1b}[?1003h\u{1b}[?1006h")
        func pointer(_ type: NSEvent.EventType, x: CGFloat, shift: Bool) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: view.frame.height - 12),
                modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        window.sendEvent(try pointer(.leftMouseDown, x: 20, shift: true))
        #expect(view.hasLocalSelectionGesture)
        window.sendEvent(try pointer(.leftMouseDragged, x: 2, shift: false))
        window.sendEvent(try pointer(.leftMouseDragged, x: 150, shift: false))
        window.sendEvent(try pointer(.leftMouseUp, x: 150, shift: false))
        #expect(!view.hasLocalSelectionGesture)
        #expect(view.allowMouseReporting)
        let board = NSPasteboard.general
        let saved = board.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            board.clearContents()
            board.writeObjects(saved.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            })
        }
        view.copy(view)
        #expect(board.string(forType: .string)?.contains("copy this") == true)
        let remoteText = "远端 OpenCode clipboard"
        let osc = "\u{1b}]52;c;" + Data(remoteText.utf8).base64EncodedString() + "\u{7}"
        for byte in osc.utf8 { view.dataReceived(slice: [byte][...]) }
        #expect(board.string(forType: .string) == remoteText)
        let stTerminated = "\u{1b}]52;;" + Data("ST clipboard".utf8).base64EncodedString() + "\u{1b}\\"
        view.dataReceived(slice: Array(stTerminated.utf8)[...])
        #expect(board.string(forType: .string) == "ST clipboard")
    }

    @Test func markedInputTracksUTF16ReplacementAndCandidateGeometry() throws {
        let view = FoilTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let absent = NSRange(location: NSNotFound, length: 0)
        let originalSubviewCount = view.subviews.count
        view.setMarkedText(NSAttributedString(string: "你😀"), selectedRange: NSRange(location: 3, length: 0), replacementRange: absent)
        #expect(view.hasMarkedText())
        #expect(view.markedRange() == NSRange(location: 0, length: 3))
        #expect(view.selectedRange() == NSRange(location: 3, length: 0))
        view.setMarkedText("好", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 1, length: 2))
        #expect(view.markedRange() == NSRange(location: 0, length: 2))
        #expect(view.selectedRange() == NSRange(location: 2, length: 0))
        #expect(view.subviews.count == originalSubviewCount + 1)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            view.viewDidChangeEffectiveAppearance()
            #expect(view.hasMarkedText())
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let preview = NSImage(size: view.bounds.size)
            preview.addRepresentation(bitmap)
            Attachment.record(preview, named: "Terminal marked input \(name.rawValue)", as: .png)
        }
        var actual = absent
        #expect(view.attributedSubstring(forProposedRange: NSRange(location: 0, length: 99), actualRange: &actual)?.string == "你好")
        #expect(actual == NSRange(location: 0, length: 2))
        let start = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let end = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: &actual)
        #expect(end.minX > start.minX)
        #expect(end.height > 0 && end.origin.x.isFinite && end.origin.y.isFinite)
        #expect(actual == view.selectedRange())
        #expect(view.firstRect(forCharacterRange: view.markedRange(), actualRange: nil).width > 1)
        view.setMarkedText("", selectedRange: .init(location: 0, length: 0), replacementRange: absent)
        #expect(!view.hasMarkedText())
        #expect(view.markedRange() == absent)
    }

    @Test func compositionPreventsNegotiatedSpecialKeyEncoding() throws {
        let view = FoilTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        view.dataReceived(slice: Array("\u{1b}[>1u".utf8)[...])
        let events = try [("", UInt16(123)), ("\r", UInt16(36)), ("", UInt16(53))].map { key, code in
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code))
        }
        for event in events { #expect(view.terminalKeyEncoding(for: event) != nil) }
        view.setMarkedText("ni", selectedRange: .init(location: 2, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        for event in events { #expect(view.terminalKeyEncoding(for: event) == nil) }
        view.setMarkedText("", selectedRange: .init(location: 0, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        for event in events { #expect(view.terminalKeyEncoding(for: event) != nil) }
    }

    @Test func compositionOnlySendsCommittedTextToPTY() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let captured = root.appendingPathComponent("composition-bytes")
        let session = TerminalSession(configuration: .init(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "stty raw -echo; printf 'COMPOSITION_READY'; dd bs=1 count=10 > \(TerminalBootstrap.quote(captured.path)) 2>/dev/null; printf 'COMPOSITION_DONE'; stty sane"))
        defer { session.stop() }
        session.start()
        try await waitFor { String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains("COMPOSITION_READY") }
        let view = session.view
        let absent = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("ni", selectedRange: .init(location: 2, length: 0), replacementRange: absent)
        try await Task.sleep(for: .milliseconds(100))
        #expect((try? Data(contentsOf: captured).count) == 0)
        view.insertText(NSAttributedString(string: "中文"), replacementRange: absent)
        #expect(!view.hasMarkedText())
        view.setMarkedText("好", selectedRange: .init(location: 1, length: 0), replacementRange: absent)
        view.unmarkText()
        view.unmarkText()
        view.setMarkedText("discard", selectedRange: .init(location: 7, length: 0), replacementRange: absent)
        view.setMarkedText("", selectedRange: .init(location: 0, length: 0), replacementRange: absent)
        view.insertText("!", replacementRange: absent)
        try await waitFor { String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("COMPOSITION_DONE") }
        #expect(try Data(contentsOf: captured) == Data("中文好!".utf8))
    }

    private final class MenuTarget: NSObject {
        var invoked = false
        @objc func move(_ sender: Any?) { invoked = true }
    }

    @Test func historyMenuShowsTerminalNavigator() async throws {
        let state = AppState(isIncognito: true)
        state.terminalSession = TerminalSession(configuration: .init(), previousOutput: "retained output")
        state.setNavigatorPanelVisibilityMode(.hidden)
        let controller = FloatingWindowController(appState: state)
        let window = try #require(controller.window)
        defer { controller.closeWithoutTerminalPrompt() }
        window.orderFront(nil)
        let delegate = AppDelegate()
        delegate.windowControllers = [controller]
        delegate.activeWindowProvider = { controller.window }
        let item = NSMenuItem(title: "", action: #selector(AppDelegate.toggleTerminalHistoryAction), keyEquivalent: "")
        #expect(delegate.validateMenuItem(item))
        #expect(!controller.isNavigatorPanelVisible)
        delegate.toggleTerminalHistoryAction()
        try await waitFor { controller.isNavigatorPanelVisible }
        #expect(state.navigatorPanelVisibilityMode == .always)
        delegate.toggleTerminalHistoryAction()
        try await waitFor { !controller.isNavigatorPanelVisible }
        #expect(state.navigatorPanelVisibilityMode == .hidden)
        #expect(state.terminalSession?.previousHistory.first?.output == "retained output")
    }

    @Test func terminalHistoryConfirmationKeepsHoverSidebarVisibleWithoutFocus() async throws {
        let state = AppState(isIncognito: true)
        state.terminalSession = TerminalSession(configuration: .init(), previousOutput: "retained output")
        let controller = FloatingWindowController(appState: state)
        defer { controller.closeWithoutTerminalPrompt() }
        let window = try #require(controller.window)
        window.orderFront(nil)
        controller.navigatorHoverActiveOverride = { false }
        state.setNavigatorPanelVisibilityMode(.onHover)
        state.isNavigatorPanelExplicitlyVisible = false

        state.isTerminalHistoryConfirmationPresented = true
        try await waitFor("An open confirmation keeps the sidebar visible after focus leaves") {
            controller.isNavigatorPanelVisible
        }

        state.isTerminalHistoryConfirmationPresented = false
        try await waitFor("Dismissing the confirmation restores hover-based visibility") {
            !controller.isNavigatorPanelVisible
        }
        #expect(state.navigatorPanelVisibilityMode == .onHover)

        let fullScreen = AppState(isIncognito: true)
        fullScreen.terminalSession = state.terminalSession
        fullScreen.setNavigatorPanelVisibilityMode(.onHover)
        fullScreen.isNavigatorPanelExplicitlyVisible = false
        fullScreen.isFullScreen = true
        fullScreen.isTerminalHistoryConfirmationPresented = true
        #expect(fullScreen.isFullScreenNavigatorVisible)
        fullScreen.isTerminalHistoryConfirmationPresented = false
        #expect(!fullScreen.isFullScreenNavigatorVisible)
    }

    @Test func menuShortcutsReachMenuWithTerminalFocus() throws {
        _ = NSApplication.shared
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }
        let state = AppState(isIncognito: true)
        state.prepareTerminal(.init(), start: false)
        let controller = FloatingWindowController(appState: state)
        defer { controller.close() }
        let window = try #require(controller.window)
        let session = try #require(state.terminalSession)
        window.contentView = session.view
        window.makeFirstResponder(session.view)
        #expect(window.firstResponder === session.view)
        let definitions = KeyboardShortcutCatalog.window.filter { $0.id.hasPrefix("window.") }
            + [try #require(KeyboardShortcutCatalog.definition(withID: "terminal.clear"))]
        for definition in definitions {
            let shortcut = try #require(KeyboardShortcutStore.shared.shortcut(for: definition))
            let target = MenuTarget()
            let menu = NSMenu()
            menu.autoenablesItems = false
            let item = NSMenuItem(title: definition.id, action: #selector(MenuTarget.move(_:)), keyEquivalent: shortcut.keyEquivalent)
            item.keyEquivalentModifierMask = shortcut.modifiers
            item.target = target
            menu.addItem(item)
            NSApp.mainMenu = menu
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shortcut.modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: shortcut.keyEquivalent, charactersIgnoringModifiers: shortcut.keyEquivalent,
                isARepeat: false, keyCode: 0))
            #expect(window.performKeyEquivalent(with: event))
            #expect(target.invoked, "\(definition.id) should reach the window menu")
        }
    }

    @Test(arguments: [false, true])
    func negotiatedControlKeysReachPTYAndRestoreLegacyInput(enhanced: Bool) async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let captured = root.appendingPathComponent("keys")
        let restored = root.appendingPathComponent("restored")
        let expected = enhanced ? "\u{1b}[109;5u\r\u{1b}[120;5um\u{1b}[105;5u\t" : "\r\r\u{18}m\t\t"
        let enable = enhanced ? "\\033[>1u" : ""
        let state = AppState(isIncognito: true)
        state.prepareTerminal(.init(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "stty raw -echo; printf '\(enable)KEYBOARD_READY'; dd bs=1 count=\(expected.utf8.count) > \(TerminalBootstrap.quote(captured.path)) 2>/dev/null; printf '\\033[<uKEYBOARD_RESTORED'; dd bs=1 count=2 > \(TerminalBootstrap.quote(restored.path)) 2>/dev/null; stty sane"), start: false)
        let controller = FloatingWindowController(appState: state)
        let session = try #require(state.terminalSession)
        defer { session.stop(); controller.closeWithoutTerminalPrompt() }
        let window = try #require(controller.window)
        window.contentView = session.view
        window.makeFirstResponder(session.view)
        session.start()
        func screenContains(_ text: String) -> Bool {
            String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains(text)
        }
        try await waitFor { screenContains("KEYBOARD_READY") }
        func send(_ key: String, code: UInt16, control: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: control ? .control : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try send("m", code: 46, control: true)
        try send("\r", code: 36)
        try send("x", code: 7, control: true)
        try send("m", code: 46)
        try send("i", code: 34, control: true)
        try send("\t", code: 48)
        try await waitFor { screenContains("KEYBOARD_RESTORED") }
        #expect(try Data(contentsOf: captured) == Data(expected.utf8))
        try send("m", code: 46, control: true)
        try send("\r", code: 36)
        try await waitFor { (try? Data(contentsOf: restored).count) == 2 }
        #expect(try Data(contentsOf: restored) == Data([13, 13]))
    }

    @Test func clearContentRemovesScreenAndScrollbackWithoutRemovingPreviousHistory() throws {
        let session = TerminalSession(configuration: .init(), previousOutput: "previous session marker")
        let view = session.view
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "terminal.clear"))
        #expect(definition.defaultShortcut == KeyboardShortcut(keyEquivalent: "k", modifiers: [.command]))
        view.feed(text: String(repeating: "scrollback marker\r\n", count: 100) + "old screen marker\r\n\u{1b}[32muser@host % \u{1b}[0mecho 中文\u{1b}[2D")
        #expect(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("scrollback marker"))
        let cursor = view.getTerminal().getCursorLocation()
        let prompt = try #require(view.getTerminal().getLine(row: cursor.y)).getData()
        view.scroll(toPosition: 0)
        session.clearContent()
        #expect(view.getTerminal().getCursorLocation().x == cursor.x)
        #expect(view.getTerminal().getCursorLocation().y == 0)
        let preserved = try #require(view.getTerminal().getLine(row: 0)).getData()
        #expect(preserved.map(\.debugDescription) == prompt.map(\.debugDescription))
        #expect(preserved.map(\.attribute) == prompt.map(\.attribute))
        #expect(preserved.map(\.width) == prompt.map(\.width))
        #expect(session.view === view)
        #expect(session.state == .waiting)
        #expect(session.previousOutput == "previous session marker")
        let text = String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self)
        #expect(!text.contains("scrollback marker"))
        #expect(!text.contains("old screen marker"))
        let inputLine = try #require(view.getTerminal().getLine(row: 0))
            .translateToString(trimRight: true, skipNullCellsFollowingWide: true,
                characterProvider: { view.getTerminal().getCharacter(for: $0) })
        #expect(inputLine == "user@host % echo 中文")
        session.clearContent()
        #expect(try #require(view.getTerminal().getLine(row: 0)).getData().map(\.debugDescription) == prompt.map(\.debugDescription))
        view.feed(text: "new output")
        #expect(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("new output"))
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("export FOIL_RC_LOADED=yes\n".utf8).write(to: root.appendingPathComponent(".zshrc"))
        return root
    }
    private func waitFor(_ message: Comment = "Terminal operation did not complete within 5 seconds",
                         _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition(), message)
    }

    @Test func documentStyleUpdatesTerminalWithoutReplacingItsBuffer() throws {
        let state = AppState(isIncognito: true)
        // 本测试验证颜色持久化；固定外观，避免浅色系统恢复时按设计镜像深色测试色。
        state.documentAppearance = .dark
        state.prepareTerminal(.init(), start: false)
        #expect(state.supportsContentBackgroundColor)
        #expect(state.supportsDocumentTextStyling)
        #expect(state.prefersMonospacedDocumentFonts)
        #expect(!state.supportsDocumentSpacing)
        #expect(state.documentFont(size: 14).isFixedPitch)
        #expect(state.documentFont(size: 14).fontName == (NSFont(name: "AndaleMono", size: 14) ?? DocumentFontCatalog.defaultCodeFont(size: 14)).fontName)
        state.documentFontName = "Menlo-Regular"
        state.textFontSize = 18
        state.backgroundColorHex = "#102030"
        state.textColorHex = "#DDEEFF"
        let session = try #require(state.terminalSession)
        session.view.feed(text: "style survivor\r\n")
        session.view.applyDocumentStyle(font: state.documentFont(size: 18),
            foregroundColor: state.documentTextColor, backgroundColor: state.contentBackgroundColor)
        #expect(session.view.font.fontName == "Menlo-Regular")
        #expect(session.view.font.pointSize == 18)
        let expectedBackgroundRed = UInt16(try #require(state.contentBackgroundColor?.usingColorSpace(.deviceRGB)).redComponent * 65535)
        #expect(session.view.getTerminal().backgroundColor.red == expectedBackgroundRed)
        #expect(session.view.nativeForegroundColor == state.documentTextColor)
        session.view.viewDidChangeEffectiveAppearance()
        #expect(session.view.getTerminal().backgroundColor.red == expectedBackgroundRed)
        #expect(String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains("style survivor"))
        let config = try JSONDecoder().decode(WindowConfig.self, from: JSONEncoder().encode(state.toConfig()))
        let restored = AppState(isIncognito: true)
        #expect(restored.loadConfig(config))
        #expect(restored.documentFontName == "Menlo-Regular")
        #expect(restored.textFontSize == 18)
        #expect(restored.contentBackgroundHex == "#102030")
        session.view.applyDocumentStyle(font: state.documentFont(size: 14), foregroundColor: nil, backgroundColor: nil)
        #expect(session.view.nativeForegroundColor == .textColor)
        #expect(session.view.nativeBackgroundColor == .textBackgroundColor)
    }

    @Test func previousOutputIsBoundedReadOnlyAndExcludedFromIncognito() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let launch = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path)
        let text = String(repeating: "旧会话 output\n", count: 800) + "retained marker\0"
        let bounded = TerminalSession.boundedScrollback(text)
        #expect(bounded.split(separator: "\n").count <= 500)
        #expect(!bounded.contains("\0"))
        let unicode = TerminalSession.boundedScrollback(String(repeating: "中文", count: 100_000))
        #expect(unicode.utf8.count <= 128 * 1_024)
        #expect(!unicode.contains("�"))
        let config = WindowConfig(id: UUID(), terminalConfiguration: launch, terminalScrollback: bounded)
        let database = try HistoryDatabase(databaseURL: root.appendingPathComponent("history.sqlite3"))
        try database.upsert(config)
        let stored = try #require(try database.config(id: config.id))
        #expect(stored.terminalScrollback == bounded)
        let restored = AppState()
        #expect(restored.loadConfig(stored))
        #expect(restored.terminalSession?.previousOutput == bounded)
        #expect(restored.toConfig().terminalHistory == TerminalHistoryRecord.legacy(bounded))
        defer { HistoryManager.shared.removeFromHistory(restored.toConfig()) }
        restored.saveState()
        #expect(HistoryRepository.shared.config(id: stored.id)?.terminalHistory == TerminalHistoryRecord.legacy(bounded))
        let view = try #require(restored.terminalSession?.view)
        #expect(!String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self).contains("retained marker"))
        let incognito = AppState(isIncognito: true)
        #expect(incognito.loadConfig(stored))
        #expect(incognito.terminalSession?.previousOutput == nil)
        #expect(incognito.toConfig().terminalHistory == nil)
    }

    @Test(arguments: ["/bin/zsh", "/bin/bash"])
    func terminalHistoryCapturesShellCommandsAndInsertsWithoutRunning(shell: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("run")
        let command = "printf '中' >> run"
        let session = TerminalSession(configuration: .init(shellPath: shell, workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HOME": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "PS1='ready> '; printf 'startup only\\n'"))
        let window = NSWindow(contentRect: session.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.view
        window.orderFront(nil)
        defer { window.close(); session.stop() }
        session.start()
        try await waitFor("Shell displays the ready prompt") { session.isAtShellPrompt }
        #expect(session.currentHistoryRecord?.commands.isEmpty != false)

        session.view.send(txt: command + "\r")
        try await waitFor("The command is preserved in the session") { session.isAtShellPrompt && session.currentHistoryRecord?.commands.count == 1 }
        let record = try #require(session.currentHistoryRecord)
        #expect(record.startedAt != nil)
        #expect(record.rows.contains { $0.command == command })
        #expect(record.output.contains("startup only"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "中")

        session.clearContent()
        session.clearContent()
        let cleared = try #require(session.currentHistoryRecord)
        #expect(cleared.id == record.id)
        #expect(cleared.commands.map(\.text) == [command])
        #expect(cleared.output.components(separatedBy: "startup only").count == 2)
        #expect(!String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains("startup only"))

        session.view.send(txt: "# tail" + String(repeating: "\u{1b}[D", count: 5))
        try await waitFor("The cursor is inside the existing input") {
            session.view.getTerminal().getCursorLocation().x == "ready> #".count
        }
        session.insertHistoryCommand(command)
        try await waitFor("History entry appears at the cursor") { session.currentHistoryRecord?.output.contains("#" + command + " tail") == true }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "中")
        #expect(window.firstResponder === session.view)
        if shell.hasSuffix("zsh") {
            let multiline = "echo first\necho second"
            #expect(session.canInsertHistoryCommand(multiline))
            session.view.send(txt: "\u{5}\u{15}")
            session.insertHistoryCommand(multiline)
            try await waitFor("Multiline paste stays in the editing buffer") { session.currentHistoryRecord?.output.contains("echo second") == true }
            #expect(session.currentHistoryRecord?.commands.count == 1)
        }
        session.view.send(txt: "\u{5}\u{15}" + command + "\r")
        try await waitFor("Enter runs the command after insertion") { session.isAtShellPrompt && (try? String(contentsOf: marker, encoding: .utf8)) == "中中" }

        session.view.send(txt: "sleep 30\r")
        #expect(!session.canInsertHistoryCommand(command))
        await session.stop().value
    }

    @Test(arguments: ["/bin/zsh", "/bin/bash"])
    func firstTerminalCommandIsDistinctFromIdenticalOutput(shell: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let command = #"printf '%s\n' "$FOIL_REPEAT""#
        let startup = shell.hasSuffix("zsh")
            ? #"PS1='ready> '; RPROMPT='right prompt'; setopt TRANSIENT_RPROMPT; preexec() { printf '%s\n' "$FOIL_REPEAT"; }"#
            : #"PS1='ready> '; printf '%s\n' "$FOIL_REPEAT""#
        let session = TerminalSession(configuration: .init(shellPath: shell, workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HOME": root.path, "HISTFILE": "/dev/null", "FOIL_REPEAT": command],
            startupCommands: startup))
        defer { session.stop() }
        session.start()
        try await waitFor { session.isAtShellPrompt }
        session.view.send(txt: command + "\r")
        try await waitFor("The first command is recorded at its echo") {
            session.isAtShellPrompt && session.currentHistoryRecord?.commands.count == 1
        }

        let record = try #require(session.currentHistoryRecord)
        #expect(record.rows.filter { $0.command != nil }.map { $0.text.trimmingCharacters(in: .whitespaces) } == ["ready> " + command])
        let outputs = record.rows.filter { $0.text == command }
        #expect(outputs.count == 2)
        #expect(outputs.allSatisfy { $0.command == nil })

        session.view.getTerminal().resize(cols: 24, rows: 10)
        let resized = try #require(session.currentHistoryRecord)
        #expect(resized.commands.map(\.text) == [command])
        #expect(resized.rows.filter { $0.command != nil }.count == 1)
    }

    @Test func legacyCommandAnchorDoesNotAddButtonToOutput() throws {
        let data = Data(#"{"id":"old","output":"ordinary output","commands":[{"line":0,"text":"echo saved","isEchoed":true}]}"#.utf8)
        let record = try JSONDecoder().decode(TerminalHistoryRecord.self, from: data)
        #expect(record.rows.map(\.text) == ["echo saved", "ordinary output"])
        #expect(record.rows.map(\.command) == ["echo saved", nil])
    }

    @Test func terminalHistoryRepairsLegacyArrowPromptRowsWithoutRepeatingCommands() throws {
        let data = Data(#"""
        {"id":"old","output":"➜  ~ cd        \n➜  ~ cd pwk/foofoil/foofoil \n➜  foofoil git:(main) ✗ ls\nAgentCLI      foofoilTests\nls","commands":[{"line":0,"text":"cd"},{"line":1,"text":"cd pwk/foofoil/foofoil"},{"line":2,"text":"ls"}]}
        """#.utf8)
        let record = try JSONDecoder().decode(TerminalHistoryRecord.self, from: data)
        #expect(record.rows.map(\.text) == record.lines)
        #expect(record.rows.map(\.command) == ["cd", "cd pwk/foofoil/foofoil", "ls", nil, nil])

        let draft = TerminalHistoryRecord(id: "draft", startedAt: nil, output: "➜  ~ lscd")
        #expect(draft.rows.map(\.command) == [nil])
        #expect(TerminalHistoryRecord.prefixBeforeEcho("ls", in: "➜  ~ ls     ") == "➜  ~ ")
        #expect(TerminalHistoryRecord.prefixBeforeEcho("ls", in: "➜  ~ foofoills     ") == nil)
    }

    @Test func terminalHistoryKeepsLegacyReplayOffAmbiguousAndOverwrittenRows() {
        let ambiguous = TerminalHistoryRecord(id: "ambiguous", startedAt: nil, output: "❯ ls\n❯ ls",
            commands: [.init(line: 1, text: "ls")])
        #expect(ambiguous.rows.map(\.command) == [nil, "ls", nil])

        let overwritten = TerminalHistoryRecord(id: "overwritten", startedAt: nil, output: "❯ ls",
            commands: [.init(line: 0, text: "ls", isConfirmedEcho: false)])
        #expect(overwritten.rows.map(\.command) == ["ls", nil])
    }

    @Test func terminalHistoryRoundTripsSessionsAndTrimsOldestRows() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = TerminalHistoryRecord(id: "older", startedAt: .distantPast,
            output: "drop me\n" + String(repeating: "line\n", count: 497) + "keep me",
            commands: [.init(line: 0, text: "drop me", isConfirmedEcho: true), .init(line: 498, text: "keep me", isConfirmedEcho: true)])
        let newer = TerminalHistoryRecord(id: "newer", startedAt: .distantFuture, output: "new\ntext")
        let history = TerminalHistoryRecord.bounded([older, newer])
        #expect(history.map(\.id) == ["newer", "older"])
        #expect(history.flatMap(\.lines).count == 500)
        #expect(history.last?.rows.last?.command == "keep me")
        #expect(history.last?.commands.count == 1)
        let config = WindowConfig(id: UUID(), terminalConfiguration: .init(), terminalHistory: history)
        let database = try HistoryDatabase(databaseURL: root.appendingPathComponent("history.sqlite3"))
        try database.upsert(config)
        #expect(try database.config(id: config.id)?.terminalHistory == history)
        #expect(try JSONDecoder().decode(WindowConfig.self, from: JSONEncoder().encode(config)).terminalHistory == history)
    }

    @Test func terminalTracksLightAndDarkAppearance() async throws {
        let session = TerminalSession(configuration: .init())
        let window = NSWindow(contentRect: session.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.view
        window.orderFront(nil)
        defer { window.close() }
        session.view.feed(text: "浮箔 terminal appearance\r\n\u{1b}[32mgreen \u{1b}[92mbright green \u{1b}[36mcyan \u{1b}[96mbright cyan\u{1b}[0m\r\n")
        for (name, light) in [(NSAppearance.Name.aqua, true), (.darkAqua, false)] {
            window.appearance = NSAppearance(named: name)
            try await Task.sleep(for: .milliseconds(50))
            let color = session.view.getTerminal().backgroundColor
            #expect(light ? color.red > 50_000 : color.red < 25_000)
            let bitmap = try #require(session.view.bitmapImageRepForCachingDisplay(in: session.view.bounds))
            session.view.cacheDisplay(in: session.view.bounds, to: bitmap)
            let image = NSImage(size: session.view.bounds.size)
            image.addRepresentation(bitmap)
            Attachment.record(image, named: light ? "Terminal light" : "Terminal dark", as: .png)
        }
    }

    @Test func userShellDoesNotInheritHostAgentMarkers() {
        let inherited = ["CODEX_CI": "1", "CODEX_THREAD_ID": "host-thread", "PATH": "/usr/local/bin:/usr/bin", "LANG": "en_US.UTF-8"]
        let cleaned = TerminalBootstrap.shellEnvironment(inheriting: inherited)
        #expect(cleaned["CODEX_CI"] == nil)
        #expect(cleaned["CODEX_THREAD_ID"] == nil)
        #expect(cleaned["PATH"] == inherited["PATH"])
        #expect(cleaned["LANG"] == inherited["LANG"])
        let explicit = TerminalBootstrap.shellEnvironment(inheriting: inherited, overrides: ["CODEX_CI": "1"])
        #expect(explicit["CODEX_CI"] == "1")
    }

    @Test func bashStartupIncludesSystemToolPaths() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let result = root.appendingPathComponent("bash-path")
        try "export FOIL_BASH_RC=loaded\n".write(to: root.appendingPathComponent(".bashrc"), atomically: true, encoding: .utf8)
        let session = TerminalSession(configuration: .init(shellPath: "/bin/bash", workingDirectory: root.path,
            environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"],
            startupCommands: "printf '%s\\n' \"$PATH\" \"$FOIL_BASH_RC\" > \(TerminalBootstrap.quote(result.path))"))
        defer { session.stop() }
        session.start()
        try await waitFor { FileManager.default.fileExists(atPath: result.path) }
        let lines = try String(contentsOf: result, encoding: .utf8).components(separatedBy: "\n")
        #expect(lines[0].components(separatedBy: ":").contains("/usr/local/bin"))
        #expect(lines[1] == "loaded")
    }

    @Test func loginStartupInitializesPathAndPreservesUserConfigurationOrder() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let redirected = root.appendingPathComponent("redirected", isDirectory: true)
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: false)
        // .zprofile 改写 ZDOTDIR 后，后续配置和启动命令仍须在同一个 Shell 中按顺序执行。
        try "FOIL_ORDER=env\n".write(to: root.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        try "FOIL_ORDER+=:profile\nZDOTDIR=\(TerminalBootstrap.quote(redirected.path))\n".write(to: root.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try "FOIL_ORDER+=:rc\n".write(to: redirected.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try "FOIL_ORDER+=:login\n".write(to: redirected.appendingPathComponent(".zlogin"), atomically: true, encoding: .utf8)
        let result = root.appendingPathComponent("login-result")
        let config = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["HOME": root.path, "ZDOTDIR": root.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            startupCommands: "printf '%s\\n' \"$FOIL_ORDER\" \"$ZDOTDIR\" \"$PATH\" \"$options[login]\" > \(TerminalBootstrap.quote(result.path))")
        let session = TerminalSession(configuration: config)
        defer { session.stop() }
        session.start()
        try await waitFor { FileManager.default.fileExists(atPath: result.path) }
        let lines = try String(contentsOf: result, encoding: .utf8).components(separatedBy: "\n")
        #expect(lines[0] == "env:profile:rc:login")
        #expect(lines[1] == redirected.path)
        #expect(lines[2].components(separatedBy: ":").contains("/usr/local/bin"))
        #expect(lines[3] == "on")
    }

    @Test func nativeStartupPreservesShellStateAndStopsBackgroundJobs() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let started = root.appendingPathComponent("started")
        let continued = root.appendingPathComponent("continued")
        let childFile = root.appendingPathComponent("child")
        let command = "export FOIL_TEST_EXPORT=ok\nFOIL_TEST_LOCAL=kept\ncd \(TerminalBootstrap.quote(root.path))\nprintf '%s:%s' \"$FOIL_RC_LOADED\" \"$FOIL_TEST_EXPORT\" > \(TerminalBootstrap.quote(started.path))\nsleep 60 &\nprintf '%s' $! > \(TerminalBootstrap.quote(childFile.path))\n"
        let config = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
                                                 environment: ["ZDOTDIR": root.path], startupCommands: command)
        let session = TerminalSession(configuration: config)
        defer { session.stop() }
        session.start()
        try await waitFor { FileManager.default.fileExists(atPath: childFile.path) }
        #expect(try String(contentsOf: started, encoding: .utf8) == "yes:ok")
        session.view.process.send(data: Array("printf '%s:%s' \"$FOIL_TEST_LOCAL\" \"$PWD\" > \(TerminalBootstrap.quote(continued.path))\n".utf8)[...])
        try await waitFor { FileManager.default.fileExists(atPath: continued.path) }
        #expect(try String(contentsOf: continued, encoding: .utf8) == "kept:" + root.path)
        #expect(session.needsCloseConfirmation)
        let child = try #require(Int32(String(contentsOf: childFile, encoding: .utf8)))
        await session.stop().value
        try await waitFor { kill(child, 0) == -1 && errno == ESRCH }
        #expect(session.stateName == "exited")
    }

    @Test func shellExitClosesFoilInsteadOfOfferingNewSession() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let previousDelegate = NSApp.delegate
        let delegate = AppDelegate()
        NSApp.delegate = delegate
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        delegate.windowControllers = [controller]
        defer {
            if delegate.windowControllers.contains(where: { $0 === controller }) { controller.closeWithoutTerminalPrompt() }
            NSApp.delegate = previousDelegate
        }
        // 初始化脚本直接结束 Shell：会话自行结束，箔片应随之关闭，而不是停在已结束界面。
        state.prepareTerminal(TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"], startupCommands: "exit 0"), start: true)
        #expect(state.terminalSession?.stateName == "running")
        try await waitFor { !delegate.windowControllers.contains(where: { $0 === controller }) }
        #expect(state.terminalSession?.stateName == "exited")
    }

    @Test(arguments: ["/bin/zsh", "/bin/bash"])
    func controlDOnlyClosesFoilAfterOutermostShellExits(shell: String) async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("nested-ready")
        let returned = root.appendingPathComponent("parent-resumed")
        let previousDelegate = NSApp.delegate
        let delegate = AppDelegate()
        NSApp.delegate = delegate
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        delegate.windowControllers = [controller]
        defer {
            if delegate.windowControllers.contains(where: { $0 === controller }) { controller.closeWithoutTerminalPrompt() }
            NSApp.delegate = previousDelegate
        }
        state.prepareTerminal(.init(shellPath: shell, workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HOME": root.path, "HISTFILE": "/dev/null"],
            startupCommands: "/bin/zsh -f\nprintf resumed > \(TerminalBootstrap.quote(returned.path))"), start: true)
        let session = try #require(state.terminalSession)
        // 等内层 Shell 真正处理完输入，再发送 EOF，避免依赖提示符或启动耗时。
        session.view.process.send(data: Array("printf ready > \(TerminalBootstrap.quote(ready.path))\r".utf8)[...])
        try await waitFor { FileManager.default.fileExists(atPath: ready.path) }
        session.view.process.send(data: [4])
        try await waitFor { FileManager.default.fileExists(atPath: returned.path) }
        #expect(session.state == .running)
        #expect(delegate.windowControllers.contains(where: { $0 === controller }))
        session.view.process.send(data: [4])
        try await waitFor { delegate.windowControllers.isEmpty }
        #expect(session.state == .exited(0))
    }

    @Test func explicitStopDoesNotReportShellInitiatedExit() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let session = TerminalSession(configuration: .init(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"]))
        var endedCount = 0
        session.onSessionEnded = { endedCount += 1 }
        session.start()
        await session.stop().value
        await session.stop().value
        #expect(session.stateName == "exited")
        #expect(endedCount == 0)
    }

    @Test func vimFullScreenUnicodeResizeAndReturnToShell() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let text = root.appendingPathComponent("sample.txt")
        let marker = root.appendingPathComponent("vim-exited")
        try Data("浮箔 terminal sample\nsecond line\n".utf8).write(to: text)
        let configuration = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path],
            startupCommands: "/usr/bin/vim -Nu NONE -n \(TerminalBootstrap.quote(text.path))\nprintf done > \(TerminalBootstrap.quote(marker.path))")
        let session = TerminalSession(configuration: configuration)
        defer { session.stop() }
        session.start()
        try await waitFor {
            String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\0", with: "").contains("浮箔 terminal sample")
        }
        let snapshot = String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).replacingOccurrences(of: "\0", with: "")
        #expect(snapshot.contains("浮箔 terminal sample"), "Fixture terminal buffer: \(snapshot)")
        #expect(session.needsCloseConfirmation)
        let columns = session.view.getTerminal().cols
        session.view.setFrameSize(NSSize(width: 950, height: 540))
        #expect(session.view.getTerminal().cols > columns)
        session.view.process.send(data: Array("\u{1b}:q!\r".utf8)[...])
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "done")
        await session.stop().value
    }

    @Test func historyKeepsConfigurationAndAutomaticRestoreNeverExecutes() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("should-not-run")
        let launch = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
                                                environment: ["ZDOTDIR": root.path], startupCommands: "touch \(TerminalBootstrap.quote(marker.path))")
        let state = AppState(isIncognito: true)
        state.prepareTerminal(launch, start: false)
        state.customTitle = "Development"
        let config = state.toConfig()
        let encoded = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(WindowConfig.self, from: encoded)
        #expect(decoded.terminalConfiguration == launch)
        #expect(decoded.contentKind == .terminal)
        let database = try HistoryDatabase(databaseURL: root.appendingPathComponent("history.sqlite3"))
        try database.upsert(decoded)
        let saved = try #require(try database.config(id: state.id))
        #expect(saved.terminalConfiguration == launch)
        var updated = saved
        updated.terminalConfiguration?.startupCommands = "printf updated"
        try database.upsert(updated)
        #expect(try database.config(id: state.id)?.terminalConfiguration?.startupCommands == "printf updated")
        let restored = AppState(isIncognito: true)
        #expect(restored.loadConfig(decoded))
        #expect(restored.terminalSession?.stateName == "waiting")
        #expect(!restored.isBlank)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        restored.startTerminalForExplicitOpen()
        defer { restored.terminalSession?.stop() }
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
    }

    @Test func sshBootstrapKeepsRemoteSettingsOutOfLocalEnvironment() throws {
        let ssh = TerminalLaunchConfiguration.SSH(host: "example.com", username: "alice", port: 2222)
        let config = TerminalLaunchConfiguration(workingDirectory: "/remote path", environment: ["REMOTE_VALUE": "a'b"], startupCommands: "echo ready", ssh: ssh)
        let launch = try TerminalBootstrap(configuration: config, terminalID: "test")
        defer { launch.cleanup() }
        #expect(launch.shell == "/usr/bin/ssh")
        #expect(launch.arguments.contains("2222"))
        #expect(launch.arguments.last?.contains("cd -- '/remote path'") == true)
        #expect(launch.arguments.last?.contains("export REMOTE_VALUE='a'\\''b'") == true)
        #expect(launch.environment["REMOTE_VALUE"] == nil)
        #expect(try JSONDecoder().decode(TerminalLaunchConfiguration.self, from: JSONEncoder().encode(config)) == config)
        let defaultDirectory = try TerminalBootstrap(configuration: .init(workingDirectory: "", ssh: ssh), terminalID: "test")
        defer { defaultDirectory.cleanup() }
        #expect(defaultDirectory.arguments.last?.contains("cd --") == false)
        #expect(throws: AgentFailure.self) {
            _ = try TerminalBootstrap(configuration: .init(ssh: .init(host: "-bad", username: "alice")), terminalID: "test")
        }
    }

    @Test func sshPasswordPromptExcludesOtherAuthenticationChallenges() {
        #expect(TerminalSSHAskPass.accountPasswordHost(in: "alice@example.com's password: ", username: "alice") == "example.com")
        #expect(TerminalSSHAskPass.accountPasswordHost(in: "alice@server-alias's password: ", username: "alice") == "server-alias")
        #expect(TerminalSSHAskPass.accountPasswordHost(in: "(alice@example.com) alice@example.com's password: ", username: "alice") == nil)
        #expect(TerminalSSHAskPass.accountPasswordHost(in: "jump@example.com's password: ", username: "alice") == nil)
        #expect(TerminalSSHAskPass.accountPasswordHost(in: "Enter alice@example.com's old password: ", username: "alice") == nil)
        #expect(!TerminalSSHAskPass.isValidPassword("one\ntwo"))
        #expect(!TerminalSSHAskPass.isValidPassword(String(repeating: "密", count: 342)))
    }

    @Test func sshAuthenticationDiagnosticsIdentifyOnlyTheOriginalClient() {
        let finished = "sshconnect2.c:ssh_userauth2():486 (bin=/usr/bin/ssh, pid=123): Authenticated to example.com ([127.0.0.1]:22) using \"password\".\r\n"
        let partial = "sshconnect2.c:input_userauth_failure():641 (bin=/usr/bin/ssh, pid=123): Authenticated using \"password\" with partial success.\r\n"
        #expect(TerminalSSHDiagnostics.classify(finished, pid: 123) == .authenticated(usingPassword: true))
        #expect(TerminalSSHDiagnostics.classify(partial, pid: 123) == .passwordAccepted)
        #expect(TerminalSSHDiagnostics.classify(finished.replacingOccurrences(of: "password", with: "publickey"), pid: 123) == .authenticated(usingPassword: false))
        #expect(TerminalSSHDiagnostics.classify(finished, pid: 456) == .visible)
        #expect(TerminalSSHDiagnostics.classify("Permission denied, please try again.\r\n", pid: 123) == .visible)
    }

    @Test func sshInteractivePasswordPromptIsDistinctFromAnAccountPassword() {
        let prompt = "(alice@node.example) Password: "
        #expect(TerminalSSHAskPass.accountPasswordHost(in: prompt, username: "alice") == nil)
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: prompt, username: "alice") == "node.example")
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: "(alice@2001:db8::1) password:", username: "alice") == "2001:db8::1")
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: "(jump@node.example) Password: ", username: "alice") == nil)
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: "(alice@node.example) Verification code: ", username: "alice") == nil)
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: "(alice@node.example) New password: ", username: "alice") == nil)
        #expect(TerminalSSHAskPass.interactivePasswordHost(in: "(alice@node.example) Password:\nApproval needed", username: "alice") == nil)
    }

    @Test func sshPasswordsAreScopedByHostUsernameAndPort() {
        let ssh = TerminalLaunchConfiguration.SSH(host: "Example.COM", username: "alice", port: 2222)
        #expect(TerminalSSHPasswordStore.account(for: ssh) == "alice@[example.com]:2222")
        #expect(TerminalSSHPasswordStore.account(for: ssh) != TerminalSSHPasswordStore.account(for: .init(host: "example.com", username: "alice")))
        #expect(TerminalSSHPasswordStore.account(for: ssh) != TerminalSSHPasswordStore.account(for: .init(host: "example.com", username: "Alice", port: 2222)))
    }

    @Test func sshPasswordInputTemporarilySelectsThePreferredASCIIKeyboard() {
        var selectedID = "ime"
        let source: (String) -> TerminalPasswordInputSource.Source = { id in
            .init(id: id, isASCIICapable: id != "ime", select: { selectedID = id; return true })
        }
        var input = TerminalPasswordInputSource(current: { source(selectedID) }, preferred: { source("layout") })

        input.begin()
        #expect(input.status == .switched)
        #expect(selectedID == "layout")
        input.selectionChanged()
        #expect(input.status == .switched)
        input.end()
        #expect(input.status == nil)
        #expect(selectedID == "ime")

        selectedID = "another-layout"
        input.begin()
        #expect(input.status == nil)
        #expect(selectedID == "another-layout")
        input.end()
        #expect(selectedID == "another-layout")
    }

    @Test func sshPasswordInputShowsAHintWhenTheKeyboardCannotBeSwitched() {
        var selectedID = "ime"
        var input = TerminalPasswordInputSource(current: {
            .init(id: selectedID, isASCIICapable: selectedID == "layout", select: { false })
        }, preferred: {
            .init(id: "layout", isASCIICapable: true, select: { false })
        })

        input.begin()
        #expect(input.status == .nonEnglish)
        selectedID = "layout"
        input.selectionChanged()
        #expect(input.status == nil)
        input.end()
        #expect(selectedID == "layout")
    }

    @Test func sshPasswordInputRespectsManualChangesDuringEditing() {
        var selectedID = "ime"
        let source: (String) -> TerminalPasswordInputSource.Source = { id in
            .init(id: id, isASCIICapable: id == "layout", select: { selectedID = id; return true })
        }
        var input = TerminalPasswordInputSource(current: { source(selectedID) }, preferred: { source("layout") })

        input.begin()
        selectedID = "another-ime"
        input.selectionChanged()
        #expect(input.status == .nonEnglish)
        input.end()
        input.begin()
        #expect(input.status == .nonEnglish)
        #expect(selectedID == "another-ime")
        selectedID = "layout"
        input.selectionChanged()
        #expect(input.status == nil)
        input.end()
        #expect(selectedID == "layout")
    }

    @Test func sshAskPassWaitsForTheRequestAfterAcceptingTheConnection() async throws {
        let listener = try TerminalSSHAskPassListener { client, prompt, _ in
            #expect(prompt == "alice@example.com's password: ")
            client.respond(.terminal)
        }
        let path = listener.path
        let response = try await Task.detached {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            AgentSocketIO.configure(fd, seconds: 2)
            var address = try AgentSocketIO.address(path)
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            } }
            try #require(connected == 0)
            try await Task.sleep(for: .milliseconds(100))
            try AgentSocketIO.write(Data("alice@example.com's password: ".utf8), to: fd)
            return try AgentSocketIO.read(fd, limit: 1, deadline: .now.addingTimeInterval(2))
        }.value
        withExtendedLifetime(listener) {}
        #expect(response == Data([TerminalSSHAskPass.Reply.terminal.rawValue]))
    }

    @Test func failedSSHConnectionKeepsOutputAndDoesNotCloseFoil() async throws {
        let session = TerminalSession(configuration: .init(ssh: .init(host: "127.0.0.1", username: "test")))
        var closed = false
        session.onSessionEnded = { closed = true }
        session.view.feed(text: "Connection refused")
        // 使用 SSH 的 waitpid 状态模拟连接失败，验证退出后的清理及宿主通知。
        session.processTerminated(source: session.view, exitCode: 255 << 8)
        try await waitFor { session.state == .failed("SSH_SESSION_FAILED") }
        #expect(!closed)
        #expect(String(decoding: session.view.getTerminal().getBufferAsData(kind: .normal), as: UTF8.self).contains("Connection refused"))
    }

    @Test func sshHistoryWaitsForRemoteInitializationAndPreservesExistingRecord() throws {
        let state = AppState()
        let config = TerminalLaunchConfiguration(workingDirectory: "/remote", ssh: .init(host: "example.com", username: "test"))
        let id = state.id
        defer { _ = HistoryRepository.shared.remove(ids: [id]) }
        state.prepareTerminal(config, start: false)
        let session = try #require(state.terminalSession)
        state.saveState()
        #expect(HistoryRepository.shared.config(id: id) == nil)
        session.view.dataReceived(slice: Array("Connection failed".utf8)[...])
        state.saveState()
        #expect(HistoryRepository.shared.config(id: id) == nil)

        let marker = TerminalBootstrap.readyMarker(session.id)
        let first = Array("\r\nBefore".utf8) + marker.prefix(7)
        session.view.dataReceived(slice: first[...])
        #expect(!session.hasConnected)
        session.view.dataReceived(slice: (Array(marker.dropFirst(7)) + Array("After".utf8))[...])
        #expect(session.hasConnected)
        #expect(HistoryRepository.shared.config(id: id)?.terminalConfiguration == config)
        let output = String(decoding: session.view.getTerminal().getBufferAsData(kind: .normal), as: UTF8.self)
        #expect(output.contains("BeforeAfter"))
        #expect(!output.contains("foofoil-ready"))

        // 失败重连不能删除或覆盖之前成功创建的历史。
        let original = try #require(HistoryRepository.shared.config(id: id))
        state.prepareTerminal(config, start: false)
        state.customTitle = "not saved on failure"
        state.saveState()
        #expect(HistoryRepository.shared.config(id: id)?.customTitle == original.customTitle)
    }

    @Test func creationStartsImmediatelyAndInvalidConfigurationFailsBeforeCreatingWindow() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let bootstrap = try TerminalBootstrap(configuration: .init(environment: ["HOME": root.path]), terminalID: "test")
        defer { bootstrap.cleanup() }
        #expect(bootstrap.environment["HOME"] == root.path)
        let state = AppState(isIncognito: true)
        state.prepareTerminal(.init(shellPath: "/bin/zsh", workingDirectory: root.path, startupCommands: "exit 0"), start: true)
        defer { state.terminalSession?.stop() }
        #expect(state.terminalSession?.stateName == "running")
        #expect(throws: AgentFailure.self) {
            _ = try TerminalBootstrap(configuration: .init(shellPath: "/bin/zsh", workingDirectory: root.appendingPathComponent("missing").path), terminalID: "test")
        }
        #expect(throws: AgentFailure.self) {
            _ = try TerminalBootstrap(configuration: .init(environment: ["BAD=KEY": "value"]), terminalID: "test")
        }
    }

    @Test func deletingTerminalHistoryKeepsOtherRecordsAndHidesRunningCheckpoints() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let configuration = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"])
        let removed = TerminalHistoryRecord(id: "remove", startedAt: .distantPast, output: "old-record-must-disappear")
        let kept = TerminalHistoryRecord(id: "keep", startedAt: .distantPast, output: "other-completed-session")
        let config = WindowConfig(id: UUID(), contentKind: .terminal,
            terminalConfiguration: configuration, terminalHistory: [removed, kept])
        let savedWindows = SettingsStore.shared.windowConfigs
        let savedLastOpen = SettingsStore.shared.lastOpenWindowConfigs
        let previousDelegate = NSApp.delegate
        let delegate = AppDelegate()
        NSApp.delegate = delegate
        let state = AppState(config: config)
        let peer = AppState(config: config)
        let controller = FloatingWindowController(appState: state)
        let peerController = FloatingWindowController(appState: peer)
        delegate.windowControllers = [controller, peerController]
        defer {
            state.terminalSession?.onOutputSnapshotChanged = nil
            peer.terminalSession?.onOutputSnapshotChanged = nil
            controller.closeWithoutTerminalPrompt()
            peerController.closeWithoutTerminalPrompt()
            _ = HistoryRepository.shared.remove(ids: [config.id])
            SettingsStore.shared.windowConfigs = savedWindows
            SettingsStore.shared.lastOpenWindowConfigs = savedLastOpen
            NSApp.delegate = previousDelegate
        }
        SettingsStore.shared.windowConfigs = [config]
        SettingsStore.shared.lastOpenWindowConfigs = [config]
        let session = try #require(state.terminalSession)
        session.start()
        session.view.feed(text: "current-session-kept\r\n")
        state.saveState()
        #expect(HistoryRepository.shared.config(id: config.id)?.terminalHistory?.contains { $0.id == session.id } == true)
        #expect(peer.terminalSession?.previousHistory.contains { $0.id == session.id } == false)
        let reopened = AppState(config: try #require(HistoryRepository.shared.config(id: config.id)))
        #expect(reopened.terminalSession?.previousHistory.contains { $0.id == session.id } == false)

        delegate.activeWindowProvider = { controller.window }
        delegate.clearTerminalContentAction()
        #expect(!String(decoding: session.view.getTerminal().getBufferAsData(), as: UTF8.self).contains("current-session-kept"))
        state.saveState()
        let afterClearing = try #require(HistoryRepository.shared.config(id: config.id)?.terminalHistory)
        #expect(afterClearing.contains(removed))
        #expect(afterClearing.contains(kept))
        #expect(afterClearing.first(where: { $0.id == session.id })?.output.contains("current-session-kept") == true)

        state.removeTerminalHistoryRecord(removed.id)
        #expect(state.terminalSession === session)
        #expect(session.state == .running)
        #expect(session.previousHistory == [kept])
        #expect(peer.terminalSession?.previousHistory == [kept])
        #expect(session.currentHistoryRecord?.output.contains("current-session-kept") == true)
        #expect(SettingsStore.shared.windowConfigs.first?.terminalHistory?.contains(removed) == false)
        #expect(SettingsStore.shared.lastOpenWindowConfigs.first?.terminalHistory?.contains(removed) == false)
        peer.saveState()
        #expect(HistoryRepository.shared.config(id: config.id)?.terminalHistory?.contains(removed) == false)

        await session.stop().value
        #expect(peer.terminalSession?.previousHistory.contains { $0.id == session.id } == true)
    }

    @Test func terminalHistoryUsesOneSelectionAndRespondsToThemeChanges() throws {
        let state = AppState(isIncognito: true)
        state.prepareTerminal(.init(), start: false)
        let session = try #require(state.terminalSession)
        let record = TerminalHistoryRecord(id: "completed", startedAt: .now, output: "echo one\nfirst\nsecond",
            commands: [.init(line: 0, text: "echo one", isConfirmedEcho: true)])
        let scroll = TerminalHistoryScrollView(frame: NSRect(x: 0, y: 0, width: 250, height: 180))
        let dark = TerminalHistoryStyle(appState: state)
        scroll.update(record: record, style: dark, session: session, match: nil)
        scroll.layoutSubtreeIfNeeded()
        let button = try #require(scroll.textView.subviews.compactMap { $0 as? NSButton }.first)
        let layout = try #require(scroll.textView.layoutManager)
        let container = try #require(scroll.textView.textContainer)
        let lastGlyph = layout.glyphIndexForCharacter(at: 7)
        let commandEnd = scroll.textView.textContainerOrigin.x
            + layout.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: container).maxX
        #expect(abs(button.frame.minX - commandEnd - 5) < 1)
        #expect(button.contentTintColor == dark.highlight)
        #expect(scroll.textView.isSelectable)
        #expect(!scroll.textView.isEditable)
        let range = NSRange(location: 9, length: 12)
        scroll.textView.setSelectedRange(range)
        #expect((scroll.textView.string as NSString).substring(with: scroll.textView.selectedRange()) == "first\nsecond")

        state.selectDocumentAppearance(.light, systemIsDark: true)
        let light = TerminalHistoryStyle(appState: state)
        #expect(light.background != dark.background)
        #expect(light.foreground != dark.foreground)
        scroll.update(record: record, style: light, session: session, match: nil)
        #expect(scroll.textView.selectedRange() == range)
        #expect(scroll.textView.textColor == light.foreground)
        #expect(button.contentTintColor == light.highlight)

        scroll.setFrameSize(NSSize(width: 78, height: 180))
        scroll.layoutSubtreeIfNeeded()
        let firstLine = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let lastLine = layout.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        #expect(lastLine.minY > firstLine.minY)
        #expect(abs(button.frame.midY - scroll.textView.textContainerOrigin.y - lastLine.midY) < 1)
        #expect(button.frame.maxX <= scroll.textView.bounds.maxX)

        let navigator = NavigatorPanelController(appState: state)
        let panel = try #require(navigator.window as? NavigatorPanel)
        panel.setContentSize(scroll.frame.size)
        panel.contentView = scroll
        defer { panel.close() }
        #expect(!panel.isKeyWindow)
        #expect(panel.acceptsMouseMovedEvents)
        let previousCursor = NSCursor.current
        defer { previousCursor.set() }
        func movePointer(to point: NSPoint) throws {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            panel.sendEvent(event)
        }
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        NSCursor.arrow.set()
        try movePointer(to: point)
        #expect(NSCursor.current == .pointingHand)
        NSCursor.iBeam.set()
        try movePointer(to: point)
        #expect(NSCursor.current == .pointingHand)
        try movePointer(to: scroll.textView.convert(NSPoint(x: 12, y: 12), to: nil))
        #expect(NSCursor.current == .iBeam)
    }

    @Test func configurationEditingPreservesRunningSessionAndAppliesOnNextStart() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("edited-script-ran")
        let state = AppState()
        defer {
            state.terminalSession?.onOutputSnapshotChanged = nil
            state.terminalSession?.stop()
            _ = HistoryRepository.shared.remove(ids: [state.id])
        }
        let initial = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"])
        state.prepareTerminal(initial, start: true)
        let original = try #require(state.terminalSession)
        var edited = try TerminalConfigurationField.environment.updating(initial, with: "ZDOTDIR=\(root.path)\nHISTFILE=/dev/null\nEDITED=one=two")
        edited = try TerminalConfigurationField.script.updating(edited, with: "printf edited > \(TerminalBootstrap.quote(marker.path))\nexport SECOND_LINE=yes")
        try state.updateTerminalConfiguration(edited)
        #expect(state.terminalSession === original)
        #expect(original.configuration == initial)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(HistoryRepository.shared.config(id: state.id)?.terminalConfiguration == edited)
        #expect(state.toConfig().canRenameTitle)
        state.applyFoilTitle("A terminal title")
        state.saveState()
        #expect(HistoryRepository.shared.config(id: state.id)?.customTitle == "A terminal title")
        let restored = AppState(config: state.toConfig())
        defer { restored.terminalSession?.stop() }
        #expect(restored.terminalSession?.state == .waiting)
        #expect(restored.terminalConfiguration == edited)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        restored.startTerminalForExplicitOpen()
        try await waitFor { FileManager.default.fileExists(atPath: marker.path) }
        #expect(edited.environment["EDITED"] == "one=two")
    }

    @Test func waitingConfigurationEditsValidateBeforeReplacingSession() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(isIncognito: true)
        let configuration = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path)
        state.prepareTerminal(configuration, start: false)
        let original = try #require(state.terminalSession)
        let invalid = try TerminalConfigurationField.directory.updating(configuration, with: root.appendingPathComponent("missing").path)
        #expect(throws: AgentFailure.self) { try state.updateTerminalConfiguration(invalid) }
        #expect(state.terminalSession === original)
        #expect(state.terminalConfiguration == configuration)
        #expect(throws: AgentFailure.self) { try TerminalConfigurationField.environment.updating(configuration, with: "KEY=one\nKEY=two") }
        #expect(throws: AgentFailure.self) { try TerminalConfigurationField.environment.updating(configuration, with: "missing equal") }
        let edited = try TerminalConfigurationField.shell.updating(configuration, with: "/bin/bash")
        try state.updateTerminalConfiguration(edited)
        #expect(state.terminalSession !== original)
        #expect(state.terminalSession?.configuration.shellPath == "/bin/bash")
        #expect(state.terminalSession?.state == .waiting)
        #expect(TerminalConfigurationField.environment.value(in: .init(environment: ["B": "2", "A": "1"])) == "A=1\nB=2")
    }

    @Test func untitledTerminalHistoryTitleUsesAbbreviatedDirectory() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let format = NSLocalizedString("Terminal Directory Title Format", comment: "")
        let homeConfig = WindowConfig(id: UUID(), terminalConfiguration: .init())
        #expect(homeConfig.historyMenuDisplayName == String(format: format, "~"))
        let nestedConfig = WindowConfig(id: UUID(), terminalConfiguration: .init(workingDirectory: home + "/Documents/"))
        #expect(nestedConfig.historyMenuDisplayName == String(format: format, "~/Documents"))
        let namedConfig = WindowConfig(id: UUID(), customTitle: "Build", terminalConfiguration: .init(workingDirectory: home))
        #expect(namedConfig.historyMenuDisplayName == "Build")
    }

    @Test func terminalHistoryReuseMatchesOnlyAutomaticTitleAndSameLaunchInputs() {
        let base = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: "/tmp/foofoil-reuse",
            environment: ["A": "1"], startupCommands: "printf ready")
        let named = WindowConfig(id: UUID(), customTitle: "Named", terminalConfiguration: base)
        var environmentConfiguration = base
        environmentConfiguration.environment["A"] = "2"
        let differentEnvironment = WindowConfig(id: UUID(), terminalConfiguration: environmentConfiguration)
        var scriptConfiguration = base
        scriptConfiguration.startupCommands = "printf different"
        let differentScript = WindowConfig(id: UUID(), terminalConfiguration: scriptConfiguration)
        let equivalent = WindowConfig(id: UUID(), terminalConfiguration: .init(shellPath: "/bin/bash",
            workingDirectory: "/tmp/foofoil-reuse/../foofoil-reuse/", environment: base.environment,
            startupCommands: base.startupCommands))
        #expect(ApplicationControlService.reusableTerminalHistory(in: [named, differentEnvironment, differentScript, equivalent], for: base)?.id == equivalent.id)
        #expect(ApplicationControlService.reusableTerminalHistory(in: [named, differentEnvironment, differentScript], for: base) == nil)
    }

    @Test func untitledCreationReopensSameHistoryRecord() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let delegate = AppDelegate()
        var historyIDs = Set<UUID>()
        defer {
            for controller in delegate.windowControllers { controller.closeWithoutTerminalPrompt() }
            _ = HistoryRepository.shared.remove(ids: historyIDs)
        }
        let configuration = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"])
        let original = try delegate.applicationControl.createTerminal(configuration, title: " \n ")
        historyIDs.insert(original.appState.id)
        #expect(original.appState.customTitle == nil)
        original.appState.terminalSession?.view.feed(text: "terminal history reuse marker\r\n")
        original.appState.saveState()
        await original.appState.terminalSession?.stop().value

        let reopened = try delegate.applicationControl.createTerminal(configuration, title: nil)
        historyIDs.insert(reopened.appState.id)
        #expect(reopened !== original)
        #expect(reopened.appState.id == original.appState.id)
        #expect(reopened.appState.customTitle == nil)
        #expect(reopened.appState.terminalSession?.previousOutput?.contains("terminal history reuse marker") == true)
        #expect(HistoryRepository.shared.recent(limit: Int.max).filter { $0.id == original.appState.id }.count == 1)
        await reopened.appState.terminalSession?.stop().value
    }

    @Test func menuOpenReusesBlankThenCreatesWithoutReplacingContent() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let delegate = AppDelegate()
        let blank = FloatingWindowController(appState: AppState())
        let privateBlank = FloatingWindowController(appState: AppState(isIncognito: true))
        delegate.windowControllers = [privateBlank, blank]
        var historyIDs = Set<UUID>()
        defer {
            for controller in delegate.windowControllers { controller.closeWithoutTerminalPrompt() }
            _ = HistoryRepository.shared.remove(ids: historyIDs)
        }
        let invalid = TerminalLaunchConfiguration(workingDirectory: root.appendingPathComponent("missing").path)
        #expect(throws: AgentFailure.self) {
            _ = try delegate.applicationControl.createTerminal(invalid, reuseBlankWindow: true)
        }
        #expect(delegate.isBlank(blank.appState))
        let configuration = TerminalLaunchConfiguration(shellPath: "/bin/zsh", workingDirectory: root.path,
            environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"])
        let reused = try delegate.applicationControl.createTerminal(configuration, title: "Reused", reuseBlankWindow: true)
        historyIDs.insert(reused.appState.id)
        #expect(reused === blank)
        #expect(delegate.windowControllers.count == 2)
        #expect(reused.appState.terminalSession?.stateName == "running")
        #expect(delegate.isBlank(privateBlank.appState))
        let sessionID = reused.appState.terminalSession?.id
        let created = try delegate.applicationControl.createTerminal(configuration, title: "New", reuseBlankWindow: true)
        historyIDs.insert(created.appState.id)
        #expect(created !== reused)
        #expect(delegate.windowControllers.count == 3)
        #expect(reused.appState.terminalSession?.id == sessionID)
        #expect(created.appState.terminalSession?.stateName == "running")
    }

    @Test func genericControlSharesPauseRevocationAndDedupOverSocket() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let delegate = AppDelegate()
        let previous = NSApp.delegate
        var historyIDs = Set<UUID>()
        NSApp.delegate = delegate
        defer {
            delegate.controlSocket?.stop()
            for window in delegate.windowControllers { window.closeWithoutTerminalPrompt() }
            _ = HistoryRepository.shared.remove(ids: historyIDs)
            NSApp.delegate = previous
        }
        delegate.startControlSocketIfNeeded()
        let path = try #require(delegate.controlSocket?.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try await oversizedFrameIsClosed(path: path))
        let token = String(repeating: "c", count: 64)
        let authorize = AgentRequest(action: "authorize", run_id: delegate.agentTerminal.runID, credential: token)
        #expect(try await socket(authorize, path: path).error == nil)
        var create = AgentRequest(action: "terminal.create", run_id: delegate.agentTerminal.runID, credential: token)
        create.incognito = true
        create.terminal = .init(shellPath: "/bin/zsh", workingDirectory: root.path, environment: ["ZDOTDIR": root.path, "HISTFILE": "/dev/null"], startupCommands: "printf test")
        let response = try await socket(create, path: path)
        let id = try #require(response.window?.id)
        #expect(response.window?.terminal_state == "running")
        #expect(try await socket(create, path: path).window?.id == id)
        #expect(delegate.windowControllers.count == 1)
        let controller = try #require(delegate.windowControllers.first)
        historyIDs.insert(controller.appState.id)
        controller.appState.id = UUID()
        historyIDs.insert(controller.appState.id)
        var request = AgentRequest(action: "list", run_id: delegate.agentTerminal.runID, credential: token)
        #expect(try await socket(request, path: path).boards?.isEmpty == true)
        request.scope = "all"; request.request_id = UUID().uuidString
        #expect(try await socket(request, path: path).windows?.first?.id == id)
        request.action = "hide"; request.board_id = id; request.request_id = UUID().uuidString
        #expect(try await socket(request, path: path).window?.visible == false)
        delegate.agentTerminal.paused = true
        request.action = "reveal"; request.request_id = UUID().uuidString
        #expect(try await socket(request, path: path).error == "CONTROL_PAUSED")
        delegate.agentTerminal.paused = false
        request.action = "close"; request.force = true; request.request_id = UUID().uuidString
        #expect(try await socket(request, path: path).error == nil)
        #expect(delegate.windowControllers.isEmpty)
        #expect(try await socket(create, path: path).window?.id == id)
        #expect(delegate.windowControllers.isEmpty)
        delegate.agentTerminal.revokeAll()
        request.action = "list"; request.force = nil; request.request_id = UUID().uuidString
        #expect(try await socket(request, path: path).error == "PERMISSION_DENIED")
    }

    @concurrent private func oversizedFrameIsClosed(path: String) async throws -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        AgentSocketIO.configure(fd, seconds: 3)
        var address = try AgentSocketIO.address(path)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        } }
        guard result == 0 else { return false }
        let header: [UInt8] = [0, 1, 0, 0]
        _ = header.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 0
    }

    @concurrent private func socket(_ request: AgentRequest, path: String) async throws -> AgentResponse {
        try AgentSocketIO.exchange(request, path: path)
    }
}
