//  AppState+DocumentStyling.swift
//  foofoil
//
//  Created by tolg on 2026/9/18.
//

import AppKit

extension AppState {
    /// 终端和代码共用等宽字体默认值及字体面板筛选偏好。
    var prefersMonospacedDocumentFonts: Bool { terminalConfiguration != nil || presentsAsCode }

    /// 终端使用固定字符网格，不提供文档式行距或段距。
    var supportsDocumentSpacing: Bool { supportsDocumentTextStyling && terminalConfiguration == nil }

    var supportsDocumentAlignment: Bool {
        supportsDocumentSpacing && extensionSession == nil && !presentsAsCode
    }

    /// 文档箔：内容是一份可读文档，可为其选择内容背景色
    /// （纯文本/笔记、Markdown、CSV、PDF、网页，以及电子书等扩展文档）。
    /// 图片、视频、音频以自身画面为内容，窗口只作画框，不提供背景色设置。
    /// 空白箔在用户输入内容前不是文档类型，不提供背景色设置。
    public var supportsContentBackgroundColor: Bool {
        // PDF 复用图片内容通道，但内容是一页页纸张，仍按文档处理。
        if isPDFDocument { return true }
        if isCamera { return false }
        if webURL != nil { return true }
        if extensionSession != nil { return isExtensionDocument }
        guard imageURL == nil else { return false }
        return !isBlank
    }

    /// 文档箔是否允许切换视觉边框模式：图片、视频、音频、网页、摄像头、PDF 与 PPT 等内容可切换；
    /// 代码、Markdown、EPUB、CSV、文本笔记与 Excel/Numbers/Word/Pages 等快速预览不切换，统一采用代码箔的固定边框样式。
    public var supportsBorderToggle: Bool {
        if agentReadOnly { return true }
        let ext = originalImageName?.lowercased().split(separator: ".").last.map(String.init) ?? ""
        let nonToggleExtensions: Set<String> = [
            "xlsx", "xls", "xlsm", "xlsb", "xltx", "xltm",
            "numbers",
            "docx", "doc", "docm", "dotx", "dotm",
            "pages"
        ]
        if nonToggleExtensions.contains(ext) { return false }
        if originalImageName?.lowercased().hasSuffix(".epub") == true { return false }
        return isCamera || isVideoDocument || (imageURL != nil && webURL == nil) || webURL != nil || isAudioDocument
    }

    /// 当前内容是否应隐藏视觉边框。包内预览的窗口与内容状态可能不同，
    /// 全屏与边框取值由实际窗口传入；可切换边框的内容在关闭边框后即无边框显示。
    /// 扩展视频（如 MKV/AVI）不占用 `imageURL`，统一由 `supportsBorderToggle` 覆盖。
    func hidesVisualBorder(windowIsFullScreen: Bool, windowShowBorder: Bool) -> Bool {
        windowIsFullScreen || (supportsBorderToggle && !windowShowBorder)
    }

    /// 兼容别名：不同命名习惯下指向同一判断结果。
    public var supportsBorderMode: Bool { supportsBorderToggle }
    public var canToggleBorder: Bool { supportsBorderToggle }
    public var allowsBorderToggle: Bool { supportsBorderToggle }
    public var isBorderToggleSupported: Bool { supportsBorderToggle }

    /// 无排版文档内容：纯文本/笔记、Markdown，以及电子书等扩展文档。
    /// 它们由宿主排版，可单独选择文字颜色与字体；PDF 自带版式，CSV 是表格，网页有站点自己的排版。
    /// 空白箔在用户输入内容前不是文档类型。
    public var supportsDocumentTextStyling: Bool {
        if isPDFDocument || isCSVDocument { return false }
        if isCamera { return false }
        if webURL != nil { return false }
        if extensionSession != nil { return isExtensionDocument }
        guard imageURL == nil else { return false }
        return !isBlank
    }

    /// 文档实际使用的暗色状态；固定外观优先，跟随系统时才读取应用当前外观。
    var documentUsesDarkAppearance: Bool {
        documentAppearance.isDark(systemIsDark: Self.isDarkMode())
    }

    var resolvedSearchHighlightHex: String {
        searchHighlightHex ?? DocumentThemeCatalog.defaultTheme.highlightHex(isDark: documentUsesDarkAppearance)
    }

    /// 用户主动切换外观时立即解析主题和自定义颜色；窗口系统外观由窗口控制器同步。
    func selectDocumentAppearance(_ mode: DocumentAppearanceMode, systemIsDark: Bool) {
        guard documentAppearance != mode else { return }
        documentAppearance = mode
        adaptDocumentColorsForAppearanceChange(toDarkAppearance: mode.isDark(systemIsDark: systemIsDark))
        refreshMarkdownRendering()
    }

    /// 文档内容背景色（十六进制）；非文档箔为 nil，避免把整窗外观当成背景作用对象。
    var contentBackgroundHex: String? {
        supportsContentBackgroundColor ? backgroundColorHex : nil
    }

    /// 文档内容背景色；为空时内容沿用窗口毛玻璃外观。
    var contentBackgroundColor: NSColor? {
        contentBackgroundHex.flatMap(NSColor.init(hex:))
    }

    /// 无排版文档的文字颜色（十六进制）；未选择或不是文档内容时为 nil，文字跟随文档实际外观。
    var documentTextColorHex: String? {
        supportsDocumentTextStyling ? textColorHex : nil
    }

    /// 无排版文档的文字颜色。
    var documentTextColor: NSColor? {
        documentTextColorHex.flatMap(NSColor.init(hex:))
    }

    /// 无排版文档使用的字体名（PostScript）；非该类型内容为 nil。
    var documentStylingFontName: String? {
        supportsDocumentTextStyling ? documentFontName : nil
    }

    /// 文本通道（AppKit）使用的字体；未自选时代码用等宽字体，其余内容回退通道默认字体。
    func documentFont(size: CGFloat) -> NSFont {
        if terminalConfiguration != nil {
            return DocumentFontCatalog.terminalFont(named: documentStylingFontName, size: size)
        }
        if documentStylingFontName == nil, prefersMonospacedDocumentFonts {
            return DocumentFontCatalog.defaultCodeFont(size: size)
        }
        return DocumentFontCatalog.font(named: documentStylingFontName, size: size)
    }

    /// 文档内容注入网页（扩展文档）时使用的字体；未自选字体时返回 nil，不覆盖文档自身排版。
    var documentFontFamily: String? {
        DocumentFontCatalog.cssFontFamily(named: documentStylingFontName)
    }

    /// 行间距倍数；为空表示沿用通道默认行高。
    var documentLineHeightMultiple: Double? {
        supportsDocumentTextStyling ? documentLineSpacing : nil
    }

    /// 段落间距倍数（相对字号）；为空表示沿用通道默认段距。
    var documentParagraphSpacingMultiple: Double? {
        supportsDocumentTextStyling ? documentParagraphSpacing : nil
    }

    /// 应用选中的文档主题（前景色与背景色随当前外观切换）；自建主题同时恢复字体与排版参数。
    public func applyDocumentTheme(_ theme: DocumentTheme, isDark: Bool, applyTypography: Bool = true) {
        isApplyingThemeColors = true
        backgroundColorHex = theme.id == "none" || theme.usesDefaultBackground == true ? nil : theme.backgroundHex(isDark: isDark)
        if theme.id == "none" || theme.usesDefaultText == true {
            textColorHex = nil
        } else if supportsDocumentTextStyling {
            textColorHex = theme.textHex(isDark: isDark)
        }
        if applyTypography, supportsDocumentTextStyling, let typography = theme.typography {
            documentFontName = typography.fontName
            textFontSize = typography.fontSize
            documentZoom = typography.zoom
            documentLineSpacing = typography.lineSpacing
            documentParagraphSpacing = typography.paragraphSpacing
            documentAlignment = typography.alignment
        }
        searchHighlightHex = theme.highlightHex(isDark: isDark)
        documentThemeId = theme.id
        isApplyingThemeColors = false
    }

    var currentThemeTypography: DocumentThemeTypography {
        .init(fontName: documentFontName, fontSize: textFontSize, zoom: documentZoom,
              lineSpacing: documentLineSpacing, paragraphSpacing: documentParagraphSpacing, alignment: documentAlignment)
    }

    /// 新打开的文档默认采用素笺；已有主题（含“无”）或手动色彩保持用户选择。
    func applyDefaultDocumentThemeIfNeeded() {
        guard supportsContentBackgroundColor || supportsDocumentTextStyling || supportsContentSearch,
              documentThemeId == nil, backgroundColorHex == nil, textColorHex == nil else { return }
        // 新终端固定采用暗色；其它文档继续跟随原有默认外观。
        if terminalConfiguration != nil { documentAppearance = .dark }
        applyDocumentTheme(SettingsStore.shared.defaultDocumentTheme, isDark: documentUsesDarkAppearance)
    }

    /// 将背景色恢复为默认样式（素笺）；若此时文字颜色亦为默认值（或不支持文字样式），则同步恢复默认主题。
    public func resetBackgroundColorToDefault(isDark: Bool) {
        let defaultTheme = DocumentThemeCatalog.defaultTheme
        let defBg = defaultTheme.backgroundHex(isDark: isDark)
        let defFg = defaultTheme.textHex(isDark: isDark)

        if textColorHex?.uppercased() == defFg.uppercased() || !supportsDocumentTextStyling {
            applyDocumentTheme(defaultTheme, isDark: isDark)
        } else {
            isApplyingThemeColors = true
            backgroundColorHex = defBg
            isApplyingThemeColors = false
        }
    }

    /// 将文字颜色恢复为默认样式（素笺）；若此时背景色亦为默认值（或不支持背景色），则同步恢复默认主题。
    public func resetTextColorToDefault(isDark: Bool) {
        let defaultTheme = DocumentThemeCatalog.defaultTheme
        let defBg = defaultTheme.backgroundHex(isDark: isDark)
        let defFg = defaultTheme.textHex(isDark: isDark)

        if backgroundColorHex?.uppercased() == defBg.uppercased() || !supportsContentBackgroundColor {
            applyDocumentTheme(defaultTheme, isDark: isDark)
        } else {
            isApplyingThemeColors = true
            textColorHex = defFg
            isApplyingThemeColors = false
        }
    }

    /// 系统明暗切换只影响“跟随系统”的箔；固定亮暗的文档保留当前主题版本与自定义颜色。
    func adaptDocumentColorsToAppearanceChange(toDarkAppearance isDark: Bool) {
        guard documentAppearance == .system else { return }
        adaptDocumentColorsForAppearanceChange(toDarkAppearance: isDark)
    }

    /// 若选中了主题则切为该主题对应明暗版本的预设色彩；否则适配明显不符目标外观的自选颜色。
    /// 背景色配合目标外观，文字颜色取反向对比；中间色与已相符的颜色保持不变。
    private func adaptDocumentColorsForAppearanceChange(toDarkAppearance isDark: Bool) {
        if let themeId = documentThemeId, let theme = DocumentThemeCatalog.shared.theme(for: themeId) {
            applyDocumentTheme(theme, isDark: isDark, applyTypography: false)
            return
        }

        if let adapted = mirroredHex(contentBackgroundHex, forDarkAppearance: isDark) {
            backgroundColorHex = adapted
        }
        if let adapted = mirroredHex(documentTextColorHex, forDarkAppearance: !isDark) {
            textColorHex = adapted
        }
    }

    /// 颜色与目标主题明显不符时返回镜像色的十六进制值，否则返回 nil（不写回，避免多余的历史落盘）。
    private func mirroredHex(_ currentHex: String?, forDarkAppearance isDark: Bool) -> String? {
        guard let hex = currentHex,
              let color = NSColor(hex: hex),
              let adapted = DocumentColorAdapter.adaptedColor(color, forDarkAppearance: isDark),
              let adaptedHex = adapted.toHex(),
              adaptedHex != hex else { return nil }
        return adaptedHex
    }
}
