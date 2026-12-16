import AppKit
import Foundation
import SQLite3

nonisolated final class HistoryDatabase {
    static let schemaVersion = 32

    private let queue = DispatchQueue(label: "com.foofoil.history.database", qos: .utility)
    private var connection: OpaquePointer?
    let databaseURL: URL

    /// 将旧 Flofoil/Flamina 支持目录迁移为 foofoil，仅当新目录不存在时执行。
    private static func migrateLegacySupportDirectoryIfNeeded() {
        guard let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let target = appSupportURL.appendingPathComponent("foofoil", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: target.path) else { return }
        for legacyName in ["Flofoil", "Flamina"] {
            let legacy = appSupportURL.appendingPathComponent(legacyName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: legacy.path) else { continue }
            try? FileManager.default.moveItem(at: legacy, to: target)
            break
        }
    }

    init(databaseURL: URL? = nil) throws {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            Self.migrateLegacySupportDirectoryIfNeeded()
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("foofoil", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.databaseURL = root.appendingPathComponent("history.sqlite3")
            // 若迁移未执行但旧库仍存在（如新目录已存在导致未自动迁移），尝试复制旧数据库（兼容 Flofoil/Flamina）
            if !FileManager.default.fileExists(atPath: self.databaseURL.path) {
                for legacyName in ["Flofoil", "Flamina"] {
                    let legacyDB = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent(legacyName, isDirectory: true)
                        .appendingPathComponent("history.sqlite3")
                    if FileManager.default.fileExists(atPath: legacyDB.path) {
                        try? FileManager.default.copyItem(at: legacyDB, to: self.databaseURL)
                        // 同时复制 WAL/SHM
                        for suffix in ["-wal", "-shm"] {
                            let legacyAux = URL(fileURLWithPath: legacyDB.path + suffix)
                            let targetAux = URL(fileURLWithPath: self.databaseURL.path + suffix)
                            if FileManager.default.fileExists(atPath: legacyAux.path) {
                                try? FileManager.default.copyItem(at: legacyAux, to: targetAux)
                            }
                        }
                        break
                    }
                }
            }
        }
        try openAndMigrate()
    }

    deinit {
        if let connection { sqlite3_close(connection) }
    }

    func upsert(_ config: WindowConfig) throws {
        try queue.sync {
            try transaction {
                var config = config
                let kind = config.contentKind ?? HistoryContentKind.infer(from: config)
                let now = Date().timeIntervalSince1970
                let old = try fetchItem(id: config.id)
                var duplicateCreatedAt: Date?

                // 同一本地来源在同一打开方式内去重；包浏览与普通预览各保留自己的历史。
                // 自动去重不淘汰钉住记录；新 ID 不继承另一条记录的保留标记。
                // 列表会话没有单文件 fingerprint，避免打开其中某一项时吞掉整份列表。
                if kind != .note, config.fileList?.isPresentable != true, let fingerprint = config.sourceFingerprint,
                   let duplicate = try findSourceDuplicate(fingerprint: fingerprint, isArchive: kind == .archive, excluding: config.id) {
                    duplicateCreatedAt = duplicate.createdAt
                    try deleteItem(id: duplicate.id)
                }

                // 网页按初始/实际 URL 去重，并保留首次记录的初始 URL。
                if kind == .web, let inputURL = config.webURLString {
                    let actualURL = config.actualWebURLString ?? inputURL
                    if let duplicate = try findWebDuplicate(inputURL: inputURL, actualURL: actualURL, excluding: config.id) {
                        duplicateCreatedAt = duplicate.createdAt
                        config.webURLString = duplicate.webURLString ?? inputURL
                        if config.actualWebURLString == nil { config.actualWebURLString = duplicate.actualWebURLString }
                        if config.imagePath == nil { config.imagePath = duplicate.imagePath }
                        try deleteItem(id: duplicate.id)
                    }
                }

                // 普通保存只重建元数据和文本块，避免窗口移动等状态变化抹掉已完成的 OCR/PDF/网页索引。
                let createdAt = old?.createdAt.timeIntervalSince1970 ?? duplicateCreatedAt?.timeIntervalSince1970 ?? config.createdAt?.timeIntervalSince1970 ?? now
                let title = displayTitle(for: config, kind: kind)
                let textFingerprint = TextFingerprint.value(for: config.text)
                // 正文未变化时（关闭窗口、移动、改样式、重开历史等）不再重建搜索分块：
                // 分块归一化与 n-gram 编码是大文档保存的主要开销，重复执行只是白费。
                // 展示标题也写进分块的 FTS 词项，标题变化时仍需重建，避免标题检索留下过期词项。
                let needsTextIndex = old?.textFingerprint != textFingerprint || old?.indexStatus != 2 || old?.displayTitle != title
                if old != nil { try deleteChunks(historyID: config.id, kinds: needsTextIndex ? [0, 1] : [0]) }
                try executePrepared("""
                    INSERT INTO history_items (
                        id, content_kind, display_title, original_filename, image_path, text_path,
                        web_url, actual_web_url, image_source, inline_text, is_pinned, opacity,
                        window_frame, show_border, image_scale, text_font_size, is_markdown_preview,
                        svg_color, background_color_hex, text_color_hex, search_highlight_hex,
                        document_font_name, document_line_spacing, document_paragraph_spacing, document_alignment, document_theme_id,
                        created_at, updated_at, last_opened_at,
                        source_fingerprint, index_status, index_version, video_looping, video_bookmark,
                        custom_cover_path,
                        extension_id, extension_state_reference, navigator_panel_side,
                        navigator_panel_visibility, navigator_panel_width, file_list,
                        document_zoom, document_scroll_file, document_scroll_fraction, text_fingerprint,
                        image_ocr_text, image_has_subject, image_subject_path, apple_music_reference, subtitle_associations, custom_title, archive_source,
                        show_code_line_numbers, read_only_presentation, history_is_pinned, terminal_configuration, terminal_scrollback, terminal_history,
                        document_appearance, media_progress, document_reading_positions
                    ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET
                        content_kind=excluded.content_kind, display_title=excluded.display_title,
                        original_filename=excluded.original_filename, image_path=excluded.image_path,
                        text_path=excluded.text_path, web_url=excluded.web_url,
                        actual_web_url=excluded.actual_web_url, image_source=excluded.image_source,
                        inline_text=excluded.inline_text, is_pinned=excluded.is_pinned,
                        opacity=excluded.opacity, window_frame=excluded.window_frame,
                        show_border=excluded.show_border, image_scale=excluded.image_scale,
                        text_font_size=excluded.text_font_size,
                        is_markdown_preview=excluded.is_markdown_preview, svg_color=excluded.svg_color,
                        background_color_hex=excluded.background_color_hex,
                        text_color_hex=excluded.text_color_hex,
                        search_highlight_hex=excluded.search_highlight_hex,
                        document_font_name=excluded.document_font_name,
                        document_line_spacing=excluded.document_line_spacing,
                        document_paragraph_spacing=excluded.document_paragraph_spacing,
                        document_alignment=excluded.document_alignment,
                        document_theme_id=excluded.document_theme_id,
                        updated_at=excluded.updated_at,
                        last_opened_at=excluded.last_opened_at,
                        source_fingerprint=excluded.source_fingerprint,
                        video_looping=excluded.video_looping, video_bookmark=excluded.video_bookmark,
                        custom_cover_path=excluded.custom_cover_path,
                        extension_id=excluded.extension_id,
                        extension_state_reference=excluded.extension_state_reference,
                        navigator_panel_side=excluded.navigator_panel_side,
                        navigator_panel_visibility=excluded.navigator_panel_visibility,
                        navigator_panel_width=excluded.navigator_panel_width,
                        file_list=excluded.file_list,
                        document_zoom=excluded.document_zoom,
                        document_scroll_file=excluded.document_scroll_file,
                        document_scroll_fraction=excluded.document_scroll_fraction,
                        text_fingerprint=excluded.text_fingerprint,
                        image_ocr_text=excluded.image_ocr_text,
                        image_has_subject=excluded.image_has_subject,
                        image_subject_path=excluded.image_subject_path,
                        subtitle_associations=excluded.subtitle_associations,
                        apple_music_reference=excluded.apple_music_reference, custom_title=excluded.custom_title, archive_source=excluded.archive_source,
                        show_code_line_numbers=excluded.show_code_line_numbers,
                        read_only_presentation=excluded.read_only_presentation,
                        terminal_configuration=excluded.terminal_configuration,
                        terminal_scrollback=excluded.terminal_scrollback,
                        terminal_history=excluded.terminal_history,
                        document_appearance=excluded.document_appearance,
                        media_progress=excluded.media_progress,
                        document_reading_positions=excluded.document_reading_positions
                    """, bindings: [
                        config.id.uuidString, kind.rawValue, title, config.originalImageName,
                        config.imagePath, config.textPath, config.webURLString, config.actualWebURLString,
                        config.imageSource?.rawValue, config.text, config.isPinned, config.opacity,
                        config.windowFrame, config.showBorder, config.imageScale, config.textFontSize,
                        config.isMarkdownPreview, config.svgColor, config.backgroundColorHex,
                        config.textColorHex, config.searchHighlightHex,
                        config.documentFontName, config.documentLineSpacing, config.documentParagraphSpacing, config.documentAlignment,
                        config.documentThemeId,
                        createdAt, now, now, config.sourceFingerprint, 0, 1, config.mediaPlaybackMode.sqliteValue,
                        config.videoBookmark?.base64EncodedString(),
                        config.customCoverPath,
                        config.extensionID,
                        config.extensionStateReference, config.navigatorPanelSide.rawValue,
                        config.navigatorPanelVisibilityMode.rawValue, config.navigatorPanelWidth,
                        encodeFileList(config.fileList),
                        config.documentZoom,
                        config.documentScrollFile,
                        config.documentScrollFraction,
                        textFingerprint,
                        config.imageOCRText,
                        config.imageHasSubject,
                        config.imageSubjectPath,
                        try config.appleMusicReference.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        try config.subtitleAssociations.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        config.customTitle,
                        try config.archiveSource.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        config.showCodeLineNumbers, config.readOnlyPresentation, config.historyIsPinned,
                        try config.terminalConfiguration.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        config.terminalScrollback,
                        try config.terminalHistory.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        config.documentAppearance.rawValue,
                        try config.mediaProgress.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) },
                        try config.documentReadingPositions.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
                    ])

                // 网页地址只索引主机名与路径；协议、端口、参数和片段不参与搜索。
                let metadata = (
                    [config.webURLString, config.actualWebURLString].compactMap { $0 }
                        .compactMap(WebAddressSearchText.make(from:))
                    + [config.appleMusicReference?.subtitle].compactMap { $0 }
                    + (config.fileList?.items.map(\.displayName) ?? [])
                ).joined(separator: " ")
                try insertChunk(historyID: config.id, title: title, kind: 0, ordinal: 0, pageNumber: nil, text: metadata)
                if kind.storesIndexedText {
                    if needsTextIndex {
                        try insertTextChunks(historyID: config.id, title: title, kind: 1, text: config.text)
                    }
                    try updateIndexStatus(id: config.id, status: 2, error: nil)
                }
            }
        }
    }

    func replaceChunks(historyID: UUID, chunkKind: Int, chunks: [(String, Int?)], completed: Bool) throws {
        try queue.sync {
            try transaction {
                guard let item = try fetchItem(id: historyID) else { return }
                try deleteChunks(historyID: historyID, kinds: [chunkKind])
                for (index, chunk) in chunks.enumerated() {
                    try insertChunk(historyID: historyID, title: item.displayTitle, kind: chunkKind, ordinal: index, pageNumber: chunk.1, text: chunk.0)
                }
                try updateIndexStatus(id: historyID, status: completed ? 2 : 1, error: nil)
            }
        }
    }

    func markIndex(id: UUID, status: Int, error: String? = nil) throws {
        try queue.sync { try updateIndexStatus(id: id, status: status, error: error) }
    }

    /// 文件检查按主键分页，不随历史删除或访问时间更新跳过后续记录。
    func fileCheckBatch(after id: UUID?, limit: Int) throws -> [WindowConfig] {
        try queue.sync {
            if let id {
                return try queryConfigs("SELECT * FROM history_items WHERE id > ? ORDER BY id LIMIT ?", bindings: [id.uuidString, limit])
            }
            return try queryConfigs("SELECT * FROM history_items ORDER BY id LIMIT ?", bindings: [limit])
        }
    }

    func recent(limit: Int, includingPinned: Bool = false) throws -> [WindowConfig] {
        try queue.sync {
            if includingPinned {
                // 总览保留最近记录的加载上限，但长期保留的旧记录始终可筛选，顺序仍按访问时间。
                return try queryConfigs("""
                    SELECT * FROM history_items WHERE history_is_pinned = 1 OR id IN
                    (SELECT id FROM history_items ORDER BY last_opened_at DESC LIMIT ?)
                    ORDER BY last_opened_at DESC
                    """, bindings: [limit])
            }
            return try queryConfigs("SELECT * FROM history_items ORDER BY last_opened_at DESC LIMIT ?", bindings: [limit])
        }
    }

    func configs(kind: HistoryContentKind) throws -> [WindowConfig] {
        try queue.sync {
            try queryConfigs("SELECT * FROM history_items WHERE content_kind = ? ORDER BY last_opened_at DESC", bindings: [kind.rawValue])
        }
    }

    /// 创建终端只读取可能复用的记录，避免为目录匹配解码全部历史正文。
    func untitledTerminalCandidates() throws -> [WindowConfig] {
        try queue.sync {
            try queryConfigs("""
                SELECT * FROM history_items
                WHERE terminal_configuration IS NOT NULL
                  AND (custom_title IS NULL OR TRIM(custom_title) = '')
                ORDER BY last_opened_at DESC
                """, bindings: [])
        }
    }

    func mediaProgress(key: String) throws -> MediaProgress? {
        try queue.sync {
            var progress: MediaProgress?
            try withStatement("""
                SELECT media_progress FROM history_items
                WHERE media_progress IS NOT NULL AND json_extract(media_progress, '$.key') = ?
                ORDER BY last_opened_at DESC LIMIT 1
                """, bindings: [key]) { statement in
                if sqlite3_step(statement) == SQLITE_ROW, let value = optionalText(statement, 0) {
                    progress = try JSONDecoder().decode(MediaProgress.self, from: Data(value.utf8))
                }
            }
            return progress
        }
    }

    func config(id: UUID) throws -> WindowConfig? {
        try queue.sync { try queryConfigs("SELECT * FROM history_items WHERE id = ? LIMIT 1", bindings: [id.uuidString]).first }
    }

    /// 读取浮箔访问记录，不使用源文件的创建或修改时间。
    func visitDates(id: UUID) throws -> (first: Date, last: Date)? {
        try queue.sync {
            var dates: (first: Date, last: Date)?
            try withStatement("SELECT created_at, last_opened_at FROM history_items WHERE id = ?", bindings: [id.uuidString]) { statement in
                if sqlite3_step(statement) == SQLITE_ROW {
                    dates = (Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                             Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)))
                }
            }
            return dates
        }
    }

    /// 只更新保留标记，不触碰访问时间、内容索引或窗口置顶状态。
    func setPinned(id: UUID, pinned: Bool) throws {
        try queue.sync {
            try executePrepared("UPDATE history_items SET history_is_pinned = ? WHERE id = ?", bindings: [pinned, id.uuidString])
        }
    }

    func touch(id: UUID) throws {
        try queue.sync {
            try executePrepared("UPDATE history_items SET last_opened_at = ? WHERE id = ?", bindings: [Date().timeIntervalSince1970, id.uuidString])
        }
    }

    func rename(id: UUID, title: String) throws {
        try queue.sync {
            try transaction {
                guard var config = try queryConfigs("SELECT * FROM history_items WHERE id = ?", bindings: [id.uuidString]).first, config.canRenameTitle else { return }
                try deleteChunks(historyID: id, kinds: [0, 1])
                if var fileList = config.fileList, fileList.isPresentable {
                    // 列表标题属于列表本身，不能覆盖会随当前项切换的原始文件名。
                    fileList.title = FileListState.normalizedTitle(title)
                    fileList.isCustomTitle = fileList.title != nil
                    config.fileList = fileList
                } else {
                    config.customTitle = FileListState.normalizedTitle(title)
                }
                config.storedDisplayTitle = nil
                let displayTitle = displayTitle(for: config, kind: config.contentKind ?? HistoryContentKind.infer(from: config))
                try executePrepared(
                    "UPDATE history_items SET display_title = ?, custom_title = ?, file_list = ?, updated_at = ? WHERE id = ?",
                    bindings: [displayTitle, config.customTitle, encodeFileList(config.fileList), Date().timeIntervalSince1970, id.uuidString]
                )
                let metadata = [config.webURLString, config.actualWebURLString].compactMap { $0 }
                    .compactMap(WebAddressSearchText.make(from:))
                    .joined(separator: " ")
                try insertChunk(historyID: id, title: displayTitle, kind: 0, ordinal: 0, pageNumber: nil, text: metadata)
                if [.note, .text, .markdown, .csv].contains(config.contentKind ?? .note) {
                    try insertTextChunks(historyID: id, title: displayTitle, kind: 1, text: config.text)
                }
            }
        }
    }

    func updateThumbnailPath(id: UUID, path: String?) throws {
        try queue.sync {
            try executePrepared("UPDATE history_items SET thumbnail_path = ? WHERE id = ?", bindings: [path, id.uuidString])
        }
    }

    /// 收藏网页时把历史主地址改为当前页面，并同步元数据搜索块；访问顺序保持不变。
    func updateWebURL(id: UUID, url: String) throws {
        try queue.sync {
            try transaction {
                guard var config = try queryConfigs("SELECT * FROM history_items WHERE id = ?",
                                                    bindings: [id.uuidString]).first else { return }
                config.webURLString = url
                config.actualWebURLString = url
                let displayTitle = displayTitle(for: config, kind: config.contentKind ?? HistoryContentKind.infer(from: config))
                try deleteChunks(historyID: id, kinds: [0])
                try executePrepared(
                    "UPDATE history_items SET display_title = ?, web_url = ?, actual_web_url = ?, updated_at = ? WHERE id = ?",
                    bindings: [displayTitle, url, url, Date().timeIntervalSince1970, id.uuidString]
                )
                let metadata = WebAddressSearchText.make(from: url) ?? ""
                try insertChunk(historyID: id, title: displayTitle, kind: 0, ordinal: 0, pageNumber: nil, text: metadata)
            }
        }
    }

    func replaceTerminalHistory(id: UUID, records: [TerminalHistoryRecord]) throws {
        try queue.sync {
            let value = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
            try executePrepared(
                "UPDATE history_items SET terminal_history = ?, terminal_scrollback = NULL WHERE id = ?",
                bindings: [value, id.uuidString]
            )
        }
    }

    func globalShortcuts() throws -> [HistoryGlobalShortcutBinding] {
        try queue.sync {
            var bindings: [HistoryGlobalShortcutBinding] = []
            try withStatement("""
                SELECT s.history_id, h.display_title, s.key_equivalent, s.modifiers
                FROM history_global_shortcuts s JOIN history_items h ON h.id = s.history_id
                ORDER BY h.display_title COLLATE NOCASE, h.id
                """, bindings: []) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let id = UUID(uuidString: text(statement, 0)) else { continue }
                    let shortcut = KeyboardShortcut(keyEquivalent: text(statement, 2),
                                                    modifiers: .init(rawValue: UInt(sqlite3_column_int64(statement, 3))))
                    bindings.append(HistoryGlobalShortcutBinding(id: id, title: text(statement, 1), shortcut: shortcut))
                }
            }
            return bindings
        }
    }

    func setGlobalShortcut(_ shortcut: KeyboardShortcut?, for id: UUID) throws {
        try queue.sync {
            if let shortcut {
                try executePrepared("""
                    INSERT INTO history_global_shortcuts(history_id, key_equivalent, modifiers) VALUES (?, ?, ?)
                    ON CONFLICT(history_id) DO UPDATE SET key_equivalent = excluded.key_equivalent, modifiers = excluded.modifiers
                    """, bindings: [id.uuidString, shortcut.keyEquivalent, Int(shortcut.modifierFlags)])
            } else {
                try executePrepared("DELETE FROM history_global_shortcuts WHERE history_id = ?", bindings: [id.uuidString])
            }
        }
    }

    func remove(id: UUID) throws {
        try queue.sync { try transaction { try deleteItem(id: id) } }
    }

    func remove(ids: Set<UUID>) throws {
        try queue.sync {
            try transaction {
                for id in ids { try deleteItem(id: id) }
            }
        }
    }

    func removeAll(excluding ids: Set<UUID>) throws {
        try queue.sync {
            try transaction {
                let all = try queryUUIDs("SELECT id FROM history_items WHERE history_is_pinned = 0")
                for id in all where !ids.contains(id) { try deleteItem(id: id) }
            }
        }
    }

    func searchCandidates(keyword: String, limit: Int = 200) throws -> [HistorySearchCandidate] {
        guard let expression = SearchNGramEncoder.matchExpression(for: keyword) else { return [] }
        return try queue.sync {
            var values: [HistorySearchCandidate] = []
            try withStatement("""
                SELECT h.id, h.display_title, h.content_kind, COALESCE(h.thumbnail_path, h.image_path),
                       c.original_text, c.normalized_text, c.page_number, h.last_opened_at, h.source_fingerprint, h.apple_music_reference IS NOT NULL, h.history_is_pinned,
                       CASE WHEN json_type(h.archive_source, '$.localFiles') = 'array' THEN 1 ELSE 0 END
                FROM search_fts f
                JOIN search_chunks c ON c.id = f.rowid
                JOIN history_items h ON h.id = c.history_id
                WHERE search_fts MATCH ?
                ORDER BY bm25(search_fts, 8.0, 1.0), h.last_opened_at DESC
                LIMIT ?
                """, bindings: [expression, limit]) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let id = UUID(uuidString: text(statement, 0)) else { continue }
                    values.append(HistorySearchCandidate(
                        id: id,
                        title: text(statement, 1),
                        contentKind: HistoryContentKind(rawValue: Int(sqlite3_column_int(statement, 2))) ?? .note,
                        thumbnailPath: optionalText(statement, 3),
                        originalText: text(statement, 4),
                        normalizedText: text(statement, 5),
                        pageNumber: sqlite3_column_type(statement, 6) == SQLITE_NULL ? nil : Int(sqlite3_column_int(statement, 6)),
                        lastOpenedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                        sourceFingerprint: optionalText(statement, 8),
                        isAppleMusic: sqlite3_column_int(statement, 9) != 0,
                        historyIsPinned: sqlite3_column_int(statement, 10) != 0,
                        isFolderCollection: sqlite3_column_int(statement, 11) != 0
                    ))
                }
            }
            return values
        }
    }

    func rebuildSearchIndex() throws {
        try queue.sync {
            try transaction {
                var rows: [(Int64, String, String)] = []
                try withStatement("""
                    SELECT c.id, h.display_title, c.normalized_text
                    FROM search_chunks c JOIN history_items h ON h.id = c.history_id
                    """, bindings: []) { statement in
                    while sqlite3_step(statement) == SQLITE_ROW {
                        rows.append((sqlite3_column_int64(statement, 0), text(statement, 1), text(statement, 2)))
                    }
                }
                try execute("INSERT INTO search_fts(search_fts) VALUES('delete-all')")
                for row in rows {
                    try executePrepared("INSERT INTO search_fts(rowid, title_terms, body_terms) VALUES (?,?,?)", bindings: [row.0, SearchNGramEncoder.titleTerms(SearchTextNormalizer.normalize(row.1)), SearchNGramEncoder.bodyTerms(row.2)])
                }
                try execute("INSERT INTO search_fts(search_fts) VALUES('integrity-check')")
            }
        }
    }

    /// 旧版本把完整网页地址写进元数据块；升级后只保留主机名与路径。
    private func reindexWebAddressChunks() throws {
        var entries: [(UUID, String, String)] = []
        try withStatement("""
            SELECT id, display_title, web_url, actual_web_url
            FROM history_items
            WHERE web_url IS NOT NULL OR actual_web_url IS NOT NULL
            """, bindings: []) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = UUID(uuidString: text(statement, 0)) else { continue }
                let metadata = [optionalText(statement, 2), optionalText(statement, 3)]
                    .compactMap { $0 }
                    .compactMap(WebAddressSearchText.make(from:))
                    .joined(separator: " ")
                entries.append((id, text(statement, 1), metadata))
            }
        }
        for (id, title, metadata) in entries {
            try transaction {
                try deleteChunks(historyID: id, kinds: [0])
                try insertChunk(historyID: id, title: title, kind: 0, ordinal: 0, pageNumber: nil, text: metadata)
            }
        }
    }

    func searchDatabaseSize() -> Int64 {
        let paths = [databaseURL.path, databaseURL.path + "-wal", databaseURL.path + "-shm"]
        return paths.reduce(0) { total, path in
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    private func openAndMigrate() throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw HistoryDatabaseError.open(db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown")
        }
        connection = db
        try execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 3000;")
        guard sqlite3_compileoption_used("ENABLE_FTS5") != 0 else { throw HistoryDatabaseError.unavailableFTS5 }
        let previousVersion = try scalarInt("PRAGMA user_version")
        try execute("""
            CREATE TABLE IF NOT EXISTS history_items (
                id TEXT PRIMARY KEY NOT NULL, content_kind INTEGER NOT NULL,
                display_title TEXT NOT NULL DEFAULT '', original_filename TEXT,
                image_path TEXT, text_path TEXT, web_url TEXT, actual_web_url TEXT,
                image_source TEXT, inline_text TEXT NOT NULL DEFAULT '', is_pinned INTEGER NOT NULL DEFAULT 0,
                opacity REAL NOT NULL DEFAULT 1.0, window_frame TEXT, show_border INTEGER NOT NULL DEFAULT 1,
                image_scale REAL NOT NULL DEFAULT 1.0, text_font_size REAL NOT NULL DEFAULT 16.0,
                is_markdown_preview INTEGER NOT NULL DEFAULT 0, svg_color TEXT, background_color_hex TEXT,
                text_color_hex TEXT, document_font TEXT NOT NULL DEFAULT 'system',
                document_font_name TEXT, document_line_spacing REAL, document_paragraph_spacing REAL,
                created_at REAL NOT NULL, updated_at REAL NOT NULL, last_opened_at REAL NOT NULL,
                source_fingerprint TEXT, index_status INTEGER NOT NULL DEFAULT 0,
                index_version INTEGER NOT NULL DEFAULT 0, index_error TEXT, thumbnail_path TEXT,
                video_looping INTEGER NOT NULL DEFAULT 1, video_bookmark TEXT,
                custom_cover_path TEXT,
                extension_id TEXT, extension_state_reference TEXT,
                navigator_panel_side TEXT NOT NULL DEFAULT 'right',
                navigator_panel_visibility TEXT NOT NULL DEFAULT 'onHover',
                navigator_panel_width REAL NOT NULL DEFAULT 260.0,
                file_list TEXT,
                document_zoom REAL NOT NULL DEFAULT 1.0,
                document_scroll_file TEXT,
                document_scroll_fraction REAL
            );
            CREATE INDEX IF NOT EXISTS idx_history_last_opened ON history_items(last_opened_at DESC);
            CREATE INDEX IF NOT EXISTS idx_history_kind ON history_items(content_kind);
            CREATE INDEX IF NOT EXISTS idx_history_web_url ON history_items(web_url) WHERE web_url IS NOT NULL;
            CREATE INDEX IF NOT EXISTS idx_history_actual_web_url ON history_items(actual_web_url) WHERE actual_web_url IS NOT NULL;
            CREATE INDEX IF NOT EXISTS idx_history_source_fingerprint ON history_items(source_fingerprint) WHERE source_fingerprint IS NOT NULL;
            CREATE TABLE IF NOT EXISTS history_global_shortcuts (
                history_id TEXT PRIMARY KEY NOT NULL REFERENCES history_items(id) ON DELETE CASCADE,
                key_equivalent TEXT NOT NULL, modifiers INTEGER NOT NULL,
                UNIQUE(key_equivalent, modifiers)
            );
            CREATE TABLE IF NOT EXISTS search_chunks (
                id INTEGER PRIMARY KEY, history_id TEXT NOT NULL, chunk_kind INTEGER NOT NULL,
                ordinal INTEGER NOT NULL, page_number INTEGER, original_text TEXT NOT NULL,
                normalized_text TEXT NOT NULL,
                FOREIGN KEY(history_id) REFERENCES history_items(id) ON DELETE CASCADE,
                UNIQUE(history_id, chunk_kind, ordinal)
            );
            CREATE INDEX IF NOT EXISTS idx_search_chunks_history ON search_chunks(history_id);
            CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(title_terms, body_terms, content='', detail=column, tokenize='unicode61');
            """)
        if previousVersion == 1 {
            // 开发期 schema v1 曾使用 contentful FTS；升级为仅保存 token posting 的 contentless 索引。
            try execute("DROP TABLE IF EXISTS search_fts; CREATE VIRTUAL TABLE search_fts USING fts5(title_terms, body_terms, content='', detail=column, tokenize='unicode61');")
            var rows: [(Int64, String, String)] = []
            try withStatement("SELECT c.id, h.display_title, c.normalized_text FROM search_chunks c JOIN history_items h ON h.id = c.history_id", bindings: []) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    rows.append((sqlite3_column_int64(statement, 0), text(statement, 1), text(statement, 2)))
                }
            }
            for row in rows {
                try executePrepared("INSERT INTO search_fts(rowid, title_terms, body_terms) VALUES (?,?,?)", bindings: [row.0, SearchNGramEncoder.titleTerms(SearchTextNormalizer.normalize(row.1)), SearchNGramEncoder.bodyTerms(row.2)])
            }
        }
        if previousVersion >= 1 && previousVersion < 4 {
            // v4 新增视频循环播放开关；旧记录默认开启。
            try execute("ALTER TABLE history_items ADD COLUMN video_looping INTEGER NOT NULL DEFAULT 1")
        }
        if previousVersion >= 1 && previousVersion < 5 {
            // v5 新增视频安全范围书签（Base64 文本）；沙盒授权仅随进程有效，靠它在重启后恢复访问。
            try execute("ALTER TABLE history_items ADD COLUMN video_bookmark TEXT")
        }
        if previousVersion < 29 {
            // v29 网页地址只索引主机名与路径；重建旧元数据块，避免协议、参数和片段继续命中。
            try reindexWebAddressChunks()
        }
        if previousVersion >= 1 && previousVersion < 6 {
            // v6 只保存扩展命名空间和状态引用，扩展 payload 仍由 ExtensionStateStore 管理。
            try addColumnIfMissing("extension_id", definition: "extension_id TEXT")
            try addColumnIfMissing("extension_state_reference", definition: "extension_state_reference TEXT")
        }
        if previousVersion >= 1 && previousVersion < 7 {
            // v7 导航面板布局归 Core/窗口所有；旧记录采用不会改变箔片 frame 的默认值。
            try addColumnIfMissing("navigator_panel_side", definition: "navigator_panel_side TEXT NOT NULL DEFAULT 'right'")
            try addColumnIfMissing("navigator_panel_visibility", definition: "navigator_panel_visibility TEXT NOT NULL DEFAULT 'onHover'")
            try addColumnIfMissing("navigator_panel_width", definition: "navigator_panel_width REAL NOT NULL DEFAULT 260.0")
        }
        // 即使用户库的 user_version 落后于实际列，也按列是否存在补 file_list，避免 INSERT 引用缺失列。
        try addColumnIfMissing("file_list", definition: "file_list TEXT")
        // v20 箔片改名不再覆盖原始文件名，保存与恢复使用独立标题。
        try addColumnIfMissing("custom_title", definition: "custom_title TEXT")
        try addColumnIfMissing("archive_source", definition: "archive_source TEXT")
        // v11 用户拖入替换的音频封面缓存路径；重开历史时优先使用这份封面。
        try addColumnIfMissing("custom_cover_path", definition: "custom_cover_path TEXT")
        // v12 扩展文档的正文缩放与阅读位置（章节文件名 + 滚动比例）；此前只存扩展状态引用，
        // 章节能恢复但字号/滚动被静默丢弃。
        try addColumnIfMissing("document_zoom", definition: "document_zoom REAL NOT NULL DEFAULT 1.0")
        try addColumnIfMissing("document_reading_positions", definition: "document_reading_positions TEXT")
        try addColumnIfMissing("document_scroll_file", definition: "document_scroll_file TEXT")
        try addColumnIfMissing("document_scroll_fraction", definition: "document_scroll_fraction REAL")
        // v13 无排版文档内容的文字颜色与字体选择；旧记录沿用跟随系统、通道默认字体。
        try addColumnIfMissing("text_color_hex", definition: "text_color_hex TEXT")
        try addColumnIfMissing("search_highlight_hex", definition: "search_highlight_hex TEXT")
        try addColumnIfMissing("document_font", definition: "document_font TEXT NOT NULL DEFAULT 'system'")
        // v14 文档样式面板：字体名（PostScript）、行间距倍数、段落间距倍数；
        // v13 的 document_font 曾存 3 个预设枚举值，已不再写入，读取时忽略。
        try addColumnIfMissing("document_font_name", definition: "document_font_name TEXT")
        try addColumnIfMissing("document_line_spacing", definition: "document_line_spacing REAL")
        try addColumnIfMissing("document_paragraph_spacing", definition: "document_paragraph_spacing REAL")
        try addColumnIfMissing("document_alignment", definition: "document_alignment TEXT")
        // v15 正文字数+哈希指纹：正文未变时跳过搜索分块重建，避免每次保存都重编码整篇文档。
        try addColumnIfMissing("text_fingerprint", definition: "text_fingerprint TEXT")
        // v16 文档样式面板：选中的主题 ID；为空表示自定义或未选中主题。
        try addColumnIfMissing("document_theme_id", definition: "document_theme_id TEXT")
        // v28 每个箔可固定文档亮暗外观；旧记录与新建箔默认跟随系统。
        try addColumnIfMissing("document_appearance", definition: "document_appearance TEXT NOT NULL DEFAULT 'system'")
        // v17 图片派生内容缓存：OCR 文字与主体抠图结果随历史持久化，重开历史时无需重跑 Vision。
        try addColumnIfMissing("image_ocr_text", definition: "image_ocr_text TEXT")
        try addColumnIfMissing("image_has_subject", definition: "image_has_subject INTEGER")
        try addColumnIfMissing("image_subject_path", definition: "image_subject_path TEXT")
        // v18 资料库身份独立保存，不伪造文件路径，也不缓存 MusicKit 曲目队列。
        try addColumnIfMissing("subtitle_associations", definition: "subtitle_associations TEXT")
        try addColumnIfMissing("apple_music_reference", definition: "apple_music_reference TEXT")
        // v22 只读代码预览的行号显示；为空时按显示处理。
        try addColumnIfMissing("show_code_line_numbers", definition: "show_code_line_numbers INTEGER")
        try addColumnIfMissing("read_only_presentation", definition: "read_only_presentation INTEGER NOT NULL DEFAULT 0")
        if previousVersion >= 1 && previousVersion < 9 {
            // v9：旧列表 video_looping=1 是单曲循环开关；迁成顺序循环，使列表能自动续播。
            try execute("""
                UPDATE history_items SET video_looping = 2
                WHERE video_looping = 1 AND file_list IS NOT NULL AND length(file_list) > 0
                """)
        }
        try addColumnIfMissing("history_is_pinned", definition: "history_is_pinned INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing("terminal_configuration", definition: "terminal_configuration TEXT")
        try addColumnIfMissing("terminal_scrollback", definition: "terminal_scrollback TEXT")
        try addColumnIfMissing("terminal_history", definition: "terminal_history TEXT")
        try addColumnIfMissing("media_progress", definition: "media_progress TEXT")
        try execute("""
            CREATE INDEX IF NOT EXISTS idx_history_media_progress
            ON history_items(json_extract(media_progress, '$.key'), last_opened_at DESC)
            WHERE media_progress IS NOT NULL
            """)
        try execute("PRAGMA user_version = \(Self.schemaVersion)")
        // 新库明确不读取旧历史；初始化成功后移除旧键，避免旧路径复活。
        UserDefaults.standard.removeObject(forKey: "historyConfigs")
    }

    private func insertTextChunks(historyID: UUID, title: String, kind: Int, text: String) throws {
        let chunks = TextContentIndexer.chunk(text)
        for (index, chunk) in chunks.enumerated() {
            try insertChunk(historyID: historyID, title: title, kind: kind, ordinal: index, pageNumber: nil, text: chunk)
        }
    }

    private func tableColumns() throws -> Set<String> {
        var names = Set<String>()
        try withStatement("PRAGMA table_info(history_items)", bindings: []) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                names.insert(text(statement, 1))
            }
        }
        return names
    }

    private func addColumnIfMissing(_ name: String, definition: String) throws {
        if try tableColumns().contains(name) { return }
        try execute("ALTER TABLE history_items ADD COLUMN \(definition)")
    }

    private func encodeFileList(_ fileList: FileListState?) -> String? {
        guard let fileList, fileList.isPresentable else { return nil }
        return (try? JSONEncoder().encode(fileList)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func decodeFileList(
        _ json: String?,
        storedDisplayTitle: String? = nil,
        originalFilename: String? = nil
    ) -> FileListState? {
        guard let json, let data = json.data(using: .utf8),
              var list = try? JSONDecoder().decode(FileListState.self, from: data),
              list.isPresentable else { return nil }

        // 分区列表的标题由分区实时推导，不再回填空洞的自动标题。
        if list.title == nil, list.sections.isEmpty {
            let fallback = String(
                format: NSLocalizedString(list.kind.historyTitleFormatKey, comment: ""),
                list.items.count
            )
            let storedTitle = FileListState.normalizedTitle(storedDisplayTitle)
            let originalTitle = FileListState.normalizedTitle(originalFilename)

            // 兼容旧记录：旧版改名可能留在展示标题或原始文件名中。
            if let storedTitle, storedTitle != fallback {
                list.title = storedTitle
            } else if let originalTitle,
                      !list.items.contains(where: { $0.displayName == originalTitle }) {
                list.title = originalTitle
            }
        }
        return list
    }

    private func displayTitle(for config: WindowConfig, kind: HistoryContentKind) -> String {
        // 列表标题与历史菜单保持同一来源；无标题时随数量变化重算回退标题。
        if let fileList = config.fileList, fileList.isPresentable {
            return fileList.historyDisplayTitle
        }
        if let title = FileListState.normalizedTitle(config.customTitle) { return title }
        // 普通笔记的原始文件名字段承载用户自定义标题；其他类型继续沿用既有展示规则。
        if kind == .note, let title = config.originalImageName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return config.historyMenuDisplayName
    }

    private func insertChunk(historyID: UUID, title: String, kind: Int, ordinal: Int, pageNumber: Int?, text original: String) throws {
        let normalized = SearchTextNormalizer.normalize(original)
        try executePrepared("INSERT INTO search_chunks(history_id, chunk_kind, ordinal, page_number, original_text, normalized_text) VALUES (?,?,?,?,?,?)", bindings: [historyID.uuidString, kind, ordinal, pageNumber, original, normalized])
        let rowID = sqlite3_last_insert_rowid(connection)
        try executePrepared("INSERT INTO search_fts(rowid, title_terms, body_terms) VALUES (?,?,?)", bindings: [rowID, SearchNGramEncoder.titleTerms(SearchTextNormalizer.normalize(title)), SearchNGramEncoder.bodyTerms(normalized)])
    }

    private func deleteChunks(historyID: UUID, kinds: [Int]?) throws {
        var sql = """
            SELECT c.id, h.display_title, c.normalized_text
            FROM search_chunks c JOIN history_items h ON h.id = c.history_id
            WHERE c.history_id = ?
            """
        var bindings: [Any?] = [historyID.uuidString]
        if let kinds, !kinds.isEmpty {
            sql += " AND c.chunk_kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))"
            bindings.append(contentsOf: kinds)
        }
        var rows: [(Int64, String, String)] = []
        try withStatement(sql, bindings: bindings) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append((sqlite3_column_int64(statement, 0), text(statement, 1), text(statement, 2)))
            }
        }
        for row in rows {
            try executePrepared(
                "INSERT INTO search_fts(search_fts, rowid, title_terms, body_terms) VALUES('delete',?,?,?)",
                bindings: [row.0, SearchNGramEncoder.titleTerms(SearchTextNormalizer.normalize(row.1)), SearchNGramEncoder.bodyTerms(row.2)]
            )
        }
        var deleteSQL = "DELETE FROM search_chunks WHERE history_id = ?"
        if let kinds, !kinds.isEmpty { deleteSQL += " AND chunk_kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))" }
        try executePrepared(deleteSQL, bindings: bindings)
    }

    private func deleteThumbnailFile(for id: UUID) {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil", isDirectory: true)
        let thumbnailURL = root.appendingPathComponent("Thumbnails").appendingPathComponent("\(id.uuidString).heic")
        try? FileManager.default.removeItem(at: thumbnailURL)
    }

    private func deleteItem(id: UUID) throws {
        try deleteChunks(historyID: id, kinds: nil)
        // 派生主体抠图缓存随历史一起删除，避免遗留孤立文件。
        deleteSubjectCacheFile(for: id)
        try executePrepared("DELETE FROM history_items WHERE id = ?", bindings: [id.uuidString])
        deleteThumbnailFile(for: id)
    }

    /// 删除某条历史对应的 `cached_subject_<id>.png`；文件不存在时静默跳过。
    private func deleteSubjectCacheFile(for id: UUID) {
        var path: String?
        try? withStatement(
            "SELECT image_subject_path FROM history_items WHERE id = ?",
            bindings: [id.uuidString]
        ) { statement in
            if sqlite3_step(statement) == SQLITE_ROW {
                path = optionalText(statement, 0)
            }
        }
        guard let path else { return }
        // 仅删除应用自己管理的派生缓存，绝不触碰其它文件。
        let url = URL(fileURLWithPath: path)
        guard AppState.isManagedCacheURL(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func updateIndexStatus(id: UUID, status: Int, error: String?) throws {
        try executePrepared("UPDATE history_items SET index_status = ?, index_version = ?, index_error = ? WHERE id = ?", bindings: [status, 1, error.map { String($0.prefix(500)) }, id.uuidString])
    }

    private struct StoredItem {
        let id: UUID
        let displayTitle: String
        let createdAt: Date
        let textFingerprint: String?
        let indexStatus: Int
    }

    private func fetchItem(id: UUID) throws -> StoredItem? {
        var result: StoredItem?
        try withStatement("SELECT display_title, created_at, text_fingerprint, index_status FROM history_items WHERE id = ?", bindings: [id.uuidString]) { statement in
            if sqlite3_step(statement) == SQLITE_ROW {
                result = StoredItem(
                    id: id,
                    displayTitle: text(statement, 0),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                    textFingerprint: optionalText(statement, 2),
                    indexStatus: Int(sqlite3_column_int(statement, 3))
                )
            }
        }
        return result
    }

    private func findWebDuplicate(inputURL: String, actualURL: String, excluding id: UUID) throws -> WindowConfig? {
        try queryConfigs("""
            SELECT * FROM history_items WHERE id != ? AND history_is_pinned = 0 AND web_url IS NOT NULL AND
            (web_url IN (?, ?) OR COALESCE(actual_web_url, web_url) IN (?, ?))
            ORDER BY created_at ASC LIMIT 1
            """, bindings: [id.uuidString, inputURL, actualURL, inputURL, actualURL]).first
    }

    private func findSourceDuplicate(fingerprint: String, isArchive: Bool, excluding id: UUID) throws -> WindowConfig? {
        try queryConfigs(
            "SELECT * FROM history_items WHERE id != ? AND history_is_pinned = 0 AND source_fingerprint = ? AND (content_kind = ?) = ? ORDER BY created_at ASC LIMIT 1",
            bindings: [id.uuidString, fingerprint, HistoryContentKind.archive.rawValue, isArchive ? 1 : 0]
        ).first
    }

    private func queryUUIDs(_ sql: String) throws -> [UUID] {
        var result: [UUID] = []
        try withStatement(sql, bindings: []) { statement in
            while sqlite3_step(statement) == SQLITE_ROW, let id = UUID(uuidString: text(statement, 0)) { result.append(id) }
        }
        return result
    }

    private func queryConfigs(_ sql: String, bindings: [Any?]) throws -> [WindowConfig] {
        var result: [WindowConfig] = []
        try withStatement(sql, bindings: bindings) { statement in
            let columns = columnMap(statement)
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = UUID(uuidString: text(statement, columns["id"]!)) else { continue }
                let kind = HistoryContentKind(rawValue: Int(sqlite3_column_int(statement, columns["content_kind"]!))) ?? .note
                result.append(WindowConfig(
                    id: id,
                    imagePath: optionalText(statement, columns["image_path"]!),
                    isCamera: kind == .camera,
                    webURLString: optionalText(statement, columns["web_url"]!),
                    actualWebURLString: optionalText(statement, columns["actual_web_url"]!),
                    originalImageName: optionalText(statement, columns["original_filename"]!),
                    imageSource: optionalText(statement, columns["image_source"]!).flatMap(ImageSource.init(rawValue:)),
                    text: text(statement, columns["inline_text"]!),
                    isPinned: sqlite3_column_int(statement, columns["is_pinned"]!) != 0,
                    historyIsPinned: sqlite3_column_int(statement, columns["history_is_pinned"]!) != 0,
                    opacity: sqlite3_column_double(statement, columns["opacity"]!),
                    windowFrame: optionalText(statement, columns["window_frame"]!),
                    showBorder: sqlite3_column_int(statement, columns["show_border"]!) != 0,
                    imageScale: sqlite3_column_double(statement, columns["image_scale"]!),
                    textFontSize: sqlite3_column_double(statement, columns["text_font_size"]!),
                    isMarkdownPreview: sqlite3_column_int(statement, columns["is_markdown_preview"]!) != 0,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, columns["created_at"]!)),
                    svgColor: optionalText(statement, columns["svg_color"]!),
                    backgroundColorHex: optionalText(statement, columns["background_color_hex"]!),
                    textColorHex: columns["text_color_hex"].flatMap { optionalText(statement, $0) },
                    searchHighlightHex: columns["search_highlight_hex"].flatMap { optionalText(statement, $0) },
                    documentFontName: columns["document_font_name"].flatMap { optionalText(statement, $0) },
                    documentLineSpacing: columns["document_line_spacing"].flatMap { optionalReal(statement, $0) },
                    documentParagraphSpacing: columns["document_paragraph_spacing"].flatMap { optionalReal(statement, $0) },
                    documentAlignment: columns["document_alignment"].flatMap { optionalText(statement, $0) },
                    documentThemeId: columns["document_theme_id"].flatMap { optionalText(statement, $0) },
                    documentAppearance: columns["document_appearance"].flatMap { optionalText(statement, $0) }
                        .flatMap(DocumentAppearanceMode.init(rawValue:)) ?? .system,
                    textPath: optionalText(statement, columns["text_path"]!),
                    contentKind: kind,
                    sourceFingerprint: optionalText(statement, columns["source_fingerprint"]!),
                    storedDisplayTitle: text(statement, columns["display_title"]!),
                    customTitle: optionalText(statement, columns["custom_title"]!),
                    thumbnailPath: optionalText(statement, columns["thumbnail_path"]!),
                    imageOCRText: columns["image_ocr_text"].flatMap { optionalText(statement, $0) },
                    imageHasSubject: columns["image_has_subject"].flatMap { optionalBool(statement, $0) },
                    imageSubjectPath: columns["image_subject_path"].flatMap { optionalText(statement, $0) },
                    documentZoom: sqlite3_column_double(statement, columns["document_zoom"]!),
                    mediaPlaybackMode: MediaPlaybackMode(sqliteValue: Int(sqlite3_column_int(statement, columns["video_looping"]!))),
                    subtitleAssociations: columns["subtitle_associations"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode([String: SubtitleAssociation].self, from: Data($0.utf8))
                    },
                    videoBookmark: optionalText(statement, columns["video_bookmark"]!).flatMap { Data(base64Encoded: $0) },
                    customCoverPath: columns["custom_cover_path"].flatMap { optionalText(statement, $0) },
                    extensionID: optionalText(statement, columns["extension_id"]!),
                    extensionStateReference: optionalText(statement, columns["extension_state_reference"]!),
                    navigatorPanelSide: optionalText(statement, columns["navigator_panel_side"]!)
                        .flatMap(NavigatorPanelSide.init(rawValue:)) ?? .right,
                    navigatorPanelVisibilityMode: optionalText(statement, columns["navigator_panel_visibility"]!)
                        .flatMap(NavigatorPanelVisibilityMode.init(rawValue:)) ?? .onHover,
                    navigatorPanelWidth: NavigatorPanelMetrics.clampWidth(
                        sqlite3_column_double(statement, columns["navigator_panel_width"]!)
                    ),
                    fileList: columns["file_list"].flatMap {
                        decodeFileList(
                            optionalText(statement, $0),
                            storedDisplayTitle: text(statement, columns["display_title"]!),
                            originalFilename: optionalText(statement, columns["original_filename"]!)
                        )
                    },
                    mediaProgress: columns["media_progress"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode(MediaProgress.self, from: Data($0.utf8))
                    },
                    documentReadingPositions: columns["document_reading_positions"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode([String: DocumentReadingPosition].self, from: Data($0.utf8))
                    },
                    documentScrollFile: columns["document_scroll_file"].flatMap { optionalText(statement, $0) },
                    documentScrollFraction: columns["document_scroll_fraction"].map {
                        sqlite3_column_type(statement, $0) == SQLITE_NULL
                            ? nil
                            : sqlite3_column_double(statement, $0)
                    } ?? nil,
                    appleMusicReference: columns["apple_music_reference"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode(AppleMusicReference.self, from: Data($0.utf8))
                    },
                    archiveSource: columns["archive_source"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode(ArchiveSource.self, from: Data($0.utf8))
                    },
                    showCodeLineNumbers: columns["show_code_line_numbers"].flatMap { optionalBool(statement, $0) },
                    readOnlyPresentation: columns["read_only_presentation"].flatMap { optionalBool(statement, $0) } ?? false,
                    terminalConfiguration: columns["terminal_configuration"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode(TerminalLaunchConfiguration.self, from: Data($0.utf8))
                    },
                    terminalScrollback: columns["terminal_scrollback"].flatMap { optionalText(statement, $0) },
                    terminalHistory: columns["terminal_history"].flatMap { optionalText(statement, $0) }.flatMap {
                        try? JSONDecoder().decode([TerminalHistoryRecord].self, from: Data($0.utf8))
                    }
                ))
            }
        }
        return result
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try work(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func execute(_ sql: String) throws {
        guard let connection else { throw HistoryDatabaseError.open("connection closed") }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(connection, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(connection))
            sqlite3_free(message)
            throw HistoryDatabaseError.execute(detail)
        }
    }

    private func scalarInt(_ sql: String) throws -> Int {
        var value = 0
        try withStatement(sql, bindings: []) { statement in
            if sqlite3_step(statement) == SQLITE_ROW { value = Int(sqlite3_column_int(statement, 0)) }
        }
        return value
    }

    private func executePrepared(_ sql: String, bindings: [Any?]) throws {
        try withStatement(sql, bindings: bindings) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw HistoryDatabaseError.execute(errorMessage) }
        }
    }

    private func withStatement(_ sql: String, bindings: [Any?], body: (OpaquePointer) throws -> Void) throws {
        guard let connection else { throw HistoryDatabaseError.open("connection closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw HistoryDatabaseError.prepare(errorMessage) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in bindings.enumerated() { try bind(value, to: statement, index: Int32(offset + 1)) }
        try body(statement)
    }

    private func bind(_ value: Any?, to statement: OpaquePointer, index: Int32) throws {
        let result: Int32
        switch value {
        case nil: result = sqlite3_bind_null(statement, index)
        case let value as String: result = sqlite3_bind_text(statement, index, value, -1, Self.transient)
        case let value as Int: result = sqlite3_bind_int64(statement, index, Int64(value))
        case let value as Int64: result = sqlite3_bind_int64(statement, index, value)
        case let value as Double: result = sqlite3_bind_double(statement, index, value)
        case let value as Bool: result = sqlite3_bind_int(statement, index, value ? 1 : 0)
        default: throw HistoryDatabaseError.bind("unsupported value")
        }
        guard result == SQLITE_OK else { throw HistoryDatabaseError.bind(errorMessage) }
    }

    private var errorMessage: String { connection.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown" }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func text(_ statement: OpaquePointer, _ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
    private func optionalText(_ statement: OpaquePointer, _ column: Int32) -> String? { sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : text(statement, column) }

    /// 可空 REAL 列：NULL 表示用户没有自选该样式，保留为 nil 而不是 0。
    private func optionalReal(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
    }

    /// 可空布尔列：NULL 表示尚未分析，保留为 nil 而不是 false。
    private func optionalBool(_ statement: OpaquePointer, _ column: Int32) -> Bool? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int(statement, column) != 0
    }
    private func columnMap(_ statement: OpaquePointer) -> [String: Int32] {
        Dictionary(uniqueKeysWithValues: (0..<sqlite3_column_count(statement)).map { (String(cString: sqlite3_column_name(statement, $0)), $0) })
    }
}
