import SwiftUI
import UniformTypeIdentifiers

/// 首页顶部栏与编辑器顶部栏复用的导出任务入口按钮（带环形进度与任务角标）
struct ExportProgressEntryButton: View {
    @ObservedObject var manager: ExportManager
    var compact: Bool = false
    let action: () -> Void

    private var hasIncomplete: Bool {
        manager.incompleteJobsCount > 0
    }

    private var ringColor: Color {
        if manager.hasRunningJob {
            return ClipFlowTheme.iosBlue
        } else if manager.hasPausedJob {
            return ClipFlowTheme.iosAmber
        } else if manager.jobs.contains(where: { $0.status == .failed }) {
            return ClipFlowTheme.iosRed
        } else {
            return ClipFlowTheme.iosGreen
        }
    }

    var body: some View {
        Button(action: action) {
            if compact {
                HStack(spacing: 5) {
                    progressRing(size: 15, lineWidth: 2)
                    if manager.hasRunningJob {
                        Text("\(Int((manager.primaryActiveProgress * 100).rounded()))%")
                            .font(ClipFlowTheme.mono(10, weight: .bold))
                            .foregroundStyle(.white)
                    } else if manager.hasPausedJob {
                        Text(L10n.t("export.status.paused_short"))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(ClipFlowTheme.iosAmber)
                    } else {
                        Text("\(manager.jobs.count)")
                            .font(ClipFlowTheme.mono(10, weight: .bold))
                            .foregroundStyle(ClipFlowTheme.textPrimary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(ClipFlowTheme.bgSurface)
                .overlay(
                    Capsule()
                        .stroke(hasIncomplete ? ringColor.opacity(0.65) : ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(Capsule())
            } else {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        Circle()
                            .fill(ClipFlowTheme.bgSurface)
                        if hasIncomplete {
                            Circle()
                                .stroke(Color.white.opacity(0.14), lineWidth: 2)
                                .padding(1.5)
                            Circle()
                                .trim(from: 0, to: CGFloat(max(0.06, manager.primaryActiveProgress)))
                                .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .padding(1.5)
                                .animation(.linear(duration: 0.15), value: manager.primaryActiveProgress)
                        } else {
                            Circle()
                                .stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
                        }

                        let showPause = manager.hasPausedJob && !manager.hasRunningJob
                        Image(systemName: showPause ? "pause.fill" : "square.and.arrow.up")
                            .font(.system(size: showPause ? 10.5 : 12.5, weight: .semibold))
                            .foregroundStyle(hasIncomplete ? ringColor : ClipFlowTheme.textSecondary)
                            .offset(y: showPause ? 0 : -1)
                    }
                    .frame(width: 30, height: 30)

                    if manager.incompleteJobsCount > 0 {
                        Text("\(min(manager.incompleteJobsCount, 99))")
                            .font(ClipFlowTheme.mono(8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 14, minHeight: 14)
                            .background(ringColor)
                            .clipShape(Capsule())
                            .offset(x: 4, y: -4)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .focusEffectDisabled()
        .accessibilityLabel(L10n.t("export.tasks.title"))
    }

    private func progressRing(size: CGFloat, lineWidth: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.18), lineWidth: lineWidth)
            if hasIncomplete {
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.06, manager.primaryActiveProgress)))
                    .stroke(ringColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.15), value: manager.primaryActiveProgress)
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(ClipFlowTheme.iosGreen)
            }
        }
        .frame(width: size, height: size)
    }
}

/// 后台导出任务列表与进度管理弹窗（支持暂停、断点续导、重试、取消与清理已完成）
struct ExportTasksSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var manager: ExportManager
    @State private var relinkID: UUID?
    @State private var chooseFolder = false

    private var hasCompleted: Bool {
        manager.jobs.contains { $0.status == .completed }
    }

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部栏
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text(L10n.t("export.tasks.title"))
                            .font(.system(size: 20, weight: .heavy))
                            .foregroundStyle(.white)
                        if !manager.jobs.isEmpty {
                            Text("\(manager.jobs.count)")
                                .font(ClipFlowTheme.mono(11, weight: .bold))
                                .foregroundStyle(ClipFlowTheme.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(ClipFlowTheme.bgSurface)
                                .clipShape(Capsule())
                        }
                    }

                    Spacer()

                    if hasCompleted {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                manager.clearCompleted()
                            }
                        } label: {
                            Text(L10n.t("export.tasks.clear_completed"))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(ClipFlowTheme.textSecondary)
                                .padding(.horizontal, 11)
                                .frame(height: 30)
                                .background(ClipFlowTheme.bgSurface)
                                .overlay(
                                    Capsule()
                                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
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

                if manager.manifestLocked {
                    Text(L10n.t("export.error.save_manifest")).foregroundStyle(.orange).padding(.horizontal)
                }
                if manager.isLowPowerModeEnabled && !manager.jobs.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.batteryblock.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ClipFlowTheme.iosAmber)
                        Text(L10n.t("export.low_power_banner"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ClipFlowTheme.iosAmber)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(ClipFlowTheme.iosAmber.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(ClipFlowTheme.iosAmber.opacity(0.35), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                if manager.jobs.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(manager.jobs) { job in
                                jobCard(job)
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
        .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder]) { result in
            if let id = relinkID, case .success(let url) = result {
                Task { await manager.relinkJob(id, to: url) }
            }
            relinkID = nil
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)
            Text(L10n.t("export.tasks.empty.title"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
            Text(L10n.t("export.tasks.empty.subtitle"))
                .font(.system(size: 12.5))
                .foregroundStyle(ClipFlowTheme.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }

    private func jobCard(_ job: ExportJob) -> some View {
        let pct = Int((job.progress * 100).rounded())
        let accent = statusColor(for: job.status)

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        Label(
                            L10n.t(job.isToFolder ? "export.dest.folder" : "export.dest.photos"),
                            systemImage: job.isToFolder ? "folder.fill" : "photo.fill"
                        )
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textMuted)

                        Text("·")
                            .foregroundStyle(ClipFlowTheme.textMuted)

                        Text(statusText(for: job))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(accent)

                        let mode = job.resolvedEncodingMode
                        if mode != .pending {
                            let badge = encodingBadgeStyle(for: mode)
                            Text(badge.label)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(badge.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badge.background)
                                .clipShape(Capsule())
                        }
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(pct)%")
                        .font(ClipFlowTheme.mono(12.5, weight: .bold))
                        .foregroundStyle(accent)

                    if job.shouldShowElapsedDuration {
                        if job.status == .running {
                            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                elapsedBadge(for: job, at: context.date)
                            }
                        } else {
                            elapsedBadge(for: job, at: job.updatedAt)
                        }
                    }
                }
            }

            // 进度条
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(progressFill(for: job.status))
                        .frame(width: max(0, geo.size.width * CGFloat(min(1.0, max(0.0, job.progress)))))
                        .animation(.linear(duration: 0.12), value: job.progress)
                }
            }
            .frame(height: 7)

            // 副标题信息 + 控制按钮
            HStack(spacing: 8) {
                if let err = job.errorMessage {
                    Text(err)
                        .font(.system(size: 10.5))
                        .foregroundStyle(job.status == .failed ? ClipFlowTheme.iosRed : ClipFlowTheme.iosAmber)
                        .lineLimit(2)
                } else if job.status == .completed, let outName = job.outputFileName {
                    Text(L10n.f("export.subtitle.done", outName, job.keptClipCount))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if job.status == .running, let stage = job.stageDetail, !stage.isEmpty {
                    Text(stage)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .lineLimit(1)
                } else if job.status == .paused && job.pauseReason == .background {
                    Text(L10n.f("export.tasks.paused_bg_hint", job.completedChunksCount, job.chunks.count))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ClipFlowTheme.iosAmber)
                        .lineLimit(1)
                } else {
                    Text(L10n.f("export.tasks.chunks_progress", job.completedChunksCount, job.chunks.count))
                        .font(ClipFlowTheme.mono(10, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textMuted)
                }

                Spacer(minLength: 4)

                if !(job.status == .running && job.deliveryState == .delivering) {
                    actionButtons(for: job)
                }
            }
            if let reason = job.mixedFallback {
                Text(fallbackMessage(reason))
                    .font(.system(size: 10.5))
                    .foregroundStyle(ClipFlowTheme.textSecondary)
            }
        }
        .padding(12)
        .background(ClipFlowTheme.bgCard)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(job.status == .running ? ClipFlowTheme.iosBlue.opacity(0.45) : ClipFlowTheme.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func fallbackMessage(_ reason: String) -> String {
        switch reason {
        case "plan": return L10n.t("export.fallback.plan")
        case "formats": return L10n.t("export.fallback.formats")
        case "edge": return L10n.t("export.fallback.edge")
        case "composition": return L10n.t("export.fallback.composition")
        case "verification": return L10n.t("export.fallback.verification")
        default: return L10n.f("export.fallback.system", reason)
        }
    }

    private func elapsedBadge(for job: ExportJob, at date: Date) -> some View {
        let formatted = ExportJob.formatElapsedDuration(
            job.elapsedExportDuration(at: date),
            showTenthsIfShort: job.status == .completed
        )
        return HStack(spacing: 3) {
            Image(systemName: "clock")
                .font(.system(size: 9, weight: .semibold))
            Text(L10n.f("export.tasks.elapsed", formatted))
                .font(ClipFlowTheme.mono(10, weight: .medium))
        }
        .foregroundStyle(ClipFlowTheme.textSecondary)
    }

    @ViewBuilder
    private func actionButtons(for job: ExportJob) -> some View {
        HStack(spacing: 6) {
            switch job.status {
            case .running, .queued:
                smallActionBtn(
                    title: L10n.t("export.tasks.action.pause"),
                    systemImage: "pause.fill",
                    tint: ClipFlowTheme.iosAmber
                ) {
                    manager.pauseJob(job.id)
                }
                smallIconBtn(systemImage: "xmark", tint: ClipFlowTheme.iosRed) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        manager.cancelAndRemoveJob(job.id)
                    }
                }

            case .paused, .failed:
                if job.deliveryState != .delivering {
                    let relink = job.pauseReason == .needsReauthorization
                    smallActionBtn(
                        title: L10n.t(relink ? "export.tasks.action.relink" : "export.tasks.action.resume"),
                        systemImage: relink ? "folder" : "play.fill",
                        tint: ClipFlowTheme.iosBlue
                    ) {
                        if relink {
                            relinkID = job.id
                            chooseFolder = true
                        } else {
                            manager.resumeJob(job.id)
                        }
                    }
                }
                smallIconBtn(systemImage: "xmark", tint: ClipFlowTheme.iosRed) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        manager.cancelAndRemoveJob(job.id)
                    }
                }

            case .completed:
                smallIconBtn(systemImage: "trash", tint: ClipFlowTheme.textMuted) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        manager.cancelAndRemoveJob(job.id)
                    }
                }
            }
        }
    }

    private func smallActionBtn(title: String, systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(tint.opacity(0.14))
            .overlay(
                Capsule()
                    .stroke(tint.opacity(0.38), lineWidth: 1)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func smallIconBtn(systemImage: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(ClipFlowTheme.bgSurface)
                .overlay(
                    Circle()
                        .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                )
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.t(systemImage == "trash" ? "common.delete" : "common.cancel"))
    }

    private func statusColor(for status: ExportJobStatus) -> Color {
        switch status {
        case .running: return ClipFlowTheme.iosBlue
        case .queued: return ClipFlowTheme.textSecondary
        case .paused: return ClipFlowTheme.iosAmber
        case .completed: return ClipFlowTheme.iosGreen
        case .failed: return ClipFlowTheme.iosRed
        }
    }

    private func progressFill(for status: ExportJobStatus) -> LinearGradient {
        switch status {
        case .failed:
            return ClipFlowTheme.deleteGradient
        case .completed:
            return LinearGradient(colors: [ClipFlowTheme.iosGreen, ClipFlowTheme.iosGreen], startPoint: .leading, endPoint: .trailing)
        case .paused:
            return LinearGradient(colors: [ClipFlowTheme.iosAmber, ClipFlowTheme.accentOrange], startPoint: .leading, endPoint: .trailing)
        default:
            return ClipFlowTheme.exportProgressGradient
        }
    }

    private func encodingBadgeStyle(for mode: ExportEncodingMode) -> (label: String, foreground: Color, background: Color) {
        switch mode {
        case .passthrough:
            return (L10n.t("export.mode.passthrough"), ClipFlowTheme.iosGreen, ClipFlowTheme.iosGreen.opacity(0.16))
        case .reencode:
            return (L10n.t("export.mode.reencode"), ClipFlowTheme.textSecondary, Color.white.opacity(0.08))
        case .mixed:
            return (L10n.t("export.mode.mixed"), ClipFlowTheme.iosAmber, ClipFlowTheme.iosAmber.opacity(0.16))
        case .pending:
            return ("", ClipFlowTheme.textSecondary, Color.clear)
        }
    }

    private func statusText(for job: ExportJob) -> String {
        switch job.status {
        case .running: return L10n.t("export.status.running")
        case .queued: return L10n.t("export.status.queued")
        case .paused:
            switch job.pauseReason {
            case .background:
                return L10n.t("export.status.paused_bg")
            case .needsReauthorization:
                return L10n.t("export.status.needs_reauth")
            default:
                return L10n.t("export.status.paused")
            }
        case .completed: return L10n.t("export.status.completed")
        case .failed: return L10n.t("export.status.failed")
        }
    }
}
