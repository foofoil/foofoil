import Foundation
import Testing
@testable import foofoil

@MainActor
struct MediaProgressTests {
    @Test func historyAndQuitSnapshotKeepFractionalPosition() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite3")
        let path = directory.appendingPathComponent("clip.mp4").path
        let key = MediaProgress.key("file", paths: [path])
        let progress = MediaProgress(key: key, path: path, startFrame: nil, trackID: nil, mode: nil, seconds: 19.625)
        let config = WindowConfig(id: UUID(), imagePath: path, contentKind: .video, mediaProgress: progress)
        let data = try JSONEncoder().encode([config])
        #expect(try JSONDecoder().decode([WindowConfig].self, from: data).first?.mediaProgress == progress)
        let repository = HistoryRepository(databaseURL: url)
        let cache = ContentCache(repository: repository, directories: { [directory] })
        let manager = HistoryManager(repository: repository, contentCache: cache, cacheDirectories: { [directory] })
        manager.flushPendingListSaves(finalMediaConfigs: [config])
        let reopened = try HistoryDatabase(databaseURL: url)
        #expect(try reopened.config(id: config.id)?.mediaProgress == progress)
        #expect(try reopened.mediaProgress(key: key) == progress)
        try reopened.remove(id: config.id)
        #expect(try reopened.mediaProgress(key: key) == nil)
    }

    @Test func rebuiltListMatchesCueTrackAndRejectsMissingItem() {
        let items = [0, 750].map { frame in
            FileListItem(id: UUID().uuidString, path: "/audio.flac", displayName: "Track",
                         cue: FileListCueInfo(startCueFrames: Int64(frame)))
        }
        let state = AppState(isIncognito: true)
        state.isArchivePreview = true
        let progress = MediaProgress(key: MediaProgress.listKey(items), path: "/audio.flac",
                                     startFrame: 750, trackID: nil, mode: .audio, seconds: 3.25)
        state.pendingMediaProgress = progress
        #expect(state.initialMediaItem(items) == items[1].id)
        #expect(state.pendingMediaProgress == progress)
        #expect(state.initialMediaItem([items[0]]) == items[0].id)
        #expect(state.pendingMediaProgress == nil)
    }

    @Test(arguments: ["wav", "mp4"])
    func directoryRebuildRestoresPreviewAndSeeksOnce(_ suffix: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ["a", "b"].map { directory.appendingPathComponent($0 + "." + suffix) }
        for file in files { try Data().write(to: file) }
        let state = AppState(isIncognito: true)
        state.openFileCollection(files, roots: [directory])
        let preview = try await waitForPreview(state)
        let list = try #require(preview.fileList)
        preview.presentFileListItem(id: list.items[1].id, rotatesIdentity: false)
        let controller = VideoPlayerController(appStateID: preview.id, url: files[1], isLooping: false)
        preview.agentMediaController = controller
        controller.seek(to: 7.5)
        let position = controller.currentTime
        #expect(abs(position - 7.5) < 1.0 / 75)
        let config = state.toConfig()
        #expect(config.mediaProgress?.key == MediaProgress.key("collection", paths: [directory.path]))
        #expect(config.mediaProgress?.path == list.items[1].path)
        #expect(config.mediaProgress?.seconds == position)
        state.endExtensionSessionOnWindowClose()
        let restored = AppState(isIncognito: true)
        #expect(restored.loadConfig(config))
        defer { restored.endExtensionSessionOnWindowClose() }
        let next = try await waitForPreview(restored)
        #expect(next.fileList?.currentItem?.path == list.items[1].path)
        controller.seek(to: 0)
        next.restoreNativeProgress(controller)
        #expect(controller.currentTime == position)
        controller.seek(to: 2)
        next.restoreNativeProgress(controller)
        #expect(controller.currentTime == 2)
    }

    private func waitForPreview(_ state: AppState) async throws -> AppState {
        for _ in 0..<100 {
            if let preview = state.archiveSession?.preview, preview.fileList != nil { return preview }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(state.archiveSession?.preview)
    }
}
