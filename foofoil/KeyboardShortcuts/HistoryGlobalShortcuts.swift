import AppKit
import Carbon.HIToolbox
import Combine

nonisolated struct HistoryGlobalShortcutBinding: Identifiable, Equatable {
    let id: UUID
    let title: String
    let shortcut: KeyboardShortcut

    var displayTitle: String {
        title.isEmpty ? NSLocalizedString("Untitled Note", comment: "") : title
    }
}

/// 历史 UUID 是绑定的身份，Carbon ID 只在本次运行内用于派发事件。
@MainActor
final class HistoryGlobalShortcuts: NSObject, ObservableObject {
    static let shared = HistoryGlobalShortcuts()

    @Published private(set) var bindings: [HistoryGlobalShortcutBinding] = []
    @Published private(set) var unavailableIDs: Set<UUID> = []
    private(set) var shortcuts: [UUID: KeyboardShortcut] = [:]
    private struct Registration {
        let eventID: UInt32
        let reference: EventHotKeyRef
        let shortcut: KeyboardShortcut
    }
    private var registrations: [UUID: Registration] = [:]
    private var nextEventID: UInt32 = 4
    private var isRecording = false

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(recordsDidChange),
                                               name: HistoryRepository.recordsDidChange, object: nil)
    }

    @objc nonisolated private func recordsDidChange(_ notification: Notification) {
        guard notification.object as? HistoryRepository === HistoryRepository.shared else { return }
        DispatchQueue.main.async { self.reload() }
    }

    func reload() {
        guard (NSApp.delegate as? AppDelegate)?.isShuttingDown != true,
              let bindings = HistoryRepository.shared.globalShortcuts() else { return }
        let shortcuts = Dictionary(uniqueKeysWithValues: bindings.map { ($0.id, $0.shortcut) })
        let changed = self.shortcuts != shortcuts
        self.shortcuts = shortcuts
        if self.bindings != bindings { self.bindings = bindings }
        for (id, registration) in registrations where shortcuts[id] != registration.shortcut {
            unregister(id)
        }
        if !isRecording { registerMissingShortcuts() }
        if changed { (NSApp.delegate as? AppDelegate)?.updateHistoryMenu() }
    }

    func setRecording(_ recording: Bool) {
        isRecording = recording
        if recording {
            releaseHotKeys()
        } else {
            registerMissingShortcuts()
        }
    }

    func releaseHotKeys() {
        for id in Array(registrations.keys) { unregister(id) }
    }

    private func registerMissingShortcuts() {
        for binding in bindings where registrations[binding.id] == nil {
            if let registration = register(binding.shortcut) {
                registrations[binding.id] = registration
            }
        }
        let unavailable = Set(shortcuts.keys).subtracting(registrations.keys)
        if unavailableIDs != unavailable { unavailableIDs = unavailable }
    }

    private func register(_ shortcut: KeyboardShortcut) -> Registration? {
        let eventID = nextEventID
        guard let reference = FoilExposeController.shared.registerGlobalHotKey(shortcut, id: eventID, exclusive: true) else { return nil }
        nextEventID += 1
        return Registration(eventID: eventID, reference: reference, shortcut: shortcut)
    }

    private func unregister(_ id: UUID) {
        if let registration = registrations.removeValue(forKey: id) {
            _ = UnregisterEventHotKey(registration.reference)
        }
    }

    func summon(eventID: UInt32) -> Bool {
        guard let id = registrations.first(where: { $0.value.eventID == eventID })?.key else { return false }
        summon(id: id)
        return true
    }

    func summon(id: UUID) {
        guard NSApp.modalWindow == nil, NSApp.keyWindow?.sheetParent == nil,
              let delegate = NSApp.delegate as? AppDelegate else { return }
        delegate.summonHistoryItem(id: id)
    }

    func hasBinding<S: Sequence>(among ids: S) -> Bool where S.Element == UUID {
        ids.contains { shortcuts[$0] != nil }
    }

    func update(_ candidate: KeyboardShortcut?, for id: UUID) -> String? {
        let repository = HistoryRepository.shared
        guard repository.config(id: id) != nil else {
            return NSLocalizedString("History Shortcut Record Missing", comment: "")
        }
        let shortcut = candidate.map(IncognitoOpening.canonical)
        var newRegistration: Registration?
        if let shortcut {
            guard shortcut.hasRequiredModifiers, shortcut.carbonKeyCode != nil else {
                return NSLocalizedString("History Shortcut Requires Supported Key", comment: "")
            }
            if let conflict = Self.reservedCommand(for: shortcut) {
                return String(format: NSLocalizedString("Shortcut Conflicts With %@", comment: ""), conflict)
            }
            let definition = KeyboardShortcutDefinition(id: "history.reopen.\(id)", titleKey: "Set History Global Shortcut",
                                                        defaultShortcut: nil, noteKey: nil)
            if let error = KeyboardShortcutStore.shared.validationMessage(shortcut, for: definition, historyID: id) {
                return error
            }
            if registrations[id]?.shortcut == shortcut { return nil }
            guard let registration = register(shortcut) else {
                return NSLocalizedString("History Shortcut Registration Failed", comment: "")
            }
            newRegistration = registration
        }
        // 新键位注册及持久化均成功后才释放旧键位。
        guard repository.setGlobalShortcut(shortcut, for: id) else {
            if let newRegistration { _ = UnregisterEventHotKey(newRegistration.reference) }
            return NSLocalizedString("History Shortcut Save Failed", comment: "")
        }
        unregister(id)
        registrations[id] = newRegistration
        reload()
        return nil
    }

    private static func reservedCommand(for shortcut: KeyboardShortcut) -> String? {
        if shortcut.modifiers == .control,
           "0123456789abcdefghijklmnopqrstuvwxyz".contains(shortcut.keyEquivalent), !shortcut.keyEquivalent.isEmpty {
            return NSLocalizedString("Foil Overview", comment: "")
        }
        if shortcut.modifiers == .command, "123456789ei".contains(shortcut.keyEquivalent), !shortcut.keyEquivalent.isEmpty {
            return NSLocalizedString("History Shortcut Local Commands", comment: "")
        }
        return nil
    }
}
