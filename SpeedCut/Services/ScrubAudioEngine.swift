import AVFoundation
import Darwin
import Foundation

// MARK: - mmap 只读 / 流式可写 Float32 PCM 文件映射（10 分钟单声道 48kHz ≈ 115MB 虚拟映射，极低常驻内存）

final class MappedPCMFile: @unchecked Sendable {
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
        guard sampleCount >= 2 else {
            close(fd)
            return nil
        }

        let mappedBytes = sampleCount * floatSize
        guard let rawPtr = mmap(nil, mappedBytes, PROT_READ, MAP_SHARED, fd, 0),
              rawPtr != MAP_FAILED else {
            close(fd)
            return nil
        }

        // 提示内核预读，减少首次搓轨缺页中断
        _ = madvise(rawPtr, mappedBytes, MADV_WILLNEED)

        self.fd = fd
        self.mappedPtr = rawPtr
        self.byteLength = mappedBytes
        self.fileURL = url
        let typedPtr = rawPtr.assumingMemoryBound(to: Float.self)
        self.samples = UnsafeBufferPointer(start: typedPtr, count: sampleCount)
        self.mutableSamples = nil
    }

    /// 创建可实时边解边写的共享内存映射 PCM 文件（`ftruncate` 保证未写区域为零静音）
    init?(createAt url: URL, sampleCount: Int) {
        guard sampleCount >= 2 else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let path = url.path
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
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

// MARK: - 实时音频线程共享无锁状态（C11 relaxed atomics，兼容 iOS 17 / macOS 14）

final class ScrubAudioRenderState: @unchecked Sendable {
    static let modeScrub: UInt64 = 0
    static let modePlay: UInt64 = 1
    static let modePaused: UInt64 = 2

    let mapped: MappedPCMFile
    let sampleRate: Double
    let lastSampleIndex: Double

    // 原子跨线程字段（主线程/解码线程写，音频线程读，或音频线程写/主线程读）
    var targetSample = SCAtomicU64(bits: 0)
    var playheadSample = SCAtomicU64(bits: 0)
    var mode = SCAtomicU64(bits: ScrubAudioRenderState.modePaused)
    var playClipEndSample = SCAtomicU64(bits: 0)
    var jumpRequestSample = SCAtomicU64(bits: 0)
    var jumpSeq = SCAtomicU64(bits: 0)
    var currentVelocity = SCAtomicU64(bits: 0)
    /// 已解码就绪的有效样本数量（完成文件等于 total，流式文件随解码进度实时增长）
    /// 堆分配指针避免 Swift 并发读写结构字段的 exclusivity 冲突，由 deinit 释放
    let validSampleCountPtr: UnsafeMutablePointer<SCAtomicU64>

    // 仅实时音频渲染线程访问
    var pos: Double = 0
    var vel: Double = 0
    var gain: Float = 0
    var lastJumpSeq: UInt64 = 0
    var fadeRemaining: Int = 0
    var fadeFromSample: Float = 0
    var lastOut: Float = 0

    // 3ms @ 48kHz = 144 样本交叉淡化，消除大幅跳转咔哒声
    let jumpFadeFrames: Int = 144

    init(mapped: MappedPCMFile, sampleRate: Double, initialValidSamples: Int) {
        self.mapped = mapped
        self.sampleRate = sampleRate
        self.lastSampleIndex = Double(mapped.samples.count - 2)
        self.validSampleCountPtr = .allocate(capacity: 1)
        self.validSampleCountPtr.initialize(to: SCAtomicU64(bits: 0))
        let clampedValid = max(0, min(mapped.samples.count, initialValidSamples))
        SCAtomicStoreU64(self.validSampleCountPtr, UInt64(clampedValid))
        SCAtomicStoreU64(&playClipEndSample, Double(mapped.samples.count - 2).bitPattern)
    }

    deinit {
        validSampleCountPtr.deinitialize(count: 1)
        validSampleCountPtr.deallocate()
    }

    @inline(__always)
    func render(into out: UnsafeMutablePointer<Float>, frameCount: Int) {
        let pcm = mapped.samples
        let pcmCount = pcm.count
        let validCount = min(pcmCount, Int(SCAtomicLoadU64(validSampleCountPtr)))
        guard validCount >= 2 else {
            for i in 0..<frameCount { out[i] = 0 }
            return
        }
        let maxIdx = validCount - 2
        let validLast = Double(maxIdx)
        let last = lastSampleIndex

        let seq = SCAtomicLoadU64(&jumpSeq)
        if seq != lastJumpSeq {
            lastJumpSeq = seq
            let rawJump = Double(bitPattern: SCAtomicLoadU64(&jumpRequestSample))
            let clampedJump = max(0, min(validLast, rawJump.isFinite ? rawJump : 0))
            fadeFromSample = lastOut
            fadeRemaining = jumpFadeFrames
            pos = clampedJump
            vel = 0
        }

        let currentMode = SCAtomicLoadU64(&mode)
        let goalRaw = Double(bitPattern: SCAtomicLoadU64(&targetSample))
        let goal = max(0, min(validLast, goalRaw.isFinite ? goalRaw : pos))
        let clipEndRaw = Double(bitPattern: SCAtomicLoadU64(&playClipEndSample))
        let clipEnd = max(0, min(validLast, clipEndRaw.isFinite ? clipEndRaw : validLast))

        // 搓轨模式下若差距 > 0.5s（快速甩动或点击跳转），直接跳过去并做 3ms 淡化防爆音
        if currentMode == Self.modeScrub && abs(goal - pos) > (sampleRate * 0.5) {
            fadeFromSample = lastOut
            fadeRemaining = jumpFadeFrames
            pos = goal
            vel = 0
        }

        if pos > validLast { pos = validLast }
        let invFadeLen = 1.0 / Float(jumpFadeFrames)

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
                // 约 30ms 追赶目标位置（48_000 * 0.03 = 1440），速度平滑至 ±8x，支持倒放与变速搓带
                let want = max(-8.0, min(8.0, (goal - pos) / 1440.0))
                vel += (want - vel) * 0.005
                pos = max(0, min(validLast, pos + vel))
                targetGain = Float(min(abs(vel) * 10.0, 1.0))
            default:
                vel = 0
                targetGain = 0
            }

            // 严格边界保护：确保 k + 1 < validCount <= pcmCount
            var k = Int(pos)
            if k < 0 { k = 0 }
            if k > maxIdx { k = maxIdx }
            let f = Float(pos - Double(k))
            let raw = pcm[k] * (1.0 - f) + pcm[k + 1] * f

            // 平滑增益（约 1~2ms 收敛至目标响度，避免启停爆音）
            gain += (targetGain - gain) * 0.02
            var sample = raw * gain

            if fadeRemaining > 0 {
                let progress = Float(jumpFadeFrames - fadeRemaining) * invFadeLen
                sample = fadeFromSample * (1.0 - progress) + sample * progress
                fadeRemaining -= 1
            }

            if !sample.isFinite { sample = 0 }
            if sample > 0.99 { sample = 0.99 }
            if sample < -0.99 { sample = -0.99 }
            out[i] = sample
            lastOut = sample
        }

        _ = last
        SCAtomicStoreU64(&playheadSample, pos.bitPattern)
        SCAtomicStoreU64(&currentVelocity, vel.bitPattern)
    }
}

// MARK: - 单一音频主时钟引擎（AVAudioSourceNode + mmap，同时负责变速/倒放搓轨与 1x 正常播放）

@MainActor
final class ScrubAudioEngine {
    static let sampleRate: Double = 48_000

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var renderState: ScrubAudioRenderState?
    private var jumpSequence: UInt64 = 0
    private var isTornDown = false
    private var engineNeedsReconnect = false

    private var configChangeObserver: NSObjectProtocol?
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif

    private(set) var isReady: Bool = false

    init() {
        setupObservers()
    }

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        #if os(iOS)
        if let obs = interruptionObserver {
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
                guard let self, !self.isTornDown, self.isReady else { return }
                self.engineNeedsReconnect = true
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
                guard let self, !self.isTornDown, self.isReady else { return }
                if typeVal == AVAudioSession.InterruptionType.ended.rawValue {
                    self.engineNeedsReconnect = true
                    self.ensureRunning()
                }
            }
        }
        #endif
    }

    func load(pcmURL: URL?) {
        guard !isTornDown else { return }
        stopEngineAndDetachNode()
        renderState = nil
        isReady = false

        guard let pcmURL, let mapped = MappedPCMFile(url: pcmURL) else { return }
        attachMapped(mapped, initialValidSamples: mapped.samples.count)
    }

    /// 立即绑定可实时写入的共享内存映射 PCM 文件，解码线程每写入一段即更新 `validSampleCount`
    @discardableResult
    func loadStreaming(mapped: MappedPCMFile) -> ScrubAudioRenderState? {
        guard !isTornDown else { return nil }
        stopEngineAndDetachNode()
        renderState = nil
        isReady = false
        return attachMapped(mapped, initialValidSamples: 0)
    }

    func updateValidSampleCount(_ count: Int) {
        guard let state = renderState else { return }
        let clamped = max(0, min(state.mapped.samples.count, count))
        SCAtomicStoreU64(state.validSampleCountPtr, UInt64(clamped))
    }

    var hasAudibleSamples: Bool {
        guard isReady, let state = renderState else { return false }
        return Int(SCAtomicLoadU64(state.validSampleCountPtr)) >= 2400
    }

    /// 判断 `seconds` 位置是否已被流式解码覆盖（留 0.1s 安全余量，保证切换无静音断档）
    func hasSamples(at seconds: Double) -> Bool {
        guard isReady, let state = renderState, seconds.isFinite else { return false }
        let valid = Int(SCAtomicLoadU64(state.validSampleCountPtr))
        guard valid >= 2400 else { return false }
        let needed = max(0, Int((seconds + 0.1) * Self.sampleRate))
        return needed < valid || valid >= state.mapped.samples.count - 4800
    }

    @discardableResult
    private func attachMapped(_ mapped: MappedPCMFile, initialValidSamples: Int) -> ScrubAudioRenderState? {
        let state = ScrubAudioRenderState(
            mapped: mapped,
            sampleRate: Self.sampleRate,
            initialValidSamples: initialValidSamples
        )
        renderState = state

        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
            renderState = nil
            return nil
        }

        let node = AVAudioSourceNode(format: format) { [state] _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard !abl.isEmpty, let mData = abl[0].mData else { return noErr }
            let out = mData.assumingMemoryBound(to: Float.self)
            state.render(into: out, frameCount: Int(frameCount))
            // 若输出有多声道，复制单声道到其余通道确保左右耳均衡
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
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.mainMixerNode.outputVolume = 1.0
        engineNeedsReconnect = false

        if startAudioSessionAndEngine() {
            isReady = true
            return state
        } else {
            stopEngineAndDetachNode()
            renderState = nil
            isReady = false
            return nil
        }
    }

    /// 当前音频播放头位置（秒）
    var playheadSeconds: Double {
        guard let state = renderState else { return 0 }
        let sample = Double(bitPattern: SCAtomicLoadU64(&state.playheadSample))
        return max(0, sample.isFinite ? sample / Self.sampleRate : 0)
    }

    /// 补偿系统音频输出延迟后的画面目标时间（秒），蓝牙耳机上音画依然对齐
    var videoTimeSeconds: Double {
        guard let state = renderState else { return 0 }
        let sample = Double(bitPattern: SCAtomicLoadU64(&state.playheadSample))
        let vel = Double(bitPattern: SCAtomicLoadU64(&state.currentVelocity))
        let baseSec = sample.isFinite ? sample / Self.sampleRate : 0
        #if os(iOS)
        let latency = AVAudioSession.sharedInstance().outputLatency
        #else
        let latency = max(0, engine.outputNode.presentationLatency)
        #endif
        let compensated = baseSec - (vel.isFinite ? vel : 0) * max(0, min(0.5, latency))
        return max(0, compensated)
    }

    /// 当前是否在追赶搓轨目标（用于保持显示刷新直到停稳）
    var isScrubSettling: Bool {
        guard let state = renderState else { return false }
        let m = SCAtomicLoadU64(&state.mode)
        guard m == ScrubAudioRenderState.modeScrub else { return false }
        let target = Double(bitPattern: SCAtomicLoadU64(&state.targetSample))
        let head = Double(bitPattern: SCAtomicLoadU64(&state.playheadSample))
        return abs(target - head) > 96.0 // > 2ms
    }

    func setScrubTarget(seconds: Double) {
        guard let state = renderState, isReady, seconds.isFinite else { return }
        ensureRunning()
        let sample = max(0, min(state.lastSampleIndex, seconds * Self.sampleRate))
        SCAtomicStoreU64(&state.targetSample, sample.bitPattern)
        SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modeScrub)
    }

    func jumpTo(seconds: Double) {
        guard let state = renderState, seconds.isFinite else { return }
        let sample = max(0, min(state.lastSampleIndex, seconds * Self.sampleRate))
        let bits = sample.bitPattern
        SCAtomicStoreU64(&state.targetSample, bits)
        SCAtomicStoreU64(&state.jumpRequestSample, bits)
        // 同步更新 playheadSample，避免音频线程下一帧渲染前的主线程 tick 读到旧时间而误判片段结束/跳段
        SCAtomicStoreU64(&state.playheadSample, bits)
        SCAtomicStoreU64(&state.currentVelocity, Double(0).bitPattern)
        jumpSequence &+= 1
        SCAtomicStoreU64(&state.jumpSeq, jumpSequence)
    }

    /// 离散微调（±0.1s）时播放一小段 70ms 音频预览后自然停稳静音
    func playSingleGrain(at seconds: Double) {
        guard let state = renderState, isReady, seconds.isFinite else { return }
        ensureRunning()
        let startSec = max(0, seconds - 0.03)
        let endSec = min(state.lastSampleIndex / Self.sampleRate, seconds + 0.04)
        jumpTo(seconds: startSec)
        SCAtomicStoreU64(&state.targetSample, (endSec * Self.sampleRate).bitPattern)
        SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modeScrub)
    }

    func startPlayback(from seconds: Double, clipEnd: Double) {
        guard let state = renderState, isReady, seconds.isFinite, clipEnd.isFinite else { return }
        ensureRunning()
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.playClipEndSample, endSample.bitPattern)
        jumpTo(seconds: seconds)
        SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modePlay)
    }

    func updatePlaybackClipEnd(_ clipEnd: Double) {
        guard let state = renderState, clipEnd.isFinite else { return }
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.playClipEndSample, endSample.bitPattern)
    }

    func jumpPlayback(to seconds: Double, clipEnd: Double) {
        guard let state = renderState, isReady, seconds.isFinite, clipEnd.isFinite else { return }
        let endSample = max(0, min(state.lastSampleIndex, clipEnd * Self.sampleRate))
        SCAtomicStoreU64(&state.playClipEndSample, endSample.bitPattern)
        jumpTo(seconds: seconds)
        SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modePlay)
    }

    func pause() {
        guard let state = renderState else { return }
        SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modePaused)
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
        #endif
        // 严格顺序：先停音频引擎并摘除 sourceNode，确保音频线程不再访问 MappedPCMFile 后才释放内存映射
        stopEngineAndDetachNode()
        renderState = nil
    }

    private func ensureRunning() {
        guard !isTornDown, isReady, let node = sourceNode else { return }
        if engineNeedsReconnect {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
                return
            }
            if engine.isRunning {
                engine.stop()
            }
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
            engine.mainMixerNode.outputVolume = 1.0
            engineNeedsReconnect = false
        }
        if !engine.isRunning {
            _ = startAudioSessionAndEngine()
        }
    }

    private func startAudioSessionAndEngine() -> Bool {
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback {
                try? session.setCategory(.playback, mode: .default)
            }
            try? session.setPreferredIOBufferDuration(0.005)
            try? session.setActive(true)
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

    private func stopEngineAndDetachNode() {
        if let state = renderState {
            SCAtomicStoreU64(&state.mode, ScrubAudioRenderState.modePaused)
        }
        if engine.isRunning {
            engine.stop()
        }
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
    /// 720p 全关键帧代理就绪后开启 `.zero` 精确寻帧（每帧都是 I 帧，2~4ms 直出）
    var useExactTolerance: Bool = false

    private var wantedTime: CMTime = .invalid
    private var wantedExact: Bool = false
    private var busy: Bool = false
    private var generation: UInt64 = 0

    func attach(player: AVPlayer) {
        self.player = player
    }

    func show(_ seconds: Double, exact: Bool = false) {
        guard seconds.isFinite, player != nil else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 48_000)
        if wantedTime.isValid,
           abs(wantedTime.seconds - target.seconds) < 0.002,
           wantedExact == exact {
            return
        }
        wantedTime = target
        wantedExact = exact
        if !busy {
            issueSeek()
        }
    }

    func reset() {
        generation &+= 1
        wantedTime = .invalid
        wantedExact = false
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
        let exactNow = wantedExact || useExactTolerance
        let tolBefore: CMTime = exactNow ? .zero : CMTime(seconds: 0.35, preferredTimescale: 600)
        let tolAfter: CMTime = exactNow ? .zero : CMTime(seconds: 0.35, preferredTimescale: 600)
        generation &+= 1
        let gen = generation

        player.seek(to: target, toleranceBefore: tolBefore, toleranceAfter: tolAfter) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                let stillNeedsMore = self.wantedTime.isValid && abs(self.wantedTime.seconds - target.seconds) >= 0.004
                let needsUpgradeToExact = self.wantedExact && !exactNow
                if stillNeedsMore || needsUpgradeToExact {
                    self.issueSeek()
                } else {
                    self.busy = false
                }
            }
        }
    }
}
