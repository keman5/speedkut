import XCTest
@testable import SpeedCutMac

final class ScrubAudioEngineTests: XCTestCase {
    private let sampleRate: Double = 48_000

    private func makeSineContext(durationSec: Double = 4.0, frequency: Double = 440.0, amplitude: Float = 0.5) throws -> PCMStreamContext {
        let count = Int(durationSec * sampleRate)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sc_audio_\(UUID().uuidString).pcm")
        let mapped = try XCTUnwrap(MappedPCMFile(createAt: url, sampleCount: count))
        let buf = try XCTUnwrap(mapped.mutableSamples)
        for i in 0..<count {
            buf[i] = amplitude * sinf(Float(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
        let ctx = try XCTUnwrap(PCMStreamContext(mapped: mapped, initialValidSamples: count))
        return ctx
    }

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples { sum += Double(s * s) }
        return Float(sqrt(sum / Double(samples.count)))
    }

    private func maxStep(_ samples: [Float]) -> Float {
        guard samples.count > 1 else { return 0 }
        var m: Float = 0
        for i in 1..<samples.count {
            let d = abs(samples[i] - samples[i - 1])
            if d > m { m = d }
        }
        return m
    }

    func testDraggingPreservesSourcePitchInBothDirections() throws {
        let ctx = try makeSineContext(durationSec: 13, frequency: 440)
        defer { try? FileManager.default.removeItem(at: ctx.mapped.fileURL) }
        for speed in [0.3, 1, 4, 12, -4, -12] {
            let state = ScrubAudioRenderState(context: ctx, sampleRate: sampleRate)
            let shared = ctx.shared
            SCAtomicStoreU64(&shared.pointee.mode, ScrubAudioRenderState.modeScrub)
            var output = [Float](repeating: 0, count: 48_000)
            for tick in 0..<60 {
                let start = speed > 0 ? 0.5 : 12.5
                let seconds = start + Double(tick) * speed / 60
                SCAtomicStoreU64(&shared.pointee.targetSample, (seconds * sampleRate).bitPattern)
                output.withUnsafeMutableBufferPointer { buffer in
                    state.render(into: buffer.baseAddress! + tick * 800, frameCount: 800)
                }
            }
            // Counting positive zero crossings over one second also catches speed-dependent chirps.
            let cycles = zip(output, output.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            XCTAssertEqual(Double(cycles), 440, accuracy: 15, "drag speed \(speed)")
            XCTAssertGreaterThan(rms(output), 0.25)
            XCTAssertLessThan(maxStep(output), 0.08)
        }
    }

    func testPlaybackAndScrubStayAudibleWithoutPops() throws {
        let ctx = try makeSineContext(durationSec: 6.0, frequency: 440, amplitude: 0.5)
        defer { try? FileManager.default.removeItem(at: ctx.mapped.fileURL) }
        let state = ScrubAudioRenderState(context: ctx, sampleRate: sampleRate)

        // 1. Normal playback from 0 -> 1s
        SCAtomicStoreU64(&state.shared.pointee.playClipEndSample, Double(5.0 * sampleRate).bitPattern)
        SCAtomicStoreU64(&state.shared.pointee.jumpRequestSample, Double(0).bitPattern)
        SCAtomicStoreU64(&state.shared.pointee.jumpSeq, 1)
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePlay)

        var playOut = [Float](repeating: 0, count: 4800) // 100ms
        playOut.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
        XCTAssertGreaterThan(rms(playOut), 0.25, "Normal playback must be audible")
        // Max sample delta for 440Hz @ 48kHz amp=0.5 is ~0.029; ramped start must stay well below pop threshold 0.15
        XCTAssertLessThan(maxStep(playOut), 0.15, "Playback start must not produce a pop/click")

        // 2. Large jump (> 0.5s) in scrub mode MUST stay audible (not zeroed pos=goal, vel=0)
        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modeScrub)
        SCAtomicStoreU64(&state.shared.pointee.targetSample, Double(3.0 * sampleRate).bitPattern)
        var fastScrubOut = [Float](repeating: 0, count: 4800)
        fastScrubOut.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
        XCTAssertGreaterThan(rms(fastScrubOut), 0.20, "Fast jump scrub (>0.5s) must remain audible")
        XCTAssertLessThan(maxStep(fastScrubOut), 0.25, "Fast jump scrub crossfade must prevent hard pop")

        // 3. Slow micro scrub (0.04s ahead) must stay audible.
        let curPos = state.pos
        SCAtomicStoreU64(&state.shared.pointee.targetSample, (curPos + 0.04 * sampleRate).bitPattern)
        var slowScrubOut = [Float](repeating: 0, count: 2400)
        slowScrubOut.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
        XCTAssertGreaterThan(rms(slowScrubOut), 0.15, "Slow micro scrub must stay audible")
        XCTAssertLessThan(maxStep(slowScrubOut), 0.20)

        // 4. Round 1 & 2 regression: slow continuous 60Hz dragging (10ms per 16.6ms tick)
        // MUST NOT chop to zero (AM drop-out) AND MUST NOT freeze on a DC plateau (AC variance > 0.08).
        var minBlockRMS: Float = .greatestFiniteMagnitude
        var minBlockStdDev: Float = .greatestFiniteMagnitude
        var dragTarget = state.pos
        for _ in 0..<20 {
            dragTarget += 0.010 * sampleRate
            SCAtomicStoreU64(&state.shared.pointee.targetSample, dragTarget.bitPattern)
            var tickOut = [Float](repeating: 0, count: 800) // ~16.6ms
            tickOut.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
            let r = rms(tickOut)
            if r < minBlockRMS { minBlockRMS = r }
            let mean = tickOut.reduce(0, +) / Float(tickOut.count)
            let variance = tickOut.reduce(Double(0)) { $0 + Double(($1 - mean) * ($1 - mean)) } / Double(tickOut.count)
            let sd = Float(sqrt(variance))
            if sd < minBlockStdDev { minBlockStdDev = sd }
        }
        XCTAssertGreaterThan(minBlockRMS, 0.10, "Continuous slow dragging must not suffer 60Hz AM drop-outs")
        XCTAssertGreaterThan(minBlockStdDev, 0.08, "Continuous slow dragging must output real AC audio, never a frozen DC plateau")

        // 5. Round 2 regression (Anti-Oscillation): once targetSample stops moving,
        // scrub audio must converge cleanly to silence within 40ms without oscillating around goal.
        var settleBuf = [Float](repeating: 0, count: 1920) // 40ms
        settleBuf.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
        var tailBuf = [Float](repeating: 0, count: 480) // next 10ms
        tailBuf.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }
        XCTAssertLessThan(rms(tailBuf), 0.001, "Scrub audio must converge to silence when target stops moving")
        XCTAssertLessThan(abs(tailBuf.last!), 0.001, "Scrub tail sample must be silent after settling")
    }

    func testPauseRampsDownSmoothlyWithoutStep() throws {
        let ctx = try makeSineContext(durationSec: 2.0, frequency: 1000, amplitude: 0.7)
        defer { try? FileManager.default.removeItem(at: ctx.mapped.fileURL) }
        let state = ScrubAudioRenderState(context: ctx, sampleRate: sampleRate)

        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePlay)
        var activeBuf = [Float](repeating: 0, count: 2400)
        activeBuf.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }

        SCAtomicStoreU64(&state.shared.pointee.mode, ScrubAudioRenderState.modePaused)
        var pauseBuf = [Float](repeating: 0, count: 1024)
        pauseBuf.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: $0.count) }

        // Transition across last active sample and pauseBuf must be smooth
        let junction = abs(pauseBuf[0] - activeBuf.last!)
        XCTAssertLessThan(junction, 0.15, "Pause transition must not produce a hard step")
        XCTAssertLessThan(abs(pauseBuf.last!), 0.001, "Audio must ramp fully to silence after 8ms")
    }

    func testHasSamplesRequiresEngineRunning() async throws {
        let engine = await MainActor.run { ScrubAudioEngine() }
        let has = await MainActor.run { engine.hasSamples(at: 0) }
        XCTAssertFalse(has)
        await MainActor.run { engine.teardown() }
    }

    func testConcurrentRenderAndControlStressNoRace() throws {
        let ctx = try makeSineContext(durationSec: 4.0, frequency: 440, amplitude: 0.5)
        defer { try? FileManager.default.removeItem(at: ctx.mapped.fileURL) }
        let state = ScrubAudioRenderState(context: ctx, sampleRate: sampleRate)
        ctx.updateValidSampleCount(4800)

        let done = expectation(description: "Concurrent stress finished")
        let audioQueue = DispatchQueue(label: "test.audio.render", qos: .userInteractive)
        let stopFlag = SCScrubSharedStateCreate()!
        defer { SCScrubSharedStateDestroy(stopFlag) }

        // Simulated real-time audio thread rendering 512-frame blocks
        audioQueue.async {
            var block = [Float](repeating: 0, count: 512)
            while SCAtomicLoadU64(&stopFlag.pointee.mode) == 0 {
                block.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: 512) }
            }
            done.fulfill()
        }

        // Main/decode thread mutating shared atomic state & streaming valid count concurrently
        for iter in 0..<800 {
            let valid = min(ctx.mapped.samples.count, 4800 + iter * 240)
            ctx.updateValidSampleCount(valid)
            let sec = Double(iter % 40) * 0.08
            let bits = (sec * sampleRate).bitPattern
            SCAtomicStoreU64(&state.shared.pointee.targetSample, bits)
            if iter % 10 == 0 {
                SCAtomicStoreU64(&state.shared.pointee.jumpRequestSample, bits)
                SCAtomicStoreU64(&state.shared.pointee.jumpSeq, UInt64(iter))
            }
            SCAtomicStoreU64(&state.shared.pointee.mode, UInt64(iter % 3))
        }
        SCAtomicStoreU64(&stopFlag.pointee.mode, 1)
        wait(for: [done], timeout: 5.0)
    }

    func testRapidStreamingTeardownLifecycleNoUAF() throws {
        // 50 rapid iterations of allocating PCMStreamContext, streaming updates on a background queue,
        // and dropping the consumer reference mid-stream.
        let group = DispatchGroup()
        let bgQueue = DispatchQueue(label: "test.pcm.writer", attributes: .concurrent)

        for i in 0..<50 {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sc_uaf_\(i)_\(UUID().uuidString).pcm")
            guard let mapped = MappedPCMFile(createAt: url, sampleCount: 48_000),
                  let ctx = PCMStreamContext(mapped: mapped, initialValidSamples: 0) else {
                XCTFail("Failed to allocate PCMStreamContext")
                continue
            }
            let state = ScrubAudioRenderState(context: ctx, sampleRate: sampleRate)

            group.enter()
            bgQueue.async {
                // Background writer retains `ctx` strongly, matching production invariant INV-1
                let buf = ctx.mapped.mutableSamples!
                for k in 0..<1000 {
                    buf[k] = 0.25
                    if k % 100 == 0 {
                        ctx.updateValidSampleCount(k + 1)
                    }
                }
                try? FileManager.default.removeItem(at: url)
                group.leave()
            }

            // Consumer renders briefly and drops its reference immediately
            var out = [Float](repeating: 0, count: 256)
            out.withUnsafeMutableBufferPointer { state.render(into: $0.baseAddress!, frameCount: 256) }
            _ = state
        }

        let res = group.wait(timeout: .now() + 10.0)
        XCTAssertEqual(res, .success)
    }
}
