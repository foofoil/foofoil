import AppKit
import AVFoundation
import Testing
import FoofoilExtensionKit
@testable import foofoil

@MainActor @Suite(.sharedApplicationState)
struct NavigatorFocusTests {
    @Test func sidebarWindowControlsFollowTheirFoilAcrossFocusChanges() {
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let foil = makeWindow()
        let sidebar = makeWindow()
        let other = makeWindow()
        foil.addChildWindow(sidebar, ordered: .above)
        defer {
            foil.removeChildWindow(sidebar)
            sidebar.close()
            foil.close()
            other.close()
        }

        let isActive = NavigatorWindowControls.ButtonStack.isFoilActive
        #expect(isActive(sidebar, foil, true))
        #expect(isActive(sidebar, sidebar, true))
        #expect(!isActive(sidebar, other, true))
        #expect(!isActive(sidebar, foil, false))
        #expect(!isActive(sidebar, nil, true))
        #expect(isActive(foil, foil, true)) // 全屏侧栏直接由主窗承载。
    }

    private func event(_ code: UInt16, modifiers: NSEvent.ModifierFlags = [.function, .numericPad]) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                      timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                      charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    @Test(arguments: [FileListKind.audio, .video]) func mediaRowsTogglePlaybackFromKeyboard(kind: FileListKind) throws {
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        let items = [FileListItem(id: "one", path: "/tmp/one.mp3", displayName: "one"),
                     FileListItem(id: "two", path: "/tmp/two.mp3", displayName: "two")]
        state.fileList = FileListState(kind: kind, items: items, currentID: "one")
        state.builtInNavigatorContributions = [.init(id: AppState.fileListNavigatorID, titleLocalizationKey: "Navigator", style: .flat,
            items: [.init(id: "one", title: "one"), .init(id: "two", title: "two")], selectedItemIDs: ["one"], allowedActions: [.activate])]
        state.activeNavigatorContributionID = AppState.fileListNavigatorID
        state.isNavigatorFocused = true
        var toggled: [UUID] = []
        let observer = NotificationCenter.default.addObserver(forName: .shouldToggleVideoPlayback, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated { if let id = notification.userInfo?["id"] as? UUID, id == state.id { toggled.append(id) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for key: UInt16 in [49, 36, 76] {
            #expect(state.handleNavigatorKeyDown(try event(key, modifiers: [])))
        }
        #expect(toggled == [state.id, state.id, state.id])
        state.isMediaPlaying = true
        #expect(state.performNavigatorMediaPlayback(contributionID: AppState.fileListNavigatorID, itemID: "one", toggle: false))
        #expect(toggled.count == 3)
        state.isMediaPlaying = false
        state.noteUserPausedMediaPlayback()
        #expect(state.performNavigatorMediaPlayback(contributionID: AppState.fileListNavigatorID, itemID: "one", toggle: false))
        #expect(state.resumesMediaPlaybackOnActivation && toggled.count == 4)
        state.isLoading = true
        state.noteUserPausedMediaPlayback()
        #expect(state.performNavigatorMediaPlayback(contributionID: AppState.fileListNavigatorID, itemID: "one", toggle: false))
        #expect(state.resumesMediaPlaybackOnActivation && toggled.count == 4)
        #expect(state.handleNavigatorKeyDown(try event(49, modifiers: [])))
        #expect(!state.resumesMediaPlaybackOnActivation && toggled.count == 4)
        state.isLoading = false
        var activated: [String] = []
        state.builtInNavigatorActionHandler = { activated.append(contentsOf: $0.itemIDs) }
        state.navigatorFocusedItemID = "two"
        state.noteUserPausedMediaPlayback()
        #expect(state.handleNavigatorKeyDown(try event(49, modifiers: [])))
        #expect(activated == ["two"] && state.resumesMediaPlaybackOnActivation)
        state.isNavigatorFocused = false
        #expect(!state.handleNavigatorKeyDown(try event(49, modifiers: [])))
    }

    @Test func directoryTreeDistinguishesMediaFromOtherFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("track.wav")
        let note = root.appendingPathComponent("note.txt")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100))
            buffer.frameLength = 100
            try file.write(from: buffer)
        }
        try Data("note".utf8).write(to: note)
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.openFileCollection([audio, note], roots: [root])
        let session = try #require(state.archiveSession)
        for _ in 0..<300 where session.busy { try await Task.sleep(for: .milliseconds(10)) }
        let media = try #require(session.contribution.items.first { $0.title == "track.wav" })
        let text = try #require(session.contribution.items.first { $0.title == "note.txt" })
        #expect(session.isMediaEntry(media.id))
        #expect(!session.isMediaEntry(text.id))
        #expect(!state.performNavigatorMediaPlayback(contributionID: session.navigatorContributionID, itemID: text.id, toggle: true))
        #expect(state.performNavigatorMediaPlayback(contributionID: session.navigatorContributionID, itemID: media.id, toggle: false))
        #expect(session.selectedID == media.id)
        let preview = try #require(session.preview)
        for _ in 0..<300 where !preview.isAudioDocument || preview.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(preview.isAudioDocument)
        #expect(!preview.isLoading)
        state.isNavigatorFocused = true
        state.navigatorFocusedItemID = media.id
        var toggled: [UUID] = []
        let observer = NotificationCenter.default.addObserver(forName: .shouldToggleVideoPlayback, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated { if let id = notification.userInfo?["id"] as? UUID, id == preview.id { toggled.append(id) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        #expect(state.handleNavigatorKeyDown(try event(49, modifiers: [])))
        #expect(state.handleNavigatorKeyDown(try event(36, modifiers: [])))
        #expect(toggled == [preview.id, preview.id])
    }

    @Test func appleMusicQueueUsesTheSamePlaybackKeys() throws {
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.builtInNavigatorContributions = [.init(id: AppleMusicNavigator.contributionID, titleLocalizationKey: "Music Queue", style: .flat,
            items: [.init(id: "one", title: "one"), .init(id: "two", title: "two")], selectedItemIDs: ["one"], allowedActions: [.activate])]
        state.activeNavigatorContributionID = AppleMusicNavigator.contributionID
        state.isNavigatorFocused = true
        var toggled: [UUID] = []
        let observer = NotificationCenter.default.addObserver(forName: .shouldToggleVideoPlayback, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated { if let id = notification.userInfo?["id"] as? UUID, id == state.id { toggled.append(id) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        #expect(state.handleNavigatorKeyDown(try event(49, modifiers: [])))
        #expect(state.handleNavigatorKeyDown(try event(36, modifiers: [])))
        #expect(toggled == [state.id, state.id])
        var activated: [String] = []
        state.builtInNavigatorActionHandler = { activated.append(contentsOf: $0.itemIDs) }
        state.navigatorFocusedItemID = "two"
        #expect(state.handleNavigatorKeyDown(try event(36, modifiers: [])))
        #expect(activated == ["two"])
    }

    @Test func archiveMediaPlaybackIntentSurvivesExtraction() async throws {
        let fixture = try ArchiveTests.Fixture([("track.mp3", Data()), ("note.txt", Data("note".utf8))])
        defer { fixture.remove() }
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.openFile(url: fixture.url)
        let session = try #require(state.archiveSession)
        for _ in 0..<300 where session.busy { try await Task.sleep(for: .milliseconds(10)) }
        let track = try #require(session.contribution.items.first { $0.title == "track.mp3" })
        session.select(track.id)
        #expect(session.busy)
        state.isNavigatorFocused = true
        state.navigatorFocusedItemID = track.id
        #expect(state.handleNavigatorKeyDown(try event(49, modifiers: [])))
        for _ in 0..<300 where session.busy { try await Task.sleep(for: .milliseconds(10)) }
        let preview = try #require(session.preview)
        #expect(!preview.resumesMediaPlaybackOnActivation)
    }

    @Test func arrowsFollowVisibleRowsOnlyWhileSidebarFocused() throws {
        let state = AppState(isIncognito: true)
        state.builtInNavigatorContributions = [.init(id: "test.tree", titleLocalizationKey: "Navigator", style: .outline,
            items: [.init(id: "folder", title: "Folder"), .init(id: "a", parentID: "folder", title: "A"),
                    .init(id: "b", parentID: "folder", title: "B"), .init(id: "last", title: "Last")],
            selectedItemIDs: ["folder"])]
        var activated: [String] = []
        state.builtInNavigatorActionHandler = { action in activated.append(contentsOf: action.itemIDs) }
        #expect(!state.handleNavigatorKeyDown(try event(125)))
        #expect(activated.isEmpty)
        state.isNavigatorFocused = true
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(activated == ["last"])
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(activated == ["last"])
        state.navigatorFocusedItemID = "folder"
        #expect(state.handleNavigatorKeyDown(try event(124)))
        #expect(state.expandedNavigatorItemIDs.contains("folder"))
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(activated.last == "a")
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(activated.last == "b")
        #expect(state.handleNavigatorKeyDown(try event(123)))
        #expect(state.navigatorFocusedItemID == "folder")
        #expect(state.handleNavigatorKeyDown(try event(123)))
        #expect(!state.expandedNavigatorItemIDs.contains("folder"))
        for key: UInt16 in [124, 36, 76] {
            state.expandedNavigatorItemIDs = []
            state.navigatorFocusedItemID = "folder"
            #expect(state.handleNavigatorKeyDown(try event(key)))
            #expect(state.expandedNavigatorItemIDs.contains("folder"))
            #expect(state.handleNavigatorKeyDown(try event(key)))
            #expect(state.navigatorFocusedItemID == "a")
        }
        state.isNavigatorFocused = false
        #expect(!state.handleNavigatorKeyDown(try event(125)))
    }

    @Test func groupedFileListCanMovePastGroupWithoutOpeningIt() throws {
        let state = AppState(isIncognito: true)
        state.builtInNavigatorContributions = [.init(id: AppState.fileListNavigatorID, titleLocalizationKey: "Navigator", style: .outline,
            items: [.init(id: "first", title: "First"), .init(id: "group", title: "Group"),
                    .init(id: "track", parentID: "group", title: "Track")], selectedItemIDs: ["first"])]
        state.expandedNavigatorItemIDs = ["group"]
        state.isNavigatorFocused = true
        var activated: [String] = []
        state.builtInNavigatorActionHandler = { action in activated.append(contentsOf: action.itemIDs) }
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(state.navigatorFocusedItemID == "group" && activated.isEmpty)
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(activated == ["track"])
        #expect(!state.handleNavigatorKeyDown(try event(125, modifiers: .command)))
        state.isNavigatorSearchActive = true
        #expect(!state.handleNavigatorKeyDown(try event(126)))
    }

    @Test func pdfThumbnailsNavigateGridAndChangePage() throws {
        let state = AppState(isIncognito: true)
        state.builtInNavigatorContributions = [.init(id: PDFNavigator.pagesID, titleLocalizationKey: "Pages", style: .flat,
            items: (0..<8).map { .init(id: "page-\($0)", title: "\($0)") },
            selectedItemIDs: ["page-0"], allowedActions: [.activate])]
        state.isNavigatorFocused = true
        state.pdfThumbnailColumnCount = 3
        var activated: [String] = []
        state.builtInNavigatorActionHandler = { activated.append(contentsOf: $0.itemIDs) }
        #expect(state.handleNavigatorKeyDown(try event(124)))
        #expect(state.navigatorFocusedItemID == "page-1")
        #expect(state.handleNavigatorKeyDown(try event(45, modifiers: .control)))
        #expect(state.navigatorFocusedItemID == "page-4")
        #expect(state.handleNavigatorKeyDown(try event(11, modifiers: .control)))
        #expect(state.navigatorFocusedItemID == "page-3")
        #expect(state.handleNavigatorKeyDown(try event(35, modifiers: .control)))
        #expect(state.navigatorFocusedItemID == "page-0")
        #expect(state.handleNavigatorKeyDown(try event(3, modifiers: .control)))
        #expect(state.navigatorFocusedItemID == "page-1")
        #expect(activated == ["page-1", "page-4", "page-3", "page-0", "page-1"])
        #expect(state.handleNavigatorKeyDown(try event(36, modifiers: [])))
        #expect(activated.last == "page-1")
        #expect(!state.handleNavigatorKeyDown(try event(3, modifiers: .command)))
    }

    @Test func archiveTreeUsesFocusAndDoesNotReadCollapsedChildren() async throws {
        let fixture = try ArchiveTests.Fixture([("folder/a.txt", Data("A".utf8)), ("folder/b.txt", Data("B".utf8))])
        defer { fixture.remove() }
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.openFile(url: fixture.url)
        let archive = try #require(state.archiveSession)
        for _ in 0..<300 where archive.busy { try await Task.sleep(for: .milliseconds(10)) }
        let folder = try #require(archive.index?.entries.first { $0.path == "folder" })
        archive.select(folder.id)
        #expect(!state.handleNavigatorKeyDown(try event(125)))
        state.isNavigatorFocused = true
        #expect(state.handleNavigatorKeyDown(try event(124)))
        #expect(state.expandedNavigatorItemIDs.contains(folder.id))
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(archive.selected?.name == "a.txt")
        #expect(state.handleNavigatorKeyDown(try event(125)))
        #expect(archive.selected?.name == "b.txt")
        #expect(state.handleNavigatorKeyDown(try event(126)))
        #expect(archive.selected?.name == "a.txt")
        for key: UInt16 in [124, 36, 76] {
            state.expandedNavigatorItemIDs.remove(folder.id)
            archive.select(folder.id)
            #expect(state.handleNavigatorKeyDown(try event(key)))
            #expect(state.expandedNavigatorItemIDs.contains(folder.id))
            #expect(state.handleNavigatorKeyDown(try event(key)))
            #expect(archive.selected?.name == "a.txt")
        }
    }

    @Test func inactiveSelectionUsesNeutralSystemColorInBothAppearances() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            var color: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                color = NSColor.unemphasizedSelectedContentBackgroundColor.usingColorSpace(.deviceRGB)
            }
            let resolved = try #require(color)
            let components = [resolved.redComponent, resolved.greenComponent, resolved.blueComponent]
            #expect((components.max()! - components.min()!) < 0.03)
            #expect(resolved.alphaComponent == 1)
        }
    }

    @Test func sharedFieldEditorBelongsToItsSidebarSearchField() {
        let state = AppState(isIncognito: true)
        let host = NavigatorHostingView(appState: state)
        let field = NavigatorSearchTestField(frame: .zero)
        host.addSubview(field)
        let editor = NSTextView()
        editor.isFieldEditor = true
        editor.delegate = field
        #expect(NavigatorHostingView.enclosing(editor) === host)
    }

    @Test func nativeResponderTracksSidebarAndContentWithinSameWindow() throws {
        let state = AppState(isIncognito: true)
        let panel = NavigatorFocusTestWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let host = NavigatorHostingView(appState: state, isFullScreenOverlay: true)
        host.frame = NSRect(x: 0, y: 0, width: 180, height: 300)
        let content = FocusableContent(frame: NSRect(x: 180, y: 0, width: 220, height: 300))
        container.addSubview(host)
        container.addSubview(content)
        panel.contentView = container
        defer { panel.close() }
        #expect(panel.makeFirstResponder(host))
        panel.synchronizeNavigatorFocus(state)
        #expect(state.isNavigatorFocused)
        #expect(NavigatorHostingView.enclosing(host) === host)
        #expect(panel.makeFirstResponder(content))
        panel.synchronizeNavigatorFocus(state)
        #expect(!state.isNavigatorFocused)
        #expect(panel.makeFirstResponder(host))
        panel.synchronizeNavigatorFocus(state)
        #expect(panel.isKeyWindow)
        #expect(state.isNavigatorFocused, "Responder: \(String(describing: panel.firstResponder))")
        panel.isTestKeyWindow = false
        panel.synchronizeNavigatorFocus(state)
        #expect(!state.isNavigatorFocused)
    }
}

@MainActor private final class FocusableContent: NSView {
    override var acceptsFirstResponder: Bool { true }
}

/// 测试宿主可能不在前台；固定 key 状态，验证实际 responder 子树而不争夺系统焦点。
@MainActor private final class NavigatorFocusTestWindow: NSWindow {
    var isTestKeyWindow = true
    override var isKeyWindow: Bool { isTestKeyWindow }
}

@MainActor private final class NavigatorSearchTestField: NSTextField, NSTextViewDelegate {}
