//  NavigatorPanelView.swift
//  foofoil
//
//  Created by tolg on 2026/8/26.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FoofoilExtensionKit

struct NavigatorPanelView: View {
    @ObservedObject var appState: AppState
    var isFullScreenOverlay = false
    @State private var draggedNavigatorContributionID: String?
    @State private var draggedNavigatorItemID: String?
    /// 当前鼠标悬停所在行的 ID，用于触发行内标题滚动。
    @State private var hoveringNavigatorRowID: String?
    /// 鼠标是否悬停在固定标题上，触发标题跑马灯。
    @State private var isHoveringNavigatorHeader = false
    @FocusState private var isSearchFieldFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    /// 模式切换反馈的闪烁透明度，以及本视图已播放过的反馈 id。
    @State private var feedbackOpacity = 0.0
    @State private var playedFeedbackID: UUID?

    private struct VisibleRow: Identifiable {
        let item: NavigatorItem
        let depth: Int
        let hasChildren: Bool
        var id: String { item.id }
    }

    private var listState: AppState { appState.readingState }

    private var contributions: [NavigatorContribution] {
        appState.navigatorContributions
    }

    private var activeContribution: NavigatorContribution? {
        if let id = appState.activeNavigatorContributionID,
           let contribution = contributions.first(where: { $0.id == id }) {
            return contribution
        }
        return contributions.first
    }

    var body: some View {
        ZStack {
            VisualEffectView(
                material: .hudWindow,
                blendingMode: .behindWindow,
                cornerRadius: isFullScreenOverlay ? 0 : 12
            )
            Color(NSColor.windowBackgroundColor).opacity(0.62)
            MovableBackground()

            VStack(spacing: 0) {
                NavigatorWindowControls(
                    isFullScreen: isFullScreenOverlay,
                    isTransitioning: appState.isTransitioningFullScreen
                )
                .frame(width: 62, height: 18, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let session = appState.archiveSession { collectionModeToolbar(session) }
                if let session = appState.terminalSession {
                    TerminalHistorySidebar(appState: appState, session: session, search: appState.contentSearch)
                        .id(session.id)
                } else if let contribution = activeContribution {
                    // 标题区位于滚动区域之外，列表滚动时保持固定；
                    // 多个贡献时由选择器兼任标题与切换，避免重复展示同一名称。
                    if isPDFNavigator && appState.isNavigatorSearchActive {
                        navigatorSearchBar
                    } else if isPDFNavigator {
                        pdfTabs
                    } else if contributions.count > 1 {
                        contributionPicker
                        if appState.isNavigatorSearchActive { navigatorSearchBar }
                    } else if appState.isNavigatorSearchActive {
                        navigatorSearchBar
                    } else {
                        contributionTitleHeader(contribution)
                    }
                    navigatorContent(contribution)
                } else {
                    ContentUnavailableView(
                        NSLocalizedString("Navigator Empty", comment: ""),
                        systemImage: "sidebar.left"
                    )
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            resizeHandle
        }
        .clipShape(RoundedRectangle(cornerRadius: isFullScreenOverlay ? 0 : 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: isFullScreenOverlay ? 0 : 12, style: .continuous)
                .strokeBorder(navigatorFeedbackColor, lineWidth: 2)
                .opacity(feedbackOpacity)
                .allowsHitTesting(false)
        }
        .shadow(
            color: .black.opacity(isFullScreenOverlay ? 0.34 : 0.24),
            radius: isFullScreenOverlay ? 18 : 12,
            x: isFullScreenOverlay ? (appState.navigatorPanelSide == .left ? 7 : -7) : 0,
            y: isFullScreenOverlay ? 0 : 4
        )
        .onHover { appState.isNavigatorPanelHovered = $0 }
        // 空白处默认右键菜单；行与标题各自提供更具体的菜单覆盖此处。
        .contextMenu {
            if appState.hasNavigatorPanel {
                navigatorVisibilityItems
            }
            moveToOppositeSideMenuItem
        }
        .onAppear {
            selectFirstContributionIfNeeded()
            playNavigatorModeFeedbackIfNeeded()
        }
        .onChange(of: appState.navigatorModeFeedback) { _, _ in
            playNavigatorModeFeedbackIfNeeded()
        }
        .onChange(of: contributions.map(\.id)) { _, _ in
            selectFirstContributionIfNeeded()
        }
        .onChange(of: activeContribution?.id) { _, _ in
            appState.navigatorFocusedItemID = nil
            appState.endNavigatorSearch()
        }
        .onChange(of: appState.navigatorSearchQuery) { _, _ in
            appState.navigatorSearchQueryDidChange()
        }
        .onChange(of: appState.navigatorSearchFocusRequest) { _, _ in
            guard appState.isNavigatorSearchActive else { return }
            isSearchFieldFocused = true
        }
    }

    private func collectionModeToolbar(_ session: ArchiveSession) -> some View {
        let selectedMode = session.sidebarMode
        let availableModes = session.availableSidebarModes
        return HStack(spacing: 8) {
            ForEach(availableModes, id: \.self) { mode in
                Button { switchCollectionMode(mode, session: session) } label: {
                    Image(systemName: mode.symbol)
                        .frame(width: 30, height: 28)
                        .foregroundStyle(selectedMode == mode ? Color.accentColor : Color.secondary)
                        .background(selectedMode == mode ? Color.accentColor.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(NonMovableBackground())
                .help(NSLocalizedString(mode.titleKey, comment: ""))
                .accessibilityLabel(NSLocalizedString(mode.titleKey, comment: ""))
                .accessibilityAddTraits(selectedMode == mode ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.top, 6)
        // 只让模式按钮保留点击，工具栏其他区域和目录标题一样拖动父箔。
        .background(MovableBackground())
    }

    /// 媒体播放中切换目录类型会停止播放，先让用户确认再重建列表。
    private func switchCollectionMode(_ mode: CollectionSidebarMode, session: ArchiveSession) {
        guard session.requiresMediaInterruptionConfirmation(for: mode) else {
            session.setSidebarMode(mode)
            return
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Switch Directory Type While Playing Title", comment: "")
        alert.informativeText = NSLocalizedString("Switch Directory Type While Playing Message", comment: "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Switch and Stop Playback", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        session.setSidebarMode(mode)
    }

    private func localizedTitle(for contribution: NavigatorContribution) -> String {
        NSLocalizedString(contribution.titleLocalizationKey, comment: "")
    }

    private var isPDFNavigator: Bool {
        contributions.contains { $0.id == PDFNavigator.outlineID }
            && contributions.contains { $0.id == PDFNavigator.pagesID }
    }

    private var pdfTabs: some View {
        HStack(spacing: 4) {
            ForEach(contributions) { contribution in
                Button {
                    appState.activeNavigatorContributionID = contribution.id
                } label: {
                    Text(localizedTitle(for: contribution))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                        .foregroundStyle(activeContribution?.id == contribution.id ? Color.primary : Color.secondary)
                        .background(activeContribution?.id == contribution.id ? Color.primary.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(activeContribution?.id == contribution.id ? .isSelected : [])
            }
            if let contribution = activeContribution, canSearch(contribution) {
                navigatorSearchButton
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(NonMovableBackground())
    }

    private var contributionPicker: some View {
        HStack(spacing: 0) {
            Picker(
                NSLocalizedString("Navigator", comment: ""),
                selection: Binding(
                    get: { activeContribution?.id ?? contributions.first?.id ?? "" },
                    set: { appState.activeNavigatorContributionID = $0 }
                )
            ) {
                ForEach(contributions) { contribution in
                    Text(localizedTitle(for: contribution))
                        .tag(contribution.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .padding(.leading, 12)
            .frame(height: 32)
            .background(NonMovableBackground())

            if let contribution = activeContribution, canSearch(contribution) {
                navigatorSearchButton
                    .padding(.trailing, 4)
            }
        }
    }

    /// 列表项超过阈值时才显示搜索入口；标题栏右侧按钮点击后进入搜索状态。
    private func canSearch(_ contribution: NavigatorContribution) -> Bool {
        appState.canSearchNavigator(contribution)
    }

    private var navigatorSearchButton: some View {
        Button {
            appState.beginNavigatorSearch()
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString((appState.isExtensionDocument || activeContribution?.id == PDFNavigator.outlineID) ? "Search Table of Contents" : "Search List", comment: ""))
        .accessibilityLabel(NSLocalizedString((appState.isExtensionDocument || activeContribution?.id == PDFNavigator.outlineID) ? "Search Table of Contents" : "Search List", comment: ""))
    }

    /// 搜索栏：关键字输入 + 上一个/下一个定位；没有匹配时定位按钮禁用。
    private var navigatorSearchBar: some View {
        let matches = appState.navigatorSearchMatchIDs()
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(
                NSLocalizedString((appState.isExtensionDocument || activeContribution?.id == PDFNavigator.outlineID) ? "Search Table of Contents" : "Search List", comment: ""),
                text: $appState.navigatorSearchQuery
            )
            .textFieldStyle(.plain)
            .font(.caption)
            .focused($isSearchFieldFocused)
            .onSubmit { appState.openNavigatorSearchMatch() }
            .accessibilityLabel(NSLocalizedString((appState.isExtensionDocument || activeContribution?.id == PDFNavigator.outlineID) ? "Search Table of Contents" : "Search List", comment: ""))

            Button {
                appState.advanceNavigatorSearchMatch(delta: -1)
                isSearchFieldFocused = true
            } label: {
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .help(NSLocalizedString("Previous Match", comment: ""))
            .accessibilityLabel(NSLocalizedString("Previous Match", comment: ""))

            Button {
                appState.advanceNavigatorSearchMatch(delta: 1)
                isSearchFieldFocused = true
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .help(NSLocalizedString("Next Match", comment: ""))
            .accessibilityLabel(NSLocalizedString("Next Match", comment: ""))

            Button {
                appState.endNavigatorSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Close Search", comment: ""))
            .accessibilityLabel(NSLocalizedString("Close Search", comment: ""))
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(NonMovableBackground())
        .onAppear { isSearchFieldFocused = true }
        .onExitCommand { appState.endNavigatorSearch() }
    }

    /// 单一贡献时的固定小标题：显示列表自定义/专辑标题（不附数量），过长时悬停滚动，
    /// 纯单 CUE / SACD 列表在尾部追加格式标记；高度与选择器一致，贡献数量变化时顶部区域不跳动。
    private func contributionTitleHeader(_ contribution: NavigatorContribution) -> some View {
        HStack(spacing: 6) {
            NavigatorScrollingTitle(
                title: headerTitle(for: contribution),
                font: .caption.weight(.semibold),
                isRowHovering: isHoveringNavigatorHeader
            )
            if let badge = containerHeaderBadge(for: contribution) {
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 32)
        // 可移动背景盖在最上层：按住标题任意处（含文字与徽标）都走“拖父窗口、面板跟随”的
        // 贴附拖动路径；若只作背景，命中文字时会走仅拖面板的原生路径。
        .overlay(MovableBackground())
        // 搜索按钮必须叠在可移动背景之上才能收到点击。
        .overlay(alignment: .trailing) {
            if canSearch(contribution) {
                navigatorSearchButton
                    .padding(.trailing, 4)
            }
        }
        // 整条标题区命中悬停，与列表行的整行命中保持一致。
        .onHover { isHoveringNavigatorHeader = $0 }
        .contextMenu {
            if contribution.id == AppState.fileListNavigatorID {
                Button {
                    beginListTitleRename()
                } label: {
                    Label(NSLocalizedString("Change Title", comment: ""), systemImage: "pencil")
                }
                Divider()
            }
            navigatorVisibilityItems
            moveToOppositeSideMenuItem
        }
    }

    /// 显示方式平铺在菜单中，单选项缩进并与循环切换快捷键保持一致。
    private var navigatorVisibilityItems: some View {
        Group {
            Button {
                appState.cycleNavigatorPanelVisibilityMode()
            } label: {
                Label(
                    NSLocalizedString("Cycle Navigator Visibility", comment: ""),
                    systemImage: "sidebar.squares.leading"
                )
            }
            // 挂在控件本身而非标题 Label 上，右键菜单才会渲染出快捷键提示；键位取自快捷键配置。
            .optionalKeyboardShortcut(configuredShortcut("view.toggleNavigator"))
            Picker(
                selection: Binding(
                    get: { appState.navigatorPanelVisibilityMode },
                    set: { appState.setNavigatorPanelVisibilityMode($0) }
                )
            ) {
                ForEach([NavigatorPanelVisibilityMode.always, .onHover, .hidden], id: \.self) { mode in
                    Text("\u{2003}" + mode.localizedTitle).tag(mode)
                }
            } label: {
                Text(NSLocalizedString("Navigator", comment: ""))
            }
            .labelsHidden()
            .pickerStyle(.inline)
        }
    }

    /// 模式切换反馈：始终显示为红框，自动为灰框，与置顶光晕的颜色约定一致。
    private var navigatorFeedbackColor: Color {
        appState.navigatorModeFeedback?.tone == .automatic ? Color(nsColor: .systemGray) : Color(nsColor: .systemRed)
    }

    /// 瞬间显色后渐隐，与置顶光晕的节奏一致；只播放刚发生的反馈，面板因悬停重新出现时不会重复闪烁。
    private func playNavigatorModeFeedbackIfNeeded() {
        guard let feedback = appState.navigatorModeFeedback, feedback.id != playedFeedbackID,
              Date().timeIntervalSince(feedback.date) < 1.5 else { return }
        playedFeedbackID = feedback.id
        feedbackOpacity = 1
        withAnimation(.easeOut(duration: 0.6)) {
            feedbackOpacity = 0
        }
    }

    /// 面板空白处与标题共用的右键菜单项：把面板挂到另一侧。
    private var moveToOppositeSideMenuItem: some View {
        Button {
            moveNavigatorPanelToOppositeSide()
        } label: {
            Label(
                NSLocalizedString(
                    appState.navigatorPanelSide == .left
                        ? "Move Navigator to Right Side"
                        : "Move Navigator to Left Side",
                    comment: ""
                ),
                systemImage: appState.navigatorPanelSide == .left ? "sidebar.right" : "sidebar.left"
            )
        }
        .optionalKeyboardShortcut(configuredShortcut("view.moveNavigatorSide"))
    }

    /// 读取可配置快捷键，供右键菜单渲染键位提示；未设置时为 nil，不附加提示。
    private func configuredShortcut(_ identifier: String) -> KeyboardShortcut? {
        guard let definition = KeyboardShortcutCatalog.definition(withID: identifier) else { return nil }
        return KeyboardShortcutStore.shared.shortcut(for: definition)
    }

    /// 与菜单栏“挂在左侧/右侧”动作一致：AppState 驱动重排，偏好同步持久化。
    private func moveNavigatorPanelToOppositeSide() {
        let next: NavigatorPanelSide = appState.navigatorPanelSide == .left ? .right : .left
        appState.navigatorPanelSide = next
        SettingsStore.shared.navigatorPanelSide = next
    }

    /// 用原生 NSAlert 改标题：面板是 canBecomeMain = false 的边框面板，SwiftUI 警告框
    /// 在其中文本框无法聚焦且绑定只在首次展示生效；原生 accessory 输入框没有这两个问题。
    /// 确认后走箔片上历史记录改名的同一流程，预填原始列表标题（不带数量）。
    private func beginListTitleRename() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Change Title", comment: "")
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        // 预填当前展示标题（用户标题或分区推导名），用户可在此基础上修改。
        field.stringValue = listState.fileList?.displayTitle ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        HistoryManager.shared.updateHistoryTitle(configId: appState.id, newTitle: field.stringValue)
    }

    /// 内置文件列表显示用户标题或分区推导标题（不附数量）；无列表时回退到类型名称。
    private func headerTitle(for contribution: NavigatorContribution) -> String {
        if contribution.id == AppleMusicNavigator.contributionID, let item = appState.appleMusicItem {
            return item.title
        }
        if contribution.id == AppState.fileListNavigatorID,
           let list = listState.fileList, list.isPresentable {
            return list.displayTitle
        }
        return localizedTitle(for: contribution)
    }

    /// 只有纯单 CUE / SACD 列表在标题显示格式；通用扩展容器不显示徽标。
    private func containerHeaderBadge(for contribution: NavigatorContribution) -> String? {
        guard contribution.id == AppState.fileListNavigatorID,
              let format = listState.fileList?.soleContainerFormat else { return nil }
        return format.badgeLocalizationKey.map { NSLocalizedString($0, comment: "") }
    }

    /// CUE / SACD 曲目把 Track 号显示为左侧序号，标题本身用曲名。
    private func cueTrackNumber(for row: VisibleRow, contribution: NavigatorContribution) -> String? {
        guard contribution.id == AppState.fileListNavigatorID,
              listState.fileList?.isCueBased == true,
              let item = listState.fileList?.items.first(where: { $0.id == row.item.id }),
              let number = item.cue?.trackNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
              !number.isEmpty else {
            return nil
        }
        return number
    }

    @ViewBuilder
    private func navigatorContent(_ contribution: NavigatorContribution) -> some View {
        if contribution.items.isEmpty {
            ContentUnavailableView(
                NSLocalizedString("Navigator Empty", comment: ""),
                systemImage: "list.bullet"
            )
            .allowsHitTesting(false)
        } else {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        Group {
                            if contribution.id == PDFNavigator.pagesID {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 6)], spacing: 6) {
                                    ForEach(visibleRows(for: contribution)) { row in
                                        pdfThumbnailCell(row, contribution: contribution)
                                    }
                                }
                            } else {
                                LazyVStack(spacing: 2) {
                                    ForEach(visibleRows(for: contribution)) { row in
                                        navigatorRow(row, contribution: contribution)
                                    }
                                }
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                        .background(MovableBackground())
                        .onDrop(
                            of: [.utf8PlainText],
                            delegate: navigatorEndDropDelegate(for: contribution)
                        )
                    }
                    .onAppear {
                        if contribution.id == PDFNavigator.pagesID {
                            updatePDFColumns(width: geo.size.width)
                            if let id = contribution.selectedItemIDs.first {
                                Task { @MainActor in proxy.scrollTo(id) }
                            }
                        }
                        revealPDFOutlineSelection(contribution, proxy: proxy)
                    }
                    .onChange(of: geo.size.width) { _, width in
                        if contribution.id == PDFNavigator.pagesID { updatePDFColumns(width: width) }
                    }
                    .onChange(of: contribution.id) { _, _ in
                        if contribution.id == PDFNavigator.pagesID {
                            updatePDFColumns(width: geo.size.width)
                            if let id = contribution.selectedItemIDs.first {
                                Task { @MainActor in proxy.scrollTo(id) }
                            }
                        } else {
                            revealPDFOutlineSelection(contribution, proxy: proxy)
                        }
                    }
                    .onChange(of: appState.navigatorSearchCurrentMatchID) { _, id in
                        guard let id, appState.isNavigatorSearchActive else { return }
                        // 等展开折叠分段后的目标行实际进入 LazyVStack 再滚动。
                        Task { @MainActor in
                            withAnimation(.easeInOut(duration: 0.18)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: appState.navigatorFocusedItemID) { _, id in
                        guard appState.isNavigatorFocused, let id else { return }
                        Task { @MainActor in proxy.scrollTo(id) }
                    }
                    // 目录随正文滚动时，把当前节滚入可见区；未指定 anchor 时只做最小滚动，避免列表跳动。
                    .onChange(of: contribution.selectedItemIDs) { _, ids in
                        if !appState.isNavigatorFocused { appState.navigatorFocusedItemID = nil }
                        if contribution.id == PDFNavigator.outlineID {
                            appState.navigatorFocusedItemID = nil
                            revealPDFOutlineSelection(contribution, proxy: proxy)
                            return
                        }
                        if contribution.id == PDFNavigator.pagesID, !appState.isNavigatorFocused,
                           let id = ids.first {
                            Task { @MainActor in proxy.scrollTo(id) }
                            return
                        }
                        guard contribution.id == AppState.markdownOutlineNavigatorID, let id = ids.first else { return }
                        Task { @MainActor in
                            withAnimation(.easeInOut(duration: 0.18)) {
                                proxy.scrollTo(id)
                            }
                        }
                    }
                }
            }
        }
    }

    private func updatePDFColumns(width: CGFloat) {
        // 与缩略图网格的最小宽度、间距和两侧内边距保持一致。
        appState.pdfThumbnailColumnCount = max(1, Int((max(0, width - 12) + 6) / 84))
    }

    private func revealPDFOutlineSelection(_ contribution: NavigatorContribution, proxy: ScrollViewProxy) {
        guard contribution.id == PDFNavigator.outlineID, !appState.isNavigatorSearchActive,
              let id = contribution.selectedItemIDs.first else { return }
        let items = Dictionary(contribution.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var parent = items[id]?.parentID
        var ancestors = Set<String>()
        while let current = parent, ancestors.insert(current).inserted {
            parent = items[current]?.parentID
        }
        appState.expandedNavigatorItemIDs.formUnion(ancestors)
        Task { @MainActor in proxy.scrollTo(id) }
    }

    private func pdfThumbnailCell(_ row: VisibleRow, contribution: NavigatorContribution) -> some View {
        let isSelected = appState.navigatorFocusedItemID.map { $0 == row.item.id }
            ?? contribution.selectedItemIDs.contains(row.item.id)
        let selectionColor = appState.isNavigatorFocused && controlActiveState != .inactive
            ? Color.accentColor.opacity(0.20) : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        return Button {
            appState.navigatorFocusRequest &+= 1
            appState.navigatorFocusedItemID = nil
            appState.performNavigatorAction(.init(contributionID: contribution.id, kind: .activate, itemIDs: [row.item.id]))
        } label: {
            VStack(spacing: 4) {
                if let page = appState.pdfNavigator?.page(for: row.item.id) {
                    PDFNavigatorThumbnail(page: page)
                }
                Text(row.item.title)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.item.isEnabled || !contribution.allowedActions.contains(.activate))
        .accessibilityLabel(row.item.title)
        .background(isSelected ? selectionColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .background(NonMovableBackground())
        .id(row.id)
    }

    private func navigatorRow(_ row: VisibleRow, contribution: NavigatorContribution) -> some View {
        let isSelected = appState.navigatorFocusedItemID != nil
            ? appState.navigatorFocusedItemID == row.item.id : contribution.selectedItemIDs.contains(row.item.id)
        let selectionColor = appState.isNavigatorFocused && controlActiveState != .inactive
            ? Color.accentColor.opacity(0.20) : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        let thumbnailPath = imageThumbnailPath(for: row.item.id, contribution: contribution)
        let indent = CGFloat(row.depth) * 14
        // 层级缩进与箭头槽位（大纲叶子的对齐占位）计入按钮标签，使整行都是点击区域，文字位置不变。
        let gutter: CGFloat = (row.hasChildren || contribution.style == .outline) ? 35 : 0
        let rowContent = HStack(spacing: 0) {
            Button {
                appState.navigatorFocusRequest &+= 1
                appState.navigatorFocusedItemID = nil
                if let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type), event.clickCount >= 2,
                   appState.performNavigatorMediaPlayback(contributionID: contribution.id, itemID: row.item.id, toggle: false) {
                    return
                }
                if appState.isCurrentNavigatorMedia(contributionID: contribution.id, itemID: row.item.id) { return }
                appState.performNavigatorAction(
                    NavigatorAction(
                        contributionID: contribution.id,
                        kind: .activate,
                        itemIDs: [row.item.id]
                    )
                )
            } label: {
                HStack(spacing: 8) {
                    if let thumbnailPath {
                        NavigatorImageThumbnail(
                            path: thumbnailPath,
                            fallbackSymbolName: row.item.symbolName ?? "photo",
                            isCurrent: row.item.isCurrent
                        )
                    } else if let symbolName = row.item.symbolName {
                        if showsPlaybackIndicator(for: contribution), row.item.isCurrent {
                            // 内置音视频与扩展播放队列的当前项用频率柱状图指示：播放时底部对齐的
                            // 柱高持续起伏；暂停时时间轴停走、冻结在最后变化时刻。
                            MediaPlaybackBars(isPlaying: listState.isMediaPlaying)
                                .frame(width: 16)
                        } else {
                            Image(systemName: symbolName)
                                .frame(width: 16)
                                .foregroundStyle(row.item.isCurrent ? Color.accentColor : Color.secondary)
                        }
                    }
                    if let number = cueTrackNumber(for: row, contribution: contribution) {
                        Text(number)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 16, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        NavigatorScrollingTitle(
                            title: row.item.title,
                            isRowHovering: hoveringNavigatorRowID == row.item.id,
                            highlightQuery: appState.isNavigatorSearchActive ? appState.navigatorSearchQuery : ""
                        )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let subtitle = row.item.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if appState.archiveSession?.isLoadingArchiveNode(row.item.id) == true {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(NSLocalizedString("Archive Loading Contents", comment: ""))
                    }
                    if let badge = row.item.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                // 内边距与填充都在标签内，按钮撑满整行，行内空白处也能点中。
                .padding(.leading, 7 + indent + gutter)
                .padding(.trailing, 7)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!row.item.isEnabled || !contribution.allowedActions.contains(.activate))
            .accessibilityLabel(row.item.title)
            // 箭头叠在整行按钮之上：点箭头只切换分组，点其他位置仍激活条目。
            .overlay(alignment: .leading) {
                if row.hasChildren {
                    Button {
                        appState.navigatorFocusRequest &+= 1
                        if appState.expandedNavigatorItemIDs.contains(row.item.id) {
                            appState.expandedNavigatorItemIDs.remove(row.item.id)
                        } else {
                            appState.expandedNavigatorItemIDs.insert(row.item.id)
                        }
                    } label: {
                        Image(systemName: appState.expandedNavigatorItemIDs.contains(row.item.id)
                              ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            // 外层整块 28pt 都可点：contentShape 外扩超不出布局边界，必须用真实 frame 扩大才有效。
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 7 + indent)
                    .accessibilityLabel(NSLocalizedString("Toggle Navigator Group", comment: ""))
                }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let archive = appState.archiveSession(forNavigatorID: contribution.id) {
                if archive.isFileEntry(row.item.id) {
                    Button {
                        archive.openInNewFoil(row.item.id)
                    } label: {
                        Label(NSLocalizedString("Open in New Foil", comment: ""), systemImage: "macwindow.badge.plus")
                    }
                    .disabled(!archive.canOpenInNewFoil(row.item.id))
                    Button {
                        showFileInformation { try await archive.fileInformation(row.item.id) }
                    } label: {
                        Label(NSLocalizedString("File Information", comment: ""), systemImage: "info.circle")
                    }
                }
                if archive.source.localFiles == nil {
                    Button {
                        archive.selectNavigatorItem(row.item.id)
                        archive.saveSelected()
                    } label: {
                        Label(NSLocalizedString("Save As...", comment: ""), systemImage: "square.and.arrow.down")
                    }
                }
            } else if let item = appState.navigatorFileItem(contributionID: contribution.id, itemID: row.item.id) {
                let session = appState.archiveSession
                let archiveID = session?.mediaEntryID(for: item.url)
                Button {
                    if let session, let archiveID { session.openInNewFoil(archiveID) }
                    else if session == nil {
                        let url = item.bookmark.flatMap(AppState.resolveVideoBookmark) ?? item.url
                        let state = AppState(isIncognito: appState.isIncognito)
                        state.openFile(url: url)
                        (NSApp.delegate as? AppDelegate)?.showNewWindow(with: state)
                    }
                } label: { Label(NSLocalizedString("Open in New Foil", comment: ""), systemImage: "macwindow.badge.plus") }
                .disabled(session != nil && archiveID == nil)
                Button {
                    if let session, let archiveID {
                        showFileInformation { try await session.fileInformation(archiveID) }
                    } else if session == nil {
                        let url = item.bookmark.flatMap(AppState.resolveVideoBookmark) ?? item.url
                        showFileInformation { await FoilInformation.fileDetails(url: url, displayName: url.lastPathComponent) }
                    }
                } label: { Label(NSLocalizedString("File Information", comment: ""), systemImage: "info.circle") }
                .disabled(session != nil && archiveID == nil)
            }
            if let archive = appState.archiveSession(forNavigatorID: contribution.id) {
                if archive.isFileEntry(row.item.id) || archive.source.localFiles == nil { Divider() }
            } else if appState.navigatorFileItem(contributionID: contribution.id, itemID: row.item.id) != nil {
                Divider()
            }
            navigatorVisibilityItems
            moveToOppositeSideMenuItem
        }
        .background(
            isSelected ? selectionColor : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            if appState.isNavigatorSearchActive, appState.navigatorSearchCurrentMatchID == row.item.id {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(appState.isNavigatorFocused && controlActiveState != .inactive
                                  ? Color.accentColor : Color(nsColor: .unemphasizedSelectedContentBackgroundColor), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .background(NonMovableBackground())
        return reorderableRow(
            rowContent,
            row: row,
            contribution: contribution,
            hasThumbnail: thumbnailPath != nil
        )
        // 整行命中悬停：离开旧行时仅在仍是记录行的情况下清空，避免事件顺序抖动。
        .onHover { hovering in
            if hovering {
                hoveringNavigatorRowID = row.item.id
            } else if hoveringNavigatorRowID == row.item.id {
                hoveringNavigatorRowID = nil
            }
        }
    }

    private func showFileInformation(_ load: @escaping @MainActor () async throws -> FoilInformation.Details?) {
        guard let delegate = NSApp.delegate as? AppDelegate,
              let window = delegate.windowControllers.first(where: { $0.appState === appState })?.window else { return }
        delegate.showFileInformation(window: window, load: load)
    }

    /// 平面列表可拖动项目；层级播放列表只允许拖动顶层 CUE / SACD 子目录。
    @ViewBuilder
    private func reorderableRow<Content: View>(
        _ content: Content,
        row: VisibleRow,
        contribution: NavigatorContribution,
        hasThumbnail: Bool
    ) -> some View {
        if canReorder(row: row, in: contribution) {
            content
                .onDrag {
                    draggedNavigatorContributionID = contribution.id
                    draggedNavigatorItemID = row.item.id
                    return NSItemProvider(object: row.item.id as NSString)
                }
                .onDrop(
                    of: [.utf8PlainText],
                    delegate: NavigatorMoveDropDelegate(
                        canDrop: {
                            draggedNavigatorContributionID == contribution.id
                                && draggedNavigatorItemID != nil
                                && draggedNavigatorItemID != row.item.id
                        },
                        perform: { location in
                            guard let movingID = draggedNavigatorItemID else { return false }
                            appState.performNavigatorAction(
                                NavigatorAction(
                                    contributionID: contribution.id,
                                    kind: .move,
                                    itemIDs: [movingID],
                                    destinationItemID: row.item.id,
                                    movePosition: location.y < (hasThumbnail ? 24 : 18) ? .before : .after
                                )
                            )
                            clearNavigatorDrag()
                            return true
                        }
                    )
                )
        } else {
            content
        }
    }

    private func canReorder(row: VisibleRow, in contribution: NavigatorContribution) -> Bool {
        guard contribution.allowedActions.contains(.move) else { return false }
        if contribution.style == .flat { return true }
        return contribution.id == AppState.fileListNavigatorID
            && row.depth == 0
            && row.hasChildren
            && listState.fileList?.sections.contains(where: { $0.id == row.item.id }) == true
    }

    /// 列表项以下的剩余区域作为末尾投放区。
    private func navigatorEndDropDelegate(for contribution: NavigatorContribution) -> NavigatorMoveDropDelegate {
        NavigatorMoveDropDelegate(
            canDrop: {
                contribution.allowedActions.contains(.move)
                    && (contribution.style == .flat || listState.fileList?.sections.contains(where: {
                        $0.id == draggedNavigatorItemID
                    }) == true)
                    && draggedNavigatorContributionID == contribution.id
                    && draggedNavigatorItemID != nil
            },
            perform: { _ in
                guard let movingID = draggedNavigatorItemID else { return false }
                appState.performNavigatorAction(
                    NavigatorAction(
                        contributionID: contribution.id,
                        kind: .move,
                        itemIDs: [movingID],
                        movePosition: .end
                    )
                )
                clearNavigatorDrag()
                return true
            }
        )
    }

    private func clearNavigatorDrag() {
        draggedNavigatorContributionID = nil
        draggedNavigatorItemID = nil
    }

    private func imageThumbnailPath(for itemID: String, contribution: NavigatorContribution) -> String? {
        guard contribution.id == AppState.fileListNavigatorID,
              let list = listState.fileList,
              list.kind == .image else { return nil }
        return list.items.first(where: { $0.id == itemID })?.path
    }

    /// 内置音视频与扩展播放贡献的当前项共用“正在播放”波形图标。
    private func showsPlaybackIndicator(for contribution: NavigatorContribution) -> Bool {
        if contribution.id == AppleMusicNavigator.contributionID { return true }
        if ExtensionPlaybackSupport.showsPlaybackIndicator(
            for: contribution, session: appState.extensionSession
        ) {
            return true
        }
        guard contribution.id == AppState.fileListNavigatorID,
              let kind = listState.fileList?.kind else { return false }
        return kind == .video || kind == .audio
    }

    /// 桌面伴随窗口拖外侧（左挂左缘、右挂右缘）；全屏覆盖层只能拖贴着箔片的内侧。
    private var isDraggingLeftEdge: Bool {
        if isFullScreenOverlay {
            return appState.navigatorPanelSide == .right
        }
        return appState.navigatorPanelSide == .left
    }

    private var resizeHandle: some View {
        HStack(spacing: 0) {
            if !isDraggingLeftEdge { Spacer() }
            // 用原生视图接管鼠标事件：SwiftUI DragGesture 在面板非 key 时的首次点击会被
            // 窗口激活吞掉，且拖拽中指针越出面板会命中悬停自动隐藏。原生视图可
            // acceptsFirstMouse、持续跟踪到 mouseUp，并由 isAdjustingNavigatorPanelWidth 抑制隐藏。
            Color.clear
                .frame(width: NavigatorPanelMetrics.widthResizeHandleThickness)
                .background(NavigatorResizeHandle(appState: appState, draggingLeftEdge: isDraggingLeftEdge))
            if isDraggingLeftEdge { Spacer() }
        }
    }

    private func visibleRows(for contribution: NavigatorContribution) -> [VisibleRow] {
        guard contribution.style == .outline else {
            return contribution.items.map { VisibleRow(item: $0, depth: 0, hasChildren: false) }
        }
        let children = Dictionary(grouping: contribution.items, by: \.parentID)
        var rows: [VisibleRow] = []

        func appendChildren(of parentID: String?, depth: Int) {
            for item in children[parentID] ?? [] {
                let hasChildren = children[item.id]?.isEmpty == false || appState.archiveSession?.isArchiveNode(item.id) == true
                rows.append(VisibleRow(item: item, depth: depth, hasChildren: hasChildren))
                if hasChildren, appState.expandedNavigatorItemIDs.contains(item.id) {
                    appendChildren(of: item.id, depth: depth + 1)
                }
            }
        }

        appendChildren(of: nil, depth: 0)
        return rows
    }

    private func selectFirstContributionIfNeeded() {
        guard !contributions.isEmpty else {
            appState.activeNavigatorContributionID = nil
            return
        }
        if !contributions.contains(where: { $0.id == appState.activeNavigatorContributionID }) {
            appState.activeNavigatorContributionID = contributions[0].id
        }
    }
}

/// 用原生 NSView 处理面板宽度拖拽。相比 SwiftUI 手势，这里能：
/// 1. 以 acceptsFirstMouse 让面板非 key 时首次点击即进入拖拽，不再先被窗口激活吞掉；
/// 2. 从 mouseDown 一直跟踪到 mouseUp，指针越出手柄甚至面板也不会丢事件；
/// 3. 通过 isAdjustingNavigatorPanelWidth 让面板在拖拽期间保持显示。
private struct NavigatorResizeHandle: NSViewRepresentable {
    @ObservedObject var appState: AppState
    let draggingLeftEdge: Bool

    func makeCoordinator() -> NavigatorResizeHandleCoordinator {
        NavigatorResizeHandleCoordinator(appState: appState, draggingLeftEdge: draggingLeftEdge)
    }

    func makeNSView(context: Context) -> NavigatorResizeHandleView {
        let view = NavigatorResizeHandleView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: NavigatorResizeHandleView, context: Context) {
        context.coordinator.draggingLeftEdge = draggingLeftEdge
    }
}

/// 拖拽会话状态：起点宽度在 mouseDown 时锁定，避免中途被其他宽度改动影响。
private final class NavigatorResizeHandleCoordinator {
    private let appState: AppState
    var draggingLeftEdge: Bool
    private var startWidth: Double?

    init(appState: AppState, draggingLeftEdge: Bool) {
        self.appState = appState
        self.draggingLeftEdge = draggingLeftEdge
    }

    func begin() {
        startWidth = appState.navigatorPanelWidth
        appState.isAdjustingNavigatorPanelWidth = true
    }

    func update(translation: CGFloat) {
        guard let start = startWidth else { return }
        appState.navigatorPanelWidth = NavigatorPanelMetrics.width(
            afterDrag: start,
            translation: Double(translation),
            draggingLeftEdge: draggingLeftEdge
        )
    }

    func end() {
        guard startWidth != nil else { return }
        startWidth = nil
        appState.isAdjustingNavigatorPanelWidth = false
        SettingsStore.shared.navigatorPanelWidth = appState.navigatorPanelWidth
        appState.saveState()
    }
}

private final class NavigatorResizeHandleView: NSView {
    weak var coordinator: NavigatorResizeHandleCoordinator?
    private var startMouseX: CGFloat?
    private var resizeTrackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    /// 面板多为非 key 伴随窗口；没有它，第一次按下只会激活窗口、拖拽不生效。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// cursor rect 只在 key 窗口生效，而伴随面板通常非 key；改用 activeAlways 的
    /// tracking area 接收 cursorUpdate，鼠标在面板上也能稳定显示左右拖拽指针。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let resizeTrackingArea { removeTrackingArea(resizeTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        resizeTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        // 拖拽中指针可能越出手柄，此时保留拖拽指针；离开后交回箭头，
        // 若相邻控件有专属光标，其自身的 cursorUpdate 会随后覆盖。
        guard startMouseX == nil else { return }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        startMouseX = screenX(for: event)
        coordinator?.begin()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startMouseX else { return }
        coordinator?.update(translation: screenX(for: event) - startMouseX)
    }

    override func mouseUp(with event: NSEvent) {
        guard startMouseX != nil else { return }
        startMouseX = nil
        coordinator?.end()
    }

    /// 以屏幕坐标计算位移：面板改宽时窗口自身也会移动，窗口内坐标会漂移。
    private func screenX(for event: NSEvent) -> CGFloat {
        guard let window = event.window else { return NSEvent.mouseLocation.x }
        return window.convertPoint(toScreen: event.locationInWindow).x
    }
}

/// 标题超出可用宽度时，鼠标悬停所在行（或固定标题区）即触发标题单向循环滚动（跑马灯），
/// 避免常态下分散注意力。
private struct NavigatorScrollingTitle: View {
    let title: String
    var font: Font = .body
    let isRowHovering: Bool
    var highlightQuery: String = ""

    /// 循环衔接处两份文本之间的间隔。
    private static let loopGap: CGFloat = 24
    /// 滚动速度（点/秒），保证长短标题观感一致。
    private static let scrollPointsPerSecond: CGFloat = 28

    @State private var availableWidth: CGFloat = 0
    @State private var titleWidth: CGFloat = 0

    private var overflow: CGFloat { max(0, titleWidth - availableWidth) }
    private var isScrolling: Bool { isRowHovering && overflow > 0 }
    private var displayText: AttributedString { Self.highlighted(title, query: highlightQuery) }

    /// 搜索关键字高亮：命中片段加背景色，未命中部分保持原样。
    private static func highlighted(_ title: String, query: String) -> AttributedString {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return AttributedString(title) }
        var result = AttributedString()
        var remainder = title[...]
        while let range = remainder.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            result += AttributedString(remainder[remainder.startIndex..<range.lowerBound])
            var match = AttributedString(remainder[range])
            match.backgroundColor = Color.yellow.opacity(0.38)
            result += match
            remainder = remainder[range.upperBound...]
        }
        result += AttributedString(remainder)
        return result
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: Self.loopGap) {
                Text(displayText)
                    .font(font)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .background {
                        GeometryReader { textProxy in
                            Color.clear.preference(key: NavigatorTitleWidthKey.self, value: textProxy.size.width)
                        }
                    }
                // 第二份文本用于无缝循环：偏移走到 -(titleWidth + gap) 时它与首份起点重合。
                // 在静止（未滚动）时就提前创建，避免滚动期间插入触发带动画的透明度过渡。
                if overflow > 0 {
                    Text(displayText)
                        .font(font)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .transition(.identity)
                }
            }
            .offset(x: isScrolling ? -(titleWidth + Self.loopGap) : 0)
            .animation(
                isScrolling
                    ? .linear(
                        duration: max(1.4, Double(titleWidth + Self.loopGap) / Double(Self.scrollPointsPerSecond))
                    )
                    .repeatForever(autoreverses: false)
                    : .default,
                value: isScrolling
            )
            .frame(width: proxy.size.width, alignment: .leading)
            .clipped()
            .onAppear { availableWidth = proxy.size.width }
            .onChange(of: proxy.size.width) { _, width in availableWidth = width }
        }
        .frame(height: 17)
        .clipped()
        .onPreferenceChange(NavigatorTitleWidthKey.self) { titleWidth = $0 }
        .accessibilityLabel(title)
    }
}

private struct NavigatorTitleWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// “正在播放”频率柱状图：底部对齐的数根竖线按固定步进随机起伏。
/// 时间轴在暂停时停走，柱形冻结在最后变化时刻；高度由（步数, 柱序号）
/// 确定性生成，父视图重渲染也不会让冻结画面跳动。
/// 供导航面板当前曲目与所有箔片覆盖层共用。
struct MediaPlaybackBars: View {
    let isPlaying: Bool

    private static let barCount = 4
    private static let stepInterval: Double = 0.24
    private static let maxHeight: CGFloat = 14

    var body: some View {
        TimelineView(.animation(minimumInterval: Self.stepInterval, paused: !isPlaying)) { context in
            let step = Int(context.date.timeIntervalSinceReferenceDate / Self.stepInterval)
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<Self.barCount, id: \.self) { index in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 2, height: Self.maxHeight * Self.level(step: step, bar: index))
                }
            }
            .animation(.linear(duration: Self.stepInterval), value: step)
        }
        .frame(width: 13, height: Self.maxHeight, alignment: .bottom)
    }

    /// 简单整数散列映射到 0.25...1 的高度比例，保证同一步内结果稳定。
    private static func level(step: Int, bar: Int) -> CGFloat {
        var hash = UInt(bitPattern: step) &* 2_654_435_761 &+ UInt(bar) &* 4_073_552_689
        hash ^= hash >> 13
        hash = hash &* 1_274_126_177
        hash ^= hash >> 16
        return 0.25 + 0.75 * CGFloat(hash % 1_000) / 1_000
    }
}

/// 显式返回 move 提案，避免 macOS 将应用内重排显示成带加号的复制操作。
private struct NavigatorMoveDropDelegate: DropDelegate {
    let canDrop: () -> Bool
    let perform: (CGPoint) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        canDrop()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        canDrop() ? DropProposal(operation: .move) : nil
    }

    func performDrop(info: DropInfo) -> Bool {
        guard canDrop() else { return false }
        return perform(info.location)
    }
}

private struct NavigatorImageThumbnail: View {
    let path: String
    let fallbackSymbolName: String
    let isCurrent: Bool
    @StateObject private var thumbnail = HistorySearchThumbnailLoader()

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
            if let image = thumbnail.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackSymbolName)
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .task(id: path) { await thumbnail.load(path: path) }
    }
}
