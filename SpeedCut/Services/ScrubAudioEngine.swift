import AVFoundation
import Darwin
import Foundation

// MARK: - mmap 只读 / 流式可写 Float32 PCM 文件映射（10 分钟单声道 48kHz ≈ 115MB 虚拟映射，极低常驻内存）

final class MappedPCMFile: @unchecked Sendable {
    private static let publicationLock = NSLock()

    func publishReady(at url: URL, fingerprint: String) {
        Self.publicationLock.lock()
        defer { Self.publicationLock.unlock() }
        var mapped = stat()
        var current = stat()
        guard fstat(fd, &mapped) == 0, lstat(fileURL.path, &current) == 0,
              mapped.st_dev == current.st_dev, mapped.st_ino == current.st_ino else { return }
        try? Data(fingerprint.utf8).write(to: url, options: .atomic)
    }

    private let fd: Int32
    private let mappedPtr: UnsafeMutableRawPointer
    private let byteLength: Int
    let samples: UnsafeBufferPointer<Float>
    let mutableSamples: UnsafeMutableBufferPointer<Float>?
    let fileURL: URL

    init?(url: URL) {
        let path = url.path
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd)
            return nil
        }

        let byteLen = Int(st.st_size)
        let floatSize = MemoryLayout<Float>.size
        let sampleCount = byteLen / floatSize
        guard sampleCount >= 2, sampleCount <= Int.max / MemoryLayout<Float>.size else {
            close(fd)
            return nil
        }

        let mappedBytes = sampleCount * floatSize
        guard let rawPtr = mmap(nil, mappedBytes, PROT_READ, MAP_SHARED, fd, 0),
              rawPtr != MAP_FAILED else {
            close(fd)
            return nil
        }

        self.fd = fd
        self.mappedPtr = rawPtr
        self.byteLength = mappedBytes
        self.fileURL = url
        let typedPtr = rawPtr.assumingMemoryBound(to: Float.self)
        self.samples = UnsafeBufferPointer(start: typedPtr, count: sampleCount)
        self.mutableSamples = nil
    }

    /// 创建可实时边解边写的共享内存映射 PCM 文件（先清理旧 `.ready` 标记，`ftruncate` 保证未写区域为零静音）
    init?(createAt url: URL, sampleCount: Int, readyMarkerURL: URL? = nil) {
        guard sampleCount >= 2, sampleCount <= Int.max / MemoryLayout<Float>.size else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard MediaDiskSpace.permits(Int64(sampleCount * MemoryLayout<Float>.size),
                                     in: url.deletingLastPathComponent()) else { return nil }

        Self.publicationLock.lock()
        defer { Self.publicationLock.unlock() }
        if let readyMarkerURL, unlink(readyMarkerURL.path) != 0 && errno != ENOENT { return nil }

        let path = url.path
        // A cancelled decoder can still hold the old mapping. Never truncate its inode.
        guard unlink(path) == 0 || errno == ENOENT else { return nil }
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { return nil }

        let floatSize = MemoryLayout<Float>.size
        let mappedBytes = sampleCount * floatSize
        guard ftruncate(fd, off_t(mappedBytes)) == 0 else {
            close(fd)
            try? fm.removeItem(at: url)
            return nil
        }

        guard let rawPtr = mmap(nil, mappedBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              rawPtr != MAP_FAILED else {
            close(fd)
            try? fm.removeItem(at: url)
            return nil
        }

        self.fd = fd
        self.mappedPtr = rawPtr
        self.byteLength = mappedBytes
        self.fileURL = url
        let typedPtr = rawPtr.assumingMemoryBound(to: Float.self)
        self.samples = UnsafeBufferPointer(start: typedPtr, count: sampleCount)
        self.mutableSamples = UnsafeMutableBufferPointer(start: typedPtr, count: sampleCount)
    }

    deinit {
        munmap(mappedPtr, byteLength)
        close(fd)
    }
}

// MARK: - 跨线程共享生命周期上下文（强持有 mapped + 堆分配 SCScrubSharedState，彻底杜绝 UAF 与 Swift Exclusivity 冲突）

final class PCMStreamContext: @unchecked Sendable {
    let mapped: MappedPCMFile
    let shared: UnsafeMutablePointer<SCScrubSharedState>

    init?(mapped: MappedPCMFile, initialValidSamples: Int) {
        guard let ptr = SCScrubSharedStateCreate() else { return nil }
        self.mapped = mapped
        self.shared = ptr
        let clampedValid = max(0, min(mapped.samples.count, initialValidSamples))
        SCAtomicStoreU64(&ptr.pointee.validSampleCount, UInt64(clampedValid))
        SCAtomicStoreU64(&ptr.pointee.mode, ScrubAudioRenderState.modePaused)
        SCAtomicStoreU64(&ptr.pointee.playClipEndSample, Double(mapped.samples.count - 2).bitPattern)
    }

    deinit {
        SCScrubSharedStateDestroy(shared)
    }

    var validSampleCountPtr: UnsafeMutablePointer<SCAtomicU64> {
        SCScrubValidSampleCountPtr(shared)!
    }

    func updateValidSampleCount(_ count: Int) {
        let clamped = max(0, min(mapped.samples.count, count))
        SCAtomicStoreU64(&shared.pointee.validSampleCount, UInt64(clamped))
    }

    var validSampleCount: Int {
        Int(SCAtomicLoadU64(&shared.pointee.validSampleCount))
    }
}

// MARK: - 实时音频线程渲染状态（acquire/release 原子序 + 原速取样 + 交叉淡化）

final class ScrubAudioRenderState: @unchecked Sendable {
    static let modeScrub: UInt64 = 0
    static let modePlay: UInt64 = 1
    static let modePaused: UInt64 = 2

    let context: PCMStreamContext
    let lastSampleIndex: Double

    // 仅实时音频渲染线程访问
    private(set) var pos: Double = 0
    private(set) var vel: Double = 0
    private(set) var gain: Float = 0
    private var lastJumpSeq: UInt64 = 0
    private var lastMode: UInt64 = ScrubAudioRenderState.modePaused
    private var fadeRemaining: Int = 0
    private var fadeFromSample: Float = 0
    private var lastOut: Float = 0
    private var lastScrubGoal: Double = -1
    private var grainGoal: Double = -1
    private var scrubFramesLeft = 0
    private var framesUntilRetarget = 0
    private var previousPosition: Int?

    // 按原速试听一小段，频繁的手势事件只更新下一个落点。
    private let gainRampStep: Float
    private let jumpFadeFrames: Int
    private let grainHop: Int
    private let firstPreviewFrames: Int
    private let dragHoldFrames: Int
    private let leadIn: Double
    private let alignmentTolerance: Double

    init(context: PCMStreamContext, sampleRate: Double) {
        self.context = context
        self.lastSampleIndex = Double(context.mapped.samples.count - 2)
        jumpFadeFrames = max(1, Int(sampleRate * 0.008))
        gainRampStep = 1 / Float(jumpFadeFrames)
        grainHop = Int(sampleRate * 0.048)
        firstPreviewFrames = Int(sampleRate * 0.072)
        dragHoldFrames = Int(sampleRate * 0.042)
        leadIn = sampleRate * 0.030
        alignmentTolerance = sampleRate * 0.010
    }

    var mapped: MappedPCMFile { context.mapped }
    var shared: UnsafeMutablePointer<SCScrubSharedState> { context.shared }

    @inline(__always)
    func render(into out: UnsafeMutablePointer<Float>, frameCount: Int) {
        let pcm = context.mapped.samples
        let pcmCount = pcm.count
        let s = context.shared
        let validCount = min(pcmCount, Int(SCAtomicLoadU64(&s.pointee.validSampleCount)))
        guard validCount >= 2 else {
            for i in 0..<frameCount { out[i] = 0 }
            gain = 0
            lastOut = 0
            return
        }
        let maxIdx = validCount - 2
        let validLast = Double(maxIdx)

        let seq = SCAtomicLoadU64(&s.pointee.jumpSeq)
        if seq != lastJumpSeq {
            lastJumpSeq = seq
            let rawJump = Double(bitPattern: SCAtomicLoadU64(&s.pointee.jumpRequestSample))
            let clampedJump = max(0, min(validLast, rawJump.isFinite ? rawJump : 0))
            fadeFromSample = lastOut
            fadeRemaining = jumpFadeFrames
            pos = clampedJump
            vel = 0
            lastScrubGoal = -1
            scrubFramesLeft = 0
            framesUntilRetarget = 0
            previousPosition = nil
        }

        let currentMode = SCAtomicLoadU64(&s.pointee.mode)
        if currentMode != lastMode {
            // 模式切换时做一次短暂平滑淡化，消除波形相位跳变
            if abs(lastOut) > 0.0005 {
                fadeFromSample = lastOut
                fadeRemaining = jumpFadeFrames
            }
            if currentMode == Self.modePaused {
                vel = 0
            }
            lastScrubGoal = -1
            scrubFramesLeft = 0
            framesUntilRetarget = 0
            previousPosition = nil
            lastMode = currentMode
        }

        let goalRaw = Double(bitPattern: SCAtomicLoadU64(&s.pointee.targetSample))
        let goal = max(0, min(validLast, goalRaw.isFinite ? goalRaw : pos))
        let clipEndRaw = Double(bitPattern: SCAtomicLoadU64(&s.pointee.playClipEndSample))
        let clipEnd = max(0, min(validLast, clipEndRaw.isFinite ? clipEndRaw : validLast))

        if currentMode == Self.modeScrub, goal != lastScrubGoal {
            let starting = lastScrubGoal < 0 || scrubFramesLeft == 0
            scrubFramesLeft = starting ? firstPreviewFrames : dragHoldFrames
            if starting {
                framesUntilRetarget = 0
                grainGoal = -1
            }
            lastScrubGoal = goal
        }

        if pos > validLast { pos = validLast }
        let invFadeLen = 1.0 / Float(jumpFadeFrames)
        let rampStep = gainRampStep

        for i in 0..<frameCount {
            let targetGain: Float
            switch currentMode {
            case Self.modePlay:
                if pos < clipEnd {
                    pos = min(clipEnd, pos + 1.0)
                    vel = 1.0
                    targetGain = 1.0
                } else {
                    vel = 0
                    targetGain = 0
                }
            case Self.modeScrub:
                if scrubFramesLeft > 0 {
                    if framesUntilRetarget == 0, grainGoal != goal {
                        // 每段均向前播放，反拖时仅改变取样位置。接近 1 倍时保持连续。
                        let start = max(0, min(validLast - Double(firstPreviewFrames), goal - leadIn))
                        if gain == 0 || abs(start - pos) > alignmentTolerance {
                            if gain > 0, pos + Double(jumpFadeFrames) < validLast {
                                previousPosition = Int(pos)
                                fadeRemaining = jumpFadeFrames
                            }
                            pos = start
                        }
                        grainGoal = goal
                        framesUntilRetarget = grainHop
                    }
                    if framesUntilRetarget > 0 { framesUntilRetarget -= 1 }
                    scrubFramesLeft -= 1
                    pos = min(validLast, pos + 1)
                    vel = 1
                    targetGain = 1
                } else {
                    vel = 0
                    targetGain = 0
                }
            default:
                vel = 0
                targetGain = 0
            }

            // 严格边界保护：确保 k + 1 < validCount <= pcmCount
            var k = Int(pos)
            if k < 0 { k = 0 }
            if k > maxIdx { k = maxIdx }
            let frac = Float(pos - Double(k))
            let raw = pcm[k] * (1.0 - frac) + pcm[k + 1] * frac

            // 严格限速线性增益斜坡（8ms 满幅渐变，消除任何阶跃爆音）
            if gain < targetGain {
                gain = min(targetGain, gain + rampStep)
            } else if gain > targetGain {
                gain = max(targetGain, gain - rampStep)
            }
            var sample = raw * gain

            if fadeRemaining > 0 {
                let t = Float(jumpFadeFrames - fadeRemaining) * invFadeLen
                // 半余弦交叉淡化（C1 连续，消除起止折角杂音）
                let w = 0.5 - 0.5 * cosf(t * Float.pi)
                var previous = fadeFromSample
                if let index = previousPosition, index < validCount {
                    previous = pcm[index] * gain
                    previousPosition = index + 1
                }
                sample = previous * (1.0 - w) + sample * w
                fadeRemaining -= 1
                if fadeRemaining == 0 { previousPosition = nil }
            }

            if !sample.isFinite { sample = 0 }
            if sample > 0.98 { sample = 0.98 }
            if sample < -0.98 { sample = -0.98 }
            out[i] = sample
            lastOut = sample
        }

        SCAtomicStoreU64(&s.pointee.playheadSample, pos.bitPattern)
        SCAtomicStoreU64(&s.pointee.currentVelocity, vel.bitPattern)
    }
}

// 缓存尚未覆盖拖动位置时，独立解码器仅取当前位置附近的声音。
actor ScrubPreviewReader {
    private let url: URL
    private var decoder: OpaquePointer?
    private var didOpen = false

    init(url: URL) { self.url = url }

    deinit { SCClose(decoder) }

    func read(at seconds: Double) -> AVAudioPCMBuffer? {
        guard !Task.isCancelled, seconds >= 0, seconds * 48_000 < Double(Int64.max - 4096) else { return nil }
        if !didOpen {
            didOpen = true
            decoder = SCOpen(url.path, true, nil)
        }
        let frames = 3456 // 72 ms at 48 kHz
        guard let decoder, !Task.isCancelled,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return nil }
        let start = max(0, Int64(seconds * 48_000) - 1440)
        var stereo = [Int16](repeating: 0, count: frames * 2)
        let decoded = stereo.withUnsafeMutableBytes {
            SCReadAudio(decoder, start, Int32(frames), $0.bindMemory(to: UInt8.self).baseAddress)
        }
        guard decoded, !Task.isCancelled else { return nil }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<frames {
            let edge = min(frame, frames - 1 - frame, 384)
            let scale = (0.5 - 0.5 * cosf(Float.pi * Float(edge) / 384)) / 32768
            channels[0][frame] = Float(stereo[frame * 2]) * scale
            channels[1][frame] = Float(stereo[frame * 2 + 1]) * scale
        }
        return buffer
    }
}

// MARK: - 单一音频主时钟引擎（AVAudioSourceNode + mmap，原速试听与正常播放）

@MainActor
final class ScrubAudioEngine {
    static let sampleRate: Double = 48_000

    private let engine = AVAudioEngine()
    private let previewReader: ScrubPreviewReader?
    private var previewNode: AVAudioPlayerNode?
    private var previewTask: Task<Void, Never>?
    private var pendingPreview: Double?
    private var previewStart: (source: Double, host: TimeInterval, duration: Double)?
    private var sourceNode: AVAudioSourceNode?
    private var renderState: ScrubAudioRenderState?
    private var jumpSequence: UInt64 = 0
    private var isTornDown = false
    private var engineNeedsReconnect = false
    private var interrupted = false
    private var completedThrough: Double?
    #if SPEEDCUT_REVIEW
    var rejectStartForTesting = false
    func stopForTesting() { engine.stop() }
    #endif
    private var cachedOutputLatency: Double = 0

    private var configChangeObserver: NSObjectProtocol?
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    #endif

    private(set) var isReady: Bool = false

    init(sourceURL: URL? = nil) {
        previewReader = sourceURL.map { ScrubPreviewReader(url: $0) }
        refreshCachedLatency()
        setupObservers()
    }

    deinit {
        previewTask?.cancel()
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        #if os(iOS)
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        #endif
    }

    private func setupObservers() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.sourceNode != nil || self.previewNode != nil else { return }
                self.cancelPreview()
                self.engineNeedsReconnect = true
                self.refreshCachedLatency()
                self.ensureRunning()
            }
        }
        #if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeVal = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeVal, let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
                self.setInterrupted(type == .began)
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.refreshCachedLatency()
            }
        }
        #endif
    }

    func setInterrupted(_ value: Bool) {
        guard !isTornDown else { return }
        interrupted = value
        if value {
            cancelPreview()
            if let state = renderState {
                SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePaused)
            }
            isReady = false
        } else {
            engineNeedsReconnect = true
            ensureRunning()
        }
    }

    private func refreshCachedLatency() {
        #if os(iOS)
        let raw = AVAudioSession.sharedInstance().outputLatency
        #else
        let raw = engine.outputNode.presentationLatency
        #endif
        cachedOutputLatency = raw.isFinite ? max(0, min(0.5, raw)) : 0
    }

    /// 绑定后台映射的只读音频缓存。
    @discardableResult
    func load(context: PCMStreamContext) -> Bool {
        guard !isTornDown else { return false }
        stopEngineAndDetachNode()
        renderState = nil
        isReady = false
        completedThrough = Double(context.validSampleCount) / Self.sampleRate
        return attachContext(context) != nil
    }

    /// 立即绑定可实时写入的共享内存映射上下文，解码线程通过同一个 context 更新 validSampleCount
    @discardableResult
    func loadStreaming(context: PCMStreamContext) -> ScrubAudioRenderState? {
        guard !isTornDown else { return nil }
        stopEngineAndDetachNode()
        renderState = nil
        isReady = false
        completedThrough = nil
        return attachContext(context)
    }

    // Only a successful decode certifies silence between audio EOF and the video end.
    // Leave the one-second allocation margin outside the playable range.
    func finishStreaming(_ context: PCMStreamContext, duration: Double) {
        guard !isTornDown, renderState?.context === context, duration.isFinite, duration > 0,
              let frames = Int(exactly: ceil(duration * Self.sampleRate)),
              frames <= context.mapped.samples.count - 2 else { return }
        if context.validSampleCount < frames + 2 { context.updateValidSampleCount(frames + 2) }
        completedThrough = duration
    }

    var isEngineRunning: Bool {
        isReady && engine.isRunning
    }

    var outputLatencySeconds: Double {
        cachedOutputLatency
    }

    var hasAudibleSamples: Bool {
        guard isReady, engine.isRunning, let state = renderState else { return false }
        return state.context.validSampleCount >= 2400
    }

    /// 判断 `seconds` 位置是否已被流式解码覆盖且音频引擎正在运行（留 0.1s 安全余量，保证切换无静音断档）
    func hasSamples(at seconds: Double) -> Bool {
        guard isReady, engine.isRunning, let state = renderState, seconds.isFinite else { return false }
        let valid = state.context.validSampleCount
        guard valid >= 2400 else { return false }
        if let completedThrough { return seconds >= 0 && seconds <= completedThrough }
        return seconds >= 0 && (seconds + 0.1) * Self.sampleRate < Double(valid)
    }

    @discardableResult
    private func attachContext(_ context: PCMStreamContext) -> ScrubAudioRenderState? {
        let state = ScrubAudioRenderState(context: context, sampleRate: Self.sampleRate)
        renderState = state

        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
            renderState = nil
            return nil
        }

        let node = AVAudioSourceNode(format: format) { [state] isSilence, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard !abl.isEmpty, let mData = abl[0].mData else { return noErr }
            let out = mData.assumingMemoryBound(to: Float.self)
            state.render(into: out, frameCount: Int(frameCount))
            isSilence.pointee = false
            if abl.count > 1 {
                let count = Int(frameCount)
                for ch in 1..<abl.count {
                    if let chData = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                        chData.update(from: out, count: count)
                    }
                }
            }
            return noErr
        }

        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        attachPreviewIfNeeded()
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.mainMixerNode.outputVolume = 1.0
        engineNeedsReconnect = false

        if startAudioSessionAndEngine() {
            refreshCachedLatency()
            isReady = true
            return state
        } else {
            // Keep the context and stopped graph available for an explicit retry.
            isReady = false
            return nil
        }
    }

    /// 当前音频播放头位置（秒）
    var playheadSeconds: Double {
        guard let state = renderState else { return 0 }
        let sample = Double(bitPattern: SCAtomicLoadU64(&state.shared.pointee.playheadSample))
        return max(0, sample.isFinite ? sample / Self.sampleRate : 0)
    }

    /// 补偿系统音频输出延迟后的画面目标时间（秒），零 XPC 阻塞（读缓存值）
    var videoTimeSeconds: Double {
        guard let state = renderState else { return 0 }
        let sample = Double(bitPattern: SCAtomicLoadU64(&state.shared.pointee.playheadSample))
        let vel = Double(bitPattern: SCAtomicLoadU64(&state.shared.pointee.currentVelocity))
        let baseSec = sample.isFinite ? sample / Self.sampleRate : 0
        let compensated = baseSec - (vel.isFinite ? vel : 0) * cachedOutputLatency
        return max(0, compensated)
    }

    /// 拖动时只使用正在输出的试听段，避免把上次暂停的位置当成音频时钟。
    var scrubTimeSeconds: Double? {
        if let previewStart {
            let elapsed = CACurrentMediaTime() - previewStart.host - cachedOutputLatency
            guard elapsed >= 0, elapsed < previewStart.duration else { return nil }
            return previewStart.source + elapsed
        }
        guard let state = renderState,
              SCAtomicLoadU64(&state.shared.pointee.mode) == ScrubAudioRenderState.modeScrub,
              SCAtomicLoadU64(&state.shared.pointee.currentVelocity) != 0 else { return nil }
        return videoTimeSeconds
    }

    func setScrubTarget(seconds: Double) {
        guard !isTornDown, seconds.isFinite else { return }
        guard !interrupted else { return }
        if isReady { ensureRunning() }
        guard hasSamples(at: seconds), let state = renderState else {
            if let state = renderState {
                SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePaused)
            }
            requestPreview(at: seconds)
            return
        }
        cancelPreview()
        let sample = max(0, min(state.lastSampleIndex, seconds * Self.sampleRate))
        SCAtomicStoreU64(&state.shared.pointee.targetSample, sample.bitPattern)
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modeScrub)
    }

    private func attachPreviewIfNeeded() {
        guard previewReader != nil, previewNode == nil, !engine.isRunning,
              let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2) else { return }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        previewNode = node
    }

    // 一次只解码一段。等待输出期间合并拖动事件，避免快滑结束后仍播放旧位置。
    private func requestPreview(at seconds: Double) {
        guard let previewReader else { return }
        pendingPreview = seconds
        guard previewTask == nil else { return }
        previewTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.previewTask = nil } }
            while let target = self?.pendingPreview, !Task.isCancelled {
                self?.pendingPreview = nil
                guard let buffer = await previewReader.read(at: target),
                      !Task.isCancelled, let self, !self.isTornDown else { return }
                guard !self.interrupted else { return }
                // Uncached audition can precede the first PCM context.
                self.attachPreviewIfNeeded()
                guard let node = self.previewNode, node.engine === self.engine,
                      !self.engine.outputConnectionPoints(for: node, outputBus: 0).isEmpty,
                      self.engine.isRunning || self.startAudioSessionAndEngine() else { return }
                if !node.isPlaying { node.play() }
                self.previewStart = (max(0, target - 0.030), CACurrentMediaTime(),
                                     Double(buffer.frameLength) / buffer.format.sampleRate)
                await node.scheduleBuffer(buffer, completionCallbackType: .dataRendered)
            }
        }
    }

    private func cancelPreview() {
        if previewNode?.isPlaying == true { previewNode?.stop() }
        previewStart = nil
        pendingPreview = nil
        previewTask?.cancel()
        previewTask = nil
    }

    func jumpTo(seconds: Double) {
        guard let state = renderState, seconds.isFinite else { return }
        let sample = max(0, min(state.lastSampleIndex, seconds * Self.sampleRate))
        let bits = sample.bitPattern
        SCAtomicStoreU64(&state.shared.pointee.targetSample, bits)
        SCAtomicStoreU64(&state.shared.pointee.jumpRequestSample, bits)
        SCAtomicStoreU64(&state.shared.pointee.playheadSample, bits)
        SCAtomicStoreU64(&state.shared.pointee.currentVelocity, Double(0).bitPattern)
        jumpSequence &+= 1
        // 最后用 release 发布 jumpSeq，与渲染线程 acquire 读取配对，确保 jumpRequestSample 已可见
        SCAtomicStoreU64(&state.shared.pointee.jumpSeq, jumpSequence)
    }

    func startPlayback(from seconds: Double, clipEnd: Double) {
        guard let state = renderState, seconds.isFinite, clipEnd.isFinite else { return }
        ensureRunning()
        guard isReady else { return }
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.shared.pointee.playClipEndSample, endSample.bitPattern)
        jumpTo(seconds: seconds)
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePlay)
    }

    func updatePlaybackClipEnd(_ clipEnd: Double) {
        guard let state = renderState, clipEnd.isFinite else { return }
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.shared.pointee.playClipEndSample, endSample.bitPattern)
    }

    func jumpPlayback(to seconds: Double, clipEnd: Double) {
        guard let state = renderState, isReady, seconds.isFinite, clipEnd.isFinite else { return }
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.shared.pointee.playClipEndSample, endSample.bitPattern)
        jumpTo(seconds: seconds)
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePlay)
    }

    func pause() {
        cancelPreview()
        guard let state = renderState else { return }
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePaused)
    }

    func stop() {
        pause()
    }

    func scheduleStop(delay: TimeInterval = 0) {
        _ = delay
        pause()
    }

    func teardown() {
        isTornDown = true
        isReady = false
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        #if os(iOS)
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            routeChangeObserver = nil
        }
        #endif
        stopEngineAndDetachNode()
        renderState = nil
    }

    // A suspended app may miss .ended. Only an explicit gesture or a foreground
    // transition can retry activation. Never retry from the per-frame path.
    func recoverAudio(foreground: Bool = false) {
        guard !isTornDown else { return }
        if !interrupted {
            if !foreground { ensureRunning() }
            return
        }
        #if os(iOS)
        if foreground && AVAudioSession.sharedInstance().isOtherAudioPlaying { return }
        #endif
        engineNeedsReconnect = true
        if sourceNode != nil {
            ensureRunning(recovering: true)
            if isReady { interrupted = false }
        } else if startAudioSessionAndEngine(recovering: true) {
            interrupted = false
        }
    }

    func ensureRunning(recovering: Bool = false) {
        guard !isTornDown, !interrupted || recovering, let node = sourceNode else { return }
        if engineNeedsReconnect {
            cancelPreview()
            if engine.isRunning { engine.stop() }
            detachPreview()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
                isReady = false
                return
            }
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            attachPreviewIfNeeded()
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
            engine.mainMixerNode.outputVolume = 1.0
            engineNeedsReconnect = false
        }
        if !isReady || !engine.isRunning {
            isReady = startAudioSessionAndEngine(recovering: recovering)
            if isReady { refreshCachedLatency() }
        }
    }

    private func startAudioSessionAndEngine(recovering: Bool = false) -> Bool {
        guard !interrupted || recovering else { return false }
        #if SPEEDCUT_REVIEW
        if rejectStartForTesting { return false }
        #endif
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default)
            }
            try? session.setPreferredIOBufferDuration(0.010)
            try session.setActive(true)
            #endif
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            return true
        } catch {
            return false
        }
    }

    private func detachPreview() {
        cancelPreview()
        if let previewNode {
            engine.detach(previewNode)
            self.previewNode = nil
        }
    }

    private func stopEngineAndDetachNode() {
        cancelPreview()
        if let state = renderState {
            SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePaused)
        }
        if engine.isRunning {
            engine.stop()
        }
        detachPreview()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
    }
}

// MARK: - 单在途视频寻帧追赶器（上一次 seek 完成后才发下一次，绝不并发堆叠）

@MainActor
final class SeekChaser {
    private weak var player: AVPlayer?
    private var wantedTime: CMTime = .invalid
    private var tolerance: CMTime = .zero
    private var busy: Bool = false
    var isSeeking: Bool { busy }
    private var generation: UInt64 = 0
    #if os(macOS)
    let reversePreview = ReverseScrubPreview()
    private var lastSeekDuration = 0.0
    #else
    let mobilePreview = MobileScrubPreview()
    #endif

    func attach(player: AVPlayer) {
        self.player = player
    }

    func show(_ seconds: Double, scrubbingIn clip: ClipSegment? = nil) {
        guard seconds.isFinite, player != nil else { return }
        #if os(macOS)
        if let clip, let asset = player?.currentItem?.asset {
            if reversePreview.show(seconds, in: clip, asset: asset, seekDuration: lastSeekDuration) {
                wantedTime = .invalid
                return
            }
            let margin = max(0, min(seconds - clip.srcStart, clip.srcEnd - seconds))
            tolerance = CMTime(seconds: min(margin, reversePreview.seekTolerance), preferredTimescale: 48_000)
        } else {
            // A release or playback start supersedes any unfinished scrub.
            if busy && reversePreview.isScrubbing {
                cancelSeek()
            }
            reversePreview.reset()
            lastSeekDuration = 0
            tolerance = .zero
        }
        #else
        if let clip, let asset = player?.currentItem?.asset {
            if !mobilePreview.isScrubbing && busy {
                // 新手势优先于上一次松手后的精确定位。
                cancelSeek()
            }
            mobilePreview.show(seconds, in: clip, asset: asset) { [weak self] time in
                self?.tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
                self?.seek(to: time)
            }
            return
        }
        mobilePreview.endScrub(at: seconds)
        if busy && tolerance != .zero {
            cancelSeek()
        }
        tolerance = .zero
        #endif
        seek(to: seconds)
    }

    private func seek(to seconds: Double) {
        wantedTime = CMTime(seconds: max(0, seconds), preferredTimescale: 48_000)
        if !busy {
            issueSeek()
        }
    }

    func reset() {
        #if os(macOS)
        reversePreview.reset()
        reversePreview.layer.contents = nil
        lastSeekDuration = 0
        #else
        mobilePreview.reset()
        #endif
        cancelSeek()
    }

    private func cancelSeek() {
        generation &+= 1
        wantedTime = .invalid
        busy = false
        player?.currentItem?.cancelPendingSeeks()
    }

    private func issueSeek() {
        guard let player, wantedTime.isValid else {
            busy = false
            return
        }
        busy = true
        let target = wantedTime
        let allowed = tolerance
        generation &+= 1
        let gen = generation
        #if os(macOS)
        let started = CACurrentMediaTime()
        #endif

        player.seek(to: target, toleranceBefore: allowed, toleranceAfter: allowed) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                #if os(macOS)
                self.lastSeekDuration = CACurrentMediaTime() - started
                if self.wantedTime.isValid {
                    self.reversePreview.layer.contents = nil
                    if finished, self.wantedTime == target, self.lastSeekDuration > 0.028,
                       let player = self.player, player.rate == 0, let asset = player.currentItem?.asset {
                        self.reversePreview.prepare(at: target.seconds, asset: asset)
                    }
                }
                #else
                if self.wantedTime == target, !self.mobilePreview.isScrubbing {
                    self.mobilePreview.endScrub()
                    self.mobilePreview.clearDisplay()
                    if finished, let player = self.player, player.rate == 0, let asset = player.currentItem?.asset {
                        self.mobilePreview.prepare(at: target.seconds, asset: asset)
                    }
                }
                #endif
                if self.wantedTime.isValid && (self.wantedTime != target || self.tolerance != allowed) {
                    self.issueSeek()
                } else {
                    self.busy = false
                }
            }
        }
    }
}
