import AVFoundation
import CryptoKit
import Foundation
import SwiftUI
#if os(iOS)
import BackgroundTasks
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
    case needsReauthorization
}

enum ExportDeliveryState: String, Codable, Equatable {
    case pending
    case verified
    case delivering
    case delivered
}

enum ExportEncodingMode: String, Codable, Equatable {
    case pending
    case passthrough
    case reencode
    case mixed
}

struct ExportSourceIdentity: Codable, Equatable, Sendable {
    let fileName: String
    let fileSize: Int64
    let modifiedAt: Date?
    let resourceIdentifierData: Data?
    let contentSampleHash: String?

    private static let sampleBytes = 64 * 1024

    static func capture(for url: URL) -> ExportSourceIdentity? {
        let fm = FileManager.default
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
        let attrSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        let fileSize = Int64(vals?.fileSize ?? 0) > 0 ? Int64(vals?.fileSize ?? 0) : (attrSize ?? 0)
        guard fileSize > 0 else { return nil }

        let modifiedAt = vals?.contentModificationDate
        var resourceIDData: Data?
        if let rid = vals?.fileResourceIdentifier as? NSObject,
           rid.responds(to: #selector(NSCoding.encode(with:))) {
            resourceIDData = try? NSKeyedArchiver.archivedData(withRootObject: rid, requiringSecureCoding: false)
        }
        let sampleHash = computeSampleHash(for: url, fileSize: fileSize)
        return ExportSourceIdentity(
            fileName: url.lastPathComponent,
            fileSize: fileSize,
            modifiedAt: modifiedAt,
            resourceIdentifierData: resourceIDData,
            contentSampleHash: sampleHash
        )
    }

    func matches(url: URL) -> Bool {
        guard let current = Self.capture(for: url) else { return false }
        guard current.fileSize == fileSize else { return false }
        if let expectedHash = contentSampleHash {
            return current.contentSampleHash == expectedHash
        }
        if let expectedMod = modifiedAt, let currentMod = current.modifiedAt {
            return abs(currentMod.timeIntervalSince(expectedMod)) <= 1.5
        }
        if let expectedID = resourceIdentifierData, let currentID = current.resourceIdentifierData {
            return currentID == expectedID
        }
        return false
    }

    private static func computeSampleHash(for url: URL, fileSize: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        let headCount = Int(min(Int64(sampleBytes), fileSize))
        guard let headData = try? handle.read(upToCount: headCount), !headData.isEmpty else {
            return nil
        }
        hasher.update(data: headData)

        if fileSize > Int64(sampleBytes) {
            let tailOffset = UInt64(max(0, fileSize - Int64(sampleBytes)))
            do {
                try handle.seek(toOffset: tailOffset)
                if let tailData = try handle.read(upToCount: sampleBytes), !tailData.isEmpty {
                    hasher.update(data: tailData)
                }
            } catch {
                return nil
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

final class ScopedAccessHandle: @unchecked Sendable {
    let url: URL
    private let needsStop: Bool
    private var stopped = false
    private let lock = NSLock()

    init(url: URL, needsStop: Bool) {
        self.url = url
        self.needsStop = needsStop
    }

    func stop() {
        lock.lock()
        let shouldStop = needsStop && !stopped
        stopped = true
        lock.unlock()
        if shouldStop {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        stop()
    }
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
    var accumulatedExportSeconds: TimeInterval?
    var activeRunStartedAt: Date?
    var sourceFolderBookmark: Data? = nil
    var destinationFolderBookmark: Data? = nil
    var sourceRelativeFileName: String? = nil
    var sourceIdentity: ExportSourceIdentity? = nil
    var encodingMode: ExportEncodingMode? = nil
    var stageDetail: String? = nil
    var deliveryState: ExportDeliveryState? = nil
    var deliveredOutputPath: String? = nil
    var deliveredOutputFileSize: Int64? = nil
    let createdAt: Date
    var updatedAt: Date

    var resolvedEncodingMode: ExportEncodingMode {
        if let encodingMode {
            return encodingMode
        }
        if let usedPassthrough {
            return usedPassthrough ? .passthrough : .reencode
        }
        return .pending
    }

    mutating func beginActiveExportRun(at now: Date = Date()) {
        if accumulatedExportSeconds == nil {
            accumulatedExportSeconds = 0
        }
        activeRunStartedAt = now
    }

    mutating func finishActiveExportRun(at now: Date = Date()) {
        guard let startedAt = activeRunStartedAt else { return }
        let base = max(0, accumulatedExportSeconds ?? 0)
        accumulatedExportSeconds = base + max(0, now.timeIntervalSince(startedAt))
        activeRunStartedAt = nil
    }

    func elapsedExportDuration(at now: Date = Date()) -> TimeInterval {
        let base = max(0, accumulatedExportSeconds ?? 0)
        if status == .running, let startedAt = activeRunStartedAt {
            return base + max(0, now.timeIntervalSince(startedAt))
        }
        return base
    }

    var shouldShowElapsedDuration: Bool {
        if status == .running { return true }
        if status == .completed { return accumulatedExportSeconds != nil }
        return (accumulatedExportSeconds ?? 0) > 0
    }

    static func formatElapsedDuration(_ seconds: TimeInterval, showTenthsIfShort: Bool = false) -> String {
        let clamped = max(0, seconds)
        if showTenthsIfShort && clamped < 10.0 {
            return String(format: "%.1fs", clamped)
        }
        let total = Int(showTenthsIfShort ? clamped.rounded() : clamped.rounded(.down))
        if total < 60 {
            return "\(total)s"
        }
        if total < 3600 {
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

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
    private var activeRunToken: UInt64?
    private var nextRunToken: UInt64 = 0
    private var activeSessionBox: ActiveExportSessionBox?
    private var isPausingForBackground = false
    private var lastBackgroundTimestamp: CFAbsoluteTime = 0
    private var lastForegroundActivationTimestamp: CFAbsoluteTime = 0
    private var userPausedJobIDs: Set<UUID> = []
    private var cancelledJobIDs: Set<UUID> = []
    private var powerObserver: NSObjectProtocol?

    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var registeredBGTaskIdentifiers: Set<String> = []
    private var activeContinuedTask: AnyObject?
    private var activeContinuedTaskID: String?
    private var activeContinuedRunToken: UInt64?
    #endif

    private static var bookmarkCreationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        [.minimalBookmark]
        #endif
    }

    private static var bookmarkResolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope, .withoutUI]
        #else
        [.withoutUI]
        #endif
    }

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
        store.ensureFolderAccess()
        // 统一单遍清理过期/超限的预导出、PCM 与代理缓存文件，避免双遍扫描竞争与占满磁盘
        let cacheRoot = store.cacheDir
        Task.detached(priority: .background) {
            MediaCacheManager.pruneExpired(in: cacheRoot)
        }
        // 应用启动恢复后，为已完成的历史导出任务与已完成项目补齐缺失的同名分割点 JSON
        backfillCompletedSplitPointsJSON()
        store.backfillCompletedProjectsSplitPointsJSON()
        // 自动续导之前因后台/终止而暂停的任务，并补齐冷启动残留的 queued 调度
        resumeBackgroundPausedJobs()
        scheduleNextIfNeeded()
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

        let sourceIdentity = ExportSourceIdentity.capture(for: sourceURL)
        let standardizedSource = sourceURL.standardizedFileURL.path

        // 同一原片只允许一个可替换原片的未完成任务，避免双任务互毁原片或旧分片混剪成品
        if deleteOriginalAfterExport,
           let existing = jobs.first(where: { job in
               guard job.isIncomplete, job.deleteOriginalAfterExport else { return false }
               if let existingID = job.sourceIdentity, let currentID = sourceIdentity {
                   return existingID == currentID
               }
               return URL(fileURLWithPath: job.sourceFilePath).standardizedFileURL.path == standardizedSource
           }) {
            return existing
        }

        let sourceFolderURL = sourceURL.deletingLastPathComponent()
        let sourceFolderBookmark = try? sourceFolderURL.bookmarkData(
            options: Self.bookmarkCreationOptions,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        let destType: String
        let destPath: String?
        let destBookmark: Data?
        switch destination {
        case .photos:
            destType = "photos"
            destPath = nil
            destBookmark = nil
        case .originalFolder(let folderURL):
            destType = "folder"
            destPath = folderURL.path
            destBookmark = try? folderURL.bookmarkData(
                options: Self.bookmarkCreationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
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
            accumulatedExportSeconds: 0,
            activeRunStartedAt: nil,
            sourceFolderBookmark: sourceFolderBookmark,
            destinationFolderBookmark: destBookmark,
            sourceRelativeFileName: sourceURL.lastPathComponent,
            sourceIdentity: sourceIdentity,
            encodingMode: .pending,
            stageDetail: nil,
            deliveryState: .pending,
            deliveredOutputPath: nil,
            deliveredOutputFileSize: nil,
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

        let now = Date()
        userPausedJobIDs.insert(id)
        jobs[idx].finishActiveExportRun(at: now)
        jobs[idx].status = .paused
        jobs[idx].pauseReason = .user
        jobs[idx].stageDetail = nil
        jobs[idx].updatedAt = now
        saveManifest()

        if activeJobID == id {
            activeSessionBox?.cancel()
            #if os(iOS)
            completeContinuedTaskIfNeeded(for: activeRunToken, success: false)
            #endif
        }
        syncRuntimeState()
    }

    func resumeJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].status == .paused || jobs[idx].status == .failed else { return }

        userPausedJobIDs.remove(id)
        cancelledJobIDs.remove(id)
        jobs[idx].activeRunStartedAt = nil
        jobs[idx].status = .queued
        jobs[idx].pauseReason = nil
        jobs[idx].errorMessage = nil
        jobs[idx].stageDetail = nil
        jobs[idx].updatedAt = Date()
        saveManifest()
        scheduleNextIfNeeded()
    }

    func cancelAndRemoveJob(_ id: UUID) {
        cancelledJobIDs.insert(id)
        userPausedJobIDs.remove(id)
        if activeJobID == id {
            activeSessionBox?.cancel()
            #if os(iOS)
            completeContinuedTaskIfNeeded(for: activeRunToken, success: false)
            #endif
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
        isPausingForBackground = false
        syncRuntimeState()
        guard incompleteJobsCount > 0 else { return }
        // 切后台不再立刻暴力取消：若持有 iOS 26 持续后台任务则继续运行，否则申请系统保活窗口安全落检查点
        if !hasActiveContinuedTask {
            beginBackgroundTaskIfNeeded()
        }
    }

    private func handleDidBecomeActive() {
        lastForegroundActivationTimestamp = CFAbsoluteTimeGetCurrent()
        isPausingForBackground = false
        endBackgroundTaskIfNeeded()
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        store?.ensureFolderAccess()
        if store != nil {
            resumeBackgroundPausedJobs()
            scheduleNextIfNeeded()
        }
        syncRuntimeState()
    }

    private var hasActiveContinuedTask: Bool {
        if #available(iOS 26.0, *) {
            return activeContinuedTask is BGContinuedProcessingTask
        }
        return false
    }

    private func beginContinuedTaskIfAvailable(for job: ExportJob, runToken: UInt64) {
        guard #available(iOS 26.0, *) else { return }
        guard isAppActive else { return }
        guard activeContinuedTask == nil else { return }

        let taskID = "com.speedcut.clipflow.export.\(job.id.uuidString.prefix(8)).\(runToken)"
        if !registeredBGTaskIdentifiers.contains(taskID) {
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { [weak self] task in
                guard let self, let continuedTask = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                MainActor.assumeIsolated {
                    self.handleContinuedTaskLaunched(continuedTask, runToken: runToken)
                }
            }
            guard ok else { return }
            registeredBGTaskIdentifiers.insert(taskID)
        }

        let title = job.title
        let subtitle = job.stageDetail ?? L10n.t("export.status.running")
        let request = BGContinuedProcessingTaskRequest(identifier: taskID, title: title, subtitle: subtitle)
        request.strategy = .queue

        activeContinuedTaskID = taskID
        activeContinuedRunToken = runToken
        if #available(iOS 27.0, *) {
            BGTaskScheduler.shared.submitTaskRequest(request) { [weak self] error in
                if error != nil {
                    Task { @MainActor [weak self] in
                        if self?.activeContinuedRunToken == runToken {
                            self?.activeContinuedTask = nil
                            self?.activeContinuedTaskID = nil
                            self?.activeContinuedRunToken = nil
                        }
                    }
                }
            }
        } else {
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                activeContinuedTaskID = nil
                activeContinuedRunToken = nil
            }
        }
    }

    @available(iOS 26.0, *)
    private func handleContinuedTaskLaunched(_ task: BGContinuedProcessingTask, runToken: UInt64) {
        guard activeRunToken == runToken else {
            task.setTaskCompleted(success: false)
            return
        }
        task.progress.totalUnitCount = 100
        if let jobID = activeJobID, let job = jobs.first(where: { $0.id == jobID }) {
            task.progress.completedUnitCount = Int64(min(100, max(0, Int((job.progress * 100).rounded()))))
            task.updateTitle(job.title, subtitle: job.stageDetail ?? L10n.t("export.status.running"))
        }
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeRunToken == runToken {
                    self.handleBackgroundTaskExpiring()
                }
                task.setTaskCompleted(success: false)
                if self.activeContinuedRunToken == runToken {
                    self.activeContinuedTask = nil
                    self.activeContinuedTaskID = nil
                    self.activeContinuedRunToken = nil
                }
            }
        }
        activeContinuedTask = task
    }

    private func updateContinuedTaskProgress(for runToken: UInt64, title: String, subtitle: String, progress: Double) {
        guard #available(iOS 26.0, *) else { return }
        guard activeContinuedRunToken == runToken,
              let task = activeContinuedTask as? BGContinuedProcessingTask else {
            return
        }
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = Int64(min(100, max(0, Int((progress * 100).rounded()))))
        task.updateTitle(title, subtitle: subtitle)
    }

    private func completeContinuedTaskIfNeeded(for runToken: UInt64?, success: Bool) {
        guard #available(iOS 26.0, *) else { return }
        if let runToken, let activeToken = activeContinuedRunToken, activeToken != runToken {
            return
        }
        if let task = activeContinuedTask as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        } else if let taskID = activeContinuedTaskID {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
        }
        activeContinuedTask = nil
        activeContinuedTaskID = nil
        activeContinuedRunToken = nil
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
        // 系统即将挂起：仅暂停当前进行中的执行代次，保留所有已完成分片/批次，回到前台自动续导
        if let activeID = activeJobID,
           let idx = jobs.firstIndex(where: { $0.id == activeID }),
           jobs[idx].status == .running {
            let now = Date()
            jobs[idx].finishActiveExportRun(at: now)
            jobs[idx].status = .paused
            jobs[idx].pauseReason = .background
            jobs[idx].stageDetail = nil
            jobs[idx].updatedAt = now
            saveManifest()
            activeSessionBox?.cancel(forBackground: true)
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

    private var isAppActive: Bool {
        UIApplication.shared.applicationState == .active
    }
    #else
    private var isAppInBackground: Bool { false }
    private var isAppActive: Bool { true }
    #endif

    func resumeBackgroundPausedJobs() {
        var changed = false
        for idx in jobs.indices {
            if jobs[idx].status == .paused && jobs[idx].pauseReason == .background {
                jobs[idx].activeRunStartedAt = nil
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

    private enum SourceAccessResult {
        case ready(url: URL, scopedFolder: ScopedAccessHandle?)
        case interrupted
        case identityMismatch
        case permissionDenied
        case missing
    }

    private func scheduleNextIfNeeded() {
        guard workerTask == nil else { return }
        guard !isPausingForBackground, !isAppInBackground, isAppActive else { return }
        guard let next = jobs.last(where: { $0.status == .queued }) else {
            #if os(iOS)
            endBackgroundTaskIfNeeded()
            #endif
            return
        }

        nextRunToken &+= 1
        let runToken = nextRunToken
        let jobID = next.id
        activeJobID = jobID
        activeRunToken = runToken
        let sessionBox = ActiveExportSessionBox()
        activeSessionBox = sessionBox

        workerTask = Task { [weak self] in
            await self?.runJob(jobID: jobID, runToken: runToken, sessionBox: sessionBox)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.activeRunToken == runToken {
                    self.workerTask = nil
                    self.activeJobID = nil
                    self.activeRunToken = nil
                    self.activeSessionBox = nil
                    self.scheduleNextIfNeeded()
                }
            }
        }
    }

    private func isCurrentRun(jobID: UUID, runToken: UInt64) -> Bool {
        activeJobID == jobID && activeRunToken == runToken
    }

    private func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain &&
            [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain &&
            [Int(EACCES), Int(EPERM)].contains(error.code) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionError(underlying)
        }
        return false
    }

    private func isMissingFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFileError(underlying)
        }
        return false
    }

    /// 仅从任务自身书签或原路径解析源文件，绝不跨目录匹配用户当前选中的其他同名文件。
    private func resolveJobSource(for snapshot: ExportJob) -> (url: URL, scopedFolder: ScopedAccessHandle?, permissionDenied: Bool) {
        let relativeName = snapshot.sourceRelativeFileName ?? URL(fileURLWithPath: snapshot.sourceFilePath).lastPathComponent
        if let bookmark = snapshot.sourceFolderBookmark {
            var isStale = false
            if let folderURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: Self.bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = folderURL.startAccessingSecurityScopedResource()
                let handle = ScopedAccessHandle(url: folderURL, needsStop: accessed)
                let candidate = folderURL.appendingPathComponent(relativeName)
                return (candidate, handle, false)
            }
            return (URL(fileURLWithPath: snapshot.sourceFilePath), nil, true)
        }

        // 无书签的历史任务：仅使用原绝对路径；仅当当前选中目录就是同一标准目录时才借用其作用域
        let original = URL(fileURLWithPath: snapshot.sourceFilePath)
        let originalDir = original.deletingLastPathComponent().standardizedFileURL
        if let storeDir = store?.selectedFolderURL?.standardizedFileURL,
           storeDir == originalDir {
            _ = store?.ensureFolderAccess()
        }
        return (original, nil, false)
    }

    private func waitForAccessibleSource(for snapshot: ExportJob, runToken: UInt64) async -> SourceAccessResult {
        let backoffMs: [UInt64] = [0, 250, 500, 1000, 1500]
        var lastPermissionDenied = false
        var lastSawMissing = false

        for delayMs in backoffMs {
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
            if !isCurrentRun(jobID: snapshot.id, runToken: runToken)
                || cancelledJobIDs.contains(snapshot.id)
                || userPausedJobIDs.contains(snapshot.id)
                || isPausingForBackground
                || isAppInBackground
                || !isAppActive {
                return .interrupted
            }

            let resolved = resolveJobSource(for: snapshot)
            if resolved.permissionDenied {
                lastPermissionDenied = true
                continue
            }

            let candidate = resolved.url
            if fileManager.isReadableFile(atPath: candidate.path) {
                if let identity = snapshot.sourceIdentity {
                    if identity.matches(url: candidate) {
                        return .ready(url: candidate, scopedFolder: resolved.scopedFolder)
                    }
                    resolved.scopedFolder?.stop()
                    return .identityMismatch
                }
                return .ready(url: candidate, scopedFolder: resolved.scopedFolder)
            }

            // 通过 NSFileCoordinator 触发文件提供方就绪，并实际使用回调给出的 coordinatedURL
            let coordOutcome: (coordinatedURL: URL?, exists: Bool, error: NSError?) = await Task.detached(priority: .utility) {
                var coordError: NSError?
                var innerURL: URL?
                var innerExists = false
                let coordinator = NSFileCoordinator(filePresenter: nil)
                coordinator.coordinate(readingItemAt: candidate, options: .withoutChanges, error: &coordError) { url in
                    innerURL = url
                    innerExists = FileManager.default.fileExists(atPath: url.path)
                }
                return (innerURL, innerExists, coordError)
            }.value

            if coordOutcome.exists, let verifiedURL = coordOutcome.coordinatedURL {
                if let identity = snapshot.sourceIdentity {
                    if identity.matches(url: verifiedURL) {
                        return .ready(url: verifiedURL, scopedFolder: resolved.scopedFolder)
                    }
                    resolved.scopedFolder?.stop()
                    return .identityMismatch
                }
                return .ready(url: verifiedURL, scopedFolder: resolved.scopedFolder)
            }

            if let err = coordOutcome.error {
                if isPermissionError(err) {
                    resolved.scopedFolder?.stop()
                    lastPermissionDenied = true
                    continue
                }
                if isMissingFileError(err) {
                    lastSawMissing = true
                }
            } else {
                lastSawMissing = true
            }
            resolved.scopedFolder?.stop()
        }

        if lastPermissionDenied {
            return .permissionDenied
        }
        return lastSawMissing ? .missing : .missing
    }

    /// 仅从任务自身目标书签或原目标路径解析，绝不切换到用户当前选中的其他文件夹。
    private func resolveJobDestination(for snapshot: ExportJob) -> (destination: ExportDestination, scopedFolder: ScopedAccessHandle?, permissionDenied: Bool) {
        guard snapshot.destinationType == "folder" else {
            return (.photos, nil, false)
        }
        if let bookmark = snapshot.destinationFolderBookmark {
            var isStale = false
            if let folderURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: Self.bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = folderURL.startAccessingSecurityScopedResource()
                let handle = ScopedAccessHandle(url: folderURL, needsStop: accessed)
                return (.originalFolder(folderURL), handle, false)
            }
            return (snapshot.destination, nil, true)
        }

        if let path = snapshot.destinationFolderPath {
            let storedURL = URL(fileURLWithPath: path)
            if let storeDir = store?.selectedFolderURL?.standardizedFileURL,
               storeDir == storedURL.standardizedFileURL {
                _ = store?.ensureFolderAccess()
            }
            return (.originalFolder(storedURL), nil, false)
        }
        return (.photos, nil, false)
    }

    private static func planFingerprint(for snapshot: ExportJob) -> String {
        var hasher = SHA256()
        let key = snapshot.sourceIdentity?.contentSampleHash ?? snapshot.sourceFilePath
        hasher.update(data: Data(key.utf8))
        for c in snapshot.chunks {
            let s = "\(c.index):\(Int((c.srcStart * 1000).rounded()))-\(Int((c.srcEnd * 1000).rounded()));"
            hasher.update(data: Data(s.utf8))
        }
        return hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private func runJob(jobID: UUID, runToken: UInt64, sessionBox: ActiveExportSessionBox) async {
        guard let startIdx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }

        if cancelledJobIDs.contains(jobID) { return }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return
        }
        if isPausingForBackground || isAppInBackground || !isAppActive {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return
        }

        // 若任务已完成交付（例如上次在刷新文件夹前进程被杀），直接收口避免重复交付或重复替换原片
        let preSnapshot = jobs[startIdx]
        if preSnapshot.deliveryState == .delivered ||
            (preSnapshot.deliveryState == .delivering && {
                guard let path = preSnapshot.deliveredOutputPath else { return false }
                let size = (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
                return size > 0
            }()) {
            let finishedAt = Date()
            updateJob(jobID, runToken: runToken) { job in
                job.deliveryState = .delivered
                job.status = .completed
                job.pauseReason = nil
                job.progress = 1.0
                job.stageDetail = nil
                job.errorMessage = nil
                job.updatedAt = finishedAt
            }
            cleanupJobDirectory(jobID)
            saveManifest()
            return
        }

        let startNow = Date()
        jobs[startIdx].status = .running
        jobs[startIdx].pauseReason = nil
        jobs[startIdx].errorMessage = nil
        jobs[startIdx].stageDetail = nil
        jobs[startIdx].beginActiveExportRun(at: startNow)
        jobs[startIdx].updatedAt = startNow
        saveManifest()
        syncRuntimeState()
        #if os(iOS)
        beginContinuedTaskIfAvailable(for: jobs[startIdx], runToken: runToken)
        #endif
        var didCompleteSuccessfully = false
        defer {
            #if os(iOS)
            completeContinuedTaskIfNeeded(for: runToken, success: didCompleteSuccessfully)
            #endif
            syncRuntimeState()
        }

        let jobDir = directoryForJob(jobID)
        try? fileManager.createDirectory(at: jobDir, withIntermediateDirectories: true)

        let snapshot = jobs[startIdx]
        let accessResult = await waitForAccessibleSource(for: snapshot, runToken: runToken)
        let sourceURL: URL
        let sourceScopedHandle: ScopedAccessHandle?
        switch accessResult {
        case .ready(let url, let scopedFolder):
            sourceURL = url
            sourceScopedHandle = scopedFolder
        case .interrupted:
            if cancelledJobIDs.contains(jobID) { return }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, runToken: runToken, reason: .user)
                return
            }
            if isCurrentRun(jobID: jobID, runToken: runToken) {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
            }
            return
        case .identityMismatch:
            markPaused(
                jobID: jobID,
                runToken: runToken,
                reason: .needsReauthorization,
                message: L10n.t("export.error.source_identity_mismatch")
            )
            return
        case .permissionDenied:
            markPaused(
                jobID: jobID,
                runToken: runToken,
                reason: .needsReauthorization,
                message: L10n.t("export.error.permission_denied")
            )
            return
        case .missing:
            if cancelledJobIDs.contains(jobID) { return }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, runToken: runToken, reason: .user)
                return
            }
            let recentlyBackgrounded = (CFAbsoluteTimeGetCurrent() - lastBackgroundTimestamp) < 6.0
            let recentlyActivated = (CFAbsoluteTimeGetCurrent() - lastForegroundActivationTimestamp) < 4.0
            if isPausingForBackground || isAppInBackground || !isAppActive || (recentlyBackgrounded && !recentlyActivated) {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                return
            }
            markFailed(jobID: jobID, runToken: runToken, message: L10n.t("export.error.source_missing"))
            return
        }
        defer { sourceScopedHandle?.stop() }

        var completedSet = Set(snapshot.completedChunkIndices).filter { idx in
            existingChunkURL(jobID: jobID, chunkIndex: idx) != nil
        }

        let stitchedURL = jobDir.appendingPathComponent("stitched.mp4")
        var deliveredSourceURL = stitchedURL
        let keptClips = snapshot.keptClips ?? MediaEngine.reconstructClips(from: snapshot.chunks)
        let expectedDuration = max(0.05, keptClips.reduce(0.0) { $0 + $1.duration })
        var didDirectPassthrough = false
        var finalEncodingMode: ExportEncodingMode = .pending

        let sourceAsset = await AVURLAsset.editingAsset(for: sourceURL)
        defer { withExtendedLifetime(sourceAsset) {} }
        let supportsEditing = await sourceAsset.supportsEditing
        let needsDecoder = !supportsEditing
        let expectVideo = (try? await sourceAsset.loadTracks(withMediaType: .video).first) != nil
        let expectAudio = (try? await sourceAsset.loadTracks(withMediaType: .audio).first) != nil

        // 恢复多片段一次无损直出：只要源轨道原生可编辑且无有效断点，无论分片数量多少都优先一次无损直出，消除 96% 后多轮重写
        if supportsEditing && completedSet.isEmpty && !keptClips.isEmpty {
            let directStage = L10n.t("export.stage.direct_passthrough")
            updateJob(jobID, runToken: runToken) { job in
                job.stageDetail = directStage
                job.encodingMode = .pending
            }
            #if os(iOS)
            updateContinuedTaskProgress(for: runToken, title: snapshot.title, subtitle: directStage, progress: 0)
            #endif
            do {
                if let passthroughURL = try await MediaEngine.exportDirectPassthrough(
                    sourceURL: sourceURL,
                    keptClips: keptClips,
                    outputDir: jobDir,
                    sessionBox: sessionBox,
                    progressHandler: { [weak self] prog in
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                            let mapped = min(0.95, max(0.0, prog * 0.95))
                            self.updateJob(jobID, runToken: runToken) { job in
                                guard job.status == .running else { return }
                                job.progress = mapped
                            }
                            #if os(iOS)
                            self.updateContinuedTaskProgress(for: runToken, title: snapshot.title, subtitle: directStage, progress: mapped)
                            #endif
                        }
                    }
                ) {
                    deliveredSourceURL = passthroughURL
                    didDirectPassthrough = true
                    finalEncodingMode = .passthrough
                }
            } catch {
                if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error, sessionBox: sessionBox) {
                    return
                }
                didDirectPassthrough = false
            }

            if didDirectPassthrough {
                updateJob(jobID, runToken: runToken) { job in
                    job.completedChunkIndices = snapshot.chunks.map(\.index)
                    job.progress = 0.96
                    job.usedPassthrough = true
                    job.encodingMode = .passthrough
                    job.updatedAt = Date()
                }
                saveManifest()
            }
        }

        if !didDirectPassthrough {
            var sawPassthrough = false
            var sawReencode = needsDecoder
            var sawUnknownMode = false

            // 仅在回退到分片路径时复用编辑期间后台静默预导出的匹配分片（APFS 硬链接，0ms、0 额外空间）
            let preExistingCompleted = completedSet
            if !preExistingCompleted.isEmpty {
                sawUnknownMode = true
            }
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
                        sawUnknownMode = true
                    }
                }
            }

            let chunkWeight = snapshot.chunks.count <= 1 ? 0.95 : 0.70
            updateJob(jobID, runToken: runToken) { job in
                job.completedChunkIndices = completedSet.sorted()
                job.progress = Self.computeProgress(
                    chunks: job.chunks,
                    completed: completedSet,
                    activeChunkIndex: nil,
                    activeChunkProgress: 0,
                    chunkWeight: chunkWeight
                )
            }
            saveManifest()

            // 阶段 1：预加载源轨道一次，逐分片导出（已完成的检查点直接跳过，绝不重复导出）
            let preloadedVideoTrack = try? await sourceAsset.loadTracks(withMediaType: .video).first
            let preloadedAudioTrack = try? await sourceAsset.loadTracks(withMediaType: .audio).first
            let preferredTransform = preloadedVideoTrack != nil
                ? (try? await preloadedVideoTrack?.load(.preferredTransform))
                : nil
            let totalChunks = snapshot.chunks.count

            for chunk in snapshot.chunks {
                if completedSet.contains(chunk.index) {
                    continue
                }

                if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) {
                    return
                }
                if userPausedJobIDs.contains(jobID) {
                    markPaused(jobID: jobID, runToken: runToken, reason: .user)
                    return
                }
                if isPausingForBackground || isAppInBackground {
                    markPaused(jobID: jobID, runToken: runToken, reason: .background)
                    return
                }

                let stageText = L10n.f("export.stage.chunk", completedSet.count + 1, totalChunks)
                updateJob(jobID, runToken: runToken) { job in
                    job.stageDetail = stageText
                }

                let outChunkURL = chunkURL(jobID: jobID, chunkIndex: chunk.index)
                do {
                    let chunkResult = try await MediaEngine.exportSingleChunk(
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
                            guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                            let mapped = Self.computeProgress(
                                chunks: snapshot.chunks,
                                completed: completedSet,
                                activeChunkIndex: chunk.index,
                                activeChunkProgress: chunkProg,
                                chunkWeight: chunkWeight
                            )
                            self.updateJob(jobID, runToken: runToken) { job in
                                guard job.status == .running else { return }
                                job.progress = mapped
                            }
                            #if os(iOS)
                            self.updateContinuedTaskProgress(for: runToken, title: snapshot.title, subtitle: stageText, progress: mapped)
                            #endif
                        }
                    }

                    if chunkResult.usedPassthrough {
                        sawPassthrough = true
                    } else {
                        sawReencode = true
                    }
                    completedSet.insert(chunk.index)
                    let doneProgress = Self.computeProgress(
                        chunks: snapshot.chunks,
                        completed: completedSet,
                        activeChunkIndex: nil,
                        activeChunkProgress: 0,
                        chunkWeight: chunkWeight
                    )
                    updateJob(jobID, runToken: runToken) { job in
                        job.completedChunkIndices = completedSet.sorted()
                        job.progress = doneProgress
                        job.updatedAt = Date()
                    }
                    saveManifest()
                } catch {
                    if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error, sessionBox: sessionBox) {
                        return
                    }
                    markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
                    return
                }
            }

            // 阶段 2：严格核对分片齐全并分层归并拼接（按权重分配进度，确定性批次缓存可断点复用）
            if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) { return }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, runToken: runToken, reason: .user)
                return
            }
            if isPausingForBackground || isAppInBackground {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                return
            }

            if completedSet.count == snapshot.chunks.count,
               let cachedStitched = existingStitchedURL(jobID: jobID) {
                deliveredSourceURL = cachedStitched
                sawUnknownMode = true
            } else {
                let resolvedChunkURLs = snapshot.chunks.compactMap { existingChunkURL(jobID: jobID, chunkIndex: $0.index) }
                guard resolvedChunkURLs.count == snapshot.chunks.count else {
                    markFailed(jobID: jobID, runToken: runToken, message: L10n.t("export.error.missing_chunk"))
                    return
                }
                let batchPrefix = "stitch_\(Self.planFingerprint(for: snapshot))"
                do {
                    let stitchResult = try await MediaEngine.stitchChunks(
                        chunkURLs: resolvedChunkURLs,
                        outputURL: stitchedURL,
                        sessionBox: sessionBox,
                        decodedSource: needsDecoder,
                        batchCachePrefix: batchPrefix,
                        stageProgressHandler: { [weak self] batchIdx, totalBatches, stitchProg in
                            Task { @MainActor [weak self] in
                                guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                                let mapped = chunkWeight + (0.96 - chunkWeight) * min(1.0, max(0.0, stitchProg))
                                let stageText = L10n.f("export.stage.stitch", batchIdx, totalBatches)
                                self.updateJob(jobID, runToken: runToken) { job in
                                    guard job.status == .running else { return }
                                    job.progress = mapped
                                    job.stageDetail = stageText
                                }
                                #if os(iOS)
                                self.updateContinuedTaskProgress(for: runToken, title: snapshot.title, subtitle: stageText, progress: mapped)
                                #endif
                            }
                        },
                        progressHandler: { _ in }
                    )
                    deliveredSourceURL = stitchResult.outputURL
                    if stitchResult.usedPassthrough {
                        sawPassthrough = true
                    } else {
                        sawReencode = true
                    }
                } catch {
                    if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error, sessionBox: sessionBox) {
                        return
                    }
                    markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
                    return
                }
            }

            if sawPassthrough && sawReencode {
                finalEncodingMode = .mixed
            } else if sawReencode {
                finalEncodingMode = .reencode
            } else if sawPassthrough && !sawUnknownMode {
                finalEncodingMode = .passthrough
            } else {
                finalEncodingMode = .pending
            }
            updateJob(jobID, runToken: runToken) { job in
                job.encodingMode = finalEncodingMode
                if finalEncodingMode == .passthrough {
                    job.usedPassthrough = true
                } else if finalEncodingMode == .reencode || finalEncodingMode == .mixed {
                    job.usedPassthrough = false
                }
            }
            saveManifest()
        }

        // 阶段 3：校验成品完整性
        if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) { return }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return
        }
        if isPausingForBackground || isAppInBackground {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return
        }

        let verifyStage = L10n.t("export.stage.verifying")
        updateJob(jobID, runToken: runToken) { job in
            job.stageDetail = verifyStage
            job.progress = max(job.progress, 0.96)
        }
        do {
            try await MediaEngine.validateExportedVideo(
                at: deliveredSourceURL,
                expectedDuration: expectedDuration,
                expectVideo: expectVideo,
                expectAudio: expectAudio
            )
            updateJob(jobID, runToken: runToken) { job in
                job.deliveryState = .verified
                job.progress = max(job.progress, 0.97)
                job.updatedAt = Date()
            }
            saveManifest()
        } catch {
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error, sessionBox: sessionBox) {
                return
            }
            markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
            return
        }

        // 阶段 4：交付前再次检查身份与状态，严禁在后台或原片变更后替换文件
        if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) { return }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return
        }
        if isPausingForBackground || isAppInBackground {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return
        }

        let shouldDeleteOriginal = snapshot.deleteOriginalAfterExport
        if shouldDeleteOriginal, let identity = snapshot.sourceIdentity, !identity.matches(url: sourceURL) {
            markPaused(
                jobID: jobID,
                runToken: runToken,
                reason: .needsReauthorization,
                message: L10n.t("export.error.source_identity_mismatch")
            )
            return
        }

        let destResolution = resolveJobDestination(for: snapshot)
        if destResolution.permissionDenied {
            markPaused(
                jobID: jobID,
                runToken: runToken,
                reason: .needsReauthorization,
                message: L10n.t("export.error.permission_denied")
            )
            return
        }
        defer { destResolution.scopedFolder?.stop() }

        let isToFolder = snapshot.isToFolder
        let projectID = snapshot.projectID
        let destination = destResolution.destination
        final class BoolBox: @unchecked Sendable { var value = false }
        let movedOriginalBox = BoolBox()

        let stitchedExt = deliveredSourceURL.pathExtension.isEmpty ? "mp4" : deliveredSourceURL.pathExtension.lowercased()
        let canAtomicallyReplaceOriginal: Bool
        if shouldDeleteOriginal,
           case .originalFolder(let folderURL) = destination,
           sourceURL.deletingLastPathComponent().standardizedFileURL == folderURL.standardizedFileURL,
           sourceURL.pathExtension.lowercased() == stitchedExt {
            canAtomicallyReplaceOriginal = true
        } else {
            canAtomicallyReplaceOriginal = false
        }

        let backupOriginal: (@MainActor @Sendable () -> URL?)?
        let commitOriginalBackup: (@MainActor @Sendable () -> Void)?
        let abortOriginalBackup: (@MainActor @Sendable (URL) -> Void)?
        if canAtomicallyReplaceOriginal {
            backupOriginal = { [weak self] in
                self?.store?.backupOriginalToTrash(sourceURL: sourceURL, projectID: projectID)
            }
            commitOriginalBackup = { [weak self] in
                self?.store?.commitTrashedOriginal(projectID)
                movedOriginalBox.value = true
            }
            abortOriginalBackup = { [weak self] backupURL in
                self?.store?.abortTrashedOriginalBackup(backupURL)
            }
        } else {
            backupOriginal = nil
            commitOriginalBackup = nil
            abortOriginalBackup = nil
        }

        let deliverStage = L10n.t("export.stage.delivering")
        updateJob(jobID, runToken: runToken) { job in
            job.deliveryState = .delivering
            job.stageDetail = deliverStage
            job.progress = max(job.progress, 0.98)
            job.updatedAt = Date()
        }
        saveManifest()

        do {
            let deliveredURL = try await MediaEngine.deliverExportedFile(
                stitchedURL: deliveredSourceURL,
                baseFileName: snapshot.baseFileName,
                destination: destination,
                replacingOriginalURL: canAtomicallyReplaceOriginal ? sourceURL : nil,
                backupOriginal: backupOriginal,
                commitOriginalBackup: commitOriginalBackup,
                abortOriginalBackup: abortOriginalBackup
            )

            // 不同扩展名或导出到相册：仅在成品已 100% 落盘可见后，再移走已验证原文件
            if shouldDeleteOriginal && !movedOriginalBox.value {
                store?.moveToTrash(sourceURL: sourceURL, projectID: projectID)
                movedOriginalBox.value = true
            }

            let deliveredSize = (try? fileManager.attributesOfItem(atPath: deliveredURL.path)[.size] as? NSNumber)?.int64Value
            let finishedAt = Date()
            // 先原子持久化完成与交付状态，再写分割点 JSON 与刷新目录，确保期间被杀不会重复交付
            updateJob(jobID, runToken: runToken) { job in
                job.finishActiveExportRun(at: finishedAt)
                job.status = .completed
                job.pauseReason = nil
                job.deliveryState = .delivered
                job.deliveredOutputPath = isToFolder ? deliveredURL.path : nil
                job.deliveredOutputFileSize = deliveredSize
                job.progress = 1.0
                job.stageDetail = nil
                job.outputFileName = deliveredURL.lastPathComponent
                job.errorMessage = nil
                job.updatedAt = finishedAt
                if finalEncodingMode != .pending {
                    job.encodingMode = finalEncodingMode
                }
            }
            saveManifest()
            didCompleteSuccessfully = true

            if isToFolder {
                let exportClips = snapshot.keptClips ?? MediaEngine.reconstructClips(from: snapshot.chunks)
                MediaEngine.writeSplitPointsJSON(
                    forExportedVideoURL: deliveredURL,
                    sourceFileName: sourceURL.lastPathComponent,
                    title: snapshot.title,
                    keptClips: exportClips,
                    exportedAt: finishedAt,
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
            PlatformHaptics().notifySuccess()
        } catch {
            if movedOriginalBox.value {
                _ = store?.restoreFromTrash(projectID)
            }
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error, sessionBox: sessionBox) {
                return
            }
            markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
        }
    }

    /// 识别用户取消、用户暂停、或 iOS 后台挂起/硬件编码中断（校验执行代次，绝不让旧回调覆盖新恢复意图）
    private func handleInterruptionOrPause(
        jobID: UUID,
        runToken: UInt64,
        error: Error,
        sessionBox: ActiveExportSessionBox
    ) -> Bool {
        guard isCurrentRun(jobID: jobID, runToken: runToken) else {
            return true
        }
        if cancelledJobIDs.contains(jobID) {
            return true
        }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return true
        }
        if sessionBox.wasCancelledForBackground {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return true
        }
        if isPausingForBackground || isAppInBackground || (CFAbsoluteTimeGetCurrent() - lastBackgroundTimestamp) < 6.0 {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return true
        }
        if case MediaEngineError.exportCancelled = error {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return true
        }
        if MediaEngine.isMediaInterruptionError(error) {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return true
        }
        return false
    }

    private func markPaused(jobID: UUID, runToken: UInt64, reason: ExportPauseReason, message: String? = nil) {
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
        let now = Date()
        updateJob(jobID, runToken: runToken) { job in
            job.finishActiveExportRun(at: now)
            job.status = .paused
            job.pauseReason = reason
            job.stageDetail = nil
            job.errorMessage = message
            job.updatedAt = now
        }
        saveManifest()
    }

    private func markFailed(jobID: UUID, runToken: UInt64, message: String) {
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
        let now = Date()
        updateJob(jobID, runToken: runToken) { job in
            job.finishActiveExportRun(at: now)
            job.status = .failed
            job.pauseReason = nil
            job.stageDetail = nil
            job.errorMessage = message
            job.updatedAt = now
        }
        saveManifest()
        PlatformHaptics().notifyError()
    }

    private func updateJob(_ id: UUID, runToken: UInt64? = nil, mutate: (inout ExportJob) -> Void) {
        if let runToken, !isCurrentRun(jobID: id, runToken: runToken) {
            return
        }
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[idx])
    }

    // MARK: - 磁盘持久化与进度计算

    private static func computeProgress(
        chunks: [ExportChunk],
        completed: Set<Int>,
        activeChunkIndex: Int?,
        activeChunkProgress: Double,
        chunkWeight: Double = 0.70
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
        return min(chunkWeight, max(0.0, (doneDur / totalDur) * chunkWeight))
    }

    private func directoryForJob(_ id: UUID) -> URL {
        jobsRootDir.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func chunkURL(jobID: UUID, chunkIndex: Int, ext: String = "mp4") -> URL {
        directoryForJob(jobID).appendingPathComponent("chunk_\(chunkIndex).\(ext)")
    }

    private func existingChunkURL(jobID: UUID, chunkIndex: Int) -> URL? {
        for ext in ["mp4", "mov"] {
            let candidate = chunkURL(jobID: jobID, chunkIndex: chunkIndex, ext: ext)
            if let size = (try? fileManager.attributesOfItem(atPath: candidate.path)[.size] as? NSNumber)?.int64Value,
               size > 0 {
                return candidate
            }
        }
        return nil
    }

    private func existingStitchedURL(jobID: UUID) -> URL? {
        let dir = directoryForJob(jobID)
        for ext in ["mp4", "mov"] {
            let candidate = dir.appendingPathComponent("stitched.\(ext)")
            if let size = (try? fileManager.attributesOfItem(atPath: candidate.path)[.size] as? NSNumber)?.int64Value,
               size > 0 {
                return candidate
            }
        }
        return nil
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
            if decoded[idx].deliveryState == .delivered ||
                (decoded[idx].deliveryState == .delivering && {
                    guard let path = decoded[idx].deliveredOutputPath else { return false }
                    let size = (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
                    return size > 0
                }()) {
                decoded[idx].deliveryState = .delivered
                decoded[idx].status = .completed
                decoded[idx].pauseReason = nil
                decoded[idx].activeRunStartedAt = nil
                decoded[idx].stageDetail = nil
                decoded[idx].progress = 1.0
                continue
            }
            if decoded[idx].status == .running {
                decoded[idx].finishActiveExportRun(at: decoded[idx].updatedAt)
                decoded[idx].status = .paused
                decoded[idx].pauseReason = .background
                decoded[idx].stageDetail = nil
            } else if decoded[idx].status == .queued {
                decoded[idx].activeRunStartedAt = nil
                decoded[idx].status = .paused
                decoded[idx].pauseReason = .background
                decoded[idx].stageDetail = nil
            } else {
                decoded[idx].activeRunStartedAt = nil
                decoded[idx].stageDetail = nil
            }
            if decoded[idx].status != .completed {
                let jobID = decoded[idx].id
                let validIndices = decoded[idx].completedChunkIndices.filter { cIdx in
                    existingChunkURL(jobID: jobID, chunkIndex: cIdx) != nil
                }
                decoded[idx].completedChunkIndices = validIndices
                let weight = decoded[idx].chunks.count <= 1 ? 0.95 : 0.70
                decoded[idx].progress = Self.computeProgress(
                    chunks: decoded[idx].chunks,
                    completed: Set(validIndices),
                    activeChunkIndex: nil,
                    activeChunkProgress: 0,
                    chunkWeight: weight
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

    static func fileName(stamp: String, chunk: ExportChunk, ext: String = "mp4") -> String {
        let startMs = Int((chunk.srcStart * 1000.0).rounded())
        let endMs = Int((chunk.srcEnd * 1000.0).rounded())
        return "pre_\(stamp)_\(startMs)_\(endMs).\(ext)"
    }

    static func chunkURL(in cacheDir: URL, stamp: String, chunk: ExportChunk, ext: String = "mp4") -> URL {
        directory(in: cacheDir).appendingPathComponent(fileName(stamp: stamp, chunk: chunk, ext: ext))
    }

    static func existingChunkURL(in cacheDir: URL, stamp: String, chunk: ExportChunk) -> URL? {
        let fm = FileManager.default
        for ext in ["mp4", "mov"] {
            let candidate = chunkURL(in: cacheDir, stamp: stamp, chunk: chunk, ext: ext)
            if let size = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? NSNumber)?.int64Value,
               size > 0 {
                return candidate
            }
        }
        return nil
    }

    /// 导出时零拷贝硬链接复用已预导出分片（兼容 .mp4 / .mov，跨卷则自动回退拷贝）
    static func reuseCachedChunk(
        in cacheDir: URL,
        sourceURL: URL,
        chunk: ExportChunk,
        to destinationURL: URL
    ) -> Bool {
        let fm = FileManager.default
        let stamp = sourceStamp(for: sourceURL)
        guard let src = existingChunkURL(in: cacheDir, stamp: stamp, chunk: chunk) else {
            return false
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
            return true
        } catch {
            do {
                try fm.copyItem(at: src, to: finalDest)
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

        let candidates = allChunks.filter { chunk in
            chunk.srcEnd <= cutoff && PreExportCache.existingChunkURL(in: cacheDir, stamp: stamp, chunk: chunk) == nil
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
                if PreExportCache.existingChunkURL(in: cacheDir, stamp: stamp, chunk: chunk) != nil { continue }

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
