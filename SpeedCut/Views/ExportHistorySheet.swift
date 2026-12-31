import AVFoundation
import SwiftUI

/// 历史导出片段快照列表弹窗（展示缩略图、保留时长、原片区间与全片分布条，点击一键回退）
struct ExportHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: EditorViewModel

    private static let sameDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let multiDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    var body: some View {
        ZStack {
            ClipFlowTheme.bgPhone
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                if vm.exportSnapshots.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(Array(vm.exportSnapshots.enumerated()), id: \.element.id) { index, snapshot in
                                snapshotCard(snapshot: snapshot, index: index)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(L10n.t("export.history.sheet_title"))
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundStyle(.white)
                if !vm.exportSnapshots.isEmpty {
                    Text("\(vm.exportSnapshots.count)")
                        .font(ClipFlowTheme.mono(11, weight: .bold))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ClipFlowTheme.bgSurface)
                        .clipShape(Capsule())
                }
            }

            Spacer()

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
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(ClipFlowTheme.textMuted)
            Text(L10n.t("export.history.empty"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ClipFlowTheme.textSecondary)
            Spacer()
        }
    }

    private func snapshotCard(snapshot: ExportClipSnapshot, index: Int) -> some View {
        let isLatest = index == 0
        let displayTitle: String = {
            if let name = snapshot.outputFileName, !name.isEmpty {
                return name
            }
            return L10n.f("export.history.default_name", vm.exportSnapshots.count - index)
        }()

        return Button {
            vm.restoreExportSnapshot(snapshot)
            dismiss()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                // 左侧缩略图 + 保留时长角标
                ZStack(alignment: .bottomTrailing) {
                    ExportSnapshotThumbnailView(
                        videoURL: vm.videoURL,
                        sampleTime: snapshot.thumbnailSampleTime
                    )
                    .frame(width: 96, height: 56)
                    .background(Color.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(ClipFlowTheme.borderSubtle, lineWidth: 1)
                    )

                    Text(ClipFlowTheme.fmtShort(snapshot.keptDuration))
                        .font(ClipFlowTheme.mono(9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.black.opacity(0.75))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }

                // 中间信息区：标题 / 片段摘要 / 全片区间迷你条
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(displayTitle)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if isLatest {
                            Text(L10n.t("export.history.latest_badge"))
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(ClipFlowTheme.iosGreen)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ClipFlowTheme.iosGreen.opacity(0.16))
                                .clipShape(Capsule())
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            Image(systemName: snapshot.destinationType == "folder" ? "folder.fill" : "photo.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(formatDate(snapshot.exportedAt))
                                .font(ClipFlowTheme.mono(10, weight: .medium))
                        }
                        .foregroundStyle(ClipFlowTheme.textMuted)
                    }

                    Text(segmentSummary(for: snapshot))
                        .font(ClipFlowTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(ClipFlowTheme.textSecondary)
                        .lineLimit(1)

                    // 全片区间迷你指示条（展示此次导出截取了原片的哪一段）
                    Canvas { ctx, size in
                        let barRect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
                        ctx.fill(Capsule().path(in: barRect), with: .color(Color.white.opacity(0.1)))

                        let sourceDur = max(0.1, vm.sourceDuration)
                        for clip in snapshot.clips {
                            let startRatio = min(1.0, max(0.0, clip.srcStart / sourceDur))
                            let endRatio = min(1.0, max(startRatio, clip.srcEnd / sourceDur))
                            let x = size.width * CGFloat(startRatio)
                            let w = max(2.5, size.width * CGFloat(endRatio - startRatio))
                            let segRect = CGRect(x: x, y: 0, width: min(w, size.width - x), height: size.height)
                            let color = clip.markedDelete
                                ? ClipFlowTheme.iosRed.opacity(0.65)
                                : ClipFlowTheme.iosGreen
                            ctx.fill(Capsule().path(in: segRect), with: .color(color))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 3.5)
                }

                // 右侧「回退」胶囊按钮
                Text(L10n.t("export.history.action.restore"))
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(ClipFlowTheme.iosBlue)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(ClipFlowTheme.iosBlue.opacity(0.14))
                    .overlay(
                        Capsule()
                            .stroke(ClipFlowTheme.iosBlue.opacity(0.42), lineWidth: 1)
                    )
                    .clipShape(Capsule())
                    .fixedSize()
            }
            .padding(10)
            .background(ClipFlowTheme.bgCard)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isLatest ? ClipFlowTheme.iosGreen.opacity(0.4) : ClipFlowTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func segmentSummary(for snapshot: ExportClipSnapshot) -> String {
        if snapshot.keptCount == 1 && snapshot.markedDeleteCount == 0,
           let range = snapshot.firstKeptRange {
            return L10n.f(
                "export.history.single_range",
                ClipFlowTheme.fmtShort(range.start),
                ClipFlowTheme.fmtShort(range.end)
            )
        }
        return L10n.f(
            "export.history.multi_summary",
            snapshot.keptCount,
            snapshot.clips.count,
            snapshot.markedDeleteCount
        )
    }

    private func formatDate(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return Self.sameDayFormatter.string(from: date)
        }
        return Self.multiDayFormatter.string(from: date)
    }
}

/// 独立于预览/搓轨管线的历史导出缩略图视图（带内存 NSCache）
private struct ExportSnapshotThumbnailView: View {
    let videoURL: URL
    let sampleTime: Double

    @State private var image: PlatformImage?

    private static let cache: NSCache<NSString, PlatformImage> = {
        let c = NSCache<NSString, PlatformImage>()
        c.countLimit = 80
        return c
    }()

    private var cacheKey: NSString {
        "\(videoURL.path)#\(Int((max(0, sampleTime) * 10).rounded()))" as NSString
    }

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(ClipFlowTheme.textMuted)
            }
        }
        .task(id: cacheKey) {
            if let cached = Self.cache.object(forKey: cacheKey) {
                image = cached
                return
            }
            let generated = await Self.generateThumbnail(url: videoURL, time: max(0, sampleTime))
            guard !Task.isCancelled, let generated else { return }
            Self.cache.setObject(generated, forKey: cacheKey)
            image = generated
        }
    }

    private static func generateThumbnail(url: URL, time: Double) async -> PlatformImage? {
        let asset = await AVURLAsset.editingAsset(for: url)
        if !(await asset.supportsEditing) {
            return await Task.detached(priority: .utility) {
                guard let decoder = VideoDecoder(url),
                      let frame = decoder.image(at: time, maxSize: 240) ?? decoder.image(at: 0, maxSize: 240) else {
                    return nil
                }
                return PlatformImage(cgImage: frame)
            }.value
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 150)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        guard let (cgImage, _) = try? await generator.image(at: cmTime) else {
            return nil
        }
        return PlatformImage(cgImage: cgImage)
    }
}
