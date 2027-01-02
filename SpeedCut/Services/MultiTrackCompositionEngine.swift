import AVFoundation
import CoreGraphics
import Foundation

/// 构建完成的多轨道 AVFoundation 合成对象；调用方需在销毁时释放安全作用域 URL。
final class BuiltMultiTrackComposition {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition?
    let audioMix: AVMutableAudioMix?
    let renderSize: CGSize
    let duration: Double
    private let scopedURLs: [URL]
    private let retainedAssets: [AVURLAsset]
    private var didStop = false

    init(
        composition: AVMutableComposition,
        videoComposition: AVMutableVideoComposition?,
        audioMix: AVMutableAudioMix?,
        renderSize: CGSize,
        duration: Double,
        scopedURLs: [URL],
        retainedAssets: [AVURLAsset]
    ) {
        self.composition = composition
        self.videoComposition = videoComposition
        self.audioMix = audioMix
        self.renderSize = renderSize
        self.duration = duration
        self.scopedURLs = scopedURLs
        self.retainedAssets = retainedAssets
    }

    func stopScopedAccess() {
        guard !didStop else { return }
        didStop = true
        for url in scopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        stopScopedAccess()
    }
}

enum MultiTrackCompositionError: LocalizedError {
    case noPlayableClips
    case assetUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noPlayableClips:
            return L10n.t("error.no_kept_clips")
        case .assetUnavailable(let name):
            return L10n.f("multitrack.error.asset_unavailable", name)
        }
    }
}

enum MultiTrackCompositionEngine {
    private struct LoadedAsset {
        let ref: MediaAssetRef
        let asset: AVURLAsset
        let videoTrack: AVAssetTrack?
        let audioTrack: AVAssetTrack?
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let displaySize: CGSize
    }

    private struct PlacedVideoSegment {
        let compositionTrack: AVMutableCompositionTrack
        let timelineStart: Double
        let timelineEnd: Double
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let zIndex: Int
    }

    /// 探测单个视频或音频文件元信息，用于加入多轨道素材库
    static func probeAsset(url: URL, createBookmark: Bool = true) async -> MediaAssetRef? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let asset = await AVURLAsset.editingAsset(for: url)
        defer { withExtendedLifetime(asset) {} }
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        guard dur.isFinite, dur > 0.1 else { return nil }

        let vTrack = try? await asset.loadTracks(withMediaType: .video).first
        let aTrack = try? await asset.loadTracks(withMediaType: .audio).first
        guard vTrack != nil || aTrack != nil else { return nil }

        var w: Int?
        var h: Int?
        if let vTrack, let natural = try? await vTrack.load(.naturalSize) {
            let transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            let rw = Int(abs(rect.width).rounded())
            let rh = Int(abs(rect.height).rounded())
            if rw > 0 && rh > 0 {
                w = rw
                h = rh
            }
        }

        let name = url.deletingPathExtension().lastPathComponent
        return MediaAssetRef(
            id: UUID(),
            displayName: name.isEmpty ? url.lastPathComponent : name,
            filePath: url.path,
            bookmarkData: createBookmark ? MediaAssetRef.createBookmark(for: url) : nil,
            duration: dur,
            hasVideo: vTrack != nil,
            hasAudio: aTrack != nil,
            naturalWidth: w,
            naturalHeight: h,
            isAudioOnly: vTrack == nil
        )
    }

    /// 构建多轨道实时预览或导出合成对象（上层全屏覆盖下层 + 多轨音频混音）
    static func build(
        timeline: MultiTrackTimeline,
        forExport: Bool
    ) async throws -> BuiltMultiTrackComposition {
        let effective = forExport ? timeline.compactedForExport() : timeline
        guard effective.keptClipsCount > 0 || !effective.tracks.flatMap(\.clips).isEmpty else {
            throw MultiTrackCompositionError.noPlayableClips
        }

        var scopedURLs: [URL] = []
        var loadedAssets: [UUID: LoadedAsset] = [:]
        var retainedAssets: [AVURLAsset] = []
        var shouldReleaseOnError = true
        defer {
            if shouldReleaseOnError {
                for url in scopedURLs { url.stopAccessingSecurityScopedResource() }
            }
        }

        let usedAssetIDs = Set(effective.tracks.flatMap(\.clips).map(\.assetID))
        for ref in effective.assets where usedAssetIDs.contains(ref.id) {
            let (url, didScope) = ref.resolveURL()
            if didScope { scopedURLs.append(url) }
            guard FileManager.default.fileExists(atPath: url.path) else {
                continue
            }
            let avAsset = await AVURLAsset.editingAsset(for: url)
            retainedAssets.append(avAsset)
            let vTrack = try? await avAsset.loadTracks(withMediaType: .video).first
            let aTrack = try? await avAsset.loadTracks(withMediaType: .audio).first
            var natural = CGSize(width: 1920, height: 1080)
            var transform = CGAffineTransform.identity
            var display = natural
            if let vTrack {
                natural = (try? await vTrack.load(.naturalSize)) ?? natural
                transform = (try? await vTrack.load(.preferredTransform)) ?? .identity
                let rect = CGRect(origin: .zero, size: natural).applying(transform)
                display = CGSize(width: max(2, abs(rect.width)), height: max(2, abs(rect.height)))
            }
            loadedAssets[ref.id] = LoadedAsset(
                ref: ref,
                asset: avAsset,
                videoTrack: vTrack,
                audioTrack: aTrack,
                naturalSize: natural,
                preferredTransform: transform,
                displaySize: display
            )
        }

        let renderSize = resolveRenderSize(
            timeline: effective,
            loadedAssets: loadedAssets,
            forExport: forExport
        )

        let composition = AVMutableComposition()
        var placedVideoSegments: [PlacedVideoSegment] = []
        var audioInputParams: [AVMutableAudioMixInputParameters] = []
        var maxTimelineEnd: Double = 0.0

        // 1. 构建视频轨（从底层 V1 到顶层 Vn）
        var videoTracksBottomUp: [TimelineTrack] = []
        if let main = effective.mainVideoTrack, !main.isHidden {
            videoTracksBottomUp.append(main)
        }
        videoTracksBottomUp.append(contentsOf: effective.overlayVideoTracks.filter { !$0.isHidden })

        for (zIndex, track) in videoTracksBottomUp.enumerated() {
            let validClips = track.clips
                .filter { (!forExport || !$0.markedDelete) && loadedAssets[$0.assetID]?.videoTrack != nil }
                .sorted { $0.timelineStart < $1.timelineStart }
            guard !validClips.isEmpty,
                  let compTrack = composition.addMutableTrack(
                      withMediaType: .video,
                      preferredTrackID: kCMPersistentTrackID_Invalid
                  ) else {
                continue
            }

            for clip in validClips {
                guard let loaded = loadedAssets[clip.assetID],
                      let srcTrack = loaded.videoTrack else { continue }
                let assetDur = (try? await loaded.asset.load(.duration).seconds) ?? loaded.ref.duration
                let safeSrcStart = max(0, min(clip.srcStart, max(0, assetDur - 0.05)))
                let maxAvailable = max(0.05, assetDur - safeSrcStart)
                let durSec = min(clip.duration, maxAvailable)
                guard durSec >= 0.05 else { continue }

                let range = CMTimeRange(
                    start: CMTime(seconds: safeSrcStart, preferredTimescale: 600),
                    duration: CMTime(seconds: durSec, preferredTimescale: 600)
                )
                let atTime = CMTime(seconds: max(0, clip.timelineStart), preferredTimescale: 600)
                do {
                    try compTrack.insertTimeRange(range, of: srcTrack, at: atTime)
                    let end = clip.timelineStart + durSec
                    maxTimelineEnd = max(maxTimelineEnd, end)
                    placedVideoSegments.append(
                        PlacedVideoSegment(
                            compositionTrack: compTrack,
                            timelineStart: clip.timelineStart,
                            timelineEnd: end,
                            naturalSize: loaded.naturalSize,
                            preferredTransform: loaded.preferredTransform,
                            zIndex: zIndex
                        )
                    )
                } catch {
                    continue
                }
            }
        }

        // 2. 构建多轨音频（主轨 + 叠加视频轨原声 + 独立音频轨）
        for track in effective.tracks where !track.isMuted && track.volume > 0.0001 {
            let validClips = track.clips
                .filter { (!forExport || !$0.markedDelete) && loadedAssets[$0.assetID]?.audioTrack != nil }
                .sorted { $0.timelineStart < $1.timelineStart }
            guard !validClips.isEmpty,
                  let compAudio = composition.addMutableTrack(
                      withMediaType: .audio,
                      preferredTrackID: kCMPersistentTrackID_Invalid
                  ) else {
                continue
            }

            let params = AVMutableAudioMixInputParameters(track: compAudio)
            var didInsertAny = false
            for clip in validClips {
                guard let loaded = loadedAssets[clip.assetID],
                      let srcAudio = loaded.audioTrack else { continue }
                let assetDur = (try? await loaded.asset.load(.duration).seconds) ?? loaded.ref.duration
                let safeSrcStart = max(0, min(clip.srcStart, max(0, assetDur - 0.05)))
                let maxAvailable = max(0.05, assetDur - safeSrcStart)
                let durSec = min(clip.duration, maxAvailable)
                guard durSec >= 0.05 else { continue }

                let range = CMTimeRange(
                    start: CMTime(seconds: safeSrcStart, preferredTimescale: 600),
                    duration: CMTime(seconds: durSec, preferredTimescale: 600)
                )
                let atTime = CMTime(seconds: max(0, clip.timelineStart), preferredTimescale: 600)
                do {
                    try compAudio.insertTimeRange(range, of: srcAudio, at: atTime)
                    didInsertAny = true
                    maxTimelineEnd = max(maxTimelineEnd, clip.timelineStart + durSec)
                    let gain: Float = clip.isMuted ? 0.0 : max(0.0, min(2.0, track.volume * clip.volume))
                    params.setVolume(gain, at: atTime)
                } catch {
                    continue
                }
            }
            if didInsertAny {
                audioInputParams.append(params)
            } else {
                composition.removeTrack(compAudio)
            }
        }

        let finalDuration = max(maxTimelineEnd, composition.duration.seconds)
        guard finalDuration >= 0.05,
              (!composition.tracks(withMediaType: .video).isEmpty || !composition.tracks(withMediaType: .audio).isEmpty) else {
            throw MultiTrackCompositionError.noPlayableClips
        }

        // 3. 构建视频合成指令（上层全屏覆盖下层，aspect-fit 居中适配画布）
        let videoComposition: AVMutableVideoComposition?
        if !placedVideoSegments.isEmpty {
            let vc = AVMutableVideoComposition()
            vc.renderSize = renderSize
            vc.frameDuration = CMTime(value: 1, timescale: 30)
            vc.instructions = buildVideoInstructions(
                segments: placedVideoSegments,
                totalDuration: finalDuration,
                renderSize: renderSize
            )
            videoComposition = vc
        } else {
            videoComposition = nil
        }

        let audioMix: AVMutableAudioMix?
        if !audioInputParams.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioInputParams
            audioMix = mix
        } else {
            audioMix = nil
        }

        shouldReleaseOnError = false
        return BuiltMultiTrackComposition(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: audioMix,
            renderSize: renderSize,
            duration: finalDuration,
            scopedURLs: scopedURLs,
            retainedAssets: retainedAssets
        )
    }

    private static func resolveRenderSize(
        timeline: MultiTrackTimeline,
        loadedAssets: [UUID: LoadedAsset],
        forExport: Bool
    ) -> CGSize {
        var rawSize = CGSize(width: 1920, height: 1080)
        if let cw = timeline.canvasWidth, let ch = timeline.canvasHeight, cw > 0, ch > 0 {
            rawSize = CGSize(width: cw, height: ch)
        } else if let firstMainID = timeline.mainVideoTrack?.clips.first?.assetID,
                  let loaded = loadedAssets[firstMainID], loaded.videoTrack != nil {
            rawSize = loaded.displaySize
        } else if let firstVideo = loadedAssets.values.first(where: { $0.videoTrack != nil }) {
            rawSize = firstVideo.displaySize
        }

        var w = max(2, rawSize.width)
        var h = max(2, rawSize.height)
        if !forExport {
            let maxEdge: CGFloat = 1920
            if max(w, h) > maxEdge {
                let scale = maxEdge / max(w, h)
                w *= scale
                h *= scale
            }
        }
        let evenW = max(2, (Int(w.rounded()) + 1) & ~1)
        let evenH = max(2, (Int(h.rounded()) + 1) & ~1)
        return CGSize(width: evenW, height: evenH)
    }

    private static func buildVideoInstructions(
        segments: [PlacedVideoSegment],
        totalDuration: Double,
        renderSize: CGSize
    ) -> [AVMutableVideoCompositionInstruction] {
        var rawPoints: [Double] = [0.0, totalDuration]
        for seg in segments {
            rawPoints.append(max(0.0, min(totalDuration, seg.timelineStart)))
            rawPoints.append(max(0.0, min(totalDuration, seg.timelineEnd)))
        }
        rawPoints.sort()

        var boundaries: [Double] = []
        for p in rawPoints {
            if let last = boundaries.last, abs(p - last) < 0.002 {
                continue
            }
            boundaries.append(p)
        }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        for i in 0..<(max(0, boundaries.count - 1)) {
            let t0 = boundaries[i]
            let t1 = boundaries[i + 1]
            guard t1 - t0 >= 0.002 else { continue }
            let mid = (t0 + t1) * 0.5
            let startCM = CMTime(seconds: t0, preferredTimescale: 600)
            let endCM = CMTime(seconds: t1, preferredTimescale: 600)
            let durCM = CMTimeSubtract(endCM, startCM)
            guard durCM.seconds > 0 else { continue }

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: startCM, duration: durCM)
            instruction.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

            // 上层全屏覆盖下层：仅最顶层视频轨 opacity = 1.0，其余被覆盖轨道设为 0.0
            let active = segments
                .filter { mid >= $0.timelineStart && mid < $0.timelineEnd }
                .sorted { $0.zIndex > $1.zIndex }

            var layerInstructions: [AVMutableVideoCompositionLayerInstruction] = []
            for (rank, seg) in active.enumerated() {
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: seg.compositionTrack)
                if rank == 0 {
                    let fitted = aspectFitTransform(
                        naturalSize: seg.naturalSize,
                        preferredTransform: seg.preferredTransform,
                        renderSize: renderSize
                    )
                    layer.setTransform(fitted, at: startCM)
                    layer.setOpacity(1.0, at: startCM)
                } else {
                    layer.setOpacity(0.0, at: startCM)
                }
                layerInstructions.append(layer)
            }
            instruction.layerInstructions = layerInstructions
            instructions.append(instruction)
        }
        return instructions
    }

    private static func aspectFitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        // 先将旋转后的画面原点归零，再等比缩放到 renderSize 并居中
        let normTransform = preferredTransform.concatenating(
            CGAffineTransform(translationX: -transformedRect.minX, y: -transformedRect.minY)
        )
        let dispW = max(1, abs(transformedRect.width))
        let dispH = max(1, abs(transformedRect.height))
        let scale = min(renderSize.width / dispW, renderSize.height / dispH)
        let offsetX = (renderSize.width - dispW * scale) * 0.5
        let offsetY = (renderSize.height - dispH * scale) * 0.5
        return normTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
    }
}
