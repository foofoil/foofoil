import SwiftUI

struct TerminalHistorySidebar: View {
    @ObservedObject var appState: AppState
    @ObservedObject var session: TerminalSession
    @ObservedObject var search: FoilContentSearch
    @State private var expanded: Set<String> = []
    private enum Deletion {
        case all
        case session(String)

        var title: LocalizedStringKey {
            switch self {
            case .all: "Clear Previous Terminal Output"
            case .session: "Delete Terminal History Session"
            }
        }

        var message: LocalizedStringKey {
            switch self {
            case .all: "Clear Previous Terminal Output Message"
            case .session: "Delete Terminal History Session Message"
            }
        }

        var buttonTitle: LocalizedStringKey {
            switch self {
            case .all: "Clear Previous Terminal Output Confirm"
            case .session: "Delete"
            }
        }
    }

    @State private var pendingDeletion: Deletion?

    var body: some View {
        let style = TerminalHistoryStyle(appState: appState)
        VStack(spacing: 6) {
            HStack {
                Label("Terminal History Sidebar", systemImage: "clock.arrow.circlepath")
                    .font(.callout.weight(.semibold))
                    .labelStyle(.titleAndIcon)
                Spacer()
                if !session.previousHistory.isEmpty {
                    Button { confirmDeletion(.all) } label: {
                        Image(systemName: "trash")
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Clear Previous Terminal Output"))
                    .help("Clear Previous Terminal Output")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 2)

            let records = session.previousHistory
            if records.isEmpty {
                ContentUnavailableView("Terminal History Empty", systemImage: "terminal")
                    .foregroundStyle(.secondary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(records) { record in
                                VStack(spacing: 4) {
                                    sessionHeader(record)
                                    if expanded.contains(record.id) {
                                        TerminalHistoryContent(record: record, style: style, session: session,
                                            match: search.terminalHistoryMatch)
                                            .background(Color(nsColor: style.background), in: .rect(cornerRadius: 8))
                                            .clipShape(.rect(cornerRadius: 8))
                                            .overlay(RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(Color(nsColor: style.foreground).opacity(0.13))
                                                .allowsHitTesting(false))
                                    }
                                }
                                .id(record.id)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.bottom, 10)
                    }
                    .onChange(of: search.terminalHistoryMatch, initial: true) { _, match in
                        guard let match else { return }
                        expanded.insert(match.recordID)
                        // 展开后的布局完成后，将外层列表定位到对应会话。
                        Task { @MainActor in
                            await Task.yield()
                            guard search.terminalHistoryMatch == match else { return }
                            proxy.scrollTo(match.recordID, anchor: .center)
                        }
                    }
                }
            }
        }
        .alert(pendingDeletion?.title ?? "", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { dismissDeletion() } }
        ), presenting: pendingDeletion) { deletion in
            Button(deletion.buttonTitle, role: .destructive) {
                switch deletion {
                case .all:
                    appState.clearPreviousTerminalOutput()
                    expanded.removeAll()
                case .session(let id):
                    appState.removeTerminalHistoryRecord(id)
                    expanded.remove(id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { deletion in
            Text(deletion.message)
        }
        .onDisappear {
            if pendingDeletion != nil { dismissDeletion() }
        }
    }

    private func confirmDeletion(_ deletion: Deletion) {
        // 弹窗会暂时取得焦点，先保持侧栏可见，直到确认界面关闭。
        appState.isTerminalHistoryConfirmationPresented = true
        pendingDeletion = deletion
    }

    private func dismissDeletion() {
        pendingDeletion = nil
        appState.isTerminalHistoryConfirmationPresented = false
    }

    private func sessionHeader(_ record: TerminalHistoryRecord) -> some View {
        let isExpanded = expanded.contains(record.id)
        return HStack(spacing: 4) {
            Button {
                if !expanded.insert(record.id).inserted { expanded.remove(record.id) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    if let date = record.startedAt {
                        Text(date, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())
                            .lineLimit(1)
                    } else {
                        Text("Terminal History Legacy")
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
            Button { confirmDeletion(.session(record.id)) } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 18)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Delete Terminal History Session"))
            .help("Delete Terminal History Session")
        }
        .font(.caption)
        .padding(.horizontal, 5)
        .padding(.vertical, 5)
        .contextMenu {
            Button("Copy Terminal Session Output", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.output, forType: .string)
            }
        }
    }
}
