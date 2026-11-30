import AppKit
import SQLite3
import Testing
@testable import foofoil

@MainActor
struct HistoryGlobalShortcutTests {
    @Test func bindingsSurviveMigrationRenameAndStaleWindowSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("history.sqlite")
        let config = WindowConfig(id: UUID(), text: "Reference")
        #expect(HistoryRepository(databaseURL: url).upsert(config))

        var connection: OpaquePointer?
        try #require(sqlite3_open(url.path, &connection) == SQLITE_OK)
        #expect(sqlite3_exec(connection, "DROP TABLE history_global_shortcuts; PRAGMA user_version = 29;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)

        let repository = HistoryRepository(databaseURL: url)
        #expect(repository.initializationError == nil)
        #expect(repository.globalShortcuts()?.isEmpty == true)
        let shortcut = KeyboardShortcut(keyEquivalent: "r", modifiers: [.control, .command])
        #expect(repository.setGlobalShortcut(shortcut, for: config.id))
        #expect(repository.upsert(config))
        repository.rename(id: config.id, title: "Renamed")
        repository.touch(id: config.id)
        let reopened = HistoryRepository(databaseURL: url)
        #expect(reopened.globalShortcuts() == [.init(id: config.id, title: "Renamed", shortcut: shortcut)])
    }

    @Test func conflictingReplacementKeepsOldBindingAndDeletionFreesKey() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = HistoryRepository(databaseURL: root.appendingPathComponent("history.sqlite"))
        let first = WindowConfig(id: UUID(), text: "First", historyIsPinned: true)
        let second = WindowConfig(id: UUID(), text: "Second")
        #expect(repository.upsert(first))
        #expect(repository.upsert(second))
        let key = KeyboardShortcut(keyEquivalent: "+", modifiers: .control)
        let equivalent = KeyboardShortcut(keyEquivalent: "=", modifiers: [.control, .shift])
        let otherKey = KeyboardShortcut(keyEquivalent: "y", modifiers: [.control, .command])
        #expect(repository.setGlobalShortcut(key, for: first.id))
        #expect(repository.setGlobalShortcut(otherKey, for: second.id))
        #expect(!repository.setGlobalShortcut(equivalent, for: second.id))
        #expect(repository.globalShortcuts()?.first { $0.id == second.id }?.shortcut == otherKey)

        repository.removeAll(excluding: [])
        #expect(repository.globalShortcuts()?.map(\.id) == [first.id])
        #expect(!repository.setGlobalShortcut(otherKey, for: second.id))
        repository.remove(id: first.id)
        #expect(repository.globalShortcuts()?.isEmpty == true)

        let third = WindowConfig(id: UUID(), text: "Third")
        #expect(repository.upsert(third))
        #expect(repository.setGlobalShortcut(equivalent, for: third.id))
        #expect(repository.setGlobalShortcut(nil, for: third.id))
        #expect(repository.globalShortcuts()?.isEmpty == true)
        #expect(repository.config(id: third.id) != nil)
    }
}
