import AVFoundation
import VideoToolbox

/// Encode only the selected ranges. Output chunks follow the same resume and stitching
/// rules as native AVAssetExportSession chunks.
enum DecodedExport {
    static func write(source: URL, clips: [ClipSegment], output: URL, edgeDecoder: VideoDecoder? = nil,
                      session: ActiveExportSessionBox, progress: @escaping @Sendable (Double) -> Void) async throws {
        #if DEBUG || SPEEDCUT_REVIEW
        session.recordDecodedWrite()
        #endif
        let invalid = MediaEngineError.exportFailed(L10n.t("error.unsupported_video"))
        guard let decoder = edgeDecoder ?? VideoDecoder(source) else { throw invalid }
        let info = decoder.info
        let videoOnly = edgeDecoder != nil
        let audio = info.hasAudio && !videoOnly ? SCOpen(source.path, true, nil) : nil
        defer { SCClose(audio) }
        if info.hasAudio && !videoOnly && audio == nil { throw invalid }

        let width = (Int(info.width) + 1) & ~1
        let height = (Int(info.height) + 1) & ~1
        let directory = output.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent("tmp_" + UUID().uuidString + ".mp4")
        // A successful move (or writer cancellation) already consumed the file.
        var published = false
        defer {
            if !published && FileManager.default.fileExists(atPath: temporary.path) {
                try? FileManager.default.removeItem(at: temporary)
            }
        }
        let writer = try AVAssetWriter(url: temporary, fileType: .mp4)
        #if DEBUG || SPEEDCUT_REVIEW
        defer {
            if !published {
                let failure = writer.error as NSError?
                print("DecodedExport status=\(writer.status.rawValue) error=\(failure?.domain ?? "-")/\(failure?.code ?? 0) temporaryExists=\(FileManager.default.fileExists(atPath: temporary.path))")
            }
        }
        #endif
        // Keep HDR in its native transfer function through P010 and HEVC Main10.
        // An unavailable HDR encoder must fail before an SDR-labelled file is delivered.
        let hdr = info.isPQ || info.isHLG
        let primaries = info.isDisplayP3 ? AVVideoColorPrimaries_P3_D65 :
            (info.has709Primaries ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_SMPTE_C)
        let colorProps: [String: String] = hdr ? [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: info.isPQ ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ] : [
            AVVideoColorPrimariesKey: primaries,
            AVVideoTransferFunctionKey: info.isSRGB ? kCVImageBufferTransferFunction_sRGB as String : AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: info.uses709Matrix ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_601_4,
        ]
        var compression: [String: Any] = [
            AVVideoAllowFrameReorderingKey: false,
            AVVideoExpectedSourceFrameRateKey: Int(info.fps.rounded())
        ]
        if hdr { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        let settings: [String: Any] = [
            AVVideoCodecKey: hdr ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProps,
            AVVideoCompressionPropertiesKey: compression
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw invalid }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        switch info.rotation {
        case 90:
            video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        case 180:
            video.transform = CGAffineTransform(rotationAngle: .pi)
        case 270:
            video.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        default:
            break
        }
        // 直接使用 VideoToolbox 硬件编码器原生 NV12/P010 + IOSurface，省去 CPU YUV→BGRA 与 GPU BGRA→NV12 双重转换
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(video) else { throw invalid }
        writer.add(video)
        let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160000
        ])
        if audio != nil {
            guard writer.canAdd(sound) else { throw invalid }
            writer.add(sound)
        }
        guard writer.startWriting() else { throw writer.error ?? invalid }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = pixels.pixelBufferPool else { throw invalid }

        let duration = max(0.05, clips.reduce(0) { $0 + $1.duration })
        var cursor: Int64 = 0
        var lastWrite = ContinuousClock.now
        for (index, clip) in clips.enumerated() {
            let count = Int64((clip.duration * 48000).rounded(videoOnly ? .up : .toNearestOrAwayFromZero))
            let first = Int64((clip.srcStart * 48000).rounded())
            var sample: Int64 = 0
            var frame = 0
            var audioSample: Int64 = audio == nil ? count : 0
            // The writer can throttle either input until the other one advances.
            while sample < count || audioSample < count {
                if session.isCancelled || Task.isCancelled { throw MediaEngineError.exportCancelled }
                let videoReady = sample < count && video.isReadyForMoreMediaData
                if let audio, audioSample < count, sound.isReadyForMoreMediaData,
                   audioSample <= sample || !videoReady {
                    let frames = Int(min(4096, count - audioSample))
                    let time = CMTime(value: cursor + audioSample, timescale: 48000)
                    let buffer = try audioBuffer(audio, start: first + audioSample, count: frames, time: time)
                    guard sound.append(buffer) else { throw writer.error ?? invalid }
                    audioSample += Int64(frames)
                    if audioSample == count && index == clips.count - 1 { sound.markAsFinished() }
                    lastWrite = .now
                    continue
                }
                guard videoReady else {
                    guard writer.status == .writing, lastWrite.duration(to: .now) < .seconds(10)
                    else { throw writer.error ?? invalid }
                    try await Task.sleep(nanoseconds: 2_000_000)
                    continue
                }
                let time = CMTime(value: cursor + sample, timescale: 48000)
                try autoreleasepool {
                    var buffer: CVPixelBuffer?
                    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                          let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw invalid }
                    let ok: Bool
                    if let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                       let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
                        ok = decoder.readBiPlanar(
                            at: clip.srcStart + Double(sample) / 48000,
                            hdr: hdr, yPlane: yBase,
                            yStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                            uvPlane: uvBase,
                            uvStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
                            width: width,
                            height: height
                        )
                    } else {
                        ok = false
                    }
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    guard ok, pixels.append(buffer, withPresentationTime: time) else { throw writer.error ?? invalid }
                }
                frame += 1
                lastWrite = .now
                sample = min(count, Int64((Double(frame) * 48000 / info.fps).rounded()))
                if sample == count && index == clips.count - 1 { video.markAsFinished() }
                if frame % 5 == 0 { progress(Double(cursor + sample) / 48000 / duration) }
            }
            cursor += count
        }
        writer.endSession(atSourceTime: CMTime(value: cursor, timescale: 48000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? invalid }
        if session.isCancelled || Task.isCancelled { throw MediaEngineError.exportCancelled }
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: output)
        }
        published = true
        progress(1)
    }

    private static func audioBuffer(_ decoder: OpaquePointer, start: Int64, count: Int, time: CMTime) throws -> CMSampleBuffer {
        let invalid = MediaEngineError.exportFailed(L10n.t("error.unsupported_video"))
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let bytes = buffer.mutableAudioBufferList.pointee.mBuffers.mData,
              SCReadAudio(decoder, start, Int32(count), bytes.assumingMemoryBound(to: UInt8.self)) else { throw invalid }
        buffer.frameLength = AVAudioFrameCount(count)
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: count, presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample
        ) == noErr, let sample,
        CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr,
        CMSampleBufferSetDataReady(sample) == noErr else { throw invalid }
        return sample
    }
}
