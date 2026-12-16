//
//  AppState+FileList.swift
//  foofoil
//
//  Created by tolg on 2026/8/26.
//

import Foundation
import AppKit
import UniformTypeIdentifiers
import FoofoilExtensionKit

extension AppState {
    /// 导航行可能来自宿主列表或扩展队列，两者都必须映射回实际文件。
    func navigatorFileItem(contributionID: String, itemID: String) -> FileListItem? {
        guard let list = readingState.fileList else { return nil }
        if contributionID == Self.fileListNavigatorID {
            return list.items.first { $0.id == itemID }
        }
        guard readingState.extensionSession?.navigatorContributions.contains(where: { $0.id == contributionID }) == true else { return nil }
        return list.items.first { $0.extensionItemID == itemID }
    }
    static let fileListNavigatorID = "builtin.file-list"

    var hasOpenedContent: Bool {
        terminalConfiguration != nil || archiveSession != nil || isCamera || imageURL != nil
            || webURL != nil
            || textURL != nil
            || extensionSession != nil
            || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 当前箔片能否作为同类型列表的宿主（含尚未形成列表的单个图片/视频/音频）。
    var listableKind: FileListKind? {
        if archiveSession != nil || isArchivePreview { return nil }
        if let fileList { return fileList.kind }
        if isPDFDocument || isQuickLookDocument { return nil }
        if isVideoDocument { return .video }
        if isAudioDocument { return .audio }
        if imageURL != nil, webURL == nil { return .image }
        return nil
    }

    /// 单文件拖放和显式追加保持当前文件类型；混合批次由目录树接管。
    var currentDroppedFileKind: DroppedFileKind? {
        if archiveSession != nil { return .other("archive") }
        if webURL != nil { return .web }
        if isQuickLookDocument, let url = imageURL { return FileListGrouper.dropKind(url: url) }
        if isPDFDocument { return .pdf }
        if isVideoDocument { return .video }
        if isAudioDocument { return .audio }
        if imageURL != nil { return .image }
        if textURL != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text }
        if extensionSession != nil {
            return .other((originalImageName as NSString?)?.pathExtension.lowercased() ?? "")
        }
        return nil
    }

    func resetFileList() {
        cancelAudioListDetection()
        fileList = nil
        fileListRevision = 0
        navigatorMetadataTask?.cancel()
        navigatorMetadataTask = nil
        navigatorMetadataGeneration = UUID()
        navigatorMetadata = [:]
        navigatorProjectedList = nil
        navigatorRowIndices = [:]
        stopImageListSlideshow()
        builtInNavigatorContributions = []
        builtInNavigatorActionHandler = nil
        isNavigatorPanelExplicitlyVisible = false
        activeNavigatorContributionID = nil
        expandedNavigatorItemIDs = []
        endNavigatorSearch()
    }

    func restoreFileList(from config: WindowConfig) {
        guard var list = config.fileList, !list.items.isEmpty else {
            resetFileList()
            return
        }
        list.items = list.items.map { item in
            var resolved = item
            if let bookmark = item.bookmark, let url = Self.resolveVideoBookmark(bookmark) {
                resolved.path = url.path
                if url.path != item.path {
                    resolved.bookmark = Self.makeSecurityScopedBookmark(for: url) ?? bookmark
                }
            }
            return resolved
        }
        list.sections = list.sections.map { section in
            var resolved = section
            if let bookmark = section.cueSheetBookmark, let url = Self.resolveVideoBookmark(bookmark) {
                resolved.cueSheetPath = url.path
                if url.path != section.cueSheetPath {
                    resolved.cueSheetBookmark = Self.makeSecurityScopedBookmark(for: url) ?? bookmark
                }
            }
            return resolved
        }
        if list.currentItem == nil, let first = list.items.first {
            list.currentID = first.id
        }
        fileList = list
        sourceFingerprint = nil
        syncFileListNavigator()
        scheduleImageListSlideshowAdvance()
        revealNavigatorPanelAfterContentOpen()
    }

    func openFileGroup(_ group: FileListGroup, preservesIdentity: Bool, title: String? = nil) {
        switch group.kind {
        case .cueSheets:
            installCueSheets(urls: group.urls, preservesIdentity: preservesIdentity)
        case .listable(let kind) where group.urls.count >= 2:
            if kind == .audio {
                // 音频标题由分区推导，目录名不需要再存成自定义标题。
                installAudioList(urls: group.urls, preservesIdentity: preservesIdentity)
            } else {
                installFileList(kind: kind, urls: group.urls, preservesIdentity: preservesIdentity, title: title)
            }
        case .listable, .other:
            if let url = group.urls.first {
                openFile(url: url)
            }
        }
    }

    /// 当前 CUE 曲目的播放区间；普通音频为空。
    var currentPlaybackRange: MediaPlaybackRange? {
        fileList?.currentItem?.cue?.playbackRange
    }

    func installFileList(kind: FileListKind, urls: [URL], preservesIdentity: Bool, title: String? = nil) {
        cancelAudioListDetection()
        let unique = uniqueExistingURLs(urls)
        guard unique.count >= 2 else {
            if let url = unique.first {
                openFile(url: url)
            }
            return
        }

        isBatchUpdating = true
        if !preservesIdentity, hasOpenedContent {
            id = UUID()
        }
        clearCustomCover()
        let items = unique.map { makeFileListItem(url: $0) }
        let currentID = kind == .image ? items[0].id : initialMediaItem(items)
        fileList = FileListState(kind: kind, items: items, currentID: currentID, title: title)
        sourceFingerprint = nil
        mediaPlaybackMode = .sequentialLoop
        isBatchUpdating = false
        presentFileListItem(id: currentID, rotatesIdentity: false)
        revealNavigatorPanelAfterContentOpen()
    }

    /// 安装音频列表：CUE 与 SACD ISO 各自成容器分区，普通音频按直接父目录成目录分区，
    /// 三类分区同属顶层；只有单个目录时目录分区会平铺显示，目录名由分区推导为展示标题。
    /// SACD ISO 先以占位项加入，再按容器会话异步展开成分区。
    /// - Parameter preferredURL: 列表安装后应选中的文件（如列表检测时用户正在播放的单曲）；缺省选中首项。
    func installAudioList(urls: [URL], preservesIdentity: Bool, preferredURL: URL? = nil) {
        cancelAudioListDetection()
        let unique = uniqueExistingURLs(urls)
        guard unique.count >= 2 else {
            if let url = unique.first {
                if FileListGrouper.isCueFile(url) {
                    installCueSheets(urls: [url], preservesIdentity: preservesIdentity)
                } else {
                    openFile(url: url)
                }
            }
            return
        }

        let cueURLs = unique.filter { FileListGrouper.isCueFile($0) }
        let sacdURLs = unique.filter { FileListGrouper.isSACDISOFile($0) }
        var plainURLs = unique.filter { url in
            !FileListGrouper.isCueFile(url)
                && !FileListGrouper.isSACDISOFile(url)
                && FileListGrouper.classify(url: url) == .listable(.audio)
        }
        let sheets = loadedCueSheets(from: cueURLs)
        // CUE 谱表已经生成的音轨不能被当成普通音频再列一次。
        let cueReferenced = Set(sheets.flatMap { $0.items }.map {
            $0.url.resolvingSymlinksInPath().standardizedFileURL.path
        })
        plainURLs.removeAll { cueReferenced.contains($0.resolvingSymlinksInPath().standardizedFileURL.path) }

        let directoryGroups = FileListGrouper.groupedByParentDirectory(plainURLs)
        guard !directoryGroups.isEmpty || !sheets.isEmpty || !sacdURLs.isEmpty else { return }

        isBatchUpdating = true
        if !preservesIdentity, hasOpenedContent {
            id = UUID()
        }
        clearCustomCover()

        var sections: [FileListSection] = []
        var items: [FileListItem] = []
        var pendingSACD: [URL] = []

        for group in directoryGroups {
            let section = FileListSection(
                id: UUID().uuidString.lowercased(),
                title: group.directory.lastPathComponent,
                format: .folder,
                directoryPath: group.directory.path
            )
            sections.append(section)
            items.append(contentsOf: group.urls.map { makeFileListItem(url: $0, sectionID: section.id) })
        }
        for sheet in sheets {
            sections.append(sheet.section)
            items.append(contentsOf: sheet.items)
        }
        for url in sacdURLs {
            items.append(makeFileListItem(url: url))
            pendingSACD.append(url)
        }

        let currentID = initialMediaItem(items, preferredURL: preferredURL)
        fileList = FileListState(kind: .audio, items: items, currentID: currentID, sections: sections)
        sourceFingerprint = nil
        mediaPlaybackMode = .sequentialLoop
        isBatchUpdating = false
        presentFileListItem(id: currentID, rotatesIdentity: false)
        revealNavigatorPanelAfterContentOpen()
        // 正在呈现的容器由播放会话自行安装分区；不要同文件再开临时会话展开，避免并发会话/设备争用。
        if let presented = pendingSACD.firstIndex(where: {
            $0.resolvingSymlinksInPath().standardizedFileURL.path
                == fileList?.currentItem?.url.resolvingSymlinksInPath().standardizedFileURL.path
        }) {
            pendingSACD.remove(at: presented)
        }
        if !pendingSACD.isEmpty {
            expandAppendedSACDContainers(urls: pendingSACD)
        }
    }

    /// 将同类型文件追加到当前列表；单文件箔片会就地升级为列表并保留窗口 id。
    /// 音频批次里的 CUE 先安装为容器分区，其余普通音频继续按直接目录追加，不能因含 CUE 丢弃。
    @discardableResult
    func appendToFileList(urls: [URL]) -> [URL] {
        guard let kind = listableKind else { return urls }
        cancelAudioListDetection()
        var pendingURLs = urls
        if kind == .audio {
            let cueURLs = uniqueExistingURLs(urls).filter { FileListGrouper.isCueFile($0) }
            if !cueURLs.isEmpty {
                appendCueSheets(urls: cueURLs)
                pendingURLs = urls.filter { url in
                    !cueURLs.contains(where: {
                        $0.resolvingSymlinksInPath().standardizedFileURL.path
                            == url.resolvingSymlinksInPath().standardizedFileURL.path
                    })
                }
            }
        }
        let incoming = uniqueExistingURLs(pendingURLs).filter { FileListGrouper.classify(url: $0) == .listable(kind) }
        let leftover = pendingURLs.filter { url in
            !incoming.contains(where: { $0.resolvingSymlinksInPath().standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path })
        }

        guard !incoming.isEmpty || kind == .audio else { return leftover }

        var list = fileList ?? FileListState(kind: kind, items: [], currentID: "")
        if list.items.isEmpty, let currentURL = currentListableFileURL() {
            let currentItem = makeFileListItem(url: currentURL)
            list.items = [currentItem]
            list.currentID = currentItem.id
        }

        let existingPaths = Set(list.items.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path })
        let newIncoming = incoming.filter {
            !existingPaths.contains($0.resolvingSymlinksInPath().standardizedFileURL.path)
        }

        let previousID = id
        var appendedSACDURLs: [URL] = []
        if kind == .audio {
            // 普通音频始终按直接父目录归组；已有 CUE / SACD 分区保持不变。
            // 只装了 CUE 时也要归组历史遗留的未分组项，保证目录归属一致。
            let hasUngroupedItems = list.items.contains { $0.cue == nil && $0.resolvedSectionID == nil }
            guard !newIncoming.isEmpty || hasUngroupedItems else { return leftover }
            let grouped = appendWithDirectoryGrouping(list, appending: newIncoming)
            list = grouped.list
            appendedSACDURLs = grouped.sacdURLs
        } else {
            guard !newIncoming.isEmpty else { return leftover }
            for url in newIncoming {
                list.items.append(makeFileListItem(url: url))
            }
        }

        guard list.items.count >= 2 else { return leftover }

        fileList = list
        sourceFingerprint = nil
        id = previousID
        syncFileListNavigator()
        saveState()
        expandAppendedSACDContainers(urls: appendedSACDURLs)
        return leftover
    }

    /// 追加音频时按直接父目录重建普通音频分区；已有 CUE / SACD 容器分区及其曲目顺序保持不变。
    /// SACD ISO 以未分组占位项加入，返回后由调用方异步展开。
    private func appendWithDirectoryGrouping(
        _ list: FileListState,
        appending incoming: [URL]
    ) -> (list: FileListState, sacdURLs: [URL]) {
        func normalized(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let containerSectionIDs = Set(list.sections.filter { !$0.isFolder }.map(\.id))
        func isContainerItem(_ item: FileListItem) -> Bool {
            guard let sectionID = item.resolvedSectionID else { return false }
            return containerSectionIDs.contains(sectionID)
        }

        var order: [String] = []
        var directoryURLs: [String: URL] = [:]
        var existingByDirectory: [String: [FileListItem]] = [:]
        var newByDirectory: [String: [URL]] = [:]
        func ensureDirectory(_ url: URL) -> String {
            let directory = url.deletingLastPathComponent()
            let key = normalized(directory.path)
            if directoryURLs[key] == nil {
                directoryURLs[key] = directory
                order.append(key)
            }
            return key
        }

        for item in list.items where !isContainerItem(item) {
            existingByDirectory[ensureDirectory(item.url), default: []].append(item)
        }
        var sacdURLs: [URL] = []
        for url in incoming {
            if FileListGrouper.isSACDISOFile(url) {
                sacdURLs.append(url)
                continue
            }
            newByDirectory[ensureDirectory(url), default: []].append(url)
        }

        func assigning(_ item: FileListItem, to sectionID: String) -> FileListItem {
            var copy = item
            copy.sectionID = sectionID
            return copy
        }

        var sections: [FileListSection] = []
        var items: [FileListItem] = []
        // 先按原分区顺序输出；目录分区原位重建，其它分区及曲目顺序不变。
        for section in list.sections {
            if section.isFolder {
                guard let path = section.directoryPath else { continue }
                let key = normalized(path)
                guard existingByDirectory[key] != nil || newByDirectory[key] != nil else { continue }
                sections.append(section)
                items.append(contentsOf: (existingByDirectory[key] ?? []).map { assigning($0, to: section.id) })
                items.append(contentsOf: (newByDirectory[key] ?? []).map {
                    makeFileListItem(url: $0, sectionID: section.id)
                })
                existingByDirectory[key] = nil
                newByDirectory[key] = nil
            } else {
                sections.append(section)
                items.append(contentsOf: list.items.filter { $0.resolvedSectionID == section.id })
            }
        }
        // 新目录按首次出现顺序追加。
        for key in order {
            let existingItems = existingByDirectory[key]
            let newItems = newByDirectory[key]
            guard existingItems != nil || newItems != nil else { continue }
            let section = FileListSection(
                id: UUID().uuidString.lowercased(),
                title: directoryURLs[key]?.lastPathComponent ?? "",
                format: .folder,
                directoryPath: directoryURLs[key]?.path
            )
            sections.append(section)
            items.append(contentsOf: (existingItems ?? []).map { assigning($0, to: section.id) })
            items.append(contentsOf: (newItems ?? []).map {
                makeFileListItem(url: $0, sectionID: section.id)
            })
        }
        for url in sacdURLs {
            items.append(makeFileListItem(url: url))
        }

        var updated = list
        updated.sections = sections
        updated.items = items
        if !items.contains(where: { $0.id == updated.currentID }), let first = items.first {
            updated.currentID = first.id
        }
        return (updated, sacdURLs)
    }

    /// 已有列表接收容器 ISO 后，用临时会话读取曲目队列再展开。阶段 3 改为扩展探测，不再为此开完整播放会话。
    func expandAppendedSACDContainers(urls: [URL]) {
        for url in urls {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let outcome = try await ExtensionHost.shared.open(url: url)
                    let session = outcome.session
                    let queue = ExtensionPlaybackSupport.containerPlaybackQueue(from: session)
                    let bookmark = session.request.resources.first?.securityScopedBookmark
                        ?? Self.makeSecurityScopedBookmark(for: url)
                    try? await ExtensionHost.shared.closeSessionAndWait(session)
                    guard let queue, queue.items.count >= 2,
                          self.fileList?.items.contains(where: { item in
                              item.cue == nil
                                  && item.url.resolvingSymlinksInPath().standardizedFileURL.path
                                      == url.resolvingSymlinksInPath().standardizedFileURL.path
                          }) == true else { return }
                    self.installContainerAudioList(
                        url: url,
                        queue: queue,
                        bookmark: bookmark,
                        selectsContainerTrack: false
                    )
                    self.saveState()
                } catch {
                    NSLog("Failed to expand appended SACD ISO: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 已显示可列表内容时，拖放只接收当前类型；混入的其它文件直接忽略。
    /// 音频列表接收整批音频（CUE / SACD ISO / 普通音频），不再因含 CUE 丢弃普通音频。
    @discardableResult
    func appendMatchingDroppedFiles(urls: [URL]) -> Bool {
        guard let kind = listableKind else { return false }
        let openable = urls.filter { canOpenFile(url: $0) }
        let matching: [URL]
        if kind == .audio {
            matching = openable.filter { FileListGrouper.isAudioListItem($0) }
        } else {
            let preferred = FileListGrouper.preferredOpenableURLs(from: openable)
            matching = preferred.filter { FileListGrouper.classify(url: $0) == .listable(kind) }
        }
        guard !matching.isEmpty else { return false }
        appendToFileList(urls: matching)
        return true
    }

    func matchingDroppedFiles(urls: [URL]) -> [URL] {
        let openable = urls.filter { canOpenFile(url: $0) }
        guard let kind = currentDroppedFileKind else {
            // 空白箔片交给类型分组统一选择；含 CUE 时也要保留普通音频，由音频列表按分区呈现。
            return openable
        }
        if kind == .audio {
            return openable.filter { FileListGrouper.isAudioListItem($0) }
        }
        return FileListGrouper.preferredOpenableURLs(from: openable)
            .filter { FileListGrouper.dropKind(url: $0) == kind }
    }

    func presentFileListItem(id: String, rotatesIdentity: Bool) {
        guard let list = fileList, let item = list.items.first(where: { $0.id == id }) else { return }

        // CUE 关联项尚未获得直接读取权限时，仍须进入扩展起播流程申请目录授权。
        let cueExtensionURL = item.cue != nil && ExtensionHost.shared.canOpen(url: item.url) ? item.url : nil
        // 文件当前不可达时不要改写选中项：否则高亮会指向一个从未开始播放的文件。
        guard let url = resolvedURL(for: item) ?? cueExtensionURL else {
            syncFileListNavigator()
            return
        }

        if list.currentID != id { pendingMediaProgress = nil }
        var updatedList = list
        updatedList.currentID = id
        fileList = updatedList

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        switch updatedList.kind {
        case .image:
            applyImage(
                url: url,
                originalName: item.displayName,
                rotatesIdentity: rotatesIdentity,
                clearsFileList: false,
                cacheToken: item.id
            )
        case .audio where ExtensionHost.shared.canOpen(url: url):
            if activateExistingContainerTrack(item) {
                syncFileListNavigator()
                saveState()
                return
            }
            openFileListAudioUsingExtension(url: url, itemID: item.id)
        case .video where ExtensionHost.shared.canOpenAsVideo(url: url):
            openFileListVideoUsingExtension(url: url, itemID: item.id)
        case .video, .audio:
            currentMediaRouteGeneration &+= 1
            let routeGeneration = currentMediaRouteGeneration
            extensionSession = nil
            extensionFallbackProviderID = nil
            extensionStateReference = nil
            if let closeTask = extensionSessionCloseTask {
                isLoading = true
                Task { @MainActor [weak self] in
                    let closeResult = await closeTask.value
                    guard let self,
                          self.currentMediaRouteGeneration == routeGeneration,
                          self.fileList?.currentID == item.id else { return }
                    // 旧扩展会话释放失败且切回的原生输出可能竞争同一设备时，提示但不永久阻塞系统输出。
                    if case .failure(let error) = closeResult {
                        self.extensionHandoffFailureMessage = error.localizedDescription
                    }
                    self.isLoading = false
                    self.applyExternalMedia(
                        url: url,
                        holdsSecurityAccess: false,
                        rotatesIdentity: rotatesIdentity,
                        clearsFileList: false
                    )
                }
            } else {
                isLoading = false
                applyExternalMedia(
                    url: url,
                    holdsSecurityAccess: false,
                    rotatesIdentity: rotatesIdentity,
                    clearsFileList: false
                )
            }
        }
        syncFileListNavigator()
        scheduleImageListSlideshowAdvance()
    }

    var chapterNavigatorContribution: NavigatorContribution? {
        if let preview = archiveSession?.preview { return preview.chapterNavigatorContribution }
        guard isExtensionDocument else { return nil }
        return extensionSession?.navigatorContributions.first {
            $0.readingOrderItemIDs?.isEmpty == false && $0.allowedActions.contains(.activate)
        }
    }

    func adjacentChapterID(delta: Int) -> String? {
        guard let contribution = chapterNavigatorContribution,
              let order = contribution.readingOrderItemIDs,
              let current = contribution.currentReadingOrderItemID,
              let index = order.firstIndex(of: current),
              order.indices.contains(index + delta),
              contribution.items.contains(where: { $0.id == order[index + delta] && $0.isEnabled }) else { return nil }
        return order[index + delta]
    }

    func activateAdjacentChapter(delta: Int) {
        if let preview = archiveSession?.preview { preview.activateAdjacentChapter(delta: delta); return }
        guard !isNavigatorActionInFlight,
              let contribution = chapterNavigatorContribution,
              let id = adjacentChapterID(delta: delta) else { return }
        performNavigatorAction(NavigatorAction(contributionID: contribution.id, kind: .activate, itemIDs: [id]))
    }

    @discardableResult
    func handleChapterKeyDown(_ event: NSEvent) -> Bool {
        guard chapterNavigatorContribution != nil, !isNavigatorSearchActive,
              !((NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable ?? false) else { return false }
        for (identifier, delta) in [("go.previousChapter", -1), ("go.nextChapter", 1)] {
            if KeyboardShortcutStore.shared.matches(event, identifier: identifier) {
                activateAdjacentChapter(delta: delta)
                return true
            }
        }
        return false
    }

    /// 图片列表与 PPT 共用“上一项/下一项”命令和快捷键，PPT 首尾不循环。
    var supportsItemNavigation: Bool {
        if let archiveSession, archiveSession.sidebarMode != .folder {
            return archiveSession.preview?.supportsItemNavigation ?? false
        }
        return hasAppleMusicItemNavigation || fileList?.isPresentable == true || (isPPTXDocument && !pptxNavigationController.slides.isEmpty)
    }

    /// 不可编辑的正文（只读文本、Markdown 预览、扩展文档）上下键滚动内容；与 `ContentView` 的内容选择保持一致。
    var verticalArrowsScrollContent: Bool {
        if let preview = archiveSession?.preview { return preview.verticalArrowsScrollContent }
        if isExtensionDocument { return true }
        if isMarkdownPreview && isMarkdownDocument && !text.isEmpty { return true }
        return isReadOnlyTextFile
    }

    func activateAdjacentFileListItem(delta: Int, wraps: Bool = false) {
        if let archiveSession, archiveSession.sidebarMode != .folder, let preview = archiveSession.preview {
            preview.activateAdjacentFileListItem(delta: delta, wraps: wraps)
            return
        }
        if appleMusicItem != nil {
            activateAdjacentAppleMusicItem(delta: delta, wraps: wraps)
            return
        }
        if isPPTXDocument {
            pptxNavigationController.selectAdjacent(delta: delta)
            return
        }
        guard let list = fileList, list.isPresentable,
              let index = list.items.firstIndex(where: { $0.id == list.currentID }) else { return }
        let count = list.items.count
        let next: Int
        if wraps {
            next = ((index + delta) % count + count) % count
        } else {
            next = index + delta
            guard list.items.indices.contains(next) else { return }
        }
        presentFileListItem(id: list.items[next].id, rotatesIdentity: false)
    }

    var canToggleImageListSlideshow: Bool {
        fileList?.isPresentable == true && fileList?.kind == .image
    }

    func setImageListSlideshowEnabled(_ enabled: Bool) {
        guard var list = fileList, list.kind == .image, list.isPresentable else { return }
        guard list.isSlideshowEnabled != enabled else { return }
        list.isSlideshowEnabled = enabled
        list.slideshowInterval = SettingsStore.shared.imageListSlideshowInterval
        fileList = list
        saveState()
        scheduleImageListSlideshowAdvance()
        let message = enabled
            ? String(format: NSLocalizedString("Slideshow Started Toast", comment: ""), list.slideshowInterval.formatted())
            : NSLocalizedString("Slideshow Stopped Toast", comment: "")
        toast.show(message, symbolName: enabled ? "play.fill" : "pause.fill")
    }

    func toggleImageListSlideshow() {
        setImageListSlideshowEnabled(!(fileList?.isSlideshowEnabled ?? false))
    }

    func setImageListSlideshowInterval(_ interval: TimeInterval) {
        SettingsStore.shared.imageListSlideshowInterval = interval
        guard var list = fileList, list.kind == .image else { return }
        list.slideshowInterval = SettingsStore.shared.imageListSlideshowInterval
        fileList = list
        saveState()
    }

    func stopImageListSlideshow() {
        imageListSlideshowWorkItem?.cancel()
        imageListSlideshowWorkItem = nil
    }

    /// 到点后循环切到下一项；手动切图或开关变化会重置计时。
    func scheduleImageListSlideshowAdvance() {
        stopImageListSlideshow()
        guard canToggleImageListSlideshow, fileList?.isSlideshowEnabled == true else { return }
        let interval = SettingsStore.shared.imageListSlideshowInterval
        let workItem = DispatchWorkItem { [weak self] in
            self?.activateAdjacentFileListItem(delta: 1, wraps: true)
        }
        imageListSlideshowWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
    }

    /// 上/⌃P/⌃B 上一项，下/⌃N/⌃F 下一项；左右键仅图片等类型翻页，音视频留给快退/快进；
    /// 搜索快捷键先于播放列表切换处理。
    @discardableResult
    func handleFileListKeyDown(_ event: NSEvent) -> Bool {
        if handleNavigatorSearchKey(event) { return true }
        if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
           isNavigatorSearchActive {
            endNavigatorSearch()
            return true
        }
        if let archiveSession, archiveSession.sidebarMode != .folder, let preview = archiveSession.preview {
            guard !isNavigatorSearchActive else { return false }
            return preview.handleFileListKeyDown(event)
        }
        guard !isNavigatorSearchActive, supportsItemNavigation, !isPDFDocument else { return false }
        let shortcuts = KeyboardShortcutStore.shared
        let modifiers = KeyboardShortcut.effectiveModifiers(for: event)
        let key = event.charactersIgnoringModifiers?.lowercased()
        for (identifier, delta, arrow, aliases) in [
            ("go.previousItem", -1, UInt16(123), ["p", "b"]),
            ("go.nextItem", 1, UInt16(124), ["n", "f"])
        ] {
            let legacyAlias = shortcuts.usesDefault(identifier)
                && ((modifiers.isEmpty && event.keyCode == arrow && !isExternalMediaDocument)
                    || (modifiers == .control && aliases.contains(key ?? "")))
            if shortcuts.matches(event, identifier: identifier) || legacyAlias {
                activateAdjacentFileListItem(delta: delta)
                return true
            }
        }
        return false
    }

    func advanceFileListAfterPlayback() {
        guard fileList?.isPresentable == true else { return }
        switch mediaPlaybackMode {
        case .singleLoop:
            return
        case .sequential:
            activateAdjacentFileListItem(delta: 1, wraps: false)
        case .sequentialLoop:
            activateAdjacentFileListItem(delta: 1, wraps: true)
        case .shuffle:
            activateShuffledFileListItem()
        }
    }

    /// 顺序连播要提前排上下一首；随机模式下一首未定，不预取。
    func peekNextPlaybackItem() -> (url: URL, range: MediaPlaybackRange?)? {
        guard !shouldLoopCurrentItem, let list = fileList, list.isPresentable,
              let index = list.items.firstIndex(where: { $0.id == list.currentID }) else { return nil }
        let nextIndex: Int
        switch mediaPlaybackMode {
        case .singleLoop, .shuffle:
            return nil
        case .sequential:
            nextIndex = index + 1
            guard list.items.indices.contains(nextIndex) else { return nil }
        case .sequentialLoop:
            nextIndex = (index + 1) % list.items.count
        }
        let item = list.items[nextIndex]
        guard let url = resolvedURL(for: item) else { return nil }
        return (url, item.cue?.playbackRange)
    }

    /// 系统上一首/下一首媒体键仅切换当前音视频列表；单文件时报告命令不可用。
    @discardableResult
    func activateMediaListItem(delta: Int) -> Bool {
        if hasAppleMusicItemNavigation {
            activateAdjacentAppleMusicItem(delta: delta, wraps: true)
            return true
        }
        guard isExternalMediaDocument, fileList?.isPresentable == true else { return false }
        activateAdjacentFileListItem(delta: delta, wraps: true)
        return true
    }

    /// 随机切到另一项；仅一项时保持当前项。
    func activateShuffledFileListItem() {
        guard let list = fileList, list.isPresentable else { return }
        let candidates = list.items.filter { $0.id != list.currentID }
        guard let next = candidates.randomElement() else { return }
        presentFileListItem(id: next.id, rotatesIdentity: false)
    }

    func handleFileListNavigatorAction(_ action: NavigatorAction) {
        switch action.kind {
        case .activate:
            if let id = action.itemIDs.first {
                if let first = fileList?.items.first(where: { $0.resolvedSectionID == id }) {
                    presentFileListItem(id: first.id, rotatesIdentity: false)
                } else {
                    presentFileListItem(id: id, rotatesIdentity: false)
                }
            }
        case .remove:
            break
        case .move:
            if let list = fileList,
               action.itemIDs.allSatisfy({ id in list.sections.contains(where: { $0.id == id }) }) {
                moveFileListSections(
                    ids: action.itemIDs,
                    destinationID: action.destinationItemID,
                    position: action.movePosition
                )
            } else {
                moveFileListItems(
                    ids: action.itemIDs,
                    destinationID: action.destinationItemID,
                    position: action.movePosition
                )
            }
        }
    }

    /// 只重排顶层容器；每个 CUE / SACD 内部曲目保持原始顺序，并同步改变连续播放顺序。
    func moveFileListSections(
        ids: [String],
        destinationID: String?,
        position: NavigatorMovePosition?
    ) {
        guard var list = fileList, list.sections.count >= 2, let position else { return }
        let movingIDs = Set(ids)
        let movingSections = list.sections.filter { movingIDs.contains($0.id) }
        guard movingSections.count == movingIDs.count else { return }

        var remainingSections = list.sections.filter { !movingIDs.contains($0.id) }
        let insertionIndex: Int
        switch position {
        case .end:
            guard destinationID == nil else { return }
            insertionIndex = remainingSections.endIndex
        case .before, .after:
            guard let destinationID,
                  let destinationIndex = remainingSections.firstIndex(where: { $0.id == destinationID }) else { return }
            insertionIndex = position == .before ? destinationIndex : remainingSections.index(after: destinationIndex)
        }
        remainingSections.insert(contentsOf: movingSections, at: insertionIndex)
        guard remainingSections != list.sections else { return }

        list.sections = remainingSections
        let sectionIDs = Set(remainingSections.map(\.id))
        let groupedItems = remainingSections.flatMap { section in
            list.items.filter { $0.resolvedSectionID == section.id }
        }
        let ungroupedItems = list.items.filter { item in
            guard let sectionID = item.resolvedSectionID else { return true }
            return !sectionIDs.contains(sectionID)
        }
        list.items = groupedItems + ungroupedItems
        fileList = list
        syncFileListNavigator()
        saveState()
    }

    /// 普通文件列表按稳定 ID 重排；CUE 曲目必须保持谱表定义的时间顺序。
    func moveFileListItems(
        ids: [String],
        destinationID: String?,
        position: NavigatorMovePosition?
    ) {
        guard var list = fileList,
              list.isReorderable,
              let position else { return }
        let movingIDs = Set(ids)
        let movingItems = list.items.filter { movingIDs.contains($0.id) }
        guard movingItems.count == movingIDs.count else { return }

        var remainingItems = list.items.filter { !movingIDs.contains($0.id) }
        let insertionIndex: Int
        switch position {
        case .end:
            guard destinationID == nil else { return }
            insertionIndex = remainingItems.endIndex
        case .before, .after:
            guard let destinationID,
                  let destinationIndex = remainingItems.firstIndex(where: { $0.id == destinationID }) else { return }
            insertionIndex = position == .before ? destinationIndex : remainingItems.index(after: destinationIndex)
        }
        remainingItems.insert(contentsOf: movingItems, at: insertionIndex)
        guard remainingItems != list.items else { return }

        list.items = remainingItems
        fileList = list
        syncFileListNavigator()
        saveState()
    }

    func removeFileListItems(ids: [String]) {
        guard var list = fileList else { return }
        let removing = Set(ids)
        let removedCurrent = removing.contains(list.currentID)
        recordExtensionRemovals(in: list.items.filter { removing.contains($0.id) })
        list.items.removeAll { removing.contains($0.id) }
        let remainingSectionIDs = Set(list.items.compactMap(\.resolvedSectionID))
        list.sections.removeAll { !remainingSectionIDs.contains($0.id) }

        if list.items.count < 2 {
            let remaining = list.items.first
            if remaining == nil {
                // 删除全部项目：停止并关闭扩展会话，清空队列呈现，不保留隐藏连播。
                extensionSession = nil
                extensionStateReference = nil
                extensionFallbackProviderID = nil
            }
            fileList = nil
            builtInNavigatorContributions = []
            builtInNavigatorActionHandler = nil
            isNavigatorPanelExplicitlyVisible = false
            activeNavigatorContributionID = nil
            if let remaining {
                sourceFingerprint = Self.localSourceFingerprint(for: remaining.url)
                if removedCurrent {
                    revealStandaloneFile(remaining)
                }
            }
            saveState()
            scheduleImageListSlideshowAdvance()
            return
        }

        if removedCurrent, let first = list.items.first {
            list.currentID = first.id
            fileList = list
            presentFileListItem(id: first.id, rotatesIdentity: false)
            return
        }

        fileList = list
        syncFileListNavigator()
        saveState()
        scheduleImageListSlideshowAdvance()
    }

    func currentListableFileURL() -> URL? {
        if let item = fileList?.currentItem {
            return resolvedURL(for: item) ?? item.url
        }
        if isAudioDocument, let url = currentAudioPresentationURL {
            return url
        }
        if isVideoDocument {
            return imageURL
        }
        if let fingerprint = sourceFingerprint, fingerprint.hasPrefix("file:") {
            let path = String(fingerprint.dropFirst("file:".count))
            if FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return imageURL
    }

    func resolvedURL(for item: FileListItem) -> URL? {
        Self.resolveItemURL(item)
    }

    /// 书签解析与文件存在检查可能访问存储；独立为非隔离方法，供扫描在后台执行。
    nonisolated static func resolveItemURL(_ item: FileListItem) -> URL? {
        if let bookmark = item.bookmark, let url = Self.resolveVideoBookmark(bookmark) {
            return url
        }
        let url = item.url
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func syncFileListNavigator() {
        guard let list = fileList, list.isPresentable else {
            navigatorMetadataTask?.cancel()
            navigatorMetadataGeneration = UUID()
            navigatorProjectedList = nil
            navigatorRowIndices = [:]
            builtInNavigatorContributions = []
            builtInNavigatorActionHandler = nil
            return
        }

        // 选中项变化不重新解析书签、读取文件或构造整张列表。
        if let projected = navigatorProjectedList,
           projected.kind == list.kind, projected.items == list.items,
           projected.sections == list.sections,
           !builtInNavigatorContributions.isEmpty {
            updateFileListNavigatorSelection(list.currentID)
            return
        }
        navigatorProjectedList = list
        let sourceItems = Dictionary(uniqueKeysWithValues: list.items.map { ($0.id, $0) })
        navigatorMetadata = navigatorMetadata.filter {
            sourceItems[$0.key]?.hasSameMediaIdentity(as: $0.value.item) == true
        }
        fileListRevision &+= 1
        let useOutline = !list.sections.isEmpty && list.soleContainerFormat == nil
        if useOutline {
            expandedNavigatorItemIDs.formUnion(list.sections.map(\.id))
        }
        let items: [NavigatorItem]
        if useOutline {
            var rows: [NavigatorItem] = []
            let grouped = Dictionary(grouping: list.items, by: { $0.resolvedSectionID })
            for section in list.sections {
                rows.append(
                    NavigatorItem(
                        id: section.id,
                        title: section.title,
                        symbolName: section.isFolder ? "folder" : "opticaldisc",
                        badge: section.resolvedFormat.badgeLocalizationKey.map { NSLocalizedString($0, comment: "") },
                        isEnabled: true,
                        isCurrent: false
                    )
                )
                for item in grouped[section.id] ?? [] {
                    rows.append(makeNavigatorItem(for: item, in: list, parentID: section.id))
                }
            }
            for item in list.items where item.resolvedSectionID == nil {
                rows.append(makeNavigatorItem(for: item, in: list, parentID: nil))
            }
            items = rows
        } else {
            items = list.items.map { makeNavigatorItem(for: $0, in: list, parentID: nil) }
        }
        navigatorRowIndices = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        let canMove = list.isReorderable || list.sections.count >= 2
        builtInNavigatorContributions = [
            NavigatorContribution(
                id: Self.fileListNavigatorID,
                titleLocalizationKey: list.kind.navigatorTitleKey,
                style: useOutline ? .outline : .flat,
                selectionMode: .single,
                items: items,
                selectedItemIDs: [list.currentID],
                allowedActions: canMove ? [.activate, .move] : [.activate],
                revision: fileListRevision
            )
        ]
        builtInNavigatorActionHandler = { [weak self] action in
            self?.handleFileListNavigatorAction(action)
        }
        if activeNavigatorContributionID == nil {
            activeNavigatorContributionID = Self.fileListNavigatorID
        }
        loadNavigatorMediaDurationsIfNeeded(for: list)
    }

    func makeNavigatorItem(for item: FileListItem, in list: FileListState, parentID: String?) -> NavigatorItem {
        let accessible = navigatorMetadata[item.id]?.isAccessible ?? true
        return NavigatorItem(
            id: item.id,
            parentID: parentID,
            title: item.displayName,
            subtitle: accessible ? item.cue?.artist : NSLocalizedString("File List Item Unavailable", comment: ""),
            symbolName: list.kind.itemSymbolName,
            badge: navigatorMetadata[item.id]?.badge ?? item.cue.flatMap { cue in
                guard let end = cue.endCueFrames, end > cue.startCueFrames else { return nil }
                return AudioMetadataLoader.formatDuration(CueTime.seconds(from: end - cue.startCueFrames))
            },
            isEnabled: accessible,
            isCurrent: item.id == list.currentID
        )
    }

    /// 只改旧/新选中行；其他行保持已有的可访问性和时长结果。
    func updateFileListNavigatorSelection(_ id: String) {
        guard !builtInNavigatorContributions.isEmpty,
              builtInNavigatorContributions[0].selectedItemIDs != [id] else { return }
        var contribution = builtInNavigatorContributions[0]
        let previous = contribution.selectedItemIDs
        for oldID in previous {
            if let index = navigatorRowIndices[oldID] {
                contribution.items[index].isCurrent = false
            }
        }
        if let index = navigatorRowIndices[id] {
            contribution.items[index].isCurrent = true
        }
        fileListRevision &+= 1
        contribution.selectedItemIDs = [id]
        contribution.revision = fileListRevision
        builtInNavigatorContributions = [contribution]
    }

    /// 单个后台任务顺序探测，按批次回传；失败也缓存，切歌不会反复重试坏文件。
    func loadNavigatorMediaDurationsIfNeeded(for list: FileListState) {
        navigatorMetadataTask?.cancel()
        let generation = UUID()
        navigatorMetadataGeneration = generation
        let pending = list.items.filter {
            navigatorMetadata[$0.id]?.item.hasSameMediaIdentity(as: $0) != true
        }
        let kind = list.kind
        navigatorMetadataTask = Task.detached(priority: .utility) { [weak self] in
            var batch: [FileListNavigatorMetadata] = []
            var lastDelivery = ContinuousClock.now
            for item in pending {
                guard !Task.isCancelled else { return }
                let result = await FileListNavigatorMetadata.load(item: item, kind: kind)
                guard !Task.isCancelled else { return }
                batch.append(result)
                if batch.count >= 32 || lastDelivery.duration(to: .now) >= .milliseconds(150) {
                    await self?.applyNavigatorMetadata(batch, generation: generation)
                    batch.removeAll(keepingCapacity: true)
                    lastDelivery = .now
                }
            }
            if !batch.isEmpty {
                await self?.applyNavigatorMetadata(batch, generation: generation)
            }
        }
    }

    func applyNavigatorMetadata(_ batch: [FileListNavigatorMetadata], generation: UUID) {
        guard generation == navigatorMetadataGeneration, !builtInNavigatorContributions.isEmpty else { return }
        // 每批只发布一次，不再让每首完成都触发全表重建和磁盘访问。
        var contribution = builtInNavigatorContributions[0]
        for result in batch {
            guard let index = navigatorRowIndices[result.item.id] else { continue }
            navigatorMetadata[result.item.id] = result
            contribution.items[index].isEnabled = result.isAccessible
            contribution.items[index].subtitle = result.isAccessible
                ? result.item.cue?.artist : NSLocalizedString("File List Item Unavailable", comment: "")
            contribution.items[index].badge = result.badge
        }
        fileListRevision &+= 1
        contribution.revision = fileListRevision
        builtInNavigatorContributions = [contribution]
    }

    func makeFileListItem(url: URL, sectionID: String? = nil) -> FileListItem {
        let accessed = url.startAccessingSecurityScopedResource()
        let bookmark = Self.makeSecurityScopedBookmark(for: url)
        if accessed {
            url.stopAccessingSecurityScopedResource()
        }
        return FileListItem(
            id: UUID().uuidString.lowercased(),
            path: url.path,
            bookmark: bookmark,
            displayName: url.lastPathComponent,
            sectionID: sectionID
        )
    }

    /// 列表安装后应选中的项目：与传入 URL 同路径的项；找不到时由调用方回退到首项。
    nonisolated static func fileListItemID(in items: [FileListItem], matching url: URL?) -> String? {
        guard let url else { return nil }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return items.first {
            $0.url.resolvingSymlinksInPath().standardizedFileURL.path == path
        }?.id
    }

    private func uniqueExistingURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            let exists = FileManager.default.fileExists(atPath: url.path)
            if accessed { url.stopAccessingSecurityScopedResource() }
            guard exists else { continue }
            let key = url.resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }

    private func revealStandaloneFile(_ item: FileListItem) {
        guard let url = resolvedURL(for: item) ?? (FileManager.default.fileExists(atPath: item.path) ? item.url : nil) else {
            return
        }
        switch FileListGrouper.classify(url: url) {
        case .listable(.image):
            applyImage(url: url, originalName: item.displayName, rotatesIdentity: false, clearsFileList: false, cacheToken: item.id)
        case .listable(.video), .listable(.audio):
            applyExternalMedia(
                url: url,
                holdsSecurityAccess: false,
                rotatesIdentity: false,
                clearsFileList: false
            )
        case .cueSheets:
            installCueSheets(urls: [url], preservesIdentity: true)
        case .other:
            openFile(url: url)
        }
    }

    func installContainerAudioList(
        url: URL,
        queue: MediaPlaybackQueueSnapshot,
        bookmark: Data?,
        selectsContainerTrack: Bool = true
    ) {
        guard queue.items.count >= 2 else { return }
        let sectionID = UUID().uuidString.lowercased()
        let album = FileListState.normalizedTitle(queue.title)
            ?? url.deletingPathExtension().lastPathComponent
        let section = FileListSection(
            id: sectionID,
            title: album,
            cueSheetPath: url.path,
            cueSheetBookmark: bookmark,
            format: .generic
        )
        var start: Int64 = 0
        let items: [FileListItem] = queue.items.enumerated().map { index, item in
            let frames = Int64(((item.duration ?? 0) * Double(CueTime.timescale)).rounded())
            let cue = FileListCueInfo(
                startCueFrames: start,
                endCueFrames: start + max(0, frames),
                title: item.title,
                artist: item.subtitle,
                album: album,
                trackNumber: "\(index + 1)",
                sectionID: sectionID,
                cueSheetPath: url.path,
                containerTrackID: item.id
            )
            start += max(0, frames)
            return FileListItem(
                id: "container:\(sectionID):\(index)",
                path: url.path,
                bookmark: bookmark,
                displayName: item.title,
                cue: cue,
                extensionItemID: item.id
            )
        }
        let currentID = queue.currentItemID.flatMap { id in
            items.first(where: { $0.cue?.containerTrackID == id })?.id
        }
            ?? items[0].id
        if var list = fileList, list.kind == .audio {
            let matching = containerItemIndices(
                in: list,
                for: url,
                prefersCurrentItem: selectsContainerTrack
            )
            if !matching.isEmpty {
                // 被替换分段在 sections 中的原槽位：替换后保持容器位置，避免切歌时整张专辑跳到列表末尾。
                let replacedSectionIndex = matching.sorted().compactMap { index -> Int? in
                    guard list.items.indices.contains(index),
                          let sectionID = list.items[index].resolvedSectionID else { return nil }
                    return list.sections.firstIndex(where: { $0.id == sectionID })
                }.min()
                // 占位文件或宿主已展开的 CUE 曲目都只替换本容器，混合列表里的其它音频必须保留。
                var replacement: [FileListItem] = []
                var inserted = false
                for (index, item) in list.items.enumerated() {
                    if matching.contains(index) {
                        if !inserted {
                            replacement.append(contentsOf: items)
                            inserted = true
                        }
                    } else {
                        replacement.append(item)
                    }
                }
                list.items = replacement
                let remainingSectionIDs = Set(list.items.compactMap(\.resolvedSectionID))
                list.sections.removeAll { !remainingSectionIDs.contains($0.id) }
                if !list.sections.contains(where: { $0.id == section.id }) {
                    let insertIndex = min(replacedSectionIndex ?? list.sections.endIndex, list.sections.endIndex)
                    list.sections.insert(section, at: insertIndex)
                }
                if selectsContainerTrack || !list.items.contains(where: { $0.id == list.currentID }) {
                    list.currentID = currentID
                }
                fileList = list
            } else {
                fileList = FileListState(
                    kind: .audio,
                    items: items,
                    currentID: currentID,
                    sections: [section]
                )
            }
        } else {
            fileList = FileListState(
                kind: .audio,
                items: items,
                currentID: currentID,
                sections: [section]
            )
        }
        mediaPlaybackMode = .sequentialLoop
        syncFileListNavigator()
    }

    /// 定位应被本容器曲目替换的列表项：音频路径、书签解析路径或 CUE 谱表路径命中即可。
    /// 宿主已把 APE CUE 展开成曲目时没有 cue == nil 的占位项，必须整段替换这些曲目而不能重建整张列表。
    private func containerItemIndices(
        in list: FileListState,
        for url: URL,
        prefersCurrentItem: Bool
    ) -> Set<Int> {
        let normalized = url.resolvingSymlinksInPath().standardizedFileURL.path
        func matches(_ item: FileListItem) -> Bool {
            if item.url.resolvingSymlinksInPath().standardizedFileURL.path == normalized {
                return true
            }
            if let resolved = Self.resolveItemURL(item),
               resolved.resolvingSymlinksInPath().standardizedFileURL.path == normalized {
                return true
            }
            if let cuePath = item.cue?.cueSheetPath,
               URL(fileURLWithPath: cuePath).resolvingSymlinksInPath().standardizedFileURL.path == normalized {
                return true
            }
            return false
        }
        let byURL = Set(list.items.indices.filter { matches(list.items[$0]) })
        if !byURL.isEmpty { return byURL }
        guard prefersCurrentItem,
              let currentIndex = list.items.firstIndex(where: { $0.id == list.currentID }) else {
            return []
        }
        if let sectionID = list.items[currentIndex].resolvedSectionID {
            return Set(list.items.indices.filter { list.items[$0].resolvedSectionID == sectionID })
        }
        return [currentIndex]
    }

    func installCueSheets(urls: [URL], preservesIdentity: Bool, preferredURL: URL? = nil) {
        cancelAudioListDetection()
        let sheets = loadedCueSheets(from: urls)
        let items = sheets.flatMap(\.items)
        guard !items.isEmpty else { return }

        isBatchUpdating = true
        if !preservesIdentity, hasOpenedContent {
            id = UUID()
        }
        let currentID = initialMediaItem(items, preferredURL: preferredURL)
        fileList = FileListState(
            kind: .audio,
            items: items,
            currentID: currentID,
            sections: sheets.map(\.section)
        )
        sourceFingerprint = nil
        mediaPlaybackMode = .sequentialLoop
        isBatchUpdating = false
        presentFileListItem(id: currentID, rotatesIdentity: false)
        revealNavigatorPanelAfterContentOpen()
    }

    func appendCueSheets(urls: [URL]) {
        let sheets = loadedCueSheets(from: urls)
        guard !sheets.isEmpty else { return }

        var list = fileList ?? FileListState(kind: .audio, items: [], currentID: "")
        if list.items.isEmpty, let currentURL = currentListableFileURL() {
            let currentItem = makeFileListItem(url: currentURL)
            list.items = [currentItem]
            list.currentID = currentItem.id
        }

        var existingCuePaths = Set(
            list.sections.compactMap { $0.cueSheetPath }.map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            }
        )
        for sheet in sheets {
            let key = sheet.section.cueSheetPath.map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            }
            if let key, existingCuePaths.contains(key) { continue }
            list.sections.append(sheet.section)
            list.items.append(contentsOf: sheet.items)
            if let key { existingCuePaths.insert(key) }
        }

        guard list.items.count >= 2 || list.items.contains(where: { $0.cue != nil }) else { return }

        let previousID = id
        if list.currentID.isEmpty, let first = list.items.first {
            list.currentID = first.id
        }
        fileList = list
        sourceFingerprint = nil
        id = previousID
        syncFileListNavigator()
        saveState()
    }

    func loadedCueSheets(from urls: [URL]) -> [(section: FileListSection, items: [FileListItem])] {
        uniqueExistingURLs(urls).compactMap { url in
            guard let sheet = CueSheetLoader.load(from: url) else { return nil }
            let section = makeCueSection(from: sheet)
            let items = makeCueItems(from: sheet, sectionID: section.id)
            guard !items.isEmpty else { return nil }
            return (section, items)
        }
    }

    func makeCueSection(from sheet: CueSheet) -> FileListSection {
        let accessed = sheet.url.startAccessingSecurityScopedResource()
        let bookmark = Self.makeSecurityScopedBookmark(for: sheet.url)
        if accessed { sheet.url.stopAccessingSecurityScopedResource() }
        return FileListSection(
            id: UUID().uuidString.lowercased(),
            title: sheet.displayTitle,
            cueSheetPath: sheet.url.path,
            cueSheetBookmark: bookmark,
            format: .cue
        )
    }

    func makeCueItems(from sheet: CueSheet, sectionID: String) -> [FileListItem] {
        sheet.tracks.compactMap { track in
            guard let audioURL = track.fileURL else { return nil }
            let accessed = audioURL.startAccessingSecurityScopedResource()
            let bookmark = Self.makeSecurityScopedBookmark(for: audioURL)
            if accessed { audioURL.stopAccessingSecurityScopedResource() }
            let title = track.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (title?.isEmpty == false ? title : nil)
                ?? audioURL.deletingPathExtension().lastPathComponent
            return FileListItem(
                id: UUID().uuidString.lowercased(),
                path: audioURL.path,
                bookmark: bookmark,
                displayName: displayName,
                cue: FileListCueInfo(
                    startCueFrames: track.startCueFrames,
                    endCueFrames: track.endCueFrames,
                    title: title,
                    artist: track.performer,
                    album: sheet.title,
                    composer: track.songwriter ?? sheet.songwriter,
                    genre: sheet.genre,
                    year: sheet.date,
                    trackNumber: "\(track.number)",
                    sectionID: sectionID,
                    cueSheetPath: sheet.url.path
                )
            )
        }
    }

}
