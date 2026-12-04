//
//  FoofoilUITests.swift
//  foofoilUITests
//
//  Created by tolg on 2026/7/6.
//

import AppKit
import XCTest

final class FoofoilUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = makeTestApplication()
        app.launch()
        app.activate()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    @MainActor
    func testBackgroundOverviewLaunchSkipsBlankFoil() async throws {
        let appURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("foofoil.app")
        let app = XCUIApplication(url: appURL)
        if app.state != .notRunning { app.terminate() }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = makeTestApplication().launchArguments
            + ["--background-shortcut", "-keepOverviewShortcutAfterQuit", "NO"]
        configuration.activates = false
        let url = try XCTUnwrap(URL(string: "foofoil://show-overview"))
        let runningApp = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
        defer { runningApp.terminate() }

        XCTAssertTrue(app.buttons["expose.newFoil"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["blank.clipboard"].exists)
    }

    @MainActor
    func testBackgroundOpenOnlyRaisesTheTargetFoil() async throws {
        let appURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("foofoil.app")
        let app = XCUIApplication(url: appURL)
        app.launchArguments = makeTestApplication().launchArguments
        app.launchArguments += ["-keepOverviewShortcutAfterQuit", "NO"]
        app.launch()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        func send(_ address: String) async throws -> NSRunningApplication {
            let url = try XCTUnwrap(URL(string: address))
            return try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
        }

        let runningApp = try await send("foofoil://incognito-share?text=Existing%20foil")
        defer { runningApp.terminate() }
        var foilNumbers = await normalWindowOrder(ownerPID: runningApp.processIdentifier)
        for _ in 0..<50 {
            if foilNumbers.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(100))
            foilNumbers = await normalWindowOrder(ownerPID: runningApp.processIdentifier)
        }
        XCTAssertEqual(foilNumbers.count, 2)

        let otherWindow = NSWindow(
            contentRect: NSRect(x: 160, y: 160, width: 320, height: 240),
            styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        otherWindow.orderFrontRegardless()
        otherWindow.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(300))
        let otherNumber = otherWindow.windowNumber
        let initialOrder = await normalWindowOrder()
        let otherIndex = try XCTUnwrap(initialOrder.firstIndex(of: otherNumber))
        XCTAssertTrue(foilNumbers.allSatisfy { (initialOrder.firstIndex(of: $0) ?? -1) > otherIndex })

        _ = try await send("foofoil://show-overview")
        let newFoil = app.buttons["expose.newFoil"]
        XCTAssertTrue(newFoil.waitForExistence(timeout: 5))
        let previousWindows = initialOrder.filter { $0 == otherNumber || foilNumbers.contains($0) }
        let overviewOrder = await normalWindowOrder()
        XCTAssertEqual(overviewOrder.filter { previousWindows.contains($0) }, previousWindows)

        newFoil.click()
        XCTAssertTrue(newFoil.waitForNonExistence(timeout: 5))
        let newNumbers = await normalWindowOrder(ownerPID: runningApp.processIdentifier).filter { !foilNumbers.contains($0) }
        let order = await normalWindowOrder().filter { newNumbers.contains($0) || previousWindows.contains($0) }
        XCTAssertEqual(newNumbers.count, 1)
        XCTAssertEqual(order, newNumbers + previousWindows)
    }

    @concurrent
    private func normalWindowOrder(ownerPID: pid_t? = nil) async -> [Int] {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == 0,
                  ownerPID == nil || window[kCGWindowOwnerPID as String] as? pid_t == ownerPID else { return nil }
            return window[kCGWindowNumber as String] as? Int
        }
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            makeTestApplication().launch()
        }
    }
}
