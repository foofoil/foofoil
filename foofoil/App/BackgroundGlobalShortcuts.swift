import AppKit

@MainActor
enum BackgroundGlobalShortcuts {
    // 复用原开关，保留用户对旧版功能的选择。
    static let preferenceKey = "keepOverviewShortcutAfterQuit"
    static let defaultEnabled = true

    private static var helperURL: URL {
        Bundle.main.bundleURL.appending(path: BackgroundShortcutLaunch.helperPath, directoryHint: .isDirectory)
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) == nil ? defaultEnabled : defaults.bool(forKey: preferenceKey)
    }

    static func startAfterQuit() async {
        guard isEnabled() else { return }
        let store = KeyboardShortcutStore.shared
        let commands: [(BackgroundShortcutAction, String)] = [
            (.overview, "window.showAllFoils"),
            (.clipboard, "global.openClipboardContent"),
            (.incognitoClipboard, "global.openClipboardIncognito")
        ]
        let commandBindings = commands.compactMap { action, id in
            store.shortcut(forID: id).flatMap { binding(for: action, shortcut: $0) }
        }
        let historyBindings = (HistoryRepository.shared.globalShortcuts() ?? []).compactMap {
            binding(for: .history($0.id), shortcut: $0.shortcut)
        }
        let bindings = commandBindings + historyBindings
        guard !bindings.isEmpty, let payload = try? JSONEncoder().encode(bindings) else { return }

        // 助手只接收已配置的键位及历史 UUID。先释放键位，再由助手在主进程退出后注册。
        FoilExposeController.shared.releaseGlobalHotKeys()
        HistoryGlobalShortcuts.shared.releaseHotKeys()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [String(ProcessInfo.processInfo.processIdentifier), String(decoding: payload, as: UTF8.self)]
        configuration.activates = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: helperURL, configuration: configuration)
        } catch {
            NSLog("Background shortcut helper launch failed: %@", error.localizedDescription)
        }
    }

    private static func binding(for action: BackgroundShortcutAction, shortcut: KeyboardShortcut) -> BackgroundShortcutBinding? {
        guard shortcut.hasRequiredModifiers, let keyCode = shortcut.carbonKeyCode else { return nil }
        return BackgroundShortcutBinding(action: action, keyCode: keyCode, modifiers: shortcut.carbonModifiers)
    }

    static func stopOnLaunch() -> NSRunningApplication? {
        // 用稳定的 bundle ID 和宿主内的目录定位助手，也能结束改名前启动的进程。
        let directory = helperURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let helper = NSRunningApplication.runningApplications(withBundleIdentifier: BackgroundShortcutLaunch.helperIdentifier)
            .first { $0.bundleURL?.deletingLastPathComponent().resolvingSymlinksInPath() == directory && !$0.isTerminated }
        helper?.forceTerminate()
        return helper
    }
}
