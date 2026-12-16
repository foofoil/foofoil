import AppKit
import AVFoundation
import Testing
@testable import foofoil

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct FoilLifetimeTests {
    @Test func closeReleasesCameraAndDiscardsLateFrames() async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        weak var camera: CameraCaptureController?
        weak var session: AVCaptureSession?
        do {
            let model = AppState(isIncognito: true)
            model.isCamera = true
            let capture = CameraCaptureController()
            model.cameraController = capture
            camera = capture
            session = capture.session
            // 直接注入测试帧，不申请摄像头权限，也不启动采集设备。
            var buffer: CVPixelBuffer?
            try #require(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
            let frame = try #require(buffer)
            let foil = delegate.showNewWindow(with: model)
            capture.acceptFrame(frame)
            foil.window?.contentView?.layoutSubtreeIfNeeded()
            #expect(capture.hasFrame)
            autoreleasepool { foil.close() }
            #expect(!capture.hasFrame)
            capture.acceptFrame(frame)
            #expect(!capture.hasFrame)
        }
        for _ in 0..<250 {
            if camera == nil && session == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(camera == nil)
        #expect(session == nil)
    }

    @Test(arguments: [false, true])
    func closeReleasesContent(web: Bool) async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        weak var controller: FloatingWindowController?
        weak var state: AppState?
        weak var content: NSView?

        func findContent(in view: NSView) -> NSView? {
            if web ? view is NonMenuWebView : view is MarkdownNSTextView { return view }
            for child in view.subviews {
                if let found = findContent(in: child) { return found }
            }
            return nil
        }

        do {
            let model = AppState(isIncognito: true)
            if web {
                model.webURL = URL(string: "about:blank")
            } else {
                model.originalImageName = "example.md"
                model.text = "# Example"
                model.isMarkdownPreview = true
            }
            let foil = delegate.showNewWindow(with: model)
            let window = try #require(foil.window)
            defer {
                autoreleasepool { foil.close() }
                #expect(window.contentView == nil)
            }
            controller = foil
            state = model
            let host = try #require(window.contentView)
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                content = findContent(in: host)
                if content != nil && (!web || model.agentWebLoadFinished) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(content != nil)
            if web { try #require(model.agentWebLoadFinished) }
            // 等待窗口注册后的 SwiftUI 菜单刷新，立即关闭会漏掉菜单对控制器的引用。
            try await Task.sleep(for: .milliseconds(500))
        }

        // WebKit 在关窗后仍可能短暂持有视图，释放后即结束等待。
        for _ in 0..<250 {
            if controller == nil && state == nil && content == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller == nil)
        #expect(content == nil)
        #expect(state == nil)
    }
}
