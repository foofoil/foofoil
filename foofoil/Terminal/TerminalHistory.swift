import Foundation

public nonisolated struct TerminalHistoryRecord: Codable, Equatable, Identifiable, Sendable {
    nonisolated struct Command: Codable, Equatable, Sendable {
        var line: Int
        let text: String
        // 旧版只有命令文本和大致行号，缺省时仅在提示符和锚点吻合后恢复行内按钮。
        var isConfirmedEcho: Bool? = nil
    }

    public let id: String
    let startedAt: Date?
    var output: String
    var commands: [Command] = []

    var lines: [String] { output.components(separatedBy: "\n") }

    static func legacy(_ text: String?) -> [Self] {
        guard let text, !text.isEmpty else { return [] }
        return bounded([Self(id: "legacy", startedAt: nil, output: text)])
    }

    /// 按会话时间淘汰旧记录，截断首行时同步移除其命令锚点。
    static func bounded(_ records: [Self]) -> [Self] {
        var remainingLines = 500
        var remainingBytes = 128 * 1_024
        var retained: [Self] = []
        for original in records.sorted(by: {
            let first = $0.startedAt ?? .distantPast
            let second = $1.startedAt ?? .distantPast
            return first == second ? $0.id > $1.id : first > second
        }) {
            guard remainingLines > 0, remainingBytes > 0 else { break }
            var record = original
            let lines = original.lines
            let commands = Dictionary(grouping: original.commands, by: \.line)
            var keptLines: [String] = []
            var keptCommands: [Int: [Command]] = [:]
            for index in lines.indices.reversed() {
                guard remainingLines > 0, remainingBytes > 0 else { break }
                let line = lines[index]
                let cost = line.utf8.count + 1
                if cost > remainingBytes {
                    let suffix = line.utf8.suffix(max(0, remainingBytes - 1))
                    let valid = suffix.drop(while: { $0 & 0xC0 == 0x80 })
                    if !valid.isEmpty { keptLines.append(String(decoding: valid, as: UTF8.self)) }
                    remainingBytes = 0
                    break
                }
                keptLines.append(line)
                remainingBytes -= cost
                remainingLines -= 1
                for command in commands[index] ?? [] {
                    let cost = command.text.utf8.count + 1
                    guard cost <= remainingBytes else { break }
                    remainingBytes -= cost
                    keptCommands[index, default: []].append(command)
                }
            }
            guard !keptLines.isEmpty, !original.output.isEmpty || !keptCommands.isEmpty else { continue }
            let dropped = lines.count - keptLines.count
            record.output = keptLines.reversed().joined(separator: "\n")
            record.commands = original.commands.compactMap { command in
                guard keptCommands[command.line]?.contains(command) == true else { return nil }
                var command = command
                command.line -= dropped
                return command
            }
            retained.append(record)
        }
        return retained
    }

    static func merged(_ records: [Self], with updates: [Self]) -> [Self] {
        let updatedIDs = Set(updates.map(\.id))
        return bounded(records.filter { !updatedIDs.contains($0.id) } + updates)
    }
}

extension TerminalHistoryRecord {
    nonisolated struct Row: Identifiable {
        let id: Int
        let text: String
        let command: String?
    }

    var rows: [Row] {
        let lines = lines
        var commandsByLine: [Int: [Command]] = [:]
        var usedEchoLines: Set<Int> = []
        var previousLine = 0
        // 旧档仍有 Shell 提交的命令。只在原锚点或上一行核对提示符，且同一回显行只绑定一次。
        for command in commands {
            guard lines.indices.contains(command.line) else { continue }
            var display = command
            if command.isConfirmedEcho == nil {
                let candidates = [command.line - 1, command.line].filter { index in
                    lines.indices.contains(index) && index >= previousLine && !usedEchoLines.contains(index)
                        && Self.hasPromptBeforeCommand(command.text, in: lines[index])
                }
                if candidates.count == 1, let resolved = candidates.first {
                    display.line = resolved
                    display.isConfirmedEcho = true
                }
            }
            if display.isConfirmedEcho == true { usedEchoLines.insert(display.line) }
            previousLine = max(previousLine, display.line)
            commandsByLine[display.line, default: []].append(display)
        }

        var rows: [Row] = []
        for (index, line) in lines.enumerated() {
            let commands = commandsByLine[index] ?? []
            let echoed = commands.count == 1 && commands[0].isConfirmedEcho == true
            if !echoed {
                for command in commands {
                    rows.append(.init(id: rows.count, text: command.text, command: command.text))
                }
            }
            rows.append(.init(id: rows.count, text: line, command: echoed ? commands[0].text : nil))
        }
        return rows
    }

    /// 终端行编辑器可能用空格擦除右提示符；这些空格不属于已提交命令。
    static func prefixBeforeEcho(_ command: String, in line: String) -> Substring? {
        guard !command.contains("\n") else { return nil }
        let text = command.trimmingCharacters(in: .whitespaces)
        let echo = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, echo.hasSuffix(text) else { return nil }
        let prefix = echo.dropLast(text.count)
        guard prefix.isEmpty || prefix.last?.isWhitespace == true || prefix.last.map(isPromptDelimiter) == true else { return nil }
        return prefix
    }

    private static func hasPromptBeforeCommand(_ command: String, in line: String) -> Bool {
        guard let prefix = prefixBeforeEcho(command, in: line), !prefix.isEmpty else { return false }
        let prompt = prefix.trimmingCharacters(in: .whitespaces)
        if prompt.last.map(isPromptDelimiter) == true { return true }
        // Oh My Zsh 等主题把箭头放在路径前，而不是命令前。
        guard let marker = prompt.first, "➜❯❱➤".contains(marker) else { return false }
        return prompt.dropFirst().first?.isWhitespace ?? true
    }

    private static func isPromptDelimiter(_ glyph: Character) -> Bool {
        "$#%>❯❱➜".contains(glyph)
    }

}

nonisolated struct TerminalHistoryMatch: Equatable {
    let recordID: String
    let rowID: Int
    let range: NSRange
}
