import AVFoundation
import XCTest
import SwiftUI
@testable import SpeedCutMac

final class DecoderAndLoaderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeedCutDecoderTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        InteractionGate.shared.resetInteractionForTesting()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func ffmpegPath() throws -> String {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        return try XCTUnwrap(candidates.first(where: FileManager.default.isExecutableFile(atPath:)),
                             "ffmpeg is required for media tests")
    }

    private func runFFmpeg(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: try ffmpegPath())
        proc.arguments = ["-y", "-loglevel", "error"] + args
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let errors = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(decoding: errors, as: UTF8.self)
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
    private func renderedPixels(_ layer: CALayer) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 160 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        layer.render(in: context)
        return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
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
        preview.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        var previous = try renderedPixels(preview.layer)
        var updates = 0
        for tick in 0..<90 {
            InteractionGate.shared.markActive()
            let target = 5.0 + Double(min(tick, 90 - tick)) * 0.15
            preview.show(target, in: clip, asset: asset) { _ in XCTFail("Unexpected fallback") }
            try await Task.sleep(for: .milliseconds(12))
            let pixels = try renderedPixels(preview.layer)
            if pixels != previous {
                previous = pixels
                updates += 1
            }
        }
        XCTAssertGreaterThan(updates, 5)
        XCTAssertFalse(vm.isLoadingVideo)
        XCTAssertTrue(vm.isAnalyzingWave)
        XCTAssertFalse(vm.wavePreview.segments.isEmpty)
        XCTAssertTrue(vm.waveform.isEmpty)
        XCTAssertNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: MediaEngine.waveformBins(duration: 65)))

        preview.show(30, in: clip, asset: asset) { _ in XCTFail("Cancelled preview") }
        preview.reset()
        for _ in 0..<300 where vm.isAnalyzingWave {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(preview.layer.contents)
        XCTAssertNil(preview.displayedTime)
        XCTAssertFalse(vm.isAnalyzingWave)
        XCTAssertEqual(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: MediaEngine.waveformBins(duration: 65)), vm.waveform)
    }

    @MainActor
    func testMobileScrubPreservesFineLinesAndColor() async throws {
        let url = tempDir.appendingPathComponent("detail.mp4")
        // 每四个像素一组黑白线。缩到 320 再放大会把它们混成一片。
        let pattern = "nullsrc=size=1280x720:rate=10:duration=1," +
            "geq=lum='if(lt(mod(X,4),2),16,235)':cb=128:cr=128," +
            "drawbox=x=640:y=0:w=640:h=720:color=red:t=fill"
        try runFFmpeg(["-f", "lavfi", "-i", pattern, "-c:v", "libx264", "-preset", "ultrafast", url.path])
        let preview = MobileScrubPreview()
        defer { preview.reset() }
        let clip = ClipSegment(id: "detail", srcStart: 0, srcEnd: 1, markedDelete: false, tag: "")
        let asset = AVURLAsset(url: url)
        preview.prepare(at: 0, asset: asset)
        for _ in 0..<200 where !preview.hasCachedFrame(at: 0, in: clip) {
            try await Task.sleep(for: .milliseconds(10))
        }
        preview.show(0, in: clip, asset: asset) { _ in XCTFail("Expected cached frame") }
        let image = try XCTUnwrap(preview.layer.contents) as! CGImage
        XCTAssertEqual(image.width, 768)
        XCTAssertEqual(image.height, 432)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        let row = image.bytesPerRow * (image.height / 2)
        let stripes = (1..<image.width / 3).map { Int(bytes[row + $0 * 4]) }
        XCTAssertGreaterThan(try XCTUnwrap(stripes.max()) - XCTUnwrap(stripes.min()), 80)
        let red = row + (image.width * 3 / 4) * 4
        XCTAssertGreaterThan(bytes[red + 2], 220)
        XCTAssertLessThan(bytes[red + 1], 45)
        XCTAssertLessThan(bytes[red], 45)
        XCTAssertEqual(bytes[red + 3], 255)
    }

    @MainActor
    func testMobileScrubPreparesBidirectionalFramesAndRejectsLateReads() async throws {
        let url = tempDir.appendingPathComponent("window.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=18",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "150", "-bf", "2", url.path
        ])
        let asset = AVURLAsset(url: url)
        let clip = ClipSegment(id: "a", srcStart: 0, srcEnd: 18, markedDelete: false, tag: "")
        let preview = MobileScrubPreview()
        defer { preview.reset() }
        let container = CALayer()
        container.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        let playerLayer = AVPlayerLayer()
        playerLayer.frame = container.bounds
        container.addSublayer(playerLayer)
        preview.layer.frame = container.bounds
        container.addSublayer(preview.layer)
        let blank = try renderedPixels(container)
        preview.prepare(at: 0, asset: asset)
        for _ in 0..<300 {
            if preview.hasCachedFrame(at: 8.2, in: clip) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(preview.displayedTime)
        XCTAssertEqual(try renderedPixels(container), blank)
        // 同一帧正拖和反拖的实际像素必须一致，相邻帧必须不同。
        var pixelsByIndex: [Int: Data] = [:]
        var previous = blank
        for index in 0...140 {
            let t = 0.8 + Double(min(index, 140 - index)) * 0.1
            preview.show(t, in: clip, asset: asset) { _ in XCTFail("Cache miss") }
            XCTAssertLessThanOrEqual(preview.cachedBytes, MobileScrubPreview.byteLimit)
            XCTAssertEqual(try XCTUnwrap(preview.displayedTime), t, accuracy: 0.001)
            let pixels = try renderedPixels(container)
            XCTAssertNotEqual(pixels, previous)
            XCTAssertNotEqual(pixels, blank)
            if index <= 70 {
                pixelsByIndex[index] = pixels
            } else {
                XCTAssertEqual(pixels, pixelsByIndex[140 - index])
            }
            previous = pixels
        }
        let cut = ClipSegment(id: "b", srcStart: 1.01, srcEnd: 1.19, markedDelete: false, tag: "")
        preview.show(1.012, in: cut, asset: asset) { _ in XCTFail("Cut fallback") }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(preview.displayedTime), cut.srcStart)
        preview.show(1.189, in: cut, asset: asset) { _ in XCTFail("Cut fallback") }
        XCTAssertLessThan(try XCTUnwrap(preview.displayedTime), cut.srcEnd)
        preview.show(15.9, in: clip, asset: asset) { _ in XCTFail("Late fallback") }
        preview.show(7.2, in: clip, asset: asset) { _ in XCTFail("Late fallback") }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try XCTUnwrap(preview.displayedTime), 7.2, accuracy: 0.001)
        preview.endScrub()
        preview.clearDisplay()
        XCTAssertEqual(try renderedPixels(container), blank)
        preview.prepare(at: 0, asset: AVURLAsset(url: url))
        XCTAssertFalse(preview.hasCachedFrame(at: 7.2, in: clip))
    }

    @MainActor
    func testMobileScrubStillDecodesWhenIdlePreloadingIsDisabled() async throws {
        let url = tempDir.appendingPathComponent("low-power.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30000/1001:duration=13",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "250", "-bf", "2", url.path
        ])
        let asset = AVURLAsset(url: url)
        let clip = ClipSegment(id: "low", srcStart: 0, srcEnd: 13, markedDelete: false, tag: "")
        let blocked = expectation(description: "Idle preloading denied")
        blocked.assertForOverFulfill = false
        let blockedAgain = expectation(description: "Idle resume denied after release")
        blockedAgain.expectedFulfillmentCount = 2
        blockedAgain.assertForOverFulfill = false
        let preview = MobileScrubPreview(backgroundAllowed: {
            blocked.fulfill()
            blockedAgain.fulfill()
            return false
        })
        defer { preview.reset() }
        preview.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        preview.prepare(at: 0, asset: asset)
        await fulfillment(of: [blocked], timeout: 4)
        XCTAssertFalse(preview.hasCachedFrame(at: 0, in: clip))
        InteractionGate.shared.markActive()
        preview.show(0, in: clip, asset: asset) { _ in XCTFail("Unexpected fallback") }
        for _ in 0..<200 {
            if preview.hasCachedFrame(at: 5.8, in: clip) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(preview.hasCachedFrame(at: 5.8, in: clip))
        preview.endScrub()
        preview.clearDisplay()
        preview.prepare(at: 0, asset: asset)
        await fulfillment(of: [blockedAgain], timeout: 4)
        preview.show(0, in: clip, asset: asset) { _ in XCTFail("Lost interactive cache") }
        XCTAssertEqual(preview.displayedTime, 0)
        var previous = try renderedPixels(preview.layer)
        for tick in 1...100 {
            let seconds = 0.1 * Double(min(tick, 100 - tick))
            preview.show(seconds, in: clip, asset: asset) { _ in XCTFail("Unexpected fallback") }
            XCTAssertEqual(try XCTUnwrap(preview.displayedTime), seconds, accuracy: 0.035)
            let pixels = try renderedPixels(preview.layer)
            XCTAssertNotEqual(pixels, previous)
            previous = pixels
        }
    }

    @MainActor
    func testMobileColdReleaseShowsLandingUntilPlayerIsReady() async throws {
        let url = tempDir.appendingPathComponent("cold.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=5",
            "-c:v", "libx264", "-g", "120", "-pix_fmt", "yuv420p", url.path
        ])
        let asset = AVURLAsset(url: url)
        let clip = ClipSegment(id: "cold", srcStart: 0, srcEnd: 5, markedDelete: false, tag: "")
        let preview = MobileScrubPreview()
        defer { preview.reset() }
        preview.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        let blank = try renderedPixels(preview.layer)
        preview.show(3.2, in: clip, asset: asset) { _ in XCTFail("Unexpected fallback") }
        preview.endScrub(at: 3.2)
        XCTAssertFalse(preview.isScrubbing)
        for _ in 0..<100 where preview.layer.contents == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try XCTUnwrap(preview.displayedTime), 3.2, accuracy: 0.04)
        XCTAssertNotEqual(try renderedPixels(preview.layer), blank)
        preview.endScrub()
        preview.clearDisplay()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try renderedPixels(preview.layer), blank)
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
        let tracks = try await audioAsset.loadTracks(withMediaType: .audio)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        let reader = try AVAssetReader(asset: audioAsset)
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(value: 1, timescale: 2),
                                       duration: CMTime(value: 1, timescale: 2))
        XCTAssertTrue(reader.startReading())
        var samples = [Int16]()
        while let sample = output.copyNextSampleBuffer() {
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            let length = CMBlockBufferGetDataLength(block)
            var pcm = [Int16](repeating: 0, count: length / 2)
            let status = pcm.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count,
                                           destination: bytes.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            samples.append(contentsOf: pcm)
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(samples.count, 46_000)
        // One channel of the 660 Hz stereo fixture should cross zero 330 times in 0.5 s.
        let crossings = stride(from: 2, to: samples.count, by: 2).filter { samples[$0 - 2] <= 0 && samples[$0] > 0 }
        XCTAssertEqual(Double(crossings.count), 330, accuracy: 3)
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

extension DecoderAndLoaderTests {
    func testSmartMarkPreservesShortWordsAtBothEndsAndBetweenSilences() {
        let clips = EditorViewModel.smartSegments(duration: 6, silence: [(0.03, 2), (2.07, 5.96)])
        XCTAssertEqual(clips.map(\.markedDelete), [false, true, false, true, false])
        XCTAssertEqual(clips.first?.srcStart, 0)
        XCTAssertEqual(clips.last?.srcEnd, 6)
        XCTAssertEqual(clips.reduce(0) { $0 + $1.duration }, 6, accuracy: 0.00001)
        for (left, right) in zip(clips, clips.dropFirst()) { XCTAssertEqual(left.srcEnd, right.srcStart) }
        for word in [0.01, 2.04, 5.98] {
            XCTAssertTrue(clips.contains { !$0.markedDelete && $0.srcStart <= word && word < $0.srcEnd })
        }
    }

    @MainActor
    func testLongMKVPreviewCannotMarkSpeechUntilPCMCompletes() async throws {
        let url = tempDir.appendingPathComponent("speech.mkv")
        try runFFmpeg(["-f", "lavfi", "-i", "color=size=96x54:rate=10:duration=65",
                       "-f", "lavfi", "-i", "sine=frequency=540:sample_rate=48000:duration=65",
                       "-af", "volume='between(t,31.0,31.16)':eval=frame", "-c:a", "pcm_s16le",
                       "-c:v", "libx264", "-preset", "ultrafast", url.path])
        let cache = tempDir.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let fp = MediaEngine.sourceFingerprint(for: url)
        let old = cache.appendingPathComponent("wave_\(fp)_390.json")
        try JSONEncoder().encode([Float](repeating: 0.04, count: 390)).write(to: old)
        XCTAssertNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: MediaEngine.waveformBins(duration: 65)))
        let decoder = try XCTUnwrap(VideoDecoder(url))
        let original = ClipSegment(id: "speech", srcStart: 0, srcEnd: 65, markedDelete: false, tag: "")
        let project = VideoProject(id: UUID(), title: "speech", videoFileName: url.lastPathComponent,
                                   duration: 65, createdAt: Date(), updatedAt: Date(), clips: [original])
        InteractionGate.shared.markActive(duration: 0.7)
        let vm = EditorViewModel(project: project, videoURL: url, source: EditorSource(asset: AVURLAsset(url: url),
                                 decoder: decoder), cacheDir: cache, persist: { _ in })
        defer { vm.teardown() }
        for _ in 0..<100 where vm.isLoadingVideo { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(vm.isLoadingVideo)
        XCTAssertEqual(vm.wavePreview.segments[0]?.max(), 0)
        XCTAssertTrue(vm.waveform.isEmpty)
        vm.currentTime = 31
        XCTAssertTrue(vm.isLoadingVideo)
        for _ in 0..<100 where vm.isLoadingVideo {
            InteractionGate.shared.markActive()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(vm.isLoadingVideo)
        let preview = vm.wavePreview
        let key = preview.index(at: 31)
        let segment = try XCTUnwrap(preview.segments[key])
        let bin = Int(31.08 * preview.binsPerSecond) - key * preview.segmentSize
        XCTAssertGreaterThan(segment[bin], 0.08)
        XCTAssertEqual(segment[bin - 100], 0)
        XCTAssertTrue(vm.waveform.isEmpty)
        XCTAssertFalse(vm.canSmartMark)
        vm.smartMarkWaste()
        XCTAssertEqual(vm.clips, [original])
        for _ in 0..<300 where vm.isAnalyzingWave { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(vm.canSmartMark)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: MediaEngine.waveformBins(duration: 65)), vm.waveform)
        vm.smartMarkWaste()
        XCTAssertTrue(vm.clips.contains(where: { $0.markedDelete }))
        XCTAssertTrue(vm.clips.contains { !$0.markedDelete && $0.srcStart <= 31.0 && $0.srcEnd >= 31.16 })
    }

    @MainActor
    private func captureTimeline(_ vm: EditorViewModel, name: String, toolbar: Bool = false) throws -> NSBitmapImageRep {
        // ImageRenderer can't capture a live Canvas. Host it offscreen.
        let size = CGSize(width: toolbar ? 860 : 520, height: toolbar ? 174 : 132)
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            TimelineTrackView(vm: vm, clock: vm.clock)
            if toolbar {
                TrackToolbarView(vm: vm, isLandscape: true, onCloseEditor: {})
            }
        }.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        return bitmap
    }

    @MainActor
    func testFitAndDeleteRenderAndExportOnlyRetainedSpans() async throws {
        let url = tempDir.appendingPathComponent("fit.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=12",
                       "-f", "lavfi", "-i", "aevalsrc='sin(2*PI*440*t)*(0.5+0.4*sin(10*t))':s=48000:d=12",
                       "-c:v", "libx264", "-g", "10", "-preset", "ultrafast", "-c:a", "aac", url.path])
        let original = try Data(contentsOf: url)
        let project = VideoProject(id: UUID(), title: "fit", videoFileName: url.lastPathComponent,
                                   duration: 12, createdAt: Date(), updatedAt: Date(), clips: [])
        var saved: [ClipSegment] = []
        let vm = EditorViewModel(project: project, videoURL: url,
                                 source: EditorSource(asset: AVURLAsset(url: url), decoder: nil),
                                 cacheDir: tempDir.appendingPathComponent("cache"), persist: { saved = $0 })
        defer { vm.teardown() }
        for _ in 0..<200 where vm.isAnalyzingWave { try await Task.sleep(for: .milliseconds(15)) }
        vm.toggleTimelineFit()
        vm.currentTime = 2
        vm.toggleRangeMark()
        vm.currentTime = 6
        vm.toggleRangeMark()
        XCTAssertTrue(vm.canDeleteImmediately)
        _ = try captureTimeline(vm, name: "Selected mark at right boundary", toolbar: true)
        vm.deleteImmediately()
        XCTAssertFalse(vm.canDeleteImmediately)
        vm.flushPersist()
        XCTAssertEqual(saved.map(\.srcStart), [0, 6])
        XCTAssertEqual(saved.map(\.srcEnd), [2, 12])
        let frame = try captureTimeline(vm, name: "Fit after ripple deletion", toolbar: true)
        let pixel = try XCTUnwrap(frame.colorAt(x: frame.pixelsWide / 4, y: frame.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.redComponent, 0.8)
        let output = try await MediaEngine.exportDirectPassthrough(sourceURL: url, keptClips: saved, outputDir: tempDir,
                                                                  sessionBox: ActiveExportSessionBox()) { _ in }
        let exported = AVURLAsset(url: try XCTUnwrap(output))
        let length = try await exported.load(.duration)
        XCTAssertEqual(length.seconds, 8, accuracy: 0.1)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor
    func testTenMinutePreviewPrioritizesTrimAndLatestSeekWhileFullAnalysisYields() async throws {
        let url = tempDir.appendingPathComponent("priority.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "color=size=96x54:rate=2:duration=600",
                       "-f", "lavfi", "-i", "aevalsrc='sin(2*PI*440*t)*(between(t,301,301.3)+between(t,580,580.2))':s=16000:d=600",
                       "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", url.path])
        let clips = [ClipSegment(id: "end", srcStart: 580, srcEnd: 590, markedDelete: false, tag: ""),
                     ClipSegment(id: "middle", srcStart: 200, srcEnd: 540, markedDelete: false, tag: "")]
        let project = VideoProject(id: UUID(), title: "seek", videoFileName: url.lastPathComponent,
                                   duration: 600, createdAt: Date(), updatedAt: Date(), clips: clips)
        let cache = tempDir.appendingPathComponent("cache")
        InteractionGate.shared.markActive(duration: 0.5)
        let start = ContinuousClock.now
        let vm = EditorViewModel(project: project, videoURL: url,
                                 source: EditorSource(asset: AVURLAsset(url: url), decoder: nil),
                                 cacheDir: cache, persist: { _ in })
        defer { vm.teardown() }
        let preview = vm.wavePreview
        func waitForCenter() async throws {
            for _ in 0..<200 where vm.isLoadingVideo {
                InteractionGate.shared.markActive()
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(vm.isLoadingVideo)
            XCTAssertTrue(vm.isAnalyzingWave)
            XCTAssertFalse(vm.canSmartMark)
            XCTAssertTrue(vm.waveform.isEmpty)
        }
        try await waitForCenter()
        let initial = start.duration(to: .now)
        let end = try XCTUnwrap(preview.segments[preview.index(at: 580)])
        XCTAssertGreaterThan(end.max() ?? 0, 0.5)
        let jump = ContinuousClock.now
        for time in [35.0, 310, 52, 220, 111.1] { vm.currentTime = time }
        try await waitForCenter()
        let seek = jump.duration(to: .now)
        let key = preview.index(at: 301.1)
        let middle = try XCTUnwrap(preview.segments[key])
        let peak = Int(301.1 * preview.binsPerSecond) - key * preview.segmentSize
        XCTAssertGreaterThan(middle[peak], 0.5)
        XCTAssertLessThan(middle[peak - 80], 0.01)
        XCTAssertLessThan(middle[peak + 80], 0.01)
        XCTAssertNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: url, bins: vm.waveformBinCount))
        vm.zoom = 8
        let bitmap = try captureTimeline(vm, name: "Waveform before full analysis")
        // The macOS filmstrip occupies the top of the track. Preserve the
        // original 12 pt distance from the waveform axis and check both halves.
        let center = (18 + Int(TimelineFilmstrip.height) + 132 - 16) / 2
        for row in [center - 12, center + 12] {
            func blue(at point: Int) throws -> CGFloat {
                let color = try XCTUnwrap(bitmap.colorAt(x: point * bitmap.pixelsWide / 520,
                                                         y: bitmap.pixelsHigh * row / 132)?.usingColorSpace(.sRGB))
                return color.blueComponent
            }
            // At 160 pt/s the 300 ms burst runs from x=244 to 292.
            XCTAssertGreaterThan(try blue(at: 278), 0.5)
            XCTAssertLessThan(try blue(at: 220), 0.3)
            XCTAssertLessThan(try blue(at: 318), 0.3)
        }
        vm.currentTime = 0
        XCTAssertFalse(vm.isLoadingVideo, "Returning to a recent segment must not require another seek")
        let timing = XCTAttachment(string: "10 min MP4, first visible segment at 580s: \(initial), jump to 301s: \(seek)")
        timing.name = "Segment latency"
        timing.lifetime = .keepAlways
        add(timing)
        vm.teardown()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(preview.segments.isEmpty)
    }

    func testTenMinuteAudioPreservesIsolatedBurstsWithoutInterpolation() throws {
        let url = tempDir.appendingPathComponent("bursts.mkv")
        try runFFmpeg(["-f", "lavfi", "-i", "color=size=64x64:rate=1:duration=600",
                       "-f", "lavfi", "-i", "aevalsrc='sin(2*PI*440*t)*(between(t,2,2.025)+0.25*between(t,301,301.1)+between(t,599.85,599.9))':s=8000:d=600",
                       "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_s16le", url.path])
        let bins = MediaEngine.waveformBins(duration: 600)
        let wave = MediaEngine.uncachedWaveform(for: url, duration: 600, bins: bins)
        XCTAssertEqual(wave.count, bins)
        guard wave.count == bins else { return }
        let rate = bins / 600
        XCTAssertGreaterThan(wave[2 * rate + 2], 0.85)
        XCTAssertEqual(wave[301 * rate + 5], 0.2375, accuracy: 0.03)
        XCTAssertGreaterThan(wave[599 * rate + Int(0.87 * Double(rate))], 0.85)
        XCTAssertEqual(wave[(2 * rate + 8)..<(301 * rate - 2)].max(), 0)
        XCTAssertEqual(wave[(302 * rate)..<(599 * rate)].max(), 0)
    }

    @MainActor
    func testTimelineTracksNativeAudioAtDifferentZoomLevelsAndAfterTrim() async throws {
        let url = tempDir.appendingPathComponent("levels.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "color=size=64x64:rate=10:duration=65",
                       "-f", "lavfi", "-i", "aevalsrc='sin(2*PI*440*t)*(0.25*between(t,30,30.4)+between(t,31,31.03)+between(t,32,34)*(0.55+0.3*sin(19*t)+0.15*sin(53*t)))':s=48000:d=65",
                       "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", url.path])
        let clip = ClipSegment(id: "levels", srcStart: 29, srcEnd: 35, markedDelete: false, tag: "")
        let project = VideoProject(id: UUID(), title: "test", videoFileName: url.lastPathComponent,
                                   duration: 65, createdAt: Date(), updatedAt: Date(), clips: [clip])
        let cache = tempDir.appendingPathComponent("cache")
        let vm = EditorViewModel(project: project, videoURL: url,
                                 source: EditorSource(asset: AVURLAsset(url: url), decoder: nil),
                                 cacheDir: cache, persist: { _ in })
        defer { vm.teardown() }
        for _ in 0..<300 where vm.isAnalyzingWave { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(vm.canSmartMark)
        XCTAssertEqual(vm.waveform.count, vm.waveformBinCount)
        let rate = Double(vm.waveformBinCount) / 65
        for scale: CGFloat in [10, 20, 160] {
            let frame = CGRect(x: 0, y: 0, width: scale * 6, height: 100)
            let path = TimelineWaveform.path(peaks: vm.waveform, binsPerSecond: rate, sourceStart: 29,
                                             clipX: 0, pointsPerSecond: scale, visible: frame)
            XCTAssertTrue(path.contains(CGPoint(x: 1.2 * scale, y: 55)))
            XCTAssertFalse(path.contains(CGPoint(x: 1.2 * scale, y: 75)))
            XCTAssertTrue(path.contains(CGPoint(x: 2.015 * scale, y: 61)))
            XCTAssertFalse(path.contains(CGPoint(x: 2.5 * scale, y: 52)))
            XCTAssertFalse(path.contains(CGPoint(x: 5.5 * scale, y: 52)))
        }
        vm.currentTime = 3
        vm.zoom = 4
        _ = try captureTimeline(vm, name: "Waveform after trim")

        // Rebuild the display cache from completed PCM, not from an old preview.
        let fp = MediaEngine.sourceFingerprint(for: url)
        let file = MediaEngine.waveURL(in: cache, fingerprint: fp, bins: vm.waveformBinCount)
        try FileManager.default.removeItem(at: file)
        let rebuilt = MediaEngine.loadCachedPCMAndWaveform(cacheDir: cache, sourceURL: url,
                                                          bins: vm.waveformBinCount, duration: 65)
        XCTAssertEqual(rebuilt?.waveform, vm.waveform)
    }

    func testChangingTransportAudioLayoutAndRate() throws {
        let url = tempDir.appendingPathComponent("change.ts")
        var data = Data()
        for (index, rate) in [44100, 48000].enumerated() {
            let part = tempDir.appendingPathComponent("part-\(index).ts")
            try runFFmpeg(["-f", "lavfi", "-i", "color=size=160x90:rate=25:duration=2",
                           "-f", "lavfi", "-i", "sine=frequency=460:sample_rate=\(rate):duration=2",
                           "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
                           "-ac", index == 0 ? "2" : "1", "-output_ts_offset", String(2 * index), part.path])
            data.append(try Data(contentsOf: part))
        }
        try data.write(to: url)
        var samples = [Float](repeating: 0, count: 5 * 48000)
        var count: Int64 = 0
        XCTAssertTrue(SCExtractPCMIntoMappedBuffer(url.path, &samples, 5 * 48000, nil, &count, nil, nil))
        XCTAssertGreaterThan(count, 3 * 48000)
        XCTAssertGreaterThan(samples[(3 * 48000)..<(3 * 48000 + 2000)].max() ?? 0, 0.01)
        let handle = try XCTUnwrap(SCOpen(url.path, true, nil))
        defer { SCClose(handle) }
        var out = [UInt8](repeating: 0, count: 4 * 48000 * 4)
        XCTAssertTrue(SCReadAudio(handle, 0, 4 * 48000, &out))
        XCTAssertTrue(out.suffix(48000 * 4).contains { $0 != 0 })
    }

    func testDecodedExportKeepsPQAndHLGInMain10() async throws {
        for transfer in ["smpte2084", "arib-std-b67"] {
            let url = tempDir.appendingPathComponent(transfer + ".mkv")
            try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=1",
                           "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-colorspace", "bt2020nc",
                           "-x265-params", "colorprim=9:transfer=\(transfer == "smpte2084" ? 16 : 18):colormatrix=9:log-level=error", url.path])
            let input = try XCTUnwrap(VideoDecoder(url))
            XCTAssertTrue(input.info.isPQ || input.info.isHLG)
            var luma = [UInt8](repeating: 0, count: 160 * 90)
            var chroma = [UInt8](repeating: 0, count: 160 * 45)
            XCTAssertTrue(input.readBiPlanar(at: 0.5, yPlane: &luma, yStride: 160,
                                             uvPlane: &chroma, uvStride: 160, width: 160, height: 90))
            XCTAssertGreaterThan(Int(luma.max() ?? 0) - Int(luma.min() ?? 0), 20)
            let output = tempDir.appendingPathComponent(transfer + ".mp4")
            let clip = ClipSegment(id: "hdr", srcStart: 0, srcEnd: 1, markedDelete: false, tag: "")
            try await DecodedExport.write(source: url, clips: [clip], output: output,
                                          session: ActiveExportSessionBox(), progress: { _ in })
            let decoder = try XCTUnwrap(VideoDecoder(output))
            XCTAssertEqual(decoder.info.isPQ, transfer == "smpte2084")
            XCTAssertEqual(decoder.info.isHLG, transfer == "arib-std-b67")
            let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
            let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            XCTAssertEqual(formats.first?.mediaSubType.rawValue, kCMVideoCodecType_HEVC)
            XCTAssertNotNil(decoder.image(at: 0.5, maxSize: 160))
        }
    }
}

extension DecoderAndLoaderTests {
    func testMappedPCMReplacementAndCappedExtraction() async throws {
        let video = tempDir.appendingPathComponent("long-audio.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:duration=1",
                       "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2",
                       "-c:v", "libx264", "-c:a", "aac", video.path])
        let url = tempDir.appendingPathComponent("sample.pcm")
        let old = try XCTUnwrap(MappedPCMFile(createAt: url, sampleCount: 96000))
        for native in [true, false] {
            let file = try XCTUnwrap(MappedPCMFile(createAt: url, sampleCount: 24000))
            let stale = url.appendingPathExtension("stale")
            old.publishReady(at: stale, fingerprint: "old")
            XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
            old.mutableSamples?[95000] = 0.25
            XCTAssertEqual(old.samples[95000], 0.25)
            let context = try XCTUnwrap(PCMStreamContext(mapped: file, initialValidSamples: 0))
            let ready = url.appendingPathExtension("ready")
            if native {
                let result = await MediaEngine.streamNativePCMAndWaveform(for: video, duration: 0.5,
                    bins: 100, context: context, waveFile: nil, readyMarkerURL: ready, fingerprint: "native")
                XCTAssertTrue(result.completed)
                XCTAssertEqual(result.waveform.count, 100)
            } else {
                let ok = await MediaEngine.streamDecodedPCM(url: video, context: context,
                    readyMarkerURL: ready, fingerprint: "decoder")
                XCTAssertTrue(ok)
            }
            XCTAssertEqual(context.validSampleCount, 24000)
            XCTAssertEqual(try Data(contentsOf: ready), Data((native ? "native" : "decoder").utf8))
        }
    }

    func testDecoderChecksInvalidRequestsAndHonorsSDMatrixOnHDVideo() throws {
        let input = tempDir.appendingPathComponent("601.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "color=red:size=1280x720:rate=5:duration=1",
                       "-c:v", "libx264", "-colorspace", "smpte170m", "-color_range", "pc", input.path])
        var info = SCMediaInfo()
        let handle = try XCTUnwrap(SCOpen(input.path, false, &info))
        defer { SCClose(handle) }
        XCTAssertTrue(info.isHD)
        XCTAssertFalse(info.uses709Matrix)
        XCTAssertTrue(info.isFullRange)
        XCTAssertTrue(SCNextVideoKeyframe(handle, .nan).isNaN)
        var packet = SCMediaPacket()
        packet.size = 100
        XCTAssertEqual(SCReadPacket(nil, &packet), -1)
        XCTAssertEqual(packet.size, 0)
        var data = [UInt8](repeating: 0, count: 128)
        XCTAssertFalse(SCReadVideo(handle, 0, &data, 4, 4, 8))
        XCTAssertFalse(SCReadVideo(handle, .infinity, &data, 4, 4, 16))
        var uv = data
        XCTAssertFalse(SCReadVideoBiPlanar(handle, 0, false, &data, 8, &uv, 8, 3, 4))
    }
}

extension DecoderAndLoaderTests {
    @MainActor
    func testPortraitHEVCPreviewResumesAfterInterruptionWithinBudget() async throws {
        let base = tempDir.appendingPathComponent("landscape.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=384x216:rate=30:duration=7",
                       "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error",
                       "-tag:v", "hvc1", base.path])
        for angle in ["90", "270"] {
            let file = tempDir.appendingPathComponent(angle + ".mp4")
            try runFFmpeg(["-display_rotation", angle, "-i", base.path, "-c", "copy", file.path])
            let asset = AVURLAsset(url: file)
            let clip = ClipSegment(id: angle, srcStart: 0, srcEnd: 7, markedDelete: false, tag: "")
            let preview = MobileScrubPreview(backgroundAllowed: { true })
            preview.prepare(at: 0, asset: asset)
            for _ in 0..<300 where !preview.hasCachedFrame(at: 0.25, in: clip) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(preview.hasCachedFrame(at: 0.25, in: clip))
            preview.endScrub()
            preview.prepare(at: 1, asset: asset)
            for _ in 0..<500 where !preview.hasCachedFrame(at: 6.4, in: clip) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(preview.hasCachedFrame(at: 6.4, in: clip))
            preview.show(4, in: clip, asset: asset) { _ in XCTFail("Expected cached frame") }
            let image = try XCTUnwrap(preview.layer.contents) as! CGImage
            XCTAssertLessThan(image.width, image.height)
            XCTAssertLessThanOrEqual(preview.cachedBytes, MobileScrubPreview.byteLimit)
            preview.reset()
            XCTAssertEqual(preview.cachedBytes, 0)
        }
    }
}

#if SPEEDCUT_PREVIEW_GATE
// 只在独立的优化构建中计时，不把 TSan 插桩开销混入换帧基线。
extension DecoderAndLoaderTests {
    func testHEVCScrubRetainsBFrames() throws {
        let file = tempDir.appendingPathComponent("long-gop.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=10",
                       "-c:v", "libx265", "-x265-params", "log-level=error:pools=4:scenecut=0",
                       "-preset", "ultrafast", "-tag:v", "hvc1", "-g", "250", "-bf", "3", file.path])
        let decoder = try XCTUnwrap(VideoDecoder(file, scrubOnly: true))
        var timestamps = Set<Double>()
        for frame in 30..<210 {
            _ = try XCTUnwrap(decoder.image(at: Double(frame) / 30, maxSize: 768))
            timestamps.insert(decoder.frameTime)
        }
        XCTAssertEqual(timestamps.count, 180)
    }

    // 同一实例经过多次长距离甩滑，再按原速度折返。跟踪像素，不能用解码回调次数代替。
    @MainActor
    func testLongSwipeAudit() async throws {
        let file = tempDir.appendingPathComponent("long.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=120",
                       "-c:v", "libx264", "-crf", "33", "-preset", "ultrafast", "-g", "180",
                       "-bf", "2", "-threads", "6", file.path])
        let asset = AVURLAsset(url: file)
        let preview = MobileScrubPreview(backgroundAllowed: { true })
        defer { preview.reset() }
        preview.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        let clip = ClipSegment(id: "all", srcStart: 0, srcEnd: 120, markedDelete: false, tag: "")
        preview.prepare(at: 10, asset: asset)
        try await Task.sleep(for: .seconds(2))
        var position = 10.0, sign = 1.0
        let steps = [0.075, 0.25, 0.6, 1.3, 2.3, 4.2, 0.075, 0.05, 0.6, 1.3, 2.3, 4.2, 0.05]
        for (pass, step) in steps.enumerated() {
            var last = try renderedPixels(preview.layer)
            var hits = 0, changes = 0, repeats = 0, worst = 0, fallback = 0, peak = 0, timely = 0
            let begin = CACurrentMediaTime()
            for tick in 1...120 {
                if !(1...119).contains(position + step * sign) { sign *= -1 }
                position += step * sign
                InteractionGate.shared.markActive()
                if preview.hasCachedFrame(at: position, in: clip) { hits += 1 }
                preview.show(position, in: clip, asset: asset) { _ in fallback += 1 }
                let left = begin + Double(tick) / 120 - CACurrentMediaTime()
                if left > 0 { try await Task.sleep(nanoseconds: UInt64(left * 1e9)) }
                let image = try renderedPixels(preview.layer)
                if image == last {
                    repeats += 1
                    worst = max(worst, repeats)
                } else {
                    changes += 1
                    repeats = 0
                }
                if let time = preview.displayedTime, abs(time - position) < max(0.1, step * 5) { timely += 1 }
                peak = max(peak, preview.cachedBytes)
                last = image
            }
            print("STRESS pass=\(pass) step=\(step) changed=\(changes) hits=\(hits) worst=\(worst) near=\(timely) fallback=\(fallback) peak=\(peak)")
            XCTAssertLessThanOrEqual(peak, MobileScrubPreview.byteLimit)
            XCTAssertEqual(fallback, 0)
            XCTAssertGreaterThanOrEqual(changes, step < 0.25 ? 90 : 30, "pass \(pass)")
            XCTAssertLessThan(worst, 12, "pass \(pass)")
        }
    }

    @MainActor
    func testMobileScrub120() async throws {
        let normal = tempDir.appendingPathComponent("normal.mp4")
        let portrait = tempDir.appendingPathComponent("portrait.mp4")
        let hevc = tempDir.appendingPathComponent("hevc.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=960x540:rate=30:duration=24",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "180", "-bf", "0", normal.path])
        try runFFmpeg(["-display_rotation", "90", "-i", normal.path, "-c", "copy", portrait.path])
        try runFFmpeg(["-i", normal.path, "-c:v", "libx265", "-x265-params", "log-level=error:pools=4",
                       "-preset", "ultrafast", "-tag:v", "hvc1", "-g", "180", "-bf", "0", hevc.path])
        let clip = ClipSegment(id: "track", srcStart: 0, srcEnd: 24, markedDelete: false, tag: "")
        for file in [normal, portrait, hevc] {
            let asset = AVURLAsset(url: file)
            let preview = MobileScrubPreview(backgroundAllowed: { true })
            defer { preview.reset() }
            preview.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
            preview.prepare(at: 9, asset: asset)
            try await Task.sleep(for: .seconds(2))
            for (phase, start, step) in [("back", 9.0, -0.075), ("forward", 0.0, 0.075), ("hot", 9.0, 0.05)] {
                let label = "\(file.lastPathComponent) \(phase)"
                var last = try renderedPixels(preview.layer)
                var changed = 0, hits = 0, streak = 0, longest = 0, late = 0
                var peak = preview.cachedBytes
                let begin = CACurrentMediaTime()
                for tick in 1...120 {
                    let pos = start + Double(tick) * step
                    if preview.hasCachedFrame(at: pos, in: clip) { hits += 1 }
                    preview.show(pos, in: clip, asset: asset) { _ in XCTFail("Player fallback: \(label)") }
                    let wait = begin + Double(tick) / 120 - CACurrentMediaTime()
                    if wait > 0 {
                        try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                    } else { late += 1 }
                    let current = try renderedPixels(preview.layer)
                    if last != current {
                        changed += 1
                        streak = 0
                    } else {
                        streak += 1
                        longest = max(longest, streak)
                    }
                    last = current
                    peak = max(peak, preview.cachedBytes)
                }
                let elapsed = CACurrentMediaTime() - begin
                print("SCRUB120 \(label) changed=\(changed) hits=\(hits) longestRepeat=\(longest) late=\(late) peak=\(peak) elapsed=\(elapsed)")
                XCTAssertGreaterThanOrEqual(changed, 110, label)
                XCTAssertGreaterThanOrEqual(hits, 110, label)
                XCTAssertLessThanOrEqual(longest, 2, label)
                XCTAssertLessThanOrEqual(late, 10, label)
                XCTAssertLessThan(elapsed, 1.1, label)
                XCTAssertLessThanOrEqual(peak, 64 * 1024 * 1024, label)
                let image = try XCTUnwrap(preview.layer.contents) as! CGImage
                XCTAssertEqual(max(image.width, image.height), 768, label)
                XCTAssertEqual(image.width < image.height, file == portrait, label)
            }
        }
    }

    @MainActor
    func testMobileScrubReusesDisplayedFrames() async throws {
        let url = tempDir.appendingPathComponent("return.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=960x540:rate=30:duration=6",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "180", "-bf", "0", url.path])
        let asset = AVURLAsset(url: url)
        let preview = MobileScrubPreview(backgroundAllowed: { true })
        defer { preview.reset() }
        let clip = ClipSegment(id: "fine", srcStart: 0, srcEnd: 6, markedDelete: false, tag: "")
        preview.prepare(at: 0, asset: asset)
        for _ in 0..<300 where !preview.hasCachedFrame(at: 1.95, in: clip) {
            try await Task.sleep(for: .milliseconds(10))
        }
        var images: [Int: CGImage] = [:]
        for _ in 0..<60 {
            for i in 0...78 {
                let key = min(i, 78 - i)
                let time = Double(key) / 20
                XCTAssertTrue(preview.hasCachedFrame(at: time, in: clip))
                preview.show(time, in: clip, asset: asset) { _ in XCTFail("Unexpected player seek") }
                let image = try XCTUnwrap(preview.layer.contents) as! CGImage
                if let previous = images[key] {
                    guard previous === image else { return XCTFail("Reconverted frame at \(time)") }
                } else { images[key] = image }
                XCTAssertLessThanOrEqual(preview.cachedBytes, 64 * 1024 * 1024)
            }
        }
        XCTAssertEqual(Set(images.values.map { ObjectIdentifier($0) }).count, 40)
    }
}
#endif
