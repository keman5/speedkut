import AVFoundation
import XCTest
@testable import SpeedCutMac

final class DecoderAndLoaderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeedCutDecoderTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func ffmpegPath() throws -> String {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw XCTSkip("ffmpeg not installed")
    }

    private func runFFmpeg(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: try ffmpegPath())
        proc.arguments = ["-y", "-loglevel", "error"] + args
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTFail("ffmpeg failed (\(proc.terminationStatus)): \(msg)")
        }
    }

    func testUncachedScrubReadsRequestedPositionAndFadesEdges() async throws {
        let url = tempDir.appendingPathComponent("preview.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "color=size=64x64:rate=10:duration=5",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=5",
            "-af", "volume=enable='lt(t,2)':volume=0", "-c:v", "libx264", "-c:a", "aac", url.path
        ])
        let reader = ScrubPreviewReader(url: url)
        for target in [4.0, 0.5, 3.0] {
            let result = await reader.read(at: target)
            let audio = try XCTUnwrap(result)
            XCTAssertEqual(audio.format.sampleRate, 48_000)
            let samples = try XCTUnwrap(audio.floatChannelData)[0]
            let count = Int(audio.frameLength)
            XCTAssertGreaterThan(count, 2400)
            XCTAssertEqual(samples[0], 0, accuracy: 0.0001)
            XCTAssertEqual(samples[count - 1], 0, accuracy: 0.0001)
            let peak = (0..<count).map { abs(samples[$0]) }.max() ?? 0
            if target > 2 {
                XCTAssertGreaterThan(peak, 0.04)
            } else {
                XCTAssertLessThan(peak, 0.001)
            }
        }
    }

    func testScrubFramesAdvanceInsideGOPAndSettleAtExactTime() throws {
        let mp4 = tempDir.appendingPathComponent("gop.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=4",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
            "-c:v", "libx264", "-g", "60", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", mp4.path
        ])

        let decoder = try XCTUnwrap(VideoDecoder(mp4))
        func pixels(_ time: Double, fast: Bool) throws -> Data {
            let frame = try XCTUnwrap(decoder.image(at: time, maxSize: 320, fast: fast))
            return try XCTUnwrap(frame.dataProvider?.data) as Data
        }
        let first = try pixels(1.0, fast: true)
        let second = try pixels(1.1, fast: true)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(second, try pixels(1.2, fast: true))
        XCTAssertEqual(first, try pixels(1.0, fast: true))
        XCTAssertEqual(second, try pixels(1.1, fast: false))
    }

    @MainActor
    func testReverseScrubWindowAndExactRelease() async throws {
        let url = tempDir.appendingPathComponent("long-gop.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=9",
            "-c:v", "libx264", "-g", "250", "-sc_threshold", "0", "-pix_fmt", "yuv420p", url.path
        ])
        let asset = AVURLAsset(url: url)
        let decoded = await ReverseFrameWindow.read(asset: asset, endingAt: 7.8, spacing: 0.05)
        let window = try XCTUnwrap(decoded)
        XCTAssertLessThanOrEqual(window.frames.count, 96)
        var previous = 7.8
        for target in stride(from: 7.6, through: 0.2, by: -0.2) {
            let frame = try XCTUnwrap(window.frame(at: target, tolerance: 0.07))
            XCTAssertLessThan(frame.time, previous)
            XCTAssertEqual(frame.time, target, accuracy: 0.07)
            XCTAssertLessThanOrEqual(frame.image.width, 480)
            previous = frame.time
        }
        XCTAssertNil(window.frame(at: 8, tolerance: 1))

        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        let chaser = SeekChaser()
        chaser.attach(player: player)
        defer { chaser.reset() }
        let clip = ClipSegment(id: "reverse", srcStart: 0, srcEnd: 9, markedDelete: false, tag: "")
        let preview = chaser.reversePreview
        // Simulate a slow seek without requiring a particular hardware decoder speed.
        _ = preview.show(7.8, in: clip, asset: asset, seekDuration: 0)
        for index in 1...250 {
            try await Task.sleep(for: .milliseconds(10))
            let target = 7.8 - Double(index) * 0.025
            if preview.show(target, in: clip, asset: asset, seekDuration: 0.08) { break }
        }
        XCTAssertNotNil(preview.layer.contents)
        chaser.show(1.004)
        for _ in 0..<150 {
            if preview.layer.contents == nil && abs(player.currentTime().seconds - 1.004) < 0.001 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(preview.layer.contents)
        XCTAssertEqual(player.currentTime().seconds, 1.004, accuracy: 0.001)
    }

    @MainActor
    func testMobileScrubKeepsUpdatingWhileWaveformIsPending() async throws {
        let url = tempDir.appendingPathComponent("mobile.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=65",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=65",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "120", "-c:a", "aac", url.path
        ])
        let cache = tempDir.appendingPathComponent("cache")
        let asset = AVURLAsset(url: url)
        let clip = ClipSegment(id: "drag", srcStart: 0, srcEnd: 65, markedDelete: false, tag: "")
        let project = VideoProject(id: UUID(), title: "test", videoFileName: url.lastPathComponent,
                                   duration: 65, createdAt: Date(), updatedAt: Date(), clips: [clip])
        InteractionGate.shared.markActive(duration: 0.5)
        let vm = EditorViewModel(project: project, videoURL: url,
                                 source: EditorSource(asset: asset, decoder: nil), cacheDir: cache, persist: { _ in })
        let preview = MobileScrubPreview()
        defer {
            preview.reset()
            vm.teardown()
        }
        var previous: AnyObject?
        var updates = 0
        for tick in 0..<90 {
            InteractionGate.shared.markActive()
            let target = 5.0 + Double(min(tick, 90 - tick)) * 0.15
            preview.show(target, in: clip, asset: asset) { _ in XCTFail("Unexpected fallback") }
            try await Task.sleep(for: .milliseconds(12))
            if let contents = preview.layer.contents as AnyObject?, contents !== previous {
                previous = contents
                updates += 1
            }
        }
        XCTAssertGreaterThan(updates, 5)
        XCTAssertFalse(vm.isLoadingVideo)
        XCTAssertTrue(vm.isAnalyzingWave)
        XCTAssertFalse(vm.waveform.isEmpty)
        XCTAssertNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: 390))

        preview.show(30, in: clip, asset: asset) { _ in XCTFail("Cancelled preview") }
        preview.reset()
        preview.layer.contents = nil
        for _ in 0..<300 where vm.isAnalyzingWave {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(preview.layer.contents)
        XCTAssertFalse(vm.isAnalyzingWave)
        XCTAssertEqual(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: 390), vm.waveform)
    }

    @MainActor
    func testNativeScrubSeeksWithinGOPAndKeepsLatestTarget() async throws {
        let url = tempDir.appendingPathComponent("seek.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=3",
            "-c:v", "libx264", "-g", "12", "-bf", "0", "-pix_fmt", "yuv420p", url.path
        ])
        let player = AVPlayer(url: url)
        let chaser = SeekChaser()
        chaser.attach(player: player)
        defer { chaser.reset() }
        for target in [0.45, 0.52, 0.63, 0.56, 1.65] {
            chaser.show(target)
            for _ in 0..<100 {
                if abs(player.currentTime().seconds - target) < 0.002 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(player.currentTime().seconds, target, accuracy: 0.002)
        }
        for target in [1.9, 2.1, 0.9, 0.901] { chaser.show(target) }
        for _ in 0..<100 {
            if abs(player.currentTime().seconds - 0.901) < 0.0001 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(player.currentTime().seconds, 0.901, accuracy: 0.0001)
    }

    func testRotatedVideoMetadataAndDecodedExportPreservesOrientation() async throws {
        let raw = tempDir.appendingPathComponent("raw.mp4")
        let rotated = tempDir.appendingPathComponent("rotated.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=520:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", raw.path
        ])
        // Remux with -display_rotation 90 on input + -c copy so the MP4 carries a real displaymatrix side data
        try runFFmpeg([
            "-display_rotation", "90", "-i", raw.path,
            "-c", "copy", rotated.path
        ])

        let decoder = try XCTUnwrap(VideoDecoder(rotated))
        XCTAssertTrue(decoder.info.rotation == 90 || decoder.info.rotation == 270,
                      "Expected 90 or 270 rotation, got \(decoder.info.rotation)")
        let img = try XCTUnwrap(decoder.image(at: 0.5, maxSize: 320))
        XCTAssertLessThan(img.width, img.height, "Rotated portrait image should be taller than wide")

        let outURL = tempDir.appendingPathComponent("exported_rot.mp4")
        let clip = ClipSegment(id: "c1", srcStart: 0.2, srcEnd: 1.6, markedDelete: false, tag: "")
        try await DecodedExport.write(
            source: rotated,
            clips: [clip],
            output: outURL,
            session: ActiveExportSessionBox(),
            progress: { _ in }
        )
        let outAsset = AVURLAsset(url: outURL)
        let dur = try await outAsset.load(.duration).seconds
        XCTAssertEqual(dur, 1.4, accuracy: 0.15)
        let rawVTrack = try await outAsset.loadTracks(withMediaType: .video).first
        let vTrack = try XCTUnwrap(rawVTrack)
        let t = try await vTrack.load(.preferredTransform)
        let nat = try await vTrack.load(.naturalSize).applying(t)
        XCTAssertLessThan(abs(nat.width), abs(nat.height), "Exported portrait video must stay portrait")
    }

    func testStreamDecodedPCMHandlesCancelWithoutWritingValidCount() throws {
        let mkv = tempDir.appendingPathComponent("sample.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc=size=160x120:rate=25:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "opus", "-strict", "-2", "-b:a", "64k", "-shortest", mkv.path
        ])

        let pcmURL = tempDir.appendingPathComponent("cancel_test.pcm")
        let mapped = try XCTUnwrap(MappedPCMFile(createAt: pcmURL, sampleCount: 48_000 * 4))
        let ctx = try XCTUnwrap(PCMStreamContext(mapped: mapped, initialValidSamples: 0))

        // Immediately cancel on first check -> must return false and leave validSampleCount == 0
        var written: Int64 = -1
        let cancelAll: @convention(c) (UnsafeMutableRawPointer?) -> Bool = { _ in true }
        let ok = SCExtractPCMIntoMappedBuffer(
            mkv.path,
            mapped.mutableSamples!.baseAddress!,
            Int64(mapped.samples.count),
            ctx.validSampleCountPtr,
            &written,
            cancelAll,
            nil
        )
        XCTAssertFalse(ok)
        XCTAssertEqual(written, 0)
        XCTAssertEqual(ctx.validSampleCount, 0)

        // Full extract succeeds and produces valid audio samples
        let ok2 = SCExtractPCMIntoMappedBuffer(
            mkv.path,
            mapped.mutableSamples!.baseAddress!,
            Int64(mapped.samples.count),
            ctx.validSampleCountPtr,
            &written,
            nil,
            nil
        )
        XCTAssertTrue(ok2)
        XCTAssertGreaterThan(written, 48_000 * 2)
        XCTAssertGreaterThan(ctx.validSampleCount, 48_000 * 2)
    }

    func testDecodedAudioAssetIsPlayableViaResourceLoader() async throws {
        let mkv = tempDir.appendingPathComponent("loader.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc=size=160x120:rate=25:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", mkv.path
        ])
        let decoder = try XCTUnwrap(VideoDecoder(mkv))
        let audioAsset = try XCTUnwrap(DecodedAudio.asset(for: mkv, info: decoder.info))
        let playable = try await audioAsset.load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testMPEGTSNonZeroStartTimeAndNegativePTSAudio() throws {
        let ts = tempDir.appendingPathComponent("sample.ts")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
            "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-f", "mpegts", "-shortest", ts.path
        ])
        let decoder = try XCTUnwrap(VideoDecoder(ts))
        XCTAssertGreaterThan(decoder.info.duration, 2.0)
        // Fast scrub followed by exact read on MPEG-TS must both succeed cleanly
        XCTAssertNotNil(decoder.image(at: 1.8, maxSize: 320, fast: true))
        XCTAssertNotNil(decoder.image(at: 1.9, maxSize: 320, fast: false))

        let pcmURL = tempDir.appendingPathComponent("ts.pcm")
        let mapped = try XCTUnwrap(MappedPCMFile(createAt: pcmURL, sampleCount: 48_000 * 4))
        let ctx = try XCTUnwrap(PCMStreamContext(mapped: mapped, initialValidSamples: 0))
        var written: Int64 = 0
        let ok = SCExtractPCMIntoMappedBuffer(
            ts.path,
            mapped.mutableSamples!.baseAddress!,
            Int64(mapped.samples.count),
            ctx.validSampleCountPtr,
            &written,
            nil,
            nil
        )
        XCTAssertTrue(ok)
        XCTAssertGreaterThan(written, 48_000 * 2)
    }
}
