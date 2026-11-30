import SwiftUI

struct HistoryGlobalShortcutBadge: View {
    let shortcut: KeyboardShortcut

    var body: some View {
        Text(shortcut.displayString)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(Text(String(format: NSLocalizedString("History Global Shortcut Format", comment: ""), shortcut.displayString)))
    }
}

struct HistoryGlobalShortcutMenuItems: View {
    let id: UUID
    let shortcut: KeyboardShortcut?

    var body: some View {
        Button {
            let window = NSApp.keyWindow
            Task { await HistoryGlobalShortcutEditor.edit(id: id, on: window) }
        } label: {
            Label(NSLocalizedString(shortcut == nil ? "Set History Global Shortcut" : "Change History Global Shortcut", comment: ""), systemImage: "keyboard")
        }
        if shortcut != nil {
            Button {
                let window = NSApp.keyWindow
                Task { await HistoryGlobalShortcutEditor.remove(id: id, on: window) }
            } label: {
                Label("Remove History Global Shortcut", systemImage: "keyboard.badge.minus")
            }
        }
    }
}

@MainActor
enum HistoryGlobalShortcutEditor {
    static func edit(id: UUID, on window: NSWindow?) async {
        guard let config = HistoryRepository.shared.config(id: id) else { return }
        let store = HistoryGlobalShortcuts.shared
        var candidate = store.shortcuts[id]
        var error: String?
        repeat {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Set History Global Shortcut", comment: "")
            alert.informativeText = [config.historyMenuDisplayName, error].compactMap { $0 }.joined(separator: "\n\n")
            alert.addButton(withTitle: NSLocalizedString("Save", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            let recorder = ShortcutRecorderButton()
            recorder.shortcut = candidate
            recorder.onChange = { [weak recorder] shortcut in
                candidate = shortcut.map(IncognitoOpening.canonical)
                recorder?.shortcut = candidate
            }
            recorder.frame.size = NSSize(width: 220, height: 24)
            alert.accessoryView = recorder
            guard await present(alert, on: window) == .alertFirstButtonReturn else { return }
            error = store.update(candidate, for: id)
        } while error != nil
    }

    static func remove(id: UUID, on window: NSWindow?) async {
        guard let error = HistoryGlobalShortcuts.shared.update(nil, for: id) else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Shortcut Unavailable", comment: "")
        alert.informativeText = error
        _ = await present(alert, on: window)
    }

    private static func present(_ alert: NSAlert, on window: NSWindow?) async -> NSApplication.ModalResponse {
        if let window {
            return await FoilExposeController.presentAlert(alert, on: window)
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}
