import AVFoundation
import Foundation

// MARK: - 编辑期后台静默预导出缓存（内容寻址 + 硬链接复用 + 自动过期/超限清理）

enum PreExportCache {
    static let folderName = "PreExport"
    private static let maxAgeSeconds: TimeInterval = 3 * 24 * 3600 // 3 天自动过期
    private static let maxTotalBytes: Int64 = 1_500_000_000 // 全局预导出缓存上限 1.5 GB

    static func directory(in cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent(folderName, isDirectory: true)
    }

    static func sourceStamp(for sourceURL: URL) -> String {
        // Same-name replacements can share length and a whole-second modification date.
        // If the source is unavailable, never match a previously cached clip.
        guard let file = ExportFileStamp(sourceURL) else { return UUID().uuidString }
        return "\(file.inode)_\(file.modified.bitPattern)_\(file.size)"
    }

    static func fileName(stamp: String, chunk: ExportChunk, ext: String = "mp4") -> String {
        let startMs = Int((chunk.srcStart * 1000.0).rounded())
        let endMs = Int((chunk.srcEnd * 1000.0).rounded())
        return "pre_\(stamp)_\(startMs)_\(endMs).\(ext)"
    }

    static func chunkURL(in cacheDir: URL, stamp: String, chunk: ExportChunk, ext: String = "mp4") -> URL {
        directory(in: cacheDir).appendingPathComponent(fileName(stamp: stamp, chunk: chunk, ext: ext))
    }

    static func existingChunkURL(in cacheDir: URL, stamp: String, chunk: ExportChunk) -> URL? {
        for ext in ["mp4", "mov"] {
            let candidate = chunkURL(in: cacheDir, stamp: stamp, chunk: chunk, ext: ext)
            let receipt = candidate.appendingPathExtension("receipt")
            if FileManager.default.fileExists(atPath: receipt.path),
               let bytes = try? Data(contentsOf: receipt),
               let saved = try? JSONDecoder().decode(ExportFileStamp.self, from: bytes),
               saved == ExportFileStamp(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// 导出时零拷贝硬链接复用已预导出分片（兼容 .mp4 / .mov，跨卷则自动回退拷贝）
    static func reuseCachedChunk(
        in cacheDir: URL,
        stamp: String,
        chunk: ExportChunk,
        to destinationURL: URL
    ) -> ExportCheckpoint? {
        let fm = FileManager.default
        guard let src = existingChunkURL(in: cacheDir, stamp: stamp, chunk: chunk) else {
            return nil
        }
        let ext = src.pathExtension.isEmpty ? "mp4" : src.pathExtension.lowercased()
        let finalDest = destinationURL.deletingPathExtension().appendingPathExtension(ext)
        let otherExt = (ext == "mp4") ? "mov" : "mp4"
        let otherDest = destinationURL.deletingPathExtension().appendingPathExtension(otherExt)
        try? fm.createDirectory(at: finalDest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: finalDest)
        try? fm.removeItem(at: otherDest)
        do {
            try fm.linkItem(at: src, to: finalDest)
            return ExportCheckpoint(chunk, at: finalDest)
        } catch {
            do {
                try fm.copyItem(at: src, to: finalDest)
                return ExportCheckpoint(chunk, at: finalDest)
            } catch {
                return nil
            }
        }
    }

    /// 清理当前项目中已失效的分片缓存（跳过活跃 `tmp_` 临时文件，避免误删在途分片）
    static func pruneStale(in cacheDir: URL, validFileNames: Set<String>) {
        let fm = FileManager.default
        let dir = directory(in: cacheDir)
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in items {
            let name = url.lastPathComponent
            if name.hasPrefix("tmp_") { continue }
            let mediaName = url.pathExtension == "receipt" ? url.deletingPathExtension().lastPathComponent : name
            if !validFileNames.contains(mediaName) {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// 导出完成或清理项目时立即移除该项目的全部预导出缓存
    static func clear(cacheDir: URL) {
        try? FileManager.default.removeItem(at: directory(in: cacheDir))
    }

    /// 应用启动时全局扫描过期与超限预导出缓存（超 3 天删除 + 按 LRU 限制总容量 <= 1.5 GB）
    static func pruneExpired(in cacheRootDir: URL) {
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: cacheRootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let now = Date()
        var surviving: [(url: URL, modDate: Date, size: Int64)] = []
        var totalBytes: Int64 = 0

        for projDir in projectDirs {
            let preDir = directory(in: projDir)
            guard let files = try? fm.contentsOfDirectory(
                at: preDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files {
                let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mod = vals?.contentModificationDate ?? .distantPast
                let size = Int64(vals?.fileSize ?? 0)
                if file.lastPathComponent.hasPrefix("tmp_") || now.timeIntervalSince(mod) > maxAgeSeconds {
                    try? fm.removeItem(at: file)
                } else {
                    surviving.append((file, mod, size))
                    totalBytes += size
                }
            }
        }

        // 若仍超过全局容量上限，按最旧优先 LRU 淘汰
        if totalBytes > maxTotalBytes {
            let sorted = surviving.sorted { $0.modDate < $1.modDate }
            for item in sorted {
                if totalBytes <= maxTotalBytes { break }
                try? fm.removeItem(at: item.url)
                totalBytes -= item.size
            }
        }
    }
}

/// 统一媒体缓存配额管理器：单遍扫描 PreExport（3 天 TTL）、PCM/波形/720p 代理（7 天 TTL），
/// 全局总容量上限 1.5 GB（LRU 淘汰，PCM/ready/wave 成组淘汰，跳过 10 分钟内的活跃 `tmp_` 文件）。
enum MediaCacheManager {
    private static let maxPreExportAgeSeconds: TimeInterval = 3 * 24 * 3600 // 3 天
    private static let maxMediaAgeSeconds: TimeInterval = 7 * 24 * 3600 // 7 天
    private static let activeTempGraceSeconds: TimeInterval = 600 // 10 分钟内创建的 tmp_ 视为潜在活跃
    private static let maxGlobalBytes: Int64 = 1_500_000_000 // 1.5 GB

    private struct CacheEntry {
        let urls: [URL]
        let modDate: Date
        let size: Int64
    }

    static func pruneExpired(in cacheRootDir: URL) {
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: cacheRootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let now = Date()
        var entries: [CacheEntry] = []
        var totalBytes: Int64 = 0

        func removeFiles(_ urls: [URL]) {
            for u in urls { try? fm.removeItem(at: u) }
        }

        for projDir in projectDirs {
            var audioGroups: [String: (urls: [URL], latestMod: Date, totalSize: Int64)] = [:]
            guard let topItems = try? fm.contentsOfDirectory(
                at: projDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in topItems {
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    if item.lastPathComponent == PreExportCache.folderName,
                       let sub = try? fm.contentsOfDirectory(
                           at: item,
                           includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                           options: [.skipsHiddenFiles]
                       ) {
                        for file in sub {
                            let fv = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                            let mod = fv?.contentModificationDate ?? .distantPast
                            let size = Int64(fv?.fileSize ?? 0)
                            let name = file.lastPathComponent
                            let age = now.timeIntervalSince(mod)
                            if (name.hasPrefix("tmp_") && age > activeTempGraceSeconds) || (!name.hasPrefix("tmp_") && age > maxPreExportAgeSeconds) {
                                try? fm.removeItem(at: file)
                            } else {
                                entries.append(CacheEntry(urls: [file], modDate: mod, size: size))
                                totalBytes += size
                            }
                        }
                    }
                    continue
                }

                let name = item.lastPathComponent
                let mod = vals?.contentModificationDate ?? .distantPast
                let size = Int64(vals?.fileSize ?? 0)
                let age = now.timeIntervalSince(mod)

                if name.hasPrefix("tmp_") {
                    if age > activeTempGraceSeconds {
                        try? fm.removeItem(at: item)
                    }
                    continue
                }

                // 将同指纹的 audio_ / wave_ 视为原子缓存组，避免只删 .pcm 留下孤儿 .ready
                if let groupKey = audioGroupKey(for: name) {
                    var g = audioGroups[groupKey] ?? ([], mod, 0)
                    g.urls.append(item)
                    if mod > g.latestMod { g.latestMod = mod }
                    g.totalSize += size
                    audioGroups[groupKey] = g
                } else if age > maxMediaAgeSeconds {
                    try? fm.removeItem(at: item)
                } else {
                    entries.append(CacheEntry(urls: [item], modDate: mod, size: size))
                    totalBytes += size
                }
            }

            for (_, group) in audioGroups {
                if now.timeIntervalSince(group.latestMod) > maxMediaAgeSeconds {
                    removeFiles(group.urls)
                } else {
                    entries.append(CacheEntry(urls: group.urls, modDate: group.latestMod, size: group.totalSize))
                    totalBytes += group.totalSize
                }
            }
        }

        if totalBytes > maxGlobalBytes {
            let sorted = entries.sorted { $0.modDate < $1.modDate }
            for entry in sorted {
                if totalBytes <= maxGlobalBytes { break }
                removeFiles(entry.urls)
                totalBytes -= entry.size
            }
        }
    }

    private static func audioGroupKey(for fileName: String) -> String? {
        guard fileName.hasPrefix("audio_") || fileName.hasPrefix("wave_") else { return nil }
        let parts = fileName.split(separator: "_")
        guard parts.count >= 3 else { return nil }
        // fingerprint format: <mtime>_<size>
        return "\(parts[1])_\(parts[2])"
    }
}

/// 编辑期后台静默预导出调度器：
/// - 仅在播放头后方安全区（>= 8s 之前）且用户静置 >= 2.2s 后启动单并发低优先级预导出
/// - 用户一旦触摸滑轨、播放、编辑或发起正式导出，立即取消在途任务交还 100% 硬件编解码与 I/O 带宽
/// - 低电量模式或设备发热（thermalState >= .serious）时自动休眠
@MainActor
final class PreExportCoordinator {
    private let safetyMarginBehindPlayheadSec: Double = 8.0
    private let idleDebounceSeconds: TimeInterval = 2.2

    private var debounceWorkItem: DispatchWorkItem?
    private var workerTask: Task<Void, Never>?
    private var activeSessionBox: ActiveExportSessionBox?
    private var exportObserverID: UUID?
    private var isTornDown = false

    init() {
        exportObserverID = InteractionGate.shared.addExportActivatedHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.suspendForInteraction()
            }
        }
    }

    deinit {
        if let id = exportObserverID {
            InteractionGate.shared.removeExportActivatedHandler(id)
        }
    }

    func suspendForInteraction() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        activeSessionBox?.cancel()
        activeSessionBox = nil
        workerTask?.cancel()
        workerTask = nil
    }

    func teardown() {
        isTornDown = true
        if let id = exportObserverID {
            InteractionGate.shared.removeExportActivatedHandler(id)
            exportObserverID = nil
        }
        suspendForInteraction()
    }

    func schedule(
        sourceURL: URL,
        clips: [ClipSegment],
        currentSrcTime: Double,
        cacheDir: URL?,
        isAnalyzingWave: Bool,
        isPlaying: Bool
    ) {
        guard !isTornDown, let cacheDir else { return }
        // 新编辑到来时先立即取消在途预导出任务，防止并发竞争与误删 tmp_ 临时分片
        suspendForInteraction()

        guard !isAnalyzingWave, !isPlaying else { return }

        let keptClips = clips.filter { !$0.markedDelete }
        let allChunks = MediaEngine.buildChunks(from: keptClips)
        let stamp = PreExportCache.sourceStamp(for: sourceURL)
        var validNames = Set<String>()
        for chunk in allChunks {
            validNames.insert(PreExportCache.fileName(stamp: stamp, chunk: chunk, ext: "mp4"))
            validNames.insert(PreExportCache.fileName(stamp: stamp, chunk: chunk, ext: "mov"))
        }

        // 清理已经失效的旧分片缓存（跳过 tmp_）
        Task.detached(priority: .utility) {
            PreExportCache.pruneStale(in: cacheDir, validFileNames: validNames)
        }

        // 仅对播放头之前安全区内的稳定分片进行静默预导出
        let cutoff = currentSrcTime - safetyMarginBehindPlayheadSec
        guard cutoff > 2.0 else { return }

        // Check cache receipts in the worker, not on every edit on the main actor.
        let candidates = allChunks.filter { $0.srcEnd <= cutoff }
        guard !candidates.isEmpty else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.startWorker(
                sourceURL: sourceURL,
                cacheDir: cacheDir,
                stamp: stamp,
                candidates: candidates
            )
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleDebounceSeconds, execute: work)
    }

    private func startWorker(
        sourceURL: URL,
        cacheDir: URL,
        stamp: String,
        candidates: [ExportChunk]
    ) {
        guard workerTask == nil else { return }
        guard !InteractionGate.shared.isActive else { return }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical else { return }

        let sessionBox = ActiveExportSessionBox()
        activeSessionBox = sessionBox

        workerTask = Task.detached(priority: .utility) { [weak self] in
            let sourceAsset = await AVURLAsset.editingAsset(for: sourceURL)
            defer { withExtendedLifetime(sourceAsset) {} }
            let needsDecoder = !(await sourceAsset.supportsEditing)
            let preloadedVideoTrack = try? await sourceAsset.loadTracks(withMediaType: .video).first
            let preloadedAudioTrack = try? await sourceAsset.loadTracks(withMediaType: .audio).first
            let preferredTransform = preloadedVideoTrack != nil
                ? (try? await preloadedVideoTrack?.load(.preferredTransform))
                : nil

            for chunk in candidates {
                if Task.isCancelled || sessionBox.isCancelled { break }
                if InteractionGate.shared.isActive { break }
                if ProcessInfo.processInfo.isLowPowerModeEnabled { break }
                let tState = ProcessInfo.processInfo.thermalState
                if tState == .serious || tState == .critical { break }

                let outURL = PreExportCache.chunkURL(in: cacheDir, stamp: stamp, chunk: chunk)
                if PreExportCache.existingChunkURL(in: cacheDir, stamp: stamp, chunk: chunk) != nil { continue }

                do {
                    let result = try await MediaEngine.exportSingleChunk(
                        sourceURL: sourceURL,
                        chunk: chunk,
                        outputURL: outURL,
                        sessionBox: sessionBox,
                        needsDecoder: needsDecoder,
                        preloadedVideoTrack: preloadedVideoTrack,
                        preloadedAudioTrack: preloadedAudioTrack,
                        preferredTransform: preferredTransform,
                        progressHandler: { _ in }
                    )
                    if let file = ExportFileStamp(result.outputURL) {
                        try JSONEncoder().encode(file).write(to: result.outputURL.appendingPathExtension("receipt"), options: .atomic)
                    }
                } catch {
                    // 被用户交互取消或临时失败时静默退出，绝不弹窗干扰剪辑
                    break
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.activeSessionBox === sessionBox {
                    self.activeSessionBox = nil
                }
                self.workerTask = nil
            }
        }
    }
}
