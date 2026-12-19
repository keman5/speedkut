import AVFoundation
import CoreImage
import Photos
import UIKit

enum MediaEngineError: LocalizedError {
    case noKeptClips
    case exportSessionCreationFailed
    case exportFailed(String)
    case exportCancelled
    case photoLibraryDenied

    var errorDescription: String? {
        switch self {
        case .noKeptClips:
            return "至少需要保留 1 个片段"
        case .exportSessionCreationFailed:
            return "无法创建视频导出会话"
        case .exportFailed(let reason):
            return "导出失败：\(reason)"
        case .exportCancelled:
            return "已取消导出"
        case .photoLibraryDenied:
            return "没有相册写入权限，请在系统设置中允许"
        }
    }
}

actor MediaEngine {
    static let shared = MediaEngine()

    /// 生成项目列表封面图（480×270，取 min(1.0, duration * 0.3)）
    func generateCover(for url: URL, duration: Double) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        let targetSec = min(1.0, max(0, duration * 0.3))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        guard let (cgImage, _) = try? await generator.image(at: time) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// 生成视频时间轴缩略图（按均匀采样缓存）
    func generateThumbnails(for url: URL, duration: Double, count: Int = 36) async -> [Int: UIImage] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 140, height: 96)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

        var results: [Int: UIImage] = [:]
        let safeCount = max(1, count)
        let step = duration / Double(safeCount)

        for idx in 0..<safeCount {
            let sec = min(duration, (Double(idx) + 0.5) * step)
            let time = CMTime(seconds: sec, preferredTimescale: 600)
            do {
                let (cgImage, _) = try await generator.image(at: time)
                results[idx] = UIImage(cgImage: cgImage)
            } catch {
                continue
            }
        }
        return results
    }

    /// 从真实视频音轨按时间轴精准分桶提取归一化波形振幅（0.04 ~ 0.95）
    func extractWaveform(for url: URL, duration: Double, bins: Int) async -> [Float] {
        let safeBins = max(1, bins)
        let safeDuration = max(0.1, duration)
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            // 无音轨时返回平直线，避免误判静音
            return Array(repeating: 0.3, count: safeBins)
        }

        let sampleRate = 8000.0
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: Int(sampleRate),
        ]

        guard let reader = try? AVAssetReader(asset: asset) else {
            return Array(repeating: 0.3, count: safeBins)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            return Array(repeating: 0.3, count: safeBins)
        }
        reader.add(output)
        guard reader.startReading() else {
            return Array(repeating: 0.3, count: safeBins)
        }

        var sumAbs = Array(repeating: Float(0), count: safeBins)
        var counts = Array(repeating: Int(0), count: safeBins)
        let sampleStride = 4

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            let ptsSeconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard ptsSeconds.isFinite else { continue }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let ptr = dataPointer else { continue }

            let sampleCount = length / MemoryLayout<Int16>.size
            ptr.withMemoryRebound(to: Int16.self, capacity: sampleCount) { int16Ptr in
                var i = 0
                while i < sampleCount {
                    let t = ptsSeconds + Double(i) / sampleRate
                    let rawBin = Int((t / safeDuration) * Double(safeBins))
                    let bin = min(safeBins - 1, max(0, rawBin))
                    let norm = abs(Float(int16Ptr[i])) / 32767.0
                    sumAbs[bin] += norm
                    counts[bin] += 1
                    i += sampleStride
                }
            }
        }

        var means = Array(repeating: Float(0.05), count: safeBins)
        var lastValue: Float = 0.05
        for b in 0..<safeBins {
            if counts[b] > 0 {
                let v = sumAbs[b] / Float(counts[b])
                means[b] = v
                lastValue = v
            } else {
                means[b] = lastValue
            }
        }

        let maxVal = max(0.001, means.max() ?? 1)
        return means.map { min(0.95, max(0.04, ($0 / maxVal) * 0.95)) }
    }

    /// 自动识别静音低能量区间（返回原片起止时间数组）
    static func detectSilentRanges(waveform: [Float], duration: Double, threshold: Float = 0.14, minDuration: Double = 1.2) -> [(Double, Double)] {
        guard !waveform.isEmpty, duration > 1 else { return [] }
        let binDur = duration / Double(waveform.count)
        var ranges: [(Double, Double)] = []
        var runStart: Int?

        for (i, amp) in waveform.enumerated() {
            if amp < threshold {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                let len = Double(i - s) * binDur
                if len >= minDuration {
                    ranges.append((Double(s) * binDur, Double(i) * binDur))
                }
                runStart = nil
            }
        }
        if let s = runStart {
            let len = Double(waveform.count - s) * binDur
            if len >= minDuration {
                ranges.append((Double(s) * binDur, duration))
            }
        }
        return ranges
    }

    /// 使用 AVMutableComposition 拼接保留片段并导出到临时 MP4，随后写入相册
    func exportKeptClips(
        sourceURL: URL,
        keptClips: [ClipSegment],
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard !keptClips.isEmpty else {
            throw MediaEngineError.noKeptClips
        }

        let asset = AVURLAsset(url: sourceURL)
        let composition = AVMutableComposition()

        let srcVideoTrack = try? await asset.loadTracks(withMediaType: .video).first
        let srcAudioTrack = try? await asset.loadTracks(withMediaType: .audio).first

        let compVideo = srcVideoTrack != nil
            ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let compAudio = srcAudioTrack != nil
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil

        if let srcVideoTrack, let compVideo {
            if let transform = try? await srcVideoTrack.load(.preferredTransform) {
                compVideo.preferredTransform = transform
            }
        }

        var cursor = CMTime.zero
        for clip in keptClips {
            let start = CMTime(seconds: clip.srcStart, preferredTimescale: 600)
            let dur = CMTime(seconds: max(0.1, clip.duration), preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: dur)

            if let srcVideoTrack, let compVideo {
                try compVideo.insertTimeRange(range, of: srcVideoTrack, at: cursor)
            }
            if let srcAudioTrack, let compAudio {
                try? compAudio.insertTimeRange(range, of: srcAudioTrack, at: cursor)
            }
            cursor = cursor + dur
        }

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipFlow_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaEngineError.exportSessionCreationFailed
        }
        exportSession.outputURL = outURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true

        let progressTask = Task {
            while !Task.isCancelled {
                progressHandler(Double(exportSession.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }

        await exportSession.export()
        progressTask.cancel()

        switch exportSession.status {
        case .completed:
            progressHandler(1.0)
            try await saveVideoToPhotos(url: outURL)
            return outURL
        case .cancelled:
            throw MediaEngineError.exportCancelled
        default:
            let msg = exportSession.error?.localizedDescription ?? "未知错误"
            throw MediaEngineError.exportFailed(msg)
        }
    }

    private func saveVideoToPhotos(url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw MediaEngineError.photoLibraryDenied
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
