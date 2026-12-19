import AVFoundation
import Foundation
import UIKit

enum ProjectStoreError: LocalizedError {
    case invalidDuration

    var errorDescription: String? {
        switch self {
        case .invalidDuration:
            return "无法读取视频时长"
        }
    }
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [VideoProject] = []
    @Published var isImporting = false
    @Published var importMessage: String?

    private let fileManager = FileManager.default
    let rootDir: URL
    let videosDir: URL
    let coversDir: URL
    let cacheDir: URL
    private let indexURL: URL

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

    private static let titleDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    init() {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        rootDir = docs.appendingPathComponent("ClipFlow", isDirectory: true)
        videosDir = rootDir.appendingPathComponent("Videos", isDirectory: true)
        coversDir = rootDir.appendingPathComponent("Covers", isDirectory: true)
        cacheDir = rootDir.appendingPathComponent("Cache", isDirectory: true)
        indexURL = rootDir.appendingPathComponent("projects.json")

        ensureDirectories()
        loadIndex()
    }

    private func ensureDirectories() {
        try? fileManager.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: videosDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: coversDir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? decoder.decode([VideoProject].self, from: data) else {
            projects = []
            return
        }
        projects = decoded.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func saveIndex() {
        ensureDirectories()
        guard let data = try? encoder.encode(projects) else { return }
        try? data.write(to: indexURL, options: [.atomic])
    }

    // MARK: - 路径访问

    func videoURL(for project: VideoProject) -> URL {
        videosDir.appendingPathComponent(project.videoFileName)
    }

    func coverURL(for project: VideoProject) -> URL? {
        guard let name = project.coverFileName, !name.isEmpty else { return nil }
        return coversDir.appendingPathComponent(name)
    }

    func projectCacheDir(for project: VideoProject) -> URL {
        cacheDir.appendingPathComponent(project.id.uuidString, isDirectory: true)
    }

    func videoExists(_ project: VideoProject) -> Bool {
        fileManager.fileExists(atPath: videoURL(for: project).path)
    }

    // MARK: - 导入 / 更新 / 重命名 / 删除

    func importVideo(from sourceURL: URL, suggestedTitle: String?, move: Bool) async throws -> VideoProject {
        ensureDirectories()

        let id = UUID()
        let rawExt = sourceURL.pathExtension.lowercased()
        let ext = rawExt.isEmpty ? "mov" : rawExt
        let videoFileName = "\(id.uuidString).\(ext)"
        let dstURL = videosDir.appendingPathComponent(videoFileName)

        try? fileManager.removeItem(at: dstURL)
        if move {
            try fileManager.moveItem(at: sourceURL, to: dstURL)
        } else {
            try fileManager.copyItem(at: sourceURL, to: dstURL)
        }

        let asset = AVURLAsset(url: dstURL)
        let durCM = (try? await asset.load(.duration)) ?? .invalid
        let dur = durCM.seconds
        guard dur.isFinite, dur > 0.3 else {
            try? fileManager.removeItem(at: dstURL)
            throw ProjectStoreError.invalidDuration
        }

        var coverFileName: String?
        if let coverImage = await MediaEngine.shared.generateCover(for: dstURL, duration: dur),
           let jpegData = coverImage.jpegData(compressionQuality: 0.8) {
            let name = "\(id.uuidString).jpg"
            let coverDst = coversDir.appendingPathComponent(name)
            if (try? jpegData.write(to: coverDst, options: [.atomic])) != nil {
                coverFileName = name
            }
        }

        let now = Date()
        let cleanedTitle = suggestedTitle
            .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let title: String
        if let cleanedTitle, !cleanedTitle.isEmpty {
            title = cleanedTitle
        } else {
            title = "视频 " + Self.titleDateFormatter.string(from: now)
        }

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
            originalBaseName: title,
            videoFileName: videoFileName,
            coverFileName: coverFileName,
            duration: dur,
            createdAt: now,
            updatedAt: now,
            clips: [initialClip]
        )

        projects.insert(project, at: 0)
        saveIndex()
        return project
    }

    func updateClips(projectID: UUID, clips: [ClipSegment]) {
        guard let idx = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[idx].clips = clips
        projects[idx].updatedAt = Date()
        projects.sort { $0.updatedAt > $1.updatedAt }
        saveIndex()
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[idx].title = trimmed
        projects[idx].updatedAt = Date()
        projects.sort { $0.updatedAt > $1.updatedAt }
        saveIndex()
    }

    func delete(_ id: UUID) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        let project = projects.remove(at: idx)
        try? fileManager.removeItem(at: videoURL(for: project))
        if let cover = coverURL(for: project) {
            try? fileManager.removeItem(at: cover)
        }
        try? fileManager.removeItem(at: projectCacheDir(for: project))
        saveIndex()
    }
}
