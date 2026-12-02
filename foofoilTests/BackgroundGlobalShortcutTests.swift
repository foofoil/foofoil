import Foundation
import Testing
@testable import foofoil

@MainActor
struct BackgroundGlobalShortcutTests {
    @Test func defaultsToEnabledAndHonorsAnExplicitOptOut() throws {
        let suite = "BackgroundGlobalShortcutTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(BackgroundGlobalShortcuts.isEnabled(in: defaults))
        defaults.set(false, forKey: BackgroundGlobalShortcuts.preferenceKey)
        #expect(!BackgroundGlobalShortcuts.isEnabled(in: defaults))
        defaults.set(true, forKey: BackgroundGlobalShortcuts.preferenceKey)
        #expect(BackgroundGlobalShortcuts.isEnabled(in: defaults))
    }

    @Test func allActionsRoundTripThroughHelperAndLaunchURL() throws {
        let actions: [BackgroundShortcutAction] = [.overview, .clipboard, .incognitoClipboard, .history(UUID())]
        let bindings = actions.enumerated().map { index, action in
            BackgroundShortcutBinding(action: action, keyCode: UInt32(index), modifiers: 256)
        }
        let encoded = try JSONEncoder().encode(bindings)

        #expect(try JSONDecoder().decode([BackgroundShortcutBinding].self, from: encoded) == bindings)
        for action in actions {
            #expect(BackgroundShortcutAction(url: action.url) == action)
        }
    }

    @Test func rejectsOtherURLsAndMalformedHistoryIDs() throws {
        for value in ["https://background-shortcut/clipboard", "foofoil://open-clipboard",
                      "foofoil://background-shortcut/history", "foofoil://background-shortcut/history/bad-id"] {
            let url = try #require(URL(string: value))
            #expect(BackgroundShortcutAction(url: url) == nil)
        }
    }
}
