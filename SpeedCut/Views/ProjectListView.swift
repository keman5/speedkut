import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

struct ProjectListView: View {
    @EnvironmentObject private var languageManager: LanguageManager
    @StateObject private var store = ProjectStore()

    @State private var showFolderPicker = false
    @State private var editingProject: VideoProject?

    @State private var renamingProject: VideoProject?
    @State private var renameText = ""
    @State private var showRenameAlert = false

    @State private var deletingProject: VideoProject?

    @State private var errorMessage: String?
    @State private var showErrorAlert = false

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

                if store.selectedFolderURL == nil {
                    noFolderEmptyState
                } else if store.projects.isEmpty {
                    emptyFolderState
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
                .accessibilityLabel(L10n.t(store.selectedFolderURL == nil ? "list.select_folder" : "list.change_folder"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            deletingProject = project
                        } label: {
                            Label(L10n.t("common.delete"), systemImage: "trash")
                        }
                        .tint(ClipFlowTheme.iosRed)
                    }
                    .contextMenu {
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
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await store.refreshFolder()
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
