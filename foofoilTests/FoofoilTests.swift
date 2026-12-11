//
//  FoofoilTests.swift
//  foofoilTests
//
//  Created by tolg on 2026/7/6.
//

import Testing
import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import UniformTypeIdentifiers
import SwiftUI
@testable import foofoil
import FoofoilExtensionKit

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct HistorySearchTests {
    private func repository() throws -> (HistoryRepository, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite3")), directory)
    }

    @Test func bulkHistoryRemovalPreservesOtherRecordsAndRemovesSearchIndex() async throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let removed = WindowConfig(id: UUID(), text: "Delete matching archive")
        let preserved = WindowConfig(id: UUID(), text: "Keep matching archive")
        #expect(repository.upsert(removed))
        #expect(repository.upsert(preserved))
        #expect(repository.remove(ids: [removed.id]))
        #expect(repository.config(id: removed.id) == nil)
        #expect(repository.config(id: preserved.id) != nil)
        let results = await repository.search("matching")
        #expect(results.map(\.id) == [preserved.id])
    }

    @Test func createsSQLiteDatabaseAndDoesNotImportLegacyHistory() throws {
        let legacy = try JSONEncoder().encode([WindowConfig(id: UUID(), text: "不应导入")])
        UserDefaults.standard.set(legacy, forKey: "historyConfigs")
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(repository.initializationError == nil)
        #expect(repository.recent().isEmpty)
        #expect(UserDefaults.standard.object(forKey: "historyConfigs") == nil)
    }

    @Test func searchesChineseSubstringAndRanksExactTitleFirst() async throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bodyID = UUID()
        let titleID = UUID()
        #expect(repository.upsert(WindowConfig(id: bodyID, originalImageName: "项目笔记", text: "这里记录历史记录搜索的实现细节")))
        #expect(repository.upsert(WindowConfig(id: titleID, originalImageName: "记录搜索", text: "其他内容")))

        let results = await repository.search("记录搜索")
        #expect(results.map(\.id).contains(bodyID))
        #expect(results.first?.id == titleID)
    }

    @Test func webHistorySearchMatchesHostAndPathOnly() async throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        #expect(repository.upsert(WindowConfig(
            id: id,
            webURLString: "https://example.com/guide/start?token=secret#intro",
            originalImageName: "Docs",
            contentKind: .web
        )))

        #expect((await repository.search("example.com/guide")).map(\.id) == [id])
        #expect((await repository.search("guide/start")).map(\.id) == [id])
        #expect((await repository.search("https")).isEmpty)
        #expect((await repository.search("token=secret")).isEmpty)
        #expect((await repository.search("intro")).isEmpty)
    }

    @Test func supportsMultiKeywordAcrossDifferentChunksAndCascadingDelete() async throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        #expect(repository.upsert(WindowConfig(id: id, originalImageName: "Swift 资料", text: "数据库索引")))

        #expect((await repository.search("Swift 索引")).first?.id == id)
        repository.remove(id: id)
        #expect((await repository.search("索引")).isEmpty)
        #expect(repository.rebuildSearchIndex())
        #expect(repository.searchDatabaseSize > 0)
    }

    @Test func unchangedTextKeepsSearchIndexWithoutReindexing() async throws {
        // 正文未变时保存只刷新元数据：索引分块必须保留，同时新正文仍会被重建。
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let config = WindowConfig(id: id, originalImageName: "笔记", text: "第一版正文包含索引关键词")
        #expect(repository.upsert(config))
        #expect((await repository.search("索引关键词")).first?.id == id)

        // 同一正文反复保存（关闭窗口、移动位置、改样式都会走到这里）。
        var metadataOnly = config
        metadataOnly.isPinned = true
        metadataOnly.windowFrame = "frame"
        #expect(repository.upsert(metadataOnly))
        #expect(repository.upsert(metadataOnly))
        #expect((await repository.search("索引关键词")).first?.id == id)

        // 正文变化后旧内容必须消失，新内容可检索。
        var updated = metadataOnly
        updated.text = "第二版正文包含替换词"
        #expect(repository.upsert(updated))
        #expect((await repository.search("索引关键词")).isEmpty)
        #expect((await repository.search("替换词")).first?.id == id)

        // 改名会重建标题索引，正文检索不受影响。
        repository.rename(id: id, title: "新标题")
        #expect((await repository.search("替换词")).first?.id == id)
        #expect((await repository.search("新标题")).first?.id == id)
    }

    @Test func repeatedLocalSourceKeepsSingleHistoryItem() throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fingerprint = "file:/tmp/repeated-reference.png"
        let firstID = UUID()
        let secondID = UUID()

        #expect(repository.upsert(WindowConfig(id: firstID, imagePath: "/tmp/cache-a.png", originalImageName: "reference.png", contentKind: .image, sourceFingerprint: fingerprint)))
        #expect(repository.upsert(WindowConfig(id: secondID, imagePath: "/tmp/cache-b.png", originalImageName: "reference.png", contentKind: .image, sourceFingerprint: fingerprint)))

        let history = repository.recent()
        #expect(history.count == 1)
        #expect(history.first?.id == secondID)
        #expect(history.first?.sourceFingerprint == fingerprint)
    }

    @Test func recentHistoryReadDoesNotDeleteMissingFiles() throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }

        // 一条源文件缺失的视频历史与一条源文件存在的视频历史
        let missingID = UUID()
        #expect(repository.upsert(WindowConfig(
            id: missingID,
            imagePath: "/tmp/foofoil-definitely-missing-\(UUID().uuidString).mp4",
            originalImageName: "gone.mp4",
            contentKind: .video
        )))
        let existingURL = directory.appendingPathComponent("present.m4v")
        try Data("fake video".utf8).write(to: existingURL)
        let existingID = UUID()
        #expect(repository.upsert(WindowConfig(
            id: existingID,
            imagePath: existingURL.path,
            originalImageName: "present.m4v",
            contentKind: .video
        )))

        let recent = repository.recent()
        #expect(recent.contains(where: { $0.id == missingID }))
        #expect(recent.contains(where: { $0.id == existingID }))
        // 缺失源文件的记录已被物理移除
        #expect(repository.config(id: missingID) != nil)
    }

    @Test func recentHistoryKeepsVideoEntriesWithResolvableBookmark() throws {
        let (repository, directory) = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }

        // 源文件存在但记录的路径已变化：书签仍能解析出文件（模拟文件被移动后书签找回）
        let realFileURL = directory.appendingPathComponent("moved.mp4")
        try Data("fake video".utf8).write(to: realFileURL)
        let bookmark = try #require(AppState.makeSecurityScopedBookmark(for: realFileURL))

        let bookmarkedID = UUID()
        #expect(repository.upsert(WindowConfig(
            id: bookmarkedID,
            imagePath: "/tmp/foofoil-stale-path-\(UUID().uuidString).mp4",
            originalImageName: "moved.mp4",
            contentKind: .video,
            videoBookmark: bookmark
        )))

        // 无书签且路径不存在的记录仍然被移除
        let missingID = UUID()
        #expect(repository.upsert(WindowConfig(
            id: missingID,
            imagePath: "/tmp/foofoil-definitely-missing-\(UUID().uuidString).mp4",
            originalImageName: "gone.mp4",
            contentKind: .video
        )))

        let recent = repository.recent()
        #expect(recent.contains(where: { $0.id == bookmarkedID }))
        #expect(recent.contains(where: { $0.id == missingID }))
    }
}

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct FoofoilTests {

    @Test func testLoadingHistoryKeepsOriginalIdentifier() {
        let historyID = UUID()
        let state = AppState()

        state.loadConfig(WindowConfig(id: historyID, text: "历史内容"))

        #expect(state.id == historyID)
    }

    @Test func testVideoFileTypeDetection() {
        #expect(AppState.isVideoFileName("movie.mp4"))
        #expect(AppState.isVideoFileName("clip.MOV"))
        #expect(AppState.isVideoFileName("recording.m4v"))
        #expect(!AppState.isVideoFileName("photo.png"))
        #expect(!AppState.isVideoFileName("note.txt"))
        #expect(!AppState.isVideoFileName("document.pdf"))
        #expect(!AppState.isVideoFileName("noextension"))
    }

    @Test func testAudioFileTypeDetection() {
        #expect(AppState.isAudioFileName("song.mp3"))
        #expect(AppState.isAudioFileName("track.M4A"))
        #expect(AppState.isAudioFileName("clip.wav"))
        #expect(AppState.isAudioFileName("sound.aiff"))
        #expect(AppState.isAudioFileName("loop.caf"))
        #expect(!AppState.isAudioFileName("movie.mp4"))
        #expect(!AppState.isAudioFileName("clip.MOV"))
        #expect(!AppState.isAudioFileName("photo.png"))
        #expect(!AppState.isAudioFileName("note.txt"))
        #expect(!AppState.isAudioFileName("noextension"))
    }

    @Test func testHistoryContentKindInfersVideo() {
        let video = WindowConfig(id: UUID(), imagePath: "/tmp/sample.mp4", originalImageName: "sample.mp4")
        #expect(HistoryContentKind.infer(from: video) == .video)

        let image = WindowConfig(id: UUID(), imagePath: "/tmp/sample.png", originalImageName: "sample.png")
        #expect(HistoryContentKind.infer(from: image) == .image)

        let pdf = WindowConfig(id: UUID(), imagePath: "/tmp/doc.pdf", originalImageName: "doc.pdf")
        #expect(HistoryContentKind.infer(from: pdf) == .pdf)
    }

    @Test func testHistoryContentKindInfersAudio() {
        let audio = WindowConfig(id: UUID(), imagePath: "/tmp/sample.mp3", originalImageName: "sample.mp3")
        #expect(HistoryContentKind.infer(from: audio) == .audio)
        #expect(HistoryContentKind.audio.symbolName == "music.note")
    }

    @Test func testOpenedVideoKeepsOriginalFileWithoutCaching() throws {
        // 视频不复制到缓存目录，历史记录仅保存原始路径
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-video-source-\(UUID().uuidString).mp4")
        try Data("fake video".utf8).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let state = AppState()
        state.openVideo(url: sourceURL)

        #expect(state.isVideoDocument)
        #expect(state.imageURL == sourceURL)
        #expect(state.imageURL?.lastPathComponent.hasPrefix("cached_image") == false)

        let config = try #require(SettingsStore.shared.historyConfigs.first(where: { $0.id == state.id }))
        #expect(config.contentKind == .video)
        #expect(config.imagePath == sourceURL.path)

        // 从历史中移除时不得删除用户原始视频文件
        HistoryManager.shared.removeFromHistory(config)
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    @Test func testOriginalFileBookmarkPersistsWithoutSandboxAuthorization() throws {
        let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-bookmark-\(UUID()).txt")
        try Data("ordinary file reference".utf8).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let state = AppState(isIncognito: true)
        state.retainFileAccess(to: sourceURL)
        let bookmark = try #require(state.videoBookmarkData)
        #expect(AppState.resolveVideoBookmark(bookmark)?.resolvingSymlinksInPath() == sourceURL.resolvingSymlinksInPath())
        let config = WindowConfig(id: state.id, textPath: sourceURL.path, videoBookmark: bookmark)
        let restored = try JSONDecoder().decode(WindowConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.videoBookmark == bookmark)
        #expect(AppState.resolveVideoBookmark(try #require(restored.videoBookmark))?.resolvingSymlinksInPath() == sourceURL.resolvingSymlinksInPath())
    }

    @Test func testOpenedAudioKeepsOriginalFileWithoutCaching() throws {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-source-\(UUID().uuidString).mp3")
        try Data("fake audio".utf8).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let state = AppState()
        state.openAudio(url: sourceURL)

        #expect(state.isAudioDocument)
        #expect(state.isExternalMediaDocument)
        #expect(state.imageURL == sourceURL)
        #expect(state.imageURL?.lastPathComponent.hasPrefix("cached_image") == false)

        let config = try #require(SettingsStore.shared.historyConfigs.first(where: { $0.id == state.id }))
        #expect(config.contentKind == .audio)
        #expect(config.imagePath == sourceURL.path)

        HistoryManager.shared.removeFromHistory(config)
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    @Test func testOpenedAudioCreatesSecurityScopedBookmark() throws {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-bookmark-\(UUID().uuidString).m4a")
        try Data("fake audio".utf8).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let state = AppState()
        state.openAudio(url: sourceURL)

        let bookmark = try #require(state.videoBookmarkData)
        let resolvedURL = try #require(AppState.resolveVideoBookmark(bookmark))
        #expect(resolvedURL.resolvingSymlinksInPath() == sourceURL.resolvingSymlinksInPath())

        let config = state.toConfig()
        #expect(config.contentKind == .audio)
        #expect(config.videoBookmark == bookmark)

        let restored = AppState(config: config)
        #expect(restored.imageURL?.resolvingSymlinksInPath() == sourceURL.resolvingSymlinksInPath())
        #expect(restored.isAudioDocument)
        #expect(restored.videoBookmarkData != nil)

        if let saved = SettingsStore.shared.historyConfigs.first(where: { $0.id == state.id }) {
            HistoryManager.shared.removeFromHistory(saved)
        }
    }

    @Test func testAudioSidecarCoverReadsAfterHistoryRestore() throws {
        // 同目录封面直接读取，重开历史无需目录授权。
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioURL = directory.appendingPathComponent("song.mp3")
        try Data("fake audio".utf8).write(to: audioURL)
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.red.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 16, height: 16)).fill()
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        try jpeg.write(to: directory.appendingPathComponent("cover.jpg"))

        let state = AppState()
        state.openAudio(url: audioURL)
        #expect(try #require(AudioMetadataLoader.sidecarCoverImageAndURL(for: audioURL)).url
            == directory.appendingPathComponent("cover.jpg"))

        let config = state.toConfig()

        // 模拟重启后仍可直接读取同目录封面。
        let restored = AppState(config: config)
        #expect(restored.imageURL?.resolvingSymlinksInPath() == audioURL.resolvingSymlinksInPath())
        #expect(AudioMetadataLoader.sidecarCoverImage(for: audioURL) != nil)

        if let saved = SettingsStore.shared.historyConfigs.first(where: { $0.id == state.id }) {
            HistoryManager.shared.removeFromHistory(saved)
        }
    }

    @Test func droppedImageBecomesAudioCoverAndRestoresFromHistory() throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-cover-drop-\(UUID().uuidString).mp3")
        try Data("fake audio".utf8).write(to: audioURL)
        let cover = try writeTestPNG(name: "audio-cover.png")
        let replacement = try writeTestPNG(name: "audio-cover-replacement.png")
        defer {
            try? FileManager.default.removeItem(at: audioURL)
            try? FileManager.default.removeItem(at: cover)
            try? FileManager.default.removeItem(at: replacement)
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openAudio(url: audioURL)
        #expect(!state.hasDisplayedAudioCover)
        #expect(state.handleDroppedFileURLs([cover]))
        #expect(state.isAudioDocument)
        #expect(state.imageURL == audioURL)
        let firstCover = try #require(state.customCoverURL)
        #expect(firstCover.lastPathComponent.hasPrefix("cached_cover_"))
        #expect(state.customCoverImage != nil)
        #expect(state.hasDisplayedAudioCover)
        #expect(state.toConfig().customCoverPath == firstCover.path)

        #expect(!state.applyAudioCover(from: replacement, replacingExisting: false))
        #expect(state.customCoverURL == firstCover)

        #expect(state.applyAudioCover(from: replacement, replacingExisting: true))
        let replacedCover = try #require(state.customCoverURL)
        #expect(replacedCover.lastPathComponent.hasPrefix("cached_cover_"))
        #expect(state.toConfig().customCoverPath == replacedCover.path)
        #expect(state.customCoverImage != nil)

        let saved = state.toConfig()
        state.openAudio(url: audioURL)
        #expect(state.customCoverURL == nil)

        let restored = AppState(config: saved)
        defer {
            restored.stopVideoAccess()
            HistoryManager.shared.removeFromHistory(restored.toConfig())
        }
        #expect(restored.customCoverURL == replacedCover)
        #expect(restored.customCoverImage != nil)
        #expect(restored.isAudioDocument)
    }

    @Test func replacingAudioCoverPostsNewArtworkAspect() throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-cover-aspect-\(UUID().uuidString).mp3")
        try Data("fake audio".utf8).write(to: audioURL)
        let cover = try writeTestPNG(name: "wide-cover.png", size: NSSize(width: 90, height: 50))
        defer {
            try? FileManager.default.removeItem(at: audioURL)
            try? FileManager.default.removeItem(at: cover)
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openAudio(url: audioURL)

        var receivedSize: NSSize?
        var preserveDisplayArea = false
        let observer = NotificationCenter.default.addObserver(
            forName: .mediaPresentationSizeDidChange,
            object: nil,
            queue: nil
        ) { notification in
            guard let id = notification.userInfo?["id"] as? UUID, id == state.id else { return }
            receivedSize = notification.userInfo?["size"] as? NSSize
            preserveDisplayArea = notification.userInfo?["preserveDisplayArea"] as? Bool == true
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        #expect(state.applyAudioCover(from: cover))
        let size = try #require(receivedSize)
        #expect(abs(size.width / size.height - 90.0 / 50.0) < 0.001)
        #expect(preserveDisplayArea)
        let artwork = try #require(state.customCoverImage)
        let artworkSize = try #require(AudioMetadataLoader.layoutSize(artwork))
        #expect(abs(artworkSize.width / artworkSize.height - 90.0 / 50.0) < 0.001)
        let presented = AudioMetadataLoader.presentationSize(for: state.overlayCustomCover(AudioTrackInfo.fallback(fileName: "song.mp3")))
        #expect(abs(presented.width / presented.height - 90.0 / 50.0) < 0.001)
    }

    @Test func audioListDropUsesImageAsCoverAndKeepsTracks() throws {
        let firstAudio = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-list-cover-a-\(UUID().uuidString).mp3")
        let secondAudio = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-list-cover-b-\(UUID().uuidString).mp3")
        try Data("a".utf8).write(to: firstAudio)
        try Data("b".utf8).write(to: secondAudio)
        let cover = try writeTestPNG(name: "list-cover.png")
        defer {
            try? FileManager.default.removeItem(at: firstAudio)
            try? FileManager.default.removeItem(at: secondAudio)
            try? FileManager.default.removeItem(at: cover)
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openAudio(url: firstAudio)
        #expect(state.handleDroppedFileURLs([cover, secondAudio]))
        #expect(state.fileList == nil)
        #expect(state.customCoverURL != nil)
        #expect(TestFileIdentity.equals(state.imageURL, firstAudio))
    }

    @Test func blankDropStillOpensImageInsteadOfAudioCover() throws {
        let image = try writeTestPNG(name: "blank-image.png")
        defer { try? FileManager.default.removeItem(at: image) }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        #expect(state.handleDroppedFileURLs([image]))
        #expect(!state.isAudioDocument)
        #expect(state.customCoverURL == nil)
        #expect(state.imageURL != nil)
    }

    @Test func customCoverPathRoundTripsThroughHistoryDatabase() throws {
        let databaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-custom-cover-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let repository = HistoryRepository(databaseURL: databaseDirectory.appendingPathComponent("history.sqlite3"))

        let coverPath = databaseDirectory.appendingPathComponent("cached_cover.png").path
        let id = UUID()
        #expect(repository.upsert(WindowConfig(
            id: id,
            imagePath: databaseDirectory.appendingPathComponent("song.mp3").path,
            originalImageName: "song.mp3",
            contentKind: .audio,
            customCoverPath: coverPath
        )))

        let stored = try #require(repository.config(id: id))
        #expect(stored.customCoverPath == coverPath)

        let legacy = WindowConfig(id: UUID(), originalImageName: "song.mp3")
        let data = try JSONEncoder().encode(legacy)
        #expect(try JSONDecoder().decode(WindowConfig.self, from: data).customCoverPath == nil)
    }

    /// 扩展文档的正文缩放与阅读位置必须经历史库往返；此前无对应列被静默丢弃，
    /// 导致重开历史后字号回到默认、滚动位置丢失。
    @Test func documentZoomAndScrollRoundTripThroughHistoryDatabase() throws {
        let databaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-doc-scroll-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: databaseDirectory) }
        let repository = HistoryRepository(databaseURL: databaseDirectory.appendingPathComponent("history.sqlite3"))

        let id = UUID()
        #expect(repository.upsert(WindowConfig(
            id: id,
            originalImageName: "book.epub",
            contentKind: .extensionContent,
            documentZoom: 1.5,
            extensionID: "app.foofoil.extension.ebook",
            documentScrollFile: "chapter-0003.html",
            documentScrollFraction: 0.42
        )))

        var stored = try #require(repository.config(id: id))
        #expect(stored.documentZoom == 1.5)
        #expect(stored.documentScrollFile == "chapter-0003.html")
        #expect(stored.documentScrollFraction == 0.42)

        // 更新阅读进度后覆盖同一行。
        #expect(repository.upsert(WindowConfig(
            id: id,
            originalImageName: "book.epub",
            contentKind: .extensionContent,
            documentZoom: 1.25,
            extensionID: "app.foofoil.extension.ebook",
            documentScrollFile: "chapter-0005.html",
            documentScrollFraction: 0.1
        )))
        stored = try #require(repository.config(id: id))
        #expect(stored.documentZoom == 1.25)
        #expect(stored.documentScrollFile == "chapter-0005.html")
        #expect(stored.documentScrollFraction == 0.1)

        // 无阅读位置时字段为空，不影响读取。
        let plain = UUID()
        #expect(repository.upsert(WindowConfig(
            id: plain,
            originalImageName: "note.txt",
            contentKind: .note
        )))
        let plainStored = try #require(repository.config(id: plain))
        #expect(plainStored.documentZoom == 1.0)
        #expect(plainStored.documentScrollFile == nil)
        #expect(plainStored.documentScrollFraction == nil)
    }

    @Test func testCanOpenFileAcceptsAudioCandidates() throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-canopen-\(UUID().uuidString).mp3")
        try Data("fake audio".utf8).write(to: audioURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let state = AppState()
        #expect(state.canOpenFile(url: audioURL))
    }

    @Test func testAudioSidecarCoverPrefersMatchingBasename() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-audio-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioURL = directory.appendingPathComponent("song.mp3")
        try Data("fake audio".utf8).write(to: audioURL)

        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.red.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 16, height: 16)).fill()
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))

        let matchingCover = directory.appendingPathComponent("song.jpg")
        let genericCover = directory.appendingPathComponent("cover.jpg")
        try jpeg.write(to: genericCover)
        try jpeg.write(to: matchingCover)

        #expect(AudioMetadataLoader.sidecarCoverURL(for: audioURL) == matchingCover)
        #expect(AudioMetadataLoader.sidecarCoverImage(for: audioURL) != nil)
    }

    @Test func imageLayoutSizePrefersPointSizeOverPixels() throws {
        let image = NSImage(size: NSSize(width: 100, height: 50))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 400,
            pixelsHigh: 200,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        image.addRepresentation(rep)

        #expect(AudioMetadataLoader.reliableImageSize(image) == NSSize(width: 400, height: 200))
        #expect(AudioMetadataLoader.layoutSize(image) == NSSize(width: 100, height: 50))

        let invalidPointSize = NSImage(size: .zero)
        invalidPointSize.addRepresentation(rep)
        #expect(AudioMetadataLoader.layoutSize(invalidPointSize) == NSSize(width: 400, height: 200))
    }

    @Test func testAudioPresentationSizeUsesArtworkAspect() {
        let image = NSImage(size: NSSize(width: 600, height: 400))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()

        var info = AudioTrackInfo.fallback(fileName: "song.mp3")
        info.artwork = image
        let size = AudioMetadataLoader.presentationSize(for: info)
        #expect(abs(size.width / size.height - 1.5) < 0.001)

        let empty = AudioTrackInfo.fallback(fileName: "plain.wav")
        #expect(AudioMetadataLoader.presentationSize(for: empty) == AudioTrackInfo.fallbackPresentationSize)
    }

    @Test func testAudioInitialWindowSizeDoesNotExceed500() {
        let square = AudioTrackInfo.initialWindowSize(for: NSSize(width: 2000, height: 2000), inset: 0)
        #expect(square.width == AudioTrackInfo.initialWindowMaxLength)
        #expect(square.height == AudioTrackInfo.initialWindowMaxLength)

        let wide = AudioTrackInfo.initialWindowSize(for: NSSize(width: 1600, height: 900), inset: 0)
        #expect(wide.width == AudioTrackInfo.initialWindowMaxLength)
        #expect(abs(wide.height - AudioTrackInfo.initialWindowMaxLength * 900 / 1600) < 0.001)

        let bordered = AudioTrackInfo.initialWindowSize(for: NSSize(width: 2000, height: 2000), inset: 24)
        #expect(bordered.width <= AudioTrackInfo.initialWindowMaxLength)
        #expect(bordered.height <= AudioTrackInfo.initialWindowMaxLength)

        let fallback = AudioTrackInfo.initialWindowSize(for: AudioTrackInfo.fallbackPresentationSize, inset: 0)
        #expect(fallback == AudioTrackInfo.fallbackPresentationSize)
    }

    @Test func testHistoryMediaWindowMatchesContentAspect() {
        // 已保存的 16:9 窗口应原样保留，不能按初始规则重算大小
        let saved = FloatingWindowController.sizeMatchingContentAspect(
            current: NSSize(width: 960, height: 540),
            content: NSSize(width: 1920, height: 1080)
        )
        #expect(saved.width == 960)
        #expect(saved.height == 540)

        // 比例不对时沿更接近已保存尺寸的一边校正
        let wide = FloatingWindowController.sizeMatchingContentAspect(
            current: NSSize(width: 400, height: 400),
            content: NSSize(width: 1920, height: 1080)
        )
        #expect(abs(wide.width / wide.height - 16.0 / 9.0) < 0.001)
        #expect(abs(wide.width - 400) < 0.001)

        let tall = FloatingWindowController.sizeMatchingContentAspect(
            current: NSSize(width: 400, height: 400),
            content: NSSize(width: 400, height: 500)
        )
        #expect(abs(tall.width / tall.height - 0.8) < 0.001)

        let alreadyMatching = FloatingWindowController.sizeMatchingContentAspect(
            current: NSSize(width: 640, height: 360),
            content: NSSize(width: 1920, height: 1080)
        )
        #expect(alreadyMatching.width == 640)
        #expect(alreadyMatching.height == 360)

        let photo = FloatingWindowController.sizeMatchingContentAspect(
            current: NSSize(width: 400, height: 400),
            content: NSSize(width: 3000, height: 2000)
        )
        #expect(abs(photo.width / photo.height - 1.5) < 0.001)
    }

    @Test func testImageListSuccessorKeepsDisplayAreaAndAlignsToNavigatorSide() {
        let previous = NSSize(width: 400, height: 300)
        let previousArea = previous.width * previous.height

        let wide = FloatingWindowController.sizeMatchingContentArea(
            previous: previous,
            content: NSSize(width: 1920, height: 1080)
        )
        #expect(abs(wide.width * wide.height - previousArea) < 0.001)
        #expect(abs(wide.width / wide.height - 16.0 / 9.0) < 0.001)

        let tall = FloatingWindowController.sizeMatchingContentArea(
            previous: previous,
            content: NSSize(width: 600, height: 1200)
        )
        #expect(abs(tall.width * tall.height - previousArea) < 0.001)
        #expect(abs(tall.width / tall.height - 0.5) < 0.001)

        let current = NSRect(x: 100, y: 200, width: 400, height: 300)
        let nextSize = NSSize(width: 500, height: 240)

        let leftAligned = FloatingWindowController.alignedFrame(
            current: current,
            size: nextSize,
            alignment: .leading
        )
        #expect(leftAligned.minX == current.minX)
        #expect(abs(leftAligned.midY - current.midY) < 0.001)
        #expect(leftAligned.size == nextSize)

        let rightAligned = FloatingWindowController.alignedFrame(
            current: current,
            size: nextSize,
            alignment: .trailing
        )
        #expect(rightAligned.maxX == current.maxX)
        #expect(abs(rightAligned.midY - current.midY) < 0.001)
        #expect(rightAligned.size == nextSize)

        let centered = FloatingWindowController.alignedFrame(
            current: current,
            size: nextSize,
            alignment: .center
        )
        #expect(abs(centered.midX - current.midX) < 0.001)
        #expect(abs(centered.midY - current.midY) < 0.001)
    }

    @Test func testWindowEdgeResizeChangesHeightAndKeepsOppositeEdgeFixed() {
        let initialFrame = NSRect(x: 100, y: 200, width: 400, height: 300)

        let topSize = FloatingWindow.edgeResizeSize(
            initialFrame: initialFrame,
            offset: NSPoint(x: 0, y: 60),
            edges: [.top]
        )
        #expect(topSize == NSSize(width: 400, height: 360))
        let topFrame = FloatingWindow.edgeResizeFrame(
            initialFrame: initialFrame,
            constrainedSize: topSize,
            edges: [.top]
        )
        #expect(topFrame.minY == initialFrame.minY)
        #expect(topFrame.maxY == initialFrame.maxY + 60)

        let bottomSize = FloatingWindow.edgeResizeSize(
            initialFrame: initialFrame,
            offset: NSPoint(x: 0, y: 50),
            edges: [.bottom]
        )
        #expect(bottomSize == NSSize(width: 400, height: 250))
        let bottomFrame = FloatingWindow.edgeResizeFrame(
            initialFrame: initialFrame,
            constrainedSize: bottomSize,
            edges: [.bottom]
        )
        #expect(bottomFrame.minY == initialFrame.minY + 50)
        #expect(bottomFrame.maxY == initialFrame.maxY)
    }

    @Test func testWindowResizeCornerUsesBothAxesAcrossExpandedHitArea() {
        let size = NSSize(width: 400, height: 300)

        let topRight = FloatingWindow.resizeEdges(at: NSPoint(x: 395, y: 285), in: size)
        #expect(topRight?.contains(.right) == true)
        #expect(topRight?.contains(.top) == true)
        let cornerSize = FloatingWindow.edgeResizeSize(
            initialFrame: NSRect(origin: .zero, size: size),
            offset: NSPoint(x: 40, y: 30),
            edges: topRight ?? []
        )
        #expect(cornerSize == NSSize(width: 440, height: 330))

        let rightEdge = FloatingWindow.resizeEdges(at: NSPoint(x: 395, y: 150), in: size)
        #expect(rightEdge == [.right])

        let interior = FloatingWindow.resizeEdges(at: NSPoint(x: 200, y: 150), in: size)
        #expect(interior == nil)

        // 鼠标越过任意窗口边界后不应继续命中边缘，否则缩放光标会残留或变成错误方向。
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: -1, y: 150), in: size) == nil)
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 401, y: 150), in: size) == nil)
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 200, y: -1), in: size) == nil)
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 200, y: 301), in: size) == nil)
    }

    @Test func resizeHitAreaExcludesOuterBoundaryAndMatchesBottomCornerDrag() {
        let size = NSSize(width: 400, height: 300)
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 400, y: 150), in: size) == nil)
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 200, y: 300), in: size) == nil)
        let corner = FloatingWindow.resizeEdges(at: NSPoint(x: 395, y: 15), in: size)
        #expect(corner == [.right, .bottom])
        let initialFrame = NSRect(origin: .zero, size: size)
        let resized = FloatingWindow.edgeResizeSize(
            initialFrame: initialFrame, offset: NSPoint(x: 12, y: -10), edges: corner!
        )
        #expect(resized == NSSize(width: 412, height: 310))
        #expect(FloatingWindow.resizeEdges(at: NSPoint(x: 395, y: 21), in: size) == .right)
    }

    @Test @MainActor func floatingWindowUsesOnlyCustomResizeRegions() {
        let window = FloatingWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), defer: true)
        #expect(!window.styleMask.contains(.resizable))
    }

    @Test func resizeEdgeStillDeliversMouseEnteredAndMovedToViews() {
        #expect(FloatingWindow.shouldDeliverToViews(eventType: .mouseEntered, isOnResizeEdge: true))
        #expect(FloatingWindow.shouldDeliverToViews(eventType: .mouseMoved, isOnResizeEdge: true))
        #expect(FloatingWindow.shouldDeliverToViews(eventType: .mouseExited, isOnResizeEdge: true))
        #expect(!FloatingWindow.shouldDeliverToViews(eventType: .cursorUpdate, isOnResizeEdge: true))
        #expect(FloatingWindow.shouldDeliverToViews(eventType: .cursorUpdate, isOnResizeEdge: false))
        #expect(FloatingWindow.shouldDeliverToViews(eventType: .mouseEntered, isOnResizeEdge: false))
    }

    @Test func testAudioMetadataFormatters() {
        #expect(AudioMetadataLoader.formatSampleRate(44100) == String(format: NSLocalizedString("%@ kHz", comment: ""), "44.1"))
        #expect(AudioMetadataLoader.formatSampleRate(48000) == String(format: NSLocalizedString("%@ kHz", comment: ""), "48"))
        #expect(AudioMetadataLoader.formatBitRate(320000) == String(format: NSLocalizedString("%@ kbps", comment: ""), "320"))
        #expect(AudioMetadataLoader.formatBitDepth(24) == String(format: NSLocalizedString("%d-bit", comment: ""), 24))
        #expect(AudioMetadataLoader.formatChannels(1) == NSLocalizedString("Mono", comment: ""))
        #expect(AudioMetadataLoader.formatChannels(2) == NSLocalizedString("Stereo", comment: ""))
        #expect(AudioMetadataLoader.formatDuration(185) == "3:05")
        #expect(AudioMetadataLoader.formatDuration(3723) == "1:02:03")
    }

    @Test(arguments: ["aac", "m4a"])
    func testAACMetadataIncludesBitRate(fileExtension: String) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)
        defer { try? FileManager.default.removeItem(at: url) }

        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)[0]
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = 0.25 * sin(Float(frame) * 2 * .pi * 440 / 44_100)
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ])
            try file.write(from: buffer)
        }

        let info = await AudioMetadataLoader.load(from: url, includeArtwork: false)
        #expect(info.codecName == "AAC")
        let bitRate = try #require(info.bitRate)
        #expect(bitRate.isFinite && bitRate > 0)
    }

    @Test func testFLACBitDepthReadsStreamInfoHeader() {
        var header = Data("fLaC".utf8)
        header.append(0) // 最后一个元数据块标识 + STREAMINFO 类型
        header.append(contentsOf: [0, 0, 34])
        header.append(Data(repeating: 0, count: 10))

        // STREAMINFO 的采样率/声道/位深/总采样数共用 64 位；这里写入 24-bit。
        let fields = UInt64(44_100) << 44 | UInt64(1) << 41 | UInt64(23) << 36
        header.append(contentsOf: (0..<8).reversed().map { UInt8((fields >> UInt64($0 * 8)) & 0xff) })
        header.append(Data(repeating: 0, count: 16))

        #expect(AudioMetadataLoader.flacBitDepth(from: header) == 24)
    }

    @Test func testCanOpenFileAcceptsVideoCandidates() throws {
        // UTType 预筛接受视频候选（MKV 等不可播格式在打开时再异步验证）
        let videoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-canopen-\(UUID().uuidString).mp4")
        try Data("fake video".utf8).write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let state = AppState()
        #expect(state.canOpenFile(url: videoURL))
    }

    @Test func testVideoPlayerMuteToggle() {
        let controller = VideoPlayerController(
            appStateID: UUID(),
            url: URL(fileURLWithPath: "/tmp/foofoil-mute-test.mp4"),
            isLooping: true
        )
        #expect(!controller.isMuted)
        #expect(!controller.player.isMuted)

        controller.toggleMute()
        #expect(controller.isMuted)
        #expect(controller.player.isMuted)

        controller.toggleMute()
        #expect(!controller.isMuted)
        #expect(!controller.player.isMuted)
    }

    @Test func testVideoPlayerVolumeAdjustment() {
        let controller = VideoPlayerController(
            appStateID: UUID(),
            url: URL(fileURLWithPath: "/tmp/foofoil-volume-test.mp4"),
            isLooping: true
        )
        #expect(controller.volume == 1.0)

        controller.setVolume(0.5)
        #expect(controller.volume == 0.5)
        #expect(controller.player.volume == 0.5)

        // 越界值会被钳制到 0...1
        controller.setVolume(1.5)
        #expect(controller.volume == 1.0)
        controller.setVolume(-0.5)
        #expect(controller.volume == 0)

        // 静音状态下拖起音量时自动解除静音
        controller.toggleMute()
        #expect(controller.isMuted)
        controller.setVolume(0.8)
        #expect(!controller.isMuted)
        #expect(!controller.player.isMuted)
        #expect(controller.player.volume == 0.8)
        #expect(controller.volumeIconName == "speaker.wave.2.fill")

        // 音量为零时图标显示为静音
        controller.setVolume(0)
        #expect(controller.volumeIconName == "speaker.slash.fill")
    }

    @Test func testVideoPlaybackTimeFormatting() {
        #expect(VideoPlayerController.formatPlaybackTime(0) == "0:00")
        #expect(VideoPlayerController.formatPlaybackTime(-1) == "0:00")
        #expect(VideoPlayerController.formatPlaybackTime(.nan) == "0:00")
        #expect(VideoPlayerController.formatPlaybackTime(185) == "3:05")
        #expect(VideoPlayerController.formatPlaybackTime(3723) == "1:02:03")
        #expect(VideoPlayerController.formatPlaybackTime(12, includeHours: true) == "0:00:12")
        #expect(MediaPlaybackBarMetrics.minimumWindowWidth >= 360)
    }

    @Test func testVideoScrollWheelStepCalculation() {
        // 进度滚轮：触摸板精细滚动小步长，鼠标滚轮整格大步长
        #expect(VideoPlayerController.timeScrollStep(deltaY: 1, preciseScrolling: false) == 2.0)
        #expect(VideoPlayerController.timeScrollStep(deltaY: -2, preciseScrolling: false) == -4.0)
        #expect(VideoPlayerController.timeScrollStep(deltaY: 5, preciseScrolling: true) == 1.0)

        // 音量滚轮：向上滚动增大音量（与纵向滑块同向），整格 0.05，精细滚动 0.005
        #expect(abs(VideoPlayerController.volumeScrollStep(deltaY: 1, preciseScrolling: false) + 0.05) < 0.0001)
        #expect(abs(VideoPlayerController.volumeScrollStep(deltaY: -1, preciseScrolling: false) - 0.05) < 0.0001)
        #expect(abs(VideoPlayerController.volumeScrollStep(deltaY: 10, preciseScrolling: true) + 0.05) < 0.0001)
    }

    @Test func testVideoScrollAdjustmentsAreClamped() {
        let controller = VideoPlayerController(
            appStateID: UUID(),
            url: URL(fileURLWithPath: "/tmp/foofoil-scroll-test.mp4"),
            isLooping: true
        )

        // 未加载出时长时进度调节不生效
        controller.adjustTime(by: 5)
        #expect(controller.currentTime == 0)

        // 音量滚轮调节自动钳制到 0...1
        controller.adjustVolume(by: 0.1)
        #expect(abs(controller.volume - 1.0) < 0.0001) // 已在满音量，向上滚不超过 1
        controller.adjustVolume(by: -0.3)
        #expect(abs(controller.volume - 0.7) < 0.0001)
        controller.adjustVolume(by: -1.0)
        #expect(controller.volume == 0)
        #expect(controller.volumeIconName == "speaker.slash.fill")
    }

    @Test func testCSVParserHandlesQuotedValuesAndNewlines() {
        let rows = CSVParser.parse("名称,备注\r\n\"张,三\",\"第一行\n第二行\"\r\n李四,\"他说 \"\"你好\"\"\"")

        #expect(rows == [
            ["名称", "备注"],
            ["张,三", "第一行\n第二行"],
            ["李四", "他说 \"你好\""]
        ])
    }

    @Test func testOpenCSVFileUsesTableDocumentMode() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-test-\(UUID().uuidString).csv")
        let content = "项目,数量\n纸张,3"
        try content.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let state = AppState()
        state.openFile(url: url)

        #expect(state.isCSVDocument)
        #expect(state.text == content)
        #expect(state.imageURL == nil)
        #expect(state.webURL == nil)
    }

    @Test func testOpenedTextFileReferencesOriginal() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: source) }
        try "first".write(to: source, atomically: true, encoding: .utf8)
        let state = AppState()
        state.openTextFile(url: source)
        #expect(state.textURL == source)
        #expect(state.videoBookmarkData != nil)
        let config = state.toConfig()
        try "replacement".write(to: source, atomically: true, encoding: .utf8)
        let reopened = AppState(config: config)
        #expect(reopened.text == "replacement")
        HistoryManager.shared.removeFromHistory(config)
        #expect(FileManager.default.fileExists(atPath: source.path))
        reopened.saveState()
        #expect(HistoryRepository.shared.config(id: config.id) == nil)
    }

    @Test func testOpenedLocalWebFileReferencesOriginal() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
        defer { try? FileManager.default.removeItem(at: source) }
        try "<p>original</p>".write(to: source, atomically: true, encoding: .utf8)
        let state = AppState()
        state.openWeb(url: source)
        #expect(state.webURL == source)
        #expect(state.videoBookmarkData != nil)
        HistoryManager.shared.removeFromHistory(state.toConfig())
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func testClearHistoryPreservesActiveCacheAndRemovesOtherCacheFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-clear-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "cache-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = HistoryRepository(databaseURL: root.appendingPathComponent("history.sqlite"))
        let cache = ContentCache(repository: repository, defaults: defaults, directories: { [root] })
        let manager = HistoryManager(repository: repository, contentCache: cache, cacheDirectories: { [root] })

        let activeSourceURL = root.appendingPathComponent("foofoil-active-\(UUID().uuidString).png")
        let historicalSourceURL = root.appendingPathComponent("foofoil-history-\(UUID().uuidString).png")
        try Data("active".utf8).write(to: activeSourceURL)
        try Data("history".utf8).write(to: historicalSourceURL)

        let activeState = AppState()
        activeState.imageURL = activeSourceURL
        let activeConfig = activeState.toConfig()
        let historicalState = AppState()
        historicalState.imageURL = historicalSourceURL
        let historicalCacheURL = try #require(historicalState.imageURL)
        let orphanCacheURL = root.appendingPathComponent("cached_text_\(UUID().uuidString).txt")
        try Data("orphan".utf8).write(to: orphanCacheURL)

        manager.clearHistory(preserving: [activeConfig])
        cache.flushCleanup()

        let activeCacheURL = try #require(activeState.imageURL)
        #expect(FileManager.default.fileExists(atPath: activeCacheURL.path))
        #expect(FileManager.default.fileExists(atPath: historicalCacheURL.path))
        #expect(FileManager.default.fileExists(atPath: orphanCacheURL.path) == false)
        #expect(repository.recent(limit: 30).map(\.id) == [activeConfig.id])
    }

    @Test func testSettingsStoreDefaults() async throws {
        let suite = "settings-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(userDefaults: defaults)

        // 历史记录由 SQLite 统一管理，默认值只验证 UserDefaults 承载的窗口与偏好。
        #expect(store.windowConfigs.isEmpty)
        #expect(store.startupBehavior == .newWindow)
        #expect(store.navigatorPanelSide == .left)
    }

    @Test func testOpacityClamping() async throws {
        let state = AppState()

        // 测试正常范围赋值
        state.opacity = 0.5
        #expect(state.opacity == 0.5)

        // 测试下限 clamp (0.3)
        state.opacity = 0.1
        #expect(state.opacity == 0.3)

        // 测试上限 clamp (1.0)
        state.opacity = 1.5
        #expect(state.opacity == 1.0)

        // 测试增加透明度（越接近 1.0 越不透明）
        state.opacity = 0.9
        state.increaseOpacity()
        #expect(state.opacity == 1.0)

        // 再次增加不应超出 1.0
        state.increaseOpacity()
        #expect(state.opacity == 1.0)

        // 测试减少透明度（越接近 0.3 越透明）
        state.opacity = 0.4
        state.decreaseOpacity()
        #expect(state.opacity == 0.3)

        // 再次减少不应低于 0.3
        state.decreaseOpacity()
        #expect(state.opacity == 0.3)
    }

    @Test func testContentScaleClamping() async throws {
        let state = AppState()

        #expect(state.imageScale == 1.0)
        #expect(state.textFontSize == AppState.defaultTextFontSize)

        state.imageScale = 0.001
        #expect(state.imageScale == AppState.minImageScale)

        state.imageScale = 100
        #expect(state.imageScale == AppState.maxImageScale)

        state.textFontSize = 1
        #expect(state.textFontSize == AppState.minTextFontSize)

        state.textFontSize = 100
        #expect(state.textFontSize == AppState.maxTextFontSize)
    }

    @Test func testLoadedImageIsReusedAcrossScaleChanges() throws {
        let state = AppState()
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-image-cache-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: imageURL) }

        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        let pngData = try #require(
            image.tiffRepresentation
                .flatMap(NSBitmapImageRep.init(data:))?
                .representation(using: .png, properties: [:])
        )
        try pngData.write(to: imageURL)

        let first = try #require(state.loadImage(from: imageURL))
        state.imageScale = 2
        let second = try #require(state.loadImage(from: imageURL))

        #expect(first === second)
    }

    @Test func testWindowConfigDecodesLegacyScaleDefaults() async throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "text": "Legacy note",
          "isPinned": false,
          "opacity": 1.0,
          "showBorder": true
        }
        """
        let data = Data(json.utf8)
        let config = try JSONDecoder().decode(WindowConfig.self, from: data)

        #expect(config.imageScale == 1.0)
        #expect(config.textFontSize == AppState.defaultTextFontSize)
        #expect(config.imageSource == nil)
    }

    @Test func testClipboardImageSourcePersistsInHistoryConfig() throws {
        let config = WindowConfig(
            id: UUID(),
            imagePath: "/tmp/clipboard.png",
            imageSource: .clipboard
        )

        let decodedConfig = try JSONDecoder().decode(
            WindowConfig.self,
            from: JSONEncoder().encode(config)
        )

        #expect(decodedConfig.imageSource == .clipboard)
    }

    @Test func testPinStateToggling() async throws {
        let state = AppState()
        state.isPinned = false

        state.togglePin()
        #expect(state.isPinned == true)

        state.togglePin()
        #expect(state.isPinned == false)
    }

    @Test func testClearContent() async throws {
        let state = AppState()
        let originalId = state.id
        state.text = "Hello foofoil"
        state.imageURL = URL(fileURLWithPath: "/tmp/mock_image.png")

        #expect(state.text == "Hello foofoil")
        #expect(state.imageURL?.path == "/tmp/mock_image.png")

        state.resetContent()

        #expect(state.text == "")
        #expect(state.imageURL == nil)

        // 验证持久化存储中该窗口的配置在重置后依然保留在历史记录中
        #expect(SettingsStore.shared.historyConfigs.contains(where: { $0.id == originalId }) == true)

        // 恢复环境，从历史中删除该配置
        if let config = SettingsStore.shared.historyConfigs.first(where: { $0.id == originalId }) {
            HistoryManager.shared.removeFromHistory(config)
        }
    }

    @Test func testImageCaching() async throws {
        let state = AppState()

        // 确保一开始无图且缓存为空
        state.resetContent()
        #expect(state.imageURL == nil)

        // 创建一个临时测试文件作为模拟的源图片
        let tempDir = FileManager.default.temporaryDirectory
        let sourceURL = tempDir.appendingPathComponent("test_source_image.png")
        let dummyData = "dummy image content".data(using: .utf8)!
        try dummyData.write(to: sourceURL)

        // 设置图片，触发缓存逻辑
        state.imageURL = sourceURL

        // 验证缓存后，imageURL 应当指向应用沙盒内的 Application Support 目录中的 cached_image.png
        let cachedURL = state.imageURL
        #expect(cachedURL != nil)
        #expect(cachedURL == sourceURL)

        // 验证文件是否实际写入成功且内容一致
        #expect(FileManager.default.fileExists(atPath: cachedURL!.path) == true)
        let cachedData = try Data(contentsOf: cachedURL!)
        #expect(cachedData == dummyData)

        // 验证 SettingsStore 历史记录中是否保存了缓存路径
        let savedConfig = SettingsStore.shared.historyConfigs.first(where: { $0.id == state.id })
        #expect(savedConfig != nil)
        #expect(savedConfig?.imagePath == cachedURL?.path)

        let beforeResetId = state.id

        // 清理/重置内容，但不应删除历史状态
        state.resetContent()
        #expect(state.imageURL == nil)

        // 应该依然包含历史记录，并且物理文件应当依然存在（因为在历史记录中被使用了）
        #expect(SettingsStore.shared.historyConfigs.contains(where: { $0.id == beforeResetId }) == true)
        #expect(FileManager.default.fileExists(atPath: cachedURL!.path) == true)

        // 恢复环境，从历史中删除该配置，这也将清理其物理缓存
        if let config = savedConfig {
            HistoryManager.shared.removeFromHistory(config)
        }
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))

        // 清理临时源文件
        try? FileManager.default.removeItem(at: sourceURL)
    }

    @Test func settingsWindowUsesToolbarTabsAndLocksWidth() throws {
        let controller = SettingsWindowController.shared
        let window = try #require(controller.window)
        let tabController = try #require(window.contentViewController as? NSTabViewController)

        #expect(tabController.tabStyle == .toolbar)
        #expect(tabController.tabViewItems.map(\.label) == [
            NSLocalizedString("General", comment: ""),
            NSLocalizedString("Types", comment: ""),
            NSLocalizedString("Keyboard Shortcuts", comment: "")
        ])
        #expect(!window.styleMask.contains(.resizable))
        #expect(window.contentMinSize.width == SettingsWindowMetrics.width)
        #expect(window.contentMaxSize.width == SettingsWindowMetrics.width)
        #expect(window.contentMaxSize.height == SettingsWindowMetrics.maxHeight)

        tabController.selectedTabViewItemIndex = 0
        controller.applySelectedTabAppearance(animated: false)
        #expect(window.title == NSLocalizedString("General", comment: ""))
        let generalHeight = window.contentLayoutRect.height
        #expect(generalHeight <= SettingsWindowMetrics.maxHeight + 0.5)
        #expect(generalHeight > 1)

        tabController.selectedTabViewItemIndex = 1
        controller.applySelectedTabAppearance(animated: false)
        #expect(window.title == NSLocalizedString("Types", comment: ""))
        let typesHeight = window.contentLayoutRect.height
        #expect(typesHeight > 1)
        #expect(typesHeight <= SettingsWindowMetrics.maxHeight + 0.5)

        tabController.selectedTabViewItemIndex = 2
        controller.applySelectedTabAppearance(animated: false)
        #expect(window.title == NSLocalizedString("Keyboard Shortcuts", comment: ""))
        #expect(window.contentLayoutRect.height <= SettingsWindowMetrics.maxHeight + 0.5)
        #expect(window.styleMask.contains(.closable))
    }

    @Test func closeWindowActionClosesSettingsWindow() throws {
        let appDelegate = AppDelegate()
        let controller = SettingsWindowController.shared
        let window = try #require(controller.window)
        controller.show()
        #expect(window.isVisible)

        #expect(appDelegate.closeStandardKeyWindow(window))
        #expect(!window.isVisible)
    }

    /// 快捷键页搜索与清空：窗口高度保持不动，搜索栏始终完整留在可视区域内。
    @Test func shortcutSearchKeepsWindowHeightAndSearchBarVisible() throws {
        let controller = SettingsWindowController.shared
        let window = try #require(controller.window)
        let tabController = try #require(window.contentViewController as? NSTabViewController)
        controller.show()
        defer { window.close() }
        tabController.selectedTabViewItemIndex = 2
        controller.applySelectedTabAppearance(animated: false)
        pumpSettingsRunLoop()

        let paneView = try #require(tabController.tabViewItems[2].view)
        let searchField = try #require(findSearchField(in: paneView), "未找到搜索输入框")
        let initialHeight = window.contentLayoutRect.height

        // 输入关键词过滤：窗口高度不变（面板内部滚动，而不是窗口随结果缩放）。
        window.makeFirstResponder(searchField)
        let editor = try #require(searchField.currentEditor())
        editor.insertText("reset")
        pumpSettingsRunLoop(0.6)
        #expect(abs(window.contentLayoutRect.height - initialHeight) < 1,
                "过滤时窗口高度应从 \(initialHeight) 保持不变，实际 \(window.contentLayoutRect.height)")

        // 清空搜索：高度仍不变，搜索栏完整可见。
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        pumpSettingsRunLoop(0.6)
        #expect(abs(window.contentLayoutRect.height - initialHeight) < 1)

        let fieldFrameInWindow = searchField.convert(searchField.bounds, to: nil)
        #expect(fieldFrameInWindow.minY >= -0.5,
                "搜索框底部被裁：\(fieldFrameInWindow)，窗口内容高 \(window.contentLayoutRect.height)")
        #expect(fieldFrameInWindow.maxY <= window.contentLayoutRect.height + 0.5,
                "搜索框顶部被裁：\(fieldFrameInWindow)，窗口内容高 \(window.contentLayoutRect.height)")
    }

    /// 递归找到快捷键页的搜索输入框（占位符为本地化搜索文案）。
    private func findSearchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField,
           field.placeholderString == NSLocalizedString("Search Keyboard Shortcuts", comment: "") {
            return field
        }
        for subview in view.subviews {
            if let match = findSearchField(in: subview) { return match }
        }
        return nil
    }

    private func pumpSettingsRunLoop(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
    }

    @Test func testMainMenuIncludesHideMenuItems() {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        guard let mainMenu = NSApplication.shared.mainMenu,
              let appMenuItem = mainMenu.items.first,
              let appMenu = appMenuItem.submenu else {
            #expect(Bool(false), "Main menu or App menu not setup")
            return
        }

        let hideItem = appMenu.items.first { $0.action == #selector(NSApplication.hide(_:)) }
        #expect(hideItem != nil)
        #expect(hideItem?.keyEquivalent == "h")
        #expect(hideItem?.keyEquivalentModifierMask == [.command, .shift])

        let hideOthersItem = appMenu.items.first { $0.action == #selector(NSApplication.hideOtherApplications(_:)) }
        #expect(hideOthersItem != nil)
        #expect(hideOthersItem?.keyEquivalent == "h")
        #expect(hideOthersItem?.keyEquivalentModifierMask == [.command, .option])

        let showAllItem = appMenu.items.first { $0.action == #selector(NSApplication.unhideAllApplications(_:)) }
        #expect(showAllItem != nil)

        let settingsItem = appMenu.items.first { $0.action == #selector(AppDelegate.showSettingsAction) }
        #expect(settingsItem != nil)
        #expect(settingsItem?.keyEquivalent == ",")
        #expect(settingsItem?.keyEquivalentModifierMask == [.command])
    }

    @Test func testWindowZoomShortcutsUseCommandShiftPlusMinus() {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        guard let mainMenu = NSApplication.shared.mainMenu,
              let viewMenu = mainMenu.items.first(where: { $0.submenu?.title == NSLocalizedString("View", comment: "") })?.submenu else {
            #expect(Bool(false), "Main menu or View menu not setup")
            return
        }

        let zoomInWindowItem = viewMenu.items.first { $0.action == #selector(AppDelegate.zoomInWindowAction) }
        #expect(zoomInWindowItem != nil)
        #expect(zoomInWindowItem?.keyEquivalent == "+")
        #expect(zoomInWindowItem?.keyEquivalentModifierMask == [.command, .shift])

        let zoomOutWindowItem = viewMenu.items.first { $0.action == #selector(AppDelegate.zoomOutWindowAction) }
        #expect(zoomOutWindowItem != nil)
        #expect(zoomOutWindowItem?.keyEquivalent == "-")
        #expect(zoomOutWindowItem?.keyEquivalentModifierMask == [.command, .shift])

        let zoomInContentItem = viewMenu.items.first { $0.action == #selector(AppDelegate.zoomInAction) }
        #expect(zoomInContentItem?.keyEquivalent == "+")
        #expect(zoomInContentItem?.keyEquivalentModifierMask == [.command])

        let zoomOutContentItem = viewMenu.items.first { $0.action == #selector(AppDelegate.zoomOutAction) }
        #expect(zoomOutContentItem?.keyEquivalent == "-")
        #expect(zoomOutContentItem?.keyEquivalentModifierMask == [.command])
    }

    /// 文档样式面板默认 ⌘I，并且这条命令能在设置里改键（改键后即失效/生效）。
    @Test func documentStyleShortcutDefaultsToCommandIAndIsConfigurable() throws {
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "view.documentStyle"))
        #expect(definition.defaultShortcut?.keyEquivalent == "i")
        #expect(definition.defaultShortcut?.modifiers == [.command])

        // 覆盖值存在共享 UserDefaults 里：先记录用户现状，结束时原样还原。
        let previousOverride = KeyboardShortcutStore.shared.isCustomized(definition)
            ? KeyboardShortcutStore.shared.shortcut(for: definition)
            : nil
        defer {
            if let previousOverride {
                KeyboardShortcutStore.shared.setShortcut(previousOverride, for: definition)
            } else {
                KeyboardShortcutStore.shared.reset(definition)
            }
        }

        let appDelegate = AppDelegate()
        let commandI = try #require(shortcutEvent("i", modifiers: [.command]))
        let commandShiftY = try #require(shortcutEvent("y", modifiers: [.command, .shift]))

        // 默认：⌘I 命中这条命令，⌘⇧Y 不命中。
        KeyboardShortcutStore.shared.reset(definition)
        #expect(appDelegate.isUsingDefaultShortcut("view.documentStyle"))
        #expect(appDelegate.matchesConfigurableShortcut(commandI))
        #expect(!appDelegate.matchesConfigurableShortcut(commandShiftY))

        // 设置里改成 ⌘⇧Y：新键位命中，旧键位不再命中。
        KeyboardShortcutStore.shared.setShortcut(
            KeyboardShortcut(keyEquivalent: "y", modifiers: [.command, .shift]),
            for: definition
        )
        #expect(!appDelegate.isUsingDefaultShortcut("view.documentStyle"))
        #expect(appDelegate.matchesConfigurableShortcut(commandShiftY))
        #expect(!appDelegate.matchesConfigurableShortcut(commandI))

        // 恢复默认后回到 ⌘I。
        KeyboardShortcutStore.shared.reset(definition)
        #expect(appDelegate.matchesConfigurableShortcut(commandI))
        #expect(!appDelegate.matchesConfigurableShortcut(commandShiftY))
    }


    @Test func customNavigationSurvivesMenuRefreshAndDisable() throws {
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "go.nextItem"))
        let store = KeyboardShortcutStore.shared
        let wasCustomized = store.isCustomized(definition)
        let previous = store.shortcut(for: definition)
        defer {
            if wasCustomized { store.setShortcut(previous, for: definition) }
            else { store.reset(definition) }
        }
        let menu = NSMenu()
        let item = NSMenuItem(title: "Next", action: nil, keyEquivalent: "")
        item.tag = GoMenuItemTag.fileListNext
        menu.addItem(item)
        let alternate = NSMenuItem(title: "Next", action: nil, keyEquivalent: "n")
        alternate.tag = GoMenuItemTag.fileListExtra
        alternate.representedObject = "n"
        menu.addItem(alternate)

        store.setShortcut(KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .shift]), for: definition)
        AppDelegate.syncGoMenuKeyEquivalents(in: menu, isPDFDocument: false, hasFileList: true)
        #expect(item.keyEquivalent == "j")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])
        #expect(alternate.keyEquivalent.isEmpty)
        AppDelegate.syncGoMenuKeyEquivalents(in: menu, isPDFDocument: false, hasFileList: false)
        #expect(item.keyEquivalent.isEmpty)
        store.setShortcut(nil, for: definition)
        AppDelegate.syncGoMenuKeyEquivalents(in: menu, isPDFDocument: false, hasFileList: true)
        #expect(item.keyEquivalent.isEmpty)
        #expect(alternate.keyEquivalent.isEmpty)
    }

    @Test func customLocalShortcutsReplaceOldKeysAndCanBeCleared() throws {
        let store = KeyboardShortcutStore.shared
        for identifier in ["playback.toggle", "playback.backward", "go.previousPage", "file.openClipboardContent"] {
            let definition = try #require(KeyboardShortcutCatalog.definition(withID: identifier))
            let wasCustomized = store.isCustomized(definition)
            let previous = store.shortcut(for: definition)
            defer {
                if wasCustomized { store.setShortcut(previous, for: definition) }
                else { store.reset(definition) }
            }
            let original = try #require(definition.defaultShortcut)
            let oldEvent = try #require(shortcutEvent(original.keyEquivalent, modifiers: original.modifiers))
            let customEvent = try #require(shortcutEvent("j", modifiers: [.command, .shift]))
            store.setShortcut(KeyboardShortcut(keyEquivalent: "j", modifiers: [.command, .shift]), for: definition)
            #expect(store.matches(customEvent, identifier: identifier))
            #expect(!store.matches(oldEvent, identifier: identifier))
            #expect(!store.matches(try #require(shortcutEvent("j", modifiers: [.command])), identifier: identifier))
            store.setShortcut(nil, for: definition)
            #expect(!store.matches(customEvent, identifier: identifier))
            #expect(!store.matches(oldEvent, identifier: identifier))
        }
    }

    @Test func historyMenuRecentItemsCarryNoGlobalKeyEquivalent() throws {
        let delegate = AppDelegate()
        delegate.historyMenu = NSMenu()
        let config = WindowConfig(id: UUID(), text: "Shortcut test")
        // 最近历史不再是全局菜单快捷键（⌘1-9 只在空白箔生效）。
        delegate.updateHistoryMenu(preloadedConfigs: [config])
        let item = try #require(delegate.historyMenu?.items.first { $0.representedObject is WindowConfig })
        #expect(item.keyEquivalent == "")
        #expect(item.keyEquivalentModifierMask == [])
        #expect((item.representedObject as? WindowConfig)?.id == config.id)
    }

    @Test func dockMenuOffersOverviewAndNewFoilActionsWithoutClearHistory() throws {
        let delegate = AppDelegate()
        let menu = try #require(delegate.applicationDockMenu(NSApplication.shared))
        let actions = menu.items.map(\.action)
        #expect(actions.contains(#selector(AppDelegate.showAllFoilsAction)))
        #expect(actions.contains(#selector(AppDelegate.newWindowAction)))
        #expect(actions.contains(#selector(AppDelegate.newIncognitoWindowAction)))
        #expect(!actions.contains(#selector(AppDelegate.showHistorySearchAction)))
        // 清除历史属于破坏性操作，不再出现在程序坞菜单中。
        #expect(!actions.contains(#selector(AppDelegate.clearHistoryAction)))
    }

    @Test func dockMenuListsOnlyOpenFoils() throws {
        let delegate = AppDelegate()
        let history = WindowConfig(id: UUID(), text: "History-only foil")
        let repository = HistoryRepository.shared
        try #require(repository.upsert(history))
        defer { repository.remove(id: history.id) }

        // 模拟已打开的无痕箔片，它没有对应的历史记录。
        let state = AppState(isIncognito: true)
        state.text = "Open foil"
        let controller = FloatingWindowController(appState: state)
        delegate.windowControllers.append(controller)
        defer { controller.close() }

        let menu = try #require(delegate.applicationDockMenu(NSApplication.shared))
        let foilItems = menu.items.filter { $0.action == #selector(AppDelegate.activateDockFoilAction(_:)) }
        #expect(foilItems.map(\.title) == ["Open foil"])
        #expect((foilItems.first?.representedObject as? FloatingWindowController) === controller)
        #expect(!menu.items.contains { $0.action == #selector(AppDelegate.openHistoryItemAction(_:)) })

        delegate.windowControllers.removeAll()
        let emptyMenu = try #require(delegate.applicationDockMenu(NSApplication.shared))
        #expect(emptyMenu.items.allSatisfy { !$0.isSeparatorItem && $0.representedObject == nil })
        #expect(emptyMenu.numberOfItems == 3)
    }

    @Test func blankFoilRecentHistoryShortcutMatchesNumberKeys() throws {
        // ⌘1-9 已从可配置快捷键目录移除，改由空白箔窗口按固定键位处理。
        #expect(KeyboardShortcutCatalog.definition(withID: "history.openRecent1") == nil)
        #expect(FloatingWindow.matchedRecentHistoryIndex(try #require(shortcutEvent("3", modifiers: [.command]))) == 3)
        #expect(FloatingWindow.matchedRecentHistoryIndex(try #require(shortcutEvent("9", modifiers: [.command]))) == 9)
        #expect(FloatingWindow.matchedRecentHistoryIndex(try #require(shortcutEvent("3", modifiers: []))) == nil)
        #expect(FloatingWindow.matchedRecentHistoryIndex(try #require(shortcutEvent("0", modifiers: [.command]))) == nil)
        #expect(FloatingWindow.matchedRecentHistoryIndex(try #require(shortcutEvent("1", modifiers: [.command, .shift]))) == nil)
    }

    @Test func historyMenuClearItemFollowsConfiguredShortcutWithoutDefault() throws {
        let definition = try #require(KeyboardShortcutCatalog.definition(withID: "history.clear"))
        // 新增的“清空历史记录”不设默认快捷键。
        #expect(definition.defaultShortcut == nil)
        let store = KeyboardShortcutStore.shared
        let wasCustomized = store.isCustomized(definition)
        let previous = store.shortcut(for: definition)
        defer {
            if wasCustomized { store.setShortcut(previous, for: definition) }
            else { store.reset(definition) }
        }
        let delegate = AppDelegate()
        delegate.historyMenu = NSMenu()
        func clearItem() throws -> NSMenuItem {
            try #require(delegate.historyMenu?.items.first { $0.action == #selector(AppDelegate.clearHistoryAction) })
        }
        // 未配置时没有快捷键。
        store.reset(definition)
        delegate.updateHistoryMenu(preloadedConfigs: [])
        #expect(try clearItem().keyEquivalent == "")
        // 配置后菜单项跟随，且不要求带修饰键。
        store.setShortcut(KeyboardShortcut(keyEquivalent: "k", modifiers: []), for: definition)
        delegate.updateHistoryMenu(preloadedConfigs: [])
        #expect(try clearItem().keyEquivalent == "k")
        #expect(try clearItem().keyEquivalentModifierMask == [])
    }

    /// 快捷键设置页搜索：名称关键词大小写不敏感，空分组不保留。
    /// 关键词直接取本地化文案，保证在任意系统语言下都能命中。
    @Test func shortcutSearchMatchesNameCaseInsensitively() throws {
        let fullScreenName = NSLocalizedString("Shortcut Toggle Full Screen", comment: "")
        let results = KeyboardShortcutCatalog.searchResults(nameQuery: fullScreenName, shortcutQuery: nil)
        let matchedIDs = results.flatMap { $0.definitions.map(\.id) }
        #expect(matchedIDs == ["view.toggleFullScreen"])
        #expect(results.first?.section == .window)

        // 说明文字（适用范围）也参与名称搜索。
        let noteResults = KeyboardShortcutCatalog.searchResults(nameQuery: NSLocalizedString("Shortcut Scope Web", comment: ""), shortcutQuery: nil)
        let noteIDs = noteResults.flatMap { $0.definitions.map(\.id) }
        #expect(noteIDs.contains("file.openInBrowser"))
        #expect(KeyboardShortcutCatalog.view.contains { $0.id == "view.reloadPage" })

        // 无命中时不保留空分组。
        #expect(KeyboardShortcutCatalog.searchResults(nameQuery: "no such command xyz", shortcutQuery: nil).isEmpty)
    }

    /// 快捷键设置页搜索：按键位过滤使用注入的当前快捷键；与名称条件取交集。
    @Test func shortcutSearchMatchesShortcutQuery() throws {
        let provider: @MainActor (KeyboardShortcutDefinition) -> foofoil.KeyboardShortcut? = { $0.defaultShortcut }

        let keyResults = KeyboardShortcutCatalog.searchResults(
            nameQuery: "",
            shortcutQuery: foofoil.KeyboardShortcut(keyEquivalent: "k", modifiers: [.command]),
            shortcutProvider: provider
        )
        #expect(keyResults.flatMap { $0.definitions.map(\.id) } == ["terminal.clear"])
        let reset = try #require(KeyboardShortcutCatalog.definition(withID: "file.reset"))
        #expect(reset.defaultShortcut == KeyboardShortcut(keyEquivalent: "k", modifiers: [.command, .shift]))
        #expect(reset.defaultShortcut?.displayString == "⇧⌘K")
        #expect(reset.titleKey == "Reset to Blank Foil")

        // 无修饰键键位也能按精确匹配搜到（搜索录制控件允许无修饰键输入）。
        let arrowResults = KeyboardShortcutCatalog.searchResults(
            nameQuery: "",
            shortcutQuery: foofoil.KeyboardShortcut(keyEquivalent: "\u{F703}", modifiers: []),
            shortcutProvider: provider
        )
        let arrowIDs = arrowResults.flatMap { $0.definitions.map { $0.id } }
        #expect(arrowIDs.contains("go.nextPage"))
        #expect(arrowIDs.contains("playback.forward"))

        // 名称 + 键位取交集。
        let intersection = KeyboardShortcutCatalog.searchResults(
            nameQuery: NSLocalizedString("Next Page", comment: ""),
            shortcutQuery: foofoil.KeyboardShortcut(keyEquivalent: "\u{F703}", modifiers: []),
            shortcutProvider: provider
        )
        #expect(intersection.flatMap { $0.definitions.map { $0.id } } == ["go.nextPage"])
    }

    /// 按键搜索录制控件：录制结束后 Esc/Backspace 清除已录键位；行内录制控件默认不响应。
    @Test func shortcutSearchRecorderEscapeAndBackspaceClearRecordedValue() throws {
        func keyDownEvent(_ keyCode: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: keyCode
            ))
        }

        let button = ShortcutRecorderButton(frame: .zero)
        button.promptTitle = NSLocalizedString("Search by Keys", comment: "")
        button.cancelClearsShortcut = true
        var clearedCount = 0
        button.onChange = { value in
            if value == nil { clearedCount += 1 }
        }

        let recorded = foofoil.KeyboardShortcut(keyEquivalent: "k", modifiers: [.command])

        // Esc 清除。
        button.shortcut = recorded
        button.keyDown(with: try keyDownEvent(53))
        #expect(button.shortcut == nil)
        #expect(clearedCount == 1)
        #expect(button.title == NSLocalizedString("Search by Keys", comment: ""))

        // Backspace 清除。
        button.shortcut = recorded
        button.keyDown(with: try keyDownEvent(51))
        #expect(button.shortcut == nil)
        #expect(clearedCount == 2)

        // 没有已录键位时不触发变更。
        button.keyDown(with: try keyDownEvent(53))
        #expect(clearedCount == 2)

        // 行内录制控件（非搜索模式）：Esc 不清除已有快捷键。
        let rowButton = ShortcutRecorderButton(frame: .zero)
        rowButton.shortcut = recorded
        rowButton.keyDown(with: try keyDownEvent(53))
        #expect(rowButton.shortcut == recorded)
    }

    /// 合成按键事件，用于核对键位匹配。
    private func shortcutEvent(_ characters: String, modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: 0
        )
    }

    @Test func navigatorVisibilityModeCyclesThroughThreeStates() {
        #expect(NavigatorPanelVisibilityMode.always.next == .onHover)
        #expect(NavigatorPanelVisibilityMode.onHover.next == .hidden)
        #expect(NavigatorPanelVisibilityMode.hidden.next == .always)
    }

    @Test func navigatorMenuShowsIndentedVisibilityModes() throws {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        guard let viewMenu = NSApplication.shared.mainMenu?.items.first(where: {
            $0.submenu?.title == NSLocalizedString("View", comment: "")
        })?.submenu else {
            #expect(Bool(false), "View menu not setup")
            return
        }

        let cycle = try #require(viewMenu.items.first { $0.action == #selector(AppDelegate.toggleNavigatorPanelAction) })
        #expect(cycle.title == NSLocalizedString("Cycle Navigator Visibility", comment: ""))
        #expect(cycle.keyEquivalent == "l")
        #expect(cycle.keyEquivalentModifierMask == [.command, .shift])
        #expect(appDelegate.validateMenuItem(cycle) == false)
        #expect(cycle.state == .off)

        let modes = viewMenu.items.filter { $0.action == #selector(AppDelegate.setNavigatorVisibilityModeAction(_:)) }
        #expect(modes.compactMap { $0.representedObject as? String } == ["always", "onHover", "hidden"])
        #expect(modes.allSatisfy { $0.indentationLevel == 1 && $0.image == nil })
        #expect(cycle.image != nil)
        #expect(modes.allSatisfy { appDelegate.validateMenuItem($0) == false })
        appDelegate.setNavigatorItemsHidden(true, in: viewMenu)
        #expect(cycle.isHidden && modes.allSatisfy(\.isHidden))
        appDelegate.setNavigatorItemsHidden(false, in: viewMenu)
        #expect(!cycle.isHidden && modes.allSatisfy { !$0.isHidden })

        // 挂左/挂右两项合并为单个换边动作，⌘⌃⇧L 触发。
        let moveSide = try #require(viewMenu.items.first { $0.action == #selector(AppDelegate.moveNavigatorToOppositeSideAction) })
        #expect(moveSide.keyEquivalent == "l")
        #expect(moveSide.keyEquivalentModifierMask == [.command, .control, .shift])

        // 换边项紧跟三个单选模式。
        if let modeIndex = modes.last.flatMap({ viewMenu.items.firstIndex(of: $0) }),
           let moveIndex = viewMenu.items.firstIndex(of: moveSide) {
            #expect(moveIndex == modeIndex + 1)
        }

        #expect(viewMenu.items.contains { $0.title == NSLocalizedString("Toggle Navigator", comment: "") } == false)
        #expect(viewMenu.items.contains { $0.title == NSLocalizedString("Show Navigator on Hover", comment: "") } == false)
    }

    @Test func testWebModeMenuItemsInFileAndEditMenu() {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        guard let mainMenu = NSApplication.shared.mainMenu else {
            #expect(Bool(false), "Main menu not setup")
            return
        }

        let fileMenuItem = mainMenu.items.first { $0.submenu?.title == NSLocalizedString("File", comment: "") }
        #expect(fileMenuItem != nil)
        let fileMenu = fileMenuItem?.submenu
        #expect(fileMenu != nil)

        let copyURLFileItem = fileMenu?.items.first { $0.action == #selector(AppDelegate.copyWebURLAction) }
        #expect(copyURLFileItem != nil)

        let openBrowserItem = fileMenu?.items.first { $0.action == #selector(AppDelegate.openInDefaultBrowserAction) }
        #expect(openBrowserItem != nil)

        #expect(copyURLFileItem.map { appDelegate.validateMenuItem($0) } == false)
        #expect(openBrowserItem.map { appDelegate.validateMenuItem($0) } == false)
    }

    @Test func testHistorySearchViewModelInitialQuerySetsShouldSelectAll() {
        let model = HistorySearchViewModel()
        model.reset(mode: .url, initialQuery: "https://apple.com")
        #expect(model.query == "https://apple.com")
        #expect(model.shouldSelectAll == true)

        model.reset(mode: .url, initialQuery: nil)
        #expect(model.query == "")
        #expect(model.shouldSelectAll == false)
    }

    @Test func testMarkdownTaskListRendering() {
        let md = """
        - [ ] 未完成任务
        - [x] 已完成任务
        - 普通任务
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("<input type=\"checkbox\" data-source=\"2\" disabled> 未完成任务"))
        #expect(html.contains(" checked disabled> 已完成任务"))
        #expect(!html.contains("[☐]"))
        #expect(!html.contains("[☑]"))
        #expect(html.contains("普通任务"))
    }

    @Test func testMarkdownTaskListPreprocessDoesNotTouchInlineText() {
        let md = "请勾选 [ ] 选项，但 [x] 出现在行内时不转换"
        let result = AppState.preprocessTaskListItems(md)
        #expect(result == md)
    }

    @Test func testMarkdownTableBasicRendering() {
        let md = """
        | Name | Age | City |
        |------|-----|------|
        | Alice | 30 | Beijing |
        | Bob | 25 | Shanghai |
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("<table>"))
        #expect(html.contains("</table>"))
        #expect(html.contains("<th>") || html.contains("<th "))
        #expect(html.contains("<td>"))
        #expect(html.contains("Alice"))
        #expect(html.contains("Beijing"))
    }

    @Test func testMarkdownTableAlignment() {
        let md = """
        | left | center | right |
        |:-----|:------:|------:|
        | a | b | c |
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("align=\"left\""))
        #expect(html.contains("align=\"center\""))
        #expect(html.contains("align=\"right\""))
    }

    @Test func testMarkdownTableInlineMarkdownInCells() {
        let md = """
        | Header |
        |--------|
        | **bold** and *italic* |
        | [link](https://example.com) |
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("<strong>") || html.contains("<b>"))
        #expect(html.contains("<em>") || html.contains("<i>"))
        #expect(html.contains("<a "))
        #expect(html.contains("https://example.com"))
    }

    @Test func testMarkdownTableWithoutOuterPipes() {
        let md = """
        Name | Age
        ---- | ---
        Alice | 30
        Bob | 25
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("<table>"))
        #expect(html.contains("Alice"))
    }

    @Test func testMarkdownTableMixedWithOtherMarkdown() {
        let md = """
        # Title
        Some paragraph.

        | A | B |
        |---|---|
        | 1 | 2 |

        - list item
        """
        let html = AppState.cmarkToHTML(md)
        #expect(html.contains("<h1>"))
        #expect(html.contains("<table>"))
        #expect(html.contains("<li>") || html.contains("<ul>"))
    }

    @Test func testMarkdownTableInsideCodeBlockNotParsed() {
        let md = """
        ```markdown
        | A | B |
        |---|---|
        | 1 | 2 |
        ```
        """
        let html = AppState.cmarkToHTML(md)
        #expect(!html.contains("<table>"))
        #expect(html.contains("<code>") || html.contains("<pre>"))
    }

    @Test func testMarkdownTableMultipleTables() {
        let md = """
        | A | B |
        |---|---|
        | 1 | 2 |

        Some text between.

        | X | Y |
        |---|---|
        | 3 | 4 |
        """
        let html = AppState.cmarkToHTML(md)
        // 应包含两个表格
        let count = html.components(separatedBy: "<table>").count - 1
        #expect(count == 2)
    }

    @Test func switchingDocumentDiscardsPreviousMarkdownPreview() async throws {
        // ⌘K 重置后再打开另一篇 Markdown 时，新文档渲染完成前不能残留上一篇的排版结果。
        let state = AppState()
        state.originalImageName = "first.md"
        state.sourceFingerprint = "file:/tmp/first.md"
        state.isMarkdownPreview = true
        state.text = "# First\n\nfirst document body\n"
        for _ in 0..<200 where state.renderedMarkdown.string.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(state.renderedMarkdown.string.contains("first document body"))

        state.resetContent()
        #expect(state.renderedMarkdown.length == 0)

        state.originalImageName = "second.md"
        state.sourceFingerprint = "file:/tmp/second.md"
        state.isMarkdownPreview = true
        state.text = "# Second\n\nsecond document body\n"
        #expect(!state.renderedMarkdown.string.contains("first document body"))

        for _ in 0..<200 where !state.renderedMarkdown.string.contains("second document body") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(state.renderedMarkdown.string.contains("second document body"))
        #expect(!state.renderedMarkdown.string.contains("first document body"))
    }

    @Test func testMarkdownTableNSAttributedStringRendering() throws {
        let md = """
        | Name | Age |
        |------|-----|
        | Alice | 30 |
        """
        let htmlBody = AppState.cmarkToHTML(md)
        let html = """
        <html><head><style>table{border-collapse:collapse} th,td{border:1px solid #000;padding:4px}</style></head><body>\(htmlBody)</body></html>
        """
        let data = try #require(html.data(using: .utf8))
        let attr = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil)
        #expect(attr.string.contains("Alice"))
        #expect(attr.string.contains("Name"))
        #expect(attr.length > 0)
    }

    @Test func largeMarkdownRendersWithoutMarkersAndLinearly() async throws {
        // 大文档渲染曾是 O(n²)：逐块复制整段富文本导致 1000 段落需数秒。
        // 此测试以含代码块与行内代码的大文档覆盖该路径，并防御性限制耗时。
        var body = ""
        for index in 0..<1200 {
            if index % 25 == 0 {
                body += "# Heading \(index)\n\n"
            }
            body += "Paragraph \(index) with **bold** and `inline_code_\(index)` text.\n\n"
            if index % 30 == 0 {
                body += "```swift\nfunc f\(index)() {\n    print(\"\(index)\")\n}\n```\n\n"
            }
        }

        let state = AppState()
        state.originalImageName = "large.md"
        state.text = body
        state.isMarkdownPreview = true

        let clock = ContinuousClock()
        let startedAt = clock.now
        for _ in 0..<200 where state.renderedMarkdown.string.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let elapsed = startedAt.duration(to: clock.now)

        let rendered = state.renderedMarkdown.string
        #expect(!rendered.isEmpty)
        // 全部内部标记必须被清除，不能泄漏到可见文本。
        for marker in ["\u{F0010}", "\u{F0011}", "\u{F0012}", "\u{F0013}", "\u{F0014}", "\u{F0015}", "\u{F0016}", "\u{F0017}", "\u{F0018}"] {
            #expect(!rendered.contains(marker))
        }
        #expect(rendered.contains("Heading 0"))
        #expect(rendered.contains("inline_code_1199"))
        #expect(elapsed < .seconds(10))

        // 代码块与行内代码的样式必须仍然落在正确范围上。
        var codeBlockCount = 0
        var inlineCodeCount = 0
        let fullRange = NSRange(location: 0, length: state.renderedMarkdown.length)
        state.renderedMarkdown.enumerateAttribute(.markdownCodeBlockLanguage, in: fullRange) { value, _, _ in
            if value is String { codeBlockCount += 1 }
        }
        state.renderedMarkdown.enumerateAttribute(.markdownInlineCodeBackground, in: fullRange) { value, _, _ in
            if value is NSColor { inlineCodeCount += 1 }
        }
        #expect(codeBlockCount > 0)
        #expect(inlineCodeCount > 0)
    }

    @Test func groupedDropChoosesOneTypeByMediaPriority() {
        let urls = [
            URL(fileURLWithPath: "/tmp/a.jpg"),
            URL(fileURLWithPath: "/tmp/b.jpg"),
            URL(fileURLWithPath: "/tmp/c.mp4"),
            URL(fileURLWithPath: "/tmp/song.mp3"),
            URL(fileURLWithPath: "/tmp/d.pdf"),
            URL(fileURLWithPath: "/tmp/e.jpg"),
            URL(fileURLWithPath: "/tmp/notes.txt")
        ]
        let groups = FileListGrouper.groups(from: urls)
        #expect(groups.count == 1)
        #expect(groups[0].kind == .listable(.audio))
        #expect(groups[0].urls.map(\.lastPathComponent) == ["song.mp3"])
    }

    @Test func groupedDropChoosesMostNumerousOtherType() {
        let groups = FileListGrouper.groups(from: [
            URL(fileURLWithPath: "/tmp/document.pdf"),
            URL(fileURLWithPath: "/tmp/first.txt"),
            URL(fileURLWithPath: "/tmp/page.html"),
            URL(fileURLWithPath: "/tmp/second.md")
        ])

        #expect(groups.count == 2)
        #expect(groups.allSatisfy { $0.kind == .other })
        #expect(groups.flatMap(\.urls).map(\.lastPathComponent) == ["first.txt", "second.md"])
    }

    @Test func directoryDropRecursesSkipsHiddenAndCreatesMixedTree() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-directory-drop-\(UUID().uuidString)", isDirectory: true)
        let nested = directory.appendingPathComponent("Disc 2", isDirectory: true)
        let hiddenDirectory = directory.appendingPathComponent(".private", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firstAudio = directory.appendingPathComponent("01.mp3")
        let secondAudio = nested.appendingPathComponent("02.mp3")
        let hiddenAudio = directory.appendingPathComponent(".hidden.mp3")
        let nestedHiddenAudio = hiddenDirectory.appendingPathComponent("secret.mp3")
        let video = directory.appendingPathComponent("movie.mp4")
        let image = directory.appendingPathComponent("cover.png")
        let unsupported = directory.appendingPathComponent("payload.unknown-format")
        for url in [firstAudio, secondAudio, hiddenAudio, nestedHiddenAudio, video, image, unsupported] {
            try Data("test".utf8).write(to: url)
        }

        let expanded = DroppedFileResolver.scan(urls: [directory]).urls
        #expect(!expanded.contains(hiddenAudio))
        #expect(!expanded.contains(nestedHiddenAudio))

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        #expect(state.handleDroppedFileURLs([directory]))
        for _ in 0..<100 where state.archiveSession?.index == nil {
            try await Task.sleep(for: .milliseconds(20))
        }

        let session = try #require(state.archiveSession)
        #expect(session.sidebarMode == .folder)
        let files = try #require(session.source.localFiles)
        #expect(files.count == 5)
        #expect(files.contains { TestFileIdentity.equals($0.path, unsupported.path) })
        #expect(!files.contains { TestFileIdentity.equals($0.path, hiddenAudio.path) || TestFileIdentity.equals($0.path, nestedHiddenAudio.path) })
        #expect(session.contribution.items.contains { $0.title == "Disc 2" })
        #expect(state.toConfig().historyMenuDisplayName.contains(directory.lastPathComponent))
    }

    @Test func directoryScanStopsAtLimitAndSupportsCancellation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-directory-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<5 {
            let url = directory.appendingPathComponent(String(format: "%02d.txt", index))
            try Data("test".utf8).write(to: url)
        }

        #expect(DroppedFileResolver.scanLimit == 1_000)
        let limited = DroppedFileResolver.scan(urls: [directory], limit: 3)
        #expect(limited.scannedFileCount == 3)
        #expect(limited.urls.count == 3)
        #expect(limited.didReachLimit)
        #expect(!limited.wasCancelled)

        let cancellation = DroppedFileScanCancellation()
        cancellation.cancel()
        let cancelled = DroppedFileResolver.scan(urls: [directory], cancellation: cancellation)
        #expect(cancelled.urls.isEmpty)
        #expect(cancelled.wasCancelled)
    }

    @Test func classifyRejectsPDFAndTextFromImageLists() {
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.png")) == .listable(.image))
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.mp3")) == .listable(.audio))
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.mp4")) == .listable(.video))
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.cue")) == .cueSheets)
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.pdf")) == .other)
        #expect(FileListGrouper.classify(url: URL(fileURLWithPath: "/tmp/a.txt")) == .other)
        #expect(FileListGrouper.dropKind(url: URL(fileURLWithPath: "/tmp/a.cue")) == .audio)
    }

    @Test func appendingFilesKeepsWindowIdentityAndUpdatesHistoryTitle() throws {
        let first = try writeTestPNG(name: "list-a.png")
        let second = try writeTestPNG(name: "list-b.png")
        let third = try writeTestPNG(name: "list-c.png")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
            try? FileManager.default.removeItem(at: third)
        }

        let state = AppState()
        let originalID = state.id
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)
        #expect(state.fileList == nil)
        #expect(state.navigatorContributions.isEmpty)

        state.appendToFileList(urls: [second])
        #expect(state.id == originalID)
        #expect(state.fileList?.items.count == 2)
        #expect(!state.navigatorContributions.isEmpty)
        #expect(state.isNavigatorPanelExplicitlyVisible == false)
        #expect(state.sourceFingerprint == nil)

        let listed = state.toConfig()
        #expect(listed.fileList?.items.count == 2)
        #expect(listed.historyMenuSymbolName == "photo.on.rectangle")
        #expect(listed.historyMenuDisplayName.contains("2"))

        state.appendToFileList(urls: [third])
        #expect(state.id == originalID)
        #expect(state.fileList?.items.count == 3)
        #expect(state.toConfig().historyMenuDisplayName.contains("3"))

        let currentID = state.fileList?.currentID
        let otherID = state.fileList?.items.first(where: { $0.id != currentID })?.id
        #expect(otherID != nil)
        if let otherID {
            state.performNavigatorAction(
                NavigatorAction(contributionID: AppState.fileListNavigatorID, kind: .activate, itemIDs: [otherID])
            )
            #expect(state.fileList?.currentID == otherID)
            #expect(state.originalImageName == second.lastPathComponent || state.originalImageName == third.lastPathComponent)
            #expect(state.imageURL?.resolvingSymlinksInPath() == state.fileList?.currentItem?.url.resolvingSymlinksInPath())
        }
        #expect(state.fileList?.items.count == 3)
        #expect(state.id == originalID)

        if let removeID = state.fileList?.items.last?.id {
            state.performNavigatorAction(
                NavigatorAction(contributionID: AppState.fileListNavigatorID, kind: .remove, itemIDs: [removeID])
            )
        }
        #expect(state.fileList?.items.count == 3)
        #expect(state.id == originalID)

        if let remainingExtra = state.fileList?.items.first(where: { $0.id != state.fileList?.currentID })?.id {
            state.performNavigatorAction(
                NavigatorAction(contributionID: AppState.fileListNavigatorID, kind: .remove, itemIDs: [remainingExtra])
            )
        }
        #expect(state.fileList?.items.count == 3)
        #expect(!state.navigatorContributions.isEmpty)
        #expect(state.isNavigatorPanelExplicitlyVisible == false)
        #expect(state.id == originalID)
    }

    @Test func openingFileListRevealsNavigatorThenAutoHides() async throws {
        let first = try writeTestPNG(name: "reveal-list-a.png")
        let second = try writeTestPNG(name: "reveal-list-b.png")
        defer { for url in [first, second] { try? FileManager.default.removeItem(at: url) } }
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.installFileList(kind: .image, urls: [first, second], preservesIdentity: true)
        #expect(state.isNavigatorPanelExplicitlyVisible)
        try await Task.sleep(for: .seconds(3.2))
        #expect(!state.isNavigatorPanelExplicitlyVisible)
    }

    @Test func navigatorOpenRevealOnlyAppliesToHoverMode() {
        let state = AppState(isIncognito: true)
        defer { state.resetContent() }
        state.setNavigatorPanelVisibilityMode(.hidden)
        state.revealNavigatorPanelAfterContentOpen()
        #expect(!state.isNavigatorPanelExplicitlyVisible)
        state.setNavigatorPanelVisibilityMode(.always)
        state.revealNavigatorPanelAfterContentOpen()
        #expect(!state.isNavigatorPanelExplicitlyVisible)
    }

    @Test func movingFileListItemsUpdatesNavigatorAndHistoryOrder() throws {
        let first = try writeTestPNG(name: "move-list-a.png")
        let second = try writeTestPNG(name: "move-list-b.png")
        let third = try writeTestPNG(name: "move-list-c.png")
        defer {
            for url in [first, second, third] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)
        state.appendToFileList(urls: [second, third])
        let originalItems = try #require(state.fileList?.items)
        let movingID = originalItems[0].id
        let destinationID = originalItems[2].id

        state.performNavigatorAction(
            NavigatorAction(
                contributionID: AppState.fileListNavigatorID,
                kind: .move,
                itemIDs: [movingID],
                destinationItemID: destinationID,
                movePosition: .after
            )
        )

        let expectedIDs = [originalItems[1].id, originalItems[2].id, originalItems[0].id]
        #expect(state.fileList?.items.map(\.id) == expectedIDs)
        #expect(state.navigatorContributions.first?.items.map(\.id) == expectedIDs)
        #expect(HistoryRepository.shared.config(id: state.id)?.fileList?.items.map(\.id) == expectedIDs)

        state.performNavigatorAction(
            NavigatorAction(
                contributionID: AppState.fileListNavigatorID,
                kind: .move,
                itemIDs: [expectedIDs[0]],
                movePosition: .end
            )
        )
        let endDropIDs = [expectedIDs[1], expectedIDs[2], expectedIDs[0]]
        #expect(state.fileList?.items.map(\.id) == endDropIDs)
        #expect(HistoryRepository.shared.config(id: state.id)?.fileList?.items.map(\.id) == endDropIDs)
    }

    @Test func cueBasedFileListsNeverAdvertiseReordering() {
        let cue = FileListCueInfo(startCueFrames: 0, title: "Track")
        let list = FileListState(
            kind: .audio,
            items: [
                FileListItem(id: "a", path: "/tmp/album.flac", displayName: "A", cue: cue),
                FileListItem(id: "b", path: "/tmp/album.flac", displayName: "B", cue: cue)
            ],
            currentID: "a"
        )

        #expect(list.isPresentable)
        #expect(list.isCueBased)
        #expect(!list.isReorderable)

        let state = AppState()
        state.fileList = list
        state.syncFileListNavigator()
        state.moveFileListItems(ids: ["a"], destinationID: "b", position: .after)
        #expect(state.fileList?.items.map(\.id) == ["a", "b"])
        #expect(state.navigatorContributions.first?.allowedActions.contains(.move) == false)
    }

    @Test func imageDropAppendsImagesAndIgnoresOtherFileTypes() throws {
        let first = try writeTestPNG(name: "drop-list-a.png")
        let second = try writeTestPNG(name: "drop-list-b.png")
        let video = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-ignored.mp4")
        let text = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-ignored.txt")
        try Data().write(to: video)
        try Data("ignored".utf8).write(to: text)
        defer {
            for url in [first, second, video, text] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)

        #expect(state.appendMatchingDroppedFiles(urls: [video, second, text]))
        #expect(state.fileList?.items.map(\.displayName).contains(second.lastPathComponent) == true)
        #expect(state.fileList?.items.contains(where: { $0.path == video.path || $0.path == text.path }) == false)

        let itemCount = state.fileList?.items.count
        #expect(!state.appendMatchingDroppedFiles(urls: [video, text]))
        #expect(state.fileList?.items.count == itemCount)
    }

    @Test func openedContentOnlyAcceptsMatchingDroppedFileType() throws {
        let image = try writeTestPNG(name: "type-lock.png")
        let text = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-type-lock.txt")
        try Data("text".utf8).write(to: text)
        defer {
            try? FileManager.default.removeItem(at: image)
            try? FileManager.default.removeItem(at: text)
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: text)

        #expect(state.matchingDroppedFiles(urls: [image]).isEmpty)
        #expect(state.matchingDroppedFiles(urls: [image, text]) == [text])
    }

    @Test func dockMixedDropCreatesACollectionTree() throws {
        let first = try writeTestPNG(name: "dock-list-a.png")
        let second = try writeTestPNG(name: "dock-list-b.png")
        let text = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-dock-ignored.txt")
        try Data("ignored".utf8).write(to: text)
        defer {
            for url in [first, second, text] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)

        AppDelegate().openDroppedFiles([text, second], into: state)

        let files = try #require(state.archiveSession?.source.localFiles)
        #expect(files.count == 2)
        #expect(files.contains { TestFileIdentity.equals($0.path, text.path) })
        #expect(files.contains { TestFileIdentity.equals($0.path, second.path) })
    }

    @Test func openWithFilesAlwaysCreatesANewFoilWindow() throws {
        let delegate = AppDelegate()
        let existing = AppState()
        let existingController = FloatingWindowController(appState: existing)
        delegate.addWindowController(existingController)
        defer {
            for controller in delegate.windowControllers {
                HistoryManager.shared.removeFromHistory(controller.appState.toConfig())
                controller.close()
            }
        }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-open-with.txt")
        try Data("opened from Open With".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        existing.text = "正在查看的内容"

        delegate.application(NSApp, openFiles: [file.path])

        #expect(delegate.windowControllers.count == 2, "“打开方式”没有新建箔片")
        let opened = delegate.windowControllers.first { $0.appState !== existing }
        #expect(opened?.appState.textURL != nil, "“打开方式”没有在新箔片里打开文件")
        #expect(existing.text == "正在查看的内容", "“打开方式”覆盖了当前箔片的内容")
    }

    /// “打开方式”打开音视频时要先异步判定可播性；在途期间箔片仍是空白状态，
    /// 不能被当成“没有可打开的文件”提前回收，否则内容只会写进历史而没有窗口呈现。
    @Test func openWithAudioKeepsTheNewFoilWhilePlayabilityIsPending() async throws {
        let delegate = AppDelegate()
        defer {
            for controller in delegate.windowControllers {
                HistoryManager.shared.removeFromHistory(controller.appState.toConfig())
                controller.close()
            }
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-open-with-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("open-with.wav")
        try writeSilentWAV(to: audio)

        delegate.application(NSApp, openFiles: [audio.path])

        let opened = try #require(delegate.windowControllers.first, "“打开方式”在可播性判定期间关闭了箔片")
        #expect(opened.window?.isVisible == true, "“打开方式”在可播性判定期间关闭了箔片")

        for _ in 0..<200 where opened.appState.imageURL == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(opened.appState.imageURL?.path == audio.path, "“打开方式”没有在新箔片里打开音频")
        #expect(delegate.windowControllers.count == 1, "音频打开不应残留多余箔片")
    }

    /// 损坏媒体应报告打开失败，并收回为此次打开创建的空白箔。
    @Test func openWithUnplayableMediaReportsFailureAndClosesBlankFoil() async throws {
        let delegate = AppDelegate()
        defer {
            for controller in delegate.windowControllers {
                HistoryManager.shared.removeFromHistory(controller.appState.toConfig())
                controller.close()
            }
        }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-corrupt.mp4")
        try Data("not a real movie".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        var failures: [FileOpenFeedback] = []
        let observer = NotificationCenter.default.addObserver(forName: .fileOpenFeedback, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                failures.append(contentsOf: notification.userInfo?["failures"] as? [FileOpenFeedback] ?? [])
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        delegate.application(NSApp, openFiles: [file.path])

        let opened = try #require(delegate.windowControllers.first)
        for _ in 0..<200 where opened.appState.pendingContentOpenCount > 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(opened.window?.isVisible == false)
        #expect(!opened.appState.isQuickLookDocument)
        #expect(failures.contains { $0.url == file && $0.reason == .failed })
    }

    /// 多份同类文件（会拆成多个分组）也只新建有内容的箔片，不额外留下空箔。
    @Test func openWithMultipleFilesDoesNotLeaveABlankFoil() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        let existing = AppState()
        let existingController = FloatingWindowController(appState: existing)
        delegate.addWindowController(existingController)
        let baseline = Set(delegate.windowControllers.map(ObjectIdentifier.init))
        defer {
            for controller in delegate.windowControllers where !baseline.contains(ObjectIdentifier(controller)) {
                HistoryManager.shared.removeFromHistory(controller.appState.toConfig())
                controller.close()
            }
            existingController.close()
            HistoryManager.shared.removeFromHistory(existing.toConfig())
        }

        let first = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-multi-a.txt")
        let second = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-multi-b.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }

        existing.text = "正在查看的内容"

        delegate.application(NSApp, openFiles: [first.path, second.path])

        let opened = delegate.windowControllers.filter { !baseline.contains(ObjectIdentifier($0)) }
        #expect(opened.count == 2, "两份文件应各开一扇箔片，而不是空箔加两扇")
        #expect(opened.allSatisfy { $0.appState.textURL != nil }, "存在没有内容的空箔")
        #expect(existing.text == "正在查看的内容", "“打开方式”覆盖了当前箔片的内容")
    }

    @Test func inWindowMixedDropCreatesACollectionTree() async throws {
        let first = try writeTestPNG(name: "window-list-a.png")
        let second = try writeTestPNG(name: "window-list-b.png")
        let text = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-\(UUID().uuidString)-window-ignored.txt")
        try Data("ignored".utf8).write(to: text)
        defer {
            for url in [first, second, text] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)
        let providers = [text, second].map { url in
            let provider = NSItemProvider()
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.fileURL.identifier,
                visibility: .all
            ) { completion in
                completion(url.absoluteString.data(using: .utf8), nil)
                return nil
            }
            return provider
        }
        let accepted = await withCheckedContinuation { continuation in
            state.handleDrop(providers: providers) { success in
                continuation.resume(returning: success)
            }
        }

        #expect(accepted)
        let files = try #require(state.archiveSession?.source.localFiles)
        #expect(files.count == 2)
        #expect(files.contains { TestFileIdentity.equals($0.path, text.path) })
        #expect(files.contains { TestFileIdentity.equals($0.path, second.path) })
    }

    @Test func windowFileDropCreatesListsWithoutEditingExistingLists() throws {
        let first = try writeTestPNG(name: "native-drop-a.png")
        let second = try writeTestPNG(name: "native-drop-b.png")
        let third = try writeTestPNG(name: "native-drop-c.png")
        let fourth = try writeTestPNG(name: "native-drop-d.png")
        defer {
            for url in [first, second, third, fourth] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let blank = AppState()
        defer { HistoryManager.shared.removeFromHistory(blank.toConfig()) }
        #expect(blank.handleDroppedFileURLs([first, second]))
        #expect(blank.fileList?.items.map(\.displayName) == [first.lastPathComponent, second.lastPathComponent])

        let single = AppState()
        defer { HistoryManager.shared.removeFromHistory(single.toConfig()) }
        single.openFile(url: first)
        #expect(single.handleDroppedFileURLs([second]))
        #expect(single.fileList == nil)
        #expect(TestFileIdentity.equals(single.imageURL, first))

        #expect(single.handleDroppedFileURLs([third, fourth]))
        #expect(single.fileList == nil)
        #expect(TestFileIdentity.equals(single.imageURL, first))
    }

    @Test func rootHostingViewOwnsNativeFileDropDestination() {
        let state = AppState()
        let hostingView = FileDropHostingView(rootView: ContentView(appState: state), appState: state)
        #expect(hostingView.responds(to: NSSelectorFromString("draggingEntered:")))
        #expect(hostingView.responds(to: NSSelectorFromString("performDragOperation:")))
        #expect(hostingView.registeredDraggedTypes.contains(.fileURL))
    }

    @Test func navigatorRowsAreNotTreatedAsWindowDragBackgrounds() {
        #expect(NavigatorPanel.shouldDragAttachedFoofoil(
            commandPressed: false,
            onResizeHandle: false,
            hitView: MovableWindowBackgroundNSView()
        ))
        #expect(!NavigatorPanel.shouldDragAttachedFoofoil(
            commandPressed: false,
            onResizeHandle: false,
            hitView: NSButton()
        ))
        #expect(!NavigatorPanel.shouldDragAttachedFoofoil(
            commandPressed: false,
            onResizeHandle: false,
            hitView: NSView()
        ))
    }

    @Test func navigatorAutoSwapsSideAtScreenEdge() {
        let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let panelWidth: CGFloat = 200

        func panel(minX: CGFloat) -> NSRect {
            NSRect(x: minX, y: 100, width: panelWidth, height: 400)
        }

        // 左挂面板超出屏幕，右侧完整放得下 → 换到右侧。
        let clippedLeft = panel(minX: -panelWidth * 2 / 3)
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .left,
            panelFrame: clippedLeft,
            windowFrame: NSRect(x: 0, y: 0, width: 300, height: 400),
            screenVisibleFrame: screen
        ) == .right)

        // 即使只超出一小部分，也换到另一侧。
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .left,
            panelFrame: panel(minX: -panelWidth / 4),
            windowFrame: NSRect(x: 0, y: 0, width: 300, height: 400),
            screenVisibleFrame: screen
        ) == .right)

        // 另一侧放不下（窗口几乎占满屏幕宽，换边后依旧出屏）→ 不换。
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .right,
            panelFrame: panel(minX: 950),
            windowFrame: NSRect(x: 40, y: 0, width: 950, height: 400),
            screenVisibleFrame: screen
        ) == nil)

        // 相邻屏幕可显示侧栏时，仍以主窗口所在屏幕为准。
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .left,
            panelFrame: panel(minX: -100),
            windowFrame: NSRect(x: 0, y: 0, width: 300, height: 400),
            screenVisibleFrame: screen
        ) == .right)
        // 已完整位于主窗口所在屏幕内时保持当前方向。
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .left,
            panelFrame: panel(minX: 0),
            windowFrame: NSRect(x: 208, y: 0, width: 300, height: 400),
            screenVisibleFrame: screen
        ) == nil)
    }

    @Test func navigatorAutoSwapIgnoresVerticalClippingAndDoesNotBounce() {
        let screen = NSRect(x: 0, y: 40, width: 1000, height: 740)
        let window = NSRect(x: 50, y: 0, width: 300, height: 800)
        let left = NSRect(x: -158, y: 0, width: 200, height: 800)
        let right = NSRect(x: 358, y: 0, width: 200, height: 800)
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .left, panelFrame: left, windowFrame: window,
            screenVisibleFrame: screen
        ) == .right)
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .right, panelFrame: right, windowFrame: window,
            screenVisibleFrame: screen
        ) == nil)
        let mirroredWindow = NSRect(x: 650, y: 0, width: 300, height: 800)
        #expect(NavigatorPanelMetrics.autoSwapTargetSide(
            current: .right,
            panelFrame: NSRect(x: 958, y: 0, width: 200, height: 800),
            windowFrame: mirroredWindow, screenVisibleFrame: screen
        ) == .left)
    }

    @Test func fileListKeyDownNavigatesAdjacentItems() throws {
        let first = try writeTestPNG(name: "key-a.png")
        let second = try writeTestPNG(name: "key-b.png")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)
        state.appendToFileList(urls: [second])
        let firstID = try #require(state.fileList?.currentID)

        func keyEvent(keyCode: UInt16, characters: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 124, modifiers: [.function, .numericPad])))
        #expect(state.fileList?.currentID != firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 126, modifiers: [.function, .numericPad])))
        #expect(state.fileList?.currentID == firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 45, characters: "n", modifiers: .control)))
        #expect(state.fileList?.currentID != firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 35, characters: "p", modifiers: .control)))
        #expect(state.fileList?.currentID == firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 3, characters: "f", modifiers: .control)))
        #expect(state.fileList?.currentID != firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 11, characters: "b", modifiers: .control)))
        #expect(state.fileList?.currentID == firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 125, modifiers: [.function, .numericPad])))
        #expect(state.fileList?.currentID != firstID)
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 123, modifiers: [.function, .numericPad])))
        #expect(state.fileList?.currentID == firstID)
    }

    /// 方向键的 modifierFlags 恒带 .function/.numericPad，判断“无修饰键”时必须剔除。
    @Test func arrowKeyEventsKeepFunctionAndNumericPadFlags() {
        func arrowEvent(_ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 124
            )!
        }

        #expect(KeyboardShortcut.effectiveModifiers(for: arrowEvent([.function, .numericPad])).isEmpty)
        #expect(KeyboardShortcut.effectiveModifiers(for: arrowEvent([.function, .numericPad, .control])) == [.control])
        #expect(KeyboardShortcut.effectiveModifiers(for: arrowEvent([.command])) == [.command])
    }

    /// 音视频列表：左右键留给窗口级快退/快进（返回 false），上下键仍切换曲目。
    @Test func mediaFileListLeavesLeftRightKeysForSeeking() {
        let first = FileListItem(id: "a", path: "/tmp/foofoil-key-a.flac", bookmark: nil, displayName: "a.flac")
        let second = FileListItem(id: "b", path: "/tmp/foofoil-key-b.flac", bookmark: nil, displayName: "b.flac")
        let state = AppState()
        state.fileList = FileListState(kind: .audio, items: [first, second], currentID: first.id)

        func keyEvent(keyCode: UInt16) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.function, .numericPad],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        #expect(state.isExternalMediaDocument)
        #expect(!state.handleFileListKeyDown(keyEvent(keyCode: 123)))
        #expect(!state.handleFileListKeyDown(keyEvent(keyCode: 124)))
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 126)))
        #expect(state.handleFileListKeyDown(keyEvent(keyCode: 125)))
    }

    @Test func switchingFileListItemsPreservesBorder() throws {
        let first = try writeTestPNG(name: "border-a.png")
        let second = try writeTestPNG(name: "border-b.png")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.openFile(url: first)
        #expect(state.showBorder == false)
        state.showBorder = true
        state.appendToFileList(urls: [second])
        let firstID = try #require(state.fileList?.currentID)
        let secondID = try #require(state.fileList?.items.first(where: { $0.id != firstID })?.id)

        state.presentFileListItem(id: secondID, rotatesIdentity: false)
        #expect(state.showBorder == true)
        #expect(state.fileList?.currentID == secondID)

        state.showBorder = false
        state.presentFileListItem(id: firstID, rotatesIdentity: false)
        #expect(state.showBorder == false)
        #expect(state.fileList?.currentID == firstID)
    }

    @Test func imageListSlideshowDefaultsOffAndWrapsForward() throws {
        let first = try writeTestPNG(name: "slide-a.png")
        let second = try writeTestPNG(name: "slide-b.png")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let state = AppState()
        let previousInterval = SettingsStore.shared.imageListSlideshowInterval
        defer {
            state.stopImageListSlideshow()
            SettingsStore.shared.imageListSlideshowInterval = previousInterval
            HistoryManager.shared.removeFromHistory(state.toConfig())
        }
        state.installFileList(kind: .image, urls: [first, second], preservesIdentity: true)
        #expect(state.fileList?.isSlideshowEnabled == false)
        #expect(state.fileList?.slideshowInterval == ImageListSlideshow.defaultInterval)
        #expect(state.canToggleImageListSlideshow)

        let firstID = try #require(state.fileList?.currentID)
        let secondID = try #require(state.fileList?.items.first(where: { $0.id != firstID })?.id)
        state.presentFileListItem(id: secondID, rotatesIdentity: false)
        state.activateAdjacentFileListItem(delta: 1)
        #expect(state.fileList?.currentID == secondID)

        state.activateAdjacentFileListItem(delta: 1, wraps: true)
        #expect(state.fileList?.currentID == firstID)

        state.setImageListSlideshowEnabled(true)
        #expect(state.fileList?.isSlideshowEnabled == true)
        #expect(state.toConfig().fileList?.isSlideshowEnabled == true)

        state.setImageListSlideshowInterval(0.5)
        #expect(SettingsStore.shared.imageListSlideshowInterval == ImageListSlideshow.minInterval)
        #expect(state.fileList?.slideshowInterval == ImageListSlideshow.minInterval)
        state.setImageListSlideshowInterval(120)
        #expect(SettingsStore.shared.imageListSlideshowInterval == ImageListSlideshow.maxInterval)
        #expect(state.fileList?.slideshowInterval == ImageListSlideshow.maxInterval)
        state.setImageListSlideshowInterval(ImageListSlideshow.defaultInterval)
        #expect(SettingsStore.shared.imageListSlideshowInterval == ImageListSlideshow.defaultInterval)
        #expect(state.fileList?.slideshowInterval == ImageListSlideshow.defaultInterval)
    }

    @Test func settingsStoreClampsImageListSlideshowInterval() {
        let store = SettingsStore.shared
        let previous = store.imageListSlideshowInterval
        defer { store.imageListSlideshowInterval = previous }

        store.imageListSlideshowInterval = ImageListSlideshow.defaultInterval
        #expect(store.imageListSlideshowInterval == ImageListSlideshow.defaultInterval)
        store.imageListSlideshowInterval = 0.2
        #expect(store.imageListSlideshowInterval == ImageListSlideshow.minInterval)
        store.imageListSlideshowInterval = 90
        #expect(store.imageListSlideshowInterval == ImageListSlideshow.maxInterval)
        store.imageListSlideshowInterval = 12
        #expect(store.imageListSlideshowInterval == 12)
    }

    @Test func settingsStoreClampsMediaSeekStepInterval() {
        let store = SettingsStore.shared
        let previous = store.mediaSeekStepInterval
        defer { store.mediaSeekStepInterval = previous }

        #expect(MediaSeekStep.defaultInterval == 5)
        store.mediaSeekStepInterval = MediaSeekStep.defaultInterval
        #expect(store.mediaSeekStepInterval == MediaSeekStep.defaultInterval)
        store.mediaSeekStepInterval = 0
        #expect(store.mediaSeekStepInterval == MediaSeekStep.minInterval)
        store.mediaSeekStepInterval = 600
        #expect(store.mediaSeekStepInterval == MediaSeekStep.maxInterval)
        store.mediaSeekStepInterval = 15
        #expect(store.mediaSeekStepInterval == 15)
    }

    @Test func imageListSlideshowDecodesLegacyFileListWithoutSlideshowKeys() throws {
        let first = FileListItem(id: "a", path: "/tmp/a.png", bookmark: nil, displayName: "a.png")
        let second = FileListItem(id: "b", path: "/tmp/b.png", bookmark: nil, displayName: "b.png")
        let list = FileListState(kind: .image, items: [first, second], currentID: "b", isSlideshowEnabled: true, slideshowInterval: 8)
        let encoded = try JSONEncoder().encode(list)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "isSlideshowEnabled")
        object.removeValue(forKey: "slideshowInterval")
        let decoded = try JSONDecoder().decode(FileListState.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.isSlideshowEnabled == false)
        #expect(decoded.slideshowInterval == ImageListSlideshow.defaultInterval)
        #expect(decoded.currentID == "b")

        let stored = try JSONDecoder().decode(FileListState.self, from: encoded)
        #expect(stored.isSlideshowEnabled == true)
        #expect(stored.slideshowInterval == 8)
    }

    @Test func viewMenuIncludesSlideshowToggleForImageLists() throws {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        guard let viewMenu = NSApplication.shared.mainMenu?.items.first(where: {
            $0.submenu?.title == NSLocalizedString("View", comment: "")
        })?.submenu else {
            #expect(Bool(false), "View menu not setup")
            return
        }
        let item = viewMenu.items.first { $0.action == #selector(AppDelegate.toggleImageListSlideshowAction) }
        #expect(item != nil)
        appDelegate.updateViewMenu(viewMenu)
        #expect(item?.isHidden == true)
    }

    /// 前往菜单主键位：文件列表切项用上下（菜单里显示的那个），PDF 翻页用左右；
    /// 音视频的左右键留给窗口级快退/快进，不再作为列表快捷键。
    @Test func goMenuArrowKeysFollowCurrentContentMode() {
        let appDelegate = AppDelegate()
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        guard let goMenu = NSApplication.shared.mainMenu?.items.first(where: {
            $0.submenu?.title == NSLocalizedString("Go", comment: "")
        })?.submenu else {
            #expect(Bool(false), "Go menu not setup")
            return
        }

        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let pdfPrevious = goMenu.items.first { $0.action == #selector(AppDelegate.previousPDFPageAction) }
        let pdfNext = goMenu.items.first { $0.action == #selector(AppDelegate.nextPDFPageAction) }
        let listPrevious = goMenu.items.first {
            $0.action == #selector(AppDelegate.previousFileListItemAction)
                && $0.tag == GoMenuItemTag.fileListPrevious
        }
        let listNext = goMenu.items.first {
            $0.action == #selector(AppDelegate.nextFileListItemAction)
                && $0.tag == GoMenuItemTag.fileListNext
        }

        AppDelegate.syncGoMenuKeyEquivalents(in: goMenu, isPDFDocument: false, hasFileList: false)
        #expect(pdfPrevious?.keyEquivalent == "")
        #expect(pdfNext?.keyEquivalent == "")
        #expect(listPrevious?.keyEquivalent == "")
        #expect(listNext?.keyEquivalent == "")

        AppDelegate.syncGoMenuKeyEquivalents(in: goMenu, isPDFDocument: false, hasFileList: true)
        #expect(listPrevious?.keyEquivalent == up)
        #expect(listNext?.keyEquivalent == down)
        #expect(listPrevious?.keyEquivalentModifierMask == [])
        #expect(listNext?.keyEquivalentModifierMask == [])
        #expect(listPrevious?.keyEquivalent != left)
        #expect(listNext?.keyEquivalent != right)

        AppDelegate.syncGoMenuKeyEquivalents(in: goMenu, isPDFDocument: true, hasFileList: false)
        #expect(pdfPrevious?.keyEquivalent == left)
        #expect(pdfNext?.keyEquivalent == right)
        #expect(listPrevious?.keyEquivalent == "")

        // 隐藏备用键位只保留 ⌃ 组合，不再重复绑定上下方向键。
        let arrowExtras = goMenu.items.filter { item in
            item.tag == GoMenuItemTag.fileListExtra
                && ((item.representedObject as? String) == up || (item.representedObject as? String) == down)
        }
        #expect(arrowExtras.isEmpty)

        // 只读正文占用上下键滚动：列表切项不再抢占菜单上下键，左右键与 ⌃P/⌃N 备用键位保持不变。
        AppDelegate.syncGoMenuKeyEquivalents(
            in: goMenu,
            isPDFDocument: false,
            hasFileList: true,
            verticalArrowsScrollContent: true
        )
        #expect(listPrevious?.keyEquivalent == "")
        #expect(listNext?.keyEquivalent == "")
    }

    @Test func verticalArrowsScrollReadOnlyContentOnly() {
        let appState = AppState()
        appState.textURL = URL(fileURLWithPath: "/tmp/foofoil-readonly-\(UUID().uuidString).txt")
        appState.text = "body"
        #expect(appState.verticalArrowsScrollContent)

        appState.textURL = nil
        appState.text = ""
        #expect(!appState.verticalArrowsScrollContent)
    }

    @Test func windowConfigAndHistoryRoundTripFileList() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-filelist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = FileListItem(id: "a", path: "/tmp/a.png", bookmark: nil, displayName: "a.png")
        let second = FileListItem(id: "b", path: "/tmp/b.png", bookmark: nil, displayName: "b.png")
        let list = FileListState(kind: .image, items: [first, second], currentID: "b", title: "参考图")
        let config = WindowConfig(
            id: UUID(),
            imagePath: "/tmp/b.png",
            originalImageName: "b.png",
            contentKind: .image,
            fileList: list
        )

        let encoded = try JSONEncoder().encode(config)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "fileList")
        let legacy = try JSONDecoder().decode(WindowConfig.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.fileList == nil)

        let decoded = try JSONDecoder().decode(WindowConfig.self, from: encoded)
        #expect(decoded.fileList?.items.map(\.id) == ["a", "b"])
        #expect(decoded.fileList?.currentID == "b")
        #expect(decoded.fileList?.title == "参考图")
        #expect(decoded.fileList?.isSlideshowEnabled == false)
        #expect(decoded.fileList?.slideshowInterval == ImageListSlideshow.defaultInterval)
        #expect(decoded.historyMenuDisplayName.contains("参考图"))
        #expect(decoded.historyMenuDisplayName.contains("2"))

        let database = try HistoryDatabase(databaseURL: directory.appendingPathComponent("history.sqlite3"))
        try database.upsert(config)
        let stored = try #require(try database.config(id: config.id))
        #expect(stored.id == config.id)
        #expect(stored.fileList?.items.count == 2)
        #expect(stored.storedDisplayTitle?.contains("参考图") == true)
        #expect(stored.storedDisplayTitle?.contains("2") == true)
        #expect(stored.sourceFingerprint == nil)

        let member = WindowConfig(
            id: UUID(),
            imagePath: "/tmp/a.png",
            originalImageName: "a.png",
            contentKind: .image,
            sourceFingerprint: "file:/tmp/a.png"
        )
        try database.upsert(member)
        let listAfter = try #require(try database.config(id: config.id))
        #expect(listAfter.fileList?.items.count == 2)

        try database.rename(id: config.id, title: "新标题")
        let renamed = try #require(try database.config(id: config.id))
        #expect(renamed.historyMenuDisplayName.contains("新标题"))
        #expect(renamed.historyMenuDisplayName.contains("2"))
        #expect(renamed.fileList?.title == "新标题")
        #expect(renamed.originalImageName == "b.png")

        try database.rename(id: config.id, title: "  ")
        let untitled = try #require(try database.config(id: config.id))
        #expect(untitled.fileList?.title == nil)
        #expect(untitled.historyMenuDisplayName.contains("2"))
        #expect(untitled.originalImageName == "b.png")

        // 旧版列表改名曾把标题写进 original_filename；读取时应迁回列表标题。
        let legacyRenamed = WindowConfig(
            id: UUID(),
            imagePath: "/tmp/b.png",
            originalImageName: "旧列表标题",
            contentKind: .image,
            fileList: FileListState(kind: .image, items: [first, second], currentID: "b")
        )
        try database.upsert(legacyRenamed)
        let migrated = try #require(try database.config(id: legacyRenamed.id))
        #expect(migrated.fileList?.title == "旧列表标题")
        #expect(migrated.historyMenuDisplayName.contains("旧列表标题"))
        #expect(migrated.historyMenuDisplayName.contains("2"))
    }

    @Test func fileListHistoryDisplayTitleSharesSourceWithHistory() {
        let first = FileListItem(id: "a", path: "/tmp/a.png", bookmark: nil, displayName: "a.png")
        let second = FileListItem(id: "b", path: "/tmp/b.png", bookmark: nil, displayName: "b.png")

        func config(for list: FileListState) -> WindowConfig {
            WindowConfig(
                id: UUID(),
                imagePath: "/tmp/a.png",
                originalImageName: "a.png",
                contentKind: .image,
                fileList: list
            )
        }

        // 自定义标题附项数，与历史记录展示标题同源。
        let titled = FileListState(kind: .image, items: [first, second], currentID: "a", title: " 夜曲 ")
        #expect(titled.historyDisplayTitle.contains("夜曲"))
        #expect(titled.historyDisplayTitle.contains("2"))
        #expect(titled.historyDisplayTitle == config(for: titled).historyMenuDisplayName)

        // 无标题时回退为本地化“类型（项数）”，仍与历史标题一致。
        let untitled = FileListState(kind: .image, items: [first, second], currentID: "a")
        #expect(untitled.historyDisplayTitle.contains("2"))
        #expect(untitled.historyDisplayTitle == config(for: untitled).historyMenuDisplayName)

        // CUE 列表沿用专辑标题并保持 CUE 标记条件成立。
        let cueInfo = FileListCueInfo(startCueFrames: 0, sectionID: "s1")
        let cueTracks = [
            FileListItem(id: "t1", path: "/tmp/a.flac", displayName: "Track 1", cue: cueInfo),
            FileListItem(id: "t2", path: "/tmp/a.flac", displayName: "Track 2", cue: cueInfo)
        ]
        let cueList = FileListState(kind: .audio, items: cueTracks, currentID: "t1", title: "专辑")
        #expect(cueList.isCueBased)
        #expect(cueList.historyDisplayTitle.contains("专辑"))
        #expect(cueList.historyDisplayTitle == config(for: cueList).historyMenuDisplayName)
    }

    @Test func multiSectionFileListDerivesTitleFromSections() {
        let firstSection = FileListSection(id: "a", title: "Album A", format: .folder, directoryPath: "/tmp/a")
        let secondSection = FileListSection(id: "b", title: "Album B", format: .folder, directoryPath: "/tmp/b")
        let items = [
            FileListItem(id: "1", path: "/tmp/a/01.flac", displayName: "01.flac", sectionID: "a"),
            FileListItem(id: "2", path: "/tmp/b/01.flac", displayName: "01.flac", sectionID: "b")
        ]
        let list = FileListState(kind: .audio, items: items, currentID: "1", sections: [firstSection, secondSection])

        // 多分区不再沿用首个目录的自动标题，而是推导“首分区 + 等 N 个”。
        #expect(list.title == nil)
        #expect(list.displayTitle.contains("Album A"))
        #expect(list.displayTitle.contains("2"))
        #expect(list.historyDisplayTitle.contains("2"))

        // 用户改名后始终优先展示自定义标题。
        var renamed = list
        renamed.title = "我的合集"
        renamed.isCustomTitle = true
        #expect(renamed.displayTitle == "我的合集")
        #expect(renamed.historyDisplayTitle.contains("我的合集"))
        #expect(renamed.historyDisplayTitle.contains("2"))

        // 单分区直接用分区名；超长分区名在派生标题里截断。
        let single = FileListState(kind: .audio, items: [items[0]], currentID: "1", sections: [firstSection])
        #expect(single.displayTitle == "Album A")

        let longSection = FileListSection(
            id: "c",
            title: "This Is A Very Long Album Name That Exceeds The Display Limit",
            format: .folder,
            directoryPath: "/tmp/c"
        )
        let longList = FileListState(
            kind: .audio,
            items: [items[0], items[1]],
            currentID: "1",
            sections: [longSection, secondSection]
        )
        #expect(longList.displayTitle.contains("…"))
        #expect(!longList.displayTitle.contains("That Exceeds The Display Limit"))
    }

    @Test func mediaPlaybackModeCyclesAndAdvancesFileList() throws {
        let first = try writeTestMedia(name: "mode-a.mp3")
        let second = try writeTestMedia(name: "mode-b.mp3")
        let third = try writeTestMedia(name: "mode-c.mp3")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
            try? FileManager.default.removeItem(at: third)
        }

        let state = AppState()
        defer { HistoryManager.shared.removeFromHistory(state.toConfig()) }
        state.installFileList(kind: .audio, urls: [first, second, third], preservesIdentity: true)

        #expect(state.mediaPlaybackMode == .sequentialLoop)
        #expect(!state.shouldLoopCurrentItem)
        #expect(state.toConfig().mediaPlaybackMode == .sequentialLoop)

        let ids = try #require(state.fileList?.items.map(\.id))
        #expect(ids.count == 3)
        let firstID = ids[0]
        let secondID = ids[1]
        let thirdID = ids[2]
        #expect(state.fileList?.currentID == firstID)

        #expect(state.activateMediaListItem(delta: -1))
        #expect(state.fileList?.currentID == thirdID)
        #expect(state.activateMediaListItem(delta: 1))
        #expect(state.fileList?.currentID == firstID)

        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID == secondID)
        state.presentFileListItem(id: thirdID, rotatesIdentity: false)
        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID == firstID)

        state.mediaPlaybackMode = .sequential
        state.presentFileListItem(id: thirdID, rotatesIdentity: false)
        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID == thirdID)
        #expect(state.peekNextPlaybackItem() == nil)
        state.presentFileListItem(id: firstID, rotatesIdentity: false)
        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID == secondID)
        let peeked = try #require(state.peekNextPlaybackItem())
        #expect(peeked.url.resolvingSymlinksInPath() == third.resolvingSymlinksInPath())
        #expect(peeked.range == nil)

        state.mediaPlaybackMode = .sequentialLoop
        state.presentFileListItem(id: thirdID, rotatesIdentity: false)
        let wrapped = try #require(state.peekNextPlaybackItem())
        #expect(wrapped.url.resolvingSymlinksInPath() == first.resolvingSymlinksInPath())

        state.presentFileListItem(id: secondID, rotatesIdentity: false)
        state.mediaPlaybackMode = .singleLoop
        #expect(state.shouldLoopCurrentItem)
        #expect(state.peekNextPlaybackItem() == nil)
        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID == secondID)

        state.mediaPlaybackMode = .shuffle
        #expect(!state.shouldLoopCurrentItem)
        state.advanceFileListAfterPlayback()
        #expect(state.fileList?.currentID != secondID)
        #expect(ids.contains(try #require(state.fileList?.currentID)))

        state.mediaPlaybackMode = .sequential
        state.cycleMediaPlaybackMode()
        #expect(state.mediaPlaybackMode == .sequentialLoop)
        state.cycleMediaPlaybackMode()
        #expect(state.mediaPlaybackMode == .shuffle)
        state.cycleMediaPlaybackMode()
        #expect(state.mediaPlaybackMode == .singleLoop)
        state.cycleMediaPlaybackMode()
        #expect(state.mediaPlaybackMode == .sequential)
    }

    @Test func windowConfigDecodesLegacyLoopingAndRoundTripsPlaybackMode() throws {
        let first = FileListItem(id: "a", path: "/tmp/a.mp3", bookmark: nil, displayName: "a.mp3")
        let second = FileListItem(id: "b", path: "/tmp/b.mp3", bookmark: nil, displayName: "b.mp3")
        let list = FileListState(kind: .audio, items: [first, second], currentID: "a")

        let listedLooping = WindowConfig(
            id: UUID(),
            imagePath: "/tmp/a.mp3",
            originalImageName: "a.mp3",
            contentKind: .audio,
            mediaPlaybackMode: .singleLoop,
            fileList: list
        )
        let listedEncoded = try JSONEncoder().encode(listedLooping)
        var listedObject = try #require(JSONSerialization.jsonObject(with: listedEncoded) as? [String: Any])
        listedObject.removeValue(forKey: "mediaPlaybackMode")
        listedObject["isVideoLooping"] = true
        let listedLegacy = try JSONDecoder().decode(
            WindowConfig.self,
            from: JSONSerialization.data(withJSONObject: listedObject)
        )
        #expect(listedLegacy.mediaPlaybackMode == .sequentialLoop)

        var sequentialObject = listedObject
        sequentialObject["isVideoLooping"] = false
        let sequentialLegacy = try JSONDecoder().decode(
            WindowConfig.self,
            from: JSONSerialization.data(withJSONObject: sequentialObject)
        )
        #expect(sequentialLegacy.mediaPlaybackMode == .sequential)

        let singleEncoded = try JSONEncoder().encode(WindowConfig(
            id: UUID(),
            imagePath: "/tmp/a.mp3",
            originalImageName: "a.mp3",
            contentKind: .audio
        ))
        var singleObject = try #require(JSONSerialization.jsonObject(with: singleEncoded) as? [String: Any])
        singleObject.removeValue(forKey: "mediaPlaybackMode")
        singleObject.removeValue(forKey: "fileList")
        singleObject["isVideoLooping"] = true
        let singleLoopLegacy = try JSONDecoder().decode(
            WindowConfig.self,
            from: JSONSerialization.data(withJSONObject: singleObject)
        )
        #expect(singleLoopLegacy.mediaPlaybackMode == .singleLoop)
        #expect(singleLoopLegacy.fileList == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-playback-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try HistoryDatabase(databaseURL: directory.appendingPathComponent("history.sqlite3"))

        for mode in MediaPlaybackMode.allCases {
            let config = WindowConfig(
                id: UUID(),
                imagePath: "/tmp/a.mp3",
                originalImageName: "a.mp3",
                contentKind: .audio,
                mediaPlaybackMode: mode,
                fileList: list
            )
            try database.upsert(config)
            let stored = try #require(try database.config(id: config.id))
            #expect(stored.mediaPlaybackMode == mode)
        }
    }

    private func writeTestPNG(name: String, size: NSSize = NSSize(width: 2, height: 2)) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-\(UUID().uuidString)-\(name)")
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
        return url
    }

    private func writeTestMedia(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("foofoil-\(UUID().uuidString)-\(name)")
        try Data("fake media".utf8).write(to: url)
        return url
    }

    /// 写一个最小可播放的 16-bit PCM WAV，供音视频可播性判定测试使用。
    private func writeSilentWAV(to url: URL, sampleRate: UInt32 = 8000, sampleCount: UInt32 = 800) throws {
        func littleEndian32(_ value: UInt32) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
        }
        func littleEndian16(_ value: UInt16) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]
        }
        let dataSize = sampleCount * 2
        var bytes = Array("RIFF".utf8) + littleEndian32(36 + dataSize) + Array("WAVE".utf8)
        bytes += Array("fmt ".utf8) + littleEndian32(16) + littleEndian16(1) + littleEndian16(1)
        bytes += littleEndian32(sampleRate) + littleEndian32(sampleRate * 2)
        bytes += littleEndian16(2) + littleEndian16(16)
        bytes += Array("data".utf8) + littleEndian32(dataSize)
        bytes += [UInt8](repeating: 0, count: Int(dataSize))
        try Data(bytes).write(to: url)
    }
}

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct AudioTerminationTests {
    @Test func queuedLeaseReleaseSurvivesCloseAndControllerDisposal() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).wav")
        var controller: AudioPlaybackController? = AudioPlaybackController(
            appStateID: UUID(), url: url, isLooping: false
        )
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        let firstID = UUID()
        let secondID = UUID()
        var released: [UUID] = []
        controller!.enqueuePCMRelease(clientID: firstID) { id in
            for await _ in gate { break }
            released.append(id)
        }
        let pending = controller!.enqueuePCMRelease(clientID: secondID) { id in
            released.append(id)
        }
        // 关闭会改变播放代次并清理控制器；已排队的硬件释放仍须按序执行。
        controller!.closeOutput()
        controller = nil
        #expect(released.isEmpty)
        continuation.yield(())
        continuation.finish()
        await pending.value
        #expect(released == [firstID, secondID])
    }

    @Test func terminationStopsEveryLivePCMController() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).wav")
        let controllers = (0..<2).map { _ in
            AudioPlaybackController(appStateID: UUID(), url: url, isLooping: false)
        }
        for controller in controllers { controller.isPlaying = true }

        AudioPlaybackController.stopAllOutputsForTermination()
        #expect(controllers.allSatisfy { !$0.isPlaying })
        // 重复退出请求不能重新启动输出或重复持有本地租约。
        AudioPlaybackController.stopAllOutputsForTermination()
        #expect(controllers.allSatisfy { !$0.isPlaying })
    }
}

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct ClipboardContentDetectionTests {
    @Test func detectsMarkdownHeadingsLinksFencesAndTables() {
        #expect(AppState.looksLikeMarkdown("# Title\n\nSome body text."))
        #expect(AppState.looksLikeMarkdown("See [docs](https://example.com)."))
        #expect(AppState.looksLikeMarkdown("```swift\nprint(\"hi\")\n```"))
        #expect(AppState.looksLikeMarkdown("| a | b |\n| --- | --- |\n| 1 | 2 |"))
        #expect(AppState.looksLikeMarkdown("> 引用\n\n- 项目"))
    }

    @Test func keepsPlainNotesAsNotes() {
        #expect(!AppState.looksLikeMarkdown("今天买牛奶\n鸡蛋\n面包"))
        #expect(!AppState.looksLikeMarkdown("议题 1：预算\n议题 2：排期"))
        // 单个弱特征（列表、分隔线）不足以判定为 Markdown。
        #expect(!AppState.looksLikeMarkdown("- 牛奶\n- 鸡蛋"))
        #expect(!AppState.looksLikeMarkdown("---"))
        #expect(!AppState.looksLikeMarkdown("#标签 不是标题"))
    }

    @Test func detectsHTMLDocuments() {
        #expect(AppState.looksLikeHTML("<!DOCTYPE html>\n<html><body>hi</body></html>"))
        #expect(AppState.looksLikeHTML("<html><head></head><body></body></html>"))
        #expect(AppState.looksLikeHTML("  <body>content</body>"))
        #expect(!AppState.looksLikeHTML("普通文本 < 比较符号"))
        #expect(!AppState.looksLikeHTML("just <b>bold</b> text"))
    }

    @Test func prefersPastedTextExcerptForHTMLClipboardTitle() {
        #expect(AppState.clipboardHTMLTitle(html: "<p>Hello world</p>", plainText: "Hello world") == "Hello world")
        // 纯文本不可用时从 HTML 正文提取。
        #expect(AppState.clipboardHTMLTitle(html: "<p>Hello <b>world</b></p>", plainText: nil) == "Hello world")
        #expect(AppState.clipboardHTMLTitle(html: "<p>   </p>", plainText: "  ") == nil)
        let long = String(repeating: "字", count: 40)
        #expect(AppState.clipboardHTMLTitle(html: "<p>\(long)</p>", plainText: long) == String(long.prefix(30)) + "...")
        // 折叠换行与多余空白。
        #expect(AppState.clipboardHTMLTitle(html: "", plainText: "第一行\n\n第二行") == "第一行 第二行")
    }

    @Test func ignoresURLLikeTitlesForLocalWebContent() {
        let state = AppState()
        state.openHTML("<p>正文内容</p>", originalName: "正文内容")
        #expect(state.webURL?.isFileURL == true)
        state.applyWebDocumentTitle("file:///tmp/abc.html")
        #expect(state.originalImageName == "正文内容")
        state.applyWebDocumentTitle("/tmp/abc.html")
        #expect(state.originalImageName == "正文内容")
        // 真正的网页标题仍回填。
        state.applyWebDocumentTitle("真实标题")
        #expect(state.originalImageName == "真实标题")
    }

    @Test func historyWebURLDisplayHidesLocalCachedPages() {
        let remote = WindowConfig(id: UUID(), webURLString: "https://example.com/a", actualWebURLString: "https://example.com/b")
        #expect(remote.historyWebURLDisplayString == "https://example.com/b")
        let cached = WindowConfig(id: UUID(), webURLString: "file:///tmp/cache/web.html", actualWebURLString: "file:///tmp/cache/web.html")
        #expect(cached.historyWebURLDisplayString == nil)
        let fileOnly = WindowConfig(id: UUID(), webURLString: "file:///tmp/cache/web.html")
        #expect(fileOnly.historyWebURLDisplayString == nil)
        #expect(WindowConfig(id: UUID(), text: "note").historyWebURLDisplayString == nil)
    }

    @Test func openTextAppliesMarkdownAndNoteState() {
        let markdownState = AppState()
        markdownState.openText("# 标题", isMarkdown: true)
        #expect(markdownState.text == "# 标题")
        #expect(markdownState.isMarkdownPreview)
        #expect(markdownState.isMarkdownDocument)
        #expect(markdownState.imageURL == nil)
        #expect(markdownState.webURL == nil)
        #expect(markdownState.textURL.map(AppState.isManagedCacheURL) == true)

        let noteState = AppState()
        noteState.openText("普通笔记", isMarkdown: false)
        #expect(noteState.text == "普通笔记")
        #expect(!noteState.isMarkdownPreview)
        #expect(!noteState.isMarkdownDocument)
        #expect(noteState.originalImageName == nil)
    }

    @Test func markdownHistoryTitlePrefersFirstHeading() {
        #expect(WindowConfig.markdownHistoryTitle(from: "# 我的标题\n\n正文内容") == "我的标题")
        // 跳过围栏代码块内形似标题的行，取真正的首个标题。
        #expect(WindowConfig.markdownHistoryTitle(from: "```\n# 代码注释\n```\n## 真实标题") == "真实标题")
        // 去掉装饰性结尾 # 与行内标记。
        #expect(WindowConfig.markdownHistoryTitle(from: "### **加粗** `代码` ###") == "加粗 代码")
    }

    @Test func markdownHistoryTitleFallsBackToContentLead() {
        #expect(WindowConfig.markdownHistoryTitle(from: "今天买牛奶\n鸡蛋\n面包") == "今天买牛奶")
        // 无标题时用开头文字并截断加省略号。
        let long = String(repeating: "字", count: 40)
        let title = WindowConfig.markdownHistoryTitle(from: long)
        #expect(title.hasSuffix("..."))
        #expect(title.count == 33)
        // 只有围栏代码块时没有可用标题。
        #expect(WindowConfig.markdownHistoryTitle(from: "```swift\nprint(\"hi\")\n```").isEmpty)
    }

    @Test func markdownHistoryDisplayNameUsesContentAndKeepsRename() {
        let state = AppState()
        state.openText("# 会议纪要\n\n讨论内容", isMarkdown: true)
        #expect(state.toConfig().historyMenuDisplayName == "会议纪要")

        var renamed = state.toConfig()
        renamed.originalImageName = "自定义标题"
        #expect(renamed.historyMenuDisplayName == "自定义标题")
    }

    @Test func markdownHistoryDisplayNamePrefersSourceFileName() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: url) }
        try "# 正文标题\n\n文件名应优先于正文标题".write(to: url, atomically: true, encoding: .utf8)
        let state = AppState(isIncognito: true)
        state.openTextFile(url: url)
        // 真实来源文件名优先；只有托管缓存的未命名 Markdown 才使用正文标题。
        #expect(state.toConfig().historyMenuDisplayName == url.lastPathComponent)
    }
}

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct LocalFileRefreshTests {
    @Test func reloadTextPreservesIdentityAndPresentation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try "before".write(to: url, atomically: true, encoding: .utf8)
        let state = AppState(isIncognito: true)
        state.openTextFile(url: url)
        let id = state.id
        state.textFontSize = 22
        let border = state.showBorder
        try "after".write(to: url, atomically: true, encoding: .utf8)
        #expect(state.canReloadContent)
        await state.reloadContent()
        #expect(state.text == "after")
        #expect(state.id == id)
        #expect(state.textFontSize == 22)
        #expect(state.showBorder == border)
        #expect(state.contentReloadRevision == 1)
    }

    @Test func missingTextFileKeepsDisplayedContent() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-missing-\(UUID()).txt")
        try "keep visible".write(to: url, atomically: true, encoding: .utf8)
        let state = AppState(isIncognito: true)
        state.openTextFile(url: url)
        let id = state.id
        try FileManager.default.removeItem(at: url)
        await state.reloadContent()
        #expect(state.text == "keep visible")
        #expect(state.id == id)
        #expect(!state.isLoading)
        #expect(state.contentReloadRevision == 0)
    }

    @Test func blankAndPastedTextCannotReload() {
        let state = AppState(isIncognito: true)
        #expect(!state.canReloadContent)
        state.text = "pasted"
        #expect(!state.canReloadContent)
    }
}
