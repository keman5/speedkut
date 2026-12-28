import AVFoundation
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum ExportJobStatus: String, Codable, Equatable {
    case queued
    case running
    case paused
    case completed
    case failed
}

enum ExportPauseReason: String, Codable, Equatable {
    case user
    case background
}

struct ExportJob: Identifiable, Codable, Equatable {
    let id: UUID
    let projectID: UUID
    let title: String
    let baseFileName: String
    let sourceFilePath: String
    let destinationType: String // "photos" | "folder"
    let destinationFolderPath: String?
    let deleteOriginalAfterExport: Bool
    let keptClipCount: Int
    let keptClips: [ClipSegment]?
    let cacheDirPath: String?
    let chunks: [ExportChunk]
    var completedChunkIndices: [Int]
    var status: ExportJobStatus
    var pauseReason: ExportPauseReason?
    var progress: Double
    var usedPassthrough: Bool?
    var outputFileName: String?
    var errorMessage: String?
    let createdAt: Date
    var updatedAt: Date

    var totalDuration: Double {
        max(0.05, chunks.reduce(0.0) { $0 + $1.duration })
    }

    var completedChunksCount: Int {
        completedChunkIndices.count
    }

    var isToFolder: Bool {
        destinationType == "folder"
    }

    var destination: ExportDestination {
        if destinationType == "folder", let path = destinationFolderPath {
            return .originalFolder(URL(fileURLWithPath: path))
        }
        return .photos
    }

    var isIncomplete: Bool {
        status == .queued || status == .running || status == .paused
    }
}

@MainActor
final class ExportManager: ObservableObject {
    static let shared = ExportManager()
    static let keepScreenAwakeKey = "speedcut.export.keepScreenAwake"

    @Published private(set) var jobs: [ExportJob] = []
    @Published var showTasksSheet: Bool = false
    @Published private(set) var isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled

    private weak var store: ProjectStore?
    private let fileManager = FileManager.default
    private let jobsRootDir: URL
    private let manifestURL: URL

    private var workerTask: Task<Void, Never>?
    private var activeJobID: UUID?
    private var activeSessionBox: ActiveExportSessionBox?
    private var isPausingForBackground = false
    private var lastBackgroundTimestamp: CFAbsoluteTime = 0
    private var userPausedJobIDs: Set<UUID> = []
    private var cancelledJobIDs: Set<UUID> = []
    private var powerObserver: NSObjectProtocol?

    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    private var shouldKeepScreenAwake: Bool {
        if UserDefaults.standard.object(forKey: Self.keepScreenAwakeKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: Self.keepScreenAwakeKey)
    }

    func syncRuntimeState() {
        let running = hasRunningJob
        InteractionGate.shared.setExportActive(running)
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = shouldKeepScreenAwake && running && !isAppInBackground
        #endif
    }

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted]
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        jobsRootDir = docs
            .appendingPathComponent("ClipFlow", isDirectory: true)
            .appendingPathComponent("ExportJobs", isDirectory: true)
        manifestURL = jobsRootDir.appendingPathComponent("jobs.json")
        try? fileManager.createDirectory(at: jobsRootDir, withIntermediateDirectories: true)

        loadManifest()
        setupLifecycleObservers()
    }

    deinit {
        if let powerObserver {
            NotificationCenter.default.removeObserver(powerObserver)
        }
        #if os(iOS)
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        #endif
    }

    func attachStore(_ store: ProjectStore) {
        self.store = store
        // 统一单遍清理过期/超限的预导出、PCM 与代理缓存文件，避免双遍扫描竞争与占满磁盘
        let cacheRoot = store.cacheDir
        Task.detached(priority: .background) {
            MediaCacheManager.pruneExpired(in: cacheRoot)
        }
        // 应用启动恢复后，为已完成的历史导出任务与已完成项目补齐缺失的同名分割点 JSON
        backfillCompletedSplitPointsJSON()
        store.backfillCompletedProjectsSplitPointsJSON()
        // 自动续导之前因后台/终止而暂停的任务
        resumeBackgroundPausedJobs()
    }

    /// 查询某导出文件对应的已完成导出任务片段（供已替换原文件的已完成项目补齐精确分割点）
    func completedExportClips(
        forOutputFileName fileName: String,
        inFolderPath folderPath: String
    ) -> (clips: [ClipSegment], sourceFileName: String, exportedAt: Date)? {
        guard let job = jobs.first(where: {
            $0.status == .completed
                && $0.isToFolder
                && $0.destinationFolderPath == folderPath
                && $0.outputFileName == fileName
        }) else {
            return nil
        }
        let clips = job.keptClips ?? MediaEngine.reconstructClips(from: job.chunks)
        guard !clips.isEmpty else { return nil }
        let srcName = URL(fileURLWithPath: job.sourceFilePath).lastPathComponent
        return (clips, srcName, job.updatedAt)
    }

    /// 为所有已完成的文件夹导出任务补齐缺失的同名分割点 `.json` 文件（与导出文件同路径）
    func backfillCompletedSplitPointsJSON() {
        for job in jobs where job.status == .completed && job.isToFolder {
            guard let folderPath = job.destinationFolderPath,
                  let outputName = job.outputFileName,
                  !outputName.isEmpty else {
                continue
            }
            let folderURL = URL(fileURLWithPath: folderPath)
            let exportedURL = folderURL.appendingPathComponent(outputName)
            guard fileManager.fileExists(atPath: exportedURL.path) else { continue }

            let jsonURL = MediaEngine.splitPointsURL(for: exportedURL)
            guard !fileManager.fileExists(atPath: jsonURL.path) else { continue }

            let clips = job.keptClips ?? MediaEngine.reconstructClips(from: job.chunks)
            guard !clips.isEmpty else { continue }

            let srcName = URL(fileURLWithPath: job.sourceFilePath).lastPathComponent
            MediaEngine.writeSplitPointsJSON(
                forExportedVideoURL: exportedURL,
                sourceFileName: srcName,
                title: job.title,
                keptClips: clips,
                exportedAt: job.updatedAt,
                overwrite: false
            )
        }
    }

    // MARK: - 聚合状态（用于首页/编辑器入口角标与进度环）

    var activeJobsCount: Int {
        jobs.filter { $0.status == .running || $0.status == .queued }.count
    }

    var pausedJobsCount: Int {
        jobs.filter { $0.status == .paused }.count
    }

    var incompleteJobsCount: Int {
        jobs.filter { $0.isIncomplete }.count
    }

    var hasRunningJob: Bool {
        jobs.contains { $0.status == .running }
    }

    var hasPausedJob: Bool {
        jobs.contains { $0.status == .paused }
    }

    var primaryActiveProgress: Double {
        if let running = jobs.first(where: { $0.status == .running }) {
            return running.progress
        }
        if let paused = jobs.first(where: { $0.status == .paused }) {
            return paused.progress
        }
        if let queued = jobs.first(where: { $0.status == .queued }) {
            return queued.progress
        }
        return 0
    }

    // MARK: - 入队与任务控制

    @discardableResult
    func enqueue(
        project: VideoProject,
        sourceURL: URL,
        keptClips: [ClipSegment],
        destination: ExportDestination,
        deleteOriginalAfterExport: Bool
    ) -> ExportJob? {
        let chunks = MediaEngine.buildChunks(from: keptClips)
        guard !chunks.isEmpty else { return nil }

        let destType: String
        let destPath: String?
        switch destination {
        case .photos:
            destType = "photos"
            destPath = nil
        case .originalFolder(let folderURL):
            destType = "folder"
            destPath = folderURL.path
        }

        let job = ExportJob(
            id: UUID(),
            projectID: project.id,
            title: project.title,
            baseFileName: project.originalBaseName ?? project.title,
            sourceFilePath: sourceURL.path,
            destinationType: destType,
            destinationFolderPath: destPath,
            deleteOriginalAfterExport: deleteOriginalAfterExport,
            keptClipCount: keptClips.count,
            keptClips: keptClips,
            cacheDirPath: store?.projectCacheDir(for: project).path,
            chunks: chunks,
            completedChunkIndices: [],
            status: .queued,
            pauseReason: nil,
            progress: 0,
            usedPassthrough: nil,
            outputFileName: nil,
            errorMessage: nil,
            createdAt: Date(),
            updatedAt: Date()
        )

        jobs.insert(job, at: 0)
        saveManifest()
        scheduleNextIfNeeded()
        return job
    }

    func pauseJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].status == .running || jobs[idx].status == .queued else { return }

        userPausedJobIDs.insert(id)
        jobs[idx].status = .paused
        jobs[idx].pauseReason = .user
        jobs[idx].updatedAt = Date()
        saveManifest()

        if activeJobID == id {
            activeSessionBox?.cancel()
        }
        syncRuntimeState()
    }

    func resumeJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].status == .paused || jobs[idx].status == .failed else { return }

        userPausedJobIDs.remove(id)
        cancelledJobIDs.remove(id)
        jobs[idx].status = .queued
        jobs[idx].pauseReason = nil
        jobs[idx].errorMessage = nil
        jobs[idx].updatedAt = Date()
        saveManifest()
        scheduleNextIfNeeded()
    }

    func cancelAndRemoveJob(_ id: UUID) {
        cancelledJobIDs.insert(id)
        userPausedJobIDs.remove(id)
        if activeJobID == id {
            activeSessionBox?.cancel()
        }
        jobs.removeAll { $0.id == id }
        cleanupJobDirectory(id)
        saveManifest()
        syncRuntimeState()
    }

    func clearCompleted() {
        let finishedIDs = jobs.filter { $0.status == .completed }.map(\.id)
        for id in finishedIDs {
            cleanupJobDirectory(id)
        }
        jobs.removeAll { $0.status == .completed }
        saveManifest()
    }

    // MARK: - 生命周期与后台保活 / 自动断点续导

    private func setupLifecycleObservers() {
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }

        #if os(iOS)
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidEnterBackground()
            }
        }

        let fgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidBecomeActive()
            }
        }

        lifecycleObservers = [bgObs, fgObs]
        #endif
    }

    #if os(iOS)
    private func handleDidEnterBackground() {
        lastBackgroundTimestamp = CFAbsoluteTimeGetCurrent()
        syncRuntimeState()
        guard incompleteJobsCount > 0 else { return }
        isPausingForBackground = false
        beginBackgroundTaskIfNeeded()
    }

    private func handleDidBecomeActive() {
        isPausingForBackground = false
        endBackgroundTaskIfNeeded()
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        resumeBackgroundPausedJobs()
        syncRuntimeState()
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SpeedCutBackgroundExport") { [weak self] in
            Task { @MainActor in
                self?.handleBackgroundTaskExpiring()
            }
        }
    }

    private func handleBackgroundTaskExpiring() {
        isPausingForBackground = true
        // 系统即将挂起：仅暂停当前进行中的分片，保留所有已完成分片，回到前台自动续导
        if let activeID = activeJobID,
           let idx = jobs.firstIndex(where: { $0.id == activeID }),
           jobs[idx].status == .running {
            jobs[idx].status = .paused
            jobs[idx].pauseReason = .background
            jobs[idx].updatedAt = Date()
            saveManifest()
            activeSessionBox?.cancel()
        }
        endBackgroundTaskIfNeeded()
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private var isAppInBackground: Bool {
        UIApplication.shared.applicationState == .background
    }
    #else
    private var isAppInBackground: Bool { false }
    #endif

    func resumeBackgroundPausedJobs() {
        var changed = false
        for idx in jobs.indices {
            if jobs[idx].status == .paused && jobs[idx].pauseReason == .background {
                jobs[idx].status = .queued
                jobs[idx].pauseReason = nil
                jobs[idx].updatedAt = Date()
                changed = true
            }
        }
        if changed {
            saveManifest()
            scheduleNextIfNeeded()
        }
    }

    // MARK: - 串行分片调度与执行

    private func scheduleNextIfNeeded() {
        guard workerTask == nil else { return }
        guard !isPausingForBackground else { return }
        guard let next = jobs.last(where: { $0.status == .queued }) else {
            #if os(iOS)
            endBackgroundTaskIfNeeded()
            #endif
            return
        }

        let jobID = next.id
        activeJobID = jobID
        let sessionBox = ActiveExportSessionBox()
        activeSessionBox = sessionBox

        workerTask = Task { [weak self] in
            await self?.runJob(jobID: jobID, sessionBox: sessionBox)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.workerTask = nil
                self.activeJobID = nil
                self.activeSessionBox = nil
                self.scheduleNextIfNeeded()
            }
        }
    }

    private func runJob(jobID: UUID, sessionBox: ActiveExportSessionBox) async {
        guard let startIdx = jobs.firstIndex(where: { $0.id == jobID }) else { return }

        jobs[startIdx].status = .running
        jobs[startIdx].pauseReason = nil
        jobs[startIdx].errorMessage = nil
        jobs[startIdx].updatedAt = Date()
        saveManifest()
        syncRuntimeState()
        defer { syncRuntimeState() }

        let jobDir = directoryForJob(jobID)
        try? fileManager.createDirectory(at: jobDir, withIntermediateDirectories: true)

        let snapshot = jobs[startIdx]
        let sourceURL = URL(fileURLWithPath: snapshot.sourceFilePath)
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            markFailed(jobID: jobID, message: L10n.t("export.error.source_missing"))
            return
        }

        var completedSet = Set(snapshot.completedChunkIndices).filter { idx in
            fileManager.fileExists(atPath: chunkURL(jobID: jobID, chunkIndex: idx).path)
        }

        // 零拷贝复用编辑期间后台静默预导出的匹配分片（APFS 硬链接，0ms、0 额外空间）
        if let cachePath = snapshot.cacheDirPath {
            let cacheURL = URL(fileURLWithPath: cachePath)
            for chunk in snapshot.chunks where !completedSet.contains(chunk.index) {
                let dst = chunkURL(jobID: jobID, chunkIndex: chunk.index)
                if PreExportCache.reuseCachedChunk(
                    in: cacheURL,
                    sourceURL: sourceURL,
                    chunk: chunk,
                    to: dst
                ) {
                    completedSet.insert(chunk.index)
                }
            }
        }

        // 同步校验后的已完成分片
        updateJob(jobID) { job in
            job.completedChunkIndices = completedSet.sorted()
            job.progress = Self.computeProgress(chunks: job.chunks, completed: completedSet, activeChunkIndex: nil, activeChunkProgress: 0)
        }
        saveManifest()

        let chunkURLs = snapshot.chunks.map { chunkURL(jobID: jobID, chunkIndex: $0.index) }
        let stitchedURL = jobDir.appendingPathComponent("stitched.mp4")
        var deliveredSourceURL = stitchedURL
        let keptClips = snapshot.keptClips ?? MediaEngine.reconstructClips(from: snapshot.chunks)
        var didDirectPassthrough = false

        // 仅短片（单分片）走单次直出；多分片任务走逐分片无损直出检查点，后台返回后可精准从上次进度续导
        if snapshot.chunks.count <= 1 && completedSet.isEmpty && !keptClips.isEmpty {
            updateJob(jobID) { job in
                job.usedPassthrough = true
            }
            do {
                if let passthroughURL = try await MediaEngine.exportDirectPassthrough(
                    sourceURL: sourceURL,
                    keptClips: keptClips,
                    outputDir: jobDir,
                    sessionBox: sessionBox,
                    progressHandler: { [weak self] prog in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateJob(jobID) { job in
                                guard job.status == .running else { return }
                                job.progress = min(0.96, max(0.0, prog * 0.96))
                            }
                        }
                    }
                ) {
                    deliveredSourceURL = passthroughURL
                    didDirectPassthrough = true
                }
            } catch {
                if handleInterruptionOrPause(jobID: jobID, error: error) {
                    return
                }
                didDirectPassthrough = false
            }

            if didDirectPassthrough {
                updateJob(jobID) { job in
                    job.completedChunkIndices = snapshot.chunks.map(\.index)
                    job.progress = 0.97
                    job.usedPassthrough = true
                    job.updatedAt = Date()
                }
                saveManifest()
            } else {
                updateJob(jobID) { job in
                    job.usedPassthrough = false
                }
                saveManifest()
            }
        } else {
            updateJob(jobID) { job in
                if job.usedPassthrough == nil {
                    job.usedPassthrough = false
                }
            }
        }

        if !didDirectPassthrough {
            // 阶段 1：预加载源轨道一次，逐分片导出（已完成的检查点直接跳过，绝不重复导出）
            let sourceAsset = await AVURLAsset.editingAsset(for: sourceURL)
            defer { withExtendedLifetime(sourceAsset) {} }
            let needsDecoder = !(await sourceAsset.supportsEditing)
            let preloadedVideoTrack = try? await sourceAsset.loadTracks(withMediaType: .video).first
            let preloadedAudioTrack = try? await sourceAsset.loadTracks(withMediaType: .audio).first
            let preferredTransform = preloadedVideoTrack != nil
                ? (try? await preloadedVideoTrack?.load(.preferredTransform))
                : nil

            for chunk in snapshot.chunks {
                if completedSet.contains(chunk.index) {
                    continue
                }

                if cancelledJobIDs.contains(jobID) {
                    return
                }
                if userPausedJobIDs.contains(jobID) {
                    markPaused(jobID: jobID, reason: .user)
                    return
                }
                if isPausingForBackground {
                    markPaused(jobID: jobID, reason: .background)
                    return
                }

                let outChunkURL = chunkURL(jobID: jobID, chunkIndex: chunk.index)
                do {
                    try await MediaEngine.exportSingleChunk(
                        sourceURL: sourceURL,
                        chunk: chunk,
                        outputURL: outChunkURL,
                        sessionBox: sessionBox,
                        needsDecoder: needsDecoder,
                        preloadedVideoTrack: preloadedVideoTrack,
                        preloadedAudioTrack: preloadedAudioTrack,
                        preferredTransform: preferredTransform
                    ) { [weak self] chunkProg in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateJob(jobID) { job in
                                guard job.status == .running else { return }
                                job.progress = Self.computeProgress(
                                    chunks: job.chunks,
                                    completed: completedSet,
                                    activeChunkIndex: chunk.index,
                                    activeChunkProgress: chunkProg
                                )
                            }
                        }
                    }

                    completedSet.insert(chunk.index)
                    updateJob(jobID) { job in
                        job.completedChunkIndices = completedSet.sorted()
                        job.progress = Self.computeProgress(
                            chunks: job.chunks,
                            completed: completedSet,
                            activeChunkIndex: nil,
                            activeChunkProgress: 0
                        )
                        job.updatedAt = Date()
                    }
                    saveManifest()
                } catch {
                    if handleInterruptionOrPause(jobID: jobID, error: error) {
                        return
                    }
                    markFailed(jobID: jobID, message: error.localizedDescription)
                    return
                }
            }

            // 阶段 2：顺序无损快速拼接所有分片
            if cancelledJobIDs.contains(jobID) { return }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, reason: .user)
                return
            }
            if isPausingForBackground {
                markPaused(jobID: jobID, reason: .background)
                return
            }

            do {
                try await MediaEngine.stitchChunks(
                    chunkURLs: chunkURLs,
                    outputURL: stitchedURL,
                    sessionBox: sessionBox,
                    decodedSource: needsDecoder
                ) { [weak self] stitchProg in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.updateJob(jobID) { job in
                            guard job.status == .running else { return }
                            job.progress = 0.96 + 0.03 * min(1.0, max(0.0, stitchProg))
                        }
                    }
                }
            } catch {
                if handleInterruptionOrPause(jobID: jobID, error: error) {
                    return
                }
                markFailed(jobID: jobID, message: error.localizedDescription)
                return
            }
        }

        // 阶段 3：交付至目标目录或系统相册
        let shouldDeleteOriginal = snapshot.deleteOriginalAfterExport
        let isToFolder = snapshot.isToFolder
        let projectID = snapshot.projectID
        final class BoolBox: @unchecked Sendable { var value = false }
        let movedOriginalBox = BoolBox()

        let beforeWriteToFolder: (@MainActor @Sendable () -> Void)?
        if shouldDeleteOriginal && isToFolder {
            beforeWriteToFolder = { [weak self] in
                guard let self, let store = self.store else { return }
                store.moveToTrash(projectID)
                movedOriginalBox.value = true
            }
        } else {
            beforeWriteToFolder = nil
        }

        do {
            let deliveredURL = try await MediaEngine.deliverExportedFile(
                stitchedURL: deliveredSourceURL,
                baseFileName: snapshot.baseFileName,
                destination: snapshot.destination,
                beforeWriteToFolder: beforeWriteToFolder
            )

            if shouldDeleteOriginal && !movedOriginalBox.value {
                store?.moveToTrash(projectID)
                movedOriginalBox.value = true
            }

            if isToFolder {
                let exportClips = snapshot.keptClips ?? MediaEngine.reconstructClips(from: snapshot.chunks)
                MediaEngine.writeSplitPointsJSON(
                    forExportedVideoURL: deliveredURL,
                    sourceFileName: sourceURL.lastPathComponent,
                    title: snapshot.title,
                    keptClips: exportClips,
                    exportedAt: Date(),
                    overwrite: true
                )
                await store?.refreshFolder(
                    markCompletedFileName: movedOriginalBox.value ? deliveredURL.lastPathComponent : nil
                )
            }

            cleanupJobDirectory(jobID)
            if let cachePath = snapshot.cacheDirPath {
                PreExportCache.clear(cacheDir: URL(fileURLWithPath: cachePath))
            }
            updateJob(jobID) { job in
                job.status = .completed
                job.pauseReason = nil
                job.progress = 1.0
                job.outputFileName = deliveredURL.lastPathComponent
                job.errorMessage = nil
                job.updatedAt = Date()
            }
            saveManifest()
            PlatformHaptics().notifySuccess()
        } catch {
            if movedOriginalBox.value {
                _ = store?.restoreFromTrash(projectID)
            }
            if handleInterruptionOrPause(jobID: jobID, error: error) {
                return
            }
            markFailed(jobID: jobID, message: error.localizedDescription)
        }
    }

    /// 识别用户取消、用户暂停、或 iOS 后台挂起/硬件编码中断（自动转入暂停保留断点，绝不报错中断）
    private func handleInterruptionOrPause(jobID: UUID, error: Error) -> Bool {
        if cancelledJobIDs.contains(jobID) {
            return true
        }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, reason: .user)
            return true
        }
        if isPausingForBackground || isAppInBackground || (CFAbsoluteTimeGetCurrent() - lastBackgroundTimestamp) < 4.0 {
            markPaused(jobID: jobID, reason: .background)
            return true
        }
        if case MediaEngineError.exportCancelled = error {
            markPaused(jobID: jobID, reason: .background)
            return true
        }
        return false
    }

    private func markPaused(jobID: UUID, reason: ExportPauseReason) {
        updateJob(jobID) { job in
            job.status = .paused
            job.pauseReason = reason
            job.errorMessage = nil
            job.updatedAt = Date()
        }
        saveManifest()
    }

    private func markFailed(jobID: UUID, message: String) {
        updateJob(jobID) { job in
            job.status = .failed
            job.pauseReason = nil
            job.errorMessage = message
            job.updatedAt = Date()
        }
        saveManifest()
        PlatformHaptics().notifyError()
    }

    private func updateJob(_ id: UUID, mutate: (inout ExportJob) -> Void) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[idx])
    }

    // MARK: - 磁盘持久化与进度计算

    private static func computeProgress(
        chunks: [ExportChunk],
        completed: Set<Int>,
        activeChunkIndex: Int?,
        activeChunkProgress: Double
    ) -> Double {
        let totalDur = max(0.05, chunks.reduce(0.0) { $0 + $1.duration })
        var doneDur = 0.0
        for c in chunks {
            if completed.contains(c.index) {
                doneDur += c.duration
            } else if c.index == activeChunkIndex {
                doneDur += c.duration * min(1.0, max(0.0, activeChunkProgress))
            }
        }
        // 分片导出占 96%，最后无损拼接与写入占 4%
        return min(0.96, max(0.0, (doneDur / totalDur) * 0.96))
    }

    private func directoryForJob(_ id: UUID) -> URL {
        jobsRootDir.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func chunkURL(jobID: UUID, chunkIndex: Int) -> URL {
        directoryForJob(jobID).appendingPathComponent("chunk_\(chunkIndex).mp4")
    }

    private func cleanupJobDirectory(_ id: UUID) {
        try? fileManager.removeItem(at: directoryForJob(id))
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              var decoded = try? decoder.decode([ExportJob].self, from: data) else {
            jobs = []
            return
        }

        for idx in decoded.indices {
            if decoded[idx].status == .running || decoded[idx].status == .queued {
                decoded[idx].status = .paused
                decoded[idx].pauseReason = .background
            }
            if decoded[idx].status != .completed {
                let jobID = decoded[idx].id
                let validIndices = decoded[idx].completedChunkIndices.filter { cIdx in
                    fileManager.fileExists(atPath: chunkURL(jobID: jobID, chunkIndex: cIdx).path)
                }
                decoded[idx].completedChunkIndices = validIndices
                decoded[idx].progress = Self.computeProgress(
                    chunks: decoded[idx].chunks,
                    completed: Set(validIndices),
                    activeChunkIndex: nil,
                    activeChunkProgress: 0
                )
            }
        }
        jobs = decoded
        saveManifest()
    }

    private func saveManifest() {
        try? fileManager.createDirectory(at: jobsRootDir, withIntermediateDirectories: true)
        guard let data = try? encoder.encode(jobs) else { return }
        try? data.write(to: manifestURL, options: [.atomic])
    }
}

// MARK: - 编辑期后台静默预导出缓存（内容寻址 + 硬链接复用 + 自动过期/超限清理）

enum PreExportCache {
    static let folderName = "PreExport"
    private static let maxAgeSeconds: TimeInterval = 3 * 24 * 3600 // 3 天自动过期
    private static let maxTotalBytes: Int64 = 1_500_000_000 // 全局预导出缓存上限 1.5 GB

    static func directory(in cacheDir: URL) -> URL {
        cacheDir.appendingPathComponent(folderName, isDirectory: true)
    }

    static func sourceStamp(for sourceURL: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
        return "\(mtime)_\(size)"
    }

    static func fileName(stamp: String, chunk: ExportChunk) -> String {
        let startMs = Int((chunk.srcStart * 1000.0).rounded())
        let endMs = Int((chunk.srcEnd * 1000.0).rounded())
        return "pre_\(stamp)_\(startMs)_\(endMs).mp4"
    }

    static func chunkURL(in cacheDir: URL, stamp: String, chunk: ExportChunk) -> URL {
        directory(in: cacheDir).appendingPathComponent(fileName(stamp: stamp, chunk: chunk))
    }

    /// 导出时零拷贝硬链接复用已预导出分片（跨卷则自动回退拷贝）
    static func reuseCachedChunk(
        in cacheDir: URL,
        sourceURL: URL,
        chunk: ExportChunk,
        to destinationURL: URL
    ) -> Bool {
        let fm = FileManager.default
        let stamp = sourceStamp(for: sourceURL)
        let src = chunkURL(in: cacheDir, stamp: stamp, chunk: chunk)
        guard let size = (try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return false
        }
        try? fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destinationURL)
        do {
            try fm.linkItem(at: src, to: destinationURL)
            return true
        } catch {
            do {
                try fm.copyItem(at: src, to: destinationURL)
                return true
            } catch {
                return false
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
            if !validFileNames.contains(name) {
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
        let validNames = Set(allChunks.map { PreExportCache.fileName(stamp: stamp, chunk: $0) })

        // 清理已经失效的旧分片缓存（跳过 tmp_）
        Task.detached(priority: .utility) {
            PreExportCache.pruneStale(in: cacheDir, validFileNames: validNames)
        }

        // 仅对播放头之前安全区内的稳定分片进行静默预导出
        let cutoff = currentSrcTime - safetyMarginBehindPlayheadSec
        guard cutoff > 2.0 else { return }

        let candidates = allChunks.filter { chunk in
            chunk.srcEnd <= cutoff && !FileManager.default.fileExists(
                atPath: PreExportCache.chunkURL(in: cacheDir, stamp: stamp, chunk: chunk).path
            )
        }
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
                if FileManager.default.fileExists(atPath: outURL.path) { continue }

                do {
                    try await MediaEngine.exportSingleChunk(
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
