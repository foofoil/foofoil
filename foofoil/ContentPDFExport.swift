import AppKit
import FoofoilExtensionKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

enum ContentPDFSource {
    case markdown(String, baseURL: URL?)
    case web(@MainActor () throws -> WKWebView)
    case epub(ContentSession, chapter: NavigatorAction?)

    var allowsChapterScope: Bool {
        if case .epub(_, chapter: .some) = self { return true }
        return false
    }
}

extension AppState {
    func pdfSaveSource(for payload: ContentSavePayload) -> ContentPDFSource? {
        switch payload {
        case .text(let markdown, markdown: true):
            let base = textURL.flatMap { Self.isManagedCacheURL($0) ? nil : $0.deletingLastPathComponent() }
            return .markdown(markdown, baseURL: base)
        case .file(let url) where url.pathExtension.lowercased() == "epub":
            guard let session = extensionSession, case .document = session.presentation,
                  session.documentSearchSources != nil else { return nil }
            let chapter = chapterNavigatorContribution.flatMap { contribution in
                contribution.currentReadingOrderItemID.map {
                    NavigatorAction(contributionID: contribution.id, kind: .activate, itemIDs: [$0])
                }
            }
            return .epub(session, chapter: chapter)
        default:
            return nil
        }
    }
}

nonisolated enum ContentPDFExportError: LocalizedError {
    case sourceChanged, cannotRender

    var errorDescription: String? {
        switch self {
        case .sourceChanged: NSLocalizedString("PDF Export Source Changed", comment: "")
        case .cannotRender: NSLocalizedString("PDF Export Rendering Failed", comment: "")
        }
    }
}

@MainActor enum ContentPDFExport {
    static func write(_ source: ContentPDFSource, currentChapter: Bool, to destination: URL) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstPDF = directory.appendingPathComponent("0.pdf")
        let outputs: [URL]
        switch source {
        case .web(let page):
            let view = try page()
            guard let window = view.window else { throw ContentPDFExportError.sourceChanged }
            try await printPDF(view, window: window, to: firstPDF)
            _ = try page()
            outputs = [firstPDF]
        case .markdown(let markdown, let baseURL):
            let html = await markdownHTML(markdown, baseURL: baseURL)
            let renderer = ContentPDFWebRenderer()
            try await renderer.load { $0.loadHTMLString(html, baseURL: baseURL) }
            try await printPDF(renderer.webView, window: renderer.window, to: firstPDF)
            outputs = [firstPDF]
        case .epub(let original, let chapter):
            outputs = try await bookPDFs(original, chapter: currentChapter ? chapter : nil, in: directory)
        }

        try await Task.detached(priority: .userInitiated) {
            try savePDFs(outputs, to: destination)
        }.value
    }

    private static func markdownHTML(_ markdown: String, baseURL: URL?) async -> String {
        let html = await Task.detached(priority: .userInitiated) {
            let html = AppState.cmarkToHTML(markdown)
            return baseURL.map { embedLocalImages(in: html, relativeTo: $0) } ?? html
        }.value
        let body = NSMutableString(string: html)
        // 从后向前替换，确保其余 Mermaid 块的源码范围保持有效。
        for block in MarkdownMermaidBlock.blocks(in: html).reversed() {
            guard let image = await MarkdownMermaidRenderer.shared.render(block.source, isDark: false),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else { continue }
            body.replaceCharacters(in: block.htmlRange, with: "<p><img src=\"data:image/png;base64,\(png.base64EncodedString())\"></p>")
        }
        return ContentDocumentSaveOptions.htmlDocument(body: body as String, forPrint: true)
    }

    private nonisolated static func embedLocalImages(in html: String, relativeTo baseURL: URL) -> String {
        // loadHTMLString 的页面无法直接读取 file URL。仅内嵌源文档目录内的图片。
        let root = baseURL.resolvingSymlinksInPath().standardizedFileURL
        let directoryPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let source = html as NSString
        let output = NSMutableString(string: html)
        let regex = try! NSRegularExpression(pattern: #"<img src="([^"]*)""#)
        for match in regex.matches(in: html, range: NSRange(location: 0, length: source.length)).reversed() {
            let range = match.range(at: 1)
            let path = source.substring(with: range).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL, url.isFileURL,
                  url.host?.isEmpty ?? true else { continue }
            let file = url.resolvingSymlinksInPath().standardizedFileURL
            guard file.path.hasPrefix(directoryPrefix),
                  let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
                  let mime = type.preferredMIMEType,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            output.replaceCharacters(in: range, with: "data:\(mime);base64,\(data.base64EncodedString())")
        }
        return output as String
    }

    private static func bookPDFs(_ original: ContentSession, chapter: NavigatorAction?, in directory: URL) async throws -> [URL] {
        // 独立会话持有源文件及章节缓存，导出期间切换或关闭阅读窗口不会清掉这些文件。
        let host = ExtensionHost.shared
        let session = try await host.open(request: original.request).session
        defer { host.closeSession(session) }
        guard session.providerID == original.providerID else { throw ContentPDFExportError.sourceChanged }
        let urls: [URL]
        if let chapter {
            let selected = try await host.perform(navigatorAction: chapter, in: session)
            guard case .document(let url) = selected.presentation else { throw ContentPDFExportError.cannotRender }
            urls = [url]
        } else {
            let prepared = try await host.perform(commandID: "document.search.prepare", in: session)
            urls = prepared.documentSearchSources?.map(\.url) ?? []
        }
        guard !urls.isEmpty else { throw ContentPDFExportError.cannotRender }
        let renderer = ContentPDFWebRenderer()
        var outputs: [URL] = []
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            guard let file = ExtensionDocumentURLPolicy.fileURL(for: url) else {
                throw CocoaError(.fileReadNoPermission)
            }
            try await renderer.load { $0.loadFileURL(file, allowingReadAccessTo: file) }
            let output = directory.appendingPathComponent("\(index).pdf")
            try await printPDF(renderer.webView, window: renderer.window, to: output)
            outputs.append(output)
        }
        return outputs
    }

    static func printPDF(_ webView: WKWebView, window: NSWindow, to url: URL) async throws {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        info.topMargin = 36
        info.bottomMargin = 36
        info.leftMargin = 36
        info.rightMargin = 36
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url

        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        // WebKit 打印需要窗口及其运行循环。直接同步 run() 可能阻塞 WebKit 回调。
        let success = await withCheckedContinuation { continuation in
            let callback = PDFPrintCompletion(continuation)
            // AppKit 的异步回调不保证持有 delegate。
            callback.run(operation, for: window)
        }
        guard success else { throw ContentPDFExportError.cannotRender }
    }

    nonisolated private static func savePDFs(_ urls: [URL], to destination: URL) throws {
        if urls.count == 1, let url = urls.first {
            guard let pdf = PDFDocument(url: url), pdf.pageCount > 0 else { throw ContentPDFExportError.cannotRender }
            try Data(contentsOf: url, options: .mappedIfSafe).write(to: destination, options: .atomic)
            return
        }
        let book = PDFDocument()
        for url in urls {
            guard let chapter = PDFDocument(url: url), chapter.pageCount > 0 else {
                throw ContentPDFExportError.cannotRender
            }
            for index in 0..<chapter.pageCount {
                guard let page = chapter.page(at: index) else { throw ContentPDFExportError.cannotRender }
                book.insert(page, at: book.pageCount)
            }
        }
        guard book.pageCount > 0, let data = book.dataRepresentation() else { throw ContentPDFExportError.cannotRender }
        try data.write(to: destination, options: .atomic)
    }
}

@MainActor private final class PDFPrintCompletion: NSObject {
    private let continuation: CheckedContinuation<Bool, Never>
    private var retained: PDFPrintCompletion?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func run(_ operation: NSPrintOperation, for window: NSWindow) {
        retained = self
        operation.runModal(for: window, delegate: self, didRun: #selector(didPrint(_:success:context:)), contextInfo: nil)
    }

    @objc private func didPrint(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        retained = nil
        continuation.resume(returning: success)
    }
}

@MainActor private final class ContentPDFWebRenderer: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    let window: NSWindow
    private var navigation: WKNavigation?
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeout: Task<Void, Never>?

    override init() {
        let frame = NSRect(x: 0, y: 0, width: 595, height: 842)
        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        webView = WKWebView(frame: frame, configuration: ExtensionDocumentWebViewFactory.makeConfiguration())
        super.init()
        window.contentView = webView
        webView.navigationDelegate = self
        webView.appearance = NSAppearance(named: .aqua)
    }

    func load(_ start: (WKWebView) -> WKNavigation?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            guard let navigation = start(webView) else {
                continuation.resume(throwing: ContentPDFExportError.cannotRender)
                return
            }
            self.navigation = navigation
            self.continuation = continuation
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                self?.finish(.failure(URLError(.timedOut)))
                self?.webView.stopLoading()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if navigation == self.navigation { finish(.success(())) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation == self.navigation { finish(.failure(error)) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation == self.navigation { finish(.failure(error)) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(ContentPDFExportError.cannotRender))
    }

    private func finish(_ result: Result<Void, Error>) {
        timeout?.cancel()
        timeout = nil
        navigation = nil
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}
