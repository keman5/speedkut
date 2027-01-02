import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

enum ProjectFilter: String, CaseIterable, Identifiable {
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

private enum AppTab: String, CaseIterable, Identifiable {
    case home
    case settings

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .home: return "tab.home"
        case .settings: return "tab.settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "film.stack"
        case .settings: return "gearshape"
        }
    }

    var activeSystemImage: String {
        switch self {
        case .home: return "film.stack.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject private var languageManager: LanguageManager
    @StateObject private var store = ProjectStore()
    @State private var selectedTab: AppTab = .home
    @State private var editingProject: VideoProject?
    @State private var showTrashSheet = false
    @State private var showExportTasksSheet = false

    private var isEditing: Bool { editingProject != nil }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                ProjectListView(
                    store: store,
                    editingProject: $editingProject,
                    showTrashSheet: $showTrashSheet,
                    showExportTasksSheet: $showExportTasksSheet
                )
                .opacity(selectedTab == .home ? 1 : 0)
                .allowsHitTesting(selectedTab == .home)
                .accessibilityHidden(selectedTab != .home)

                if selectedTab == .settings {
                    SettingsView(
                        store: store,
                        showTrashSheet: $showTrashSheet,
                        showExportTasksSheet: $showExportTasksSheet
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(isEditing ? 0 : 1)
            .allowsHitTesting(!isEditing)

            if !isEditing {
                LiquidGlassTabBar(selectedTab: $selectedTab)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let project = editingProject {
                EditorRootView(project: project, store: store) {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { editingProject = nil }
                }
                .id(project.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .identity))
                .zIndex(10)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            ExportManager.shared.attachStore(store)
        }
        .onReceive(SettingsSync.shared.applied) { keys in
            if !keys.isDisjoint(with: [.sortField, .sortAscending]) {
                store.sortOrder = ProjectStore.savedSortOrder()
            }
        }
        .sheet(isPresented: $showTrashSheet) {
            TrashSheetView(store: store)
                .environmentObject(languageManager)
        }
        .sheet(isPresented: $showExportTasksSheet) {
            ExportTasksSheet(manager: ExportManager.shared)
                .environmentObject(languageManager)
        }
    }
}

struct ProjectListView: View {
    @ObservedObject var store: ProjectStore
    @Binding var editingProject: VideoProject?
    @Binding var showTrashSheet: Bool
    @Binding var showExportTasksSheet: Bool

    @State private var showFolderPicker = false
    @State private var showMultiTrackPicker = false
    @State private var isSelectingForMerge = false
    @State private var selectedMergeIDs: Set<UUID> = []
    @State private var selectedMergeOrder: [UUID] = []
    @State private var isCreatingMultiTrack = false
    #if os(macOS)
    @State private var dropTargeted = false

    private func addVideos(_ urls: [URL]) {
        Task {
            await store.addVideoReferences(urls)
            selectedFilter = .all
        }
    }

    private func openAddVideosPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ProjectStore.videoContentTypes
        panel.prompt = L10n.t("list.add.videos")
        panel.begin { result in
            if result == .OK { addVideos(panel.urls) }
        }
    }

    private var addVideosButton: some View {
        Button {
            openAddVideosPanel()
        } label: {
            Label(L10n.t("list.add.videos"), systemImage: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(ClipFlowTheme.iosBlue, in: Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private var addVideosIconButton: some View {
        Button {
            openAddVideosPanel()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(ClipFlowTheme.iosBlue)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .focusEffectDisabled()
        .accessibilityLabel(L10n.t("list.add.videos"))
        .help(L10n.t("list.add.videos"))
    }
    #endif
    @AppStorage(PreferenceKey.filter.rawValue) private var selectedFilter: ProjectFilter = .all
    @AppStorage(PreferenceKey.hideCovers.rawValue) private var hideCovers = false
    @State private var visitedFilters: Set<ProjectFilter> = []
    @State private var revealedRowID: UUID?

    @State private var renamingProject: VideoProject?
    @State private var renameText = ""
    @State private var showRenameAlert = false

    @State private var deletingProject: VideoProject?
    #if os(iOS)
    @State private var sharingItem: ShareFileItem?
    #endif

    @State private var errorMessage: String?
    @State private var showErrorAlert = false

    private var uneditedCount: Int {
        store.projects.filter { !$0.completed }.count
    }

    private var completedCount: Int {
        store.projects.filter { $0.completed }.count
    }

    private func projects(for filter: ProjectFilter) -> [VideoProject] {
        switch filter {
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

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                if let warning = store.indexWarning {
                    Label(L10n.t(warning), systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                if !store.projects.isEmpty {
                    filterBar
                }

                if isSelectingForMerge {
                    HStack(spacing: 10) {
                        Text(L10n.f("multitrack.merge.banner", selectedMergeIDs.count))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Button(L10n.t("common.cancel")) {
                            withAnimation(.easeOut(duration: 0.16)) {
                                isSelectingForMerge = false
                                selectedMergeIDs.removeAll()
                                selectedMergeOrder.removeAll()
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .buttonStyle(.plain)

                        Button {
                            let ordered = selectedMergeOrder.compactMap { id in
                                store.projects.first { $0.id == id }
                            }
                            guard !ordered.isEmpty, !isCreatingMultiTrack else { return }
                            isCreatingMultiTrack = true
                            Task {
                                let created = await store.createMultiTrackProject(merging: ordered)
                                isCreatingMultiTrack = false
                                isSelectingForMerge = false
                                selectedMergeIDs.removeAll()
                                selectedMergeOrder.removeAll()
                                if let created {
                                    editingProject = created
                                }
                            }
                        } label: {
                            Text(L10n.f("multitrack.merge.confirm", selectedMergeIDs.count))
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background(Color(hex: 0x7C3AED), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedMergeIDs.isEmpty || isCreatingMultiTrack)
                        .opacity(selectedMergeIDs.isEmpty ? 0.45 : 1)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color(hex: 0x7C3AED).opacity(0.18))
                }

                if store.selectedFolderURL == nil && store.projects.isEmpty {
                    noFolderEmptyState
                } else if store.projects.isEmpty {
                    emptyFolderState
                } else {
                    // 保留访问过的滚动容器，切换时连同半行偏移一起恢复。
                    ZStack {
                        ForEach(ProjectFilter.allCases) { filter in
                            let active = filter == selectedFilter
                            if active || visitedFilters.contains(filter) {
                                let items = projects(for: filter)
                                if items.isEmpty {
                                    if active { emptyFilterState }
                                } else {
                                    projectList(items, filter: filter)
                                        .opacity(active ? 1 : 0)
                                        .allowsHitTesting(active)
                                        .accessibilityHidden(!active)
                                }
                            }
                        }
                    }
                    .id(store.selectedFolderURL)
                }
            }

            if store.isScanning {
                scanningOverlay
            }
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(ClipFlowTheme.iosBlue, lineWidth: 3)
                    .background(ClipFlowTheme.iosBlue.opacity(0.1))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard editingProject == nil, !files.isEmpty else { return false }
            addVideos(files)
            return true
        } isTargeted: { dropTargeted = $0 }
        #endif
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
        .fileImporter(
            isPresented: $showMultiTrackPicker,
            allowedContentTypes: [.movie, .video],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                createMultiTrackFromURLs(urls)
            }
        }
        #if os(iOS)
        .sheet(item: $sharingItem) { item in
            SystemShareSheet(url: item.url)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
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

    private func headerIcon(_ name: String) -> some View {
        Image(systemName: name)
            .resizable()
            .font(.system(size: 13.5, weight: .semibold))
            .scaledToFit()
            .frame(width: 13.5, height: 15)
    }

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("app.name"))
                    .font(.system(size: 28, weight: .heavy))
                    .foregroundStyle(.white)

                if store.selectedFolderURL == nil {
                    Text(L10n.t("app.subtitle"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textMuted)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                multiTrackMenuButton

                ExportProgressEntryButton(manager: ExportManager.shared) {
                    showExportTasksSheet = true
                }

                sortMenu

                Button {
                    showTrashSheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        headerIcon("trash")
                            .foregroundStyle(store.trashedProjects.isEmpty ? ClipFlowTheme.textSecondary : ClipFlowTheme.textPrimary)
                            .frame(width: 30, height: 30)
                            .background(ClipFlowTheme.bgSurface)
                            .overlay(
                                Circle()
                                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                            )
                            .clipShape(Circle())

                        if !store.trashedProjects.isEmpty {
                            Text("\(min(store.trashedProjects.count, 99))")
                                .font(ClipFlowTheme.mono(8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(ClipFlowTheme.iosRed)
                                .clipShape(Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .focusEffectDisabled()
                .accessibilityLabel(L10n.t("list.trash.title"))

                if store.selectedFolderURL != nil || !store.projects.isEmpty {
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

                #if os(macOS)
                addVideosIconButton
                #endif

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

    private var multiTrackMenuButton: some View {
        Menu {
            Button {
                #if os(macOS)
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = false
                panel.allowedContentTypes = ProjectStore.videoContentTypes
                panel.begin { res in
                    guard res == .OK, !panel.urls.isEmpty else { return }
                    createMultiTrackFromURLs(panel.urls)
                }
                #else
                showMultiTrackPicker = true
                #endif
            } label: {
                Label(L10n.t("multitrack.menu.new_from_files"), systemImage: "film.stack")
            }

            if !store.projects.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isSelectingForMerge.toggle()
                        selectedMergeIDs.removeAll()
                        selectedMergeOrder.removeAll()
                    }
                } label: {
                    Label(L10n.t("multitrack.menu.merge_existing"), systemImage: "square.stack.3d.up")
                }
            }
        } label: {
            Color.clear
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(L10n.t("multitrack.menu.title"))
        #endif
        .frame(width: 30, height: 30)
        .background(Color(hex: 0x7C3AED).opacity(0.24), in: Circle())
        .overlay {
            headerIcon("square.stack.3d.up")
                .foregroundStyle(Color(hex: 0xC4B5FD))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(Circle().stroke(Color(hex: 0x8B5CF6).opacity(0.5), lineWidth: 1).allowsHitTesting(false))
        .fixedSize()
        .accessibilityLabel(L10n.t("multitrack.menu.title"))
    }

    private func createMultiTrackFromURLs(_ urls: [URL]) {
        guard !isCreatingMultiTrack else { return }
        isCreatingMultiTrack = true
        Task {
            let created = await store.createMultiTrackProject(videoURLs: urls)
            isCreatingMultiTrack = false
            if let created {
                editingProject = created
            } else {
                presentError(L10n.t("multitrack.toast.import_failed"))
            }
        }
    }

    private func toggleMergeSelection(for project: VideoProject) {
        if selectedMergeIDs.contains(project.id) {
            selectedMergeIDs.remove(project.id)
            selectedMergeOrder.removeAll { $0 == project.id }
        } else {
            selectedMergeIDs.insert(project.id)
            selectedMergeOrder.append(project.id)
        }
    }

    private var sortMenu: some View {
        let order = store.sortOrder
        let fieldName = L10n.t("list.sort.\(order.field.rawValue)")
        let direction = L10n.t(order.ascending ? "list.sort.ascending" : "list.sort.descending")

        return Menu {
            Picker(L10n.t("list.sort.title"), selection: Binding(
                get: { store.sortOrder.field },
                set: { field in
                    guard field != store.sortOrder.field else { return }
                    store.sortOrder = ProjectSort(field: field, ascending: field == .name)
                }
            )) {
                ForEach(ProjectSort.Field.allCases, id: \.self) { field in
                    Text(L10n.t("list.sort.\(field.rawValue)")).tag(field)
                }
            }
            .pickerStyle(.inline)

            Divider()

            Picker(L10n.t("list.sort.direction"), selection: $store.sortOrder.ascending) {
                Label(L10n.t("list.sort.ascending"), systemImage: "arrow.up").tag(true)
                Label(L10n.t("list.sort.descending"), systemImage: "arrow.down").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Color.clear
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("\(L10n.t("list.sort.title")) · \(fieldName) · \(direction)")
        #endif
        .frame(width: 30, height: 30)
        .background(ClipFlowTheme.bgSurface, in: Circle())
        .overlay {
            // 在菜单外按原比例绘制，避免系统菜单重设符号尺寸。
            headerIcon("arrow.up.arrow.down")
                .foregroundStyle(ClipFlowTheme.textPrimary)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(Circle().stroke(ClipFlowTheme.borderStrong, lineWidth: 1).allowsHitTesting(false))
        .focusEffectDisabled()
        .accessibilityLabel(L10n.t("list.sort.title"))
        .accessibilityValue("\(fieldName), \(direction)")
        .onChange(of: order) { revealedRowID = nil }
    }

    // MARK: - 未选择文件夹空状态

    private var noFolderEmptyState: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "folder.badge.plus")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            VStack(spacing: 6) {
                #if os(macOS)
                Text(L10n.t("list.empty.title")).font(.headline).foregroundStyle(.white)
                Text(L10n.t("list.add.hint")).font(.callout).foregroundStyle(ClipFlowTheme.textMuted)
                #else
                Text(L10n.t("list.empty.no_folder.title"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Text(L10n.t("list.empty.no_folder.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                    .multilineTextAlignment(.center)
                #endif
            }

            #if os(macOS)
            addVideosButton
            #endif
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
                        visitedFilters.insert(selectedFilter)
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

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    hideCovers.toggle()
                }
            } label: {
                Image(systemName: hideCovers ? "eye.slash" : "eye")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(hideCovers ? ClipFlowTheme.accentOrange : ClipFlowTheme.textPrimary)
                    .frame(width: 30, height: 30)
                    .background(hideCovers ? ClipFlowTheme.accentOrange.opacity(0.16) : ClipFlowTheme.bgSurface, in: Circle())
                    .overlay(
                        Circle().stroke(
                            hideCovers ? ClipFlowTheme.accentOrange.opacity(0.45) : ClipFlowTheme.borderStrong,
                            lineWidth: 1
                        )
                    )
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            #if os(macOS)
            .help(hideCovers ? "显示封面图" : "隐藏封面图")
            #endif
            .accessibilityLabel(hideCovers ? "显示封面图" : "隐藏封面图")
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

    private func projectList(_ projects: [VideoProject], filter: ProjectFilter) -> some View {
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
                        ForEach(projects) { project in
                            let exists = store.videoExists(project)
                            GridProjectCardView(
                                project: project,
                                exists: exists,
                                coverURL: store.coverURL(for: project),
                                hideCovers: hideCovers,
                                isSelectedForMerge: isSelectingForMerge && selectedMergeIDs.contains(project.id),
                                showMergeCheckbox: isSelectingForMerge
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard exists else { return }
                                if isSelectingForMerge {
                                    toggleMergeSelection(for: project)
                                } else {
                                    editingProject = project
                                }
                            }
                            .confirmationDialog(
                                L10n.f(project.referencedPath == nil ? "list.delete.confirm.title" : "list.unlink.title", project.title),
                                isPresented: Binding(
                                    get: { selectedFilter == filter && deletingProject?.id == project.id },
                                    set: { if !$0 && deletingProject?.id == project.id { deletingProject = nil } }
                                ),
                                titleVisibility: .visible
                            ) {
                                Button(L10n.t(project.referencedPath == nil ? "common.delete" : "list.unlink"), role: .destructive) {
                                    deletingProject = nil
                                    withAnimation {
                                        if project.referencedPath != nil { store.removeReference(project) }
                                        else { store.delete(project.id) }
                                    }
                                }
                                Button(L10n.t("common.cancel"), role: .cancel) {
                                    deletingProject = nil
                                }
                            } message: {
                                Text(L10n.t(project.referencedPath == nil ? "list.delete.confirm.message" : "list.unlink.message"))
                            }
                            .contextMenu {
                                projectContextMenu(for: project, exists: exists)
                            }
                        }
                    }
                    .padding(.horizontal, horizPad)
                    .padding(.top, 10)
                    .padding(.bottom, 88)
                }
                .scrollContentBackground(.hidden)
                .frame(width: geo.size.width, height: geo.size.height)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(projects) { project in
                            let exists = store.videoExists(project)
                            SwipeableProjectRow(
                                projectID: project.id,
                                isCompleted: project.completed,
                                revealedRowID: $revealedRowID,
                                onTapCard: {
                                    guard exists else { return }
                                    if isSelectingForMerge {
                                        toggleMergeSelection(for: project)
                                    } else {
                                        editingProject = project
                                    }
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
                                    get: { selectedFilter == filter && deletingProject?.id == project.id },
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
                                projectContextMenu(for: project, exists: exists)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 88)
                }
                .scrollContentBackground(.hidden)
                .refreshable {
                    await store.refreshFolder()
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    @ViewBuilder
    private func projectContextMenu(for project: VideoProject, exists: Bool) -> some View {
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

        if exists {
            let videoURL = store.videoURL(for: project)
            #if os(iOS)
            Button {
                sharingItem = ShareFileItem(url: videoURL)
            } label: {
                Label(L10n.t("common.share"), systemImage: "square.and.arrow.up")
            }
            #elseif os(macOS)
            ShareLink(item: videoURL) {
                Label(L10n.t("common.share"), systemImage: "square.and.arrow.up")
            }
            #endif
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
            Label(L10n.t(project.referencedPath == nil ? "common.delete" : "list.unlink"),
                  systemImage: project.referencedPath == nil ? "trash" : "minus.circle")
        }
    }

    private func projectCard(project: VideoProject, exists: Bool) -> some View {
        HStack(spacing: 12) {
            // 封面缩略图 112×63（隐藏封面时显示占位图）
            ZStack(alignment: .bottomTrailing) {
                ProjectCover(
                    url: store.coverURL(for: project),
                    fingerprint: project.sourceFingerprint,
                    iconSize: 20,
                    hidden: hideCovers
                )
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
                        } else if project.isMultiTrack {
                            Text(L10n.f("multitrack.card_badge", project.trackCount))
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color(hex: 0x7C3AED).opacity(0.92))
                                .clipShape(Capsule())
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
                HStack(spacing: 6) {
                    Text(project.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(exists ? .white : ClipFlowTheme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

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

                ProjectMetadataView(project: project)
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
                .contentShape(Rectangle())
                #if os(iOS)
                .overlay {
                    HorizontalSwipeOverlay(
                        onTap: handleTapCard,
                        onDragChanged: handleSwipeChanged,
                        onDragEnded: handleSwipeEnded,
                        onDragCancelled: handleSwipeCancelled
                    )
                }
                #else
                .onTapGesture {
                    handleTapCard()
                }
                #endif
                .offset(x: effectiveOffset)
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

    private func handleTapCard() {
        if revealSide != .none {
            closeRow()
        } else if revealedRowID != nil {
            revealedRowID = nil
        } else {
            onTapCard()
        }
    }

    private func handleSwipeChanged(_ tx: CGFloat) {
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

    private func handleSwipeEnded(_ tx: CGFloat) {
        let finalDelta = tx
        crossedHalfThreshold = false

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

    private func handleSwipeCancelled() {
        crossedHalfThreshold = false
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            dragDeltaX = 0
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

#if os(iOS)
/// 使用 UIKit `UIPanGestureRecognizer` 并通过 `gestureRecognizerShouldBegin` 仅拦截水平滑动，
/// 让纵向拖动直接交由外层 `ScrollView` 处理，避免 SwiftUI `DragGesture` 抢占列表滚动。
private struct HorizontalSwipeOverlay: UIViewRepresentable {
    let onTap: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onDragCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTap: onTap,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded,
            onDragCancelled: onDragCancelled
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true

        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePan(_:))
        )
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = true

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.require(toFail: pan)

        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onDragChanged = onDragChanged
        context.coordinator.onDragEnded = onDragEnded
        context.coordinator.onDragCancelled = onDragCancelled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        var onDragChanged: (CGFloat) -> Void
        var onDragEnded: (CGFloat) -> Void
        var onDragCancelled: () -> Void

        init(
            onTap: @escaping () -> Void,
            onDragChanged: @escaping (CGFloat) -> Void,
            onDragEnded: @escaping (CGFloat) -> Void,
            onDragCancelled: @escaping () -> Void
        ) {
            self.onTap = onTap
            self.onDragChanged = onDragChanged
            self.onDragEnded = onDragEnded
            self.onDragCancelled = onDragCancelled
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: nil)
            if abs(v.x) > 0 || abs(v.y) > 0 {
                return abs(v.x) > abs(v.y) * 1.15
            }
            let t = pan.translation(in: nil)
            return abs(t.x) > abs(t.y) * 1.15 && abs(t.x) > 0
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            let tx = pan.translation(in: nil).x
            switch pan.state {
            case .began, .changed:
                onDragChanged(tx)
            case .ended:
                onDragEnded(tx)
            case .cancelled, .failed:
                onDragCancelled()
            default:
                break
            }
        }

        @objc func handleTap(_ tap: UITapGestureRecognizer) {
            if tap.state == .ended {
                onTap()
            }
        }
    }
}
#endif

private struct ProjectMetadataView: View {
    @Environment(\.locale) private var locale
    let project: VideoProject

    private var editedText: String {
        if abs(project.updatedAt.timeIntervalSinceNow) < 1 {
            return L10n.t("list.card.just_edited")
        }
        let edited = project.updatedAt.formatted(.relative(presentation: .numeric).locale(locale))
        return L10n.f("list.card.edited", edited)
    }

    var body: some View {
        HStack(spacing: 4) {
            if let bytes = project.fileSize {
                Text(Int64(bytes), format: .byteCount(style: .file))
                    .layoutPriority(1)
                Text("·")
            }
            Text(editedText)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(ClipFlowTheme.textMuted)
        .lineLimit(1)
    }
}

private struct ProjectCover: View {
    let url: URL?
    let fingerprint: String?
    let iconSize: CGFloat
    var hidden: Bool = false
    @State private var loaded: (request: ProjectCoverCache.Request, image: CGImage)?

    var body: some View {
        let request = hidden ? nil : url.map { ProjectCoverCache.Request(url: $0, fingerprint: fingerprint) }
        Group {
            if !hidden, let loaded, loaded.request == request {
                Image(decorative: loaded.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "film")
                    .font(.system(size: iconSize, weight: .regular))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }
        }
        .task(id: request) {
            guard let request else { loaded = nil; return }
            let image = await ProjectCoverCache.shared.image(for: request)
            guard !Task.isCancelled else { return }
            loaded = image.map { (request, $0) }
        }
    }
}

private struct GridProjectCardView: View {
    let project: VideoProject
    let exists: Bool
    let coverURL: URL?
    var hideCovers: Bool = false
    var isSelectedForMerge: Bool = false
    var showMergeCheckbox: Bool = false

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部 16:9 封面缩略图（独立布局，避免撑破 LazyVGrid 列宽；隐藏封面时显示占位图）
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(ClipFlowTheme.bgSurface)
                .overlay {
                    ProjectCover(
                        url: coverURL,
                        fingerprint: project.sourceFingerprint,
                        iconSize: 24,
                        hidden: hideCovers
                    )
                }
                .clipped()
                .overlay(alignment: .topLeading) {
                    if showMergeCheckbox {
                        Image(systemName: isSelectedForMerge ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(isSelectedForMerge ? Color(hex: 0xA855F7) : Color.white.opacity(0.85))
                            .background(Circle().fill(Color.black.opacity(0.45)))
                            .padding(6)
                    } else if project.completed {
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
                    } else if project.isMultiTrack {
                        Text(L10n.f("multitrack.card_badge", project.trackCount))
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color(hex: 0x7C3AED).opacity(0.92))
                            .clipShape(Capsule())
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

                ProjectMetadataView(project: project)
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

private struct TrashSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var languageManager: LanguageManager
    @ObservedObject var store: ProjectStore

    @State private var deletingForeverProject: VideoProject?
    @State private var showEmptyConfirm = false
    @State private var restoreErrorMessage: String?
    @State private var showRestoreError = false

    @State private var deletedFormatter = RelativeDateTimeFormatter()

    private func relativeDeletedText(for date: Date?) -> String {
        if deletedFormatter.locale != languageManager.locale { deletedFormatter.locale = languageManager.locale }
        let rel = deletedFormatter.localizedString(for: date ?? Date(), relativeTo: Date())
        return L10n.f("list.trash.deleted_at", rel)
    }

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部栏
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L10n.t("list.trash.title"))
                                .font(.system(size: 20, weight: .heavy))
                                .foregroundStyle(.white)
                            if !store.trashedProjects.isEmpty {
                                Text("\(store.trashedProjects.count)")
                                    .font(ClipFlowTheme.mono(11, weight: .bold))
                                    .foregroundStyle(ClipFlowTheme.textSecondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(ClipFlowTheme.bgSurface)
                                    .clipShape(Capsule())
                            }
                        }
                    }

                    Spacer()

                    if !store.trashedProjects.isEmpty {
                        Button {
                            showEmptyConfirm = true
                        } label: {
                            Text(L10n.t("list.trash.empty"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(ClipFlowTheme.iosRed)
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(ClipFlowTheme.iosRed.opacity(0.14))
                                .overlay(
                                    Capsule()
                                        .stroke(ClipFlowTheme.iosRed.opacity(0.35), lineWidth: 1)
                                )
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        dismiss()
                    } label: {
                        Text(L10n.t("common.done"))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 30)
                            .background(ClipFlowTheme.bgSurface)
                            .overlay(
                                Capsule()
                                    .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                            )
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

                if store.trashedProjects.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(store.trashedProjects) { project in
                                trashedRow(project)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
        .preferredColorScheme(.dark)
        .confirmationDialog(
            L10n.t("list.trash.empty.confirm.title"),
            isPresented: $showEmptyConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.t("list.trash.empty"), role: .destructive) {
                PlatformHaptics().notifySuccess()
                withAnimation(.easeOut(duration: 0.2)) {
                    store.emptyTrash()
                }
                dismiss()
            }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.f("list.trash.empty.confirm.message", store.trashedProjects.count))
        }
        .confirmationDialog(
            L10n.f("list.trash.delete_forever.confirm.title", deletingForeverProject?.title ?? ""),
            isPresented: Binding(
                get: { deletingForeverProject != nil },
                set: { if !$0 { deletingForeverProject = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.t("list.trash.delete_forever"), role: .destructive) {
                if let p = deletingForeverProject {
                    PlatformHaptics().notifySuccess()
                    withAnimation(.easeOut(duration: 0.2)) {
                        store.permanentlyDelete(p.id)
                    }
                }
                deletingForeverProject = nil
            }
            Button(L10n.t("common.cancel"), role: .cancel) {
                deletingForeverProject = nil
            }
        } message: {
            Text(L10n.t("list.trash.delete_forever.confirm.message"))
        }
        .alert(L10n.t("list.trash.restore_failed.title"), isPresented: $showRestoreError) {
            Button(L10n.t("common.ok"), role: .cancel) {}
        } message: {
            Text(restoreErrorMessage ?? "")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "trash")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)

            Text(L10n.t("list.trash.empty_state.title"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)

            Text(L10n.t("list.trash.empty_state.subtitle"))
                .font(.system(size: 13))
                .foregroundStyle(ClipFlowTheme.textMuted)
                .multilineTextAlignment(.center)

            Spacer()
        }
        .padding(.horizontal, 28)
    }

    private func trashedRow(_ project: VideoProject) -> some View {
        let exists = store.trashedVideoExists(project)
        let hideCovers = UserDefaults.standard.bool(forKey: PreferenceKey.hideCovers.rawValue)

        return HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                ProjectCover(
                    url: store.coverURL(for: project),
                    fingerprint: project.sourceFingerprint,
                    iconSize: 18,
                    hidden: hideCovers
                )
                .frame(width: 96, height: 54)
                .background(ClipFlowTheme.bgSurface)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                Text(ClipFlowTheme.fmtShort(project.duration))
                    .font(ClipFlowTheme.mono(8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(Color.black.opacity(0.72))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(3)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(project.title)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(exists ? .white : ClipFlowTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if exists {
                    Text(L10n.f("list.card.stats", project.clipCount, ClipFlowTheme.fmtShort(project.keptDuration)))
                        .font(ClipFlowTheme.mono(10, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .lineLimit(1)
                } else {
                    Text(L10n.t("list.trash.missing"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.iosRed)
                }

                Text(relativeDeletedText(for: project.deletedAt))
                    .font(.system(size: 10))
                    .foregroundStyle(ClipFlowTheme.textMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Button {
                    guard store.selectedFolderURL != nil else {
                        restoreErrorMessage = L10n.t("list.trash.restore_failed.no_folder")
                        showRestoreError = true
                        return
                    }
                    guard exists else {
                        restoreErrorMessage = L10n.t("list.trash.restore_failed.missing")
                        showRestoreError = true
                        return
                    }
                    PlatformHaptics().light()
                    Task {
                        if !(await store.restoreFromTrash(project.id)) {
                            restoreErrorMessage = L10n.t("list.trash.restore_failed.missing")
                            showRestoreError = true
                        }
                    }
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(exists ? ClipFlowTheme.iosBlue : ClipFlowTheme.textMuted)
                        .frame(width: 32, height: 32)
                        .background(ClipFlowTheme.iosBlue.opacity(exists ? 0.16 : 0.08))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("list.trash.restore"))

                Button {
                    deletingForeverProject = project
                } label: {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.iosRed)
                        .frame(width: 32, height: 32)
                        .background(ClipFlowTheme.iosRed.opacity(0.14))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("list.trash.delete_forever"))
            }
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
}

private struct LiquidGlassTabBar: View {
    @Binding var selectedTab: AppTab
    @Namespace private var tabNamespace

    var body: some View {
        let barContent = HStack(spacing: 6) {
            ForEach(AppTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    if selectedTab != tab {
                        PlatformHaptics().light()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            selectedTab = tab
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isSelected ? tab.activeSystemImage : tab.systemImage)
                            .font(.system(size: 15, weight: isSelected ? .bold : .semibold))

                        Text(L10n.t(tab.titleKey))
                            .font(.system(size: 13.5, weight: isSelected ? .bold : .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? .white : ClipFlowTheme.textSecondary)
                    .padding(.horizontal, 22)
                    .frame(height: 44)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.white.opacity(0.16))
                                .overlay(
                                    Capsule()
                                        .stroke(Color.white.opacity(0.22), lineWidth: 0.8)
                                )
                                .matchedGeometryEffect(id: "liquidGlassActiveTab", in: tabNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(5)

        if #available(iOS 26.0, macOS 26.0, *) {
            barContent
                .glassEffect(.regular.interactive(), in: Capsule())
                .shadow(color: .black.opacity(0.42), radius: 22, y: 10)
        } else {
            barContent
                .background(.ultraThinMaterial, in: Capsule())
                .background(
                    Capsule()
                        .fill(Color(hex: 0x16161C, opacity: 0.52))
                )
                .overlay(
                    Capsule()
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.32), Color.white.opacity(0.08), Color.white.opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(color: .black.opacity(0.48), radius: 22, y: 10)
        }
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var languageManager: LanguageManager
    @ObservedObject var store: ProjectStore
    @ObservedObject private var exportManager = ExportManager.shared
    @Binding var showTrashSheet: Bool
    @Binding var showExportTasksSheet: Bool
    @AppStorage(PreferenceKey.deleteOriginal.rawValue) private var deleteOriginalAfterExport = false
    @AppStorage(PreferenceKey.jsonTimeBasedOnOriginal.rawValue) private var jsonTimeBasedOnOriginal = false
    @AppStorage(PreferenceKey.hideCovers.rawValue) private var hideCovers = false
    #if os(iOS)
    @AppStorage(ExportManager.keepScreenAwakeKey) private var keepScreenAwake = true
    #elseif os(macOS)
    @AppStorage(AuvCompressorBridge.autoCompressKey) private var autoCompressWithAuvCompressor = false
    @AppStorage(AuvCompressorBridge.presetKey) private var auvCompressorPresetRaw = AuvCompressorPreset.default.rawValue
    #endif

    @State private var showDecoderLicenses = false
    @State private var decoderLicenses = ""

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    private var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Text(L10n.t("settings.title"))
                        .font(.system(size: 28, weight: .heavy))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 18) {
                        // 通用
                        settingsSection(title: L10n.t("settings.section.general")) {
                            HStack(spacing: 12) {
                                settingsIcon("globe", color: ClipFlowTheme.iosBlue)
                                Text(L10n.t("settings.language"))
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(.white)
                                Spacer()
                                Menu {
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
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(L10n.t(languageManager.language.displayNameKey))
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(ClipFlowTheme.textSecondary)
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(ClipFlowTheme.textMuted)
                                    }
                                }
                                #if os(macOS)
                                .menuStyle(.borderlessButton)
                                #endif
                                .fixedSize()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            rowDivider

                            HStack(spacing: 12) {
                                settingsIcon("trash.slash", color: ClipFlowTheme.accentOrange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.t("settings.export_delete_original"))
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text(L10n.t("settings.export_delete_original.desc"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $deleteOriginalAfterExport)
                                    .labelsHidden()
                                    .tint(ClipFlowTheme.iosGreen)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            rowDivider

                            HStack(spacing: 12) {
                                settingsIcon("clock.arrow.2.circlepath", color: ClipFlowTheme.iosBlue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.t("settings.export_json_original_time"))
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text(L10n.t("settings.export_json_original_time.desc"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $jsonTimeBasedOnOriginal)
                                    .labelsHidden()
                                    .tint(ClipFlowTheme.iosGreen)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            rowDivider

                            HStack(spacing: 12) {
                                settingsIcon("eye.slash", color: ClipFlowTheme.accentOrange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("隐藏首页封面图")
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text("隐藏首页列表、网格与回收站中的视频缩略图，仅展示标题与元数据")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $hideCovers)
                                    .labelsHidden()
                                    .tint(ClipFlowTheme.iosGreen)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            #if os(iOS)
                            rowDivider

                            HStack(spacing: 12) {
                                settingsIcon("sun.max.fill", color: ClipFlowTheme.iosAmber)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L10n.t("settings.export_keep_screen_awake"))
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text(L10n.t("settings.export_keep_screen_awake.desc"))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $keepScreenAwake)
                                    .labelsHidden()
                                    .tint(ClipFlowTheme.iosGreen)
                                    .onChange(of: keepScreenAwake) { _, _ in
                                        ExportManager.shared.syncRuntimeState()
                                    }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            #elseif os(macOS)
                            rowDivider

                            HStack(spacing: 12) {
                                settingsIcon("arrow.down.right.and.arrow.up.left.square.fill", color: ClipFlowTheme.iosBlue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("导出后自动导入 AuvCompressor 压缩")
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text(
                                        AuvCompressorBridge.isInstalled
                                            ? "剪辑导出完成后通过 auvcompressor:// 自动加入队列并开始压缩"
                                            : "未检测到 AuvCompressor（请先安装并打开一次以注册链接协议）"
                                    )
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(AuvCompressorBridge.isInstalled ? ClipFlowTheme.textMuted : ClipFlowTheme.iosAmber)
                                    .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $autoCompressWithAuvCompressor)
                                    .labelsHidden()
                                    .tint(ClipFlowTheme.iosGreen)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            if autoCompressWithAuvCompressor {
                                rowDivider

                                HStack(spacing: 12) {
                                    settingsIcon("slider.horizontal.3", color: ClipFlowTheme.iosAmber)
                                    Text("AuvCompressor 压缩预设")
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Menu {
                                        ForEach(AuvCompressorPreset.allCases) { preset in
                                            Button {
                                                auvCompressorPresetRaw = preset.rawValue
                                            } label: {
                                                if auvCompressorPresetRaw == preset.rawValue {
                                                    Label(preset.displayName, systemImage: "checkmark")
                                                } else {
                                                    Text(preset.displayName)
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text((AuvCompressorPreset(rawValue: auvCompressorPresetRaw) ?? .default).displayName)
                                                .font(.system(size: 13.5, weight: .medium))
                                                .foregroundStyle(ClipFlowTheme.textSecondary)
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(ClipFlowTheme.textMuted)
                                        }
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                            #endif
                        }

                        // 数据与存储
                        settingsSection(title: L10n.t("settings.section.storage")) {
                            Button {
                                showExportTasksSheet = true
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("square.and.arrow.up.fill", color: ClipFlowTheme.iosBlue)
                                    Text(L10n.t("export.tasks.title"))
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Text(
                                        exportManager.incompleteJobsCount > 0
                                            ? L10n.f("export.tasks.running_count", exportManager.incompleteJobsCount)
                                            : L10n.f("settings.trash.count", exportManager.jobs.count)
                                    )
                                    .font(.system(size: 13))
                                    .foregroundStyle(exportManager.incompleteJobsCount > 0 ? ClipFlowTheme.iosBlue : ClipFlowTheme.textMuted)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            rowDivider

                            Button {
                                showTrashSheet = true
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("trash.fill", color: ClipFlowTheme.iosRed)
                                    Text(L10n.t("settings.trash"))
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Text(L10n.f("settings.trash.count", store.trashedProjects.count))
                                        .font(.system(size: 13))
                                        .foregroundStyle(store.trashedProjects.isEmpty ? ClipFlowTheme.textMuted : ClipFlowTheme.textSecondary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(ClipFlowTheme.textMuted)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        // 关于
                        settingsSection(title: L10n.t("settings.section.about")) {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(ClipFlowTheme.cutGradient)
                                        .frame(width: 48, height: 48)
                                        .shadow(color: ClipFlowTheme.accentOrange.opacity(0.35), radius: 8, y: 3)
                                    Image(systemName: "scissors")
                                        .font(.system(size: 22, weight: .bold))
                                        .foregroundStyle(.white)
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(L10n.t("app.name"))
                                        .font(.system(size: 17, weight: .heavy))
                                        .foregroundStyle(.white)
                                    Text(L10n.t("app.subtitle"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(ClipFlowTheme.textSecondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)

                            rowDivider

                            Text(L10n.t("settings.about.app_desc"))
                                .font(.system(size: 12.5))
                                .foregroundStyle(ClipFlowTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)

                            rowDivider

                            Button {
                                showDecoderLicenses = true
                            } label: {
                                aboutRow(icon: "doc.text", color: ClipFlowTheme.iosBlue,
                                         title: L10n.t("settings.decoder.licenses"), value: "›")
                            }
                            .buttonStyle(.plain)
                            .sheet(isPresented: $showDecoderLicenses) {
                                VStack(alignment: .leading, spacing: 14) {
                                    HStack {
                                        Text(L10n.t("settings.decoder.licenses")).font(.headline)
                                        Spacer()
                                        Button(L10n.t("common.ok")) { showDecoderLicenses = false }
                                            .buttonStyle(.plain)
                                    }
                                    ScrollView {
                                        Text(verbatim: decoderLicenses).font(.callout)
                                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding()
                                #if os(macOS)
                                .frame(width: 620, height: 500)
                                #endif
                                .task {
                                    let text = await Task.detached(priority: .utility) {
                                        Bundle.main.url(forResource: "DecoderLicenses", withExtension: "txt")
                                            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                                    }.value
                                    decoderLicenses = text ?? L10n.t("error.unknown")
                                }
                            }
                            rowDivider

                            aboutRow(
                                icon: "info.circle.fill",
                                color: ClipFlowTheme.iosBlue,
                                title: L10n.t("settings.about.version"),
                                value: "v\(appVersion)"
                            )

                            rowDivider

                            aboutRow(
                                icon: "hammer.fill",
                                color: ClipFlowTheme.iosAmber,
                                title: L10n.t("settings.about.build"),
                                value: buildNumber
                            )
                        }

                        Text(L10n.t("settings.about.copyright"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(ClipFlowTheme.textMuted)
                            .padding(.top, 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 96)
                }
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func settingsSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(ClipFlowTheme.textMuted)
                .padding(.leading, 6)

            VStack(spacing: 0) {
                content()
            }
            .background(ClipFlowTheme.bgCard)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private func settingsIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(color.gradient)
            .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func aboutRow(icon: String, color: Color, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            settingsIcon(icon, color: color)
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(.white)
            Spacer()
            Text(value)
                .font(ClipFlowTheme.mono(13, weight: .medium))
                .foregroundStyle(ClipFlowTheme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(ClipFlowTheme.borderSubtle)
            .frame(height: 0.7)
            .padding(.leading, 54)
    }
}

#if os(iOS)
private struct ShareFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct SystemShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
