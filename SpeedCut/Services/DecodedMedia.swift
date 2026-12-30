import AVFoundation
import Accelerate
import CoreImage
import SwiftUI

extension AVURLAsset {
    var supportsEditing: Bool {
        get async {
            // Transport stream timestamps can reset across edits. Decode them on a continuous clock.
            if ["ts", "mts", "m2ts"].contains(url.pathExtension.lowercased()) { return false }
            guard (try? await load(.isPlayable)) == true,
                  let video = try? await loadTracks(withMediaType: .video).first,
                  (try? await video.load(.isDecodable)) == true else { return false }
            // AV1 playback capability does not imply frame extraction or editing support.
            if let formats = try? await video.load(.formatDescriptions),
               formats.contains(where: { $0.mediaSubType.rawValue == kCMVideoCodecType_AV1 }) {
                return false
            }
            if let audio = try? await loadTracks(withMediaType: .audio).first {
                return (try? await audio.load(.isDecodable)) == true
            }
            return true
        }
    }
}

/// Each consumer has its own demuxer so waveform scanning cannot move the preview or export cursor.
final class VideoDecoder {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    var isHDR: Bool { info.isPQ || info.isHLG }
    var colorSpace: CGColorSpace { !isHDR && info.isDisplayP3 ? Self.displayP3 : Self.sRGB }

    // Preserve PQ/HLG until Core Image maps the highlights. The native Main10
    // export path requests hdr=true and never passes through this conversion.
    static let previewContext = CIContext(options: [.cacheIntermediates: false])
    private var hdrBuffer: CVPixelBuffer?

    private func readSDR(at seconds: Double, into bytes: UnsafeMutableRawPointer,
                         width: Int, height: Int, stride: Int) -> Bool {
        guard width > 0, height > 0, stride >= width * 4 else { return false }
        let w = (width + 1) & ~1, h = (height + 1) & ~1
        if hdrBuffer.map({ CVPixelBufferGetWidth($0) != w || CVPixelBufferGetHeight($0) != h }) ?? true {
            let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
            guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                      options as CFDictionary, &hdrBuffer) == kCVReturnSuccess,
                  let buffer = hdrBuffer else { return false }
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                info.isPQ ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                .shouldPropagate)
        }
        guard let buffer = hdrBuffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        let ok = SCReadVideoBiPlanar(handle, seconds, true,
            CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
            CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)), Int32(w), Int32(h))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard ok else { return false }
        let image = CIImage(cvPixelBuffer: buffer, options: [.toneMapHDRtoSDR: true])
        Self.previewContext.render(image, toBitmap: bytes, rowBytes: stride,
            bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .BGRA8, colorSpace: Self.sRGB)
        return true
    }

    private static let rec709: vImage_ARGBToYpCbCr? = {
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235,
                                            CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        var conversion = vImage_ARGBToYpCbCr()
        let status = vImageConvert_ARGBToYpCbCr_GenerateConversion(
            kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &conversion,
            kvImageARGB8888, kvImage420Yp8_CbCr8, vImage_Flags(kvImageNoFlags))
        return status == kvImageNoError ? conversion : nil
    }()
    let info: SCMediaInfo
    private let handle: OpaquePointer

    init?(_ url: URL, scrubOnly: Bool = false, rawVideo: Bool = false) {
        var metadata = SCMediaInfo()
        guard url.isFileURL, let handle = rawVideo ? SCOpenRawVideo(url.path, &metadata) : SCOpen(url.path, false, &metadata) else { return nil }
        self.handle = handle
        info = metadata
        if scrubOnly { SCConfigureScrubDecoder(handle) }
    }

    var frameTime: Double { SCVideoFrameTime(handle) }

    func nextKeyframe(at seconds: Double) -> Double {
        SCNextVideoKeyframe(handle, seconds)
    }

    deinit { SCClose(handle) }

    func read(at seconds: Double, into bytes: UnsafeMutableRawPointer,
              width: Int, height: Int, stride: Int, fast: Bool = false) -> Bool {
        let time = max(0, min(seconds, info.duration - 1 / info.fps))
        if isHDR { return readSDR(at: time, into: bytes, width: width, height: height, stride: stride) }
        if fast {
            return SCReadVideoFast(handle, time, bytes.assumingMemoryBound(to: UInt8.self),
                                   Int32(width), Int32(height), Int32(stride))
        }
        return SCReadVideo(handle, time, bytes.assumingMemoryBound(to: UInt8.self),
                           Int32(width), Int32(height), Int32(stride))
    }

    func readBiPlanar(
        at seconds: Double,
        hdr: Bool = false,
        yPlane: UnsafeMutableRawPointer,
        yStride: Int,
        uvPlane: UnsafeMutableRawPointer,
        uvStride: Int,
        width: Int,
        height: Int
    ) -> Bool {
        let time = max(0, min(seconds, info.duration - 1 / info.fps))
        if !hdr && isHDR {
            guard width > 0, height > 0, width % 2 == 0, height % 2 == 0,
                  width <= 16384, height <= 16384, yStride >= width, uvStride >= width,
                  var conversion = Self.rec709 else { return false }
            let stride = (width * 4 + 63) & ~63
            var data = Data(count: stride * height)
            return data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress, readSDR(at: time, into: base, width: width,
                                                          height: height, stride: stride) else { return false }
                var src = vImage_Buffer(data: base, height: UInt(height), width: UInt(width), rowBytes: stride)
                var y = vImage_Buffer(data: yPlane, height: UInt(height), width: UInt(width), rowBytes: yStride)
                var uv = vImage_Buffer(data: uvPlane, height: UInt(height / 2), width: UInt(width / 2), rowBytes: uvStride)
                return vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &y, &uv, &conversion, [3, 2, 1, 0],
                    vImage_Flags(kvImageDoNotTile)) == kvImageNoError
            }
        }
        return SCReadVideoBiPlanar(
            handle,
            time, hdr,
            yPlane.assumingMemoryBound(to: UInt8.self),
            Int32(yStride),
            uvPlane.assumingMemoryBound(to: UInt8.self),
            Int32(uvStride),
            Int32(width),
            Int32(height)
        )
    }

    var displayWidth: Int {
        (info.rotation == 90 || info.rotation == 270) ? Int(info.height) : Int(info.width)
    }

    var displayHeight: Int {
        (info.rotation == 90 || info.rotation == 270) ? Int(info.width) : Int(info.height)
    }

    func image(at seconds: Double, maxSize: CGFloat, fast: Bool = false) -> CGImage? {
        let scale = min(1, maxSize / CGFloat(max(info.width, info.height)))
        let width = max(1, Int(CGFloat(info.width) * scale))
        let height = max(1, Int(CGFloat(info.height) * scale))
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: flags),
              let bytes = context.data,
              read(at: seconds, into: bytes, width: width, height: height, stride: context.bytesPerRow, fast: fast),
              let raw = context.makeImage()
        else { return nil }
        return Self.rotated(raw, degrees: Int(info.rotation))
    }

    static func rotated(_ image: CGImage, degrees: Int) -> CGImage? {
        let deg = ((degrees % 360) + 360) % 360
        guard deg != 0 else { return image }
        let srcW = image.width
        let srcH = image.height
        let dstW = (deg == 90 || deg == 270) ? srcH : srcW
        let dstH = (deg == 90 || deg == 270) ? srcW : srcH
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: image.colorSpace ?? Self.sRGB,
            bitmapInfo: flags
        ) else { return image }
        switch deg {
        case 90:
            ctx.translateBy(x: 0, y: CGFloat(dstH))
            ctx.rotate(by: -.pi / 2)
        case 180:
            ctx.translateBy(x: CGFloat(dstW), y: CGFloat(dstH))
            ctx.rotate(by: .pi)
        case 270:
            ctx.translateBy(x: CGFloat(dstW), y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            break
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        return ctx.makeImage() ?? image
    }
}

private actor PreviewFrames {
    let decoder: VideoDecoder
    init(_ decoder: VideoDecoder) { self.decoder = decoder }

    func image(at time: Double, fast: Bool) -> CGImage? {
        #if os(iOS)
        let scrubSize = MobileScrubPreview.maxEdge
        #else
        let scrubSize = 480.0
        #endif
        return decoder.image(at: time, maxSize: fast ? scrubSize : 1280, fast: fast)
    }
}

/// Keep a single decode in flight and coalesce fast scrubs to the most recent position.
@MainActor
final class DecodedPreview: ObservableObject {
    @Published private(set) var image: CGImage?
    private let frames: PreviewFrames
    private let fps: Double
    private var requestedTime: Double?
    private var requestedFast: Bool = false
    private var task: Task<Void, Never>?

    init(decoder: VideoDecoder) {
        frames = PreviewFrames(decoder)
        fps = decoder.info.fps
        show(0)
    }

    func show(_ time: Double, fast: Bool = false) {
        guard time.isFinite else { return }
        if let previous = requestedTime, abs(previous - time) < 0.5 / fps, requestedFast == fast { return }
        requestedTime = time
        requestedFast = fast
        guard task == nil else { return }
        task = Task { [weak self, frames] in
            while let target = self?.requestedTime {
                let isFast = self?.requestedFast ?? false
                let frame = await frames.image(at: target, fast: isFast)
                guard let self else { return }
                if let frame { self.image = frame }
                if target == self.requestedTime && isFast == self.requestedFast { break }
            }
            self?.task = nil
        }
    }
}

struct EditorSource {
    let asset: AVURLAsset
    let decoder: VideoDecoder?

    static func open(_ url: URL) async throws -> EditorSource {
        let asset = await AVURLAsset.editingAsset(for: url)
        if await asset.supportsEditing { return EditorSource(asset: asset, decoder: nil) }
        guard let decoder = VideoDecoder(url),
              let audio = DecodedAudio.asset(for: url, info: decoder.info),
              (try? await audio.load(.isPlayable)) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return EditorSource(asset: audio, decoder: decoder)
    }
}

/// A seekable Core Audio file backed by decoded samples. AVPlayer supplies the playback
/// clock, including a silent clock for video-only files. No full-length proxy is written.
final class DecodedAudio: NSObject, AVAssetResourceLoaderDelegate {
    private let handle: OpaquePointer?
    private let header: Data
    private let length: Int64

    private init?(url: URL, info: SCMediaInfo) {
        handle = info.hasAudio ? SCOpen(url.path, true, nil) : nil
        if info.hasAudio && handle == nil { return nil }
        let pcmLength = Int64((info.duration * 48000).rounded()) * 4
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: "caff".utf8)
        append(UInt16(1))
        append(UInt16(0))
        bytes.append(contentsOf: "desc".utf8)
        append(UInt64(32))
        append(Double(48000).bitPattern)
        bytes.append(contentsOf: "lpcm".utf8)
        for value: UInt32 in [2, 4, 1, 2, 16] { append(value) } // LE, bytes/packet, frames/packet, channels, bits
        bytes.append(contentsOf: "data".utf8)
        append(pcmLength + 4)
        append(UInt32(0))
        header = bytes
        length = Int64(bytes.count) + pcmLength
    }

    deinit { SCClose(handle) }

    static func asset(for url: URL, info: SCMediaInfo) -> AVURLAsset? {
        guard let reader = DecodedAudio(url: url, info: info),
              let virtual = URL(string: "speedcut://audio/\(UUID().uuidString).caf") else { return nil }
        let asset = AVURLAsset(url: virtual)
        let loader = asset.resourceLoader
        objc_setAssociatedObject(loader, Unmanaged.passUnretained(reader).toOpaque(), reader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        loader.setDelegate(reader, queue: DispatchQueue(label: "com.speedcut.pcm", qos: .userInitiated))
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = AVFileType.caf.rawValue
            info.contentLength = length
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        if let data = request.dataRequest {
            var offset = data.currentOffset
            guard offset >= 0, offset <= length else {
                if !request.isCancelled { request.finishLoading(with: CocoaError(.fileReadCorruptFile)) }
                return true
            }
            let end = data.requestsAllDataToEndOfResource ? length :
                offset + min(length - offset, Int64(data.requestedLength))
            let headerSize = Int64(header.count)
            if offset < headerSize {
                let upper = min(headerSize, end)
                data.respond(with: header[Int(offset)..<Int(upper)])
                offset = upper
            }
            while offset < end && !request.isCancelled {
                let count = Int(min(end - offset, 65536))
                let first = (offset - headerSize) / 4
                let skip = Int((offset - headerSize) % 4)
                let frames = (count + skip + 3) / 4
                var bytes = Data(count: frames * 4)
                if let handle {
                    let ok = bytes.withUnsafeMutableBytes {
                        SCReadAudio(handle, first, Int32(frames), $0.bindMemory(to: UInt8.self).baseAddress)
                    }
                    if !ok {
                        request.finishLoading(with: CocoaError(.fileReadCorruptFile))
                        return true
                    }
                }
                data.respond(with: bytes[skip..<(skip + count)])
                offset += Int64(count)
            }
        }
        if !request.isCancelled { request.finishLoading() }
        return true
    }
}
