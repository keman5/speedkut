import AVFoundation
import Foundation

/// 双端（iOS & macOS）无爆音实时搓轨音频引擎：
/// - 基于 AVAudioEngine + AVAudioPlayerNode 播放加窗（Raised-Cosine 8ms 淡入 / 12ms 淡出）PCM 微颗粒
/// - 后台独立串行队列维护 1.8s 滑动 PCM 窗口缓存（前瞻 1.5s / 回看 0.3s），精细搓轨 0ms 零磁盘 I/O
/// - 彻底规避 AVPlayer.seek() 硬切音频缓冲造成的爆破音与 60~120Hz 反复 stop 导致的无声问题
@MainActor
final class ScrubAudioEngine {
    private static let targetSampleRate: Double = 44_100
    private static let scrubGrainDuration: Double = 0.058
    private static let stepGrainDuration: Double = 0.075
    private static let fadeInDuration: Double = 0.006
    private static let fadeOutDuration: Double = 0.010
    private static let minGrainInterval: CFAbsoluteTime = 0.042
    private static let minPositionDelta: Double = 0.012
    private static let maxQueuedBuffers: Int = 2
    /// 若已排队缓冲超过该时长仍未收到回调（音频路由抖动或图暂停），自动解锁计数防止永久无声
    private static let bufferStallTimeout: CFAbsoluteTime = 0.20
    /// 解码返回时若播放头已远离该时间点，丢弃过期颗粒直接追赶最新画面
    private static let staleGrainThresholdSec: Double = 0.35

    private let asset: AVAsset
    private let sourceURL: URL?
    private let decodedInfo: SCMediaInfo?
    private let format = AVAudioFormat(standardFormatWithSampleRate: targetSampleRate, channels: 2)!
    private let outputController = AudioOutputController()
    private var reader: PCMGrainReader?

    private var hasAudioTrack = false
    private var isStopped = false

    private var generation: UInt64 = 0
    private var stopGeneration: UInt64 = 0
    private var pendingBufferCount = 0
    private var isDecoding = false
    private var pendingDecodeSec: Double?
    private var lastEmitWallTime: CFAbsoluteTime = 0
    private var lastScheduledSec: Double = -1

    init(asset: AVAsset, sourceURL: URL? = nil, decodedInfo: SCMediaInfo? = nil) {
        self.asset = asset
        self.sourceURL = sourceURL
        self.decodedInfo = decodedInfo
        outputController.setConfigChangeHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopGeneration &+= 1
                self.pendingBufferCount = 0
            }
        }
    }

    /// 异步预加载音轨与时长，初始化后台 PCM 滑动窗口解码器
    func prepare() async {
        if let decodedInfo, let sourceURL {
            guard !isStopped, decodedInfo.hasAudio, decodedInfo.duration > 0.05 else { return }
            reader = PCMGrainReader(
                decodedURL: sourceURL,
                duration: decodedInfo.duration,
                targetSampleRate: Self.targetSampleRate
            )
            hasAudioTrack = true
            return
        }

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !isStopped, let track = audioTracks.first else { return }
        let durCM = (try? await asset.load(.duration)) ?? .zero
        let dur = durCM.seconds.isFinite ? max(0, durCM.seconds) : 0
        guard !isStopped, dur > 0.05 else { return }

        reader = PCMGrainReader(
            asset: asset,
            audioTrack: track,
            duration: dur,
            targetSampleRate: Self.targetSampleRate
        )
        hasAudioTrack = true
    }

    /// 在搓轨或惯性滑行时跟随播放头位置播放平滑加窗音频颗粒
    func scrub(to srcSec: Double) {
        guard !isStopped, hasAudioTrack, srcSec.isFinite else { return }
        let targetSec = max(0, srcSec)
        let now = CFAbsoluteTimeGetCurrent()

        // 看门狗：避免某些音频路由切换/中断场景下 .dataPlayedBack 未回调导致 pendingBufferCount 永久卡死无声
        if pendingBufferCount >= Self.maxQueuedBuffers && (now - lastEmitWallTime) > Self.bufferStallTimeout {
            pendingBufferCount = 0
        }

        if abs(targetSec - lastScheduledSec) < Self.minPositionDelta {
            return
        }
        if (now - lastEmitWallTime) < Self.minGrainInterval {
            pendingDecodeSec = targetSec
            return
        }
        if pendingBufferCount >= Self.maxQueuedBuffers {
            pendingDecodeSec = targetSec
            return
        }

        requestGrain(at: targetSec, duration: Self.scrubGrainDuration, bypassThrottle: false)
    }

    /// 离散微调（±0.1s 步进）时播放单个 75ms 加窗音频颗粒
    func playSingleGrain(at srcSec: Double) {
        guard !isStopped, hasAudioTrack, srcSec.isFinite else { return }
        let targetSec = max(0, srcSec)
        requestGrain(at: targetSec, duration: Self.stepGrainDuration, bypassThrottle: true)
    }

    /// 松手 / 惯性结束：停止追加新颗粒，让当前播放中的微颗粒自然完成 12ms 余弦淡出（零爆音）
    func scheduleStop(delay: TimeInterval = 0.08) {
        _ = delay
        generation &+= 1
        pendingDecodeSec = nil
        lastScheduledSec = -1
    }

    /// 立即停止（起播正常 AVPlayer 视频或显式暂停时调用，避免双路音频叠加）
    /// 异步派发到 .default QoS 串行队列执行 playerNode.stop()，避免主线程（User-interactive）等待 AVFAudio 内部锁引发优先级反转
    func stop() {
        generation &+= 1
        stopGeneration &+= 1
        pendingDecodeSec = nil
        lastScheduledSec = -1
        pendingBufferCount = 0
        outputController.stopPlayback()
    }

    func teardown() {
        isStopped = true
        generation &+= 1
        stopGeneration &+= 1
        pendingDecodeSec = nil
        lastScheduledSec = -1
        pendingBufferCount = 0
        outputController.teardown()
        reader?.clearCache()
        reader = nil
    }

    // MARK: - 内部调度

    private func requestGrain(at sec: Double, duration: Double, bypassThrottle: Bool) {
        guard let reader else { return }
        if isDecoding {
            pendingDecodeSec = sec
            return
        }

        isDecoding = true
        let reqGen = generation
        lastEmitWallTime = CFAbsoluteTimeGetCurrent()
        lastScheduledSec = sec

        let grainFormat = format
        let fadeInSec = Self.fadeInDuration
        let fadeOutSec = Self.fadeOutDuration

        reader.decodeGrain(
            at: sec,
            grainDuration: duration,
            fadeInDuration: fadeInSec,
            fadeOutDuration: fadeOutSec,
            format: grainFormat
        ) { [weak self] buffer in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isDecoding = false

                guard !self.isStopped, reqGen == self.generation else {
                    return
                }

                // 若解码期间播放头已大幅移动（快速搓轨/惯性），丢弃过期音频颗粒，立刻追赶最新画面位置
                if !bypassThrottle,
                   let latestSec = self.pendingDecodeSec,
                   abs(latestSec - sec) > Self.staleGrainThresholdSec {
                    self.pendingDecodeSec = nil
                    self.requestGrain(at: latestSec, duration: Self.scrubGrainDuration, bypassThrottle: false)
                    return
                }

                if let buffer {
                    self.pendingBufferCount += 1
                    let playStopGen = self.stopGeneration
                    self.outputController.enqueue(buffer: buffer, format: grainFormat) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, playStopGen == self.stopGeneration else { return }
                            self.pendingBufferCount = max(0, self.pendingBufferCount - 1)
                            self.drainPendingIfReady()
                        }
                    }
                }

                if !bypassThrottle {
                    self.drainPendingIfReady()
                }
            }
        }
    }

    private func drainPendingIfReady() {
        guard !isStopped,
              !isDecoding,
              pendingBufferCount < Self.maxQueuedBuffers,
              let nextSec = pendingDecodeSec else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastEmitWallTime) >= Self.minGrainInterval else {
            return
        }
        pendingDecodeSec = nil
        if abs(nextSec - lastScheduledSec) >= Self.minPositionDelta {
            requestGrain(at: nextSec, duration: Self.scrubGrainDuration, bypassThrottle: false)
        }
    }
}

// MARK: - 独立串行队列 AVAudioEngine 控制器（匹配 AVFAudio .default QoS，消除优先级反转）

private final class AudioOutputController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.speedcut.scrubaudio.engine", qos: .default)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var configChangeObserver: NSObjectProtocol?
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif
    private var onConfigChange: (@Sendable () -> Void)?

    // 仅在 queue 串行队列内读写
    private var engineConfigured = false
    private var engineRunning = false
    private var isTornDown = false

    init() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                if self.playerNode.isPlaying {
                    self.playerNode.stop()
                }
                self.engineRunning = false
                self.onConfigChange?()
            }
        }
        #if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                if self.playerNode.isPlaying {
                    self.playerNode.stop()
                }
                self.engineRunning = false
                self.onConfigChange?()
            }
        }
        #endif
    }

    deinit {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        #if os(iOS)
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
    }

    func setConfigChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            self?.onConfigChange = handler
        }
    }

    func enqueue(
        buffer: AVAudioPCMBuffer,
        format: AVAudioFormat,
        onPlayed: @escaping @Sendable () -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.isTornDown, self.ensureEngineRunning(format: format) else {
                onPlayed()
                return
            }
            self.playerNode.scheduleBuffer(
                buffer,
                completionCallbackType: .dataPlayedBack
            ) { _ in
                onPlayed()
            }
        }
    }

    func stopPlayback() {
        queue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            if self.playerNode.isPlaying {
                self.playerNode.stop()
            }
        }
    }

    func teardown() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        #if os(iOS)
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        #endif
        queue.async { [weak self] in
            guard let self else { return }
            self.isTornDown = true
            self.onConfigChange = nil
            if self.playerNode.isPlaying {
                self.playerNode.stop()
            }
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.engineRunning = false
        }
    }

    private func ensureEngineRunning(format: AVAudioFormat) -> Bool {
        if !engineConfigured {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            engineConfigured = true
        }
        if !engineRunning || !engine.isRunning {
            do {
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                // 仅在类别不匹配时才重新设置，避免反复触发 AVAudioEngineConfigurationChange 导致 playerNode 被立即 stop 造成无声
                if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
                    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                }
                try? session.setActive(true)
                #endif
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                engineRunning = true
            } catch {
                engineRunning = false
                return false
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        return true
    }
}

// MARK: - 后台 PCM 滑动窗口解码器（无重采样异常风险，全格式兼容）

private final class PCMGrainReader: @unchecked Sendable {
    private let asset: AVAsset?
    private let audioTrack: AVAssetTrack?
    private let decodedURL: URL?
    private var decodedHandle: OpaquePointer?
    private let duration: Double
    private let targetSampleRate: Double

    // 与 CoreMedia / AVAssetReader 内部线程匹配，避免 User-interactive 等待 Default QoS 线程
    private let queue = DispatchQueue(label: "com.speedcut.scrubaudio.pcm", qos: .default)
    /// 局部精细搓轨：前后对称 0.9s 窗口（正向和反向搓轨都 0ms 命中内存缓存）
    private let localLookBehindSec: Double = 0.9
    private let localLookAheadSec: Double = 0.9
    /// 快速跳转/惯性快滑：极小窗口（0.20s，仅约 1/9 解码量），彻底避免 1.8s 窗口解码卡顿导致声音跟不上画面
    private let fastJumpThresholdSec: Double = 1.2
    private let fastLookBehindSec: Double = 0.04
    private let fastLookAheadSec: Double = 0.16

    // 仅在 queue 串行队列内读写
    private var lastDecodedSec: Double = -100
    private var cachedStartSec: Double = -1
    private var cachedEndSec: Double = -1
    private var cachedLeft: [Float] = []
    private var cachedRight: [Float] = []

    init(
        asset: AVAsset,
        audioTrack: AVAssetTrack,
        duration: Double,
        targetSampleRate: Double
    ) {
        self.asset = asset
        self.audioTrack = audioTrack
        self.decodedURL = nil
        self.duration = duration
        self.targetSampleRate = targetSampleRate
    }

    init(
        decodedURL: URL,
        duration: Double,
        targetSampleRate: Double
    ) {
        self.asset = nil
        self.audioTrack = nil
        self.decodedURL = decodedURL
        self.duration = duration
        self.targetSampleRate = targetSampleRate
    }

    deinit {
        if let h = decodedHandle {
            SCClose(h)
        }
    }

    func clearCache() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cachedStartSec = -1
            self.cachedEndSec = -1
            self.cachedLeft.removeAll(keepingCapacity: false)
            self.cachedRight.removeAll(keepingCapacity: false)
            if let h = self.decodedHandle {
                SCClose(h)
                self.decodedHandle = nil
            }
        }
    }

    func decodeGrain(
        at startSec: Double,
        grainDuration: Double,
        fadeInDuration: Double,
        fadeOutDuration: Double,
        format: AVAudioFormat,
        completion: @escaping @Sendable (AVAudioPCMBuffer?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            let clampedStart = max(0, min(max(0, self.duration - 0.01), startSec))
            let reqEnd = min(self.duration, clampedStart + grainDuration)
            let actualDur = reqEnd - clampedStart
            guard actualDur > 0.005 else {
                completion(nil)
                return
            }

            if !self.isCached(start: clampedStart, end: reqEnd) {
                let isFastJump = abs(clampedStart - self.lastDecodedSec) > self.fastJumpThresholdSec
                self.loadWindow(centeredNear: clampedStart, fastJump: isFastJump)
            }
            self.lastDecodedSec = clampedStart

            let buffer = self.makeWindowedBuffer(
                startSec: clampedStart,
                duration: actualDur,
                fadeInDuration: fadeInDuration,
                fadeOutDuration: fadeOutDuration,
                format: format
            )
            completion(buffer)
        }
    }

    private func isCached(start: Double, end: Double) -> Bool {
        guard cachedEndSec > cachedStartSec, !cachedLeft.isEmpty else { return false }
        return start >= cachedStartSec && end <= cachedEndSec
    }

    private func loadWindow(centeredNear targetSec: Double, fastJump: Bool) {
        let behind = fastJump ? fastLookBehindSec : localLookBehindSec
        let ahead = fastJump ? fastLookAheadSec : localLookAheadSec
        let winStart = max(0, targetSec - behind)
        let winEnd = min(duration, targetSec + ahead)
        let winDur = winEnd - winStart
        guard winDur > 0.02 else { return }

        // 非原生格式（MKV/TS/AV1 等）：直接通过 SCReadAudio 进程内解码 PCM（绕开 AVAssetReader 不支持自定义 URL 的限制）
        if let decodedURL {
            if decodedHandle == nil {
                decodedHandle = SCOpen(decodedURL.path, true, nil)
            }
            guard let handle = decodedHandle else { return }
            let srcRate = 48_000.0
            let firstFrame = max(0, Int64((winStart * srcRate).rounded()))
            let srcFrameCount = max(1, Int((winDur * srcRate).rounded(.up)))
            var pcmBytes = [UInt8](repeating: 0, count: srcFrameCount * 4)
            let ok = pcmBytes.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return SCReadAudio(handle, firstFrame, Int32(srcFrameCount), base)
            }
            guard ok else { return }

            let totalFrames = max(1, Int((winDur * targetSampleRate).rounded(.up)))
            var left = [Float](repeating: 0, count: totalFrames)
            var right = [Float](repeating: 0, count: totalFrames)
            let maxSrcIdx = srcFrameCount - 1
            let inv32768: Float = 1.0 / 32768.0
            pcmBytes.withUnsafeBytes { rawBuf in
                for dstIdx in 0..<totalFrames {
                    let srcPos = min(Double(maxSrcIdx), (Double(dstIdx) / targetSampleRate) * srcRate)
                    let idx0 = Int(srcPos)
                    let idx1 = min(maxSrcIdx, idx0 + 1)
                    let frac = Float(srcPos - Double(idx0))
                    let off0 = idx0 * 4
                    let off1 = idx1 * 4
                    let l0 = Float(rawBuf.loadUnaligned(fromByteOffset: off0, as: Int16.self)) * inv32768
                    let l1 = Float(rawBuf.loadUnaligned(fromByteOffset: off1, as: Int16.self)) * inv32768
                    let r0 = Float(rawBuf.loadUnaligned(fromByteOffset: off0 + 2, as: Int16.self)) * inv32768
                    let r1 = Float(rawBuf.loadUnaligned(fromByteOffset: off1 + 2, as: Int16.self)) * inv32768
                    left[dstIdx] = l0 + (l1 - l0) * frac
                    right[dstIdx] = r0 + (r1 - r0) * frac
                }
            }
            cachedStartSec = winStart
            cachedEndSec = winStart + Double(totalFrames) / targetSampleRate
            cachedLeft = left
            cachedRight = right
            return
        }

        guard let asset, let audioTrack else { return }

        // 略微提前 40ms 启动读取，避免 AAC 帧边界/priming 导致窗口起始处落空静音
        let readerStart = max(0, winStart - 0.04)
        let readerDur = min(duration - readerStart, winDur + (winStart - readerStart) + 0.04)
        guard readerDur > 0.02 else { return }

        // 不显式指定 AVSampleRateKey / AVNumberOfChannelsKey，避免单声道或非常规音轨触发 NSInvalidArgumentException
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        guard let reader = try? AVAssetReader(asset: asset) else { return }
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: readerStart, preferredTimescale: 600),
            duration: CMTime(seconds: readerDur, preferredTimescale: 600)
        )

        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return }
        reader.add(output)
        guard reader.startReading() else { return }

        let totalFrames = max(1, Int((winDur * targetSampleRate).rounded(.up)))
        var left = [Float](repeating: 0, count: totalFrames)
        var right = [Float](repeating: 0, count: totalFrames)
        var scratchBytes = [UInt8]()
        var actualSampleRate = targetSampleRate
        var channelCount = 2
        var wroteAny = false

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            let ptsSec = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard ptsSec.isFinite else { continue }

            if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                if asbd.mSampleRate > 0 { actualSampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame > 0 { channelCount = Int(asbd.mChannelsPerFrame) }
            }

            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let bytesPerFrame = MemoryLayout<Float>.size * channelCount
            guard totalLength >= bytesPerFrame else { continue }

            if scratchBytes.count < totalLength {
                scratchBytes = [UInt8](repeating: 0, count: totalLength)
            }
            let status = scratchBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }

            let srcFrameCount = totalLength / bytesPerFrame
            let ratio = actualSampleRate / targetSampleRate
            let dstStartSec = ptsSec - winStart
            let dstStartIdx = max(0, Int((dstStartSec * targetSampleRate).rounded()))
            let dstEndSec = dstStartSec + Double(srcFrameCount) / actualSampleRate
            let dstEndIdx = min(totalFrames, Int((dstEndSec * targetSampleRate).rounded()))
            guard dstEndIdx > dstStartIdx else { continue }

            scratchBytes.withUnsafeBytes { rawBuf in
                let maxSrcIdx = srcFrameCount - 1
                let hasSecondChannel = channelCount >= 2

                for dstIdx in dstStartIdx..<dstEndIdx {
                    let tInBuffer = (Double(dstIdx) / targetSampleRate) - dstStartSec
                    let srcPos = max(0.0, min(Double(maxSrcIdx), tInBuffer * actualSampleRate))
                    let idx0 = Int(srcPos)
                    let idx1 = min(maxSrcIdx, idx0 + 1)
                    let frac = Float(srcPos - Double(idx0))

                    let off0 = idx0 * bytesPerFrame
                    let off1 = idx1 * bytesPerFrame

                    let l0 = rawBuf.loadUnaligned(fromByteOffset: off0, as: Float.self)
                    let l1 = rawBuf.loadUnaligned(fromByteOffset: off1, as: Float.self)
                    let lVal = l0 + (l1 - l0) * frac

                    let rVal: Float
                    if hasSecondChannel {
                        let ch1Off = MemoryLayout<Float>.size
                        let r0 = rawBuf.loadUnaligned(fromByteOffset: off0 + ch1Off, as: Float.self)
                        let r1 = rawBuf.loadUnaligned(fromByteOffset: off1 + ch1Off, as: Float.self)
                        rVal = r0 + (r1 - r0) * frac
                    } else {
                        rVal = lVal
                    }

                    left[dstIdx] = lVal
                    right[dstIdx] = rVal
                }
            }
            wroteAny = true
            _ = ratio
        }

        if wroteAny {
            cachedStartSec = winStart
            cachedEndSec = winStart + Double(totalFrames) / targetSampleRate
            cachedLeft = left
            cachedRight = right
        }
    }

    private func makeWindowedBuffer(
        startSec: Double,
        duration: Double,
        fadeInDuration: Double,
        fadeOutDuration: Double,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard !cachedLeft.isEmpty,
              startSec >= cachedStartSec - 0.005,
              startSec < cachedEndSec else {
            return nil
        }
        let startIdx = max(0, Int(((startSec - cachedStartSec) * targetSampleRate).rounded()))
        let frameCount = max(1, Int((duration * targetSampleRate).rounded()))
        let available = min(frameCount, cachedLeft.count - startIdx)
        guard available > 16 else { return nil }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(available)
        ), let channelData = buffer.floatChannelData else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(available)
        let dstL = channelData[0]
        let dstR = channelData[1]

        let fadeInFrames = min(available / 2, max(1, Int((fadeInDuration * targetSampleRate).rounded())))
        let fadeOutFrames = min(available / 2, max(1, Int((fadeOutDuration * targetSampleRate).rounded())))
        let pi = Double.pi

        for i in 0..<available {
            let gain: Float
            if i < fadeInFrames {
                gain = Float(0.5 * (1.0 - cos(pi * Double(i) / Double(fadeInFrames))))
            } else if i >= available - fadeOutFrames {
                let tailIdx = available - 1 - i
                gain = Float(0.5 * (1.0 - cos(pi * Double(tailIdx) / Double(fadeOutFrames))))
            } else {
                gain = 1.0
            }

            let srcIdx = startIdx + i
            let l = cachedLeft[srcIdx] * gain
            let r = cachedRight[srcIdx] * gain
            dstL[i] = max(-0.98, min(0.98, l))
            dstR[i] = max(-0.98, min(0.98, r))
        }

        return buffer
    }
}
