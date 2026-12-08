import AppKit
import Testing
@testable import foofoil

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct WebFoilContextMenuTests {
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

    private func item(_ key: String, in menu: NSMenu) -> NSMenuItem? {
        menu.item(withTitle: NSLocalizedString(key, comment: ""))
    }
}
