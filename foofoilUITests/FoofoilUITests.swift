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
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            makeTestApplication().launch()
        }
    }
}
