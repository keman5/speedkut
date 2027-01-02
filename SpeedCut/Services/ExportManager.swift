import AVFoundation
import CryptoKit
import Combine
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

struct ExportJob: Identifiable, Codable, Equatable {
    let id: UUID
    let projectID: UUID
    let title: String
    let baseFileName: String
    var sourceFilePath: String
    let destinationType: String // "photos" | "folder"
    var destinationFolderPath: String?
    var deleteOriginalAfterExport: Bool
    let keptClipCount: Int
    let keptClips: [ClipSegment]?
    var cacheDirPath: String?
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
    var renderedFile: ExportFileStamp? = nil
    var sourceDuration: Double? = nil
    var preferCheckpoints: Bool? = nil
    var forceReencode: Bool? = nil
    static let currentMixedRevision = 10
    var mixedFallback: String? = nil
    var mixedExportRevision: Int? = nil
    var chunkModes: [Int: ExportEncodingMode]? = nil
    var checkpoints: [Int: ExportCheckpoint]? = nil
    var deliveredOutputPath: String? = nil
    var deliveredOutputFileSize: Int64? = nil
    var multiTrackTimeline: MultiTrackTimeline? = nil
    let createdAt: Date
    var updatedAt: Date

    // Single-chunk stitching links the file or, on unsupported volumes, copies it.
    // Compare bytes only on a failed verification, never on a successful export.
    func singleCheckpointMatches(_ rendered: URL) async -> Bool {
        guard chunks.count == 1, let chunk = chunks.first,
              let item = checkpoints?[chunk.index],
              let part = item.verifiedURL(for: chunk, in: rendered.deletingLastPathComponent()),
              let stamp = ExportFileStamp(rendered), stamp.size == item.file.size else { return false }
        if stamp.inode == item.file.inode { return true }
        return await Task.detached(priority: .utility) {
            FileManager.default.contentsEqual(atPath: rendered.path, andPath: part.path)
        }.value
    }

    func acceptsSource(_ current: ExportSourceIdentity) -> Bool {
        guard let sourceIdentity else { return false }
        if sourceIdentity.hasFileIdentity { return sourceIdentity.matches(current) }
        // Providers without persistent file metadata can only produce a fresh copy.
        return !deleteOriginalAfterExport && sourceIdentity.sameSamples(as: current)
    }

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

    // A pre-fix mixed export may already be encoding the entire movie. Give
    // the corrected edge path one attempt without losing its usable chunks.
    var shouldRetryMixedExport: Bool {
        ((forceReencode == true && preferCheckpoints == true) || mixedFallback == "plan") &&
        (mixedExportRevision ?? 0) < Self.currentMixedRevision &&
        deliveryState == .pending && renderedFile == nil && completedChunkIndices.count < chunks.count
    }
}

/// If a fast attempt falls back, distribute the remaining work over the
/// unused portion of the bar. Only verified files count as resumable work.
struct ExportRenderProgress: Sendable {
    let completed: Double
    let displayed: Double

    func map(_ value: Double) -> Double {
        guard completed < displayed, displayed < 0.96 else { return value }
        return displayed + (0.96 - displayed) * max(0, value - completed) / (0.96 - completed)
    }
}

@MainActor
final class ExportManager: ObservableObject {
    static let shared = ExportManager()
    static let keepScreenAwakeKey = PreferenceKey.keepAwake.rawValue

    @Published private(set) var jobs: [ExportJob] = []
    @Published var showTasksSheet: Bool = false
    @Published private(set) var isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled

    private weak var store: ProjectStore?
    private let fileManager = FileManager.default
    private let jobsRootDir: URL
    private var manifestURL: URL
    @Published private(set) var manifestLocked = false

    #if SPEEDCUT_REVIEW
    var verificationTimeout = ExportTimeline.verificationIdleLimit
    #else
    private let verificationTimeout = ExportTimeline.verificationIdleLimit
    #endif
    private var workerTask: Task<Void, Never>?
    private var activeJobID: UUID?
    private var activeRunToken: UInt64?
    private var nextRunToken: UInt64 = 0
    private var activeSessionBox: ActiveExportSessionBox?
    private var isPausingForBackground = false
    private var retriedInterruptions: Set<UUID> = []
    private var userPausedJobIDs: Set<UUID> = []
    private var cancelledJobIDs: Set<UUID> = []
    private var powerObserver: NSObjectProtocol?

    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let continuedTask = ExportBackgroundTask.shared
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

    private var preferenceObserver: AnyCancellable?

    private convenience init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.init(jobsRootDir: docs
            .appendingPathComponent("ClipFlow", isDirectory: true)
            .appendingPathComponent("ExportJobs", isDirectory: true))
        setupLifecycleObservers()
        preferenceObserver = SettingsSync.shared.applied.sink { [weak self] keys in
            if keys.contains(.keepAwake) { self?.syncRuntimeState() }
        }
    }

    init(jobsRootDir: URL) {
        self.jobsRootDir = jobsRootDir
        manifestURL = jobsRootDir.appendingPathComponent("jobs.json")
        try? fileManager.createDirectory(at: jobsRootDir, withIntermediateDirectories: true)
        ProjectStore.setBackupExclusion(true, for: jobsRootDir)

        loadManifest()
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
    }

    private func exportClips(for job: ExportJob) -> [ClipSegment] {
        if let clips = job.keptClips, !clips.isEmpty { return clips }
        let original = store?.trashedProjects.first { $0.id == job.projectID }
        return MediaEngine.reconstructClips(from: job.chunks, expectedCount: job.keptClipCount,
                                            originalClips: original?.clips ?? [])
    }

    /// Match only the latest delivery at a path. Never replace an existing
    /// sidecar or write a stale result if the video changed during the read.
    @discardableResult
    func backfillExportJSON(at url: URL, title: String? = nil) -> Bool {
        guard let job = jobs.filter({ job in
            job.status == .completed && job.isToFolder &&
            job.outputFileName == url.lastPathComponent &&
            job.destinationFolderPath == url.deletingLastPathComponent().path
        }).max(by: { $0.updatedAt < $1.updatedAt }),
            let stamp = ExportFileStamp(url),
            job.deliveredOutputFileSize.map({ $0 == stamp.size }) ?? true else { return false }
        let clips = exportClips(for: job)
        guard !clips.isEmpty else { return false }
        guard pendingSplitFiles.insert(url).inserted else { return true }
        Task {
            defer { pendingSplitFiles.remove(url) }
            let timing = await ExportSplitTiming.read(url)
            guard ExportFileStamp(url) == stamp else { return }
            MediaEngine.writeSplitPointsJSON(
                forExportedVideoURL: url,
                sourceFileName: URL(fileURLWithPath: job.sourceFilePath).lastPathComponent,
                title: title ?? job.title,
                keptClips: clips,
                timing: timing,
                chunks: job.chunks,
                exportedAt: job.updatedAt,
                overwrite: false
            )
        }
        return true
    }

    private var pendingSplitFiles = Set<URL>()

    func backfillCompletedSplitPointsJSON() {
        for job in jobs where job.status == .completed && job.isToFolder {
            guard let folderPath = job.destinationFolderPath,
                  let name = job.outputFileName, !name.isEmpty else { continue }
            let url = URL(fileURLWithPath: folderPath).appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path),
                  !fileManager.fileExists(atPath: MediaEngine.splitPointsURL(for: url).path) else { continue }
            backfillExportJSON(at: url)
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

    private static func readSource(_ candidate: URL) async -> (url: URL, identity: ExportSourceIdentity?, error: NSError?) {
        await Task.detached(priority: .utility) {
            if let current = ExportSourceIdentity.capture(for: candidate) {
                return (candidate, current, nil)
            }
            var coordError: NSError?
            var innerURL = candidate
            var identity: ExportSourceIdentity?
            NSFileCoordinator(filePresenter: nil).coordinate(
                readingItemAt: candidate, options: .withoutChanges, error: &coordError
            ) { url in
                innerURL = url
                identity = ExportSourceIdentity.capture(for: url)
            }
            return (innerURL, identity, coordError)
        }.value
    }

    enum EnqueueError: Error {
        case sourceUnavailable, sourceChanged, manifest
    }

    @discardableResult
    func enqueue(
        project: VideoProject,
        sourceURL: URL,
        keptClips: [ClipSegment],
        destination: ExportDestination,
        deleteOriginalAfterExport: Bool,
        baseFileNameOverride: String? = nil,
        titleOverride: String? = nil,
        stillCurrent: () -> Bool = { true }
    ) async -> ExportJob? {
        try? await enqueueChecked(project: project, sourceURL: sourceURL, keptClips: keptClips,
                                  destination: destination, deleteOriginalAfterExport: deleteOriginalAfterExport,
                                  baseFileNameOverride: baseFileNameOverride,
                                  titleOverride: titleOverride,
                                  stillCurrent: stillCurrent)
    }

    func enqueueChecked(
        project: VideoProject,
        sourceURL: URL,
        keptClips: [ClipSegment],
        destination: ExportDestination,
        deleteOriginalAfterExport: Bool,
        baseFileNameOverride: String? = nil,
        titleOverride: String? = nil,
        stillCurrent: () -> Bool = { true }
    ) async throws -> ExportJob {
        guard !manifestLocked else { throw EnqueueError.manifest }
        let chunks = MediaEngine.buildChunks(from: keptClips)
        guard !chunks.isEmpty else { throw EnqueueError.sourceUnavailable }

        guard let sourceIdentity = await Self.readSource(sourceURL).identity, !Task.isCancelled, stillCurrent() else { throw EnqueueError.sourceUnavailable }

        guard let expected = project.sourceFingerprint, sourceIdentity.fingerprint == expected,
              project.sourceSample == nil || project.sourceSample == sourceIdentity.editSample else {
            throw EnqueueError.sourceChanged
        }

        // 同一原片只允许一个可替换原片的未完成任务，避免双任务互毁原片或旧分片混剪成品
        if deleteOriginalAfterExport,
           let existing = jobs.first(where: { job in
               guard job.isIncomplete, job.deleteOriginalAfterExport,
                     let existing = job.sourceIdentity else { return false }
               return existing.matches(sourceIdentity)
           }) {
            return existing
        }

        let parent = sourceURL.deletingLastPathComponent()
        let selected = store?.selectedFolderURL
        let sourceFolderURL = selected.flatMap { $0.standardizedFileURL == parent.standardizedFileURL ? $0 : nil } ?? parent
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
            title: titleOverride ?? project.title,
            baseFileName: baseFileNameOverride ?? project.originalBaseName ?? project.title,
            sourceFilePath: sourceURL.path,
            destinationType: destType,
            destinationFolderPath: destPath,
            deleteOriginalAfterExport: deleteOriginalAfterExport && sourceIdentity.hasFileIdentity,
            keptClipCount: keptClips.count,
            keptClips: keptClips,
            cacheDirPath: sourceIdentity.hasFileIdentity ? store?.projectCacheDir(for: project).path : nil,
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
            sourceDuration: project.duration,
            deliveredOutputPath: nil,
            deliveredOutputFileSize: nil,
            createdAt: Date(),
            updatedAt: Date()
        )

        jobs.insert(job, at: 0)
        guard saveManifest() else {
            jobs.removeAll { $0.id == job.id }
            throw EnqueueError.manifest
        }
        scheduleNextIfNeeded()
        return job
    }

    @discardableResult
    func enqueueMultiTrack(
        project: VideoProject,
        timeline: MultiTrackTimeline,
        destination: ExportDestination
    ) throws -> ExportJob {
        guard !manifestLocked else { throw EnqueueError.manifest }
        let compacted = timeline.compactedForExport()
        let dur = compacted.totalDuration
        guard compacted.keptClipsCount > 0, dur >= 0.1 else {
            throw EnqueueError.sourceUnavailable
        }

        let firstSource = compacted.mainVideoTrack?.clips.first.flatMap { compacted.asset(for: $0.assetID)?.filePath }
            ?? compacted.assets.first?.filePath
            ?? ""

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
            sourceFilePath: firstSource,
            destinationType: destType,
            destinationFolderPath: destPath,
            deleteOriginalAfterExport: false,
            keptClipCount: compacted.keptClipsCount,
            keptClips: nil,
            cacheDirPath: nil,
            chunks: [ExportChunk(index: 0, srcStart: 0, srcEnd: dur)],
            completedChunkIndices: [],
            status: .queued,
            pauseReason: nil,
            progress: 0,
            usedPassthrough: false,
            outputFileName: nil,
            errorMessage: nil,
            accumulatedExportSeconds: 0,
            activeRunStartedAt: nil,
            sourceFolderBookmark: nil,
            destinationFolderBookmark: destBookmark,
            sourceRelativeFileName: nil,
            sourceIdentity: nil,
            encodingMode: .reencode,
            stageDetail: nil,
            deliveryState: .pending,
            sourceDuration: dur,
            deliveredOutputPath: nil,
            deliveredOutputFileSize: nil,
            multiTrackTimeline: compacted,
            createdAt: Date(),
            updatedAt: Date()
        )

        jobs.insert(job, at: 0)
        guard saveManifest() else {
            jobs.removeAll { $0.id == job.id }
            throw EnqueueError.manifest
        }
        scheduleNextIfNeeded()
        return job
    }

    /// Reauthorize this job only. A legacy job has no trusted input fingerprint:
    /// restart it without old fragments and never remove the selected file.
    func relinkJob(_ id: UUID, to folder: URL) async {
        guard let idx = jobs.firstIndex(where: { $0.id == id }),
              jobs[idx].status == .paused, jobs[idx].pauseReason == .needsReauthorization else { return }
        let job = jobs[idx]
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let name = URL(fileURLWithPath: job.sourceFilePath).lastPathComponent
        let candidate = folder.appendingPathComponent(name)
        let identity = await Self.readSource(candidate).identity
        guard !Task.isCancelled, let idx = jobs.firstIndex(where: { $0 == job }) else { return }
        guard let current = identity,
              let bookmark = try? folder.bookmarkData(options: Self.bookmarkCreationOptions,
                                                       includingResourceValuesForKeys: nil, relativeTo: nil) else {
            jobs[idx].errorMessage = L10n.t("export.error.source_unavailable")
            return
        }
        if let identity = job.sourceIdentity, identity.contentSampleHash != nil {
            guard identity.sameSamples(as: current) else {
                jobs[idx].errorMessage = L10n.t("export.error.source_identity_mismatch")
                return
            }
        }
        if job.sourceIdentity?.matches(current) != true {
            // Different file or legacy metadata: never apply old media to the selected copy.
            cleanupJobDirectory(id)
            jobs[idx].deleteOriginalAfterExport = false
            jobs[idx].completedChunkIndices = []
            jobs[idx].chunkModes = nil
            jobs[idx].checkpoints = nil
            jobs[idx].preferCheckpoints = nil
            jobs[idx].forceReencode = nil
            jobs[idx].mixedExportRevision = nil
            jobs[idx].mixedFallback = nil
            jobs[idx].encodingMode = .pending
            jobs[idx].usedPassthrough = nil
            jobs[idx].renderedFile = nil
            jobs[idx].progress = 0
            jobs[idx].deliveryState = .pending
            jobs[idx].cacheDirPath = nil
        }
        if job.isToFolder, let path = job.destinationFolderPath,
           URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL ==
             URL(fileURLWithPath: job.sourceFilePath).deletingLastPathComponent().standardizedFileURL {
            jobs[idx].destinationFolderBookmark = bookmark
            jobs[idx].destinationFolderPath = folder.path
        }
        jobs[idx].sourceFolderBookmark = bookmark
        jobs[idx].sourceRelativeFileName = name
        jobs[idx].sourceFilePath = candidate.path
        jobs[idx].sourceIdentity = current
        resumeJob(id)
    }

    func pauseJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].deliveryState != .delivering,
              jobs[idx].status == .running || jobs[idx].status == .queued else { return }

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
            workerTask?.cancel()
            #if os(iOS)
            continuedTask.finish(for: activeRunToken, success: false)
            #endif
        }
        syncRuntimeState()
    }

    func resumeJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].status == .paused || jobs[idx].status == .failed,
              jobs[idx].deliveryState != .delivering else { return }
        guard jobs[idx].sourceIdentity?.contentSampleHash != nil else {
            jobs[idx].status = .paused
            jobs[idx].pauseReason = .needsReauthorization
            jobs[idx].errorMessage = L10n.t("export.error.legacy_source")
            saveManifest()
            return
        }

        userPausedJobIDs.remove(id)
        cancelledJobIDs.remove(id)
        retriedInterruptions.remove(id)
        jobs[idx] = restoringProgress(of: jobs[idx])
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
        guard let job = jobs.first(where: { $0.id == id }),
              !(job.status == .running && job.deliveryState == .delivering) else { return }
        if activeJobID == id { cancelledJobIDs.insert(id) }
        retriedInterruptions.remove(id)
        userPausedJobIDs.remove(id)
        if activeJobID == id {
            activeSessionBox?.cancel()
            workerTask?.cancel()
            #if os(iOS)
            continuedTask.finish(for: activeRunToken, success: false)
            #endif
        }
        jobs.removeAll { $0.id == id }
        if activeJobID != id { cleanupJobDirectory(id) }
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
        // A new background cycle can cause another late media interruption.
        // Keep the one-retry limit for repeated errors within the same cycle.
        if let activeJobID { retriedInterruptions.remove(activeJobID) }
        isPausingForBackground = false
        syncRuntimeState()
        guard hasRunningJob else { return }
        // 切后台不再立刻暴力取消：若持有 iOS 26 持续后台任务则继续运行，否则申请系统保活窗口安全落检查点
        if !continuedTask.isActive {
            beginBackgroundTaskIfNeeded()
        }
    }

    private func handleDidBecomeActive() {
        isPausingForBackground = false
        endBackgroundTaskIfNeeded()
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        store?.ensureFolderAccess()
        if store != nil {
            resumeBackgroundPausedJobs()
        }
        syncRuntimeState()
    }

    private func beginContinuedTaskIfAvailable(for job: ExportJob, runToken: UInt64) {
        guard isAppActive else { return }
        let id = job.id
        continuedTask.begin(job, token: runToken, onLaunch: { [weak self] in
            guard let self, self.isCurrentRun(jobID: id, runToken: runToken),
                  let current = self.jobs.first(where: { $0.id == id }) else {
                self?.continuedTask.finish(for: runToken, success: false)
                return
            }
            self.continuedTask.update(for: runToken, title: current.title,
                                      subtitle: current.stageDetail ?? L10n.t("export.status.running"),
                                      progress: current.progress)
            self.endBackgroundTaskIfNeeded()
        }, onExpiration: { [weak self] in
            guard let self, self.activeRunToken == runToken, self.isAppInBackground else { return }
            self.handleBackgroundTaskExpiring()
        })
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        let token = activeRunToken
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "SpeedCutBackgroundExport") { [weak self] in
            Task { @MainActor in
                guard let self, self.activeRunToken == token, self.backgroundTaskID != .invalid,
                      self.isAppInBackground, !self.continuedTask.isActive else { return }
                self.handleBackgroundTaskExpiring()
            }
        }
    }

    private func handleBackgroundTaskExpiring() {
        defer { endBackgroundTaskIfNeeded() }
        isPausingForBackground = true
        // 系统即将挂起：仅暂停当前进行中的执行代次，保留所有已完成分片/批次，回到前台自动续导
        if let activeID = activeJobID,
           let idx = jobs.firstIndex(where: { $0.id == activeID }),
           jobs[idx].status == .running, jobs[idx].deliveryState != .delivering {
            let now = Date()
            jobs[idx].finishActiveExportRun(at: now)
            jobs[idx].status = .paused
            jobs[idx].pauseReason = .background
            jobs[idx].stageDetail = nil
            jobs[idx].updatedAt = now
            saveManifest()
            activeSessionBox?.cancel(forBackground: true)
            workerTask?.cancel()
        }
        syncRuntimeState()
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

    // 只有已获准的持续后台任务可跨越检查点。短保活窗口只用于收尾。
    private var shouldSuspendExport: Bool {
        #if os(iOS)
        return isPausingForBackground || (isAppInBackground && !continuedTask.isActive)
        #else
        return false
        #endif
    }

    func resumeBackgroundPausedJobs() {
        var changed = false
        for idx in jobs.indices {
            if jobs[idx].status == .paused && jobs[idx].pauseReason == .background {
                jobs[idx] = restoringProgress(of: jobs[idx])
                jobs[idx].activeRunStartedAt = nil
                jobs[idx].status = .queued
                jobs[idx].pauseReason = nil
                jobs[idx].updatedAt = Date()
                changed = true
            }
        }
        if changed { saveManifest() }
        scheduleNextIfNeeded()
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
                    #if os(iOS)
                    self.endBackgroundTaskIfNeeded()
                    #endif
                    if self.cancelledJobIDs.remove(jobID) != nil { self.cleanupJobDirectory(jobID) }
                    self.scheduleNextIfNeeded()
                }
            }
        }
    }

    private func isCurrentRun(jobID: UUID, runToken: UInt64) -> Bool {
        // Cancellation invalidates this run immediately, before the next worker is scheduled.
        activeJobID == jobID && activeRunToken == runToken && activeSessionBox?.isCancelled == false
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
                || shouldSuspendExport {
                return .interrupted
            }

            let resolved = resolveJobSource(for: snapshot)
            if resolved.permissionDenied {
                lastPermissionDenied = true
                continue
            }

            let candidate = resolved.url
            // File providers can report readable before bytes are available. Read the
            // samples off the main thread and retry transient failures under coordination.
            let coordOutcome = await Self.readSource(candidate)

            guard isCurrentRun(jobID: snapshot.id, runToken: runToken), !shouldSuspendExport else {
                resolved.scopedFolder?.stop()
                return .interrupted
            }
            if let current = coordOutcome.identity {
                guard snapshot.acceptsSource(current) else {
                    resolved.scopedFolder?.stop()
                    return .identityMismatch
                }
                return .ready(url: coordOutcome.url, scopedFolder: resolved.scopedFolder)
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
        return lastSawMissing ? .missing : .permissionDenied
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
        return (.photos, nil, true)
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

    private func runMultiTrackJob(
        jobID: UUID,
        runToken: UInt64,
        timeline: MultiTrackTimeline,
        sessionBox: ActiveExportSessionBox
    ) async {
        guard let startIdx = jobs.firstIndex(where: { $0.id == jobID }),
              isCurrentRun(jobID: jobID, runToken: runToken) else { return }

        let startNow = Date()
        jobs[startIdx].status = .running
        jobs[startIdx].pauseReason = nil
        jobs[startIdx].errorMessage = nil
        jobs[startIdx].encodingMode = .reencode
        jobs[startIdx].usedPassthrough = false
        jobs[startIdx].stageDetail = L10n.t("multitrack.export.composing")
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
            continuedTask.finish(for: runToken, success: didCompleteSuccessfully)
            #endif
            syncRuntimeState()
        }

        let snapshot = jobs[startIdx]
        let jobDir = directoryForJob(jobID)
        try? fileManager.createDirectory(at: jobDir, withIntermediateDirectories: true)
        let stitchedURL = jobDir.appendingPathComponent("multitrack_output.mp4")
        try? fileManager.removeItem(at: stitchedURL)

        var built: BuiltMultiTrackComposition?
        defer { built?.stopScopedAccess() }

        do {
            let result = try await MultiTrackCompositionEngine.build(timeline: timeline, forExport: true)
            built = result
            guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
            if cancelledJobIDs.contains(jobID) { return }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, runToken: runToken, reason: .user)
                return
            }

            guard let session = AVAssetExportSession(
                asset: result.composition,
                presetName: AVAssetExportPresetHighestQuality
            ) else {
                markFailed(jobID: jobID, runToken: runToken, message: L10n.t("error.export_session"))
                return
            }
            session.videoComposition = result.videoComposition
            session.audioMix = result.audioMix
            session.outputURL = stitchedURL
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = false
            sessionBox.set(session)

            let progressTask = Task { [weak self] in
                while !Task.isCancelled {
                    let p = Double(session.progress)
                    await MainActor.run { [weak self] in
                        self?.updateJob(jobID, runToken: runToken) { job in
                            guard job.status == .running else { return }
                            job.progress = min(0.96, max(0.02, p * 0.96))
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }

            await session.export()
            progressTask.cancel()
            sessionBox.set(nil)

            guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
            switch session.status {
            case .completed:
                break
            case .cancelled:
                throw MediaEngineError.exportCancelled
            default:
                let msg = session.error?.localizedDescription ?? L10n.t("error.unknown")
                throw MediaEngineError.exportFailed(msg)
            }

            let resolvedDest = resolveJobDestination(for: snapshot)
            defer { resolvedDest.scopedFolder?.stop() }
            if resolvedDest.permissionDenied {
                markPaused(jobID: jobID, runToken: runToken, reason: .needsReauthorization,
                           message: L10n.t("export.error.permission_denied"))
                return
            }

            let deliveredURL = try await MediaEngine.deliverExportedFile(
                stitchedURL: stitchedURL,
                baseFileName: snapshot.baseFileName,
                destination: resolvedDest.destination
            )
            let deliveredSize = (try? fileManager.attributesOfItem(atPath: deliveredURL.path)[.size] as? NSNumber)?.int64Value
            let finishedAt = Date()
            updateJob(jobID, runToken: runToken) { job in
                job.finishActiveExportRun(at: finishedAt)
                job.status = .completed
                job.pauseReason = nil
                job.deliveryState = .delivered
                job.progress = 1.0
                job.completedChunkIndices = job.chunks.map(\.index)
                job.outputFileName = deliveredURL.lastPathComponent
                job.deliveredOutputPath = snapshot.isToFolder ? deliveredURL.path : nil
                job.deliveredOutputFileSize = deliveredSize
                job.stageDetail = nil
                job.errorMessage = nil
                job.updatedAt = finishedAt
            }
            didCompleteSuccessfully = true
            saveManifest()
            cleanupJobDirectory(jobID)
            if snapshot.isToFolder {
                await store?.refreshFolder()
            }
            #if os(macOS)
            if snapshot.isToFolder && AuvCompressorBridge.isAutoCompressEnabled {
                AuvCompressorBridge.sendToAuvCompressor(fileURL: deliveredURL)
            }
            #endif
            PlatformHaptics().notifySuccess()
        } catch {
            try? fileManager.removeItem(at: stitchedURL)
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) {
                return
            }
            markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
        }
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

        if let mtTimeline = jobs[startIdx].multiTrackTimeline {
            await runMultiTrackJob(jobID: jobID, runToken: runToken, timeline: mtTimeline, sessionBox: sessionBox)
            return
        }

        guard jobs[startIdx].sourceIdentity?.contentSampleHash != nil else {
            markPaused(jobID: jobID, runToken: runToken, reason: .needsReauthorization,
                       message: L10n.t("export.error.legacy_source"))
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
            continuedTask.finish(for: runToken, success: didCompleteSuccessfully)
            #endif
            syncRuntimeState()
        }

        let jobDir = directoryForJob(jobID)
        try? fileManager.createDirectory(at: jobDir, withIntermediateDirectories: true)

        let snapshot = jobs[startIdx]
        let accessResult = await waitForAccessibleSource(for: snapshot, runToken: runToken)
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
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
        case .permissionDenied, .missing:
            if isAppInBackground || shouldSuspendExport {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
            } else {
                let message: String
                if case .permissionDenied = accessResult {
                    message = L10n.t("export.error.permission_denied")
                } else {
                    message = L10n.t("export.error.source_unavailable")
                }
                markPaused(jobID: jobID, runToken: runToken, reason: .needsReauthorization, message: message)
            }
            return
        }
        defer { sourceScopedHandle?.stop() }

        let keptClips = exportClips(for: snapshot)
        let sourceAsset = await AVURLAsset.editingAsset(for: sourceURL)
        defer { withExtendedLifetime(sourceAsset) {} }
        let supportsEditing = await sourceAsset.supportsEditing
        let needsDecoder = !supportsEditing
        if snapshot.completedChunkIndices.isEmpty, snapshot.renderedFile == nil {
            let duration = (try? await sourceAsset.load(.duration))?.seconds ?? 0
            let kept = keptClips.reduce(0.0) { $0 + $1.duration }
            let fraction = duration.isFinite && duration > 0 ? min(1, kept / duration) : 0
            let estimate = Int64(exactly: ceil(Double(snapshot.sourceIdentity?.fileSize ?? 0) * fraction)) ?? 0
            guard MediaDiskSpace.permits(estimate, in: jobDir) else {
                markFailed(jobID: jobID, runToken: runToken, message: L10n.t("export.error.disk_space"))
                return
            }
        }
        let timeline: ExportTimeline
        do {
            if needsDecoder {
                let hasAudio = await Task.detached(priority: .utility) {
                    VideoDecoder(sourceURL)?.info.hasAudio ?? false
                }.value
                timeline = .full(duration: keptClips.reduce(0) { $0 + $1.duration }, video: true, audio: hasAudio)
            } else {
                timeline = try await .native(asset: sourceAsset, clips: keptClips)
            }
        } catch {
            if !handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) {
                markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
            }
            return
        }
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }

        var needsEdges = false
        if supportsEditing, snapshot.forceReencode != true || snapshot.shouldRetryMixedExport,
           let track = try? await sourceAsset.loadTracks(withMediaType: .video).first {
            needsEdges = !(await ExportTimeline.canCopyVideo(source: sourceURL, track: track, ranges: keptClips.map {
                ExportTimeline.range(start: $0.srcStart, duration: $0.duration)
            }))
        }

        while isCurrentRun(jobID: jobID, runToken: runToken),
              let plan = jobs.first(where: { $0.id == jobID }), plan.status == .running {
            let checkpoints = validCheckpoints(for: plan)
            let retryMixed = needsEdges && plan.shouldRetryMixedExport
            // Older builds set preferCheckpoints before the fast attempt even started.
            // Only actual, verified chunks are a reason to skip a fresh fast attempt.
            let firstAttempt = plan.forceReencode != true && checkpoints.isEmpty
            let rendered: URL
            let mode: ExportEncodingMode
            let cachedRender = renderedURL(for: plan)
            if let cached = cachedRender {
                rendered = cached
                mode = plan.resolvedEncodingMode
            } else if supportsEditing, firstAttempt || retryMixed,
                      let direct = await tryDirectExport(plan, sourceURL: sourceURL, keptClips: keptClips,
                                                         mixedAsset: needsEdges ? sourceAsset : nil,
                                                         runToken: runToken, sessionBox: sessionBox) {
                rendered = direct
                mode = needsEdges ? .mixed : .passthrough
            } else {
                // An unsupported mixed composition can still contain independently copyable chunks.
                guard isCurrentRun(jobID: jobID, runToken: runToken),
                      jobs.first(where: { $0.id == jobID })?.status == .running,
                      let result = await renderCheckpoints(plan, sourceURL: sourceURL, sourceAsset: sourceAsset,
                                                           needsDecoder: needsDecoder, validated: checkpoints,
                                                           runToken: runToken, sessionBox: sessionBox) else { return }
                (rendered, mode) = result
            }
            guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
            updateJob(jobID, runToken: runToken) { job in
                job.renderedFile = ExportFileStamp(rendered)
                job.encodingMode = mode
                job.stageDetail = L10n.t("export.stage.verifying")
                job.progress = 0.96
                if mode != .pending { job.usedPassthrough = mode == .passthrough }
            }
            saveManifest()
            if userPausedJobIDs.contains(jobID) || shouldSuspendExport {
                markPaused(jobID: jobID, runToken: runToken, reason: userPausedJobIDs.contains(jobID) ? .user : .background)
                return
            }

            let timing: ExportSplitTiming?
            do {
                timing = try await ExportTimeline.verifyOutput(session: sessionBox, timeout: verificationTimeout) { didCheck in
                    try await timeline.validate(rendered)
                    didCheck()
                    try Task.checkCancellation()
                    try await timeline.validatePictures(rendered,
                        comparing: supportsEditing ? sourceAsset : nil,
                        decodedSource: plan.deleteOriginalAfterExport && needsDecoder ? sourceURL : nil,
                        clips: keptClips, session: sessionBox, didCheck: didCheck)
                    try Task.checkCancellation()
                    return plan.isToFolder ? await ExportSplitTiming.read(rendered) : nil
                }
            } catch {
                if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) { return }
                let timedOut = error is ExportTimeline.VerificationTimeout
                let timeoutMessage = L10n.t("export.error.verification_timeout")
                // Give new output one read-only retry before rebuilding it.
                if timedOut && cachedRender == nil {
                    markFailed(jobID: jobID, runToken: runToken, message: timeoutMessage)
                    return
                }
                let current = jobs.first { $0.id == jobID }
                let shared = await current?.singleCheckpointMatches(rendered) ?? false
                if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) { return }
                try? fileManager.removeItem(at: rendered)
                if timedOut {
                    // A slow reader is not evidence that passthrough is unsafe.
                    updateJob(jobID, runToken: runToken) { job in
                        job.renderedFile = nil
                        job.deliveryState = .pending
                        job.progress = 0
                        if shared {
                            job.completedChunkIndices = []
                            job.checkpoints = nil
                            job.chunkModes = nil
                            job.cacheDirPath = nil
                        }
                    }
                    markFailed(jobID: jobID, runToken: runToken, message: timeoutMessage)
                    return
                }
                if mode == .mixed {
                    updateJob(jobID, runToken: runToken) { $0.mixedFallback = "verification" }
                }
                let rejectedRetry = retryMixed && mode == .mixed
                let keepChunks = !shared && (rejectedRetry || mode == .reencode)
                guard resetForEncoding(jobID, runToken: runToken, keepCheckpoints: keepChunks) else { return }
                if rejectedRetry || (plan.forceReencode != true && mode != .reencode) { continue }
                markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
                return
            }
            guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
            updateJob(jobID, runToken: runToken) { job in
                job.deliveryState = .verified
                if mode == .mixed { job.forceReencode = nil }
                job.progress = 0.97
                job.stageDetail = L10n.t("export.stage.delivering")
                job.updatedAt = Date()
            }
            saveManifest()
            await deliver(plan, sourceURL: sourceURL, rendered: rendered, mode: mode,
                          clips: keptClips, timing: timing, runToken: runToken)
            didCompleteSuccessfully = jobs.first(where: { $0.id == jobID })?.status == .completed
            return
        }
    }

    private func resetForEncoding(_ id: UUID, runToken: UInt64, keepCheckpoints: Bool = false) -> Bool {
        guard isCurrentRun(jobID: id, runToken: runToken) else { return false }
        updateJob(id, runToken: runToken) { job in
            job.forceReencode = true
            job.preferCheckpoints = true
            job.mixedExportRevision = ExportJob.currentMixedRevision
            job.renderedFile = nil
            if !keepCheckpoints {
                job.checkpoints = nil
                job.completedChunkIndices = []
                job.chunkModes = nil
            }
            job.encodingMode = .pending
            job.usedPassthrough = nil
            job.deliveryState = .pending
            // A rejected finished file no longer represents completed work.
            if job.progress >= 0.96 { job.progress = 0 }
        }
        guard saveManifest() else {
            markFailed(jobID: id, runToken: runToken, message: L10n.t("export.error.save_manifest"))
            return false
        }
        if !keepCheckpoints { cleanupJobDirectory(id) }
        return true
    }

    private func tryDirectExport(_ snapshot: ExportJob, sourceURL: URL, keptClips: [ClipSegment],
                                 mixedAsset: AVURLAsset?, runToken: UInt64, sessionBox: ActiveExportSessionBox) async -> URL? {
        let jobID = snapshot.id
        let jobDir = directoryForJob(jobID)
        let mixed = mixedAsset != nil
        let directStage = L10n.t(mixed ? "export.stage.edges" : "export.stage.direct_passthrough")
        let muxStage = L10n.t("export.stage.mux")
        updateJob(jobID, runToken: runToken) { job in
            job.stageDetail = directStage
            job.progress = 0
            job.mixedFallback = nil
            job.encodingMode = .pending
        }
        saveManifest()
        // Pausing during the attempt must not consume a legacy job's one retry.
        defer {
            if mixed, isCurrentRun(jobID: jobID, runToken: runToken),
               jobs.first(where: { $0.id == jobID })?.status == .running {
                updateJob(jobID, runToken: runToken) { $0.mixedExportRevision = ExportJob.currentMixedRevision }
            }
        }
        do {
            let progress: @Sendable (Double) -> Void = { [weak self] prog in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                    let mapped = min(0.95, max(0.0, prog * 0.95))
                    guard let job = self.jobs.first(where: { $0.id == jobID }), job.status == .running,
                          job.stageDetail == directStage || job.stageDetail == muxStage, mapped >= job.progress else { return }
                    let stage = mixed && prog >= 0.5 ? muxStage : directStage
                    self.updateJob(jobID, runToken: runToken) { job in
                        job.stageDetail = stage
                        job.progress = mapped
                    }
                }
            }
            if let mixedAsset {
                let output = try await MediaEngine.exportMixed(sourceURL: sourceURL, asset: mixedAsset, clips: keptClips,
                    outputDir: jobDir, sessionBox: sessionBox, resumeSource: snapshot.sourceIdentity, progressHandler: progress)
                if output == nil {
                    updateJob(jobID, runToken: runToken) { $0.mixedFallback = "composition" }
                }
                return output
            }
            return try await MediaEngine.exportDirectPassthrough(sourceURL: sourceURL, keptClips: keptClips,
                outputDir: jobDir, sessionBox: sessionBox, progressHandler: progress)
        } catch {
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) { return nil }
            if mixed {
                let reason = (error as? MediaEngine.MixedFailure)?.rawValue
                    ?? "\((error as NSError).domain) \((error as NSError).code)"
                updateJob(jobID, runToken: runToken) { $0.mixedFallback = reason }
            }
        }
        return nil
    }

    private func renderCheckpoints(_ snapshot: ExportJob, sourceURL: URL, sourceAsset: AVURLAsset,
                                   needsDecoder: Bool, validated: [Int: ExportCheckpoint],
                                   runToken: UInt64, sessionBox: ActiveExportSessionBox) async -> (URL, ExportEncodingMode)? {
        let jobID = snapshot.id
        let jobDir = directoryForJob(jobID)
        let stitchedURL = jobDir.appendingPathComponent("stitched.mp4")
        var checkpoints = validated
        var completedSet = Set(checkpoints.keys)
        var modes = (snapshot.chunkModes ?? [:]).filter { completedSet.contains($0.key) }

        if needsDecoder, snapshot.forceReencode != true, snapshot.sourceIdentity?.hasFileIdentity == true, let cachePath = snapshot.cacheDirPath {
            let cacheURL = URL(fileURLWithPath: cachePath)
            let reused = await Task.detached(priority: .utility) {
                let stamp = PreExportCache.sourceStamp(for: sourceURL)
                var found = [Int: ExportCheckpoint]()
                for chunk in snapshot.chunks where validated[chunk.index] == nil {
                    if sessionBox.isCancelled { break }
                    let dst = jobDir.appendingPathComponent("chunk_\(chunk.index).mp4")
                    found[chunk.index] = PreExportCache.reuseCachedChunk(in: cacheURL, stamp: stamp, chunk: chunk, to: dst)
                }
                return found
            }.value
            guard isCurrentRun(jobID: jobID, runToken: runToken) else { return nil }
            for (index, item) in reused {
                checkpoints[index] = item
                completedSet.insert(index)
                modes[index] = .reencode
            }
        }

        let chunkWeight = Self.chunkWeight(for: snapshot)
        let completedProgress = Self.computeProgress(chunks: snapshot.chunks, completed: completedSet,
                                                     activeChunkIndex: nil, activeChunkProgress: 0,
                                                     chunkWeight: chunkWeight)
        let prior = jobs.first { $0.id == jobID }?.progress ?? 0
        let progress = ExportRenderProgress(completed: completedProgress, displayed: prior)
        updateJob(jobID, runToken: runToken) { job in
            job.completedChunkIndices = completedSet.sorted()
            job.chunkModes = modes
            job.checkpoints = checkpoints
            job.encodingMode = .pending
            job.stageDetail = nil
            job.progress = progress.map(completedProgress)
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
                return nil
            }
            if userPausedJobIDs.contains(jobID) {
                markPaused(jobID: jobID, runToken: runToken, reason: .user)
                return nil
            }
            if shouldSuspendExport {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                return nil
            }

            let stageKey = snapshot.forceReencode == true ? "export.stage.reencode_chunk" : "export.stage.chunk"
            let stageText = L10n.f(stageKey, completedSet.count + 1, totalChunks)
            updateJob(jobID, runToken: runToken) { job in
                job.stageDetail = stageText
            }

            let finishedBeforeChunk = completedSet
            let outChunkURL = chunkURL(jobID: jobID, chunkIndex: chunk.index)
            do {
                let chunkResult = try await MediaEngine.exportSingleChunk(
                    sourceURL: sourceURL,
                    chunk: chunk,
                    outputURL: outChunkURL,
                    sessionBox: sessionBox,
                    needsDecoder: needsDecoder,
                    forceReencode: snapshot.forceReencode == true,
                    preloadedVideoTrack: preloadedVideoTrack,
                    preloadedAudioTrack: preloadedAudioTrack,
                    preferredTransform: preferredTransform
                ) { [weak self] chunkProg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                        let mapped = progress.map(Self.computeProgress(
                            chunks: snapshot.chunks,
                            completed: finishedBeforeChunk,
                            activeChunkIndex: chunk.index,
                            activeChunkProgress: chunkProg,
                            chunkWeight: chunkWeight
                        ))
                        self.updateJob(jobID, runToken: runToken) { job in
                            guard job.status == .running, mapped >= job.progress else { return }
                            job.progress = mapped
                        }
                    }
                }

                guard isCurrentRun(jobID: jobID, runToken: runToken) else { return nil }
                guard let receipt = ExportCheckpoint(chunk, at: chunkResult.outputURL) else {
                    throw MediaEngineError.exportFailed(L10n.t("export.error.missing_chunk"))
                }
                checkpoints[chunk.index] = receipt
                modes[chunk.index] = chunkResult.usedPassthrough ? .passthrough : .reencode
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
                    job.chunkModes = modes
                    job.checkpoints = checkpoints
                    job.progress = progress.map(doneProgress)
                    job.updatedAt = Date()
                }
                saveManifest()
            } catch {
                if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) {
                    return nil
                }
                markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
                return nil
            }
        }

        // 阶段 2：严格核对分片齐全并分层归并拼接（按权重分配进度，确定性批次缓存可断点复用）
        if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) { return nil }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return nil
        }
        if shouldSuspendExport {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return nil
        }

        let resolvedChunkURLs = snapshot.chunks.compactMap {
            checkpoints[$0.index]?.verifiedURL(for: $0, in: jobDir)
        }
        guard resolvedChunkURLs.count == snapshot.chunks.count else {
            markFailed(jobID: jobID, runToken: runToken, message: L10n.t("export.error.missing_chunk"))
            return nil
        }
        let batchPrefix = "stitch_v2_\(Self.planFingerprint(for: snapshot))"
        do {
            let stitchResult = try await MediaEngine.stitchChunks(
                chunkURLs: resolvedChunkURLs,
                outputURL: stitchedURL,
                sessionBox: sessionBox,
                decodedSource: needsDecoder,
                batchCachePrefix: batchPrefix,
                plannedDurations: snapshot.chunks.map { ExportTimeline.range(start: $0.srcStart, duration: $0.duration).duration },
                stageProgressHandler: { [weak self] batchIdx, totalBatches, stitchProg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentRun(jobID: jobID, runToken: runToken) else { return }
                        let mapped = progress.map(chunkWeight + (0.96 - chunkWeight) * min(1.0, max(0.0, stitchProg)))
                        let stageText = L10n.f("export.stage.stitch", batchIdx, totalBatches)
                        self.updateJob(jobID, runToken: runToken) { job in
                            guard job.status == .running, job.encodingMode == .pending,
                                  mapped >= job.progress else { return }
                            job.progress = mapped
                            job.stageDetail = stageText
                        }
                    }
                },
                progressHandler: { _ in }
            )
            var finalEncodingMode: ExportEncodingMode = .pending
            // A passthrough join copies already encoded media. It cannot
            // turn an all-reencoded set of chunks into mixed encoding.
            let known = Set(modes.values)
            if !stitchResult.usedPassthrough {
                finalEncodingMode = .reencode
            } else if known.contains(.reencode) && known.contains(.passthrough) {
                finalEncodingMode = .mixed
            } else if modes.count == snapshot.chunks.count && known.count == 1 {
                finalEncodingMode = known.first ?? .pending
            }
            return (stitchResult.outputURL, finalEncodingMode)
        } catch {
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) {
                return nil
            }
            markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
            return nil
        }
    }

    private func deliver(_ snapshot: ExportJob, sourceURL: URL, rendered deliveredSourceURL: URL,
                         mode finalEncodingMode: ExportEncodingMode, clips: [ClipSegment],
                         timing: ExportSplitTiming?, runToken: UInt64) async {
        let jobID = snapshot.id
        // 阶段 4：交付前再次检查身份与状态，后台执行权限到期或原片变更时禁止替换文件
        if !isCurrentRun(jobID: jobID, runToken: runToken) || cancelledJobIDs.contains(jobID) { return }
        if userPausedJobIDs.contains(jobID) {
            markPaused(jobID: jobID, runToken: runToken, reason: .user)
            return
        }
        if shouldSuspendExport {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return
        }

        let unchanged = await Task.detached(priority: .utility) {
            guard let current = ExportSourceIdentity.capture(for: sourceURL) else { return false }
            return snapshot.acceptsSource(current)
        }.value
        guard isCurrentRun(jobID: jobID, runToken: runToken) else { return }
        guard let identity = snapshot.sourceIdentity, unchanged else {
            if isAppInBackground {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                return
            }
            markPaused(
                jobID: jobID,
                runToken: runToken,
                reason: .needsReauthorization,
                message: L10n.t("export.error.source_identity_mismatch")
            )
            return
        }

        if shouldSuspendExport {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return
        }
        let destResolution = resolveJobDestination(for: snapshot)
        if destResolution.permissionDenied {
            if isAppInBackground {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                return
            }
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
        let original = snapshot.deleteOriginalAfterExport
            ? store?.originalForExport(sourceURL: sourceURL, projectID: projectID) : nil
        let replacingOriginal: URL?
        if original != nil, case .originalFolder(let folder) = destination,
           sourceURL.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL,
           sourceURL.pathExtension.lowercased() == deliveredSourceURL.pathExtension.lowercased() {
            replacingOriginal = sourceURL
        } else {
            replacingOriginal = nil
        }

        let deliverStage = L10n.t("export.stage.delivering")
        let useOriginalTime = UserDefaults.standard.bool(forKey: PreferenceKey.jsonTimeBasedOnOriginal.rawValue)
        let parentSplitDoc = (isToFolder && useOriginalTime) ? MediaEngine.splitDocument(for: sourceURL) : nil
        updateJob(jobID, runToken: runToken) { job in
            job.deliveryState = .delivering
            job.stageDetail = deliverStage
            job.progress = max(job.progress, 0.98)
            job.updatedAt = Date()
        }
        guard saveManifest() else {
            updateJob(jobID, runToken: runToken) { $0.deliveryState = .verified }
            markFailed(jobID: jobID, runToken: runToken, message: L10n.t("export.error.save_manifest"))
            return
        }

        do {
            let deliveredURL = try await MediaEngine.deliverExportedFile(
                stitchedURL: deliveredSourceURL,
                baseFileName: snapshot.baseFileName,
                destination: destination,
                replacingOriginalURL: replacingOriginal,
                backupOriginal: { [weak self] in
                    await self?.store?.backupOriginalToTrash(sourceURL: sourceURL, projectID: projectID, expected: identity)
                },
                commitOriginalBackup: { [weak self] in
                    if let original { self?.store?.commitTrashedOriginal(original, sourceURL: sourceURL) }
                },
                abortOriginalBackup: { [weak self] backupURL in
                    // Preserve the backup if the provider lost or replaced the original.
                    await self?.store?.abortTrashedOriginalBackup(backupURL, projectID: projectID,
                                                                    sourceURL: sourceURL, expected: identity)
                },
                expectedOriginal: identity
            )

            var movedOriginal = replacingOriginal != nil
            if original != nil && !movedOriginal {
                movedOriginal = await store?.moveToTrash(sourceURL: sourceURL, projectID: projectID, expected: identity) == true
            }
            let keptOriginal = snapshot.deleteOriginalAfterExport && !movedOriginal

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
                job.completedChunkIndices = job.chunks.map(\.index)
                job.progress = 1.0
                job.stageDetail = nil
                job.outputFileName = deliveredURL.lastPathComponent
                job.errorMessage = keptOriginal ? L10n.t("export.warning.original_kept") : nil
                job.updatedAt = finishedAt
                if finalEncodingMode != .pending {
                    job.encodingMode = finalEncodingMode
                }
            }
            let receiptSaved = saveManifest()
            retriedInterruptions.remove(jobID)
            store?.updateExportSnapshotOutput(
                projectID: projectID,
                snapshotID: jobID,
                outputFileName: deliveredURL.lastPathComponent
            )

            if isToFolder {
                MediaEngine.writeSplitPointsJSON(
                    forExportedVideoURL: deliveredURL,
                    sourceFileName: sourceURL.lastPathComponent,
                    title: snapshot.title,
                    keptClips: clips,
                    timing: timing,
                    chunks: snapshot.chunks,
                    exportedAt: finishedAt,
                    overwrite: true,
                    sourceDuration: snapshot.sourceDuration,
                    parentDocument: parentSplitDoc,
                    useOriginalTime: useOriginalTime
                )
                if store?.selectedFolderURL?.standardizedFileURL == deliveredURL.deletingLastPathComponent().standardizedFileURL {
                    await store?.refreshFolder(markCompletedFileName: movedOriginal ? deliveredURL.lastPathComponent : nil)
                }
            }

            if receiptSaved { cleanupJobDirectory(jobID) }
            if let cachePath = snapshot.cacheDirPath {
                PreExportCache.clear(cacheDir: URL(fileURLWithPath: cachePath))
            }
            #if os(macOS)
            if isToFolder && AuvCompressorBridge.isAutoCompressEnabled {
                AuvCompressorBridge.sendToAuvCompressor(fileURL: deliveredURL)
            }
            #endif
            PlatformHaptics().notifySuccess()
        } catch {
            updateJob(jobID, runToken: runToken) { $0.deliveryState = .verified }
            if handleInterruptionOrPause(jobID: jobID, runToken: runToken, error: error) {
                return
            }
            markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
        }
    }

    /// 识别用户取消、用户暂停、或 iOS 后台挂起/硬件编码中断（校验执行代次，绝不让旧回调覆盖新恢复意图）
    private func handleInterruptionOrPause(
        jobID: UUID,
        runToken: UInt64,
        error: Error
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
        if shouldSuspendExport || isAppInBackground || !isAppActive {
            markPaused(jobID: jobID, runToken: runToken, reason: .background)
            return true
        }
        if isPermissionError(error as NSError) || isMissingFileError(error as NSError) {
            markPaused(jobID: jobID, runToken: runToken, reason: .needsReauthorization,
                       message: L10n.t(isPermissionError(error as NSError) ? "export.error.permission_denied" : "export.error.source_unavailable"))
            return true
        }
        let cancelled: Bool
        if case MediaEngineError.exportCancelled = error { cancelled = true } else { cancelled = false }
        if cancelled || MediaEngine.isMediaInterruptionError(error) {
            // An interruption can arrive after didBecomeActive. Retry once, never wait
            // for an activation notification that already fired, or loop on a bad file.
            if retriedInterruptions.insert(jobID).inserted {
                markPaused(jobID: jobID, runToken: runToken, reason: .background)
                resumeBackgroundPausedJobs()
            } else {
                markFailed(jobID: jobID, runToken: runToken, message: error.localizedDescription)
            }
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
        #if os(iOS)
        // Publish the accepted job state, including verification and delivery.
        // A stale renderer callback must not restore its own stage on iOS.
        if let runToken, jobs[idx].status == .running, let stage = jobs[idx].stageDetail {
            continuedTask.update(for: runToken, title: jobs[idx].title, subtitle: stage, progress: jobs[idx].progress)
        }
        #endif
    }

    // MARK: - 磁盘持久化与进度计算

    private static func computeProgress(
        chunks: [ExportChunk],
        completed: Set<Int>,
        activeChunkIndex: Int?,
        activeChunkProgress: Double,
        chunkWeight: Double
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

    private func validCheckpoints(for job: ExportJob) -> [Int: ExportCheckpoint] {
        guard job.sourceIdentity?.hasFileIdentity == true, let checkpoints = job.checkpoints else { return [:] }
        let completed = Set(job.completedChunkIndices)
        let directory = directoryForJob(job.id)
        var valid = [Int: ExportCheckpoint]()
        for chunk in job.chunks where completed.contains(chunk.index) {
            if job.forceReencode == true && job.chunkModes?[chunk.index] != .reencode { continue }
            if let item = checkpoints[chunk.index], item.verifiedURL(for: chunk, in: directory) != nil {
                valid[chunk.index] = item
            }
        }
        return valid
    }

    private func renderedURL(for job: ExportJob) -> URL? {
        if job.forceReencode == true && job.resolvedEncodingMode != .reencode { return nil }
        guard job.sourceIdentity?.hasFileIdentity == true, let stamp = job.renderedFile, ["stitched.mp4", "stitched.mov"].contains(stamp.name) else { return nil }
        let url = directoryForJob(job.id).appendingPathComponent(stamp.name)
        return ExportFileStamp(url) == stamp ? url : nil
    }

    private static func chunkWeight(for job: ExportJob) -> Double {
        let count = job.chunks.count
        guard count > 1 else { return 0.95 }
        // Full encoding is much slower than joining copies of the encoded chunks.
        if job.forceReencode == true { return 0.90 }
        var width = count, passes = 1
        repeat {
            width = (width + MediaEngine.stitchBatchSize - 1) / MediaEngine.stitchBatchSize
            passes += 1
        } while width > 1
        return 0.96 / Double(passes)
    }

    private func cleanupJobDirectory(_ id: UUID) {
        try? fileManager.removeItem(at: directoryForJob(id))
    }

    // In-memory foreground resume must follow the same rules as a cold start.
    // A partial mux has no reusable output, even if its last callback said 95%.
    func restoringProgress(of snapshot: ExportJob) -> ExportJob {
        var job = snapshot
        let valid = validCheckpoints(for: job)
        job.checkpoints = valid
        job.completedChunkIndices = valid.keys.sorted()
        if renderedURL(for: job) != nil {
            job.progress = 0.96
        } else {
            job.renderedFile = nil
            job.progress = Self.computeProgress(chunks: job.chunks, completed: Set(valid.keys),
                activeChunkIndex: nil, activeChunkProgress: 0, chunkWeight: Self.chunkWeight(for: job))
        }
        return job
    }

    private func loadManifest() {
        var decoded: [ExportJob]
        do {
            decoded = try decoder.decode([ExportJob].self, from: Data(contentsOf: manifestURL))
            let live = Set(decoded.map(\.id))
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let directories = try? fileManager.contentsOfDirectory(at: jobsRootDir, includingPropertiesForKeys: Array(keys))
            for directory in directories ?? [] {
                guard let id = UUID(uuidString: directory.lastPathComponent), !live.contains(id),
                      let values = try? directory.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink == false else { continue }
                try? fileManager.removeItem(at: directory)
            }
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch is DecodingError {
            // Keep the original and all its checkpoints available for manual recovery.
            try? fileManager.copyItem(at: manifestURL, to: jobsRootDir.appendingPathComponent("jobs.unreadable.json"))
            manifestURL = jobsRootDir.appendingPathComponent("jobs.recovery.json")
            do {
                decoded = try decoder.decode([ExportJob].self, from: Data(contentsOf: manifestURL))
            } catch CocoaError.fileReadNoSuchFile { return }
            catch { manifestLocked = true; return }
        } catch {
            manifestLocked = true
            return
        }

        for idx in decoded.indices {
            if decoded[idx].deliveryState == .delivering {
                // A crash between committing to Photos/the provider and saving the receipt
                // leaves no reliable way to distinguish the old file from a new delivery.
                decoded[idx].status = .failed
                decoded[idx].activeRunStartedAt = nil
                decoded[idx].stageDetail = nil
                decoded[idx].errorMessage = L10n.t("export.error.delivery_uncertain")
                continue
            }
            if decoded[idx].deliveryState == .delivered {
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
                decoded[idx] = restoringProgress(of: decoded[idx])
            }
        }
        jobs = decoded
        saveManifest()
    }

    @discardableResult
    private func saveManifest() -> Bool {
        guard !manifestLocked else { return false }
        do {
            try fileManager.createDirectory(at: jobsRootDir, withIntermediateDirectories: true)
            try encoder.encode(jobs).write(to: manifestURL, options: [.atomic])
            ProjectStore.setBackupExclusion(true, for: jobsRootDir)
            return true
        } catch {
            return false
        }
    }
}
