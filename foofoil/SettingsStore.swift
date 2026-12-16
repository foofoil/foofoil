//
//  SettingsStore.swift
//  foofoil
//
//  Created by tolg on 2026/7/6.
//

import Foundation

nonisolated public enum ImageSource: String, Codable, Sendable {
    case clipboard
}

/// 音视频播放模式：顺序播放、顺序循环、随机播放、单曲循环。
public nonisolated enum MediaPlaybackMode: String, Codable, CaseIterable, Sendable {
    case sequential
    case sequentialLoop
    case shuffle
    case singleLoop

    /// 控制条按钮按此顺序切换。
    var cycled: MediaPlaybackMode {
        switch self {
        case .sequential: .sequentialLoop
        case .sequentialLoop: .shuffle
        case .shuffle: .singleLoop
        case .singleLoop: .sequential
        }
    }

    var symbolName: String {
        switch self {
        case .sequential: "repeat.badge.xmark"
        case .sequentialLoop: "repeat"
        case .shuffle: "shuffle"
        case .singleLoop: "repeat.1"
        }
    }

    var localizationKey: String {
        switch self {
        case .sequential: "Sequential Playback"
        case .sequentialLoop: "Sequential Loop"
        case .shuffle: "Shuffle Playback"
        case .singleLoop: "Repeat One"
        }
    }

    /// SQLite `video_looping`：0 顺序、1 单曲循环（旧 true）、2 顺序循环、3 随机。
    var sqliteValue: Int {
        switch self {
        case .sequential: 0
        case .singleLoop: 1
        case .sequentialLoop: 2
        case .shuffle: 3
        }
    }

    init(sqliteValue: Int) {
        switch sqliteValue {
        case 0: self = .sequential
        case 2: self = .sequentialLoop
        case 3: self = .shuffle
        default: self = .singleLoop
        }
    }

    /// 旧布尔开关：关=顺序播放；开时单文件为单曲循环，列表为顺序循环以便续播。
    static func fromLegacyLooping(_ looping: Bool, hasPresentableFileList: Bool) -> MediaPlaybackMode {
        if !looping { return .sequential }
        return hasPresentableFileList ? .sequentialLoop : .singleLoop
    }

    func shouldLoopCurrentItem(hasPresentableFileList: Bool) -> Bool {
        switch self {
        case .singleLoop:
            true
        case .sequential:
            false
        case .sequentialLoop, .shuffle:
            !hasPresentableFileList
        }
    }
}

/// 音视频控制条的鼠标静止自动隐藏时间；全局偏好统一钳制，避免异常值造成永久驻留。
public nonisolated enum MediaPlaybackControlsAutoHide {
    public static let defaultInterval: TimeInterval = 2
    public static let minInterval: TimeInterval = 1
    public static let maxInterval: TimeInterval = 10

    public static func clampInterval(_ value: TimeInterval) -> TimeInterval {
        min(max(value, minInterval), maxInterval)
    }
}

/// 音视频左右方向键快退/快进步长；全局偏好统一钳制，避免异常值造成过大跳转。
public nonisolated enum MediaSeekStep {
    public static let defaultInterval: TimeInterval = 5
    public static let minInterval: TimeInterval = 1
    public static let maxInterval: TimeInterval = 60

    public static func clampInterval(_ value: TimeInterval) -> TimeInterval {
        min(max(value, minInterval), maxInterval)
    }
}

/// 应用启动时的窗口行为：打开空白箔片、恢复上次打开的箔片、不打开窗口。
public nonisolated enum StartupBehavior: String, Codable, CaseIterable, Sendable {
    case newWindow
    case restoreWindows
    case nothing

    public var localizationKey: String {
        switch self {
        case .newWindow: "Startup Behavior New Window"
        case .restoreWindows: "Startup Behavior Restore Windows"
        case .nothing: "Startup Behavior Nothing"
        }
    }
}

nonisolated public struct WindowConfig: Codable, Identifiable, Sendable {
    public let id: UUID
    public var imagePath: String?
    public var isCamera: Bool
    public var webURLString: String?
    public var actualWebURLString: String?
    public var originalImageName: String?
    public var imageSource: ImageSource?
    public var text: String
    public var isPinned: Bool
    /// 历史记录的保留标记，与窗口置顶互不影响。
    public var historyIsPinned: Bool = false
    public var opacity: Double
    public var windowFrame: String?
    public var showBorder: Bool
    /// 文件的只读展示策略，不包含 Agent 控制身份或凭证。
    public var readOnlyPresentation: Bool
    public var imageScale: Double
    public var textFontSize: Double
    public var isMarkdownPreview: Bool
    public var createdAt: Date?
    public var svgColor: String?
    /// 用户选择的窗体与 PDF 共用背景色；为空时使用各自的系统默认背景。
    public var backgroundColorHex: String?
    /// 无排版文档内容的文字颜色；为空时文字跟随系统外观。
    public var searchHighlightHex: String?
    public var textColorHex: String?
    /// 无排版文档内容的字体（PostScript 名）；为空时沿用通道默认字体。
    public var documentFontName: String?
    /// 无排版文档内容的行间距倍数；为空时沿用通道默认行高。
    public var documentLineSpacing: Double?
    /// 无排版文档内容的段落间距（相对字号的倍数）；为空时沿用通道默认段距。
    public var documentParagraphSpacing: Double?
    public var documentAlignment: String?
    /// 文档样式选中的主题 ID；为空表示自定义或未选中主题。
    public var documentThemeId: String?
    /// 当前箔的文档外观偏好；默认跟随系统。
    public var documentAppearance: DocumentAppearanceMode
    public var textPath: String?
    /// SQLite 历史记录保存的真实内容类型；旧 DTO 解码时允许为空并按来源推断。
    public var contentKind: HistoryContentKind?
    /// 本地导入内容的稳定来源标识，用于避免重复打开同一文件时产生多条历史。
    public var sourceFingerprint: String?
    /// 仓库读取时携带的展示标题，不作为窗口内容来源。
    public var storedDisplayTitle: String?
    /// 用户自定义的箔片标题，与原始文件名及内容类型独立。
    public var customTitle: String?
    /// 预先生成并单独存储的 HEIC 缩略图路径，仅用作历史列表展示，不作为窗口内容来源。
    public var thumbnailPath: String?
    /// 图片箔的派生内容缓存，随历史持久化，重开历史时无需重跑 Vision：
    /// OCR 文字（nil 表示尚未分析，空串表示已分析且无字）与主体抠图缓存路径。
    public var imageOCRText: String?
    /// Vision 是否在该图片中检测到可分离主体；nil 表示尚未分析。
    public var imageHasSubject: Bool?
    /// 主体抠图 PNG 的应用缓存路径；仅当 `imageHasSubject == true` 时存在。
    public var imageSubjectPath: String?
    public var webZoom: Double
    /// 扩展 document 会话的正文缩放；仅文字生效。
    public var documentZoom: Double
    /// 视频/音频播放模式；仅媒体模式生效，默认顺序循环。
    public var mediaPlaybackMode: MediaPlaybackMode
    /// 旧字段：仅表示是否单曲循环，随 `mediaPlaybackMode` 写入以兼容旧解码。
    public var isVideoLooping: Bool
    /// 外部原文件的普通书签（保留原字段名）；图片、文本、网页与媒体共用，用于定位移动后的文件。
    public var subtitleAssociations: [String: SubtitleAssociation]?
    public var videoBookmark: Data?
    /// 用户拖入替换的音频封面缓存路径；重开历史时优先使用这份封面。
    public var customCoverPath: String?
    /// 扩展状态仅保存 namespace 与引用；实际 payload 由 ExtensionStateStore 原子管理。
    public var extensionID: String?
    public var extensionStateReference: String?
    /// 导航面板属于窗口呈现状态，不进入扩展私有 payload。
    public var navigatorPanelSide: NavigatorPanelSide
    public var navigatorPanelVisibilityMode: NavigatorPanelVisibilityMode
    public var navigatorPanelWidth: Double
    /// 内置同类型文件列表；缺省或条目少于 2 时按单文件历史展示。
    public var mediaProgress: MediaProgress?
    public var fileList: FileListState?
    /// 扩展文档最后阅读的章节文件名（如 chapter-0003.html）与滚动比例，成对保存；
    /// 重开历史时据此恢复阅读位置。文件名跨会话稳定，目录路径随会话临时目录变化。
    public var documentReadingPositions: [String: DocumentReadingPosition]?
    public var documentScrollFile: String?
    public var documentScrollFraction: Double?
    public var appleMusicReference: AppleMusicReference?
    var archiveSource: ArchiveSource?
    /// 只读代码预览是否显示行号；为空时按显示处理。
    public var showCodeLineNumbers: Bool?
    public var terminalConfiguration: TerminalLaunchConfiguration?
    /// 旧版只读输出，用于首次恢复为无时间的会话条目。
    public var terminalScrollback: String?
    public var terminalHistory: [TerminalHistoryRecord]?


    public init(
        id: UUID,
        imagePath: String? = nil,
        isCamera: Bool = false,
        webURLString: String? = nil,
        actualWebURLString: String? = nil,
        originalImageName: String? = nil,
        imageSource: ImageSource? = nil,
        text: String = "",
        isPinned: Bool = false,
        historyIsPinned: Bool = false,
        opacity: Double = 1.0,
        windowFrame: String? = nil,
        showBorder: Bool = true,
        imageScale: Double = 1.0,
        textFontSize: Double = 16.0,
        isMarkdownPreview: Bool = false,
        createdAt: Date? = nil,
        svgColor: String? = nil,
        backgroundColorHex: String? = nil,
        textColorHex: String? = nil,
        searchHighlightHex: String? = nil,
        documentFontName: String? = nil,
        documentLineSpacing: Double? = nil,
        documentParagraphSpacing: Double? = nil,
        documentAlignment: String? = nil,
        documentThemeId: String? = nil,
        documentAppearance: DocumentAppearanceMode = .system,
        textPath: String? = nil,
        contentKind: HistoryContentKind? = nil,
        sourceFingerprint: String? = nil,
        storedDisplayTitle: String? = nil,
        customTitle: String? = nil,
        thumbnailPath: String? = nil,
        imageOCRText: String? = nil,
        imageHasSubject: Bool? = nil,
        imageSubjectPath: String? = nil,
        webZoom: Double = 1.0,
        documentZoom: Double = 1.0,
        mediaPlaybackMode: MediaPlaybackMode = .sequentialLoop,
        isVideoLooping: Bool? = nil,
        subtitleAssociations: [String: SubtitleAssociation]? = nil,
        videoBookmark: Data? = nil,
        customCoverPath: String? = nil,
        extensionID: String? = nil,
        extensionStateReference: String? = nil,
        navigatorPanelSide: NavigatorPanelSide = .left,
        navigatorPanelVisibilityMode: NavigatorPanelVisibilityMode = .onHover,
        navigatorPanelWidth: Double = 260.0,
        fileList: FileListState? = nil,
        mediaProgress: MediaProgress? = nil,
        documentReadingPositions: [String: DocumentReadingPosition]? = nil,
        documentScrollFile: String? = nil,
        documentScrollFraction: Double? = nil,
        appleMusicReference: AppleMusicReference? = nil,
        archiveSource: ArchiveSource? = nil,
        showCodeLineNumbers: Bool? = nil,
        readOnlyPresentation: Bool = false,
        terminalConfiguration: TerminalLaunchConfiguration? = nil,
        terminalScrollback: String? = nil,
        terminalHistory: [TerminalHistoryRecord]? = nil
    ) {
        self.id = id
        self.imagePath = imagePath
        self.isCamera = isCamera
        self.webURLString = webURLString
        self.actualWebURLString = actualWebURLString
        self.originalImageName = originalImageName
        self.imageSource = imageSource
        self.text = text
        self.isPinned = isPinned
        self.historyIsPinned = historyIsPinned
        self.opacity = opacity
        self.windowFrame = windowFrame
        self.showBorder = showBorder
        self.imageScale = imageScale
        self.textFontSize = textFontSize
        self.isMarkdownPreview = isMarkdownPreview
        self.createdAt = createdAt ?? Date()
        self.svgColor = svgColor
        self.backgroundColorHex = backgroundColorHex
        self.textColorHex = textColorHex
        self.searchHighlightHex = searchHighlightHex
        self.documentFontName = documentFontName
        self.documentLineSpacing = documentLineSpacing
        self.documentParagraphSpacing = documentParagraphSpacing
        self.documentAlignment = documentAlignment
        self.documentThemeId = documentThemeId
        self.documentAppearance = documentAppearance
        self.textPath = textPath
        self.contentKind = contentKind
        self.sourceFingerprint = sourceFingerprint
        self.storedDisplayTitle = storedDisplayTitle
        self.customTitle = FileListState.normalizedTitle(customTitle)
        self.thumbnailPath = thumbnailPath
        self.imageOCRText = imageOCRText
        self.imageHasSubject = imageHasSubject
        self.imageSubjectPath = imageSubjectPath
        self.webZoom = webZoom
        self.documentZoom = documentZoom
        self.mediaPlaybackMode = mediaPlaybackMode
        self.isVideoLooping = isVideoLooping ?? (mediaPlaybackMode == .singleLoop)
        self.subtitleAssociations = subtitleAssociations
        self.videoBookmark = videoBookmark
        self.customCoverPath = customCoverPath
        self.extensionID = extensionID
        self.extensionStateReference = extensionStateReference
        self.navigatorPanelSide = navigatorPanelSide
        self.navigatorPanelVisibilityMode = navigatorPanelVisibilityMode
        self.navigatorPanelWidth = navigatorPanelWidth
        self.fileList = fileList?.isPresentable == true ? fileList : nil
        self.mediaProgress = mediaProgress
        self.documentReadingPositions = documentReadingPositions
        self.documentScrollFile = documentScrollFile
        self.documentScrollFraction = documentScrollFraction
        self.appleMusicReference = appleMusicReference
        self.archiveSource = archiveSource
        self.showCodeLineNumbers = showCodeLineNumbers
        self.readOnlyPresentation = readOnlyPresentation
        self.terminalConfiguration = terminalConfiguration
        self.terminalScrollback = terminalScrollback
        self.terminalHistory = terminalHistory
    }

    private enum CodingKeys: String, CodingKey {
        case terminalConfiguration, terminalScrollback, terminalHistory
        case mediaProgress, documentReadingPositions, historyIsPinned, isCamera, id, imagePath, webURLString, actualWebURLString, originalImageName, imageSource, text, isPinned, opacity, windowFrame, showBorder, imageScale, textFontSize, isMarkdownPreview, createdAt, svgColor, backgroundColorHex, textColorHex, searchHighlightHex, documentFontName, documentLineSpacing, documentParagraphSpacing, documentAlignment, documentThemeId, documentAppearance, textPath, contentKind, sourceFingerprint, storedDisplayTitle, customTitle, thumbnailPath, imageOCRText, imageHasSubject, imageSubjectPath, webZoom, documentZoom, mediaPlaybackMode, isVideoLooping, subtitleAssociations, videoBookmark, customCoverPath, extensionID, extensionStateReference, navigatorPanelSide, navigatorPanelVisibilityMode, navigatorPanelWidth, fileList, documentScrollFile, documentScrollFraction, appleMusicReference, archiveSource, showCodeLineNumbers, readOnlyPresentation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        imagePath = try container.decodeIfPresent(String.self, forKey: .imagePath)
        isCamera = try container.decodeIfPresent(Bool.self, forKey: .isCamera) ?? false
        webURLString = try container.decodeIfPresent(String.self, forKey: .webURLString)
        actualWebURLString = try container.decodeIfPresent(String.self, forKey: .actualWebURLString)
        originalImageName = try container.decodeIfPresent(String.self, forKey: .originalImageName)
        imageSource = try container.decodeIfPresent(ImageSource.self, forKey: .imageSource)
        text = try container.decode(String.self, forKey: .text)
        historyIsPinned = try container.decodeIfPresent(Bool.self, forKey: .historyIsPinned) ?? false
        isPinned = try container.decode(Bool.self, forKey: .isPinned)
        opacity = try container.decode(Double.self, forKey: .opacity)
        windowFrame = try container.decodeIfPresent(String.self, forKey: .windowFrame)
        readOnlyPresentation = try container.decodeIfPresent(Bool.self, forKey: .readOnlyPresentation) ?? false
        showBorder = try container.decodeIfPresent(Bool.self, forKey: .showBorder) ?? true
        imageScale = try container.decodeIfPresent(Double.self, forKey: .imageScale) ?? 1.0
        textFontSize = try container.decodeIfPresent(Double.self, forKey: .textFontSize) ?? 16.0
        isMarkdownPreview = try container.decodeIfPresent(Bool.self, forKey: .isMarkdownPreview) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        svgColor = try container.decodeIfPresent(String.self, forKey: .svgColor)
        backgroundColorHex = try container.decodeIfPresent(String.self, forKey: .backgroundColorHex)
        textColorHex = try container.decodeIfPresent(String.self, forKey: .textColorHex)
        searchHighlightHex = try container.decodeIfPresent(String.self, forKey: .searchHighlightHex)
        documentFontName = try container.decodeIfPresent(String.self, forKey: .documentFontName)
        documentLineSpacing = try container.decodeIfPresent(Double.self, forKey: .documentLineSpacing)
        documentParagraphSpacing = try container.decodeIfPresent(Double.self, forKey: .documentParagraphSpacing)
        documentAlignment = try container.decodeIfPresent(String.self, forKey: .documentAlignment)
        documentThemeId = try container.decodeIfPresent(String.self, forKey: .documentThemeId)
        documentAppearance = try container.decodeIfPresent(DocumentAppearanceMode.self, forKey: .documentAppearance) ?? .system
        textPath = try container.decodeIfPresent(String.self, forKey: .textPath)
        contentKind = try container.decodeIfPresent(HistoryContentKind.self, forKey: .contentKind)
        sourceFingerprint = try container.decodeIfPresent(String.self, forKey: .sourceFingerprint)
        storedDisplayTitle = try container.decodeIfPresent(String.self, forKey: .storedDisplayTitle)
        customTitle = try container.decodeIfPresent(String.self, forKey: .customTitle)
        thumbnailPath = try container.decodeIfPresent(String.self, forKey: .thumbnailPath)
        imageOCRText = try container.decodeIfPresent(String.self, forKey: .imageOCRText)
        imageHasSubject = try container.decodeIfPresent(Bool.self, forKey: .imageHasSubject)
        imageSubjectPath = try container.decodeIfPresent(String.self, forKey: .imageSubjectPath)
        webZoom = try container.decodeIfPresent(Double.self, forKey: .webZoom) ?? 1.0
        documentZoom = try container.decodeIfPresent(Double.self, forKey: .documentZoom) ?? 1.0
        subtitleAssociations = try container.decodeIfPresent([String: SubtitleAssociation].self, forKey: .subtitleAssociations)
        videoBookmark = try container.decodeIfPresent(Data.self, forKey: .videoBookmark)
        customCoverPath = try container.decodeIfPresent(String.self, forKey: .customCoverPath)
        extensionID = try container.decodeIfPresent(String.self, forKey: .extensionID)
        extensionStateReference = try container.decodeIfPresent(String.self, forKey: .extensionStateReference)
        navigatorPanelSide = try container.decodeIfPresent(NavigatorPanelSide.self, forKey: .navigatorPanelSide) ?? .right
        navigatorPanelVisibilityMode = try container.decodeIfPresent(
            NavigatorPanelVisibilityMode.self,
            forKey: .navigatorPanelVisibilityMode
        ) ?? .onHover
        navigatorPanelWidth = NavigatorPanelMetrics.clampWidth(
            try container.decodeIfPresent(Double.self, forKey: .navigatorPanelWidth) ?? NavigatorPanelMetrics.defaultWidth
        )
        let decodedList = try container.decodeIfPresent(FileListState.self, forKey: .fileList)
        fileList = decodedList?.isPresentable == true ? decodedList : nil
        mediaProgress = try container.decodeIfPresent(MediaProgress.self, forKey: .mediaProgress)
        documentReadingPositions = try container.decodeIfPresent([String: DocumentReadingPosition].self, forKey: .documentReadingPositions)
        documentScrollFile = try container.decodeIfPresent(String.self, forKey: .documentScrollFile)
        documentScrollFraction = try container.decodeIfPresent(Double.self, forKey: .documentScrollFraction)
        appleMusicReference = try container.decodeIfPresent(AppleMusicReference.self, forKey: .appleMusicReference)
        archiveSource = try container.decodeIfPresent(ArchiveSource.self, forKey: .archiveSource)
        terminalConfiguration = try container.decodeIfPresent(TerminalLaunchConfiguration.self, forKey: .terminalConfiguration)
        terminalScrollback = try container.decodeIfPresent(String.self, forKey: .terminalScrollback)
        terminalHistory = try container.decodeIfPresent([TerminalHistoryRecord].self, forKey: .terminalHistory)
        showCodeLineNumbers = try container.decodeIfPresent(Bool.self, forKey: .showCodeLineNumbers)
        if let mode = try container.decodeIfPresent(MediaPlaybackMode.self, forKey: .mediaPlaybackMode) {
            mediaPlaybackMode = mode
        } else {
            // 旧数据只有布尔循环开关；缺省视为开启。列表开启时迁到顺序循环以自动续播。
            let looping = try container.decodeIfPresent(Bool.self, forKey: .isVideoLooping) ?? true
            mediaPlaybackMode = MediaPlaybackMode.fromLegacyLooping(
                looping,
                hasPresentableFileList: fileList != nil
            )
        }
        isVideoLooping = mediaPlaybackMode == .singleLoop
    }

    /// 是否为 Markdown 文档：需处于预览模式，且来源或原始名称带 Markdown 后缀。
    private var isMarkdownDocument: Bool {
        guard isMarkdownPreview else { return false }
        let name = (originalImageName ?? textPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "").lowercased()
        return name.hasSuffix(".md") || name.hasSuffix(".markdown")
    }

    /// 本地混合集合复用包浏览状态，历史仍使用文件夹图标。
    public var isFolderCollection: Bool { archiveSource?.localFiles != nil }

    public var historyMenuSymbolName: String {
        if let mode = archiveSource?.historyMediaMode { return mode.folderHistorySymbol }
        if isFolderCollection { return "folder" }
        if terminalConfiguration != nil { return "terminal" }
        if appleMusicReference != nil { return AppleMusicReference.symbolName }
        if let fileList, fileList.isPresentable {
            return fileList.kind.historySymbolName
        }
        if let contentKind { return contentKind.symbolName }
        if isCamera { return "web.camera.fill" }
        if self.webURLString != nil {
            return "globe"
        } else if self.imagePath != nil {
            if self.originalImageName?.lowercased().hasSuffix(".pdf") == true {
                return "text.document"
            }
            return "photo"
        } else if self.originalImageName?.lowercased().hasSuffix(".csv") == true {
            return "tablecells"
        } else {
            return isMarkdownDocument ? "arrow.down.document" : "note.text"
        }
    }

    /// Markdown 历史标题：来源文件有文件名时优先用文件名；无来源的粘贴文档才从正文推导。
    private var markdownHistoryDisplayName: String {
        // 剪贴板与未命名 Markdown 的 “Untitled Markdown.md” 是托管缓存占位名，不是用户文件名。
        let isManagedCache = textPath.map { AppState.isManagedCacheURL(URL(fileURLWithPath: $0)) } ?? false
        if !isManagedCache,
           let name = originalImageName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        let title = Self.markdownHistoryTitle(from: text)
        return title.isEmpty ? NSLocalizedString("Untitled Markdown", comment: "") : title
    }

    /// 从 Markdown 正文提取历史标题：首个 ATX 标题优先，否则取开头可读文字。
    nonisolated static func markdownHistoryTitle(from text: String) -> String {
        if let heading = firstMarkdownHeading(in: text), !heading.isEmpty { return heading }
        let lead = markdownPlainLead(in: text)
        return lead.count > 30 ? String(lead.prefix(30)) + "..." : lead
    }

    /// 跳过围栏代码块，返回正文中第一个 ATX 标题（`#` 至 `######`）。
    nonisolated private static func firstMarkdownHeading(in text: String) -> String? {
        var inFence = false
        var fenceMarker: Character?
        var fenceLength = 0
        for rawLine in text.components(separatedBy: .newlines) {
            let leadingSpaces = rawLine.prefix(while: { $0 == " " }).count
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let marker = line.first!
                let count = line.prefix(while: { $0 == marker }).count
                if !inFence {
                    inFence = true
                    fenceMarker = marker
                    fenceLength = count
                } else if marker == fenceMarker, count >= fenceLength {
                    inFence = false
                    fenceMarker = nil
                }
                continue
            }
            guard !inFence, leadingSpaces < 4 else { continue }
            let hashes = line.prefix(while: { $0 == "#" })
            guard (1...6).contains(hashes.count) else { continue }
            let remainder = line.dropFirst(hashes.count)
            guard remainder.isEmpty || remainder.first == " " || remainder.first == "\t" else { continue }
            var title = remainder.trimmingCharacters(in: .whitespaces)
            while title.hasSuffix("#") { title.removeLast() }
            let heading = stripInlineMarkdown(title.trimmingCharacters(in: .whitespaces))
            if !heading.isEmpty { return heading }
        }
        return nil
    }

    /// 跳过围栏代码块与空行，取正文开头首个有内容的行作为回退标题。
    nonisolated private static func markdownPlainLead(in text: String) -> String {
        var inFence = false
        var fenceMarker: Character?
        var fenceLength = 0
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let marker = line.first!
                let count = line.prefix(while: { $0 == marker }).count
                if !inFence {
                    inFence = true
                    fenceMarker = marker
                    fenceLength = count
                } else if marker == fenceMarker, count >= fenceLength {
                    inFence = false
                    fenceMarker = nil
                }
                continue
            }
            guard !inFence else { continue }
            var content = stripInlineMarkdown(line)
            content = content.replacingOccurrences(of: "^[>\\s]+", with: "", options: .regularExpression)
            content = content.replacingOccurrences(of: "^(?:[-+*]|\\d+\\.)\\s+", with: "", options: .regularExpression)
            content = content.trimmingCharacters(in: .whitespaces)
            if content.rangeOfCharacter(from: CharacterSet.alphanumerics) != nil { return content }
        }
        return ""
    }

    /// 去除常见行内 Markdown 标记，保留可读文字。
    nonisolated private static func stripInlineMarkdown(_ text: String) -> String {
        var result = text
        let patterns = [
            ("!\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),
            ("\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),
            ("(\\*\\*|__)(.+?)\\1", "$2"),
            ("(\\*|_)(.+?)\\1", "$2"),
            ("`([^`]*)`", "$1")
        ]
        for (pattern, template) in patterns {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// 摄像头与没有内容来源的空箔使用系统标题，不提供改名。
    var canRenameTitle: Bool {
        guard !isCamera, contentKind != .camera else { return false }
        return terminalConfiguration != nil || imagePath != nil || webURLString != nil || textPath != nil
            || extensionID != nil || appleMusicReference != nil || fileList?.isPresentable == true
            || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var historyMenuDisplayName: String {
        if let terminalConfiguration {
            if let customTitle = FileListState.normalizedTitle(customTitle) { return customTitle }
            return String(format: NSLocalizedString("Terminal Directory Title Format", comment: "Automatic history title for an untitled terminal; %@ is its working directory."),
                          terminalConfiguration.abbreviatedWorkingDirectory)
        }
        if let fileList, fileList.isPresentable {
            return fileList.historyDisplayTitle
        }
        if let customTitle = FileListState.normalizedTitle(customTitle) { return customTitle }
        if isMarkdownDocument {
            return markdownHistoryDisplayName
        }
        if let storedDisplayTitle, !storedDisplayTitle.isEmpty { return storedDisplayTitle }
        if isCamera { return NSLocalizedString("Camera Foil", comment: "") }
        if let webURLString = self.webURLString {
            return self.originalImageName ?? webURLString
        } else if let imagePath = self.imagePath {
            let isClipboardImage = self.imageSource == .clipboard
            let isDropped = self.originalImageName == nil || self.originalImageName == "dropped_image.png"
            if isClipboardImage || isDropped {
                let dateFormatter = DateFormatter()
                dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
                let dateStr = self.createdAt.map { dateFormatter.string(from: $0) } ?? ""
                let displayName = isClipboardImage ? NSLocalizedString("Clipboard Image", comment: "") : ""
                return "\(displayName) \(dateStr)".trimmingCharacters(in: .whitespaces)
            } else {
                return self.originalImageName ?? URL(fileURLWithPath: imagePath).lastPathComponent
            }
        } else if self.originalImageName?.lowercased().hasSuffix(".csv") == true {
            return self.originalImageName ?? ""
        } else if let path = textPath, AppState.isManagedCacheURL(URL(fileURLWithPath: path)), originalImageName == nil, !text.isEmpty {
            return AppState.plainTextHistoryTitle(from: text) ?? NSLocalizedString("Untitled Note", comment: "")
        } else if let textPath = self.textPath {
            return self.originalImageName ?? URL(fileURLWithPath: textPath).lastPathComponent
        } else if let originalImageName,
                  !originalImageName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 扩展内容（如 EPUB）没有 imagePath/textPath，但有原始文件名，不能落到“空箔”。
            return originalImageName
        } else {
            let text = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = text.count > 30 ? String(text.prefix(30)) + "..." : text
            if displayName.isEmpty {
                return isMarkdownDocument ? NSLocalizedString("Untitled Markdown", comment: "") : NSLocalizedString("Untitled Note", comment: "")
            } else {
                return displayName
            }
        }
    }

    /// 历史提示中展示的网页地址：只有远程 http(s) 网页才有参考价值，
    /// 剪贴板 HTML 等本地缓存页不应暴露无意义的 file:// 路径。
    public var historyWebURLDisplayString: String? {
        guard let candidate = actualWebURLString ?? webURLString,
              let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return candidate
    }

    public var historyMenuTitle: String {
        let emoji: String
        switch historyMenuSymbolName {
        case "globe": emoji = "🌐"
        case "photo", "photo.on.rectangle", "text.document": emoji = "🏞️"
        case "play.rectangle", "film.stack": emoji = "🎬"
        case "music.note", "music.note.list", "music.pages.fill": emoji = "🎵"
        case "tablecells": emoji = "▦"
        case "arrow.down.document": emoji = "Ⓜ️"
        default: emoji = "📝"
        }
        return "\(emoji) \(historyMenuDisplayName)"
    }
}

public class SettingsStore {
    public static let shared = SettingsStore()
    static let keepAudioPlayingInBackgroundKey = "keepAudioPlayingInBackground"

    var contentCacheLimitBytes: Int64 {
        (userDefaults.object(forKey: ContentCache.limitKey) as? NSNumber)?.int64Value ?? ContentCache.defaultLimit
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        userDefaults.register(defaults: [
            Keys.opacity: 1.0,
            Keys.isPinned: false,
            Keys.text: "",
            Keys.navigatorPanelSide: NavigatorPanelSide.left.rawValue,
            Keys.navigatorPanelWidth: NavigatorPanelMetrics.defaultWidth,
            Keys.extensionAutoCheckUpdates: true,
            Keys.extensionAutoDownloadUpdates: false,
            Keys.extensionAutoInstallCompatibleMinorUpdates: false,
            Keys.imageListSlideshowInterval: ImageListSlideshow.defaultInterval,
            Keys.mediaPlaybackControlsAutoHideInterval: MediaPlaybackControlsAutoHide.defaultInterval,
            Keys.mediaSeekStepInterval: MediaSeekStep.defaultInterval,
            Keys.showsMediaBottomProgressBar: true,
            Keys.confirmClosingPlayingAudio: true,
            Keys.appleMusicLibraryEnabled: false,
            Keys.appleMusicSearchEnabled: true,
            Keys.startupBehavior: StartupBehavior.newWindow.rawValue
        ])
    }

    private enum Keys {
        static let appleMusicLibraryEnabled = "appleMusicLibraryEnabled"
        static let appleMusicSearchEnabled = "appleMusicSearchEnabled"
        static let isPinned = "isPinned"
        static let opacity = "opacity"
        static let text = "text"
        static let imagePath = "imagePath"
        static let windowFrame = "windowFrame"
        static let windowConfigs = "windowConfigs"
        static let historyConfigs = "historyConfigs"
        static let navigatorPanelSide = "navigatorPanelSide"
        static let navigatorPanelWidth = "navigatorPanelWidth"
        static let preferredProvidersByDomain = "preferredProvidersByDomain"
        static let extensionAutoCheckUpdates = "extensionAutoCheckUpdates"
        static let extensionAutoDownloadUpdates = "extensionAutoDownloadUpdates"
        static let extensionAutoInstallCompatibleMinorUpdates = "extensionAutoInstallCompatibleMinorUpdates"
        static let imageListSlideshowInterval = "imageListSlideshowInterval"
        static let mediaPlaybackControlsAutoHideInterval = "mediaPlaybackControlsAutoHideInterval"
        static let mediaSeekStepInterval = "mediaSeekStepInterval"
        static let showsMediaBottomProgressBar = "showsMediaBottomProgressBar"
        static let keepAudioPlayingInBackground = SettingsStore.keepAudioPlayingInBackgroundKey
        static let confirmClosingPlayingAudio = "confirmClosingPlayingAudio"
        static let documentFontsChineseOnly = "documentFontsChineseOnly"
        static let documentFontsMonospacedOnly = "documentFontsMonospacedOnly"
        static let customDocumentThemes = "customDocumentThemes"
        static let startupBehavior = "startupBehavior"
        static let lastOpenWindowConfigs = "lastOpenWindowConfigs"
    }

    /// 总开关默认关闭；关闭不撤销系统授权，也不清除音乐历史或搜索偏好。
    var appleMusicLibraryEnabled: Bool {
        get { userDefaults.bool(forKey: Keys.appleMusicLibraryEnabled) }
        set {
            guard newValue != appleMusicLibraryEnabled else { return }
            userDefaults.set(newValue, forKey: Keys.appleMusicLibraryEnabled)
            if userDefaults === UserDefaults.standard {
                NotificationCenter.default.post(name: .appleMusicSearchDidChange, object: nil)
            }
        }
    }

    var appleMusicSearchEnabled: Bool {
        get { appleMusicLibraryEnabled && userDefaults.bool(forKey: Keys.appleMusicSearchEnabled) }
        set {
            guard newValue != userDefaults.bool(forKey: Keys.appleMusicSearchEnabled) else { return }
            userDefaults.set(newValue, forKey: Keys.appleMusicSearchEnabled)
            if userDefaults === UserDefaults.standard {
                NotificationCenter.default.post(name: .appleMusicSearchDidChange, object: nil)
            }
        }
    }

    /// 用户自建的文档主题列表
    public var customDocumentThemes: [DocumentTheme] {
        get {
            guard let data = userDefaults.data(forKey: Keys.customDocumentThemes),
                  let themes = try? JSONDecoder().decode([DocumentTheme].self, from: data) else {
                return []
            }
            return themes
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                userDefaults.set(data, forKey: Keys.customDocumentThemes)
            }
        }
    }

    /// 文档样式面板的字体列表是否只显示中文字体；未设置表示按系统语言与正文内容自动判定。
    var documentFontsChineseOnly: Bool? {
        get { userDefaults.object(forKey: Keys.documentFontsChineseOnly) as? Bool }
        set {
            if let newValue {
                userDefaults.set(newValue, forKey: Keys.documentFontsChineseOnly)
            } else {
                userDefaults.removeObject(forKey: Keys.documentFontsChineseOnly)
            }
        }
    }

    /// 代码内容的字体列表是否只显示等宽字体；未设置时默认开启，与代码的默认等宽字体一致。
    var documentFontsMonospacedOnly: Bool? {
        get { userDefaults.object(forKey: Keys.documentFontsMonospacedOnly) as? Bool }
        set {
            if let newValue {
                userDefaults.set(newValue, forKey: Keys.documentFontsMonospacedOnly)
            } else {
                userDefaults.removeObject(forKey: Keys.documentFontsMonospacedOnly)
            }
        }
    }

    var navigatorPanelSide: NavigatorPanelSide {
        get { NavigatorPanelSide(rawValue: userDefaults.string(forKey: Keys.navigatorPanelSide) ?? "") ?? .left }
        set {
            guard newValue != navigatorPanelSide else { return }
            userDefaults.set(newValue.rawValue, forKey: Keys.navigatorPanelSide)
            NotificationCenter.default.post(name: .navigatorPanelSideDidChange, object: nil)
        }
    }


    /// 文档默认样式只影响之后创建的箔；已保存的文档样式继续按各自配置恢复。
    var defaultDocumentThemeID: String {
        get { userDefaults.string(forKey: "defaultDocumentThemeID") ?? DocumentThemeCatalog.defaultThemeId }
        set { userDefaults.set(newValue, forKey: "defaultDocumentThemeID") }
    }

    var defaultDocumentFontSize: Double {
        get {
            guard userDefaults.object(forKey: "defaultDocumentFontSize") != nil else { return AppState.defaultTextFontSize }
            return max(AppState.minTextFontSize, min(AppState.maxTextFontSize, userDefaults.double(forKey: "defaultDocumentFontSize")))
        }
        set { userDefaults.set(newValue, forKey: "defaultDocumentFontSize") }
    }

    var defaultDocumentTheme: DocumentTheme {
        DocumentThemeCatalog.shared.theme(for: defaultDocumentThemeID) ?? DocumentThemeCatalog.defaultTheme
    }

    public var startupBehavior: StartupBehavior {
        get {
            guard let raw = userDefaults.string(forKey: Keys.startupBehavior),
                  let behavior = StartupBehavior(rawValue: raw) else {
                return .newWindow
            }
            return behavior
        }
        set {
            guard newValue != startupBehavior else { return }
            userDefaults.set(newValue.rawValue, forKey: Keys.startupBehavior)
        }
    }

    public var automaticallyRemoveMissingHistory: Bool {
        get { userDefaults.object(forKey: "automaticallyRemoveMissingHistory") as? Bool ?? true }
        set { userDefaults.set(newValue, forKey: "automaticallyRemoveMissingHistory") }
    }

    public var lastOpenWindowConfigs: [WindowConfig] {
        get {
            guard let data = userDefaults.data(forKey: Keys.lastOpenWindowConfigs),
                  let configs = try? JSONDecoder().decode([WindowConfig].self, from: data) else {
                return []
            }
            return configs
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                userDefaults.set(data, forKey: Keys.lastOpenWindowConfigs)
            }
        }
    }

    var navigatorPanelWidth: Double {
        get { NavigatorPanelMetrics.clampWidth(userDefaults.double(forKey: Keys.navigatorPanelWidth)) }
        set { userDefaults.set(NavigatorPanelMetrics.clampWidth(newValue), forKey: Keys.navigatorPanelWidth) }
    }

    var preferredProvidersByDomain: [String: String] {
        get {
            guard let data = userDefaults.data(forKey: Keys.preferredProvidersByDomain),
                  let values = try? JSONDecoder().decode([String: String].self, from: data) else {
                return [:]
            }
            return values
        }
        set {
            userDefaults.set(try? JSONEncoder().encode(newValue), forKey: Keys.preferredProvidersByDomain)
        }
    }

    var extensionAutoCheckUpdates: Bool {
        get { userDefaults.object(forKey: Keys.extensionAutoCheckUpdates) as? Bool ?? true }
        set { userDefaults.set(newValue, forKey: Keys.extensionAutoCheckUpdates) }
    }

    var extensionAutoDownloadUpdates: Bool {
        get { userDefaults.bool(forKey: Keys.extensionAutoDownloadUpdates) }
        set { userDefaults.set(newValue, forKey: Keys.extensionAutoDownloadUpdates) }
    }

    var extensionAutoInstallCompatibleMinorUpdates: Bool {
        get { userDefaults.bool(forKey: Keys.extensionAutoInstallCompatibleMinorUpdates) }
        set { userDefaults.set(newValue, forKey: Keys.extensionAutoInstallCompatibleMinorUpdates) }
    }

    /// 图片列表轮播间隔（秒）；全局偏好，打开的列表共用。
    var imageListSlideshowInterval: TimeInterval {
        get {
            guard userDefaults.object(forKey: Keys.imageListSlideshowInterval) != nil else {
                return ImageListSlideshow.defaultInterval
            }
            return ImageListSlideshow.clampInterval(userDefaults.double(forKey: Keys.imageListSlideshowInterval))
        }
        set {
            let clamped = ImageListSlideshow.clampInterval(newValue)
            let current = imageListSlideshowInterval
            guard abs(current - clamped) > 0.001 else { return }
            userDefaults.set(clamped, forKey: Keys.imageListSlideshowInterval)
            NotificationCenter.default.post(name: .imageListSlideshowIntervalDidChange, object: nil)
        }
    }

    /// 音视频控制条在鼠标静止后的隐藏延迟（秒）；修改后立即通知所有已打开窗口。
    var mediaPlaybackControlsAutoHideInterval: TimeInterval {
        get {
            guard userDefaults.object(forKey: Keys.mediaPlaybackControlsAutoHideInterval) != nil else {
                return MediaPlaybackControlsAutoHide.defaultInterval
            }
            return MediaPlaybackControlsAutoHide.clampInterval(
                userDefaults.double(forKey: Keys.mediaPlaybackControlsAutoHideInterval)
            )
        }
        set {
            let clamped = MediaPlaybackControlsAutoHide.clampInterval(newValue)
            guard abs(mediaPlaybackControlsAutoHideInterval - clamped) > 0.001 else { return }
            userDefaults.set(clamped, forKey: Keys.mediaPlaybackControlsAutoHideInterval)
            NotificationCenter.default.post(name: .mediaPlaybackControlsAutoHideIntervalDidChange, object: nil)
        }
    }

    /// 音视频左右方向键快退/快进步长（秒）；全局偏好，默认 5 秒，按键时实时读取。
    var mediaSeekStepInterval: TimeInterval {
        get {
            guard userDefaults.object(forKey: Keys.mediaSeekStepInterval) != nil else {
                return MediaSeekStep.defaultInterval
            }
            return MediaSeekStep.clampInterval(userDefaults.double(forKey: Keys.mediaSeekStepInterval))
        }
        set {
            let clamped = MediaSeekStep.clampInterval(newValue)
            guard abs(mediaSeekStepInterval - clamped) > 0.001 else { return }
            userDefaults.set(clamped, forKey: Keys.mediaSeekStepInterval)
        }
    }

    /// 箔底常显细进度条开关；全局偏好，默认开启，修改后立即通知所有已打开窗口。
    var showsMediaBottomProgressBar: Bool {
        get { userDefaults.object(forKey: Keys.showsMediaBottomProgressBar) as? Bool ?? true }
        set {
            guard newValue != showsMediaBottomProgressBar else { return }
            userDefaults.set(newValue, forKey: Keys.showsMediaBottomProgressBar)
            NotificationCenter.default.post(name: .showsMediaBottomProgressBarDidChange, object: nil)
        }
    }

    /// 开启后，关闭正在播放的音频箔会将其最小化并继续播放。此偏好优先于关闭确认设置。
    var keepAudioPlayingInBackground: Bool {
        get { userDefaults.bool(forKey: Keys.keepAudioPlayingInBackground) }
        set { userDefaults.set(newValue, forKey: Keys.keepAudioPlayingInBackground) }
    }

    /// 音频播放中按 ⌘W 是否询问后台播放；全局偏好，默认开启。
    /// 询问框里的“不再提示”与设置面板共用这一项。
    var confirmClosingPlayingAudio: Bool {
        get { userDefaults.object(forKey: Keys.confirmClosingPlayingAudio) as? Bool ?? true }
        set { userDefaults.set(newValue, forKey: Keys.confirmClosingPlayingAudio) }
    }

    public var windowConfigs: [WindowConfig] {
        get {
            if let data = userDefaults.data(forKey: Keys.windowConfigs),
               let configs = try? JSONDecoder().decode([WindowConfig].self, from: data) {
                return configs
            }

            // 迁移旧版单窗口配置（若存在）
            let legacyText = userDefaults.string(forKey: Keys.text)
            let legacyImagePath = userDefaults.string(forKey: Keys.imagePath)

            // 只有当有实际有意义的旧数据时才迁移（非空文本，或存在图片）
            let hasLegacyData = (legacyText != nil && !legacyText!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (legacyImagePath != nil)

            if hasLegacyData {
                let legacyConfig = WindowConfig(
                    id: UUID(),
                    imagePath: legacyImagePath,
                    text: legacyText ?? "",
                    isPinned: userDefaults.bool(forKey: Keys.isPinned),
                    opacity: userDefaults.double(forKey: Keys.opacity) == 0 ? 1.0 : userDefaults.double(forKey: Keys.opacity),
                    windowFrame: userDefaults.string(forKey: Keys.windowFrame),
                    showBorder: true
                )
                let configs = [legacyConfig]

                // 立即保存迁移后的配置列表
                if let data = try? JSONEncoder().encode(configs) {
                    userDefaults.set(data, forKey: Keys.windowConfigs)
                }

                // 清理旧版本配置项
                userDefaults.removeObject(forKey: Keys.isPinned)
                userDefaults.removeObject(forKey: Keys.opacity)
                userDefaults.removeObject(forKey: Keys.text)
                userDefaults.removeObject(forKey: Keys.imagePath)
                userDefaults.removeObject(forKey: Keys.windowFrame)

                return configs
            }

            return []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                userDefaults.set(data, forKey: Keys.windowConfigs)
            }
        }
    }

    /// 兼容旧调用点的只读快照。历史权威数据已迁移到 SQLite，不再读写此 UserDefaults 键。
    public var historyConfigs: [WindowConfig] {
        get {
            HistoryRepository.shared.recent(limit: 30)
        }
        set {
            // 仅为源代码兼容保留 setter；禁止把历史重新写回 UserDefaults。
            userDefaults.removeObject(forKey: Keys.historyConfigs)
        }
    }

    public func updateConfig(
        id: UUID,
        imagePath: String?,
        text: String,
        isPinned: Bool,
        opacity: Double,
        windowFrame: String?
    ) {
        var configs = windowConfigs
        if let index = configs.firstIndex(where: { $0.id == id }) {
            configs[index].imagePath = imagePath
            configs[index].text = text
            configs[index].isPinned = isPinned
            configs[index].opacity = opacity
            configs[index].windowFrame = windowFrame
            windowConfigs = configs
        }
    }

    public func clear() {
        userDefaults.removeObject(forKey: Keys.windowConfigs)
        userDefaults.removeObject(forKey: Keys.historyConfigs)
        userDefaults.removeObject(forKey: Keys.imagePath)
        userDefaults.removeObject(forKey: Keys.text)
        HistoryRepository.shared.removeAll(excluding: [])
        HistoryManager.shared.refresh()
    }
}
