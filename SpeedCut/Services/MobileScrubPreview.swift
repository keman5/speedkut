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
        var start = 0.0
        while start < decoder.info.duration && !Task.isCancelled {
            boundaries.append(start)
            let key = decoder.nextKeyframe(at: start + 4)
            guard key.isFinite else {
                // 索引缺失或不完整时改用固定窗口，避免把整段长片当作一页。
                if decoder.info.duration - start > 10 {
                    boundaries.removeAll()
                    return
                }
                break
            }
            start = key > start && key <= start + 10 ? key : start + 6
        }
        boundaries.append(decoder.info.duration)
    }

    func index(at time: Double) -> Int {
        guard !boundaries.isEmpty else { return Int(max(0, time) / 6) }
        var low = 0
        var high = boundaries.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if boundaries[mid] <= time { low = mid } else { high = mid }
        }
        return low
    }

    func start(_ index: Int) -> Double {
        guard !boundaries.isEmpty else { return Double(index) * 6 }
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
    var byteCount: Int { bytes.count }

    init?(decoder: VideoDecoder, time: Double, maxEdge: Double) {
        let sourceWidth = Double(decoder.info.width)
        let sourceHeight = Double(decoder.info.height)
        let scale = min(1, maxEdge / max(sourceWidth, sourceHeight),
                        sqrt(maxEdge * maxEdge * 9 / 16 / (sourceWidth * sourceHeight)))
        let width = Int(sourceWidth * scale) & ~1
        let height = Int(sourceHeight * scale) & ~1
        guard width > 0, height > 0 else { return nil }
        let stride = (width + 63) & ~63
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
        uses709 = decoder.info.uses709Matrix
        isP3 = decoder.info.isDisplayP3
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
            return status == kvImageNoError ? context.makeImage() : nil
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

        func makeImage() -> CGImage? {
            switch content {
            case .bitmap(let image): image
            case .video(let pixels): pixels.image()
            }
        }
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
               format.mediaSubType.rawValue == kCMVideoCodecType_H264,
               transform.isIdentity, !Task.isCancelled {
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
            return await readH264(decoder, start: start, duration: duration, resumeAfter: resumeAfter, interactive: interactive,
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
        if !batch.isEmpty { _ = await publish(batch) }
        return true
    }

    private func readH264(_ decoder: VideoDecoder, start: Double, duration: Double, resumeAfter: Double?,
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
            // 复用快滑采样档位。只调整接下来解码的帧，折返时仍直接复用缓存。
            let limit = rate == MobileScrubPreview.fastRate ? 640.0 : MobileScrubPreview.maxEdge
            let maxEdge = min(limit, sqrt(22_000_000 / (max(1, end - start) * rate * 1.5) * 16 / 9))
            if let pixels = ScrubPixels(decoder: decoder, time: request, maxEdge: maxEdge) {
                content = .video(pixels)
            } else if let image = decoder.image(at: request, maxSize: 640, fast: true) {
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
        if !Task.isCancelled, !batch.isEmpty { _ = await publish(batch) }
        return !Task.isCancelled
    }

    private static func thumbnail(_ buffer: CVPixelBuffer, orientation: CGAffineTransform) -> CGImage? {
        let raw = CIImage(cvPixelBuffer: buffer).transformed(by: orientation)
        let size = raw.extent.size
        let scale = min(1, 320 / max(size.width, size.height), sqrt(320 * 180 / (size.width * size.height)))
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
    static let byteLimit = 64 * 1024 * 1024

    private func cache(_ batch: [ScrubPage.Frame], at index: Int) {
        guard order.contains(index) else { return }
        for frame in batch where frame.time > (pages[index]?.last?.time ?? -.infinity) {
            let cost = frame.byteCount
            guard cost <= Self.byteLimit else { continue }
            // Keep the frames nearest the playhead across both native and NV12 pages.
            while cachedBytes + cost > Self.byteLimit {
                let anchor = target?.time ?? preparedTime
                let candidates = pages.flatMap { key, frames -> [(Int, Bool, Double)] in
                    guard let first = frames.first, let last = frames.last else { return [] }
                    return [(key, true, abs(first.time - anchor)), (key, false, abs(last.time - anchor))]
                }
                guard let (key, front, distance) = candidates.max(by: { $0.2 < $1.2 }),
                      distance > abs(frame.time - anchor) else { return }
                let removed = front ? pages[key]!.removeFirst() : pages[key]!.removeLast()
                cachedBytes -= removed.byteCount
            }
            pages[index, default: []].append(frame)
            cachedBytes += cost
        }
    }
    private var order: [Int] = []
    private var loading: Task<Void, Never>?
    private var loadingPage: Int?
    private var generator: AVAssetImageGenerator?
    private var randomRead: Task<Void, Never>?
    private var target: (time: Double, clip: ClipSegment)?
    private var waitingForPlayer = false
    private var step = 0.0
    private var direction = 0
    private var fast: Bool { abs(step) >= 0.075 }
    private var previewRate: Double { fast ? Self.fastRate : 20 }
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
        randomRead?.cancel()
        #if os(iOS)
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
        #endif
    }

    func prepare(at seconds: Double, asset: AVAsset) {
        guard seconds.isFinite, !isScrubbing else { return }
        select(asset)
        preparedTime = seconds
        plan(around: seconds, direction: 0)
    }

    private func select(_ newAsset: AVAsset) {
        if asset !== newAsset {
            reset()
            asset = newAsset
        }
    }

    func show(_ seconds: Double, in clip: ClipSegment, asset: AVAsset,
              fallback: @escaping @MainActor (Double) -> Void) {
        guard seconds.isFinite else { return }
        select(asset)
        waitingForPlayer = false
        let previous = target
        if previous == nil {
            // 即使省电模式已拒绝本页的后台预热，首次触摸也必须重新发起实时读取。
            if let loadingPage, pages[loadingPage] == nil { stopLoading() }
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
        let hit = presentCached()
        plan(around: seconds, direction: direction)
        if !hit && randomRead == nil {
            readMissing(asset, fallback: fallback)
        }
    }

    // 按关键帧间隔划分窗口，减少长 GOP 重复解码。只留当前页和前后各一页。
    private func plan(around seconds: Double, direction: Int) {
        let center = windows.index(at: seconds)
        let offsets = direction < 0 ? [0, -1, 1] : [0, 1, -1]
        let wanted = offsets.map { center + $0 }.filter { $0 >= 0 && windows.start($0) < windows.start($0 + 1) }
        if let loadingPage, fast, pages[center] == nil {
            let remaining = direction > 0 ? windows.start(center + 1) - seconds : seconds - windows.start(center)
            // 当前页赶不上手势时，直接预读下一页，避免继续解码已滑过的画面。
            let passed = (center - loadingPage) * direction > 0
            let nearEdge = center == loadingPage && remaining < abs(step) * 10
            if (passed || nearEdge) && wanted.contains(center + direction) && pages[center + direction] == nil {
                stopLoading()
            }
        }
        if order == wanted { return }
        order = wanted
        if let loadingPage, !wanted.contains(loadingPage) ||
            (isScrubbing && direction != 0 && loadingPage == center - direction) ||
            (loadingPage != center && pages[center] == nil && !fast) {
            stopLoading()
        }
        for index in pages.keys where !wanted.contains(index) {
            evict(index)
        }
        loadNext()
    }

    private func loadNext() {
        guard loading == nil, let asset, let center = order.first else { return }
        // 快滑时若已落后，从下一页迎接播放头。原位置由单次随机取帧兜底。
        let ahead = center + direction
        let remaining = direction > 0 ? windows.start(center + 1) - (target?.time ?? 0)
                                      : (target?.time ?? 0) - windows.start(center)
        // 倒拖已经进入缓存范围时，余下的高时间戳帧在手指后方。优先解前一页，
        // 避免折返时重新解码整个 GOP 才能补齐已经滑过的页尾。
        let coveredBackwards = direction < 0 && (pages[center]?.last?.time ?? -1) >= (target?.time ?? 0)
        let nearEdge = fast && remaining < abs(step) * 12
        let catchUp = (nearEdge || coveredBackwards) && order.contains(ahead) && !completePages.contains(ahead)
        guard let index = catchUp ? ahead : order.first(where: { !completePages.contains($0) }) else { return }
        // 只给当前位置和沿滑动方向即将到达的页实时优先级，反方向预热继续遵守省电门控。
        let interactive = isScrubbing && (index == center || index == ahead)
        if isScrubbing && !interactive { return }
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
                self.cache(batch, at: index)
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
            guard completed else { return }
            if self.pages[index] == nil { self.pages[index] = [] }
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

    @discardableResult
    private func present(_ frame: ScrubPage.Frame) -> Bool {
        guard let target, contains(frame.time, in: target.clip) else { return false }
        if let displayedTime, contains(displayedTime, in: target.clip),
           abs(displayedTime - target.time) <= abs(frame.time - target.time) { return true }
        guard let bitmap = frame.makeImage() else { return false }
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
            if let index = self?.loadingPage, let start = self?.windows.start(index),
               let time = self?.target?.time, abs(time - start) < 1 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            while let request = self?.target, !Task.isCancelled {
                if self?.presentCached() == true { return }
                let time = request.time
                let tolerance = min(5.0, max(0.02, abs(self?.step ?? 0) * 4))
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
    private func evict(_ index: Int) {
        completePages.remove(index)
        guard let frames = pages.removeValue(forKey: index), !frames.isEmpty else { return }
        cachedBytes -= frames.reduce(0) { $0 + $1.byteCount }
        DispatchQueue.global(qos: .utility).async { withExtendedLifetime(frames) {} }
    }

    private func stopLoading() {
        loading?.cancel()
        // 折返时，已解好的半页仍可倒序显示。重新进入该页时从末帧继续。
        loadingPage = nil
    }

    private func discardPages() {
        stopLoading()
        for index in pages.keys { evict(index) }
        completePages.removeAll()
        order.removeAll()
    }

    func endScrub(at seconds: Double? = nil) {
        stopLoading()
        order.removeAll()
        step = 0
        direction = 0
        // 松手时若落点尚未解出，允许最后一次取图先显示，播放器就绪后再撤掉。
        if let seconds, let target, abs(target.time - seconds) < 0.001, randomRead != nil {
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
        endScrub()
        discardPages()
        clearDisplay()
        asset = nil
        windows = ScrubWindows()
        reader = ScrubPage(backgroundAllowed: backgroundAllowed)
    }
}
