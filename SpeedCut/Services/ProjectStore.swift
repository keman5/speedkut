import AVFoundation
import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

enum ProjectStoreError: LocalizedError {
    case invalidDuration
    case folderAccessDenied

    var errorDescription: String? {
        switch self {
        case .invalidDuration:
            return L10n.t("error.invalid_duration")
        case .folderAccessDenied:
            return L10n.t("error.folder_denied")
        }
    }
}

@MainActor
final class ProjectStore: ObservableObject {
    private static let sortFieldKey = PreferenceKey.sortField.rawValue
    private static let sortAscendingKey = PreferenceKey.sortAscending.rawValue

    @Published var sortOrder: ProjectSort {
        didSet {
            guard sortOrder != oldValue else { return }
            UserDefaults.standard.set(sortOrder.field.rawValue, forKey: Self.sortFieldKey)
            UserDefaults.standard.set(sortOrder.ascending, forKey: Self.sortAscendingKey)
            projects.sort(by: sortOrder.precedes)
        }
    }
    @Published private(set) var projects: [VideoProject] = []
    @Published private(set) var trashedProjects: [VideoProject] = []
    @Published private(set) var selectedFolderURL: URL?
    @Published var isScanning = false
    @Published var scanMessage: String?

    private let fileManager = FileManager.default
    let rootDir: URL
    let coversDir: URL
    let cacheDir: URL
    let trashDir: URL
    private let indexURL: URL
    private let trashIndexURL: URL
    // Keyed by the active project, even if an older backup already owns its trash ID.
    private var pendingTrash: [UUID: VideoProject] = [:]
    private var restoringTrash = Set<UUID>()
    private let bookmarkURL: URL

    private nonisolated(unsafe) var activeScopedURL: URL?
    private struct ProjectKey: Hashable {
        let folder: String?
        let name: String
        init(_ folder: String?, _ name: String) {
            self.folder = folder
            self.name = name
        }
        init(_ project: VideoProject) {
            self.init(project.folderKey, project.videoFileName)
        }
    }

    private var savedProjectsByFile: [ProjectKey: VideoProject] = [:]
    private var legacyFolder: String?
    private var scanGeneration = 0
    @Published private(set) var indexWarning: String?
    private var recoveryURL: URL?
    private var indexLocked = false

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

    private static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "3gp", "ts", "mts", "m2ts",
        "webm", "ivf", "flv", "wmv", "asf", "ogv", "mpg", "mpeg", "vob"
    ]

    static func savedSortOrder() -> ProjectSort {
        let defaults = UserDefaults.standard
        return ProjectSort(
            field: defaults.string(forKey: Self.sortFieldKey).flatMap(ProjectSort.Field.init(rawValue:)) ?? .date,
            ascending: defaults.bool(forKey: Self.sortAscendingKey)
        )
    }

    init(documentsDirectory: URL? = nil, cachesDirectory: URL? = nil) {
        sortOrder = Self.savedSortOrder()
        let docs = documentsDirectory ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let caches = cachesDirectory ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
        rootDir = docs.appendingPathComponent("ClipFlow", isDirectory: true)
        coversDir = rootDir.appendingPathComponent("Covers", isDirectory: true)
        // 大体积可重建缓存迁至 Library/Caches 并显式排除 iCloud 备份
        cacheDir = caches
            .appendingPathComponent("ClipFlow", isDirectory: true)
            .appendingPathComponent("Cache", isDirectory: true)
        trashDir = rootDir.appendingPathComponent("Trash", isDirectory: true)
        indexURL = rootDir.appendingPathComponent("projects.json")
        trashIndexURL = rootDir.appendingPathComponent("trash.json")
        bookmarkURL = rootDir.appendingPathComponent("folder_bookmark.bin")

        ensureDirectories()
        // 清理旧版本遗留在 Documents/ClipFlow/Cache 的备份污染目录
        let legacyCacheDir = rootDir.appendingPathComponent("Cache", isDirectory: true)
        if fileManager.fileExists(atPath: legacyCacheDir.path) {
            Task.detached(priority: .background) {
                try? FileManager.default.removeItem(at: legacyCacheDir)
            }
        }
        loadSavedIndex()
        migrateLocalProjectData()
        loadTrashIndex()
        restoreFolderBookmark()
        projects = references.sorted(by: sortOrder.precedes)
    }

    deinit {
        activeScopedURL?.stopAccessingSecurityScopedResource()
    }

    private func ensureDirectories() {
        try? fileManager.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: coversDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: trashDir, withIntermediateDirectories: true)
        Self.setBackupExclusion(true, for: cacheDir)
        // Only preferences live outside ClipFlow. Exclude the parent so future
        // files and atomic replacements are covered even before the next scan.
        Self.setBackupExclusion(true, for: rootDir)
        guard Self.isLocalDirectory(rootDir) else { return }
        Self.setBackupExclusion(true, for: coversDir)
        Self.setBackupExclusion(true, for: trashDir)
    }

    private static func isLocalDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    private func migrateLocalProjectData() {
        guard Self.isLocalDirectory(rootDir) else { return }
        let videos = rootDir.appendingPathComponent("Videos", isDirectory: true)
        for url in [videos, indexURL, bookmarkURL] where fileManager.fileExists(atPath: url.path) {
            Self.setBackupExclusion(true, for: url)
        }
        // Legacy imports can be present even when another folder is selected.
        guard Self.isLocalDirectory(videos),
              let files = try? fileManager.contentsOfDirectory(at: videos, includingPropertiesForKeys: nil,
                                                               options: .skipsHiddenFiles) else { return }
        let folder = folderKey(videos)
        var migrated = false
        for file in files where Self.isVideoFile(file) {
            Self.setBackupExclusion(true, for: file)
            // The original importer put the project UUID in each private file
            // name. These records predate folder bookmarks, sizes and mtimes.
            let name = file.lastPathComponent
            let old = ProjectKey(nil, name)
            let key = ProjectKey(folder, name)
            guard savedProjectsByFile[key] == nil, var item = savedProjectsByFile[old],
                  name.lowercased().contains(item.id.uuidString.lowercased()),
                  (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { continue }
            item.folderKey = folder
            savedProjectsByFile.removeValue(forKey: old)
            savedProjectsByFile[key] = item
            migrated = true
        }
        if migrated { saveIndex() }
    }

    private func isInsideProjectDirectory(_ folder: URL) -> Bool {
        guard Self.isLocalDirectory(rootDir) else { return false }
        let root = rootDir.resolvingSymlinksInPath().standardizedFileURL.path
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    private func writeLocalData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        Self.setBackupExclusion(true, for: url)
    }

    nonisolated static func setBackupExclusion(_ excluded: Bool, for item: URL) {
        // A staged backup may still share its inode with a live original. The
        // directory exclusion covers it until the replace/unlink has completed.
        do {
            var url = item
            url.removeAllCachedResourceValues()
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey,
                                                         .isDirectoryKey, .linkCountKey, .isExcludedFromBackupKey])
            guard values.isSymbolicLink == false,
                  values.isDirectory == true || (values.isRegularFile == true && values.linkCount == 1),
                  values.isExcludedFromBackup != excluded else { return }
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = excluded
            try url.setResourceValues(flags)
        } catch {
            // A metadata failure must not remove a recoverable file. Retry on next load.
            NSLog("ClipFlow: could not update backup policy (%ld)", (error as NSError).code)
        }
    }

    private func folderKey(_ folder: URL) -> String {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let docs = rootDir.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        // Sandbox paths can change across installations. Keep the local portion relative.
        let stable = path == docs || path.hasPrefix(docs + "/") ? "documents:" + path.dropFirst(docs.count) : "external:" + path
        return Data(SHA256.hash(data: Data(stable.utf8))).base64EncodedString()
    }

    private func readIndex(_ url: URL) throws -> [ProjectKey: VideoProject] {
        let records = try decoder.decode([VideoProject].self, from: Data(contentsOf: url))
        var map: [ProjectKey: VideoProject] = [:]
        for item in records {
            guard map.updateValue(item, forKey: ProjectKey(item)) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return map
    }

    private func loadSavedIndex() {
        do {
            savedProjectsByFile = try readIndex(indexURL)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            // Preserve the primary even if it cannot be copied (e.g. file protection).
            let backup = rootDir.appendingPathComponent("projects.unreadable.json")
            if (try? indexURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               !fileManager.fileExists(atPath: backup.path) {
                try? fileManager.copyItem(at: indexURL, to: backup)
            }
            let recovery = rootDir.appendingPathComponent("projects.recovery.json")
            recoveryURL = recovery
            indexWarning = "list.index.recovery"
            do {
                savedProjectsByFile = try readIndex(recovery)
            } catch CocoaError.fileReadNoSuchFile {
                return
            } catch {
                indexLocked = true
                indexWarning = "list.index.locked"
            }
        }
    }

    @discardableResult
    private func saveIndex(restoring: VideoProject? = nil) -> Bool {
        guard !indexLocked else { return false }
        ensureDirectories()
        for p in projects { savedProjectsByFile[ProjectKey(p)] = p }
        do {
            var records = savedProjectsByFile
            if let restoring { records[ProjectKey(restoring)] = restoring }
            let data = try encoder.encode(Array(records.values))
            try writeLocalData(data, to: recoveryURL ?? indexURL)
            savedProjectsByFile = records
            return true
        } catch {
            indexWarning = "list.index.write_failed"
            return false
        }
    }

    private var hasLocalTrashDirectory: Bool {
        Self.isLocalDirectory(rootDir) && Self.isLocalDirectory(trashDir)
    }

    private var trashRecoveryURL: URL?
    private var trashIndexLocked = false

    private func loadTrashIndex() {
        guard hasLocalTrashDirectory else { return }
        var records = [VideoProject]()
        do {
            records = try decoder.decode([VideoProject].self, from: Data(contentsOf: trashIndexURL))
            Self.setBackupExclusion(true, for: trashIndexURL)
        } catch CocoaError.fileReadNoSuchFile {
            // Legacy backups may predate the index.
        } catch is DecodingError {
            let backup = rootDir.appendingPathComponent("trash.unreadable.json")
            try? fileManager.copyItem(at: trashIndexURL, to: backup)
            let recovery = rootDir.appendingPathComponent("trash.recovery.json")
            trashRecoveryURL = recovery
            indexWarning = "list.index.recovery"
            do {
                records = try decoder.decode([VideoProject].self, from: Data(contentsOf: recovery))
            } catch CocoaError.fileReadNoSuchFile {
            } catch { trashIndexLocked = true }
        } catch { trashIndexLocked = true }
        if trashIndexLocked { indexWarning = "list.index.locked"; return }
        // A pending entry is durable before copying starts. Only the completed copy
        // has the final name, so a restart never exposes an interrupted partial copy.
        var recovered = records.compactMap { record -> VideoProject? in
            var item = record
            if item.trashBackupPending == true {
                if !trashedVideoExists(item) {
                    let partial = trashDir.appendingPathComponent(".copy-\(item.id.uuidString)")
                    try? fileManager.removeItem(at: partial)
                    return nil
                }
                item.trashBackupPending = nil
            }
            return item
        }
        var known = Set(recovered.map(\.id))
        // Adopt UUID-prefixed backups left by versions without a pending record.
        let files = (try? fileManager.contentsOfDirectory(at: trashDir, includingPropertiesForKeys: nil,
                                                          options: .skipsHiddenFiles)) ?? []
        for url in files {
            // Include indexed and legacy files, without copying or renaming any videos.
            Self.setBackupExclusion(true, for: url)
            let parts = url.lastPathComponent.split(separator: "_", maxSplits: 1)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), !known.contains(id),
                  Self.isVideoFile(url), let stamp = ExportFileStamp(url) else { continue }
            let name = String(parts[1])
            let date = Date(timeIntervalSinceReferenceDate: stamp.modified)
            var item = savedProjectsByFile.values.first { $0.id == id && $0.videoFileName == name }
                ?? VideoProject(id: id, title: (name as NSString).deletingPathExtension,
                                videoFileName: name, duration: 0, createdAt: date, updatedAt: date, clips: [])
            item.deletedAt = date
            item.fileSize = stamp.size
            recovered.append(item)
            known.insert(id)
        }
        trashedProjects = recovered.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        if recovered != records { saveTrashIndex() }
    }

    @discardableResult
    private func saveTrashIndex() -> Bool {
        guard !trashIndexLocked else { return false }
        do {
            let data = try encoder.encode(trashedProjects + Array(pendingTrash.values))
            try writeLocalData(data, to: trashRecoveryURL ?? trashIndexURL)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 安全书签与文件夹管理

    private static var bookmarkCreationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }

    private static var bookmarkResolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }

    private func restoreFolderBookmark() {
        guard let data = try? Data(contentsOf: bookmarkURL) else {
            selectedFolderURL = nil
            projects = []
            return
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: Self.bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            selectedFolderURL = nil
            projects = []
            return
        }

        let accessed = url.startAccessingSecurityScopedResource()
        activeScopedURL = accessed ? url : nil
        selectedFolderURL = url
        legacyFolder = folderKey(url)

        if isStale, let refreshed = try? url.bookmarkData(options: Self.bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            try? writeLocalData(refreshed, to: bookmarkURL)
        }

        Task {
            guard selectedFolderURL == url, scanGeneration == 0 else { return }
            await refreshFolder()
        }
    }

    /// 确保当前选定文件夹的安全作用域访问权限处于有效状态（切后台/唤醒后自动重新激活书签，严格保持引用计数配对）
    @discardableResult
    func ensureFolderAccess() -> URL? {
        if let url = selectedFolderURL {
            if let active = activeScopedURL,
               active.standardizedFileURL == url.standardizedFileURL,
               fileManager.isReadableFile(atPath: url.path) {
                return url
            }
            if url.startAccessingSecurityScopedResource() {
                if let oldURL = activeScopedURL {
                    oldURL.stopAccessingSecurityScopedResource()
                }
                activeScopedURL = url
                if fileManager.isReadableFile(atPath: url.path) {
                    return url
                }
            }
        }

        guard let data = try? Data(contentsOf: bookmarkURL) else {
            return selectedFolderURL
        }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: data,
            options: Self.bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return selectedFolderURL
        }

        let accessed = resolved.startAccessingSecurityScopedResource()
        if accessed {
            if let oldURL = activeScopedURL {
                oldURL.stopAccessingSecurityScopedResource()
            }
            activeScopedURL = resolved
        }
        selectedFolderURL = resolved
        if isStale, let refreshed = try? resolved.bookmarkData(
            options: Self.bookmarkCreationOptions,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            try? writeLocalData(refreshed, to: bookmarkURL)
        }
        return resolved
    }

    func selectFolder(_ url: URL) async throws {
        ensureDirectories()
        let accessed = url.startAccessingSecurityScopedResource()
        guard accessed else {
            throw ProjectStoreError.folderAccessDenied
        }

        if let oldURL = activeScopedURL {
            oldURL.stopAccessingSecurityScopedResource()
        }

        activeScopedURL = url
        if selectedFolderURL != url { projects = references.sorted(by: sortOrder.precedes) }
        selectedFolderURL = url

        if let bookmark = try? url.bookmarkData(options: Self.bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            try? writeLocalData(bookmark, to: bookmarkURL)
        }

        await refreshFolder()
    }

    private static let multiTrackFolderKey = "multitrack"

    private var references: [VideoProject] {
        savedProjectsByFile.values.filter {
            ($0.referencedPath != nil || $0.isMultiTrack) && !$0.isDeleted
        }
    }

    private var pendingReferences = Set<URL>()

    #if os(macOS)
    static var videoContentTypes: [UTType] {
        [.movie, .video] + supportedVideoExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    func addVideoReferences(_ urls: [URL]) async {
        guard !indexLocked else { return }
        for url in urls where url.isFileURL {
            let original = url.standardizedFileURL.resolvingSymlinksInPath()
            if Self.isVideoFile(original) { pendingReferences.insert(original) }
        }
        guard !pendingReferences.isEmpty else { return }
        await refreshFolder()
    }
    #endif

    private func archiveEdits(_ project: VideoProject) throws {
        let folder = rootDir.appendingPathComponent("EditBackups", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard Self.isLocalDirectory(folder) else { throw CocoaError(.fileWriteNoPermission) }
        let url = folder.appendingPathComponent("\(project.id)-\(UUID()).json")
        try writeLocalData(encoder.encode(project), to: url)
    }

    func refreshFolder(markCompletedFileName: String? = nil) async {
        let folderURL = selectedFolderURL
        guard !indexLocked else { projects = []; return }
        scanGeneration &+= 1
        let generation = scanGeneration
        let scanStarted = Date()
        let selectedKey = folderURL.map(folderKey)
        var adopted = [ProjectKey]()
        isScanning = true
        defer { if scanGeneration == generation { isScanning = false; scanMessage = nil } }
        scanMessage = L10n.t("list.scanning")

        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var fileURLs: [URL] = []
        if let folderURL {
            if let contents = try? fileManager.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: keys,
                                                                    options: [.skipsHiddenFiles]) {
                fileURLs = contents.filter { Self.isVideoFile($0) }
            } else if pendingReferences.isEmpty { return }
        }
        let folderCount = fileURLs.count
        var scanned: [VideoProject] = []
        for item in references {
            if item.isMultiTrack && item.folderKey == Self.multiTrackFolderKey {
                scanned.append(item)
                continue
            }
            let url = videoURL(for: item)
            if Self.isVideoFile(url) { fileURLs.append(url) }
            else { scanned.append(item) } // Keep edits when a drive is disconnected.
        }
        fileURLs.append(contentsOf: pendingReferences)
        let total = fileURLs.count
        let localFolder = folderURL.map(isInsideProjectDirectory) ?? false
        // An external provider's container path can change without moving the
        // underlying files. Index possible moves once, never by basename alone.
        let priorFiles = Dictionary(grouping: savedProjectsByFile.values.filter {
            $0.folderKey != nil && $0.folderKey != selectedKey && $0.referencedPath == nil &&
            !$0.isDeleted && $0.sourceFingerprint != nil && $0.sourceSample != nil
        }, by: \.videoFileName)
        var seen = Set<ProjectKey>()
        var files = Set<AnyHashable>()

        for (idx, fileURL) in fileURLs.enumerated() {
            let inFolder = idx < folderCount
            if inFolder && localFolder { Self.setBackupExclusion(true, for: fileURL) }
            let folder = (inFolder ? selectedKey : nil) ?? folderKey(fileURL.deletingLastPathComponent())
            let markCompletedFileName = inFolder ? markCompletedFileName : nil
            let fileName = fileURL.lastPathComponent
            let metadata = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modDate = metadata?.contentModificationDate ?? Date()

            let key = ProjectKey(folder, fileName)
            guard seen.insert(key).inserted else { continue }
            if total > folderCount,
               let identity = (try? fileURL.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject,
               !files.insert(identity).inserted { continue }
            let fingerprint = ExportSourceIdentity.fingerprint(for: fileURL)
            let legacyKey = ProjectKey(nil, fileName)
            var match = savedProjectsByFile[key]
            if inFolder, match == nil, let fingerprint, let size = metadata?.fileSize,
               let candidates = priorFiles[fileName] {
                let sameFile = candidates.filter { $0.sourceFingerprint == fingerprint && $0.fileSize == size }
                // A copy, hard link or ambiguous history must keep independent edits.
                if sameFile.count == 1, let prior = sameFile.first, prior.duration > 0,
                   let info = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .linkCountKey]),
                   info.isSymbolicLink == false, info.linkCount == 1 {
                    scanMessage = L10n.f("list.scanning.progress", idx + 1, total)
                    let sample = await ExportSourceIdentity.editSample(for: fileURL, fingerprint: fingerprint)
                    guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
                    // Don't create a blank destination record on a transient read failure.
                    guard let sample else { continue }
                    let priorKey = ProjectKey(prior)
                    if sample == prior.sourceSample, var current = savedProjectsByFile[priorKey],
                       current.id == prior.id, current.sourceFingerprint == fingerprint,
                       current.sourceSample == sample {
                        current.folderKey = folder
                        match = current
                        adopted.append(priorKey)
                    }
                }
            }
            if match == nil, var legacy = savedProjectsByFile[legacyKey] {
                // Never reset a legacy record just because another folder has a namesake.
                let sameSize = legacy.fileSize == nil || legacy.fileSize == metadata?.fileSize
                let sameTime = legacy.sourceModifiedAt.map { abs(modDate.timeIntervalSince($0)) < 1.5 } ?? true
                let identified = legacyFolder.map { $0 == folder } ?? (legacy.fileSize != nil && legacy.sourceModifiedAt != nil)
                if identified && sameSize && sameTime && (legacy.sourceFingerprint == nil || legacy.sourceFingerprint == fingerprint) {
                    legacy.folderKey = folder
                    match = legacy
                    adopted.append(legacyKey)
                }
            }
            if let previous = match {
                var existing = previous
                if !inFolder { existing.referencedPath = fileURL.path }
                let newSize = metadata?.fileSize
                let sizeChanged = existing.fileSize != nil && newSize != nil && existing.fileSize != newSize
                let mtimeChanged = existing.sourceModifiedAt.map { abs(modDate.timeIntervalSince($0)) > 1.5 } ?? false
                let identityChanged = fingerprint.map { existing.sourceFingerprint != nil && existing.sourceFingerprint != $0 } ?? false
                let changed = identityChanged || sizeChanged || mtimeChanged
                let sample = changed || existing.sourceSample == nil
                    ? await ExportSourceIdentity.editSample(for: fileURL, fingerprint: fingerprint)
                    : existing.sourceSample
                guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
                // A provider can temporarily refuse reads or swap the file mid-scan.
                // Keep the last known identity until a later scan can compare it safely.
                if changed && existing.sourceSample != nil && sample == nil {
                    scanned.append(previous)
                    continue
                }
                let sameContent = !sizeChanged && sample != nil && sample == existing.sourceSample
                let fileReplaced = (changed && !sameContent) || existing.duration <= 0
                existing.sourceSample = sample
                existing.sourceFingerprint = fingerprint ?? existing.sourceFingerprint
                existing.fileSize = newSize
                existing.sourceModifiedAt = modDate

                if fileReplaced {
                    // 同名视频已被替换：刷新时长、封面并清理旧缓存目录
                    let newDur = await MediaEngine.shared.duration(for: fileURL)
                    guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
                    guard newDur.isFinite, newDur > 0.3 else { continue }
                    // Never overwrite an edit made during the asynchronous scan.
                    let current = savedProjectsByFile[key] ?? previous
                    if current.updatedAt >= scanStarted { scanned.append(current); continue }
                    do {
                        try archiveEdits(current)
                    } catch {
                        indexWarning = "list.index.write_failed"
                        return
                    }
                    existing.isCompleted = nil
                    existing.duration = newDur
                    existing.createdAt = modDate
                    existing.updatedAt = modDate
                    existing.clips = [
                        ClipSegment(
                            id: ClipSegment.newID(),
                            srcStart: 0,
                            srcEnd: newDur,
                            markedDelete: false,
                            tag: ""
                        )
                    ]
                    existing.undoStack = nil
                    existing.redoStack = nil
                    existing.exportSnapshots = nil
                    try? fileManager.removeItem(at: projectCacheDir(for: existing))
                    existing.coverFileName = await generateCoverFile(for: fileURL, projectID: existing.id, duration: newDur)
                } else if let cover = existing.coverFileName {
                    let coverPath = coversDir.appendingPathComponent(cover).path
                    if !fileManager.fileExists(atPath: coverPath) {
                        existing.coverFileName = await generateCoverFile(for: fileURL, projectID: existing.id, duration: existing.duration)
                    }
                } else {
                    existing.coverFileName = await generateCoverFile(for: fileURL, projectID: existing.id, duration: existing.duration)
                }
                if let markCompletedFileName, fileName == markCompletedFileName {
                    existing.isCompleted = true
                }
                guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
                scanned.append(existing)
                continue
            }

            if total > 0 {
                scanMessage = L10n.f("list.scanning.progress", idx + 1, total)
            }

            if !inFolder {
                guard (try? await EditorSource.open(fileURL)) != nil else { continue }
            }
            let dur = await MediaEngine.shared.duration(for: fileURL)
            guard dur.isFinite, dur > 0.3 else { continue }

            let id = UUID()
            let baseName = fileURL.deletingPathExtension().lastPathComponent
            let title = baseName.isEmpty ? fileName : baseName
            let coverFileName = await generateCoverFile(for: fileURL, projectID: id, duration: dur)

            let initialClip = ClipSegment(
                id: ClipSegment.newID(),
                srcStart: 0,
                srcEnd: dur,
                markedDelete: false,
                tag: ""
            )

            let sample = await ExportSourceIdentity.editSample(for: fileURL, fingerprint: fingerprint)
            let project = VideoProject(
                id: id,
                title: title,
                originalBaseName: baseName.isEmpty ? title : baseName,
                videoFileName: fileName,
                coverFileName: coverFileName,
                duration: dur,
                referencedPath: inFolder ? nil : fileURL.path,
                folderKey: folder,
                fileSize: metadata?.fileSize,
                sourceFingerprint: fingerprint,
                sourceSample: sample,
                sourceModifiedAt: modDate,
                createdAt: modDate,
                updatedAt: modDate,
                clips: [initialClip],
                isCompleted: (markCompletedFileName != nil && fileName == markCompletedFileName) ? true : nil
            )
            guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
            scanned.append(project)
        }

        guard scanGeneration == generation, selectedFolderURL == folderURL else { return }
        pendingReferences.removeAll()
        for key in adopted { savedProjectsByFile.removeValue(forKey: key) }
        // Edits can be saved while AVFoundation is awaiting another video's cover.
        projects = scanned.map { item in
            if let current = savedProjectsByFile[ProjectKey(item)], current.id == item.id, current.updatedAt >= scanStarted {
                return current
            }
            return item
        }.sorted(by: sortOrder.precedes)
        saveIndex()
        backfillCompletedProjectsSplitPointsJSON()
    }

    /// 为当前文件夹内所有已标记完成的项目补齐缺失的同名分割点 `.json` 文件（与导出文件同路径）
    func backfillCompletedProjectsSplitPointsJSON() {
        for project in projects where project.completed {
            ensureSplitPointsJSON(for: project, overwrite: false)
        }
    }

    private func ensureSplitPointsJSON(for project: VideoProject, overwrite: Bool = false) {
        let videoFile = videoURL(for: project)
        guard fileManager.fileExists(atPath: videoFile.path) else { return }

        let jsonURL = MediaEngine.splitPointsURL(for: videoFile)
        if !overwrite && fileManager.fileExists(atPath: jsonURL.path) {
            return
        }

        // 优先 1：匹配 ExportManager 中已完成的导出任务（导出并删原文件场景下可保留最精确分割点）
        if !overwrite && ExportManager.shared.backfillExportJSON(at: videoFile, title: project.title) {
            return
        }

        // 优先 2：项目自身已有分割/删段记录
        let ownKept = project.clips.filter { !$0.markedDelete }
        if project.hasEditedSpans && !ownKept.isEmpty {
            MediaEngine.writeSplitPointsJSON(
                forExportedVideoURL: videoFile,
                sourceFileName: project.videoFileName,
                title: project.title,
                keptClips: ownKept,
                exportedAt: project.updatedAt,
                overwrite: overwrite
            )
            return
        }

        // 优先 3：回收站中同名原项目的剪辑记录（导出后删除原文件，原项目保存在回收站）
        let projectBase = project.originalBaseName ?? videoFile.deletingPathExtension().lastPathComponent
        if let trashed = trashedProjects.first(where: {
            $0.folderKey == project.folderKey && ($0.videoFileName == project.videoFileName || $0.originalBaseName == projectBase)
                && $0.hasEditedSpans
        }) {
            let trashedKept = trashed.clips.filter { !$0.markedDelete }
            if !trashedKept.isEmpty {
                MediaEngine.writeSplitPointsJSON(
                    forExportedVideoURL: videoFile,
                    sourceFileName: trashed.videoFileName,
                    title: project.title,
                    keptClips: trashedKept,
                    exportedAt: project.updatedAt,
                    overwrite: overwrite
                )
                return
            }
        }

        // 兜底：无分割记录的已完成文件也补齐同名 JSON（单段完整区间，splitPoints 为空数组）
        let fallbackClips = ownKept.isEmpty
            ? [ClipSegment(id: ClipSegment.newID(), srcStart: 0, srcEnd: max(0.05, project.duration), markedDelete: false, tag: "")]
            : ownKept
        MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: videoFile,
            sourceFileName: project.videoFileName,
            title: project.title,
            keptClips: fallbackClips,
            exportedAt: project.updatedAt,
            overwrite: overwrite
        )
    }

    private func generateCoverFile(for videoURL: URL, projectID: UUID, duration: Double) async -> String? {
        let name = "\(projectID.uuidString).jpg"
        let dst = coversDir.appendingPathComponent(name)
        guard await MediaEngine.shared.writeCover(for: videoURL, duration: duration, to: dst) else { return nil }
        return name
    }

    private static func isVideoFile(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return false
        }
        let ext = url.pathExtension.lowercased()
        if supportedVideoExtensions.contains(ext) {
            return true
        }
        if let type = UTType(filenameExtension: ext),
           (type.conforms(to: .movie) || type.conforms(to: .video)) {
            return true
        }
        return false
    }

    // MARK: - 路径访问（直接指向选定文件夹内的原视频，零拷贝）

    func videoURL(for project: VideoProject) -> URL {
        if let path = project.referencedPath { return URL(fileURLWithPath: path) }
        if let folder = selectedFolderURL {
            return folder.appendingPathComponent(project.videoFileName)
        }
        return rootDir.appendingPathComponent(project.videoFileName)
    }

    func coverURL(for project: VideoProject) -> URL? {
        guard let name = project.coverFileName, !name.isEmpty else { return nil }
        return coversDir.appendingPathComponent(name)
    }

    func projectCacheDir(for project: VideoProject) -> URL {
        cacheDir.appendingPathComponent(project.id.uuidString, isDirectory: true)
    }

    func trashedVideoURL(for project: VideoProject) -> URL {
        trashDir.appendingPathComponent("\(project.id.uuidString)_\(project.videoFileName)")
    }

    func videoExists(_ project: VideoProject) -> Bool {
        if project.isMultiTrack { return true }
        return fileManager.fileExists(atPath: videoURL(for: project).path)
    }

    func trashedVideoExists(_ project: VideoProject) -> Bool {
        fileManager.fileExists(atPath: trashedVideoURL(for: project).path)
    }

    // MARK: - 更新 / 重命名 / 删除

    func updateMultiTrack(projectID: UUID, timeline: MultiTrackTimeline) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[idx].multiTrack = timeline
        projects[idx].duration = timeline.totalDuration
        projects[idx].updatedAt = Date()
        projects.sort(by: sortOrder.precedes)
        saveIndex()
    }

    @discardableResult
    func upgradeToMultiTrack(projectID: UUID) -> VideoProject? {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return nil }
        if projects[idx].isMultiTrack {
            return projects[idx]
        }
        let url = videoURL(for: projects[idx])
        let bookmark = MediaAssetRef.createBookmark(for: url)
        let timeline = MultiTrackTimeline.fromSingleVideo(
            project: projects[idx],
            videoURL: url,
            bookmark: bookmark
        )
        projects[idx].multiTrack = timeline
        projects[idx].duration = timeline.totalDuration
        projects[idx].updatedAt = Date()
        let updated = projects[idx]
        saveIndex()
        return updated
    }

    func createMultiTrackProject(title: String? = nil, videoURLs: [URL]) async -> VideoProject? {
        guard !indexLocked, !videoURLs.isEmpty else { return nil }
        var timeline = MultiTrackTimeline.empty()
        var firstURL: URL?
        var firstDuration: Double = 0
        for url in videoURLs where url.isFileURL {
            guard let ref = await MultiTrackCompositionEngine.probeAsset(url: url, createBookmark: true),
                  ref.hasVideo else { continue }
            timeline.appendVideoToMainTrack(asset: ref)
            if firstURL == nil {
                firstURL = url
                firstDuration = ref.duration
            }
        }
        guard timeline.hasAnyVideoClip else { return nil }

        let id = UUID()
        let now = Date()
        let defaultTitle: String
        if let firstName = timeline.assets.first?.displayName {
            defaultTitle = timeline.assets.count > 1
                ? L10n.f("multitrack.default_title_multi", firstName, timeline.assets.count)
                : firstName
        } else {
            defaultTitle = L10n.t("multitrack.default_title")
        }
        let finalTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : defaultTitle

        var coverName: String?
        if let firstURL {
            let scoped = firstURL.startAccessingSecurityScopedResource()
            defer { if scoped { firstURL.stopAccessingSecurityScopedResource() } }
            coverName = await generateCoverFile(for: firstURL, projectID: id, duration: firstDuration)
        }

        let project = VideoProject(
            id: id,
            title: finalTitle,
            originalBaseName: finalTitle,
            videoFileName: id.uuidString,
            coverFileName: coverName,
            duration: timeline.totalDuration,
            referencedPath: nil,
            folderKey: Self.multiTrackFolderKey,
            createdAt: now,
            updatedAt: now,
            clips: [],
            multiTrack: timeline
        )
        savedProjectsByFile[ProjectKey(project)] = project
        projects.insert(project, at: 0)
        projects.sort(by: sortOrder.precedes)
        saveIndex()
        return project
    }

    func createMultiTrackProject(merging selectedProjects: [VideoProject]) async -> VideoProject? {
        guard !indexLocked, !selectedProjects.isEmpty else { return nil }
        var timeline = MultiTrackTimeline.empty()
        var firstCoverURL: URL?
        var firstDuration: Double = 0

        for proj in selectedProjects {
            if let existingMT = proj.multiTrack {
                for asset in existingMT.assets {
                    timeline.ensureAsset(asset)
                }
                if let main = existingMT.mainVideoTrack {
                    for clip in main.clips where !clip.markedDelete {
                        if let ref = existingMT.asset(for: clip.assetID) {
                            timeline.appendVideoToMainTrack(asset: ref, srcStart: clip.srcStart, srcEnd: clip.srcEnd)
                        }
                    }
                }
                if firstCoverURL == nil, let firstRef = existingMT.assets.first {
                    firstCoverURL = URL(fileURLWithPath: firstRef.filePath)
                    firstDuration = firstRef.duration
                }
            } else {
                let url = videoURL(for: proj)
                let ref = await MultiTrackCompositionEngine.probeAsset(url: url, createBookmark: true)
                    ?? MediaAssetRef(
                        id: UUID(),
                        displayName: proj.title,
                        filePath: url.path,
                        bookmarkData: MediaAssetRef.createBookmark(for: url),
                        duration: max(0.1, proj.duration),
                        hasVideo: true,
                        hasAudio: true,
                        naturalWidth: nil,
                        naturalHeight: nil,
                        isAudioOnly: false
                    )
                let kept = proj.clips.filter { !$0.markedDelete }
                if kept.isEmpty {
                    timeline.appendVideoToMainTrack(asset: ref)
                } else {
                    for seg in kept {
                        timeline.appendVideoToMainTrack(asset: ref, srcStart: seg.srcStart, srcEnd: seg.srcEnd)
                    }
                }
                if firstCoverURL == nil {
                    firstCoverURL = url
                    firstDuration = ref.duration
                }
            }
        }
        guard timeline.hasAnyVideoClip else { return nil }

        let id = UUID()
        let now = Date()
        let firstTitle = selectedProjects.first?.title ?? L10n.t("multitrack.default_title")
        let title = L10n.f("multitrack.default_title_multi", firstTitle, selectedProjects.count)

        var coverName: String?
        if let firstCoverURL {
            let scoped = firstCoverURL.startAccessingSecurityScopedResource()
            defer { if scoped { firstCoverURL.stopAccessingSecurityScopedResource() } }
            coverName = await generateCoverFile(for: firstCoverURL, projectID: id, duration: firstDuration)
        }

        let project = VideoProject(
            id: id,
            title: title,
            originalBaseName: title,
            videoFileName: id.uuidString,
            coverFileName: coverName,
            duration: timeline.totalDuration,
            referencedPath: nil,
            folderKey: Self.multiTrackFolderKey,
            createdAt: now,
            updatedAt: now,
            clips: [],
            multiTrack: timeline
        )
        savedProjectsByFile[ProjectKey(project)] = project
        projects.insert(project, at: 0)
        projects.sort(by: sortOrder.precedes)
        saveIndex()
        return project
    }

    func updateClips(projectID: UUID, clips: [ClipSegment]) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[idx].clips = clips
        projects[idx].updatedAt = Date()
        projects.sort(by: sortOrder.precedes)
        saveIndex()
    }

    func updateTimelineZoom(projectID: UUID, zoom: Double, fitsTimeline: Bool) {
        guard zoom.isFinite, zoom > 0,
              let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        guard projects[idx].timelineZoom != zoom || projects[idx].timelineFits != fitsTimeline else { return }
        projects[idx].timelineZoom = zoom
        projects[idx].timelineFits = fitsTimeline
        saveIndex()
    }

    func updateHistory(projectID: UUID, undoStack: [HistorySnapshot], redoStack: [HistorySnapshot]) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let nextUndo: [HistorySnapshot]? = undoStack.isEmpty ? nil : undoStack
        let nextRedo: [HistorySnapshot]? = redoStack.isEmpty ? nil : redoStack
        guard projects[idx].undoStack != nextUndo || projects[idx].redoStack != nextRedo else { return }
        projects[idx].undoStack = nextUndo
        projects[idx].redoStack = nextRedo
        saveIndex()
    }

    func recordExportSnapshot(projectID: UUID, snapshot: ExportClipSnapshot) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var list = projects[idx].exportSnapshots ?? []
        list.removeAll { $0.id == snapshot.id }
        list.insert(snapshot, at: 0)
        projects[idx].exportSnapshots = list
        saveIndex()
    }

    func updateExportSnapshotOutput(projectID: UUID, snapshotID: UUID, outputFileName: String) {
        guard !outputFileName.isEmpty,
              let pIdx = projects.firstIndex(where: { $0.id == projectID }),
              var list = projects[pIdx].exportSnapshots,
              let sIdx = list.firstIndex(where: { $0.id == snapshotID }) else { return }
        guard list[sIdx].outputFileName != outputFileName else { return }
        list[sIdx].outputFileName = outputFileName
        projects[pIdx].exportSnapshots = list
        saveIndex()
    }

    private func invalidateScan() {
        guard isScanning else { return }
        scanGeneration &+= 1
        isScanning = false
        scanMessage = nil
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = projects.firstIndex(where: { $0.id == id }) else { return }

        let oldProject = projects[idx]
        let oldFileName = oldProject.videoFileName
        let oldVideoURL = videoURL(for: oldProject)
        let ext = oldVideoURL.pathExtension

        // 清理非法路径字符；若用户顺手输入了原扩展名则去重
        var sanitizedBase = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty && sanitizedBase.lowercased().hasSuffix(".\(ext.lowercased())") {
            sanitizedBase = String(sanitizedBase.dropLast(ext.count + 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard pendingTrash[id] == nil, !sanitizedBase.hasPrefix(".") else { return }
        if oldProject.folderKey == Self.multiTrackFolderKey {
            projects[idx].title = sanitizedBase.isEmpty ? trimmed : sanitizedBase
            projects[idx].originalBaseName = projects[idx].title
            projects[idx].updatedAt = Date()
            projects.sort(by: sortOrder.precedes)
            saveIndex()
            return
        }
        if oldProject.referencedPath == nil, let folderURL = selectedFolderURL,
           !sanitizedBase.isEmpty,
           fileManager.fileExists(atPath: oldVideoURL.path) {
            let desiredFileName = ext.isEmpty ? sanitizedBase : "\(sanitizedBase).\(ext)"
            if desiredFileName != oldFileName {
                let isCaseOnlyChange = desiredFileName.lowercased() == oldFileName.lowercased()
                let targetVideoURL = isCaseOnlyChange
                    ? folderURL.appendingPathComponent(desiredFileName)
                    : uniqueDestinationURL(in: folderURL, preferredFileName: desiredFileName)

                let oldJSONURL = MediaEngine.splitPointsURL(for: oldVideoURL)
                let targetJSONURL = MediaEngine.splitPointsURL(for: targetVideoURL)

                do {
                    try fileManager.moveItem(at: oldVideoURL, to: targetVideoURL)

                    // 若存在同名分割点 .json 文件，同步重命名并更新其内部文件名与标题
                    if oldJSONURL != targetJSONURL, MediaEngine.splitDocument(for: oldVideoURL) != nil,
                       (try? fileManager.moveItem(at: oldJSONURL, to: targetJSONURL)) != nil {
                        updateSplitPointsJSONMetadata(
                            at: targetJSONURL,
                            newVideoFileName: targetVideoURL.lastPathComponent,
                            newTitle: sanitizedBase
                        )
                    }

                    invalidateScan()
                    savedProjectsByFile.removeValue(forKey: ProjectKey(oldProject))
                    projects[idx].videoFileName = targetVideoURL.lastPathComponent
                    projects[idx].originalBaseName = targetVideoURL.deletingPathExtension().lastPathComponent
                } catch {
                    // 磁盘重命名失败时保持原文件名，仅更新标题，避免视频与 JSON 失步
                }
            }
        }

        projects[idx].title = sanitizedBase.isEmpty ? trimmed : sanitizedBase
        projects[idx].updatedAt = Date()
        projects.sort(by: sortOrder.precedes)
        saveIndex()
    }

    private func updateSplitPointsJSONMetadata(
        at jsonURL: URL,
        newVideoFileName: String,
        newTitle: String
    ) {
        guard let data = try? Data(contentsOf: jsonURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let doc = try? dec.decode(ExportSplitPointsDocument.self, from: data) else { return }

        let updatedDoc = ExportSplitPointsDocument(
            version: doc.version,
            videoFileName: newVideoFileName,
            sourceFileName: doc.sourceFileName,
            originalSourceFileName: doc.originalSourceFileName,
            originalDuration: doc.originalDuration,
            sourceDuration: doc.sourceDuration,
            timeReference: doc.timeReference,
            title: newTitle,
            exportedAt: doc.exportedAt,
            totalDuration: doc.totalDuration,
            segmentCount: doc.segmentCount,
            splitPoints: doc.splitPoints,
            segments: doc.segments
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let newData = try? enc.encode(updatedDoc) {
            try? newData.write(to: jsonURL, options: [.atomic])
        }
    }

    func toggleCompleted(_ id: UUID) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[idx].isCompleted = !projects[idx].completed
        projects[idx].updatedAt = Date()
        let updated = projects[idx]
        saveIndex()
        if updated.completed {
            ensureSplitPointsJSON(for: updated, overwrite: false)
        }
    }

    func removeReference(_ project: VideoProject) {
        guard project.referencedPath != nil, pendingTrash[project.id] == nil else { return }
        removeOriginalFromIndex(project, sourceURL: videoURL(for: project))
    }

    func delete(_ id: UUID) {
        moveToTrash(id)
    }

    /// 仅允许处理仍属于当前目录和当前项目的文件。冷启动扫描可能还未完成。
    func originalForExport(sourceURL: URL, projectID: UUID) -> VideoProject? {
        let key = ProjectKey(folderKey(sourceURL.deletingLastPathComponent()), sourceURL.lastPathComponent)
        guard let project = projects.first(where: { $0.id == projectID }) ?? savedProjectsByFile[key],
              project.id == projectID, ProjectKey(project) == key,
              videoURL(for: project).standardizedFileURL == sourceURL.standardizedFileURL else { return nil }
        return project
    }

    func backupOriginalToTrash(sourceURL: URL, projectID: UUID,
                               expected: ExportSourceIdentity? = nil) async -> URL? {
        guard var backup = originalForExport(sourceURL: sourceURL, projectID: projectID),
              pendingTrash[projectID] == nil else { return nil }
        ensureDirectories()
        guard hasLocalTrashDirectory else { return nil }
        if trashedProjects.contains(where: { $0.id == projectID }) || trashedVideoExists(backup) {
            backup.id = UUID()
            backup.coverFileName = nil
        }
        backup.referencedPath = nil
        backup.deletedAt = Date()
        backup.trashBackupPending = true
        pendingTrash[projectID] = backup
        guard saveTrashIndex() else {
            pendingTrash.removeValue(forKey: projectID)
            return nil
        }
        let destination = trashedVideoURL(for: backup)
        let temporary = trashDir.appendingPathComponent(".copy-\(backup.id.uuidString)")
        let ready = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            defer { try? fm.removeItem(at: temporary) }
            guard let before = ExportFileStamp(sourceURL), expected?.matches(url: sourceURL) != false else { return false }
            do {
                do { try fm.linkItem(at: sourceURL, to: temporary) }
                catch { try fm.copyItem(at: sourceURL, to: temporary) }
                guard ExportFileStamp(temporary)?.size == before.size,
                      ExportFileStamp(sourceURL) == before else { return false }
                try fm.moveItem(at: temporary, to: destination)
                Self.setBackupExclusion(true, for: destination)
                return true
            } catch {
                return false
            }
        }.value
        guard ready else {
            pendingTrash.removeValue(forKey: projectID)
            saveTrashIndex()
            return nil
        }
        return destination
    }

    @discardableResult
    func moveToTrash(sourceURL: URL, projectID: UUID, expected: ExportSourceIdentity? = nil) async -> Bool {
        guard let project = originalForExport(sourceURL: sourceURL, projectID: projectID) else { return false }
        let folder = sourceURL.deletingLastPathComponent()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard let identity = await Task.detached(priority: .utility, operation: {
            expected ?? ExportSourceIdentity.capture(for: sourceURL)
        }).value,
        let backup = await backupOriginalToTrash(sourceURL: sourceURL, projectID: projectID, expected: identity)
        else { return false }

        let removed = await Task.detached(priority: .utility) {
            guard identity.matches(url: sourceURL) else { return false }
            do {
                try FileManager.default.removeItem(at: sourceURL)
                return true
            } catch { return false }
        }.value
        guard removed else {
            await abortTrashedOriginalBackup(backup, projectID: projectID, sourceURL: sourceURL, expected: identity)
            return false
        }
        commitTrashedOriginal(project, sourceURL: sourceURL)
        return true
    }

    private func removeOriginalFromIndex(_ original: VideoProject, sourceURL: URL) {
        invalidateScan()
        guard original.folderKey == folderKey(sourceURL.deletingLastPathComponent()) else { return }
        projects.removeAll { $0.id == original.id && $0.videoFileName == original.videoFileName }
        if savedProjectsByFile[ProjectKey(original)]?.id == original.id {
            savedProjectsByFile.removeValue(forKey: ProjectKey(original))
        }
        let cache = projectCacheDir(for: original)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: cache) }
        saveIndex()
    }

    func commitTrashedOriginal(_ original: VideoProject, sourceURL: URL) {
        guard var backup = pendingTrash.removeValue(forKey: original.id) else { return }
        Self.setBackupExclusion(true, for: trashedVideoURL(for: backup))
        removeOriginalFromIndex(original, sourceURL: sourceURL)
        backup.trashBackupPending = nil
        trashedProjects.insert(backup, at: 0)
        // If finalization fails, the durable pending record still locates the backup.
        saveTrashIndex()
    }

    func abortTrashedOriginalBackup(_ url: URL, projectID: UUID, sourceURL: URL,
                                    expected: ExportSourceIdentity) async {
        guard var item = pendingTrash[projectID], trashedVideoURL(for: item) == url else { return }
        let discarded = await Task.detached(priority: .utility) {
            guard expected.matches(url: sourceURL) else { return false }
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch { return false }
        }.value
        pendingTrash.removeValue(forKey: projectID)
        if !discarded {
            Self.setBackupExclusion(true, for: url)
            item.trashBackupPending = nil
            trashedProjects.insert(item, at: 0)
        }
        saveTrashIndex()
    }

    func moveToTrash(_ id: UUID) {
        guard let project = projects.first(where: { $0.id == id }), pendingTrash[id] == nil else { return }
        if project.folderKey == Self.multiTrackFolderKey {
            // 纯多轨组合项目只移除项目记录与封面，绝不删除任何原始视频文件
            projects.removeAll { $0.id == id }
            savedProjectsByFile.removeValue(forKey: ProjectKey(project))
            if let cover = coverURL(for: project) {
                try? fileManager.removeItem(at: cover)
            }
            try? fileManager.removeItem(at: projectCacheDir(for: project))
            saveIndex()
            return
        }
        let source = videoURL(for: project)
        if !fileManager.fileExists(atPath: source.path) {
            removeOriginalFromIndex(project, sourceURL: source)
            return
        }
        Task { await moveToTrash(sourceURL: source, projectID: id) }
    }

    @discardableResult
    func restoreFromTrash(_ id: UUID) async -> Bool {
        guard !indexLocked, var project = trashedProjects.first(where: { $0.id == id }),
              let folderURL = selectedFolderURL, restoringTrash.insert(id).inserted else { return false }
        let scoped = folderURL.startAccessingSecurityScopedResource()
        defer {
            if scoped { folderURL.stopAccessingSecurityScopedResource() }
            restoringTrash.remove(id)
        }
        let srcURL = trashedVideoURL(for: project)
        let localFolder = isInsideProjectDirectory(folderURL)
        let targetURL = uniqueDestinationURL(in: folderURL, preferredFileName: project.videoFileName)
        if project.duration <= 0 {
            // Legacy backup without a saved project: rebuild its initial clip before restoring.
            let duration = await MediaEngine.shared.duration(for: srcURL)
            if duration.isFinite, duration > 0 {
                project.duration = duration
                project.clips = [ClipSegment(id: ClipSegment.newID(), srcStart: 0, srcEnd: duration,
                                             markedDelete: false, tag: "")]
            }
        }
        do {
            try await Task.detached(priority: .utility) {
                // Clear the file flag while the directory still excludes it. A move
                // across volumes can copy metadata to a provider we cannot edit.
                if !localFolder { Self.setBackupExclusion(false, for: srcURL) }
                try FileManager.default.moveItem(at: srcURL, to: targetURL)
                if localFolder { Self.setBackupExclusion(true, for: targetURL) }
            }.value
        } catch {
            Self.setBackupExclusion(true, for: srcURL)
            return false
        }
        if savedProjectsByFile.values.contains(where: { $0.id == project.id }) {
            project.id = UUID()
            project.coverFileName = nil
        }
        project.videoFileName = targetURL.lastPathComponent
        invalidateScan()
        let metadata = try? targetURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        project.fileSize = metadata?.fileSize
        project.sourceModifiedAt = metadata?.contentModificationDate
        project.deletedAt = nil
        project.updatedAt = Date()

        project.folderKey = folderKey(folderURL)
        project.sourceFingerprint = ExportSourceIdentity.fingerprint(for: targetURL)
        project.sourceSample = nil // Re-sample on the next scan after the restore transaction.
        guard saveIndex(restoring: project) else {
            // Keep the original trash record until the restored edits are durable.
            await Task.detached(priority: .utility) {
                try? FileManager.default.moveItem(at: targetURL, to: srcURL)
                Self.setBackupExclusion(true, for: srcURL)
            }.value
            return false
        }
        trashedProjects.removeAll { $0.id == id }
        if !saveTrashIndex() { indexWarning = "list.index.write_failed" }
        guard selectedFolderURL == folderURL else { return true }
        projects.removeAll { ProjectKey($0) == ProjectKey(project) }
        projects.insert(project, at: 0)
        projects.sort(by: sortOrder.precedes)
        return true
    }

    func permanentlyDelete(_ id: UUID) {
        guard !restoringTrash.contains(id),
              let idx = trashedProjects.firstIndex(where: { $0.id == id }) else { return }
        let project = trashedProjects.remove(at: idx)

        let videoFile = trashedVideoURL(for: project)
        if fileManager.fileExists(atPath: videoFile.path) {
            try? fileManager.removeItem(at: videoFile)
        }
        if let cover = coverURL(for: project) {
            try? fileManager.removeItem(at: cover)
        }
        try? fileManager.removeItem(at: projectCacheDir(for: project))
        saveTrashIndex()
    }

    func emptyTrash() {
        let all = trashedProjects.filter { !restoringTrash.contains($0.id) }
        trashedProjects.removeAll { !restoringTrash.contains($0.id) }
        for project in all {
            let videoFile = trashedVideoURL(for: project)
            if fileManager.fileExists(atPath: videoFile.path) {
                try? fileManager.removeItem(at: videoFile)
            }
            if let cover = coverURL(for: project) {
                try? fileManager.removeItem(at: cover)
            }
            try? fileManager.removeItem(at: projectCacheDir(for: project))
        }
        saveTrashIndex()
    }

    private func uniqueDestinationURL(in folderURL: URL, preferredFileName: String) -> URL {
        let preferred = folderURL.appendingPathComponent(preferredFileName)
        if !fileManager.fileExists(atPath: preferred.path), !fileManager.fileExists(atPath: MediaEngine.splitPointsURL(for: preferred).path) {
            return preferred
        }
        let base = preferred.deletingPathExtension().lastPathComponent
        let ext = preferred.pathExtension
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            let candidate = folderURL.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path), !fileManager.fileExists(atPath: MediaEngine.splitPointsURL(for: candidate).path) {
                return candidate
            }
            counter += 1
        }
    }
}
