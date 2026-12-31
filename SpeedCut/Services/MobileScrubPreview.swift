import AVFoundation
import Accelerate
import QuartzCore
import CoreImage
#if os(iOS)
import UIKit
#endif

/// 按实际解码器的索引划分预览窗口。剪辑列表和变长 GOP 都可能使关键帧偏离固定间隔。
private struct ScrubWindows: Sendable {
    private var boundaries: [Double] = []

    init(decoder: VideoDecoder? = nil) {
        guard let decoder else { return }
        // 长 GOP 仍以关键帧为边界，内部再分段。不能让一页用完整个缓存。
        let size = ScrubPixels.dimensions(decoder, maxEdge: MobileScrubPreview.maxEdge)
        let cost = max(1, size.stride * size.height * 3 / 2)
        let secondsPerPage = Double(max(1, MobileScrubPreview.byteLimit / 3 / cost / 20))
        var start = 0.0
        while start < decoder.info.duration && !Task.isCancelled {
            let key = decoder.nextKeyframe(at: start + 4)
            let end = min(decoder.info.duration, key > start && key <= start + 10 ? key : start + 6)
            let count = max(1, Int(ceil((end - start) / secondsPerPage)))
            for part in 0..<count {
                boundaries.append(start + (end - start) * Double(part) / Double(count))
            }
            start = end
        }
        boundaries.append(decoder.info.duration)
    }

    var hasIndex: Bool { !boundaries.isEmpty }

    func index(at time: Double) -> Int {
        guard !boundaries.isEmpty else { return Int(max(0, time)) }
        var low = 0
        var high = boundaries.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if boundaries[mid] <= time { low = mid } else { high = mid }
        }
        return low
    }

    func start(_ index: Int) -> Double {
        guard !boundaries.isEmpty else { return Double(index) }
        return boundaries[min(index, boundaries.count - 1)]
    }
}

/// 预读时按 NV12 保存，只有真正要上屏的帧才展开为 BGRA，每像素从 4 字节降到 1.5 字节。
private struct ScrubPixels: Sendable {
    private let width: Int
    private let height: Int
    private let stride: Int
    private let bytes: Data
    private let uses709: Bool
    private let isP3: Bool
    private let rotation: Int
    var byteCount: Int { bytes.count }

    static func dimensions(_ decoder: VideoDecoder, maxEdge: Double) -> (width: Int, height: Int, stride: Int) {
        let sourceWidth = Double(decoder.info.width)
        let sourceHeight = Double(decoder.info.height)
        let scale = min(1, maxEdge / max(sourceWidth, sourceHeight))
        let width = Int(sourceWidth * scale) & ~1
        let height = Int(sourceHeight * scale) & ~1
        return (width, height, (width + 63) & ~63)
    }

    init?(decoder: VideoDecoder, time: Double, maxEdge: Double) {
        let (width, height, stride) = Self.dimensions(decoder, maxEdge: maxEdge)
        guard width > 0, height > 0 else { return nil }
        rotation = Int(decoder.info.rotation)
        var data = Data(count: stride * height * 3 / 2)
        let ok = data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            return decoder.readBiPlanar(at: time, yPlane: base, yStride: stride,
                                    uvPlane: base + stride * height, uvStride: stride,
                                    width: width, height: height)
        }
        guard ok else { return nil }
        self.width = width
        self.height = height
        self.stride = stride
        self.bytes = data
        uses709 = decoder.isHDR || decoder.info.uses709Matrix
        isP3 = !decoder.isHDR && decoder.info.isDisplayP3
    }

    // 与解码器输出的有限范围及高清、标清色彩矩阵配对。
    private static func conversion(hd: Bool) -> vImage_YpCbCrToARGB? {
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235,
                                            CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        var info = vImage_YpCbCrToARGB()
        guard let matrix = hd ? kvImage_YpCbCrToARGBMatrix_ITU_R_709_2 : kvImage_YpCbCrToARGBMatrix_ITU_R_601_4
        else { return nil }
        let status = vImageConvert_YpCbCrToARGB_GenerateConversion(
            matrix, &range, &info, kvImage420Yp8_CbCr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags))
        return status == kvImageNoError ? info : nil
    }

    private static let hdConversion = conversion(hd: true)
    private static let sdConversion = conversion(hd: false)

    func image() -> CGImage? {
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard var info = uses709 ? Self.hdConversion : Self.sdConversion,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: isP3 ? VideoDecoder.displayP3 : VideoDecoder.sRGB, bitmapInfo: flags),
              let output = context.data else { return nil }
        return bytes.withUnsafeBytes { buffer in
            guard let address = buffer.baseAddress else { return nil }
            let base = UnsafeMutableRawPointer(mutating: address)
            var y = vImage_Buffer(data: base, height: UInt(height), width: UInt(width), rowBytes: stride)
            var uv = vImage_Buffer(data: base + stride * height, height: UInt(height / 2),
                                   width: UInt(width / 2), rowBytes: stride)
            var bgra = vImage_Buffer(data: output, height: UInt(height), width: UInt(width),
                                     rowBytes: context.bytesPerRow)
            let status = vImageConvert_420Yp8_CbCr8ToARGB8888(
                &y, &uv, &bgra, &info, [3, 2, 1, 0], 255, vImage_Flags(kvImageDoNotTile))
            guard status == kvImageNoError, let raw = context.makeImage() else { return nil }
            return VideoDecoder.rotated(raw, degrees: rotation)
        }
    }
}

/// 顺序解码，不占用解码器的原尺寸缓冲。
private actor ScrubPage {
    private var windows = ScrubWindows()
    private var decoder: VideoDecoder?
    private var checkedDecoder = false
    private let backgroundAllowed: @Sendable () -> Bool
    private static let context = CIContext(options: [.cacheIntermediates: false])

    init(backgroundAllowed: @escaping @Sendable () -> Bool) {
        self.backgroundAllowed = backgroundAllowed
    }

    struct Frame: Sendable {
        enum Content: Sendable {
            case bitmap(CGImage)
            case video(ScrubPixels)
        }

        let time: Double
        let content: Content

        var byteCount: Int {
            switch content {
            case .bitmap(let image): image.bytesPerRow * image.height
            case .video(let pixels): pixels.byteCount
            }
        }

        // 预热在通用执行器转换像素，不占用顺序读页的解码器。
        nonisolated func prepareImage() async -> CGImage? {
            Task.isCancelled ? nil : makeImage()
        }

        func makeImage() -> CGImage? {
            switch content {
            case .bitmap(let image): image
            case .video(let pixels): pixels.image()
            }
        }
    }

    // 大步跨页时只解一张。索引是 DTS，缓存、剪辑边界和显示仍使用实际 PTS。
    func sample(at time: Double, tolerance: Double) -> Frame? {
        guard checkedDecoder, let decoder, canRead(interactive: true) else { return nil }
        let key = decoder.nextKeyframe(at: max(0, time - tolerance))
        let request = abs(key - time) <= tolerance ? key + 0.000001 : time
        guard let pixels = ScrubPixels(decoder: decoder, time: request, maxEdge: MobileScrubPreview.maxEdge),
              decoder.frameTime.isFinite else { return nil }
        return Frame(time: decoder.frameTime, content: .video(pixels))
    }

    private func canRead(interactive: Bool) -> Bool {
        guard interactive else { return backgroundAllowed() }
        return !Task.isCancelled && ProcessInfo.processInfo.thermalState != .critical
    }

    func read(asset: AVAsset, index: Int, resumeAfter: Double?, interactive: Bool, initialRate: Double,
              setWindows: @MainActor (ScrubWindows) -> Void, publish: @MainActor ([Frame]) -> Double?) async -> Bool {
        guard !Task.isCancelled,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let transform = try? await track.load(.preferredTransform), !Task.isCancelled else { return false }
        // 打开项目时准备文件索引。省电时等触摸到达才开始解码。
        if !checkedDecoder {
            if let url = (asset as? AVURLAsset)?.url, url.isFileURL,
               let format = try? await track.load(.formatDescriptions).first,
               [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC].contains(format.mediaSubType.rawValue),
               transform.a * transform.d - transform.b * transform.c == 1, !Task.isCancelled {
                decoder = VideoDecoder(url, scrubOnly: true)
                windows = ScrubWindows(decoder: decoder)
            }
            if !Task.isCancelled { await setWindows(windows) }
            checkedDecoder = !Task.isCancelled
        }
        guard !Task.isCancelled else { return false }
        let start = windows.start(index)
        let duration = windows.start(index + 1) - start
        guard duration > 0 else { return false }
        if !interactive { await InteractionGate.shared.waitIfActive() }
        guard canRead(interactive: interactive) else { return false }
        if let decoder {
            return await readIndexed(decoder, start: start, duration: duration, resumeAfter: resumeAfter, interactive: interactive,
                                  initialRate: initialRate, publish: publish)
        }
        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        let resume = max(start, resumeAfter ?? start)
        guard resume < start + duration else { return true }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: resume, preferredTimescale: 60_000),
                                       end: CMTime(seconds: start + duration, preferredTimescale: 60_000))
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }

        // 视频矩阵以左上角为原点，Core Image 以左下角为原点。
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let orientation = flip.concatenating(transform).concatenating(flip)
        var batch: [Frame] = []
        var rate = initialRate
        var next = resumeAfter.map { (floor(($0 - start) * initialRate + 0.000001) + 1) / initialRate } ?? 0
        while !Task.isCancelled, let source = output.copyNextSampleBuffer() {
            let pts = source.outputPresentationTimeStamp
            let time = pts.seconds
            guard time >= start, time > (resumeAfter ?? -.infinity), time < start + duration, let buffer = source.imageBuffer else { continue }
            // 每 0.1 秒最多两帧，保留实际 PTS，兼容变帧率。
            let interval = source.duration.seconds
            let halfFrame = interval.isFinite ? max(0, min(interval, 1 / rate)) / 2 : 0
            let position = time - start + halfFrame + 0.000001
            guard position >= next, position < duration else { continue }
            guard let image = autoreleasepool(invoking: {
                Self.thumbnail(buffer, orientation: orientation)
            }) else { return false }
            batch.append(Frame(time: time, content: .bitmap(image)))
            if batch.count == 6 || (interactive && next == 0) {
                guard canRead(interactive: interactive),
                      let newRate = await publish(batch) else { return false }
                rate = newRate
                batch.removeAll(keepingCapacity: true)
            }
            next = (floor(position * rate) + 1) / rate
        }
        guard !Task.isCancelled, reader.status == .completed else { return false }
        if !batch.isEmpty, await publish(batch) == nil { return false }
        return true
    }

    private func readIndexed(_ decoder: VideoDecoder, start: Double, duration: Double, resumeAfter: Double?,
                          interactive: Bool, initialRate: Double,
                          publish: @MainActor ([Frame]) -> Double?) async -> Bool {
        let end = min(start + duration, decoder.info.duration)
        var next = resumeAfter.map { $0 + 1 / initialRate } ?? start
        var batch: [Frame] = []
        var lastTime = resumeAfter ?? -Double.infinity
        var rate = initialRate
        while next < end - 0.0001 {
            // 页首换算为流时间戳后向下取整，浮点误差可能退回上一个关键帧。
            // 只给页首留 1 微秒余量，缓存仍以实际解码时间为准。
            let request = next == start ? start + 0.000001 : next
            guard !Task.isCancelled else { return false }
            let content: Frame.Content
            let maxEdge = MobileScrubPreview.maxEdge
            if let pixels = ScrubPixels(decoder: decoder, time: request, maxEdge: maxEdge) {
                content = .video(pixels)
            } else if let image = decoder.image(at: request, maxSize: maxEdge, fast: true) {
                content = .bitmap(image)
            } else {
                return false
            }
            let time = decoder.frameTime
            if time.isFinite, time > lastTime, time < end {
                batch.append(Frame(time: time, content: content))
                lastTime = time
            }
            if batch.count == 3 || (interactive && next == start && !batch.isEmpty) {
                guard canRead(interactive: interactive), let newRate = await publish(batch) else { return false }
                rate = newRate
                batch.removeAll(keepingCapacity: true)
            }
            // B 帧会让索引的解码时间早于显示时间，采样点始终对齐整条时间轴。
            let position = max(next, time - 0.5 / decoder.info.fps)
            next = (floor(position * rate + 0.000001) + 1) / rate
        }
        if !Task.isCancelled, !batch.isEmpty, await publish(batch) == nil { return false }
        return !Task.isCancelled
    }

    private static func thumbnail(_ buffer: CVPixelBuffer, orientation: CGAffineTransform) -> CGImage? {
        let raw = CIImage(cvPixelBuffer: buffer, options: [.toneMapHDRtoSDR: true]).transformed(by: orientation)
        let size = raw.extent.size
        let scale = min(1, MobileScrubPreview.maxEdge / max(size.width, size.height))
        let image = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // 强制在后台完成像素转换，主线程只换图。
        return context.createCGImage(image, from: image.extent, format: .BGRA8,
                                     colorSpace: VideoDecoder.sRGB, deferred: false)
    }
}

@MainActor
final class MobileScrubPreview {
    nonisolated static let maxEdge = 768.0
    fileprivate nonisolated static let fastRate = 10.0
    let layer = CALayer()
    private var asset: AVAsset?
    private let backgroundAllowed: @Sendable () -> Bool
    private var reader: ScrubPage
    private var windows = ScrubWindows()
    private var preparedTime = 0.0
    private var pages: [Int: [ScrubPage.Frame]] = [:]
    private var completePages: Set<Int> = []
    private(set) var cachedBytes = 0
    nonisolated static let byteLimit = 64 * 1024 * 1024

    // 从快滑经过的页中每秒留一帧供折返。与整页共用预算，不能把稀疏帧当成已读完的页。
    private var trail: [Int: ScrubPage.Frame] = [:]
    private var fastMiss = false
    private var fastMovement: Bool { windows.hasIndex && abs(step) >= 0.25 }

    private func trimTrail(for cost: Int) {
        while cachedBytes + cost > Self.byteLimit, let key = trail.keys.max(by: {
            abs(Double($0) - (target?.time ?? preparedTime)) < abs(Double($1) - (target?.time ?? preparedTime))
        }), let removed = trail.removeValue(forKey: key) {
            cachedBytes -= removed.byteCount
        }
    }

    private func remember(_ frame: ScrubPage.Frame) {
        guard case .video = frame.content else { return }
        let key = Int(frame.time)
        guard trail[key] == nil else { return }
        trimTrail(for: frame.byteCount)
        guard cachedBytes + frame.byteCount <= Self.byteLimit else { return }
        trail[key] = frame
        cachedBytes += frame.byteCount
    }

    private func presentTrail(at time: Double, in clip: ClipSegment) {
        let radius = min(5, abs(step) * 2)
        let nearby = (Int(time - radius)...Int(time + radius)).compactMap { trail[$0] }
        if let frame = nearby.filter({ contains($0.time, in: clip) && abs($0.time - time) <= radius })
            .min(by: { abs($0.time - time) < abs($1.time - time) }) {
            present(frame)
        }
    }

    // 保留各页连续的前缀。只裁低优先级页的尾部，续读才可以安全地从 last 开始。
    private func makeRoom(for cost: Int, in index: Int) -> Bool {
        guard cost <= Self.byteLimit, let rank = order.firstIndex(of: index) else { return false }
        if cachedBytes + cost <= Self.byteLimit { return true }
        for key in order.dropFirst(rank + 1).reversed() {
            // 当前页和前方邻页优先于折返采样，其余远页优先退让。
            if key == order[1] { trimTrail(for: cost) }
            while cachedBytes + cost > Self.byteLimit, let removed = pages[key]?.popLast() {
                if loadingPage == key { stopLoading() }
                completePages.remove(key)
                cachedBytes -= removed.byteCount
                if pages[key]?.isEmpty == true { pages.removeValue(forKey: key) }
            }
            if cachedBytes + cost <= Self.byteLimit { break }
        }
        trimTrail(for: cost)
        return cachedBytes + cost <= Self.byteLimit
    }

    private func cache(_ batch: [ScrubPage.Frame], at index: Int) -> Bool {
        for frame in batch where frame.time > (pages[index]?.last?.time ?? -.infinity) {
            guard makeRoom(for: frame.byteCount, in: index) else { return false }
            pages[index, default: []].append(frame)
            cachedBytes += frame.byteCount
        }
        return true
    }

    private var order: [Int] = []
    private var loading: Task<Void, Never>?
    private var loadingPage: Int?
    private var generator: AVAssetImageGenerator?
    private var randomRead: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    private var nextImage: (time: Double, image: CGImage)?
    private var target: (time: Double, clip: ClipSegment)?
    private var waitingForPlayer = false
    private var step = 0.0
    private var direction = 0
    // 75ms 步进仍需 20 个采样点，过早降至 10 会重复上屏。
    private var previewRate: Double { abs(step) >= 0.10 ? Self.fastRate : 20 }
    private(set) var displayedTime: Double?
    var isScrubbing: Bool { target != nil && !waitingForPlayer }
    #if os(iOS)
    private var memoryWarning: NSObjectProtocol?
    #endif

    init(backgroundAllowed: @escaping @Sendable () -> Bool = { MediaEngine.canRunBackgroundMediaWork() }) {
        self.backgroundAllowed = backgroundAllowed
        reader = ScrubPage(backgroundAllowed: backgroundAllowed)
        layer.contentsGravity = .resizeAspect
        layer.zPosition = 1
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        #if os(iOS)
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.discardPages() }
        }
        #endif
    }

    deinit {
        loading?.cancel()
        warming?.cancel()
        randomRead?.cancel()
        #if os(iOS)
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
        #endif
    }

    private var proxy: (source: AVAsset, asset: AVURLAsset, range: Range<Double>)?
    private var activeOffset = 0.0

    func installProxy(_ url: URL, for source: AVAsset, start: Double, duration: Double, playhead: Double) {
        proxy = (source, AVURLAsset(url: url), start..<(start + duration))
        if !waitingForPlayer { prepare(at: playhead, asset: source) }
    }

    private func route(_ time: Double, source: AVAsset) -> (asset: AVAsset, offset: Double) {
        if let proxy, proxy.source === source, proxy.range.contains(time) {
            return (proxy.asset, proxy.range.lowerBound)
        }
        return (source, 0)
    }

    func prepare(at seconds: Double, asset: AVAsset) {
        guard seconds.isFinite, !isScrubbing else { return }
        let input = route(seconds, source: asset)
        select(input.asset)
        activeOffset = input.offset
        preparedTime = seconds - input.offset
        plan(around: preparedTime, direction: 0)
    }

    private func select(_ newAsset: AVAsset) {
        if asset !== newAsset {
            resetReader()
            asset = newAsset
        }
    }

    func show(_ seconds: Double, in clip: ClipSegment, asset: AVAsset,
              fallback: @escaping @MainActor (Double) -> Void) {
        guard seconds.isFinite else { return }
        let input = route(seconds, source: asset)
        let asset = input.asset
        let seconds = seconds - input.offset
        var clip = clip
        clip.srcStart = max(0, clip.srcStart - input.offset)
        clip.srcEnd -= input.offset
        select(asset)
        activeOffset = input.offset
        waitingForPlayer = false
        let previous = target
        if previous == nil {
            // 即使省电模式已拒绝本页的后台预热，首次触摸也必须重新发起实时读取。
            if loadingPage != nil { stopLoading() }
            order.removeAll()
        }
        if previous?.clip.id != clip.id {
            if let displayedTime, !contains(displayedTime, in: clip) { clearDisplay() }
            direction = 0
        }
        step = previous?.clip.id == clip.id ? seconds - (previous?.time ?? seconds) : 0
        if abs(step) > 0.0001 {
            if direction == 0 { order.removeAll() }
            direction = step > 0 ? 1 : -1
        }
        target = (seconds, clip)
        let wasFastMiss = fastMiss
        fastMiss = fastMovement && !hasCachedFrame(at: seconds, in: clip)
        if fastMiss != wasFastMiss {
            if wasFastMiss {
                stopLoading()
                randomRead?.cancel()
                randomRead = nil
                generator?.cancelAllCGImageGeneration()
            }
            order.removeAll()
        }
        plan(around: seconds, direction: direction)
        let hit = presentCached()
        // A fast swipe can stop between pages. Use the nearest retained sample
        // while the accurate page and random reader catch up, including on reversal.
        if !hit && direction != 0 && !trail.isEmpty {
            presentTrail(at: seconds, in: clip)
        }
        if fastMiss { loadNext() }
        if hit { warmNextFrame(in: clip, at: seconds) }
        if !hit && randomRead == nil {
            readMissing(asset) { fallback($0 + input.offset) }
        }
    }

    // 交互只读当前页和前进方向的下一页。空闲时按距离填充，直到触达预算。
    private func plan(around seconds: Double, direction: Int) {
        let center = windows.index(at: seconds)
        let sign = direction < 0 ? -1 : 1
        var wanted = [center]
        let reach = fastMovement ? 1 : 4
        for distance in 1...reach {
            for key in [center + sign * distance, center - sign * distance]
                where key >= 0 && windows.start(key) < windows.start(key + 1) {
                wanted.append(key)
            }
        }
        guard order != wanted else { return }
        order = wanted
        if let loadingPage, loadingPage != center,
           (!wanted.contains(loadingPage) || (isScrubbing && loadingPage != center + direction)
            || !completePages.contains(center)) {
            stopLoading()
        }
        for index in pages.keys where !wanted.contains(index) { evict(index, keepSamples: fastMovement) }
        loadNext()
    }

    private func loadNext() {
        guard loading == nil, let asset, let center = order.first else { return }
        // 单个在途读取不随每次跨页取消。下次触摸直接取最新目标，不排队追赶历史位置。
        if fastMiss, let target {
            let tolerance = min(5, abs(step) * 3)
            loading = Task(priority: .userInitiated) { [weak self, reader] in
                let frame = await reader.sample(at: target.time, tolerance: tolerance)
                guard let self else { return }
                self.loading = nil
                if Task.isCancelled || !self.fastMiss {
                    self.loadNext()
                    return
                }
                if let frame, let latest = self.target, latest.clip.id == target.clip.id,
                   self.contains(frame.time, in: latest.clip) {
                    self.remember(frame)
                    self.present(frame)
                }
                if let latest = self.target, latest.time != target.time || latest.clip.id != target.clip.id {
                    self.loadNext()
                }
            }
            return
        }
        let interactive = isScrubbing
        guard let index = order.first(where: {
            !completePages.contains($0) && (!interactive || $0 == center || $0 == center + direction)
        }) else { return }
        loadingPage = index
        let resumeAfter = pages[index]?.last?.time
        loading = Task(priority: interactive ? .userInitiated : .utility) { [weak self, previewRate, reader] in
            let completed = await reader.read(
                asset: asset, index: index, resumeAfter: resumeAfter, interactive: interactive, initialRate: previewRate,
                setWindows: { [weak self] windows in
                    guard let self, !Task.isCancelled else { return }
                    self.windows = windows
                    self.plan(around: self.target?.time ?? self.preparedTime, direction: self.direction)
                }
            ) { [weak self] batch in
                guard let self, !Task.isCancelled,
                      self.isScrubbing || !InteractionGate.shared.isUserInteracting else { return nil }
                guard self.cache(batch, at: index) else { return nil }
                if !self.presentCached(), let target = self.target,
                   let frame = batch.min(by: { abs($0.time - target.time) < abs($1.time - target.time) }),
                   self.direction != 0, (frame.time - target.time) * Double(self.direction) <= 0,
                   abs(frame.time - target.time) <= max(0.2, abs(self.step) * 15) {
                    self.present(frame)
                }
                return self.previewRate
            }
            guard let self else { return }
            self.loading = nil
            self.loadingPage = nil
            if Task.isCancelled {
                // 上一个 reader 已经退出，才允许为最新目标打开下一个。
                self.loadNext()
                return
            }
            // 省电模式可能拒绝松手后的后台续读。保留手势中已解好的部分，下一次触摸可直接复用。
            guard completed, self.pages[index] != nil, self.order.contains(index) else { return }
            self.completePages.insert(index)
            self.loadNext()
        }
    }

    private func contains(_ time: Double, in clip: ClipSegment) -> Bool {
        time >= clip.srcStart && time < clip.srcEnd
    }

    private func cachedFrame(at time: Double, in clip: ClipSegment) -> ScrubPage.Frame? {
        let index = windows.index(at: time)
        var best: ScrubPage.Frame?
        var distance = 0.065
        for key in (index - 1)...(index + 1) {
            guard let frames = pages[key], let first = frames.first, let last = frames.last,
                  first.time <= time + distance, last.time >= time - distance else { continue }
            for frame in frames {
                let delta = abs(frame.time - time)
                if delta < distance && contains(frame.time, in: clip) {
                    distance = delta
                    best = frame
                }
            }
        }
        return best
    }

    func hasCachedFrame(at time: Double, in clip: ClipSegment) -> Bool {
        cachedFrame(at: time, in: clip) != nil
    }

    private func presentCached() -> Bool {
        guard let target, let frame = cachedFrame(at: target.time, in: target.clip) else { return false }
        return present(frame)
    }

    private func warmNextFrame(in clip: ClipSegment, at time: Double) {
        guard direction != 0, warming == nil,
              let frame = cachedFrame(at: time + Double(direction) * max(0.05, abs(step)), in: clip),
              frame.time != displayedTime, frame.time != nextImage?.time,
              case .video = frame.content else { return }
        warming = Task(priority: .userInitiated) { [weak self] in
            let image = await frame.prepareImage()
            guard !Task.isCancelled, let self else { return }
            self.warming = nil
            if let image { self.nextImage = (frame.time, image) }
        }
    }

    private func cancelWarming() {
        warming?.cancel()
        warming = nil
        nextImage = nil
    }

    @discardableResult
    private func present(_ frame: ScrubPage.Frame) -> Bool {
        guard let target, contains(frame.time, in: target.clip) else { return false }
        if let displayedTime, contains(displayedTime, in: target.clip),
           abs(displayedTime - target.time) <= abs(frame.time - target.time) { return true }
        let ready = nextImage?.time == frame.time ? nextImage?.image : nil
        guard let bitmap = ready ?? frame.makeImage() else { return false }
        if ready != nil { nextImage = nil }
        // 细搓时复用展开图。快滑刚减速时保留紧凑格式，避免展开图挤掉折返采样。
        if trail.isEmpty, case .video = frame.content, abs(step) <= 0.050001, let key = order.first,
           let position = pages[key]?.firstIndex(where: { $0.time == frame.time }) {
            let expanded = ScrubPage.Frame(time: frame.time, content: .bitmap(bitmap))
            let extra = expanded.byteCount - frame.byteCount
            if makeRoom(for: extra, in: key) {
                pages[key]![position] = expanded
                cachedBytes += extra
            }
        }
        layer.contents = bitmap
        displayedTime = frame.time
        return true
    }

    /// 冷跳转只允许一个随机读取。完成时重新检查最新目标，避免旧帧盖住预取命中。
    private func readMissing(_ asset: AVAsset, fallback: @escaping @MainActor (Double) -> Void) {
        let images = generator ?? AVAssetImageGenerator(asset: asset)
        if generator == nil {
            images.appliesPreferredTrackTransform = true
            images.maximumSize = CGSize(width: 960, height: 960)
            generator = images
        }
        randomRead = Task { [weak self] in
            defer { if !Task.isCancelled { self?.randomRead = nil } }
            if self?.step == 0, let index = self?.loadingPage, let start = self?.windows.start(index),
               let time = self?.target?.time, abs(time - start) < 1 {
                // 首次静止定位可等页首，手指一旦移动就让随机读取接手。
                for _ in 0..<12 {
                    guard !Task.isCancelled, self?.step == 0 else { break }
                    try? await Task.sleep(for: .milliseconds(8))
                }
            }
            while let request = self?.target, !Task.isCancelled {
                if self?.presentCached() == true { return }
                let time = request.time
                // After a fling the previous wide tolerance can return the same
                // keyframe for many slow ticks. Bound it to one step on deceleration.
                let stride = abs(self?.step ?? 0)
                let slowing = stride < 0.1 && self?.trail.isEmpty == false
                let tolerance = min(5.0, max(0.02, stride * (slowing ? 1 : 4)))
                images.requestedTimeToleranceBefore = CMTime(
                    seconds: max(0, min(tolerance, time - request.clip.srcStart)), preferredTimescale: 60_000)
                images.requestedTimeToleranceAfter = CMTime(
                    seconds: max(0, min(tolerance, request.clip.srcEnd - time)), preferredTimescale: 60_000)
                let result = try? await images.image(at: CMTime(seconds: time, preferredTimescale: 60_000))
                guard let self, !Task.isCancelled, let latest = self.target, !self.presentCached() else { return }
                // 长 GOP 下一个请求可能跨越许多触摸事件。只要更接近当前目标就显示，
                // 否则持续拖动时可能丢弃所有已解出的帧。
                if let result, latest.clip.id == request.clip.id {
                    self.present(ScrubPage.Frame(time: result.actualTime.seconds, content: .bitmap(result.image)))
                } else if result == nil && !self.waitingForPlayer {
                    self.clearDisplay()
                    fallback(latest.time)
                    return
                }
                if latest.time == time && latest.clip.id == request.clip.id { return }
            }
        }
    }

    // 集中释放一批预览图也可能超过一帧的预算，交给后台处理。
    private func evict(_ index: Int, keepSamples: Bool = false) {
        completePages.remove(index)
        guard let frames = pages.removeValue(forKey: index), !frames.isEmpty else { return }
        cachedBytes -= frames.reduce(0) { $0 + $1.byteCount }
        if keepSamples {
            for frame in frames { remember(frame) }
        }
        DispatchQueue.global(qos: .utility).async { withExtendedLifetime(frames) {} }
    }

    private func stopLoading() {
        loading?.cancel()
        // 折返时，已解好的半页仍可倒序显示。重新进入该页时从末帧继续。
        loadingPage = nil
    }

    private func discardPages() {
        cancelWarming()
        stopLoading()
        for index in pages.keys { evict(index) }
        trail.removeAll()
        cachedBytes = 0
        completePages.removeAll()
        order.removeAll()
    }

    func endScrub(at seconds: Double? = nil) {
        cancelWarming()
        stopLoading()
        order.removeAll()
        fastMiss = false
        for frame in trail.values { cachedBytes -= frame.byteCount }
        trail.removeAll()
        step = 0
        direction = 0
        // 松手时若落点尚未解出，允许最后一次取图先显示，播放器就绪后再撤掉。
        if let seconds, let target, abs(target.time - (seconds - activeOffset)) < 0.001, randomRead != nil {
            waitingForPlayer = true
            return
        }
        waitingForPlayer = false
        randomRead?.cancel()
        randomRead = nil
        generator = nil
        target = nil
    }

    func clearDisplay() {
        displayedTime = nil
        layer.contents = nil
    }

    func reset() {
        proxy = nil
        resetReader()
    }

    private func resetReader() {
        endScrub()
        discardPages()
        clearDisplay()
        asset = nil
        windows = ScrubWindows()
        reader = ScrubPage(backgroundAllowed: backgroundAllowed)
    }
}
