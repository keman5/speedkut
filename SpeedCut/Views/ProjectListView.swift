import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

private enum ProjectFilter: String, CaseIterable, Identifiable {
    case all
    case unedited
    case completed

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: return "list.filter.all"
        case .unedited: return "list.filter.unedited"
        case .completed: return "list.filter.completed"
        }
    }
}

struct ProjectListView: View {
    @EnvironmentObject private var languageManager: LanguageManager
    @StateObject private var store = ProjectStore()

    @State private var showFolderPicker = false
    @State private var editingProject: VideoProject?
    @State private var selectedFilter: ProjectFilter = .all
    @State private var revealedRowID: UUID?

    @State private var renamingProject: VideoProject?
    @State private var renameText = ""
    @State private var showRenameAlert = false

    @State private var deletingProject: VideoProject?

    @State private var errorMessage: String?
    @State private var showErrorAlert = false

    private var uneditedCount: Int {
        store.projects.filter { !$0.completed }.count
    }

    private var completedCount: Int {
        store.projects.filter { $0.completed }.count
    }

    private var filteredProjects: [VideoProject] {
        switch selectedFilter {
        case .all:
            return store.projects
        case .unedited:
            return store.projects.filter { !$0.completed }
        case .completed:
            return store.projects.filter { $0.completed }
        }
    }

    private func count(for filter: ProjectFilter) -> Int {
        switch filter {
        case .all: return store.projects.count
        case .unedited: return uneditedCount
        case .completed: return completedCount
        }
    }

    private func relativeEditedText(for date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = languageManager.locale
        f.unitsStyle = .full
        let rel = f.localizedString(for: date, relativeTo: Date())
        return L10n.f("list.card.edited", rel)
    }

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                if store.selectedFolderURL != nil && !store.projects.isEmpty {
                    filterBar
                }

                if store.selectedFolderURL == nil {
                    noFolderEmptyState
                } else if store.projects.isEmpty {
                    emptyFolderState
                } else if filteredProjects.isEmpty {
                    emptyFilterState
                } else {
                    projectList
                }
            }

            if store.isScanning {
                scanningOverlay
            }

            #if os(macOS)
            if let project = editingProject {
                EditorRootView(project: project, store: store) {
                    editingProject = nil
                }
                .id(project.id)
                .transition(.opacity)
            }
            #endif
        }
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                handleSelectedFolder(url)
            case .failure(let error):
                presentError(error.localizedDescription)
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $editingProject) { project in
            EditorRootView(project: project, store: store) {
                editingProject = nil
            }
        }
        #endif
        .alert(L10n.t("list.rename.title"), isPresented: $showRenameAlert) {
            TextField(L10n.t("list.rename.placeholder"), text: $renameText)
            Button(L10n.t("common.cancel"), role: .cancel) {
                renamingProject = nil
            }
            Button(L10n.t("common.save")) {
                if let p = renamingProject {
                    store.rename(p.id, to: renameText)
                }
                renamingProject = nil
            }
        }
        .alert(L10n.t("list.folder.failed.title"), isPresented: $showErrorAlert) {
            Button(L10n.t("common.ok"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? L10n.t("list.import.failed.unknown"))
        }
    }

    // MARK: - 顶部标题栏

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("app.name"))
                    .font(.system(size: 28, weight: .heavy))
                    .foregroundStyle(.white)

                if let folderName = store.selectedFolderName {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(folderName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                } else {
                    Text(L10n.t("app.subtitle"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textMuted)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                Menu {
                    Section(L10n.t("lang.menu.title")) {
                        ForEach(AppLanguage.allCases) { option in
                            Button {
                                languageManager.language = option
                            } label: {
                                if languageManager.language == option {
                                    Label(L10n.t(option.displayNameKey), systemImage: "checkmark")
                                } else {
                                    Text(L10n.t(option.displayNameKey))
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textPrimary)
                        .frame(width: 30, height: 30)
                        .background(ClipFlowTheme.bgSurface)
                        .overlay(
                            Circle()
                                .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                        )
                        .clipShape(Circle())
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                #endif
                .fixedSize()
                .focusEffectDisabled()
                .accessibilityLabel(L10n.t("lang.menu.title"))

                if store.selectedFolderURL != nil {
                    Button {
                        Task { await store.refreshFolder() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(ClipFlowTheme.textPrimary)
                            .frame(width: 30, height: 30)
                            .background(ClipFlowTheme.bgSurface)
                            .overlay(
                                Circle()
                                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                            )
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .focusEffectDisabled()
                    .accessibilityLabel(L10n.t("list.refresh"))
                }

                Button {
                    showFolderPicker = true
                } label: {
                    Image(systemName: store.selectedFolderURL == nil ? "folder.badge.plus" : "folder")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(ClipFlowTheme.cutGradient)
                        .clipShape(Circle())
                        .shadow(color: ClipFlowTheme.accentOrange.opacity(0.45), radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .focusEffectDisabled()
                .accessibilityLabel(L10n.t(store.selectedFolderURL == nil ? "list.select_folder" : "list.change_folder"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .focusEffectDisabled()
    }

    // MARK: - 未选择文件夹空状态

    private var noFolderEmptyState: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "folder.badge.plus")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            VStack(spacing: 6) {
                Text(L10n.t("list.empty.no_folder.title"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Text(L10n.t("list.empty.no_folder.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                    .multilineTextAlignment(.center)
            }

            Button {
                showFolderPicker = true
            } label: {
                Label(L10n.t("list.select_folder"), systemImage: "folder.badge.plus")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 42)
                    .background(ClipFlowTheme.iosBlue)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    // MARK: - 文件夹内无视频空状态

    private var emptyFolderState: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "film.stack")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            VStack(spacing: 6) {
                Text(L10n.t("list.empty.title"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Text(L10n.t("list.empty.folder_subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button {
                    showFolderPicker = true
                } label: {
                    Label(L10n.t("list.change_folder"), systemImage: "folder")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(ClipFlowTheme.iosBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await store.refreshFolder() }
                } label: {
                    Label(L10n.t("list.refresh"), systemImage: "arrow.clockwise")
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
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    // MARK: - 筛选条（全部 / 未剪辑 / 已完成）

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(ProjectFilter.allCases) { filter in
                let isSelected = selectedFilter == filter
                let activeColor: Color = {
                    switch filter {
                    case .all: return ClipFlowTheme.iosBlue
                    case .unedited: return ClipFlowTheme.accentOrange
                    case .completed: return ClipFlowTheme.iosGreen
                    }
                }()

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        selectedFilter = filter
                        revealedRowID = nil
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(L10n.t(filter.titleKey))
                            .font(.system(size: 12, weight: isSelected ? .bold : .semibold))
                        Text("\(count(for: filter))")
                            .font(ClipFlowTheme.mono(10.5, weight: .bold))
                            .opacity(isSelected ? 0.92 : 0.72)
                    }
                    .foregroundStyle(isSelected ? .white : ClipFlowTheme.textSecondary)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(isSelected ? activeColor : ClipFlowTheme.bgSurface)
                    .overlay(
                        Capsule()
                            .stroke(isSelected ? activeColor.opacity(0.6) : ClipFlowTheme.borderSubtle, lineWidth: 1)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var emptyFilterState: some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: selectedFilter == .completed ? "checkmark.circle" : "film")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            Text(L10n.t(selectedFilter == .completed ? "list.filter.empty.completed" : "list.filter.empty.unedited"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textSecondary)

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    // MARK: - 项目列表

    private var projectList: some View {
        GeometryReader { geo in
            #if os(macOS)
            let useGrid = true
            #else
            let useGrid = geo.size.width >= 640
            #endif

            if useGrid {
                let horizPad: CGFloat = 16
                let spacing: CGFloat = 14
                let availW = max(240, geo.size.width - horizPad * 2)
                let colCount = max(2, min(6, Int((availW + spacing) / 240)))
                let columns = Array(
                    repeating: GridItem(.flexible(minimum: 120), spacing: spacing, alignment: .top),
                    count: colCount
                )

                ScrollView {
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(filteredProjects) { project in
                            let exists = store.videoExists(project)
                            GridProjectCardView(
                                project: project,
                                exists: exists,
                                coverURL: store.coverURL(for: project),
                                editedText: relativeEditedText(for: project.updatedAt)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard exists else { return }
                                editingProject = project
                            }
                            .confirmationDialog(
                                L10n.f("list.delete.confirm.title", project.title),
                                isPresented: Binding(
                                    get: { deletingProject?.id == project.id },
                                    set: { if !$0 && deletingProject?.id == project.id { deletingProject = nil } }
                                ),
                                titleVisibility: .visible
                            ) {
                                Button(L10n.t("common.delete"), role: .destructive) {
                                    deletingProject = nil
                                    withAnimation {
                                        store.delete(project.id)
                                    }
                                }
                                Button(L10n.t("common.cancel"), role: .cancel) {
                                    deletingProject = nil
                                }
                            } message: {
                                Text(L10n.t("list.delete.confirm.message"))
                            }
                            .contextMenu {
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        store.toggleCompleted(project.id)
                                    }
                                } label: {
                                    Label(
                                        L10n.t(project.completed ? "list.action.unmark_completed" : "list.action.mark_completed"),
                                        systemImage: project.completed ? "checkmark.circle" : "checkmark.circle.fill"
                                    )
                                }
                                Button {
                                    renamingProject = project
                                    renameText = project.title
                                    showRenameAlert = true
                                } label: {
                                    Label(L10n.t("common.rename"), systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    deletingProject = project
                                } label: {
                                    Label(L10n.t("common.delete"), systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, horizPad)
                    .padding(.vertical, 10)
                }
                .scrollContentBackground(.hidden)
                .frame(width: geo.size.width, height: geo.size.height)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredProjects) { project in
                            let exists = store.videoExists(project)
                            SwipeableProjectRow(
                                projectID: project.id,
                                isCompleted: project.completed,
                                revealedRowID: $revealedRowID,
                                onTapCard: {
                                    guard exists else { return }
                                    editingProject = project
                                },
                                onTapDelete: {
                                    deletingProject = project
                                },
                                onDirectDelete: {
                                    revealedRowID = nil
                                    PlatformHaptics().notifySuccess()
                                    withAnimation(.easeOut(duration: 0.22)) {
                                        store.delete(project.id)
                                    }
                                },
                                onToggleComplete: {
                                    PlatformHaptics().light()
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        store.toggleCompleted(project.id)
                                    }
                                }
                            ) {
                                projectCard(project: project, exists: exists)
                            }
                            .confirmationDialog(
                                L10n.f("list.delete.confirm.title", project.title),
                                isPresented: Binding(
                                    get: { deletingProject?.id == project.id },
                                    set: { if !$0 && deletingProject?.id == project.id { deletingProject = nil } }
                                ),
                                titleVisibility: .visible
                            ) {
                                Button(L10n.t("common.delete"), role: .destructive) {
                                    deletingProject = nil
                                    revealedRowID = nil
                                    withAnimation {
                                        store.delete(project.id)
                                    }
                                }
                                Button(L10n.t("common.cancel"), role: .cancel) {
                                    deletingProject = nil
                                }
                            } message: {
                                Text(L10n.t("list.delete.confirm.message"))
                            }
                            .contextMenu {
                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        store.toggleCompleted(project.id)
                                    }
                                } label: {
                                    Label(
                                        L10n.t(project.completed ? "list.action.unmark_completed" : "list.action.mark_completed"),
                                        systemImage: project.completed ? "checkmark.circle" : "checkmark.circle.fill"
                                    )
                                }
                                Button {
                                    renamingProject = project
                                    renameText = project.title
                                    showRenameAlert = true
                                } label: {
                                    Label(L10n.t("common.rename"), systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    deletingProject = project
                                } label: {
                                    Label(L10n.t("common.delete"), systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
                .scrollContentBackground(.hidden)
                .refreshable {
                    await store.refreshFolder()
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    private func projectCard(project: VideoProject, exists: Bool) -> some View {
        HStack(spacing: 12) {
            // 封面缩略图 112×63
            ZStack(alignment: .bottomTrailing) {
                coverImage(for: project)
                    .frame(width: 112, height: 63)
                    .background(ClipFlowTheme.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .topLeading) {
                        if project.completed {
                            HStack(spacing: 2.5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text(L10n.t("list.card.completed"))
                                    .font(.system(size: 8.5, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(ClipFlowTheme.iosGreen.opacity(0.92))
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                            .padding(4)
                        }
                    }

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
                        Text(L10n.f("list.card.stats", project.clipCount, ClipFlowTheme.fmtShort(project.keptDuration)))
                            .font(ClipFlowTheme.mono(10.5, weight: .medium))
                            .foregroundStyle(ClipFlowTheme.textSecondary)
                            .lineLimit(1)

                        if project.markedCount > 0 {
                            Text(L10n.f("list.card.marked", project.markedCount))
                                .font(ClipFlowTheme.mono(9.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(ClipFlowTheme.iosRed)
                                .clipShape(Capsule())
                        }
                    } else {
                        Text(L10n.t("list.card.missing"))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(ClipFlowTheme.iosRed)
                    }
                }

                Text(relativeEditedText(for: project.updatedAt))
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
           let image = PlatformImage(contentsOfFile: url.path) {
            Image(platformImage: image)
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

    // MARK: - 扫描遮罩

    private var scanningOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.1)
                Text(store.scanMessage ?? L10n.t("list.scanning"))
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

    // MARK: - 选择文件夹

    private func handleSelectedFolder(_ url: URL) {
        Task {
            do {
                try await store.selectFolder(url)
            } catch {
                presentError(error.localizedDescription)
            }
        }
    }

    private func presentError(_ message: String) {
        errorMessage = message
        showErrorAlert = true
    }
}

/// 二段式左右滑动行：
/// - 第一次左滑露出「删除」按钮，第二次左滑 >= 半屏直接删除；
/// - 第一次右滑露出「标记完成/取消完成」按钮，第二次右滑 >= 半屏直接切换完成状态。
private struct SwipeableProjectRow<Content: View>: View {
    enum RevealSide {
        case none
        case trailingDelete
        case leadingComplete
    }

    let projectID: UUID
    let isCompleted: Bool
    @Binding var revealedRowID: UUID?
    let onTapCard: () -> Void
    let onTapDelete: () -> Void
    let onDirectDelete: () -> Void
    let onToggleComplete: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var revealSide: RevealSide = .none
    @State private var dragDeltaX: CGFloat = 0
    @State private var dragAxisLocked: Bool?
    @State private var crossedHalfThreshold = false
    @State private var rowWidth: CGFloat = 360

    private let haptics = PlatformHaptics()
    private let deleteRevealW: CGFloat = 88
    private let completeRevealW: CGFloat = 98
    private let stage1Trigger: CGFloat = 36

    private var baseOffset: CGFloat {
        switch revealSide {
        case .none: return 0
        case .trailingDelete: return -deleteRevealW
        case .leadingComplete: return completeRevealW
        }
    }

    private var effectiveOffset: CGFloat {
        switch revealSide {
        case .none:
            if dragDeltaX < 0 {
                if dragDeltaX >= -deleteRevealW {
                    return dragDeltaX
                }
                let extra = (-dragDeltaX - deleteRevealW) * 0.25
                return -deleteRevealW - min(24, extra)
            } else {
                if dragDeltaX <= completeRevealW {
                    return dragDeltaX
                }
                let extra = (dragDeltaX - completeRevealW) * 0.25
                return completeRevealW + min(24, extra)
            }
        case .trailingDelete:
            return max(-rowWidth, min(completeRevealW * 0.4, baseOffset + dragDeltaX))
        case .leadingComplete:
            return min(rowWidth, max(-deleteRevealW * 0.4, baseOffset + dragDeltaX))
        }
    }

    private var halfThreshold: CGFloat {
        max(120, rowWidth * 0.5)
    }

    var body: some View {
        ZStack {
            // 背景操作层（仅在露出时显示对应方向）
            actionBackgroundLayer

            // 滑动卡片主体
            content()
                .offset(x: effectiveOffset)
                .contentShape(Rectangle())
                .onTapGesture {
                    if revealSide != .none {
                        closeRow()
                    } else if revealedRowID != nil {
                        revealedRowID = nil
                    } else {
                        onTapCard()
                    }
                }
                .simultaneousGesture(swipeGesture)
        }
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        rowWidth = max(120, proxy.size.width)
                    }
                    .onChange(of: proxy.size.width) { _, newW in
                        rowWidth = max(120, newW)
                    }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onChange(of: revealedRowID) { _, newID in
            if newID != projectID && revealSide != .none {
                withAnimation(.easeOut(duration: 0.18)) {
                    revealSide = .none
                    dragDeltaX = 0
                    crossedHalfThreshold = false
                }
            }
        }
    }

    @ViewBuilder
    private var actionBackgroundLayer: some View {
        let offset = effectiveOffset
        if offset < -0.5 {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Button {
                    onTapDelete()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 16, weight: .bold))
                        Text(L10n.t(crossedHalfThreshold && revealSide == .trailingDelete ? "list.swipe.release_delete" : "common.delete"))
                            .font(.system(size: 11, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(width: max(deleteRevealW, -offset), alignment: .center)
                    .frame(maxHeight: .infinity)
                }
                .buttonStyle(.plain)
            }
            .background(ClipFlowTheme.iosRed)
        } else if offset > 0.5 {
            HStack(spacing: 0) {
                Button {
                    onToggleComplete()
                    closeRow()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: isCompleted ? "checkmark.circle" : "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                        Text(L10n.t(completeActionTitleKey))
                            .font(.system(size: 11, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(width: max(completeRevealW, offset), alignment: .center)
                    .frame(maxHeight: .infinity)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            .background(ClipFlowTheme.iosGreen)
        }
    }

    private var completeActionTitleKey: String {
        if crossedHalfThreshold && revealSide == .leadingComplete {
            return isCompleted ? "list.swipe.release_uncomplete" : "list.swipe.release_complete"
        }
        return isCompleted ? "list.swipe.uncomplete" : "list.swipe.complete"
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .onChanged { value in
                let tx = value.translation.width
                let ty = value.translation.height

                if dragAxisLocked == nil {
                    dragAxisLocked = abs(tx) > abs(ty) * 1.15
                }
                guard dragAxisLocked == true else { return }

                if revealedRowID != projectID {
                    revealedRowID = projectID
                }
                dragDeltaX = tx

                if revealSide == .trailingDelete {
                    let over = tx <= -halfThreshold
                    if over != crossedHalfThreshold {
                        crossedHalfThreshold = over
                        if over { haptics.medium() }
                    }
                } else if revealSide == .leadingComplete {
                    let over = tx >= halfThreshold
                    if over != crossedHalfThreshold {
                        crossedHalfThreshold = over
                        if over { haptics.medium() }
                    }
                }
            }
            .onEnded { _ in
                let wasHorizontal = (dragAxisLocked == true)
                let finalDelta = dragDeltaX
                dragAxisLocked = nil
                crossedHalfThreshold = false
                guard wasHorizontal else {
                    dragDeltaX = 0
                    return
                }

                switch revealSide {
                case .none:
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        if finalDelta <= -stage1Trigger {
                            revealSide = .trailingDelete
                            revealedRowID = projectID
                        } else if finalDelta >= stage1Trigger {
                            revealSide = .leadingComplete
                            revealedRowID = projectID
                        }
                        dragDeltaX = 0
                    }

                case .trailingDelete:
                    if finalDelta <= -halfThreshold {
                        withAnimation(.easeOut(duration: 0.16)) {
                            dragDeltaX = -rowWidth
                        }
                        onDirectDelete()
                    } else if finalDelta >= 30 {
                        closeRow()
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            dragDeltaX = 0
                        }
                    }

                case .leadingComplete:
                    if finalDelta >= halfThreshold {
                        onToggleComplete()
                        closeRow()
                    } else if finalDelta <= -30 {
                        closeRow()
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            dragDeltaX = 0
                        }
                    }
                }
            }
    }

    private func closeRow() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
            revealSide = .none
            dragDeltaX = 0
            crossedHalfThreshold = false
            if revealedRowID == projectID {
                revealedRowID = nil
            }
        }
    }
}

private struct GridProjectCardView: View {
    let project: VideoProject
    let exists: Bool
    let coverURL: URL?
    let editedText: String

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部 16:9 封面缩略图（独立布局，避免撑破 LazyVGrid 列宽）
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(ClipFlowTheme.bgSurface)
                .overlay {
                    if let coverURL,
                       let image = PlatformImage(contentsOfFile: coverURL.path) {
                        Image(platformImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "film")
                            .font(.system(size: 24, weight: .regular))
                            .foregroundStyle(ClipFlowTheme.textMuted)
                    }
                }
                .clipped()
                .overlay(alignment: .topLeading) {
                    if project.completed {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(L10n.t("list.card.completed"))
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(ClipFlowTheme.iosGreen.opacity(0.92))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                        .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if exists && project.markedCount > 0 {
                        Text(L10n.f("list.card.marked", project.markedCount))
                            .font(ClipFlowTheme.mono(9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ClipFlowTheme.iosRed)
                            .clipShape(Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(ClipFlowTheme.fmtShort(project.duration))
                        .font(ClipFlowTheme.mono(9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.74))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding([.top, .horizontal], 8)

            // 底部文字信息
            VStack(alignment: .leading, spacing: 4) {
                Text(project.title)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(exists ? .white : ClipFlowTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if exists {
                    Text(L10n.f("list.card.stats", project.clipCount, ClipFlowTheme.fmtShort(project.keptDuration)))
                        .font(ClipFlowTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .lineLimit(1)
                } else {
                    Text(L10n.t("list.card.missing"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.iosRed)
                }

                Text(editedText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                    .lineLimit(1)
            }
            .padding(10)
        }
        .background(isHovered && exists ? ClipFlowTheme.bgCardHover : ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(isHovered && exists ? ClipFlowTheme.borderStrong : ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .opacity(exists ? 1.0 : 0.72)
        #if os(macOS)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        #endif
    }
}
