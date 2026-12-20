import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ProjectListView: View {
    @StateObject private var store = ProjectStore()

    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var pickerItems: [PhotosPickerItem] = []

    @State private var editingProject: VideoProject?

    @State private var renamingProject: VideoProject?
    @State private var renameText = ""
    @State private var showRenameAlert = false

    @State private var deletingProject: VideoProject?

    @State private var errorMessage: String?
    @State private var showErrorAlert = false

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .full
        return f
    }()

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                if store.projects.isEmpty {
                    emptyStateView
                } else {
                    projectList
                }
            }

            if store.isImporting {
                importingOverlay
            }
        }
        .preferredColorScheme(.dark)
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $pickerItems,
            maxSelectionCount: 0,
            matching: .videos,
            photoLibrary: .shared()
        )
        .onChange(of: pickerItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            importFromPhotos(items: newItems)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                importFromFiles(urls: urls)
            case .failure(let error):
                presentError(error.localizedDescription)
            }
        }
        .fullScreenCover(item: $editingProject) { project in
            EditorRootView(project: project, store: store) {
                editingProject = nil
            }
        }
        .alert("重命名项目", isPresented: $showRenameAlert) {
            TextField("输入新名称", text: $renameText)
            Button("取消", role: .cancel) {
                renamingProject = nil
            }
            Button("保存") {
                if let p = renamingProject {
                    store.rename(p.id, to: renameText)
                }
                renamingProject = nil
            }
        }
        .alert("导入失败", isPresented: $showErrorAlert) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "发生未知错误")
        }
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("轻剪")
                    .font(.system(size: 28, weight: .heavy))
                    .foregroundStyle(.white)
                Text("极速搓轨 · 批量删段")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }

            Spacer()

            Menu {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("从相册导入", systemImage: "photo.on.rectangle.angled")
                }
                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件导入", systemImage: "folder")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(ClipFlowTheme.cutGradient)
                    .clipShape(Circle())
                    .shadow(color: ClipFlowTheme.accentOrange.opacity(0.45), radius: 8, y: 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    // MARK: - 空状态

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "film.stack")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            VStack(spacing: 6) {
                Text("还没有视频")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Text("导入一段视频，开始极速搓轨剪辑")
                    .font(.system(size: 13))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }

            HStack(spacing: 12) {
                Button {
                    showPhotoPicker = true
                } label: {
                    Label("从相册导入", systemImage: "photo.on.rectangle")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(ClipFlowTheme.iosBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件导入", systemImage: "folder")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(ClipFlowTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 11)
                                .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    // MARK: - 项目列表

    private var projectList: some View {
        List {
            ForEach(store.projects) { project in
                let exists = store.videoExists(project)
                projectCard(project: project, exists: exists)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard exists else { return }
                        editingProject = project
                    }
                    .confirmationDialog(
                        "确定删除「\(project.title)」？",
                        isPresented: Binding(
                            get: { deletingProject?.id == project.id },
                            set: { if !$0 && deletingProject?.id == project.id { deletingProject = nil } }
                        ),
                        titleVisibility: .visible
                    ) {
                        Button("删除", role: .destructive) {
                            deletingProject = nil
                            withAnimation {
                                store.delete(project.id)
                            }
                        }
                        Button("取消", role: .cancel) {
                            deletingProject = nil
                        }
                    } message: {
                        Text("删除后无法恢复（不影响系统相册原视频）")
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            deletingProject = project
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .tint(ClipFlowTheme.iosRed)
                    }
                    .contextMenu {
                        Button {
                            renamingProject = project
                            renameText = project.title
                            showRenameAlert = true
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            deletingProject = project
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func projectCard(project: VideoProject, exists: Bool) -> some View {
        HStack(spacing: 12) {
            // 封面缩略图 112×63
            ZStack(alignment: .bottomTrailing) {
                coverImage(for: project)
                    .frame(width: 112, height: 63)
                    .background(ClipFlowTheme.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Text(ClipFlowTheme.fmtShort(project.duration))
                    .font(ClipFlowTheme.mono(9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.72))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(4)
            }

            // 右侧信息
            VStack(alignment: .leading, spacing: 5) {
                Text(project.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(exists ? .white : ClipFlowTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    if exists {
                        Text("\(project.clipCount) 段 · 保留 \(ClipFlowTheme.fmtShort(project.keptDuration))")
                            .font(ClipFlowTheme.mono(10.5, weight: .medium))
                            .foregroundStyle(ClipFlowTheme.textSecondary)
                            .lineLimit(1)

                        if project.markedCount > 0 {
                            Text("待删 \(project.markedCount)")
                                .font(ClipFlowTheme.mono(9.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(ClipFlowTheme.iosRed)
                                .clipShape(Capsule())
                        }
                    } else {
                        Text("文件丢失")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(ClipFlowTheme.iosRed)
                    }
                }

                Text(Self.relativeFormatter.localizedString(for: project.updatedAt, relativeTo: Date()) + "编辑")
                    .font(.system(size: 10.5))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .opacity(exists ? 1.0 : 0.72)
    }

    @ViewBuilder
    private func coverImage(for project: VideoProject) -> some View {
        if let url = store.coverURL(for: project),
           let uiImage = UIImage(contentsOfFile: url.path) {
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                ClipFlowTheme.bgSurface
                Image(systemName: "film")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }
        }
    }

    // MARK: - 导入遮罩

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.1)
                Text(store.importMessage ?? "正在导入…")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .background(Color(hex: 0x1E1E26, opacity: 0.96))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    // MARK: - 导入逻辑

    private func importFromPhotos(items: [PhotosPickerItem]) {
        Task {
            store.isImporting = true
            let total = items.count
            var lastError: String?

            for (idx, item) in items.enumerated() {
                store.importMessage = "正在导入 \(idx + 1)/\(total)…"
                do {
                    if let file = try await item.loadTransferable(type: PickedVideoFile.self) {
                        _ = try await store.importVideo(
                            from: file.url,
                            suggestedTitle: file.originalName,
                            move: true
                        )
                    }
                } catch {
                    lastError = error.localizedDescription
                }
            }

            store.isImporting = false
            store.importMessage = nil
            pickerItems = []

            if let lastError {
                presentError(lastError)
            }
        }
    }

    private func importFromFiles(urls: [URL]) {
        Task {
            store.isImporting = true
            let total = urls.count
            var lastError: String?

            for (idx, url) in urls.enumerated() {
                store.importMessage = "正在导入 \(idx + 1)/\(total)…"
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    _ = try await store.importVideo(
                        from: url,
                        suggestedTitle: url.lastPathComponent,
                        move: false
                    )
                } catch {
                    lastError = error.localizedDescription
                }
            }

            store.isImporting = false
            store.importMessage = nil

            if let lastError {
                presentError(lastError)
            }
        }
    }

    private func presentError(_ message: String) {
        errorMessage = message
        showErrorAlert = true
    }
}

/// 将 PhotosPicker 选中的视频拷贝到临时沙盒 URL，同时保留原始文件名
struct PickedVideoFile: Transferable {
    let url: URL
    let originalName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let original = received.file.lastPathComponent
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("imported_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedVideoFile(url: dst, originalName: original)
        }
    }
}
