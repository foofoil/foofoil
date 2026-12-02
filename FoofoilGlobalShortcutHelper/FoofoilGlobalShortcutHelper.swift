import AppKit
import Carbon

@main
@MainActor
final class FoofoilGlobalShortcutHelper: NSObject, NSApplicationDelegate {
    private let applicationURL = Bundle.main.bundleURL.deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var parentExit: DispatchSourceProcess?
    private var bindings: [BackgroundShortcutBinding] = []
    private var hotKeys: [UInt32: EventHotKeyRef] = [:]

    static func main() {
        let delegate = FoofoilGlobalShortcutHelper()
        let application = NSApplication.shared
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        guard arguments.count == 3,
              let parentPID = pid_t(arguments[1]), parentPID > 0,
              let bindings = try? JSONDecoder().decode([BackgroundShortcutBinding].self, from: Data(arguments[2].utf8)),
              !bindings.isEmpty else {
            NSApp.terminate(nil)
            return
        }
        self.bindings = bindings

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                var hotKeyID = EventHotKeyID()
                guard let event, let context,
                      GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID) == noErr,
                      hotKeyID.signature == BackgroundShortcutLaunch.hotKeySignature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = hotKeyID.id
                return MainActor.assumeIsolated {
                    Unmanaged<FoofoilGlobalShortcutHelper>.fromOpaque(context).takeUnretainedValue().launch(id: id)
                        ? noErr : OSStatus(eventNotHandledErr)
                }
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil
        )
        guard status == noErr else {
            NSLog("Background shortcut handler installation failed (%d)", status)
            NSApp.terminate(nil)
            return
        }

        // 等主程序退出后再接管键位。
        let exit = DispatchSource.makeProcessSource(identifier: parentPID, eventMask: .exit, queue: .main)
        exit.setEventHandler { [weak self] in self?.parentDidExit() }
        parentExit = exit
        exit.activate()
        if kill(parentPID, 0) == -1, errno == ESRCH { parentDidExit() }
    }

    private func parentDidExit() {
        guard let parentExit else { return }
        parentExit.cancel()
        self.parentExit = nil
        registerHotKeys()
    }

    private func registerHotKeys() {
        for (index, binding) in bindings.enumerated() {
            let id = UInt32(index + 1)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.keyCode, binding.modifiers, EventHotKeyID(signature: BackgroundShortcutLaunch.hotKeySignature, id: id),
                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference
            )
            if status == noErr, let reference {
                hotKeys[id] = reference
            } else {
                NSLog("Background shortcut registration failed for key #%u (%d)", id, status)
            }
        }
        if hotKeys.isEmpty { NSApp.terminate(nil) }
    }

    private func launch(id: UInt32) -> Bool {
        guard hotKeys[id] != nil else { return false }
        let action = bindings[Int(id) - 1].action
        // 主程序冷启动时也会注册独占的历史键位，先释放助手持有的全部注册。
        for reference in hotKeys.values { _ = UnregisterEventHotKey(reference) }
        hotKeys.removeAll()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [BackgroundShortcutLaunch.argument]
        configuration.activates = false
        Task {
            do {
                _ = try await NSWorkspace.shared.open([action.url], withApplicationAt: applicationURL, configuration: configuration)
                NSApp.terminate(nil)
            } catch {
                NSLog("Background shortcut launch failed: %@", error.localizedDescription)
                registerHotKeys()
            }
        }
        return true
    }
}
