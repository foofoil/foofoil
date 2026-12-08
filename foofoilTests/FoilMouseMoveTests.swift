import AppKit
import Testing
@testable import foofoil

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct FoilMouseMoveTests {
    @Test(arguments: [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown])
    func windowFollowsMouseUntilButtonIsPressed(button: NSEvent.EventType) throws {
        let window = try makeWindow()
        let previousCursor = NSCursor.current
        defer { window.close(); previousCursor.set() }
        NSCursor.iBeam.set()
        let initialFrame = window.frame
        let pointer = NSPoint(x: initialFrame.maxX + 20, y: initialFrame.midY)
        window.startMouseMove(at: pointer)
        #expect(window.frame == initialFrame)
        #expect(NSCursor.current === NSCursor.closedHand)

        let nextPointer = NSPoint(x: pointer.x + 80, y: pointer.y - 40)
        NSCursor.arrow.set()
        #expect(!window.handleMouseMoveEvent(.mouseMoved, at: nextPointer))
        #expect(NSCursor.current === NSCursor.closedHand)
        let movedFrame = initialFrame.offsetBy(dx: 80, dy: -40)
        #expect(window.frame == movedFrame)

        #expect(window.handleMouseMoveEvent(button, at: nextPointer))
        #expect(NSCursor.current === NSCursor.iBeam)
        #expect(!window.handleMouseMoveEvent(.mouseMoved, at: pointer))
        #expect(window.frame == movedFrame)
    }

    @Test func nativeBackgroundDragRestoresPreviousCursor() throws {
        let window = try makeWindow()
        let previousCursor = NSCursor.current
        defer { window.close(); previousCursor.set() }
        NSCursor.arrow.set()
        window.trackBackgroundWindowDrag()
        #expect(NSCursor.current === NSCursor.closedHand)
        window.endBackgroundWindowDrag()
        #expect(NSCursor.current === NSCursor.arrow)
    }

    @Test func hidingWindowStopsMoveAndDisablesMenuEntry() throws {
        let window = try makeWindow()
        defer { window.close() }
        let menu = NSMenu()
        window.addMouseMoveMenuItem(to: menu)
        window.addMouseMoveMenuItem(to: menu)
        #expect(menu.items.count == 1)
        #expect(menu.items.first?.target === window)

        let initialFrame = window.frame
        window.startMouseMove(at: initialFrame.origin)
        window.orderOut(nil)
        let hiddenMenu = NSMenu()
        window.addMouseMoveMenuItem(to: hiddenMenu)
        #expect(hiddenMenu.items.isEmpty)

        window.orderFrontRegardless()
        #expect(!window.handleMouseMoveEvent(.leftMouseDown, at: initialFrame.origin))
        #expect(window.frame == initialFrame)
    }

    private func makeWindow() throws -> FloatingWindow {
        let screenFrame = try #require(NSScreen.main?.visibleFrame)
        let frame = NSRect(x: screenFrame.midX - 150, y: screenFrame.midY - 100, width: 300, height: 200)
        let window = FloatingWindow(contentRect: frame, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        return window
    }
}
