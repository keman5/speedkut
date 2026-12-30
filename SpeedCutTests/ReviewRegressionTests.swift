#if SPEEDCUT_REVIEW
import AVFoundation
import Combine
import SwiftUI
import XCTest
@testable import SpeedCutMac

/// Run on disposable files only. Every assertion describes the required behavior.
@MainActor
final class ReviewRegressionTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("media", isDirectory: true) }
    private var source: URL { folder.appendingPathComponent("sample.mp4") }
    private var jobs: URL { root.appendingPathComponent("jobs") }

    override func setUp() async throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try fm.removeItem(at: root)
    }

    private func store() -> ProjectStore {
        ProjectStore(documentsDirectory: root.appendingPathComponent("Documents"),
                     cachesDirectory: root.appendingPathComponent("Caches"))
    }

    private func ffmpeg(_ arguments: [String]) throws {
        let process = Process()
        let tool = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { fm.isExecutableFile(atPath: $0) }
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(tool))
        process.arguments = ["-v", "error", "-nostdin"] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func movie(_ url: URL, video: String = "testsrc2=size", seconds: Int = 4,
                       size: String = "320x180", codec: String = "libx264") throws {
        var args = ["-f", "lavfi", "-i",
                    "\(video)=\(size):rate=30:duration=\(seconds)",
                    "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=\(seconds)",
                    "-c:v", codec, "-preset", "ultrafast", "-g", "60", "-bf", "0", "-c:a", "aac"]
        if codec == "libx265" { args += ["-tag:v", "hvc1", "-x265-params", "log-level=error"] }
        try ffmpeg(args + [url.path])
    }

    private func clip(_ start: Double, _ end: Double) -> ClipSegment {
        ClipSegment(id: ClipSegment.newID(), srcStart: start, srcEnd: end, markedDelete: false, tag: "")
    }

    private func editor(_ clips: [ClipSegment]) throws -> EditorViewModel {
        let lastClip = try XCTUnwrap(clips.last)
        let project = VideoProject(id: UUID(), title: "sample", videoFileName: source.lastPathComponent,
                                   duration: lastClip.srcEnd, sourceFingerprint: ExportSourceIdentity.fingerprint(for: source),
                                   createdAt: Date(), updatedAt: Date(), clips: clips)
        return EditorViewModel(project: project, videoURL: source,
                               source: EditorSource(asset: AVURLAsset(url: source), decoder: nil), persist: { _ in })
    }

    private func load(_ store: ProjectStore) async throws -> VideoProject {
        try movie(source)
        try await store.selectFolder(folder)
        return try XCTUnwrap(store.projects.first)
    }

    private func finish(_ manager: ExportManager) async throws -> ExportJob {
        for _ in 0..<500 {
            if let job = manager.jobs.first, job.status != .queued && job.status != .running { return job }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Export timed out")
        return try XCTUnwrap(manager.jobs.first)
    }

    func testOverviewReusesWaveformFor120PlayheadSteps() throws {
        let vm = try editor([clip(0, 3600)])
        defer { vm.teardown() }
        let peaks = (0..<vm.waveformBinCount).map { Float($0 % 257) / 256 }
        vm.setWaveformForTesting(peaks)
        vm.toggleTimelineFit()
        XCTAssertTrue(vm.fitsTimeline)
        let size = CGSize(width: 960, height: 180)
        let host = NSHostingView(rootView: TimelineTrackView(vm: vm, clock: vm.clock)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        func draw() {
            host.layoutSubtreeIfNeeded()
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
        draw()
        let cache = vm.waveformCache
        XCTAssertEqual(cache.buildCount, 1)
        var samples = [Double]()
        for step in 1...120 {
            let start = CACurrentMediaTime()
            vm.currentTime = Double(step) * 15
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            samples.append((CACurrentMediaTime() - start) * 1000)
            // Force a pixel readback separately: copying the bitmap is not playback work.
            draw()
        }
        let p99 = samples.sorted()[118]
        print("Overview steps=120 bins=\(peaks.count) builds=\(cache.buildCount) p99_ms=\(p99)")
        XCTAssertLessThan(p99, 2)
        XCTAssertEqual(cache.buildCount, 1)
        let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.redComponent, 0.8)
        vm.setWaveformForTesting(Array(repeating: 0, count: peaks.count))
        draw()
        XCTAssertEqual(cache.buildCount, 2)
        vm.clips = [clip(0, 900), clip(1800, 3600)]
        draw()
        XCTAssertEqual(cache.buildCount, 4)
        vm.toggleTimelineFit()
        draw()
        XCTAssertGreaterThan(cache.buildCount, 4)
    }

    func testCoverReusesPixelsAndRejectsStaleContent() async throws {
        let library = store()
        let project = try await load(library)
        let url = try XCTUnwrap(library.coverURL(for: project))
        let cache = ProjectCoverCache()
        let request = ProjectCoverCache.Request(url: url, fingerprint: project.sourceFingerprint)
        let initial = await cache.image(for: request)
        let image = try XCTUnwrap(initial)
        XCTAssertLessThanOrEqual(max(image.width, image.height), 480)
        let repeated = await cache.image(for: request)
        XCTAssertTrue(image === repeated)
        let replacement = root.appendingPathComponent("portrait.mp4")
        try movie(replacement, size: "180x320")
        let written = await MediaEngine.shared.writeCover(for: replacement, duration: 4, to: url)
        XCTAssertTrue(written)
        let changed = ProjectCoverCache.Request(url: url, fingerprint: MediaEngine.sourceFingerprint(for: replacement))
        let reloaded = await cache.image(for: changed)
        let portrait = try XCTUnwrap(reloaded)
        XCTAssertGreaterThan(portrait.height, portrait.width)
        try fm.removeItem(at: url)
        await cache.invalidate(url)
        let missing = await cache.image(for: changed)
        XCTAssertNil(missing)
    }

    func testPlayheadIgnoresNonFiniteTime() {
        let clock = PlayheadClock()
        clock.set(3.5)
        for bad in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            clock.set(bad)
            XCTAssertEqual(clock.currentTime, 3.5)
        }
    }

    func testExternalSidecarSurvivesCopyExport() async throws {
        let library = store()
        let project = try await load(library)
        let unrelated = folder.appendingPathComponent("sample_v1.json")
        let original = Data(#"{"camera":"A"}"#.utf8)
        try original.write(to: unrelated)
        let manager = ExportManager(jobsRootDir: jobs)
        manager.attachStore(library)
        await manager.enqueue(project: project, sourceURL: source, keptClips: [clip(0, 2)],
                              destination: .originalFolder(folder), deleteOriginalAfterExport: false)
        let result = try await finish(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(try Data(contentsOf: unrelated), original, "An unrelated JSON file was replaced")
        let output = folder.appendingPathComponent(try XCTUnwrap(result.outputFileName))
        XCTAssertTrue(fm.fileExists(atPath: output.path))
        XCTAssertNotEqual(MediaEngine.splitPointsURL(for: output), unrelated)
    }

    func testRenamePreservesExternalSidecars() async throws {
        let library = store()
        let project = try await load(library)
        let old = MediaEngine.splitPointsURL(for: source)
        let target = folder.appendingPathComponent("other.json")
        let bytes = Data("external".utf8)
        try bytes.write(to: old)
        try bytes.write(to: target)
        library.rename(project.id, to: "other")
        XCTAssertEqual(try Data(contentsOf: old), bytes)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(library.projects.first?.videoFileName, "other (2).mp4")
    }

    func testRenameMovesOwnedSidecar() async throws {
        let library = store()
        let project = try await load(library)
        library.toggleCompleted(project.id)
        library.rename(project.id, to: "new")
        let video = folder.appendingPathComponent("new.mp4")
        XCTAssertEqual(MediaEngine.splitDocument(for: video)?.title, "new")
        XCTAssertFalse(fm.fileExists(atPath: MediaEngine.splitPointsURL(for: source).path))
    }

    func testReplacementBeforeEnqueueCannotOverwriteNewSource() async throws {
        let library = store()
        let project = try await load(library)
        let old = try XCTUnwrap(ExportSourceIdentity.capture(for: source))
        let replacement = root.appendingPathComponent("other.mp4")
        try movie(replacement, video: "smptebars=size")
        let bytes = try Data(contentsOf: replacement)
        try bytes.write(to: source, options: .atomic)
        XCTAssertFalse(old.matches(url: source))
        let manager = ExportManager(jobsRootDir: jobs)
        manager.attachStore(library)
        let queued = await manager.enqueue(project: project, sourceURL: source, keptClips: [clip(0, 2)],
                                           destination: .originalFolder(folder), deleteOriginalAfterExport: true)
        if queued != nil {
            let result = try await finish(manager)
            XCTAssertNotEqual(result.status, .completed, "Old project approved a new source")
        }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        if let backup = library.trashedProjects.first {
            XCTAssertEqual(try Data(contentsOf: library.trashedVideoURL(for: backup)), bytes)
            XCTFail("The replacement movie was moved to trash")
        }
    }

    func testDottedNameAndQuietSpeech() throws {
        XCTAssertEqual(MediaEngine.nextVersionedURL(in: folder, baseFileName: "录制 2026.12.30").lastPathComponent,
                       "录制 2026.12.30.mp4")
        var levels = [Float](repeating: 0.05, count: 60)
        levels[0] = 0.95
        levels.append(contentsOf: repeatElement(0, count: 40))
        let ranges = MediaEngine.detectSilentRanges(waveform: levels, duration: 5)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(try XCTUnwrap(ranges.first).0, 3, accuracy: 0.01)
        XCTAssertFalse(MediaDiskSpace.permits(Int64.max, in: folder))
    }

    func testDamagedAACPacketProtectsGapAndContinues() throws {
        try movie(source)
        let probe = Process(), pipe = Pipe()
        let tool = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].first { fm.isExecutableFile(atPath: $0) }
        probe.executableURL = URL(fileURLWithPath: try XCTUnwrap(tool))
        probe.arguments = ["-v", "error", "-select_streams", "a:0", "-show_entries",
                           "packet=pos,size", "-of", "json", source.path]
        probe.standardOutput = pipe
        try probe.run()
        let json = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        let packets = try XCTUnwrap(result["packets"] as? [[String: Any]])
        let packet = try XCTUnwrap(packets.dropFirst(90).first)
        let pos = try XCTUnwrap(Int(packet["pos"] as? String ?? ""))
        let size = try XCTUnwrap(Int(packet["size"] as? String ?? ""))
        var data = try Data(contentsOf: source)
        data.resetBytes(in: pos..<(pos + size))
        try data.write(to: source)
        let peaks = MediaEngine.uncachedWaveform(for: source, duration: 4, bins: 400)
        XCTAssertEqual(peaks.count, 400)
        XCTAssertTrue(peaks.dropFirst(180).prefix(20).contains(1))
        XCTAssertTrue(peaks.suffix(60).contains { $0 > 0.1 && $0 < 1 })
    }

    func testIdenticalReplacementRetainsEdit() async throws {
        let library = store()
        try movie(source)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        try await library.selectFolder(folder)
        let project = try XCTUnwrap(library.projects.first)
        library.updateClips(projectID: project.id, clips: [clip(1, 3)])
        try Data(contentsOf: source).write(to: source, options: .atomic)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let reopened = store()
        try await reopened.selectFolder(folder)
        let item = try XCTUnwrap(reopened.projects.first)
        XCTAssertNotEqual(item.sourceFingerprint, project.sourceFingerprint)
        XCTAssertEqual(item.id, project.id)
        XCTAssertEqual(item.clips.first?.srcStart, 1)
        XCTAssertEqual(item.clips.first?.srcEnd, 3)
    }

    func testSameMetadataReplacementInvalidatesEditsAndMedia() async throws {
        let library = store()
        try movie(source)
        let replacement = root.appendingPathComponent("new.mp4")
        try movie(replacement, video: "smptebars=size")
        let a = try Data(contentsOf: source)
        let b = try Data(contentsOf: replacement)
        let length = max(a.count, b.count)
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        func install(_ bytes: Data) throws {
            var padded = bytes
            padded.count = length
            try padded.write(to: source, options: .atomic)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        }
        try install(a)
        try await library.selectFolder(folder)
        let project = try XCTUnwrap(library.projects.first)
        library.updateClips(projectID: project.id, clips: [clip(1, 3)])
        let cache = library.projectCacheDir(for: project)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let key = MediaEngine.sourceFingerprint(for: source)
        let stamp = PreExportCache.sourceStamp(for: source)
        try JSONEncoder().encode([Float(0.75)]).write(to: MediaEngine.waveURL(in: cache, fingerprint: key, bins: 1))
        XCTAssertNotNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: source, bins: 1))
        try install(b)
        XCTAssertNotEqual(PreExportCache.sourceStamp(for: source), stamp)
        XCTAssertNil(MediaEngine.loadCachedWaveform(cacheDir: cache, sourceURL: source, bins: 1))
        let reopened = store()
        try await reopened.selectFolder(folder)
        let item = try XCTUnwrap(reopened.projects.first)
        XCTAssertFalse(item.hasEditedSpans, "Old 1...3 s edit attached to a different 4 s movie")
        let backups = root.appendingPathComponent("Documents/ClipFlow/EditBackups")
        let file = try XCTUnwrap(fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode(VideoProject.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.clips.first?.srcStart, 1)
        XCTAssertEqual(saved.clips.first?.srcEnd, 3)
    }

    func testLegacyMigrationWhenOtherFolderScannedFirst() async throws {
        let library = store()
        var legacy = try await load(library)
        legacy.folderKey = nil
        legacy.clips = [clip(1, 3)]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([legacy]).write(to: library.rootDir.appendingPathComponent("projects.json"))
        let other = root.appendingPathComponent("copy", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: other.appendingPathComponent(source.lastPathComponent))
        let reopened = store()
        XCTAssertEqual(reopened.selectedFolderURL?.standardizedFileURL, folder.standardizedFileURL)
        try await reopened.selectFolder(other)
        XCTAssertNotEqual(reopened.projects.first?.id, legacy.id)
        try await reopened.selectFolder(folder)
        XCTAssertEqual(reopened.projects.first?.clips, legacy.clips)
    }

    func testBatchLatency() throws {
        // No subscriber or pre-export cache. Measure synchronous editing work alone.
        for size in [50, 250, 500, 1000] {
            let vm = try editor((0..<size).map { clip(Double($0), Double($0 + 1)) })
            defer { vm.teardown() }
            vm.invertAllMarks()
            var timings = [Double]()
            for _ in 0..<10 {
                let start = CACurrentMediaTime()
                vm.invertAllMarks()
                timings.append((CACurrentMediaTime() - start) * 1000)
            }
            timings.sort()
            let median = (timings[4] + timings[5]) / 2
            print("invertAllMarks clips=\(size) median_ms=\(median) max_ms=\(timings[9])")
            XCTAssertLessThan(median, 1000.0 / 120, "Main thread blocked for a frame with \(size) clips")
        }
    }

    func testClampedTrimDoesNotChangeHistory() throws {
        let vm = try editor([clip(0, 0.5), clip(0.5, 3)])
        defer { vm.teardown() }
        let before = vm.clips
        vm.beginTrimBoundary()
        vm.trimBoundary(at: 0, to: 0.25)
        vm.endTrimBoundary()
        XCTAssertEqual(vm.clips, before)
        XCTAssertEqual(vm.undoStack.count, 0)
    }

    func testBatchChangesPublishOnce() throws {
        let vm = try editor((0..<50).map { clip(Double($0), Double($0 + 1)) })
        defer { vm.teardown() }
        var writes = 0
        var durations = Set<Double>()
        let handle = vm.$clips.dropFirst().sink { clips in
            writes += 1
            durations.insert(clips.reduce(0) { $0 + $1.duration })
        }
        defer { handle.cancel() }
        vm.invertAllMarks()
        XCTAssertEqual(writes, 1, "invert")
        writes = 0
        vm.clearAllMarks()
        XCTAssertEqual(writes, 1, "clear")
        writes = 0
        vm.mergeAdjacentClips(at: 0)
        XCTAssertEqual(writes, 1, "merge")
        XCTAssertEqual(durations, [50], "Intermediate timeline escaped to observers")
    }

    func testManifestFailureIsDistinctFromSourceFailure() async throws {
        try movie(source)
        try fm.createDirectory(at: jobs.appendingPathComponent("jobs.json"), withIntermediateDirectories: true)
        let manager = ExportManager(jobsRootDir: jobs)
        let vm = try editor([clip(0, 4)])
        defer { vm.teardown() }
        await vm.startExport(to: .originalFolder(folder), manager: manager) { XCTFail("Editor closed") }
        XCTAssertTrue(manager.jobs.isEmpty)
        XCTAssertNotNil(vm.toastMessage)
        XCTAssertNotEqual(vm.toastMessage, L10n.t("export.error.source_unavailable"))
    }

    func testHEVCPreviewKeepsDetail() async throws {
        try movie(source, size: "1280x720", codec: "libx265")
        let asset = AVURLAsset(url: source)
        let preview = MobileScrubPreview(backgroundAllowed: { true })
        defer { preview.reset() }
        let span = clip(0, 4)
        preview.prepare(at: 0, asset: asset)
        for _ in 0..<500 where !preview.hasCachedFrame(at: 1, in: span) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(preview.hasCachedFrame(at: 1, in: span))
        preview.show(1, in: span, asset: asset) { _ in XCTFail("Unexpected fallback") }
        let contents = try XCTUnwrap(preview.layer.contents) as AnyObject
        guard CFGetTypeID(contents) == CGImage.typeID else { return XCTFail("Expected a decoded image") }
        let image = contents as! CGImage
        XCTAssertGreaterThanOrEqual(max(image.width, image.height), 768)
    }
}

extension ReviewRegressionTests {
    func testNativeDelayedAudioAndStreamingTail() async throws {
        let file = root.appendingPathComponent("delayed.mov")
        try ffmpeg(["-f", "lavfi", "-i", "color=size=96x64:rate=10:duration=17",
                    "-itsoffset", "15", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
                    "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_s16le", file.path])
        let pcm = try XCTUnwrap(MappedPCMFile(createAt: root.appendingPathComponent("tail.pcm"),
                                              sampleCount: 18 * 48000))
        let context = try XCTUnwrap(PCMStreamContext(mapped: pcm, initialValidSamples: 0))
        let result = await MediaEngine.streamNativePCMAndWaveform(for: file, duration: 17, bins: 1700,
            context: context, waveFile: nil, readyMarkerURL: nil, fingerprint: "tail")
        XCTAssertTrue(result.completed)
        let onset = try XCTUnwrap(pcm.samples.firstIndex { abs($0) > 0.01 })
        XCTAssertEqual(Double(onset) / 48000, 15, accuracy: 0.002)
        let engine = ScrubAudioEngine(sourceURL: file)
        defer { engine.teardown() }
        XCTAssertNotNil(engine.loadStreaming(context: context))
        XCTAssertFalse(engine.hasSamples(at: 16.99))
        engine.finishStreaming(context, duration: 17)
        XCTAssertTrue(engine.hasSamples(at: 16.99))
        XCTAssertFalse(engine.hasSamples(at: 17.5))
        XCTAssertLessThan(context.validSampleCount, pcm.samples.count)
    }

    func testEngineRecoversAfterInterruptedStart() throws {
        let pcm = try XCTUnwrap(MappedPCMFile(createAt: root.appendingPathComponent("restart.pcm"),
                                              sampleCount: 48000))
        let context = try XCTUnwrap(PCMStreamContext(mapped: pcm, initialValidSamples: 48000))
        let engine = ScrubAudioEngine(sourceURL: source)
        defer { engine.teardown() }
        engine.rejectStartForTesting = true
        XCTAssertFalse(engine.load(context: context))
        XCTAssertFalse(engine.hasSamples(at: 0.5))
        engine.rejectStartForTesting = false
        engine.ensureRunning()
        XCTAssertTrue(engine.hasSamples(at: 0.5))
        engine.setInterrupted(true)
        XCTAssertFalse(engine.hasSamples(at: 0.5))
        engine.rejectStartForTesting = true
        engine.setInterrupted(false)
        XCTAssertFalse(engine.hasSamples(at: 0.5))
        engine.rejectStartForTesting = false
        engine.setInterrupted(false)
        XCTAssertTrue(engine.hasSamples(at: 0.5))
        engine.setInterrupted(true)
        engine.rejectStartForTesting = true
        engine.recoverAudio()
        XCTAssertFalse(engine.hasSamples(at: 0.5))
        engine.rejectStartForTesting = false
        engine.recoverAudio()
        XCTAssertTrue(engine.hasSamples(at: 0.5))
        engine.stopForTesting()
        XCTAssertFalse(engine.hasSamples(at: 0.5))
    }

    func testSilentProxyRestoresOriginalAfterEngineStop() async throws {
        try movie(source)
        let proxy = root.appendingPathComponent("silent.mp4")
        try ffmpeg(["-i", source.path, "-an", "-c:v", "copy", proxy.path])
        let vm = try editor([clip(0, 2), clip(2, 4)])
        defer { vm.teardown() }
        let pcm = try XCTUnwrap(MappedPCMFile(createAt: root.appendingPathComponent("audio.pcm"),
                                              sampleCount: 4 * 48000))
        let context = try XCTUnwrap(PCMStreamContext(mapped: pcm, initialValidSamples: 4 * 48000))
        let engine = vm.installPlaybackFixture(proxy: proxy, context: context)
        XCTAssertTrue(vm.isUsingProxy)
        vm.togglePlay()
        XCTAssertTrue(vm.player.isMuted)
        engine.stopForTesting()
        vm.tickPlaybackForTesting()
        XCTAssertFalse(vm.isUsingProxy)
        XCTAssertFalse(vm.player.isMuted)
        XCTAssertTrue(vm.isPlaying)
        let asset = try XCTUnwrap(vm.player.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertFalse(tracks.isEmpty)
    }

    func testReplayWaitsForSeekBeforeAdvancing() async throws {
        try movie(source)
        let vm = try editor([clip(0, 0.4), clip(1, 1.4), clip(2, 2.4)])
        defer { vm.teardown() }
        let landed = await vm.player.seek(to: CMTime(seconds: 3.5, preferredTimescale: 600),
                                          toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(landed)
        vm.togglePlay()
        for _ in 0..<5 { vm.tickPlaybackForTesting() }
        XCTAssertEqual(vm.activeClipIndex, 0)
        XCTAssertTrue(vm.isPlaying)
        XCTAssertEqual(vm.currentTime, 0, accuracy: 0.001)
    }

    func testAudioStartsAtPresentationTimeAfterLongGap() throws {
        let file = root.appendingPathComponent("delayed.mkv")
        try ffmpeg(["-f", "lavfi", "-i", "color=size=96x64:rate=10:duration=17",
                    "-itsoffset", "15", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
                    "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_s16le", file.path])
        let probe = Process()
        let tool = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].first { fm.isExecutableFile(atPath: $0) }
        probe.executableURL = URL(fileURLWithPath: try XCTUnwrap(tool))
        probe.arguments = ["-v", "error", "-select_streams", "a:0", "-show_entries", "packet=pts_time",
                           "-of", "csv=p=0", file.path]
        let output = Pipe()
        probe.standardOutput = output
        try probe.run()
        let start = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        probe.waitUntilExit()
        XCTAssertEqual(probe.terminationStatus, 0)
        let firstPacket = try XCTUnwrap(start.split(separator: "\n").first)
        let pts = try XCTUnwrap(Double(firstPacket))
        XCTAssertEqual(pts, 15)
        var pcm = [Float](repeating: 0, count: 17 * 48000)
        var count: Int64 = 0
        XCTAssertTrue(SCExtractPCMIntoMappedBuffer(file.path, &pcm, Int64(pcm.count), nil, &count, nil, nil))
        let onset = try XCTUnwrap(pcm.firstIndex { abs($0) > 0.01 })
        XCTAssertEqual(Double(onset) / 48000, pts, accuracy: 0.002)
        let wave = MediaEngine.uncachedWaveform(for: file, duration: 17, bins: 1700)
        let firstPeak = try XCTUnwrap(wave.firstIndex { $0 > 0.1 })
        XCTAssertEqual(firstPeak, Int(pts * 100), accuracy: 1)
    }

    func testReturningToEvictedPageRefillsCache() async throws {
        let original = root.appendingPathComponent("horizontal.mp4")
        try movie(original, seconds: 18, size: "640x360")
        try ffmpeg(["-display_rotation", "90", "-i", original.path, "-c", "copy", source.path])
        let preview = MobileScrubPreview(backgroundAllowed: { true })
        defer { preview.reset() }
        let asset = AVURLAsset(url: source)
        let span = clip(0, 18)
        preview.prepare(at: 9, asset: asset)
        for _ in 0..<500 where preview.cachedBytes < MobileScrubPreview.byteLimit - 512 * 1024 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Smaller frames may let all three pages fit. In that case the return must hit immediately.
        let filled = preview.cachedBytes
        XCTAssertGreaterThan(filled, 0)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(preview.cachedBytes, MobileScrubPreview.byteLimit)
        let wasMiss = !preview.hasCachedFrame(at: 0.25, in: span)
        if wasMiss { XCTAssertGreaterThan(filled, MobileScrubPreview.byteLimit - 512 * 1024) }
        print("Cache before return: \(filled) bytes, miss=\(wasMiss)")
        preview.show(0.25, in: span, asset: asset) { _ in }
        for _ in 0..<200 where !preview.hasCachedFrame(at: 0.25, in: span) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(preview.hasCachedFrame(at: 0.25, in: span), "A random fallback frame cannot replace a cache fill")
        XCTAssertLessThanOrEqual(preview.cachedBytes, MobileScrubPreview.byteLimit)
    }

    private func resumeWithBadRender(_ mode: ExportEncodingMode, shared: Bool? = nil, timeout: Bool = false) async throws -> (ExportJob, URL, Data) {
        let library = store()
        let project = try await load(library)
        let first = ExportManager(jobsRootDir: jobs)
        let queued = await first.enqueue(project: project, sourceURL: source, keptClips: [clip(0, 2)],
                                         destination: .originalFolder(folder), deleteOriginalAfterExport: mode == .reencode)
        var job = try XCTUnwrap(queued)
        first.pauseJob(job.id)
        let directory = jobs.appendingPathComponent(job.id.uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let part = directory.appendingPathComponent("chunk_0.mp4")
        let bad = directory.appendingPathComponent("stitched.mp4")
        try movie(bad, video: "color=white:size", seconds: 2)
        let bogusBytes = try Data(contentsOf: bad)
        job.status = .running
        job.encodingMode = mode
        job.renderedFile = try XCTUnwrap(ExportFileStamp(bad))
        if mode == .reencode {
            let chunk = try XCTUnwrap(job.chunks.first)
            let checkpointURL: URL
            if let shared {
                if shared { try fm.linkItem(at: bad, to: part) }
                else { try fm.copyItem(at: bad, to: part) }
                checkpointURL = part
            } else {
                let encoded = try await MediaEngine.exportSingleChunk(sourceURL: source, chunk: chunk,
                    outputURL: part, sessionBox: ActiveExportSessionBox(), forceReencode: true, progressHandler: { _ in })
                checkpointURL = encoded.outputURL
            }
            let checkpoint = try XCTUnwrap(ExportCheckpoint(chunk, at: checkpointURL))
            job.checkpoints = [0: checkpoint]
            job.forceReencode = true
            job.completedChunkIndices = [0]
            job.chunkModes = [0: .reencode]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([job]).write(to: jobs.appendingPathComponent("jobs.json"), options: .atomic)
        let reopened = ExportManager(jobsRootDir: jobs)
        if timeout { reopened.verificationTimeout = .zero }
        if mode == .reencode { XCTAssertEqual(reopened.jobs.first?.completedChunkIndices, [0]) }
        reopened.attachStore(library)
        return (try await finish(reopened), part, bogusBytes)
    }

    func testBadPassthroughCannotBeDeliveredAsCopy() async throws {
        let (result, _, wrong) = try await resumeWithBadRender(.passthrough)
        if result.status == .completed {
            let url = folder.appendingPathComponent(try XCTUnwrap(result.outputFileName))
            guard try Data(contentsOf: url) != wrong else {
                XCTFail("Known white video delivered as correct")
                return
            }
            let expected = try await ExportTimeline.native(asset: AVURLAsset(url: source), clips: [clip(0, 2)])
            try await expected.validatePictures(url, comparing: AVURLAsset(url: source), clips: [clip(0, 2)])
        } else {
            XCTAssertEqual(result.status, .failed)
        }
    }

    private func checkRejectedCheckpoint(link: Bool) async throws {
        let (result, _, _) = try await resumeWithBadRender(.reencode, shared: link)
        XCTAssertEqual(result.status, .failed)
        XCTAssertNil(result.renderedFile)
        XCTAssertTrue(result.completedChunkIndices.isEmpty)
        XCTAssertNil(result.checkpoints?[0])
        let reopened = ExportManager(jobsRootDir: jobs)
        XCTAssertEqual(reopened.jobs.first?.completedChunkIndices, [])
        XCTAssertNil(reopened.jobs.first?.renderedFile)
    }

    func testCachedVerificationTimeoutReleasesStuckRender() async throws {
        let (result, _, _) = try await resumeWithBadRender(.reencode, shared: true, timeout: true)
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.errorMessage, L10n.t("export.error.verification_timeout"))
        XCTAssertNil(result.renderedFile)
        XCTAssertTrue(result.completedChunkIndices.isEmpty)
        let reopened = ExportManager(jobsRootDir: jobs)
        XCTAssertNil(reopened.jobs.first?.renderedFile)
        XCTAssertEqual(reopened.jobs.first?.completedChunkIndices, [])
    }

    func testRejectedLinkedCheckpointIsInvalidated() async throws {
        try await checkRejectedCheckpoint(link: true)
    }

    func testRejectedCopiedCheckpointIsInvalidated() async throws {
        try await checkRejectedCheckpoint(link: false)
    }

    func testRejectedFinalMovieKeepsValidReencodedCheckpoint() async throws {
        let (result, part, _) = try await resumeWithBadRender(.reencode)
        XCTAssertEqual(result.status, .failed, result.errorMessage ?? "")
        XCTAssertNil(result.renderedFile)
        XCTAssertEqual(result.completedChunkIndices, [0])
        XCTAssertNotNil(result.checkpoints?[0]?.verifiedURL(for: result.chunks[0], in: part.deletingLastPathComponent()))
        XCTAssertTrue(fm.fileExists(atPath: part.path))
        let restarted = ExportManager(jobsRootDir: jobs)
        XCTAssertEqual(restarted.jobs.first?.completedChunkIndices, [0])
    }

    func testReplacementAfterEnqueueIsRejected() async throws {
        let library = store()
        let project = try await load(library)
        let manager = ExportManager(jobsRootDir: jobs)
        manager.attachStore(library)
        let queued = await manager.enqueue(project: project, sourceURL: source, keptClips: [clip(0, 2)],
                                           destination: .originalFolder(folder), deleteOriginalAfterExport: true)
        let job = try XCTUnwrap(queued)
        manager.pauseJob(job.id)
        let replacement = root.appendingPathComponent("other.mp4")
        try movie(replacement, video: "smptebars=size")
        let bytes = try Data(contentsOf: replacement)
        try bytes.write(to: source, options: .atomic)
        manager.resumeJob(job.id)
        let result = try await finish(manager)
        XCTAssertEqual(result.pauseReason, .needsReauthorization)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(library.trashedProjects.isEmpty)
    }
}

extension ReviewRegressionTests {
    func testRestoreSurvivesProjectIndexWriteFailure() async throws {
        let library = store()
        let project = try await load(library)
        let edits = [clip(1, 3)]
        library.updateClips(projectID: project.id, clips: edits)
        let moved = await library.moveToTrash(sourceURL: source, projectID: project.id)
        XCTAssertTrue(moved)
        let index = library.rootDir.appendingPathComponent("projects.json")
        let saved = root.appendingPathComponent("old-index")
        try fm.moveItem(at: index, to: saved)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        let restored = await library.restoreFromTrash(project.id)
        XCTAssertFalse(restored)
        XCTAssertTrue(library.trashedVideoExists(project))
        try fm.removeItem(at: index)
        try fm.moveItem(at: saved, to: index)
        let reopened = store()
        try await reopened.selectFolder(folder)
        let restoredEdits = reopened.projects.first?.clips
        let pendingEdits = reopened.trashedProjects.first?.clips
        XCTAssertTrue(restoredEdits == edits || pendingEdits == edits, "Lost both copies of edit metadata")
        if restored { XCTAssertEqual(restoredEdits, edits, "Restore reported success before the index was durable") }
    }

    func testAdjacentFractionalFramesKeepOriginalDuration() async throws {
        try ffmpeg(["-f", "lavfi", "-i", "color=size=96x64:rate=30000/1001",
                    "-frames:v", "9000", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", source.path])
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 300.3, accuracy: 0.001)
        let clips = (0..<300).map { clip(Double($0) * 1.001, Double($0 + 1) * 1.001) }
        let plan = try await ExportTimeline.native(asset: asset, clips: clips)
        XCTAssertEqual(plan.duration, duration, accuracy: 1001.0 / 30000)
    }
}
#endif
