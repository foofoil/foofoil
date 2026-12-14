import AppKit
import CoreText
import SwiftTerm
import Combine
import Darwin

/// 一次运行期会话持有视图和 PTY，SwiftUI 重绘不会创建新 Shell。
@MainActor
final class TerminalSession: NSObject, ObservableObject, @preconcurrency LocalProcessTerminalViewDelegate {
    enum State: Equatable { case waiting, running, closing, exited(Int32?), failed(String) }
    struct SSHPasswordPrompt {
        let destination: TerminalLaunchConfiguration.SSH
        let isAccountPassword: Bool
    }
    let id = UUID().uuidString
    let configuration: TerminalLaunchConfiguration
    @Published private(set) var previousHistory: [TerminalHistoryRecord]
    @Published private(set) var isAtShellPrompt = false
    private(set) var startedAt: Date?
    private let historyToken = UUID().uuidString
    private var historyTail = 0
    private var historyPromptRow: Int?
    private struct EditorEcho {
        let row: Int
        let text: String?
        let textBeforeCursor: String?
        weak var line: BufferLine?
    }
    private var historyEditorEcho: EditorEcho?
    private struct CommandAnchor {
        let row: Int
        let text: String
        weak var line: BufferLine?
        let verifiedEcho: String?
        let echoWithRightPrompt: String?
    }
    private var commandAnchors: [CommandAnchor] = []
    private var clearedHistory: TerminalHistoryRecord?
    var previousOutput: String? { Self.renderTranscript(previousHistory.reversed().map(\.output)) }
    var onOutputSnapshotChanged: (() -> Void)?
    var onConnected: (() -> Void)?
    private(set) var hasConnected = false
    /// Shell 自行结束后通知宿主；宿主据此关闭箔片，不再停留在已结束界面。
    var onSessionEnded: (() -> Void)?
    private var snapshotSave: Task<Void, Never>?
    private(set) var hasStarted = false
    /// 标记本次结束来自 Shell 自身退出，而不是宿主主动停止。
    private var endedByShell = false
    let view = FoilTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
    @Published private(set) var state: State = .waiting
    private var bootstrap: TerminalBootstrap?
    private var closing: Task<Void, Never>?
    private var managedPID: pid_t?
    private var finalExitCode: Int32?
    private var sshAskPass: TerminalSSHAskPassListener?
    private var sshDiagnostics: TerminalSSHDiagnostics?
    private var passwordRequest: (client: TerminalSSHAskPassListener.Client, prompt: SSHPasswordPrompt)?
    private var passwordToRemember: (password: String, destination: TerminalLaunchConfiguration.SSH)?
    private var passwordAccepted = false
    private var triedSavedPassword = false
    private var cancelledSSHPassword = false
    @Published var allowsSSHPasswordStorage = true {
        didSet {
            if !allowsSSHPasswordStorage { passwordToRemember = nil }
        }
    }
    @Published private(set) var sshPasswordPrompt: SSHPasswordPrompt? {
        didSet { view.blocksKeyboardInput = needsSSHPassword }
    }
    var needsSSHPassword: Bool { sshPasswordPrompt != nil }
    @Published private(set) var sshPasswordSaveFailed = false
    var stateName: String {
        switch state { case .waiting: return "waiting"; case .running: return "running"; case .closing: return "closing"; case .exited: return "exited"; case .failed: return "failed" }
    }
    var isHistoryCheckpointActive: Bool { state == .running || state == .closing }
    var isRunning: Bool { view.process.running && state == .running }

    init(configuration: TerminalLaunchConfiguration, previousOutput: String? = nil, history: [TerminalHistoryRecord]? = nil) {
        self.configuration = configuration
        self.previousHistory = TerminalHistoryRecord.bounded(history ?? TerminalHistoryRecord.legacy(previousOutput.map(Self.boundedScrollback)))
        super.init()
        view.processDelegate = self
        view.nativeBackgroundColor = .textBackgroundColor
        view.nativeForegroundColor = .textColor
        view.font = DocumentFontCatalog.terminalFont(size: 14)
        view.applyDocumentStyle(font: view.font, foregroundColor: nil, backgroundColor: nil)
        view.getTerminal().changeHistorySize(1_000)
        view.outputDidChange = { [weak self] in self?.scheduleSnapshotSave() }
        view.inputMaySubmit = { [weak self] in self?.setShellPrompt(false) }
        if configuration.ssh == nil {
            view.getTerminal().parser.oscHandlers[TerminalShellIntegration.osc] = { [weak self] payload in
                self?.receiveShellHistoryMarker(payload)
            }
        }
        if configuration.ssh != nil {
            view.expectReadyMarker(TerminalBootstrap.readyMarker(id)) { [weak self] in
                guard let self, !self.hasConnected else { return }
                self.hasConnected = true
                self.onConnected?()
            }
        }
    }

    var historySnapshot: [TerminalHistoryRecord] {
        TerminalHistoryRecord.merged(previousHistory, with: currentHistoryRecord.map { [$0] } ?? [])
    }

    var currentHistoryRecord: TerminalHistoryRecord? {
        TerminalHistoryRecord.bounded([combinedHistory(with: bufferHistory())].compactMap { $0 }).first
    }

    private func combinedHistory(with live: TerminalHistoryRecord?) -> TerminalHistoryRecord? {
        guard var history = clearedHistory else { return live }
        guard let live else { return history }
        let lineOffset = history.lines.count
        history.output += "\n" + live.output
        history.commands += live.commands.map { command in
            var command = command
            command.line += lineOffset
            return command
        }
        return history
    }

    private func bufferHistory(omittingPreservedPrompt: Bool = false) -> TerminalHistoryRecord? {
        guard let startedAt else { return nil }
        let terminal = view.getTerminal()
        let firstRow: Int
        var lines: [String]
        var rowsByLine: [ObjectIdentifier: Int] = [:]
        if terminal.isCurrentBufferAlternate {
            // 备用屏幕期间仍只归档普通缓冲区。
            lines = String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self).components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            firstRow = historyTail - lines.count + 1
            while lines.last == "" { lines.removeLast() }
        } else {
            let tail = findHistoryTail()
            var collected: [String] = []
            var oldest = tail
            for row in stride(from: tail, through: 0, by: -1) {
                guard let line = terminal.getScrollInvariantLine(row: row), collected.count < 500 else { break }
                let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true)
                if !collected.isEmpty || !text.isEmpty {
                    if !commandAnchors.isEmpty { rowsByLine[ObjectIdentifier(line)] = row }
                    collected.append(text)
                    oldest = row
                }
            }
            lines = collected.reversed()
            firstRow = oldest
        }

        guard let lower = lines.firstIndex(where: { !$0.isEmpty }) else { return nil }
        let commands = commandAnchors.compactMap { anchor -> TerminalHistoryRecord.Command? in
            let mappedRow = anchor.line.flatMap { rowsByLine[ObjectIdentifier($0)] }
            let row = mappedRow ?? anchor.row
            let index = row - firstRow
            // 行在重排中被替换时仍保留命令事件，只有原行和原回显都仍匹配才行内显示。
            guard index >= 0 else { return nil }
            let insertion = min(max(lower, index), lines.count - 1)
            let echo = lines[insertion].trimmingCharacters(in: .whitespaces)
            let hasEcho = mappedRow != nil && index == insertion
                && (anchor.verifiedEcho == echo || anchor.echoWithRightPrompt == echo)
            return .init(line: insertion - lower, text: anchor.text, isConfirmedEcho: hasEcho)
        }
        if omittingPreservedPrompt, isAtShellPrompt, firstRow + lines.count - 1 == historyCursorRow(),
           !commands.contains(where: { $0.line == lines.count - 1 - lower }) {
            // 清屏后仍会显示这个提示符，归档时避免保存两遍。
            lines.removeLast()
            guard lower < lines.count else { return nil }
        }
        let output = lines[lower...].joined(separator: "\n")
        return .init(id: id, startedAt: startedAt, output: output, commands: commands)
    }

    /// 手动导出普通屏幕缓冲区，不套用历史持久化的行数限制。
    var outputTranscript: String? {
        let current = hasStarted
            ? String(decoding: view.getTerminal().getBufferAsData(kind: .normal), as: UTF8.self).trimmingCharacters(in: .newlines)
            : ""
        let currentOutput = [clearedHistory?.output, current.isEmpty ? nil : current].compactMap { $0 }.joined(separator: "\n")
        return Self.renderTranscript(previousHistory.reversed().map(\.output) + (currentOutput.isEmpty ? [] : [currentOutput]))
    }

    private static func renderTranscript(_ outputs: [String]) -> String? {
        guard !outputs.isEmpty else { return nil }
        return outputs.joined(separator: "\n\n── " + NSLocalizedString("Terminal Session Record", comment: "") + " ──\n")
    }

    private func setShellPrompt(_ ready: Bool) {
        if isAtShellPrompt != ready { isAtShellPrompt = ready }
    }

    private func receiveShellHistoryMarker(_ payload: ArraySlice<UInt8>) {
        let prefix = "foofoil-history-\(historyToken);"
        guard payload.count <= prefix.utf8.count + 12_000,
              payload.starts(with: prefix.utf8) else { return }
        let value = payload.dropFirst(prefix.utf8.count)
        switch String(decoding: value.prefix(8), as: UTF8.self) {
        case "prompt":
            historyEditorEcho = nil
            let terminal = view.getTerminal()
            if !terminal.isCurrentBufferAlternate { historyPromptRow = historyCursorRow() }
            setShellPrompt(true)
        case "busy":
            setShellPrompt(false)
        case "submit":
            setShellPrompt(false)
            if !view.getTerminal().isCurrentBufferAlternate {
                historyEditorEcho = editorEcho(at: historyCursorRow(), isEditing: true)
            }
        case "command;":
            setShellPrompt(false)
            guard let bytes = Data(base64Encoded: Data(value.dropFirst(8))),
                  bytes.count <= TerminalShellIntegration.maximumCommandBytes,
                  let text = String(data: bytes, encoding: .utf8),
                  Self.isHistoryCommand(text) else { return }
            anchorHistoryCommand(text)
        default: break
        }
    }

    nonisolated static func isHistoryCommand(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.unicodeScalars.allSatisfy {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }
    }

    /// 在 Shell 执行前验证回显。后续输出只用于显示，不能再参与命令识别。
    private func anchorHistoryCommand(_ text: String) {
        let terminal = view.getTerminal()
        guard !terminal.isCurrentBufferAlternate else { return }
        let cursorRow = historyCursorRow()
        // zsh 的行编辑器先发标记，以免用户 preexec 钩子的输出被当成回显。
        let candidate = historyEditorEcho ?? editorEcho(at: cursorRow, isEditing: false)
        historyEditorEcho = nil
        var verifiedEcho: String?
        var echoWithRightPrompt: String?
        if let promptRow = historyPromptRow, candidate.row >= promptRow, let echo = candidate.text {
            if TerminalHistoryRecord.prefixBeforeEcho(text, in: echo) != nil {
                verifiedEcho = echo.trimmingCharacters(in: .whitespaces)
            } else if let input = candidate.textBeforeCursor,
                      TerminalHistoryRecord.prefixBeforeEcho(text, in: input) != nil {
                // 提交后 ZLE 可能清除右提示符；有无它都是同一条已确认的回显。
                verifiedEcho = input.trimmingCharacters(in: .whitespaces)
                echoWithRightPrompt = echo.trimmingCharacters(in: .whitespaces)
            }
        }
        historyPromptRow = nil
        let row = verifiedEcho == nil ? cursorRow : candidate.row
        let line = verifiedEcho == nil ? terminal.getScrollInvariantLine(row: row) : candidate.line
        commandAnchors.removeAll { $0.row < historyTail - max(terminal.rows, 500) }
        if commandAnchors.count >= 500 { commandAnchors.removeFirst() }
        commandAnchors.append(.init(row: row, text: text, line: line,
                                    verifiedEcho: verifiedEcho, echoWithRightPrompt: echoWithRightPrompt))
    }

    private func editorEcho(at cursorRow: Int, isEditing: Bool) -> EditorEcho {
        let terminal = view.getTerminal()
        let column = terminal.getCursorLocation().x
        let row = !isEditing && column == 0 ? cursorRow - 1 : cursorRow
        let line = terminal.getScrollInvariantLine(row: row)
        let prefix = isEditing && column > 0
            ? line?.translateToString(endCol: min(column, terminal.cols), skipNullCellsFollowingWide: true)
            : nil
        return EditorEcho(row: row, text: line?.translateToString(trimRight: true, skipNullCellsFollowingWide: true),
                          textBeforeCursor: prefix, line: line)
    }

    private func historyCursorRow() -> Int {
        let terminal = view.getTerminal()
        return max(0, findHistoryTail() - terminal.rows + 1 + terminal.getCursorLocation().y)
    }

    /// SwiftTerm 的绝对行号不受手动回滚影响。普通缓冲区保留 1,000 行滚动历史。
    private func findHistoryTail() -> Int {
        let terminal = view.getTerminal()
        var lower = historyTail
        if terminal.getScrollInvariantLine(row: lower) == nil {
            lower = terminal.getScrollInvariantLine(row: 0) == nil ? max(0, lower - 512) : 0
            for _ in 0..<2_048 where terminal.getScrollInvariantLine(row: lower) == nil { lower += 512 }
        }
        guard terminal.getScrollInvariantLine(row: lower) != nil else { return historyTail }
        var upper = lower + 1
        while terminal.getScrollInvariantLine(row: upper) != nil { upper = lower + (upper - lower) * 2 }
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if terminal.getScrollInvariantLine(row: middle) == nil { upper = middle }
            else { lower = middle }
        }
        historyTail = lower
        return lower
    }

    func canInsertHistoryCommand(_ text: String) -> Bool {
        let terminal = view.getTerminal()
        return configuration.ssh == nil && isRunning && isAtShellPrompt && !view.hasMarkedText()
            && !terminal.isCurrentBufferAlternate && Self.isHistoryCommand(text)
            && (terminal.bracketedPasteMode || !Self.requiresBracketedPaste(text))
    }

    func insertHistoryCommand(_ text: String) {
        guard canInsertHistoryCommand(text),
              tcgetpgrp(view.process.childfd) == view.process.shellPid,
              let window = view.window else { return }
        window.makeKey()
        guard window.makeFirstResponder(view), canInsertHistoryCommand(text) else { return }
        view.selectNone()
        if Self.requiresBracketedPaste(text) {
            let paste = EscapeSequences.bracketedPasteStart + Array(text.utf8) + EscapeSequences.bracketedPasteEnd
            view.send(data: paste[...])
        } else {
            // 单行正文可直接进入编辑缓冲区，避免依赖 Shell 的括号粘贴键位。
            view.send(txt: text)
        }
    }

    private static func requiresBracketedPaste(_ text: String) -> Bool {
        text.contains("\n") || text.contains("\t")
    }

    /// 保留当前提示符、输入、光标列和会话历史，只清除其他显示及滚动缓冲区。
    func clearContent() {
        let terminal = view.getTerminal()
        let isNormalBuffer = !terminal.isCurrentBufferAlternate
        if isNormalBuffer, let history = combinedHistory(with: bufferHistory(omittingPreservedPrompt: true)) {
            clearedHistory = TerminalHistoryRecord.bounded([history]).first
        }
        let cursor = terminal.getCursorLocation()
        // 直接复制终端单元格，保留提示符颜色、宽字符及光标右侧尚在编辑的内容。
        view.scroll(toPosition: 1)
        let currentLine = terminal.getLine(row: cursor.y).map { BufferLine(from: $0) }
        view.feed(text: "\u{1b}[2J\u{1b}[3J\u{1b}[H")
        if let currentLine {
            terminal.getLine(row: 0)?.copyFrom(line: currentLine)
            view.feed(text: "\u{1b}[\(min(cursor.x + 1, terminal.cols))G")
            view.needsDisplay = true
        }
        view.invalidateThumbnail()
        guard isNormalBuffer else { return }
        commandAnchors.removeAll()
        historyTail = 0
        historyEditorEcho = nil
        historyPromptRow = isAtShellPrompt ? historyCursorRow() : nil
    }

    func updatePreviousHistory(_ records: [TerminalHistoryRecord]) {
        let history = records.filter { $0.id != id }
        guard history != previousHistory else { return }
        previousHistory = history
    }

    nonisolated static func boundedScrollback(_ text: String) -> String {
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        })).trimmingCharacters(in: .newlines)
        let lines = clean.split(separator: "\n", omittingEmptySubsequences: false).suffix(500).joined(separator: "\n")
        var bytes = Array(lines.utf8.suffix(128 * 1_024))
        // 截断点可能落在 UTF-8 多字节字符中，最多跳过三个前导残片。
        while !bytes.isEmpty {
            if let value = String(bytes: bytes, encoding: .utf8) { return value }
            bytes.removeFirst()
        }
        return ""
    }

    private func scheduleSnapshotSave() {
        guard onOutputSnapshotChanged != nil, snapshotSave == nil, state == .running else { return }
        // 持续输出最多每五秒保存一次，避免逐字符或无限推迟的防抖写入。
        snapshotSave = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            self.snapshotSave = nil
            self.onOutputSnapshotChanged?()
        }
    }

    func start() {
        guard state == .waiting else { return }
        if configuration.ssh != nil {
            do {
                let listener = try TerminalSSHAskPassListener { [weak self] client, prompt, parent in
                    guard let self else { return }
                    self.handleSSHAskPass(client, prompt: prompt, parent: parent)
                }
                sshDiagnostics = try TerminalSSHDiagnostics(directory: listener.directory) { [weak self] line in
                    self?.handleSSHDiagnostic(line)
                }
                sshAskPass = listener
            } catch {
                // 本地凭证通道无法建立时，保留系统 SSH 的普通终端认证。
                sshAskPass = nil
                sshDiagnostics = nil
            }
        }
        do {
            let launch = try TerminalBootstrap(configuration: configuration, terminalID: id, historyToken: historyToken,
                                               askPassSocket: sshAskPass?.path, sshDiagnosticsPath: sshDiagnostics?.path)
            bootstrap = launch
            state = .running
            view.startProcess(executable: launch.shell, args: launch.arguments,
                              environment: launch.environment.map { "\($0.key)=\($0.value)" }, currentDirectory: launch.workingDirectory)
            hasStarted = view.process.running
            if hasStarted { startedAt = Date() }
            managedPID = hasStarted ? view.process.shellPid : nil
            if !view.process.running {
                state = .failed("TERMINAL_START_FAILED")
                launch.cleanup()
                bootstrap = nil
                sshDiagnostics = nil
                sshAskPass = nil
            }
        } catch {
            sshDiagnostics = nil
            sshAskPass = nil
            state = .failed((error as? AgentFailure)?.code ?? "TERMINAL_START_FAILED")
        }
    }

    private func handleSSHAskPass(_ client: TerminalSSHAskPassListener.Client, prompt: String, parent: pid_t) {
        guard state == .running, var destination = configuration.ssh else { client.respond(.cancel); return }
        guard managedPID == parent else { client.respond(.terminal); return }
        let accountHost = TerminalSSHAskPass.accountPasswordHost(in: prompt, username: destination.username)
        guard let host = accountHost ?? TerminalSSHAskPass.interactivePasswordHost(in: prompt, username: destination.username) else {
            if prompt.hasSuffix("'s old password: ") {
                passwordToRemember = nil
                passwordAccepted = false
            }
            client.respond(.terminal)
            return
        }
        guard passwordRequest == nil else { client.respond(.cancel); return }
        // 用 OpenSSH 解析后的主机身份查找凭证，避免重用配置中改指向的 SSH 别名。
        destination.host = host
        let passwordPrompt = SSHPasswordPrompt(destination: destination, isAccountPassword: accountHost != nil)
        passwordRequest = (client, passwordPrompt)
        // keyboard-interactive 的提示由服务端提供。只收集当前响应，不读取或写入钥匙串。
        guard passwordPrompt.isAccountPassword else {
            sshPasswordPrompt = passwordPrompt
            return
        }
        passwordToRemember = nil
        passwordAccepted = false
        guard allowsSSHPasswordStorage, !triedSavedPassword else {
            sshPasswordPrompt = passwordPrompt
            return
        }
        triedSavedPassword = true
        Task { [weak self, weak client] in
            let password = await TerminalSSHPasswordStore.load(for: destination)
            guard let self, let client, self.passwordRequest?.client === client else { return }
            if self.allowsSSHPasswordStorage, let password, TerminalSSHAskPass.isValidPassword(password) {
                self.submitSSHPassword(password, remember: false)
            } else {
                self.sshPasswordPrompt = passwordPrompt
            }
        }
    }

    func submitSSHPassword(_ password: String, remember: Bool) {
        guard let request = passwordRequest, TerminalSSHAskPass.isValidPassword(password) else { return }
        if request.prompt.isAccountPassword {
            passwordToRemember = remember && allowsSSHPasswordStorage ? (password, request.prompt.destination) : nil
        }
        passwordRequest = nil
        sshPasswordPrompt = nil
        request.client.respond(.password, password: password)
    }

    func cancelSSHPassword() {
        guard let request = passwordRequest else { return }
        cancelledSSHPassword = true
        if let managedPID { kill(managedPID, SIGTERM) }
        passwordRequest = nil
        sshPasswordPrompt = nil
        request.client.respond(.cancel)
    }

    private func handleSSHDiagnostic(_ line: Data) {
        let message = String(decoding: line, as: UTF8.self)
        switch TerminalSSHDiagnostics.classify(message, pid: managedPID ?? 0) {
        case .visible:
            view.dataReceived(slice: Array(line)[...])
        case .passwordAccepted:
            passwordAccepted = true
        case .authenticated(let usingPassword):
            let credential = passwordToRemember
            passwordToRemember = nil
            guard allowsSSHPasswordStorage, usingPassword || passwordAccepted, let credential else { return }
            Task { [weak self] in
                let saved = await TerminalSSHPasswordStore.save(credential.password, for: credential.destination)
                self?.sshPasswordSaveFailed = !saved
            }
        case .internalMessage: break
        }
    }

    /// PTY 前台组和同一会话中的后台任务都参与判断；无法读取进程快照时保守确认。
    var needsCloseConfirmation: Bool {
        guard isRunning else { return false }
        let pid = view.process.shellPid
        let foreground = tcgetpgrp(view.process.childfd)
        guard foreground >= 0, let members = Self.sessionMembers(pid) else { return true }
        return foreground != pid || members.contains { $0.pid != pid }
    }

    static func confirmTermination() -> Bool {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Terminal Close Title", comment: "")
        alert.informativeText = NSLocalizedString("Terminal Close Message", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Terminate", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 不按父子 PID 递归越界追杀：只管理本次 PTY 的 session，脱离 session 的进程不在承诺范围。
    @discardableResult
    func stop() -> Task<Void, Never> {
        if let closing { return closing }
        // 会话已结束：没有残留进程需要清理，不重复走一遍挂断流程。
        if case .exited = state { return Task<Void, Never> {} }
        snapshotSave?.cancel(); snapshotSave = nil
        passwordRequest?.client.respond(.cancel)
        passwordRequest = nil
        sshPasswordPrompt = nil
        passwordToRemember = nil
        setShellPrompt(false)
        let pid = managedPID ?? 0
        state = .closing
        let task = Task { @MainActor [self] in
            if pid > 1 {
                // 以 pid + 启动时间校验身份；先请求挂断，再 TERM，最后 KILL。
                var members = Self.sessionMembers(pid) ?? []
                Self.signal(members, session: pid, signal: SIGHUP)
                // Shell 已退出且没有残留任务时立即继续，避免空等清理宽限期。
                if !members.isEmpty { try? await Task.sleep(for: .milliseconds(800)) }
                members = Self.sessionMembers(pid) ?? members.filter(Self.stillSameProcess)
                Self.signal(members, session: pid, signal: SIGTERM)
                // Shell 已退出且没有残留任务时立即继续，避免空等清理宽限期。
                if !members.isEmpty { try? await Task.sleep(for: .milliseconds(800)) }
                members = Self.sessionMembers(pid) ?? members.filter(Self.stillSameProcess)
                Self.signal(members, session: pid, signal: SIGKILL)
                if view.process.running { view.terminate() }
            }
            bootstrap?.cleanup(); bootstrap = nil
            sshDiagnostics?.drain()
            sshDiagnostics = nil
            sshAskPass = nil
            managedPID = nil
            // SSH 异常退出时保留终端输出，供用户查看连接错误并重试。
            let sshFailed = endedByShell && configuration.ssh != nil && finalExitCode != 0 && !cancelledSSHPassword
            state = sshFailed ? .failed("SSH_SESSION_FAILED") : .exited(finalExitCode)
            onOutputSnapshotChanged?()
            if endedByShell && !sshFailed {
                endedByShell = false
                // Shell 自行结束：通知宿主关闭箔片，不再显示启动新会话的入口。
                onSessionEnded?()
            }
            endedByShell = false
            closing = nil
        }
        closing = task
        return task
    }

    private struct Member { let pid: pid_t; let started: timeval }
    private static func processes() -> [kinfo_proc]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        for _ in 0..<3 {
            var length = 0
            guard sysctl(&mib, 4, nil, &length, nil, 0) == 0 else { return nil }
            var data = [kinfo_proc](repeating: kinfo_proc(), count: length / MemoryLayout<kinfo_proc>.stride + 32)
            length = data.count * MemoryLayout<kinfo_proc>.stride
            if sysctl(&mib, 4, &data, &length, nil, 0) == 0 { return Array(data.prefix(length / MemoryLayout<kinfo_proc>.stride)) }
            if errno != ENOMEM { return nil }
        }
        return nil
    }
    private static func sessionMembers(_ session: pid_t) -> [Member]? {
        processes()?.filter { getsid($0.kp_proc.p_pid) == session }.map { Member(pid: $0.kp_proc.p_pid, started: $0.kp_proc.p_starttime) }
    }
    private static func stillSameProcess(_ member: Member) -> Bool {
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, member.pid]
        return sysctl(&mib, 4, &info, &length, nil, 0) == 0 && length > 0
            && info.kp_proc.p_starttime.tv_sec == member.started.tv_sec
            && info.kp_proc.p_starttime.tv_usec == member.started.tv_usec
    }
    private static func signal(_ members: [Member], session: pid_t, signal: Int32) {
        for member in members where stillSameProcess(member) && getsid(member.pid) == session {
            kill(member.pid, signal)
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        sshDiagnostics?.drain()
        finalExitCode = exitCode.map { status in
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }
        if state != .closing {
            // PTY 进程自行结束（Ctrl+D 退出最后一层、脚本跑完等）：会话到此为止。
            endedByShell = true
            stop()
        }
    }
}

final class FoilTerminalView: LocalProcessTerminalView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        installClipboardHandler()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installClipboardHandler()
    }

    private func installClipboardHandler() {
        // SwiftTerm macOS 缺少 TerminalDelegate → TerminalViewDelegate 的 OSC 52 转发。
        // 复用引擎的流式解析，保留 SSH 分片与 BEL/ST 终止符处理，不支持读取剪贴板。
        getTerminal().parser.oscHandlers[52] = { [weak self] payload in
            guard let self, let separator = payload.firstIndex(of: UInt8(ascii: ";")) else { return }
            let destinations = payload[..<separator]
            guard destinations.isEmpty || destinations.contains(UInt8(ascii: "c")),
                  let content = Data(base64Encoded: Data(payload[payload.index(after: separator)...])) else { return }
            self.terminalDelegate?.clipboardCopy(source: self, content: content)
        }
    }

    private var isSelectingWithShift = false
    private var wheelRemainder: CGFloat = 0

    /// SwiftTerm 的鼠标入口不是 open，由窗口在命中终端时分发；Shift 选择锁定到整段手势结束。
    func handleTerminalPointerEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .scrollWheel:
            handleTerminalScrollWheel(event)
        case .leftMouseDown:
            isSelectingWithShift = event.modifierFlags.contains(.shift)
            window?.makeFirstResponder(self)
            withLocalSelection { super.mouseDown(with: event) }
        case .leftMouseDragged:
            if allowMouseReporting, !isSelectingWithShift, getTerminal().mouseMode == .buttonEventTracking {
                // 上游仅在 anyEvent 模式发送拖动；1002 模式也必须把按键期间的移动交给 TUI。
                let terminal = getTerminal()
                let hit = terminalMouseHit(event)
                let flags = terminal.encodeButton(button: 0, release: false,
                    shift: event.modifierFlags.contains(.shift), meta: event.modifierFlags.contains(.option),
                    control: event.modifierFlags.contains(.control))
                terminal.sendMotion(buttonFlags: flags, x: hit.col, y: hit.row, pixelX: hit.x, pixelY: hit.y)
            } else {
                withLocalSelection { super.mouseDragged(with: event) }
            }
        case .leftMouseUp:
            withLocalSelection { super.mouseUp(with: event) }
            isSelectingWithShift = false
        case .mouseMoved where isSelectingWithShift:
            break
        default:
            return false
        }
        return true
    }

    var hasLocalSelectionGesture: Bool { isSelectingWithShift }

    private func withLocalSelection(_ action: () -> Void) {
        let reporting = allowMouseReporting
        if isSelectingWithShift { allowMouseReporting = false }
        defer { allowMouseReporting = reporting }
        action()
    }

    private func handleTerminalScrollWheel(_ event: NSEvent) {
        let terminal = getTerminal()
        guard allowMouseReporting, terminal.mouseMode != .off,
              !event.modifierFlags.contains(.shift), !isSelectingWithShift else {
            wheelRemainder = 0
            super.scrollWheel(with: event)
            return
        }
        // 触控板按字符行累计像素，避免每个细小位移都变成一次滚轮按键。
        if event.phase == .began { wheelRemainder = 0 }
        let height = max(1, ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)))
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / height : event.scrollingDeltaY
        if delta == 0 { return }
        if wheelRemainder * delta < 0 { wheelRemainder = 0 }
        wheelRemainder += delta
        let pending = Int(abs(wheelRemainder))
        let steps = min(32, pending)
        guard steps > 0 else { return }
        let up = wheelRemainder > 0
        wheelRemainder -= CGFloat(pending) * (up ? 1 : -1)
        let hit = terminalMouseHit(event)
        let flags = terminal.encodeButton(button: up ? 4 : 5, release: false,
            shift: false, meta: event.modifierFlags.contains(.option), control: event.modifierFlags.contains(.control))
        for _ in 0..<steps {
            terminal.sendEvent(buttonFlags: flags, x: hit.col, y: hit.row, pixelX: hit.x, pixelY: hit.y)
        }
    }

    private func terminalMouseHit(_ event: NSEvent) -> (col: Int, row: Int, x: Int, y: Int) {
        let terminal = getTerminal()
        let point = convert(event.locationInWindow, from: nil)
        let width = max(1, font.advancement(forGlyph: font.glyph(withName: "W")).width)
        let height = max(1, ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)))
        return (min(terminal.cols - 1, max(0, Int(point.x / width))),
                min(terminal.rows - 1, max(0, Int((frame.height - point.y) / height))),
                Int(max(0, min(bounds.width, point.x))),
                Int(max(0, min(bounds.height, bounds.height - point.y))))
    }

    private var markedInput = ""
    private var markedSelection = NSRange(location: 0, length: 0)
    private var compositionView: TerminalCompositionView?

    /// SwiftTerm 1.10.1 的组合态接口为空实现；预编辑只保存在视图里，提交前不能写入 PTY。
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let text = Self.inputString(string) else { return }
        let previous = markedInput as NSString
        let replacement = replacementRange.location == NSNotFound
            ? NSRange(location: 0, length: previous.length)
            : Self.clampedInputRange(replacementRange, length: previous.length)
        markedInput = previous.replacingCharacters(in: replacement, with: text)
        let selection = Self.clampedInputRange(selectedRange, length: (text as NSString).length)
        markedSelection = NSRange(location: replacement.location + selection.location, length: selection.length)
        updateCompositionPresentation()
    }

    override func hasMarkedText() -> Bool { !markedInput.isEmpty }
    override func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: (markedInput as NSString).length)
            : NSRange(location: NSNotFound, length: 0)
    }
    override func selectedRange() -> NSRange {
        hasMarkedText() ? markedSelection : super.selectedRange()
    }
    override func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .markedClauseSegment] }

    override func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location != NSNotFound,
              range.location < (markedInput as NSString).length else { return nil }
        let actual = Self.clampedInputRange(range, length: (markedInput as NSString).length)
        actualRange?.pointee = actual
        return NSAttributedString(string: (markedInput as NSString).substring(with: actual), attributes: [.font: font])
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let text = Self.inputString(string) else { return }
        clearMarkedInput()
        // 上游只接受 NSString，输入法也可能传 NSAttributedString，统一转成正文后只发送一次。
        super.insertText(text, replacementRange: replacementRange)
    }

    override func unmarkText() {
        guard hasMarkedText() else { return }
        // 按 NSTextInputClient 约定，解除标记等价于接受当前预编辑；取消由空 setMarkedText 表达。
        insertText(markedInput, replacementRange: markedRange())
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard hasMarkedText(), let window, let compositionView else {
            return super.firstRect(forCharacterRange: range, actualRange: actualRange)
        }
        let actual = Self.clampedInputRange(range, length: (markedInput as NSString).length)
        actualRange?.pointee = actual
        let prefix = (markedInput as NSString).substring(to: actual.location) as NSString
        let width = prefix.size(withAttributes: [.font: font]).width
        let selected = (markedInput as NSString).substring(with: actual) as NSString
        let rect = NSRect(x: width, y: 0, width: max(1, selected.size(withAttributes: [.font: font]).width),
                          height: compositionView.bounds.height)
        return window.convertToScreen(compositionView.convert(rect, to: nil))
    }

    override func layout() {
        super.layout()
        if hasMarkedText() { updateCompositionPresentation() }
    }

    private static func inputString(_ value: Any) -> String? {
        (value as? NSAttributedString)?.string ?? value as? String
    }

    private static func clampedInputRange(_ range: NSRange, length: Int) -> NSRange {
        let start = range.location == NSNotFound ? length : min(range.location, length)
        return NSRange(location: start, length: min(range.length, length - start))
    }

    private func clearMarkedInput() {
        markedInput = ""
        markedSelection = NSRange(location: 0, length: 0)
        compositionView?.isHidden = true
    }

    private func updateCompositionPresentation() {
        guard hasMarkedText() else { compositionView?.isHidden = true; return }
        if compositionView == nil {
            let overlay = TerminalCompositionView()
            addSubview(overlay)
            compositionView = overlay
        }
        guard let overlay = compositionView else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: nativeForegroundColor, .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        let text = NSMutableAttributedString(string: markedInput, attributes: attributes)
        if markedSelection.length > 0 {
            text.addAttributes([.backgroundColor: NSColor.selectedTextBackgroundColor,
                                .foregroundColor: NSColor.selectedTextColor], range: markedSelection)
        }
        overlay.text = text
        overlay.caretOffset = (markedInput as NSString).substring(to: markedSelection.location)
            .size(withAttributes: [.font: font]).width
        overlay.fillColor = nativeBackgroundColor
        let anchor = super.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let origin = window.map { convert($0.convertFromScreen(anchor), from: nil).origin } ?? .zero
        overlay.frame = NSRect(origin: origin, size: NSSize(width: max(1, overlay.text.size().width + 2),
                                                           height: max(anchor.height, overlay.text.size().height)))
        overlay.isHidden = false
        overlay.needsDisplay = true
    }

    struct SearchSpan { let row: Int; let columns: Range<Int> }
    struct SearchMatch {
        let spans: [SearchSpan]
        var row: Int { spans.first?.row ?? 0 }
    }
    private var searchOverlay: TerminalSearchOverlay?
    var searchHighlights: [SearchMatch] = [] {
        didSet {
            if searchOverlay == nil, !searchHighlights.isEmpty {
                let overlay = TerminalSearchOverlay(frame: NSRect(origin: .zero, size: bounds.size))
                overlay.terminalView = self
                overlay.autoresizingMask = [.width, .height]
                addSubview(overlay)
                searchOverlay = overlay
            }
            searchOverlay?.needsDisplay = true
        }
    }

    // SwiftTerm 滚动时只重绘终端本身；子视图必须同步失效，不能沿用上一屏的高亮。
    override var needsDisplay: Bool {
        didSet { if needsDisplay { searchOverlay?.needsDisplay = true } }
    }
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        searchOverlay?.needsDisplay = true
        // SwiftTerm 的同步输出也可能在没有新 PTY 数据时结束并重绘。
        invalidateThumbnail()
    }
    private var searchCurrent = 0
    private var searchColor = NSColor.systemYellow
    private var searchRowCount = 0

    /// 按实际单元格映射 UTF-16 偏移，保留中文宽字符与组合字符的列位置。
    func updateSearch(query: String, color: NSColor) {
        let terminal = getTerminal()
        let rows = String(decoding: terminal.getBufferAsData(), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        searchRowCount = max(0, rows.count - 1)
        searchColor = color
        var text = ""
        var cells: [(row: Int, start: Int, end: Int)] = []
        for row in 0..<searchRowCount {
            if row > 0 {
                // 复用终端自己的复制语义辨别软换行，长关键字跨屏幕行时仍只算一条。
                let boundary = terminal.getText(start: Position(col: terminal.cols, row: row - 1), end: Position(col: 0, row: row))
                if boundary.contains("\n") || rows[row].isEmpty {
                    text += "\n"; cells.append((row: row, start: 0, end: 0))
                }
            }
            var rowText = ""
            var rowCells: [(row: Int, start: Int, end: Int)] = []
            var meaningfulLength = 0
            for col in 0..<terminal.cols {
                let cell = terminal.buffer.getChar(atBufferRelative: Position(col: col, row: row))
                guard cell.width > 0 else { continue }
                let character = terminal.getCharacter(for: cell)
                let value = character == "\0" ? " " : String(character)
                rowText += value
                rowCells += Array(repeating: (row: row, start: col, end: col + Int(cell.width)), count: value.utf16.count)
                if character != "\0" { meaningfulLength = rowCells.count }
            }
            text += (rowText as NSString).substring(to: meaningfulLength)
            cells += rowCells.prefix(meaningfulLength)
        }
        var matches: [SearchMatch] = []
        for range in FoilContentSearch.ranges(in: text, query: query) where NSMaxRange(range) <= cells.count {
            var spans: [SearchSpan] = []
            for cell in cells[range.location..<NSMaxRange(range)] where cell.end > cell.start {
                if let last = spans.last, last.row == cell.row {
                    spans[spans.count - 1] = SearchSpan(row: cell.row, columns: last.columns.lowerBound..<cell.end)
                } else { spans.append(SearchSpan(row: cell.row, columns: cell.start..<cell.end)) }
            }
            if !spans.isEmpty { matches.append(SearchMatch(spans: spans)) }
        }
        searchHighlights = matches
    }

    func revealSearchMatch(_ index: Int) {
        guard searchHighlights.indices.contains(index) else { return }
        searchCurrent = index
        let terminal = getTerminal()
        let maxScroll = max(0, searchRowCount - terminal.rows)
        if maxScroll > 0 { scroll(toPosition: Double(max(0, searchHighlights[index].row - terminal.rows / 3)) / Double(maxScroll)) }
        if let clip = superview as? NSClipView {
            let rect = searchHighlightRect(for: searchHighlights[index].spans[0])
            let maximum = max(0, bounds.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: 0, y: min(maximum, max(0, rect.midY - clip.bounds.height / 2))))
        }
        needsDisplay = true
    }

    /// 与 SwiftTerm 的绘制使用同一套单元格度量及缓冲区行偏移。
    func searchHighlightRect(for span: SearchSpan) -> NSRect {
        let width = max(1, font.advancement(forGlyph: font.glyph(withName: "W")).width)
        let height = max(1, ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)))
        let row = span.row - getTerminal().getTopVisibleRow()
        return NSRect(x: CGFloat(span.columns.lowerBound) * width,
                      y: frame.height - CGFloat(row + 1) * height,
                      width: CGFloat(span.columns.count) * width, height: height)
    }

    fileprivate func drawSearchHighlights(in overlay: NSView) {
        guard !searchHighlights.isEmpty else { return }
        let terminal = getTerminal()
        for (index, match) in searchHighlights.enumerated() {
            for span in match.spans {
                let row = span.row - terminal.getTopVisibleRow()
                guard row >= 0, row < terminal.rows else { continue }
                let rect = overlay.convert(searchHighlightRect(for: span), from: self)
                searchColor.withAlphaComponent(index == searchCurrent ? 0.55 : 0.12).setFill()
                rect.fill(using: .sourceOver)
                if index == searchCurrent { searchColor.setStroke(); NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke() }
            }
        }
    }

    private struct ThumbnailState: Equatable {
        let bounds: NSRect
        let topRow: Int
    }
    private var cachedThumbnail: (state: ThumbnailState, image: CGImage)?

    func invalidateThumbnail() { cachedThumbnail = nil }

    /// 只在卡片取图或保存历史时绘制终端画布，直接生成缩略图尺寸的位图。
    func thumbnail() -> CGImage? {
        guard window != nil, !bounds.isEmpty else { return nil }
        let state = ThumbnailState(bounds: bounds, topRow: getTerminal().getTopVisibleRow())
        if let cachedThumbnail, cachedThumbnail.state == state { return cachedThumbnail.image }

        let scale = min(1, CGFloat(HistoryThumbnailGenerator.pixelSize) / max(bounds.width, bounds.height))
        guard let context = CGContext(
            data: nil, width: Int(ceil(bounds.width * scale)), height: Int(ceil(bounds.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: isFlipped)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nativeBackgroundColor.setFill()
            bounds.fill()
            draw(bounds)
        }
        guard let image = context.makeImage() else { return nil }
        cachedThumbnail = (state, image)
        return image
    }

    var outputDidChange: (() -> Void)?
    var inputMaySubmit: (() -> Void)?
    var blocksKeyboardInput = false
    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !blocksKeyboardInput else { return }
        // 在 Shell 的忙碌标记返回前也禁止回填。由应用送出的括号粘贴完整保留编辑状态。
        if !data.starts(with: EscapeSequences.bracketedPasteStart),
           data.contains(where: { $0 == 4 || $0 == 10 || $0 == 13 || $0 == 15 }) {
            inputMaySubmit?()
        }
        super.send(source: source, data: data)
    }
    private var readyMarker: [UInt8] = []
    private var readyPrefix: [UInt8] = []
    private var onReady: (() -> Void)?
    func expectReadyMarker(_ marker: [UInt8], onReady: @escaping () -> Void) {
        readyMarker = marker
        self.onReady = onReady
    }

    // 标记可能跨 PTY 数据块到达；只暂存可能属于标记的前缀，不吞掉登录提示。
    private func removingReadyMarker(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        guard !readyMarker.isEmpty else { return Array(bytes) }
        var output: [UInt8] = []
        for byte in bytes {
            readyPrefix.append(byte)
            while !readyPrefix.isEmpty && !readyMarker.starts(with: readyPrefix) {
                output.append(readyPrefix.removeFirst())
            }
            if !readyMarker.isEmpty && readyPrefix == readyMarker {
                readyPrefix.removeAll()
                readyMarker.removeAll()
                let callback = onReady
                onReady = nil
                callback?()
            }
        }
        return output
    }
    private var keyboardProtocol = TerminalKeyboardProtocol()

    override func dataReceived(slice: ArraySlice<UInt8>) {
        // 协商序列不能交给 SwiftTerm 当成恢复光标；响应仍经同一 PTY 返回给前台程序。
        let visible = removingReadyMarker(slice)
        for output in keyboardProtocol.receive(visible[...]) {
            switch output {
            case .display(let bytes):
                super.dataReceived(slice: bytes[...])
                invalidateThumbnail()
            case .reply(let text): send(txt: text)
            }
        }
        outputDidChange?()
    }

    /// SwiftTerm 的 keyDown 不是 open；窗口在终端持有焦点时统一从此入口分发。
    func handleTerminalKeyDown(with event: NSEvent) {
        if hasMarkedText() {
            // 上游 keyDown 会自行处理方向键/Control；组合期间所有按键必须先交给输入法。
            interpretKeyEvents([event])
        } else if let encoded = terminalKeyEncoding(for: event) {
            selectNone()
            send(txt: encoded)
        } else {
            super.keyDown(with: event)
        }
    }

    func terminalKeyEncoding(for event: NSEvent) -> String? {
        guard !hasMarkedText() else { return nil }
        return keyboardProtocol.encoding(for: event, optionAsMetaKey: optionAsMetaKey)
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        clearMarkedInput()
        if !readyPrefix.isEmpty {
            super.dataReceived(slice: readyPrefix[...])
            readyPrefix.removeAll()
            invalidateThumbnail()
        }
        keyboardProtocol = TerminalKeyboardProtocol()
        super.processTerminated(source, exitCode: exitCode)
    }
    private var documentForegroundColor: NSColor?
    private var documentBackgroundColor: NSColor?
    private var installedDarkPalette: Bool?

    func applyDocumentStyle(font: NSFont, foregroundColor: NSColor?, backgroundColor: NSColor?) {
        if self.font != font {
            self.font = font
            invalidateThumbnail()
        }
        // 只在样式改变时重设默认色，避免无关重绘覆盖 Shell/TUI 的运行期配色。
        guard installedDarkPalette == nil || documentForegroundColor != foregroundColor || documentBackgroundColor != backgroundColor else { return }
        documentForegroundColor = foregroundColor
        documentBackgroundColor = backgroundColor
        refreshDocumentColors()
    }

    private func refreshDocumentColors() {
        invalidateThumbnail()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nativeForegroundColor = documentForegroundColor ?? .textColor
            nativeBackgroundColor = documentBackgroundColor ?? .textBackgroundColor
            if let background = nativeBackgroundColor.usingColorSpace(.sRGB) {
                let dark = 0.2126 * background.redComponent + 0.7152 * background.greenComponent + 0.0722 * background.blueComponent < 0.5
                if installedDarkPalette != dark {
                    installColors(Self.ansiPalette(dark: dark))
                    installedDarkPalette = dark
                }
            }
        }
        needsDisplay = true
        if hasMarkedText() { updateCompositionPresentation() }
    }

    /// 保留 ANSI 色位语义；浅底使用较深的低饱和色，深底使用柔和亮色，避免默认荧光绿/青。
    private static func ansiPalette(dark: Bool) -> [SwiftTerm.Color] {
        let values: [UInt32] = dark ? [
            0x252C34, 0xD18A8C, 0x9AC49F, 0xCBB583, 0x97B3D8, 0xB49BC5, 0x8FBFC3, 0xCED6DE,
            0x65717F, 0xDEA0A1, 0xADD0B0, 0xD9C59B, 0xADC3E1, 0xC6AFD4, 0xA4CED0, 0xEDF1F5
        ] : [
            0x29323A, 0xB14F52, 0x3D7254, 0x8D6D30, 0x4E6FA9, 0x8B619A, 0x33777C, 0xD7DCE2,
            0x67727D, 0xBE5A5D, 0x467B5F, 0x97763D, 0x5C7DB3, 0x9770A7, 0x3B7E85, 0xF2F4F6
        ]
        return values.map { value in
            SwiftTerm.Color(red: UInt16((value >> 16) & 0xff) * 257,
                green: UInt16((value >> 8) & 0xff) * 257, blue: UInt16(value & 0xff) * 257)
        }
    }

    /// 终端引擎保存解析后的 RGB 色值，外观变化时需按当前视图重新解析系统语义色。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshDocumentColors()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let existingMenu = super.menu(for: event)
        guard let foil = window as? FloatingWindow else { return existingMenu }
        let menu = (existingMenu?.copy() as? NSMenu) ?? NSMenu()
        foil.appendFoilCommands(to: menu)
        return menu
    }

    /// 控制键及终端编辑快捷键先于应用菜单处理；常规 Command 菜单仍保留。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.control), !event.modifierFlags.contains(.command) {
            handleTerminalKeyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 预编辑复用一个普通子视图绘制，不创建额外窗口或第二个文本输入上下文。
private final class TerminalCompositionView: NSView {
    var text = NSAttributedString(string: "")
    var fillColor = NSColor.textBackgroundColor
    var caretOffset: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        fillColor.setFill()
        bounds.fill()
        text.draw(at: .zero)
        NSColor.labelColor.setFill()
        NSRect(x: caretOffset, y: 0, width: 1, height: bounds.height).fill()
    }
}

/// 搜索覆盖层不接受鼠标事件，也不改变终端的选择、输入或缓冲区属性。
private final class TerminalSearchOverlay: NSView {
    weak var terminalView: FoilTerminalView?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { terminalView?.drawSearchHighlights(in: self) }
}
