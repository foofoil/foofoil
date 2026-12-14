import Combine
import SwiftUI
import SwiftTerm

struct TerminalFoilView: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var appState: AppState
    @ObservedObject private var search: FoilContentSearch

    init(session: TerminalSession, appState: AppState) {
        self.session = session; self.appState = appState; self.search = appState.contentSearch
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.state != .waiting {
                TerminalSurface(session: session, font: appState.documentFont(size: CGFloat(appState.textFontSize)),
                    foregroundColor: appState.documentTextColor, backgroundColor: appState.contentBackgroundColor, isSearching: search.isPresented)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(!session.needsSSHPassword)
            }
            if let prompt = session.sshPasswordPrompt {
                TerminalSSHPasswordForm(prompt: prompt, session: session)
            }
            if session.sshPasswordSaveFailed {
                Text("Terminal SSH Password Save Failed").font(.caption).foregroundStyle(.red).padding(6)
            }
            switch session.state {
            case .waiting:
                VStack(alignment: .leading, spacing: 12) {
                    Label("Terminal Ready", systemImage: "terminal")
                    Text(session.configuration.workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path).font(.caption).textSelection(.enabled)
                    if !session.configuration.startupCommands.isEmpty {
                        Text("Terminal Trusted Script").font(.caption).foregroundStyle(.secondary)
                        ScrollView { Text(session.configuration.startupCommands).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }.frame(maxHeight: 180)
                    }
                    Button("Start Terminal") { session.start() }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            case .running: EmptyView()
            case .closing: Text("Terminal Closing").font(.caption).padding(6)
            case .exited(let code):
                // 会话结束后箔片会被宿主关闭，这里只保留退出信息作为兜底显示。
                Text(String(format: NSLocalizedString("Terminal Exit Format", comment: ""), code.map(String.init) ?? "—"))
                    .font(.caption).padding(8)
            case .failed(let code):
                if code == "SSH_SESSION_FAILED" {
                    HStack {
                        Text("Terminal SSH Failed").foregroundStyle(.red)
                        Spacer()
                        Button("Terminal SSH Retry") { appState.startTerminalForExplicitOpen() }
                    }.font(.caption).padding(8)
                } else {
                    Text(code).font(.caption).foregroundStyle(.red).padding(8)
                }
            }
        }
        .padding(8)
        .foregroundStyle(Color(nsColor: appState.documentTextColor ?? .textColor))
        .background(Color(nsColor: appState.contentBackgroundColor ?? .textBackgroundColor))
        .onChange(of: session.needsSSHPassword) { _, needsPassword in
            if !needsPassword { session.view.window?.makeFirstResponder(session.view) }
        }
    }
}

private struct TerminalSSHPasswordForm: View {
    let prompt: TerminalSession.SSHPasswordPrompt
    @ObservedObject var session: TerminalSession
    @State private var password = ""
    @State private var remember = false
    @State private var inputSource = TerminalPasswordInputSource()
    @FocusState private var passwordFocused: Bool

    private var canSubmit: Bool { TerminalSSHAskPass.isValidPassword(password) }

    var body: some View {
        let ssh = prompt.destination
        let title = prompt.isAccountPassword ? NSLocalizedString("Terminal SSH Password Destination", comment: "")
            : NSLocalizedString("Terminal SSH Interactive Password Destination", comment: "")
        VStack(alignment: .leading, spacing: 8) {
            Text(String(format: title, ssh.username, ssh.host, ssh.port)).font(.headline)
            SecureField("Terminal SSH Password", text: $password)
                .focused($passwordFocused)
                .onSubmit { submit() }
            if let status = inputSource.status {
                Text(LocalizedStringKey(status == .switched ? "Terminal SSH Input Source Switched" : "Terminal SSH Input Source Non-English"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if prompt.isAccountPassword && session.allowsSSHPasswordStorage {
                Toggle("Terminal SSH Remember Password", isOn: $remember).toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                Button("Cancel") { session.cancelSSHPassword() }
                Button("Terminal SSH Authenticate") { submit() }
                    .disabled(!canSubmit)
            }
        }
        .padding(12)
        .onAppear {
            if session.view.window?.isKeyWindow == true { inputSource.begin() }
            passwordFocused = true
        }
        .onDisappear { inputSource.end() }
        .onChange(of: passwordFocused) { _, focused in
            if focused, session.view.window?.isKeyWindow == true {
                inputSource.begin()
            } else {
                inputSource.end()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if passwordFocused, notification.object as? NSWindow === session.view.window { inputSource.begin() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if notification.object as? NSWindow === session.view.window { inputSource.end() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSTextInputContext.keyboardSelectionDidChangeNotification)
            .receive(on: RunLoop.main)) { _ in inputSource.selectionChanged() }
        .onChange(of: session.allowsSSHPasswordStorage) { _, allowed in
            if !allowed { remember = false }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        session.submitSSHPassword(password, remember: remember)
        password = ""
        remember = false
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let session: TerminalSession
    let font: NSFont
    let foregroundColor: NSColor?
    let backgroundColor: NSColor?
    let isSearching: Bool
    func makeNSView(context: Context) -> TerminalSearchViewport {
        let container = TerminalSearchViewport(terminal: session.view)
        if !isSearching {
            DispatchQueue.main.async {
                if !session.needsSSHPassword { session.view.window?.makeFirstResponder(session.view) }
            }
        }
        return container
    }
    func updateNSView(_ view: TerminalSearchViewport, context: Context) {
        session.view.applyDocumentStyle(font: font, foregroundColor: foregroundColor, backgroundColor: backgroundColor)
        view.searchInset = isSearching ? 40 : 0
    }
}

/// 只裁切可见区域，不改终端画布尺寸；搜索条出现不会改变 PTY 行列数或触发输出重排。
final class TerminalSearchViewport: NSView {
    let terminal: FoilTerminalView
    private let clip = NSClipView()
    private var appliedSearchInset: CGFloat = 0
    var searchInset: CGFloat = 0 { didSet { if oldValue != searchInset { needsLayout = true } } }
    init(terminal: FoilTerminalView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        clip.drawsBackground = false
        terminal.autoresizingMask = []
        clip.documentView = terminal
        addSubview(clip)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        let previousOrigin = clip.bounds.origin
        clip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(1, bounds.height - searchInset))
        terminal.frame = NSRect(origin: .zero, size: bounds.size)
        // 只在进入搜索时对齐顶部；后续布局保留定位结果，避免把底部匹配重新裁掉。
        let y = appliedSearchInset == 0 && searchInset > 0 ? searchInset : previousOrigin.y
        appliedSearchInset = searchInset
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, terminal.frame.height - clip.bounds.height), max(0, y))))
    }

}

extension AppState {
    var relatedTerminalSessions: [TerminalSession] {
        let controllers = (NSApp.delegate as? AppDelegate)?.windowControllers ?? []
        let peers = controllers.map(\.appState)
            .filter { $0 !== self && $0.id == id && $0.isIncognito == isIncognito }
        return [terminalSession].compactMap { $0 } + peers.compactMap(\.terminalSession)
    }

    func completedTerminalHistory(_ records: [TerminalHistoryRecord]) -> [TerminalHistoryRecord] {
        let activeIDs = Set(relatedTerminalSessions.filter(\.isHistoryCheckpointActive).map(\.id))
        return records.filter { !activeIDs.contains($0.id) }
    }

    func clearPreviousTerminalOutput() {
        removeTerminalHistoryRecord(nil)
    }

    /// 只移除选中的旧会话，并同步数据库、已打开的箔片和恢复配置。
    func removeTerminalHistoryRecord(_ recordID: String?) {
        guard let terminalSession else { return }
        let sessions = relatedTerminalSessions
        let currentIDs = Set(sessions.map(\.id))
        if let recordID, currentIDs.contains(recordID) { return }
        let saved = isIncognito ? nil : HistoryRepository.shared.config(id: id)
        let records = saved.map { $0.terminalHistory ?? TerminalHistoryRecord.legacy($0.terminalScrollback) }
            ?? terminalSession.previousHistory
        let remaining = records.filter { record in
            currentIDs.contains(record.id) || (recordID != nil && record.id != recordID)
        }
        let checkpoints = sessions.compactMap { session -> TerminalHistoryRecord? in
            guard session.configuration.ssh == nil || session.hasConnected else { return nil }
            return session.currentHistoryRecord
        }
        let retained = TerminalHistoryRecord.merged(remaining, with: checkpoints)
        guard isIncognito || HistoryRepository.shared.replaceTerminalHistory(id: id, records: retained) else { return }
        let completed = retained.filter { !currentIDs.contains($0.id) }
        for session in sessions { session.updatePreviousHistory(completed) }
        guard !isIncognito else { return }
        let update: (WindowConfig) -> WindowConfig = { config in
            guard config.id == self.id else { return config }
            var updated = config
            updated.terminalScrollback = nil
            updated.terminalHistory = retained
            return updated
        }
        SettingsStore.shared.windowConfigs = SettingsStore.shared.windowConfigs.map(update)
        SettingsStore.shared.lastOpenWindowConfigs = SettingsStore.shared.lastOpenWindowConfigs.map(update)
        HistoryManager.shared.refresh()
    }

    func startTerminalForExplicitOpen() {
        guard terminalConfiguration != nil else { return }
        if let session = terminalSession {
            switch session.state {
            case .exited, .failed:
                prepareTerminal(terminalConfiguration ?? session.configuration, start: true)
            default: session.start()
            }
        }
    }

    func persistTerminalThumbnailForHistory() {
        guard !isIncognito, let terminalSession, terminalSession.hasStarted,
              terminalSession.configuration.ssh == nil || terminalSession.hasConnected,
              let config = HistoryRepository.shared.config(id: id), config.contentKind == .terminal,
              let image = terminalSession.view.thumbnail(),
              let url = HistoryThumbnailGenerator.writeTerminalThumbnail(image, historyID: id) else { return }
        HistoryRepository.shared.updateThumbnailPath(id: id, path: url.path)
        FoilExposeThumbnailLoader.invalidate(path: url.path)
        HistorySearchThumbnailLoader.invalidate(path: url.path)
    }

    func configureTerminalSnapshotSaving() {
        terminalSession?.allowsSSHPasswordStorage = !isIncognito
        terminalSession?.onOutputSnapshotChanged = isIncognito ? nil : { [weak self] in self?.saveState() }
        let session = terminalSession
        session?.onConnected = isIncognito ? nil : { [weak self, weak session] in
            guard let self, let session, self.terminalSession === session else { return }
            self.saveState()
        }
    }
    func prepareTerminal(_ configuration: TerminalLaunchConfiguration, start: Bool) {
        if terminalSession?.hasStarted == true { saveState() }
        let previous = isIncognito ? nil : terminalSession?.historySnapshot
        terminalSession?.onOutputSnapshotChanged = nil
        terminalSession?.stop()
        terminalConfiguration = configuration
        applyDefaultDocumentThemeIfNeeded()
        terminalSession = TerminalSession(configuration: configuration, history: previous)
        configureTerminalSnapshotSaving()
        if start { terminalSession?.start() }
        saveState()
    }
}
