import AppKit
import FoofoilExtensionKit
import PDFKit
import Testing
@testable import foofoil

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct WebFoilContextMenuTests {
    @Test func imageContextMenuRetainsImageCommandsAndLeavesOtherContentToItsOwnMenu() throws {
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        let window = try #require(controller.window as? FloatingWindow)
        defer { controller.close() }
        #expect(window.makeImageContextMenu() == nil)
        state.imageURL = URL(fileURLWithPath: "/tmp/foofoil-context-menu-test.png")
        state.showBorder = false
        let imageMenu = try #require(window.makeImageContextMenu())
        #expect(item("Copy Image", in: imageMenu) != nil)
        #expect(item("Extract Text", in: imageMenu)?.isEnabled == false)
        #expect(item("Fit Window to Image", in: imageMenu) == nil)
        state.showBorder = true
        let borderedMenu = try #require(window.makeImageContextMenu())
        #expect(item("Fit Window to Image", in: borderedMenu) != nil)
        #expect(item("Fit Image to Window Width", in: borderedMenu) != nil)
        state.webURL = URL(fileURLWithPath: "/tmp/foofoil-context-menu-test.html")
        #expect(window.makeImageContextMenu() == nil)
    }

    @Test func nativeMenuKeepsItsItemsAndFoilCommandsTargetTheirOwnWindow() throws {
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        let window = try #require(controller.window)
        defer { controller.close() }
        let webView = NonMenuWebView()
        window.contentView = webView
        window.orderFrontRegardless()
        state.webURL = URL(fileURLWithPath: "/tmp/foofoil-context-menu-test.html")

        let menu = NSMenu()
        menu.autoenablesItems = false
        let nativeItem = NSMenuItem(title: "WebKit item", action: nil, keyEquivalent: "")
        menu.addItem(nativeItem)
        webView.appendFoilCommands(to: menu)
        let itemCount = menu.items.count
        webView.appendFoilCommands(to: menu)
        #expect(menu.items.count == itemCount)
        #expect(menu.items.first === nativeItem)
        #expect(menu.items.dropFirst().first?.isSeparatorItem == true)
        let minimize = try #require(item("Minimize", in: menu))
        #expect(minimize.target === window)
        #expect(minimize.keyEquivalent == "m")
        #expect(minimize.keyEquivalentModifierMask == .command)
        #expect(item("Hide", in: menu) == nil)

        let pin = try #require(item("Toggle Pin (ContextMenu)", in: menu))
        let border = try #require(item("Border (ContextMenu)", in: menu))
        let wasPinned = state.isPinned
        let hadBorder = state.showBorder
        #expect(pin.state == (wasPinned ? .on : .off))
        #expect(border.state == (hadBorder ? .on : .off))
        let pinAction = try #require(pin.action)
        let borderAction = try #require(border.action)
        #expect(NSApp.sendAction(pinAction, to: pin.target, from: pin))
        #expect(NSApp.sendAction(borderAction, to: border.target, from: border))
        #expect(state.isPinned != wasPinned)
        #expect(state.showBorder != hadBorder)

        #expect(item("Save Content Image", in: menu)?.isEnabled == true)
        #expect(item("Save As...", in: menu)?.isEnabled == true)
        state.isLoading = true
        state.isFullScreen = true
        let loadingMenu = NSMenu()
        webView.appendFoilCommands(to: loadingMenu)
        #expect(item("Save Content Image", in: loadingMenu)?.isEnabled == false)
        #expect(item("Save As...", in: loadingMenu)?.isEnabled == false)
        #expect(item("Border (ContextMenu)", in: loadingMenu) == nil)
        #expect(item("Move (ContextMenu)", in: loadingMenu) == nil)
    }

    @Test(arguments: [NavigatorPanelVisibilityMode.hidden, .onHover])
    func pdfMenuPreservesDocumentCommandsAndRevealsItsNavigator(mode: NavigatorPanelVisibilityMode) throws {
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        let window = try #require(controller.window)
        defer { controller.close() }
        let pdfView = PDFView()
        window.contentView = pdfView
        let coordinator = PDFModeView.Coordinator(appState: state)
        coordinator.pdfView = pdfView
        state.isFullScreen = true
        state.navigatorPanelVisibilityMode = mode

        let withoutNavigator = try #require(coordinator.makeContextMenu())
        #expect(item("Show Navigator Panel", in: withoutNavigator) == nil)
        state.builtInNavigatorContributions = [
            .init(id: "pages", titleLocalizationKey: "Pages", style: .outline,
                  items: [.init(id: "one", title: "1")])
        ]
        let hiddenMenu = try #require(coordinator.makeContextMenu())
        #expect(item("Previous Page", in: hiddenMenu) != nil)
        #expect(item("Copy Image", in: hiddenMenu) != nil)
        #expect(item("Minimize", in: hiddenMenu)?.target === window)
        #expect(item("Save As...", in: hiddenMenu) != nil)
        let show = try #require(item("Show Navigator Panel", in: hiddenMenu))
        let action = try #require(show.action)
        #expect(NSApp.sendAction(action, to: show.target, from: show))
        #expect(controller.isNavigatorPanelVisible)
        #expect(state.navigatorPanelVisibilityMode == (mode == .hidden ? .always : .onHover))
        let shownMenu = try #require(coordinator.makeContextMenu())
        #expect(item("Show Navigator Panel", in: shownMenu) == nil)
    }

    private func item(_ key: String, in menu: NSMenu) -> NSMenuItem? {
        menu.item(withTitle: NSLocalizedString(key, comment: ""))
    }
}
