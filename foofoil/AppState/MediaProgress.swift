import CryptoKit
import Foundation
import FoofoilExtensionKit

/// 列表重建会生成新的项目 ID。以来源区分单文件、列表和目录，再按文件与曲目定位。
public nonisolated struct MediaProgress: Codable, Equatable, Sendable {
    var key: String
    var path: String
    let startFrame: Int64?
    let trackID: String?
    let mode: CollectionSidebarMode?
    let seconds: Double

    // 书签解析可能为 /var 等路径补上 /private 前缀，统一到打开时的路径。
    static func normalizedPath(_ path: String) -> String {
        path.hasPrefix("/private/") ? (path as NSString).standardizingPath : path
    }

    static func key(_ scope: String, paths: [String]) -> String {
        let data = Data(Set(paths.map(normalizedPath)).sorted().joined(separator: "\0").utf8)
        return scope + ":" + Data(SHA256.hash(data: data)).base64EncodedString()
    }

    static func listKey(_ items: [FileListItem]) -> String {
        let paths = Set(items.map { $0.cue?.cueSheetPath ?? $0.path })
        let singleContainer = paths.count == 1 && items.first?.cue?.containerTrackID != nil
        return key(singleContainer ? "file" : "list", paths: Array(paths))
    }

    func matches(_ item: FileListItem) -> Bool {
        guard Self.normalizedPath(path) == Self.normalizedPath(item.path) else { return false }
        // 尚未展开的容器只有文件占位项，具体曲目由新会话按不透明 ID 恢复。
        if trackID != nil && item.cue == nil { return true }
        return startFrame == item.cue?.startCueFrames && trackID == item.cue?.containerTrackID
    }
}

extension ArchiveSource {
    var progressKey: String { MediaProgress.key("collection", paths: volumes.map(\.path)) }
}

extension AppState {
    func previousProgress(key: String) -> MediaProgress? {
        guard !isIncognito, !isArchivePreview else { return nil }
        return HistoryManager.shared.mediaProgress(key: key)
    }

    func prepareSingleMedia(url: URL) {
        guard !isArchivePreview else { return }
        pendingMediaProgress = previousProgress(key: MediaProgress.key("file", paths: [url.path]))
    }

    func initialMediaItem(_ items: [FileListItem], preferredURL: URL? = nil) -> String {
        if !isArchivePreview {
            pendingMediaProgress = previousProgress(key: MediaProgress.listKey(items))
        }
        let preferred = Self.fileListItemID(in: items, matching: preferredURL)
        if let progress = pendingMediaProgress, let item = items.first(where: progress.matches),
           preferred == nil || preferred == item.id {
            return item.id
        }
        pendingMediaProgress = nil
        return preferred ?? items[0].id
    }

    var mediaProgress: MediaProgress? {
        if let archiveSession {
            guard let preview = archiveSession.preview, var progress = preview.mediaProgress,
                  archiveSession.sidebarMode == .audio || archiveSession.sidebarMode == .video else {
                return pendingMediaProgress
            }
            // 压缩包每次解压的临时路径不同，保存包内条目标识。
            if archiveSession.source.localFiles == nil {
                guard let entry = archiveSession.mediaEntryID(for: URL(fileURLWithPath: progress.path)) else { return nil }
                progress.path = entry
            }
            return MediaProgress(key: progress.key, path: progress.path,
                startFrame: progress.startFrame, trackID: progress.trackID, mode: archiveSession.sidebarMode,
                seconds: progress.seconds)
        }
        guard appleMusicReference == nil, isExternalMediaDocument else { return nil }
        let item = fileList?.currentItem
        guard let path = item?.path ?? extensionSession?.request.primaryFileURL?.path ?? imageURL?.path else {
            return pendingMediaProgress
        }
        let key: String
        if let archive = archiveWindowOwner?.archiveSession {
            key = archive.progressKey
        } else if let fileList {
            if let cachedListProgressKey {
                key = cachedListProgressKey
            } else {
                key = MediaProgress.listKey(fileList.items)
                cachedListProgressKey = key
            }
        } else {
            key = MediaProgress.key("file", paths: [path])
        }
        let position = pendingMediaProgress?.seconds ?? agentMediaController?.currentTime
            ?? extensionSession?.mediaPlayback?.position ?? 0
        return MediaProgress(key: key, path: path, startFrame: item?.cue?.startCueFrames,
            trackID: item?.cue?.containerTrackID, mode: nil, seconds: position.isFinite ? max(0, position) : 0)
    }

    /// 只在首次装载时定位，避免全屏重挂载、换曲或更新封面时重复跳转。
    func restoreNativeProgress(_ controller: any MediaTransportControlling) {
        guard let progress = pendingMediaProgress else { return }
        pendingMediaProgress = nil
        if progress.seconds > 0 { controller.seek(to: progress.seconds) }
    }

    /// 在发布新会话、触发自动播放之前完成定位，避免播放指令覆盖异步 seek。
    func restoringProgress(in session: ContentSession) async -> ContentSession {
        guard let progress = pendingMediaProgress, session.mediaPlayback != nil else { return session }
        defer { if pendingMediaProgress == progress { pendingMediaProgress = nil } }
        do {
            if let trackID = progress.trackID {
                guard session.playbackQueue?.items.contains(where: { $0.id == trackID }) == true else { return session }
                var saved = session
                saved.playbackQueue?.currentItemID = trackID
                saved.mediaPlayback?.position = progress.seconds
                return try await ExtensionHost.shared.restorePlayback(from: saved, in: session)
            }
            guard progress.seconds > 0, session.mediaPlayback?.isSeekable == true,
                  ExtensionPlaybackSupport.isActionAvailable(.seek, in: session) else { return session }
            return try await ExtensionHost.shared.perform(mediaAction: .seek(progress.seconds), in: session)
        } catch {
            NSLog("Media resume failed: %@", error.localizedDescription)
            return session
        }
    }
}
