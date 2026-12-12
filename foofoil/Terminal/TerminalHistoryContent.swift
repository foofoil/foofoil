import AppKit
import SwiftUI

struct TerminalHistoryStyle: Equatable {
    let font: NSFont
    let foreground: NSColor
    let background: NSColor
    let highlight: NSColor

    init(appState: AppState) {
        font = appState.documentFont(size: 13)
        let appearance = appState.documentAppearance.nsAppearance ?? NSApp.effectiveAppearance
        // 伴随侧栏的系统外观可能和主终端不同，按主终端外观解析动态颜色。
        var text = NSColor.textColor
        var canvas = NSColor.textBackgroundColor
        appearance.performAsCurrentDrawingAppearance {
            let foreground = appState.documentTextColor ?? .textColor
            let background = appState.contentBackgroundColor ?? .textBackgroundColor
            text = foreground.usingColorSpace(.sRGB) ?? foreground
            canvas = background.usingColorSpace(.sRGB) ?? background
        }
        foreground = text
        background = canvas
        highlight = NSColor(hex: appState.resolvedSearchHighlightHex)?.usingColorSpace(.sRGB) ?? .yellow
    }
}

struct TerminalHistoryContent: NSViewRepresentable {
    let record: TerminalHistoryRecord
    let style: TerminalHistoryStyle
    @ObservedObject var session: TerminalSession
    let match: TerminalHistoryMatch?

    func makeNSView(context: Context) -> TerminalHistoryScrollView {
        let view = TerminalHistoryScrollView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: TerminalHistoryScrollView, context: Context) {
        view.update(record: record, style: style, session: session, match: match)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalHistoryScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: min(230, max(32, nsView.documentHeight(for: width))))
    }
}

final class TerminalHistoryScrollView: NSScrollView {
    let textView = NSTextView(usingTextLayoutManager: false)
    private var record: TerminalHistoryRecord?
    private var style: TerminalHistoryStyle?
    private weak var session: TerminalSession?
    private var match: TerminalHistoryMatch?
    private var matchNeedsReveal = false
    private var rowStarts: [Int] = []
    private var commandButtons: [(button: NSButton, textEnd: Int, command: String)] = []
    private let commandButtonSize = NSSize(width: 18, height: 17)
    private let commandButtonSpacing: CGFloat = 5

    override init(frame: NSRect) {
        super.init(frame: frame)
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.textContainerInset = NSSize(width: 9, height: 8)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        documentView = textView
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(record: TerminalHistoryRecord, style: TerminalHistoryStyle, session: TerminalSession, match: TerminalHistoryMatch?) {
        self.session = session
        let recordChanged = self.record != record
        if recordChanged {
            self.record = record
            commandButtons.forEach { $0.button.removeFromSuperview() }
            commandButtons.removeAll(keepingCapacity: true)
            rowStarts.removeAll(keepingCapacity: true)
            var offset = 0
            let rows = record.rows
            // 按钮覆盖在文本末尾后方，不向可选文本插入字符。
            for row in rows {
                let rowStart = offset
                rowStarts.append(rowStart)
                offset += row.text.utf16.count + 1
                guard let command = row.command else { continue }
                let label = NSLocalizedString("Insert Terminal History Command", comment: "")
                let image = NSImage(systemSymbolName: "arrow.right.page.on.clipboard", accessibilityDescription: label)
                    ?? NSImage(systemSymbolName: "arrow.right.to.line", accessibilityDescription: label) ?? NSImage()
                let button = TerminalHistoryInsertButton(image: image, target: self, action: #selector(insertCommand(_:)))
                button.isBordered = false
                button.imageScaling = .scaleProportionallyDown
                button.toolTip = label
                button.setAccessibilityLabel(label)
                textView.addSubview(button)
                let displayedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
                let end = row.text.range(of: displayedCommand, options: .backwards)?.upperBound
                    ?? row.text.lastIndex(where: { !$0.isWhitespace }).map { row.text.index(after: $0) }
                    ?? row.text.startIndex
                commandButtons.append((button, rowStart + row.text[..<end].utf16.count, command))
            }
            textView.string = rows.map(\.text).joined(separator: "\n")
        }
        let styleChanged = self.style != style
        if recordChanged || styleChanged {
            self.style = style
            textView.font = style.font
            textView.textColor = style.foreground
            for command in commandButtons {
                command.button.contentTintColor = style.highlight
            }
        }
        for command in commandButtons {
            command.button.isEnabled = session.canInsertHistoryCommand(command.command)
        }
        let selectedMatch = match?.recordID == record.id ? match : nil
        if recordChanged || styleChanged || self.match != selectedMatch {
            matchNeedsReveal = recordChanged || self.match != selectedMatch
            self.match = selectedMatch
            let range = NSRange(location: 0, length: textView.string.utf16.count)
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            textView.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            if let matchRange, NSMaxRange(matchRange) <= range.length {
                let color = style.highlight
                let luminance = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
                textView.layoutManager?.addTemporaryAttributes([
                    .backgroundColor: color, .foregroundColor: luminance > 0.5 ? NSColor.black : NSColor.white
                ], forCharacterRange: matchRange)
            }
            needsLayout = true
        }
    }

    private var matchRange: NSRange? {
        guard let match, rowStarts.indices.contains(match.rowID) else { return nil }
        return NSRange(location: rowStarts[match.rowID] + match.range.location, length: match.range.length)
    }

    func documentHeight(for width: CGFloat) -> CGFloat {
        guard let container = textView.textContainer, let layout = textView.layoutManager else { return 32 }
        // 文本换行时也要给最后一个字形后的按钮留出空间。
        let buttonSpace = commandButtons.isEmpty ? 0 : commandButtonSize.width + commandButtonSpacing
        let size = NSSize(width: max(1, width - 2 * textView.textContainerInset.width - buttonSpace),
                          height: CGFloat.greatestFiniteMagnitude)
        if container.containerSize != size { container.containerSize = size }
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).maxY + 2 * textView.textContainerInset.height)
    }

    override func layout() {
        super.layout()
        let width = contentSize.width
        let height = max(contentSize.height, documentHeight(for: width))
        let size = NSSize(width: width, height: height)
        if textView.frame.size != size { textView.setFrameSize(size) }
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return }
        let origin = textView.textContainerOrigin
        for command in commandButtons where command.textEnd > 0 {
            let glyph = manager.glyphIndexForCharacter(at: command.textEnd - 1)
            let ink = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            command.button.frame = NSRect(
                x: origin.x + ink.maxX + commandButtonSpacing,
                y: origin.y + line.midY - commandButtonSize.height / 2,
                width: commandButtonSize.width, height: commandButtonSize.height
            )
        }
        if matchNeedsReveal, let matchRange {
            matchNeedsReveal = false
            textView.scrollRangeToVisible(matchRange)
        }
    }

    @objc private func insertCommand(_ sender: NSButton) {
        guard let command = commandButtons.first(where: { $0.button === sender }) else { return }
        session?.insertHistoryCommand(command.command)
    }
}

private final class TerminalHistoryInsertButton: NSButton {}

struct TerminalHistoryCursor {
    private var wasOverButton = false

    mutating func update(in window: NSWindow, event: NSEvent, suppressed: Bool = false) {
        let point: NSPoint
        switch event.type {
        case .mouseMoved, .scrollWheel:
            point = event.locationInWindow
        case .mouseEntered, .mouseExited, .cursorUpdate, .flagsChanged:
            point = window.mouseLocationOutsideOfEventStream
        default:
            return
        }

        // 文本视图可能在派发时重设 I 形指针。窗口在派发结束后按实际命中设置手形。
        let hit = suppressed ? nil : window.contentView?.hitTest(point)
        if hit is TerminalHistoryInsertButton {
            wasOverButton = true
            if NSCursor.current !== NSCursor.pointingHand { NSCursor.pointingHand.set() }
        } else if wasOverButton {
            wasOverButton = false
            if NSCursor.current === NSCursor.pointingHand {
                (hit is NSTextView ? NSCursor.iBeam : NSCursor.arrow).set()
            }
        }
    }
}
