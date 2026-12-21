import AVFoundation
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
    private let bookmarkURL: URL

    private nonisolated(unsafe) var activeScopedURL: URL?
    /// 按文件名缓存历史编辑记录（切换或刷新文件夹后保留片段与标删状态）
    private var savedProjectsByFile: [String: VideoProject] = [:]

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
        "mp4", "mov", "m4v", "mkv", "avi", "3gp", "ts", "mts"
    ]

    init() {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        rootDir = docs.appendingPathComponent("ClipFlow", isDirectory: true)
        coversDir = rootDir.appendingPathComponent("Covers", isDirectory: true)
        cacheDir = rootDir.appendingPathComponent("Cache", isDirectory: true)
        trashDir = rootDir.appendingPathComponent("Trash", isDirectory: true)
        indexURL = rootDir.appendingPathComponent("projects.json")
        trashIndexURL = rootDir.appendingPathComponent("trash.json")
        bookmarkURL = rootDir.appendingPathComponent("folder_bookmark.bin")

        ensureDirectories()
        loadSavedIndex()
        loadTrashIndex()
        restoreFolderBookmark()
    }

    deinit {
        activeScopedURL?.stopAccessingSecurityScopedResource()
    }

    var selectedFolderName: String? {
        selectedFolderURL?.lastPathComponent
    }

    private func ensureDirectories() {
        try? fileManager.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: coversDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: trashDir, withIntermediateDirectories: true)
    }

    private func loadSavedIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? decoder.decode([VideoProject].self, from: data) else {
            savedProjectsByFile = [:]
            return
        }
        var map: [String: VideoProject] = [:]
        for item in decoded {
            map[item.videoFileName] = item
        }
        savedProjectsByFile = map
    }

    private func saveIndex() {
        ensureDirectories()
        for p in projects {
            savedProjectsByFile[p.videoFileName] = p
        }
        let all = Array(savedProjectsByFile.values)
        guard let data = try? encoder.encode(all) else { return }
        try? data.write(to: indexURL, options: [.atomic])
    }

    private func loadTrashIndex() {
        guard let data = try? Data(contentsOf: trashIndexURL),
              let decoded = try? decoder.decode([VideoProject].self, from: data) else {
            trashedProjects = []
            return
        }
        trashedProjects = decoded.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    private func saveTrashIndex() {
        ensureDirectories()
        guard let data = try? encoder.encode(trashedProjects) else { return }
        try? data.write(to: trashIndexURL, options: [.atomic])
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

        if isStale, let refreshed = try? url.bookmarkData(options: Self.bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            try? refreshed.write(to: bookmarkURL, options: [.atomic])
        }

        Task {
            await refreshFolder()
        }
    }

    func selectFolder(_ url: URL) async throws {
        ensureDirectories()
        let accessed = url.startAccessingSecurityScopedResource()
        guard accessed else {
            throw ProjectStoreError.folderAccessDenied
        }

        if let oldURL = activeScopedURL, oldURL != url {
            oldURL.stopAccessingSecurityScopedResource()
        }

        activeScopedURL = url
        selectedFolderURL = url

        if let bookmark = try? url.bookmarkData(options: Self.bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            try? bookmark.write(to: bookmarkURL, options: [.atomic])
        }

        await refreshFolder()
    }

    func refreshFolder(markCompletedFileName: String? = nil) async {
        guard let folderURL = selectedFolderURL else {
            projects = []
            return
        }

        isScanning = true
        scanMessage = L10n.t("list.scanning")

        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .contentTypeKey]
        let fileURLs: [URL]
        do {
            let contents = try fileManager.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
            fileURLs = contents.filter { Self.isVideoFile($0) }
        } catch {
            isScanning = false
            scanMessage = nil
            return
        }

        var scanned: [VideoProject] = []
        let total = fileURLs.count

        for (idx, fileURL) in fileURLs.enumerated() {
            let fileName = fileURL.lastPathComponent
            let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()

            if var existing = savedProjectsByFile[fileName] {
                if let cover = existing.coverFileName {
                    let coverPath = coversDir.appendingPathComponent(cover).path
                    if !fileManager.fileExists(atPath: coverPath) {
                        existing.coverFileName = await generateCoverFile(for: fileURL, projectID: existing.id, duration: existing.duration)
                    }
                } else {
                    existing.coverFileName = await generateCoverFile(for: fileURL, projectID: existing.id, duration: existing.duration)
                }
                if let markCompletedFileName, fileName == markCompletedFileName {
                    existing.isCompleted = true
                    savedProjectsByFile[fileName] = existing
                }
                scanned.append(existing)
                continue
            }

            if total > 0 {
                scanMessage = L10n.f("list.scanning.progress", idx + 1, total)
            }

            let asset = AVURLAsset(
                url: fileURL,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
            )
            let durCM = (try? await asset.load(.duration)) ?? .invalid
            let dur = durCM.seconds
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

            let project = VideoProject(
                id: id,
                title: title,
                originalBaseName: baseName.isEmpty ? title : baseName,
                videoFileName: fileName,
                coverFileName: coverFileName,
                duration: dur,
                createdAt: modDate,
                updatedAt: modDate,
                clips: [initialClip],
                isCompleted: (markCompletedFileName != nil && fileName == markCompletedFileName) ? true : nil
            )
            savedProjectsByFile[fileName] = project
            scanned.append(project)
        }

        projects = scanned.sorted { $0.updatedAt > $1.updatedAt }
        saveIndex()
        isScanning = false
        scanMessage = nil
    }

    private func generateCoverFile(for videoURL: URL, projectID: UUID, duration: Double) async -> String? {
        guard let coverImage = await MediaEngine.shared.generateCover(for: videoURL, duration: duration),
              let jpegData = coverImage.jpegData(compressionQuality: 0.78) else {
            return nil
        }
        let name = "\(projectID.uuidString).jpg"
        let dst = coversDir.appendingPathComponent(name)
        guard (try? jpegData.write(to: dst, options: [.atomic])) != nil else {
            return nil
        }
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
        fileManager.fileExists(atPath: videoURL(for: project).path)
    }

    func trashedVideoExists(_ project: VideoProject) -> Bool {
        fileManager.fileExists(atPath: trashedVideoURL(for: project).path)
    }

    // MARK: - 更新 / 重命名 / 删除

    func updateClips(projectID: UUID, clips: [ClipSegment]) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[idx].clips = clips
        projects[idx].updatedAt = Date()
        let updated = projects[idx]
        savedProjectsByFile[updated.videoFileName] = updated
        projects.sort { $0.updatedAt > $1.updatedAt }
        saveIndex()
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[idx].title = trimmed
        projects[idx].updatedAt = Date()
        let updated = projects[idx]
        savedProjectsByFile[updated.videoFileName] = updated
        projects.sort { $0.updatedAt > $1.updatedAt }
        saveIndex()
    }

    func toggleCompleted(_ id: UUID) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[idx].isCompleted = !projects[idx].completed
        let updated = projects[idx]
        savedProjectsByFile[updated.videoFileName] = updated
        saveIndex()
    }

    func delete(_ id: UUID) {
        moveToTrash(id)
    }

    func moveToTrash(_ id: UUID) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        ensureDirectories()

        var project = projects.remove(at: idx)
        savedProjectsByFile.removeValue(forKey: project.videoFileName)

        let srcURL = videoURL(for: project)
        let dstURL = trashedVideoURL(for: project)
        if fileManager.fileExists(atPath: srcURL.path) {
            if fileManager.fileExists(atPath: dstURL.path) {
                try? fileManager.removeItem(at: dstURL)
            }
            try? fileManager.moveItem(at: srcURL, to: dstURL)
        }
        try? fileManager.removeItem(at: projectCacheDir(for: project))

        project.deletedAt = Date()
        trashedProjects.insert(project, at: 0)
        trashedProjects.sort { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        saveIndex()
        saveTrashIndex()
    }

    @discardableResult
    func restoreFromTrash(_ id: UUID) -> Bool {
        guard let idx = trashedProjects.firstIndex(where: { $0.id == id }),
              let folderURL = selectedFolderURL else {
            return false
        }

        var project = trashedProjects[idx]
        let srcURL = trashedVideoURL(for: project)
        guard fileManager.fileExists(atPath: srcURL.path) else {
            return false
        }

        let targetURL = uniqueDestinationURL(in: folderURL, preferredFileName: project.videoFileName)
        do {
            try fileManager.moveItem(at: srcURL, to: targetURL)
        } catch {
            return false
        }

        trashedProjects.remove(at: idx)
        project.videoFileName = targetURL.lastPathComponent
        project.deletedAt = nil
        project.updatedAt = Date()

        savedProjectsByFile[project.videoFileName] = project
        projects.insert(project, at: 0)
        projects.sort { $0.updatedAt > $1.updatedAt }
        saveIndex()
        saveTrashIndex()
        return true
    }

    func permanentlyDelete(_ id: UUID) {
        guard let idx = trashedProjects.firstIndex(where: { $0.id == id }) else { return }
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
        let all = trashedProjects
        trashedProjects.removeAll()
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
        if !fileManager.fileExists(atPath: preferred.path) {
            return preferred
        }
        let base = preferred.deletingPathExtension().lastPathComponent
        let ext = preferred.pathExtension
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            let candidate = folderURL.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }
}
