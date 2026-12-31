import AVFoundation
import Combine
import XCTest
@testable import SpeedCutMac

final class ExportAndCacheTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeedCutExportTests_\(UUID().uuidString)", isDirectory: true)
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

    func testHierarchicalStitch35ChunksPreservesDurationAndMonotonicPTS() async throws {
        let baseVideo = tempDir.appendingPathComponent("src_base.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-g", "30", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", baseVideo.path
        ])

        // Build 35 1-second chunks (> 24 batch size, forcing multi-level composition stitch)
        let chunksDir = tempDir.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunksDir, withIntermediateDirectories: true)
        var chunkURLs: [URL] = []
        let box = ActiveExportSessionBox()
        for i in 0..<35 {
            let chunkURL = chunksDir.appendingPathComponent("chunk_\(i).mp4")
            let srcStart = (i % 2 == 0) ? 0.0 : 1.0
            let chunk = ExportChunk(index: i, srcStart: srcStart, srcEnd: srcStart + 1.0)
            try await MediaEngine.exportSingleChunk(
                sourceURL: baseVideo,
                chunk: chunk,
                outputURL: chunkURL,
                sessionBox: box,
                needsDecoder: false,
                progressHandler: { _ in }
            )
            chunkURLs.append(chunkURL)
        }

        for count in [1, 5, 35] {
            let output = tempDir.appendingPathComponent("stitched_\(count).mp4")
            let result = try await MediaEngine.stitchChunks(
                chunkURLs: Array(chunkURLs.prefix(count)), outputURL: output, sessionBox: box,
                decodedSource: false, progressHandler: { _ in })
            try await verifyStitchedMovie(result.outputURL, seconds: count)
        }

        // Verify no leftover tmp_stitch_batch_* files
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasPrefix("tmp_stitch_") }
        XCTAssertTrue(leftovers.isEmpty, "Leftover temp batch files: \(leftovers)")
    }

    private func verifyStitchedMovie(_ url: URL, seconds: Int) async throws {
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let picture = try XCTUnwrap(video.first)
        let sound = try XCTUnwrap(audio.first)
        let vDur = try await picture.load(.timeRange).duration.seconds
        let aDur = try await sound.load(.timeRange).duration.seconds
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, Double(seconds), accuracy: 2.0 / 30, url.lastPathComponent)
        XCTAssertLessThanOrEqual(abs(vDur - aDur), 0.05, url.lastPathComponent)

        // Decoded presentation order, not packet order: H.264 may reorder B frames.
        struct Probe: Decodable {
            struct Frame: Decodable { let pts: Int64 }
            let frames: [Frame]
        }
        for stream in ["v:0", "a:0"] {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: try ffmpegPath()).deletingLastPathComponent()
                .appendingPathComponent("ffprobe")
            probe.arguments = ["-v", "error", "-select_streams", stream, "-show_frames",
                               "-show_entries", "frame=pts", "-of", "json", url.path]
            let output = Pipe()
            probe.standardOutput = output
            try probe.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            XCTAssertEqual(probe.terminationStatus, 0)
            let frames = try JSONDecoder().decode(Probe.self, from: data).frames
            XCTAssertGreaterThan(frames.count, 1)
            if stream == "v:0" { XCTAssertEqual(frames.count, seconds * 30, url.lastPathComponent) }
            for i in frames.indices.dropFirst() where frames[i].pts <= frames[i - 1].pts {
                XCTFail("\(url.lastPathComponent) \(stream) non-increasing PTS at frame \(i)")
                break
            }
        }
    }

    func testCacheFingerprintInvalidationAndStaleReadyRejection() throws {
        let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let src = tempDir.appendingPathComponent("movie.mp4")
        try Data("version-one".utf8).write(to: src)

        let fp1 = MediaEngine.sourceFingerprint(for: src)
        let pcm1 = MediaEngine.pcmURL(in: cacheDir, fingerprint: fp1)
        let ready1 = MediaEngine.pcmReadyMarkerURL(in: cacheDir, fingerprint: fp1)
        let wave1 = MediaEngine.waveURL(in: cacheDir, fingerprint: fp1, bins: 10)

        try Data(repeating: 0x01, count: 64).write(to: pcm1)
        try Data(fp1.utf8).write(to: ready1)
        try JSONEncoder().encode(Array(repeating: Float(0.5), count: 10)).write(to: wave1)

        XCTAssertNotNil(MediaEngine.loadCachedPCMAndWaveform(cacheDir: cacheDir, sourceURL: src, bins: 10))

        // Corrupt/truncate via MappedPCMFile(createAt:readyMarkerURL:) must clear old .ready marker
        let recreated = MappedPCMFile(createAt: pcm1, sampleCount: 1024, readyMarkerURL: ready1)
        XCTAssertNotNil(recreated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready1.path))
        XCTAssertNil(MediaEngine.loadCachedPCMAndWaveform(cacheDir: cacheDir, sourceURL: src, bins: 10))

        // Re-write ready marker, then overwrite source file with different size -> cache must miss
        try Data(fp1.utf8).write(to: ready1)
        try Data("version-two-much-longer-content".utf8).write(to: src)
        let fp2 = MediaEngine.sourceFingerprint(for: src)
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNil(MediaEngine.loadCachedPCMAndWaveform(cacheDir: cacheDir, sourceURL: src, bins: 10))
    }

    func testPreExportPruneStalePreservesActiveTempFiles() throws {
        let cacheDir = tempDir.appendingPathComponent("pre_cache", isDirectory: true)
        let preDir = PreExportCache.directory(in: cacheDir)
        try FileManager.default.createDirectory(at: preDir, withIntermediateDirectories: true)

        let keepFile = preDir.appendingPathComponent("pre_1_0_15000.mp4")
        let staleFile = preDir.appendingPathComponent("pre_1_15000_30000.mp4")
        let activeTmp = preDir.appendingPathComponent("tmp_chunk_0_active.mp4")
        try Data("keep".utf8).write(to: keepFile)
        try Data("stale".utf8).write(to: staleFile)
        try Data("tmp".utf8).write(to: activeTmp)

        PreExportCache.pruneStale(in: cacheDir, validFileNames: [keepFile.lastPathComponent])

        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeTmp.path), "pruneStale must NOT delete active tmp_ files")
    }

    @MainActor
    func testProjectStoreUsesLibraryCachesExcludedFromBackup() {
        let store = makeIsolatedStore()
        XCTAssertTrue(store.cacheDir.path.contains("/Caches/"), "cacheDir must live in Library/Caches, got \(store.cacheDir.path)")
        let vals = try? store.cacheDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(vals?.isExcludedFromBackup, true, "cacheDir must be excluded from backup")
    }

    func testMediaCacheManagerEvictsAudioGroupAtomicallyAndKeepsRecentTemp() throws {
        let root = tempDir.appendingPathComponent("cache_root", isDirectory: true)
        let proj = root.appendingPathComponent("proj1", isDirectory: true)
        let pre = proj.appendingPathComponent(PreExportCache.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: pre, withIntermediateDirectories: true)

        // Old PCM + fresh ready marker should stay together; old PCM + old ready must be deleted together
        let oldPCM = proj.appendingPathComponent("audio_100_200_48k_f32.pcm")
        let oldReady = proj.appendingPathComponent("audio_100_200_48k_f32.pcm.ready")
        let oldWave = proj.appendingPathComponent("wave_100_200_240.json")
        let recentTmp = pre.appendingPathComponent("tmp_chunk_recent.mp4")

        try Data("pcm".utf8).write(to: oldPCM)
        try Data("100_200".utf8).write(to: oldReady)
        try Data("[]".utf8).write(to: oldWave)
        try Data("active".utf8).write(to: recentTmp)

        let tenDaysAgo = Date().addingTimeInterval(-10 * 24 * 3600)
        for u in [oldPCM, oldReady, oldWave] {
            try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: u.path)
        }

        MediaCacheManager.pruneExpired(in: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPCM.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldReady.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldWave.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentTmp.path), "Recent tmp_ file must be preserved")
    }

    func testMediaCacheManagerDoesNotOrphanFreshPCMWithOldReadyMarker() throws {
        let root = tempDir.appendingPathComponent("cache_root_group", isDirectory: true)
        let proj = root.appendingPathComponent("proj2", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let freshPCM = proj.appendingPathComponent("audio_300_400_48k_f32.pcm")
        let oldReady = proj.appendingPathComponent("audio_300_400_48k_f32.pcm.ready")
        try Data("pcm".utf8).write(to: freshPCM)
        try Data("300_400".utf8).write(to: oldReady)
        let tenDaysAgo = Date().addingTimeInterval(-10 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: oldReady.path)

        MediaCacheManager.pruneExpired(in: root)

        // Because the group's latestMod is fresh, neither file should be evicted separately
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshPCM.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldReady.path))
    }

    func testExportJobElapsedDurationExcludesPausedTime() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var job = ExportJob(
            id: UUID(),
            projectID: UUID(),
            title: "Sample",
            baseFileName: "Sample",
            sourceFilePath: "/tmp/sample.mp4",
            destinationType: "folder",
            destinationFolderPath: "/tmp",
            deleteOriginalAfterExport: false,
            keptClipCount: 1,
            keptClips: nil,
            cacheDirPath: nil,
            chunks: [ExportChunk(index: 0, srcStart: 0, srcEnd: 10)],
            completedChunkIndices: [],
            status: .queued,
            pauseReason: nil,
            progress: 0,
            usedPassthrough: nil,
            outputFileName: nil,
            errorMessage: nil,
            accumulatedExportSeconds: 0,
            activeRunStartedAt: nil,
            createdAt: t0,
            updatedAt: t0
        )

        // Queue wait time (60s) must not count
        let tStart1 = t0.addingTimeInterval(60)
        XCTAssertEqual(job.elapsedExportDuration(at: tStart1), 0, accuracy: 0.001)
        XCTAssertFalse(job.shouldShowElapsedDuration)

        // First active run: 12.5s
        job.status = .running
        job.beginActiveExportRun(at: tStart1)
        XCTAssertTrue(job.shouldShowElapsedDuration)
        XCTAssertEqual(job.elapsedExportDuration(at: tStart1.addingTimeInterval(5)), 5.0, accuracy: 0.001)

        let tPause = tStart1.addingTimeInterval(12.5)
        job.finishActiveExportRun(at: tPause)
        job.status = .paused
        job.pauseReason = .user
        // Idempotent finish must not double-count
        job.finishActiveExportRun(at: tPause.addingTimeInterval(30))
        XCTAssertEqual(job.elapsedExportDuration(at: tPause.addingTimeInterval(300)), 12.5, accuracy: 0.001)
        XCTAssertTrue(job.shouldShowElapsedDuration)

        // Pause duration (300s) must not count; second active run: 7.5s
        let tResume = tPause.addingTimeInterval(300)
        job.status = .running
        job.pauseReason = nil
        job.beginActiveExportRun(at: tResume)
        XCTAssertEqual(job.elapsedExportDuration(at: tResume.addingTimeInterval(4)), 16.5, accuracy: 0.001)

        let tDone = tResume.addingTimeInterval(7.5)
        job.finishActiveExportRun(at: tDone)
        job.status = .completed
        XCTAssertEqual(job.elapsedExportDuration(at: tDone.addingTimeInterval(120)), 20.0, accuracy: 0.001)
    }

    func testExportJobCodableBackwardCompatibilityWithoutElapsedFields() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let original = ExportJob(
            id: UUID(),
            projectID: UUID(),
            title: "Legacy",
            baseFileName: "Legacy",
            sourceFilePath: "/tmp/legacy.mp4",
            destinationType: "photos",
            destinationFolderPath: nil,
            deleteOriginalAfterExport: false,
            keptClipCount: 1,
            keptClips: nil,
            cacheDirPath: nil,
            chunks: [ExportChunk(index: 0, srcStart: 0, srcEnd: 5)],
            completedChunkIndices: [0],
            status: .completed,
            pauseReason: nil,
            progress: 1.0,
            usedPassthrough: true,
            outputFileName: "Legacy.mp4",
            errorMessage: nil,
            accumulatedExportSeconds: 3.2,
            activeRunStartedAt: nil,
            createdAt: now,
            updatedAt: now
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "accumulatedExportSeconds")
        json.removeValue(forKey: "activeRunStartedAt")
        let legacyData = try JSONSerialization.data(withJSONObject: json)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ExportJob.self, from: legacyData)
        XCTAssertNil(decoded.accumulatedExportSeconds)
        XCTAssertNil(decoded.activeRunStartedAt)
        XCTAssertFalse(decoded.shouldShowElapsedDuration)
        XCTAssertEqual(decoded.elapsedExportDuration(at: now.addingTimeInterval(100)), 0, accuracy: 0.001)
    }

    func testExportJobFormatElapsedDuration() {
        XCTAssertEqual(ExportJob.formatElapsedDuration(0, showTenthsIfShort: false), "0s")
        XCTAssertEqual(ExportJob.formatElapsedDuration(1.84, showTenthsIfShort: true), "1.8s")
        XCTAssertEqual(ExportJob.formatElapsedDuration(1.84, showTenthsIfShort: false), "1s")
        XCTAssertEqual(ExportJob.formatElapsedDuration(42.9, showTenthsIfShort: false), "42s")
        XCTAssertEqual(ExportJob.formatElapsedDuration(75.2, showTenthsIfShort: false), "1:15")
        XCTAssertEqual(ExportJob.formatElapsedDuration(3661.4, showTenthsIfShort: true), "1:01:01")
    }

    func testActiveExportSessionBoxTracksBackgroundCancellation() {
        let normalBox = ActiveExportSessionBox()
        XCTAssertFalse(normalBox.isCancelled)
        XCTAssertFalse(normalBox.wasCancelledForBackground)
        normalBox.cancel()
        XCTAssertTrue(normalBox.isCancelled)
        XCTAssertFalse(normalBox.wasCancelledForBackground)

        let bgBox = ActiveExportSessionBox()
        bgBox.cancel(forBackground: true)
        XCTAssertTrue(bgBox.isCancelled)
        XCTAssertTrue(bgBox.wasCancelledForBackground)
    }

    @MainActor
    func testDeliverExportedFileDoesNotTrashOriginalWhenStagingFails() async throws {
        let folder = tempDir.appendingPathComponent("dest_fail", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let missingStitched = tempDir.appendingPathComponent("does_not_exist.mp4")

        var callbackCalled = false
        do {
            _ = try await MediaEngine.deliverExportedFile(
                stitchedURL: missingStitched,
                baseFileName: "MyClip",
                destination: .originalFolder(folder),
                beforeWriteToFolder: {
                    callbackCalled = true
                }
            )
            XCTFail("Expected deliverExportedFile to throw when stitched file is missing")
        } catch {
            // expected
        }

        XCTAssertFalse(callbackCalled, "beforeWriteToFolder must not be called when staging fails")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(".speedcut_export_") }
        XCTAssertTrue(leftovers.isEmpty, "Leftover staging files: \(leftovers)")
    }

    @MainActor
    func testDeliverExportedFileStagesBeforeBeforeWriteAndPreservesSource() async throws {
        let folder = tempDir.appendingPathComponent("dest_ok", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stitched = tempDir.appendingPathComponent("stitched.mp4")
        let payload = Data("video-bytes".utf8)
        try payload.write(to: stitched)

        var visibleDestExistsDuringCallback = false
        let delivered = try await MediaEngine.deliverExportedFile(
            stitchedURL: stitched,
            baseFileName: "MyClip",
            destination: .originalFolder(folder),
            beforeWriteToFolder: {
                let expected = folder.appendingPathComponent("MyClip.mp4")
                visibleDestExistsDuringCallback = FileManager.default.fileExists(atPath: expected.path)
            }
        )

        XCTAssertTrue(visibleDestExistsDuringCallback, "Visible destination file must exist before beforeWriteToFolder runs")
        XCTAssertEqual(delivered.lastPathComponent, "MyClip.mp4")
        XCTAssertEqual(try Data(contentsOf: delivered), payload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stitched.path), "Source stitched file must not be removed by deliverExportedFile")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(".speedcut_export_") }
        XCTAssertTrue(leftovers.isEmpty, "Staging temp file should be renamed to final path")
    }

    func testBuildChunksUses90SecondCheckpointsForLongVideos() {
        let clip = ClipSegment(id: ClipSegment.newID(), srcStart: 0, srcEnd: 600, markedDelete: false, tag: "")
        let chunks = MediaEngine.buildChunks(from: [clip])
        XCTAssertEqual(chunks.count, 7, "10-minute video should split into 7 90s chunks (well under 24 batch size)")
        XCTAssertEqual(chunks.first?.srcStart ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(chunks.last?.srcEnd ?? -1, 600, accuracy: 0.001)
    }

    func testExportSingleChunkAndStitchPreservePassthroughAndExtension() async throws {
        let baseVideo = tempDir.appendingPathComponent("src_pass.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=4",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
            "-c:v", "libx264", "-g", "30", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", baseVideo.path
        ])

        let box = ActiveExportSessionBox()
        let r1 = try await MediaEngine.exportSingleChunk(
            sourceURL: baseVideo,
            chunk: ExportChunk(index: 0, srcStart: 0, srcEnd: 2),
            outputURL: tempDir.appendingPathComponent("chunk_0.mp4"),
            sessionBox: box,
            needsDecoder: false,
            progressHandler: { _ in }
        )
        let r2 = try await MediaEngine.exportSingleChunk(
            sourceURL: baseVideo,
            chunk: ExportChunk(index: 1, srcStart: 2, srcEnd: 4),
            outputURL: tempDir.appendingPathComponent("chunk_1.mp4"),
            sessionBox: box,
            needsDecoder: false,
            progressHandler: { _ in }
        )

        XCTAssertTrue(r1.usedPassthrough)
        XCTAssertTrue(r2.usedPassthrough)
        XCTAssertTrue(FileManager.default.fileExists(atPath: r1.outputURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: r2.outputURL.path))

        let stitched = try await MediaEngine.stitchChunks(
            chunkURLs: [r1.outputURL, r2.outputURL],
            outputURL: tempDir.appendingPathComponent("stitched.mp4"),
            sessionBox: box,
            decodedSource: false,
            progressHandler: { _ in }
        )
        XCTAssertTrue(stitched.usedPassthrough)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stitched.outputURL.path))
        let dur = try await AVURLAsset(url: stitched.outputURL).load(.duration).seconds
        XCTAssertEqual(dur, 4.0, accuracy: 0.25)
    }

    func testMediaInterruptionErrorDetection() {
        let avInterrupted = NSError(domain: AVFoundationErrorDomain, code: -11847)
        XCTAssertTrue(MediaEngine.isMediaInterruptionError(avInterrupted))

        let nestedOSStatus = NSError(
            domain: "TestDomain",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12903)]
        )
        XCTAssertTrue(MediaEngine.isMediaInterruptionError(nestedOSStatus))

        let generic = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)
        XCTAssertFalse(MediaEngine.isMediaInterruptionError(generic))
        XCTAssertFalse(MediaEngine.isMediaInterruptionError(nil))
    }

    @MainActor
    func testDeliverExportedFileAtomicReplacementPreservesFileAndBackup() async throws {
        let folder = tempDir.appendingPathComponent("atomic_folder", isDirectory: true)
        let backupDir = tempDir.appendingPathComponent("atomic_backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        let originalURL = folder.appendingPathComponent("Clip.mp4")
        let oldData = Data("old-video-data".utf8)
        try oldData.write(to: originalURL)

        let stitchedURL = tempDir.appendingPathComponent("stitched_new.mp4")
        let newData = Data("new-video-data-longer".utf8)
        try newData.write(to: stitchedURL)

        var events: [String] = []
        let backupURL = backupDir.appendingPathComponent("Clip_backup.mp4")
        let delivered = try await MediaEngine.deliverExportedFile(
            stitchedURL: stitchedURL,
            baseFileName: "Clip",
            destination: .originalFolder(folder),
            replacingOriginalURL: originalURL,
            backupOriginal: {
                events.append("backup")
                XCTAssertEqual(try? Data(contentsOf: originalURL), oldData, "Original must still exist during backup")
                try? FileManager.default.copyItem(at: originalURL, to: backupURL)
                return backupURL
            },
            commitOriginalBackup: {
                events.append("commit")
                XCTAssertEqual(try? Data(contentsOf: originalURL), newData, "New file must be in place before commit")
            },
            abortOriginalBackup: { _ in
                events.append("abort")
            }
        )

        XCTAssertEqual(delivered.standardizedFileURL, originalURL.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: delivered), newData)
        XCTAssertEqual(try Data(contentsOf: backupURL), oldData)
        XCTAssertEqual(events, ["backup", "commit"])
    }

    @MainActor
    func testDeliverExportedFileDifferentExtensionWritesDestinationBeforeTrash() async throws {
        let folder = tempDir.appendingPathComponent("diff_ext_folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let originalMOV = folder.appendingPathComponent("Movie.mov")
        let oldData = Data("old-mov".utf8)
        try oldData.write(to: originalMOV)

        let stitchedMP4 = tempDir.appendingPathComponent("stitched.mp4")
        let newData = Data("new-mp4".utf8)
        try newData.write(to: stitchedMP4)

        var destExistedWhenCallbackRan = false
        var originalStillPresentWhenCallbackRan = false
        let delivered = try await MediaEngine.deliverExportedFile(
            stitchedURL: stitchedMP4,
            baseFileName: "Movie",
            destination: .originalFolder(folder),
            beforeWriteToFolder: {
                let expectedDest = folder.appendingPathComponent("Movie.mp4")
                destExistedWhenCallbackRan = FileManager.default.fileExists(atPath: expectedDest.path)
                originalStillPresentWhenCallbackRan = FileManager.default.fileExists(atPath: originalMOV.path)
            },
            replacingOriginalURL: originalMOV,
            backupOriginal: {
                XCTFail("backupOriginal must not be called when extensions differ")
                return nil
            }
        )

        XCTAssertEqual(delivered.lastPathComponent, "Movie.mp4")
        XCTAssertEqual(try Data(contentsOf: delivered), newData)
        XCTAssertTrue(destExistedWhenCallbackRan, "Destination must exist before post-delivery trash callback")
        XCTAssertTrue(originalStillPresentWhenCallbackRan, "Original .mov must remain untouched until caller trashes it")
    }

    @MainActor
    func testProjectStoreEnsureFolderAccessReturnsSelectedFolder() async throws {
        let folder = tempDir.appendingPathComponent("scoped_folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fakeVideo = folder.appendingPathComponent("sample.mp4")
        try Data("stub".utf8).write(to: fakeVideo)

        let store = makeIsolatedStore()
        try await store.selectFolder(folder)
        let resolved = store.ensureFolderAccess()
        XCTAssertNotNil(resolved)
        if let selected = store.selectedFolderURL {
            XCTAssertEqual(resolved?.standardizedFileURL, selected.standardizedFileURL)
        }
    }

    func testSourceIdentityDetectsReplacementAndDifferentFolderSameName() throws {
        let dirA = tempDir.appendingPathComponent("folderA", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("folderB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let fileA = dirA.appendingPathComponent("same.mp4")
        let fileB = dirB.appendingPathComponent("same.mp4")
        try Data("AAAA-source-video-content-0001".utf8).write(to: fileA)
        try Data("BBBB-other-video-content-0002!".utf8).write(to: fileB)

        let identityA = try XCTUnwrap(ExportSourceIdentity.capture(for: fileA))
        XCTAssertTrue(identityA.matches(url: fileA))
        // Different file with identical name and identical byte length must NOT match
        XCTAssertEqual(identityA.fileSize, ExportSourceIdentity.capture(for: fileB)?.fileSize)
        XCTAssertFalse(identityA.matches(url: fileB))

        // Overwriting fileA with different content must NOT match
        try Data("XXXX-replaced-content-data-999".utf8).write(to: fileA)
        XCTAssertFalse(identityA.matches(url: fileA))
    }

    func testDirectPassthroughMultiClipExportAndValidation() async throws {
        let srcVideo = tempDir.appendingPathComponent("multi_src.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
            "-c:v", "libx264", "-g", "15", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", srcVideo.path
        ])

        let clips = [
            ClipSegment(id: ClipSegment.newID(), srcStart: 0.0, srcEnd: 1.5, markedDelete: false, tag: ""),
            ClipSegment(id: ClipSegment.newID(), srcStart: 2.5, srcEnd: 4.0, markedDelete: false, tag: ""),
            ClipSegment(id: ClipSegment.newID(), srcStart: 4.5, srcEnd: 6.0, markedDelete: false, tag: ""),
        ]
        let outDir = tempDir.appendingPathComponent("direct_out", isDirectory: true)
        let box = ActiveExportSessionBox()
        let outURL = try await MediaEngine.exportDirectPassthrough(
            sourceURL: srcVideo,
            keptClips: clips,
            outputDir: outDir,
            sessionBox: box,
            progressHandler: { _ in }
        )
        let unwrapped = try XCTUnwrap(outURL)
        try await MediaEngine.validateExportedVideo(
            at: unwrapped,
            expectedDuration: 4.5,
            expectVideo: true,
            expectAudio: true
        )

        // Wrong expected duration must fail validation
        do {
            try await MediaEngine.validateExportedVideo(
                at: unwrapped,
                expectedDuration: 20.0,
                expectVideo: true,
                expectAudio: true
            )
            XCTFail("Expected validation failure for mismatched duration")
        } catch {
            // expected
        }

        // Empty file must fail validation
        let emptyFile = tempDir.appendingPathComponent("empty.mp4")
        try Data().write(to: emptyFile)
        do {
            try await MediaEngine.validateExportedVideo(
                at: emptyFile,
                expectedDuration: 1.0,
                expectVideo: true,
                expectAudio: false
            )
            XCTFail("Expected validation failure for empty file")
        } catch {
            // expected
        }
    }

    func testHierarchicalStitchPersistsDeterministicBatchesAndReportsPassthrough() async throws {
        let baseVideo = tempDir.appendingPathComponent("src_batch.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-g", "30", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", baseVideo.path
        ])

        let chunksDir = tempDir.appendingPathComponent("bchunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunksDir, withIntermediateDirectories: true)
        var chunkURLs: [URL] = []
        let box = ActiveExportSessionBox()
        for i in 0..<26 {
            let chunkURL = chunksDir.appendingPathComponent("chunk_\(i).mp4")
            let srcStart = (i % 2 == 0) ? 0.0 : 1.0
            let chunk = ExportChunk(index: i, srcStart: srcStart, srcEnd: srcStart + 1.0)
            try await MediaEngine.exportSingleChunk(
                sourceURL: baseVideo,
                chunk: chunk,
                outputURL: chunkURL,
                sessionBox: box,
                needsDecoder: false,
                progressHandler: { _ in }
            )
            chunkURLs.append(chunkURL)
        }

        let workDir = tempDir.appendingPathComponent("batch_work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let stitchedURL = workDir.appendingPathComponent("stitched_26.mp4")
        let result = try await MediaEngine.stitchChunks(
            chunkURLs: chunkURLs,
            outputURL: stitchedURL,
            sessionBox: box,
            decodedSource: false,
            batchCachePrefix: "stitch_testplan",
            progressHandler: { _ in }
        )

        XCTAssertTrue(result.usedPassthrough)
        let first = workDir.appendingPathComponent("stitch_testplan_L0_B0.mp4")
        let second = workDir.appendingPathComponent("stitch_testplan_L0_B1.mp4")
        let untouched = try second.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        XCTAssertNotNil(untouched)

        // A playable but unrelated file must not be reused as the 24-second batch.
        try FileManager.default.removeItem(at: first)
        try FileManager.default.copyItem(at: baseVideo, to: first)
        let secondOut = workDir.appendingPathComponent("stitched_26_second.mp4")
        let secondResult = try await MediaEngine.stitchChunks(
            chunkURLs: chunkURLs,
            outputURL: secondOut,
            sessionBox: box,
            decodedSource: false,
            batchCachePrefix: "stitch_testplan",
            progressHandler: { _ in }
        )
        XCTAssertTrue(secondResult.usedPassthrough)
        XCTAssertEqual(try second.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, untouched)
        let dur = try await AVURLAsset(url: secondResult.outputURL).load(.duration).seconds
        XCTAssertEqual(dur, 26.0, accuracy: 0.4)
    }

    @MainActor
    func testDeliverExportedFileAbortsWhenBackupFails() async throws {
        let folder = tempDir.appendingPathComponent("backup_fail_folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let originalURL = folder.appendingPathComponent("Clip.mp4")
        let oldData = Data("precious-original".utf8)
        try oldData.write(to: originalURL)

        let stitchedURL = tempDir.appendingPathComponent("stitched_bad.mp4")
        try Data("new-output".utf8).write(to: stitchedURL)

        var commitCalled = false
        do {
            _ = try await MediaEngine.deliverExportedFile(
                stitchedURL: stitchedURL,
                baseFileName: "Clip",
                destination: .originalFolder(folder),
                replacingOriginalURL: originalURL,
                backupOriginal: { nil },
                commitOriginalBackup: { commitCalled = true }
            )
            XCTFail("Expected deliverExportedFile to throw when backupOriginal returns nil")
        } catch {
            // expected
        }

        XCTAssertFalse(commitCalled)
        XCTAssertEqual(try Data(contentsOf: originalURL), oldData, "Original must remain untouched when backup fails")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(".speedcut_export_") }
        XCTAssertTrue(leftovers.isEmpty, "Staging file must be removed when backup fails")
    }

    func testExportJobEncodingModeAndBackwardCompatibility() throws {
        let now = Date(timeIntervalSince1970: 3_000)
        var job = ExportJob(
            id: UUID(),
            projectID: UUID(),
            title: "Mode",
            baseFileName: "Mode",
            sourceFilePath: "/tmp/mode.mp4",
            destinationType: "photos",
            destinationFolderPath: nil,
            deleteOriginalAfterExport: false,
            keptClipCount: 1,
            keptClips: nil,
            cacheDirPath: nil,
            chunks: [ExportChunk(index: 0, srcStart: 0, srcEnd: 5)],
            completedChunkIndices: [],
            status: .completed,
            pauseReason: nil,
            progress: 1.0,
            usedPassthrough: nil,
            outputFileName: "Mode.mp4",
            errorMessage: nil,
            createdAt: now,
            updatedAt: now
        )
        XCTAssertEqual(job.resolvedEncodingMode, .pending)

        job.usedPassthrough = true
        XCTAssertEqual(job.resolvedEncodingMode, .passthrough)

        job.encodingMode = .mixed
        XCTAssertEqual(job.resolvedEncodingMode, .mixed)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(job)
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in [
            "sourceFolderBookmark", "destinationFolderBookmark", "sourceRelativeFileName",
            "sourceIdentity", "encodingMode", "stageDetail", "deliveryState",
            "deliveredOutputPath", "deliveredOutputFileSize"
        ] {
            dict.removeValue(forKey: key)
        }
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ExportJob.self, from: legacyData)
        XCTAssertEqual(decoded.resolvedEncodingMode, .passthrough)
        XCTAssertNil(decoded.sourceIdentity)
        XCTAssertNil(decoded.deliveryState)
    }
}

extension ExportAndCacheTests {
    func testSourceIdentityRejectsReplacementWithSameSampledEnds() throws {
        let url = tempDir.appendingPathComponent("same.mp4")
        var bytes = Data(repeating: 0, count: 256 * 1024)
        try bytes.write(to: url)
        let identity = try XCTUnwrap(ExportSourceIdentity.capture(for: url))
        bytes[bytes.count / 2] = 1
        try bytes.write(to: url, options: .atomic)
        XCTAssertFalse(identity.matches(url: url))
    }

    func testPreExportStampRejectsSameSizeReplacementWithSameDate() throws {
        let url = tempDir.appendingPathComponent("clip.mp4")
        try Data("first".utf8).write(to: url)
        let date = try XCTUnwrap(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let stamp = PreExportCache.sourceStamp(for: url)
        try Data("other".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        XCTAssertNotEqual(stamp, PreExportCache.sourceStamp(for: url))
    }

    func testValidationRejectsMissingHalfSecond() async throws {
        let input = tempDir.appendingPathComponent("short.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=2", "-c:v", "libx264", input.path])
        do {
            try await MediaEngine.validateExportedVideo(at: input, expectedDuration: 2.5, expectVideo: true, expectAudio: false)
            XCTFail("A missing half second must block source replacement")
        } catch MediaEngineError.exportFailed { }
    }

    func testReplacementCannotFallBackToNewFileWhenOriginalDisappears() async throws {
        let original = tempDir.appendingPathComponent("source.mp4")
        let stitched = tempDir.appendingPathComponent("stitched.mp4")
        try Data("result".utf8).write(to: stitched)
        do {
            _ = try await MediaEngine.deliverExportedFile(
                stitchedURL: stitched, baseFileName: "source", destination: .originalFolder(tempDir),
                replacingOriginalURL: original, backupOriginal: { nil })
            XCTFail("Unexpectedly delivered after losing the original")
        } catch MediaEngineError.exportFailed { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
}

@MainActor
extension ExportAndCacheTests {
    private func makeIsolatedStore() -> ProjectStore {
        ProjectStore(documentsDirectory: tempDir.appendingPathComponent("Documents"),
                     cachesDirectory: tempDir.appendingPathComponent("Caches"))
    }

    func testNineClipDirectExportPreservesOriginalInTrash() async throws {
        let store = makeIsolatedStore()
        let folder = tempDir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("long.mp4")
        let clips = (0..<9).map { i in
            let start = Double(i * 80) + 0.12
            return ClipSegment(id: ClipSegment.newID(), srcStart: start,
                               srcEnd: start + (i == 8 ? 78.24 : 78.36), markedDelete: false, tag: "")
        }
        let syncTimes = clips.flatMap { [String($0.srcStart), String($0.srcEnd)] }.joined(separator: ",")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=96x54:rate=25:duration=720",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", "720",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-force_key_frames", syncTimes,
            "-c:a", "aac", source.path
        ])
        let original = try Data(contentsOf: source)
        try await store.selectFolder(folder)
        let project = try XCTUnwrap(store.projects.first)
        let manager = ExportManager(jobsRootDir: tempDir.appendingPathComponent("jobs"))
        manager.attachStore(store)
        let enqueued = await manager.enqueue(project: project, sourceURL: source, keptClips: clips,
                                          destination: .originalFolder(folder), deleteOriginalAfterExport: true)
        _ = try XCTUnwrap(enqueued)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.encodingMode, .passthrough)
        XCTAssertNil(result.chunkModes, "The direct path must not write separate chunks")
        XCTAssertEqual(result.outputFileName, source.lastPathComponent)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sidecar = try Data(contentsOf: MediaEngine.splitPointsURL(for: source))
        let doc = try decoder.decode(ExportSplitPointsDocument.self, from: sidecar)
        XCTAssertEqual(doc.segmentCount, clips.count)
        XCTAssertEqual(doc.splitPoints, doc.segments.dropLast().map(\.end))
        XCTAssertEqual(doc.totalDuration, 705.12, accuracy: 0.001)
        XCTAssertEqual(store.trashedProjects.first?.id, project.id)
        XCTAssertEqual(try Data(contentsOf: store.trashedVideoURL(for: project)), original)
        XCTAssertTrue(try isExcludedFromBackup(store.trashedVideoURL(for: project)))
        XCTAssertFalse(try isExcludedFromBackup(source))
        try await MediaEngine.validateExportedVideo(at: source, expectedDuration: 705.12, expectVideo: true, expectAudio: true)
    }

    private func makeQueueFixture() async throws -> (ExportManager, VideoProject, URL, ExportJob) {
        let source = tempDir.appendingPathComponent("clip.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=4",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
            "-c:v", "libx264", "-g", "30", "-c:a", "aac", "-shortest", source.path
        ])
        let clips = [0.0, 2.0].map {
            ClipSegment(id: ClipSegment.newID(), srcStart: $0, srcEnd: $0 + 1, markedDelete: false, tag: "")
        }
        let project = VideoProject(id: UUID(), title: "clip", videoFileName: "clip.mp4",
                                   duration: 4, sourceFingerprint: ExportSourceIdentity.fingerprint(for: source),
                                   createdAt: Date(), updatedAt: Date(), clips: clips)
        let manager = ExportManager(jobsRootDir: tempDir.appendingPathComponent("jobs"))
        let enqueued = await manager.enqueue(project: project, sourceURL: source, keptClips: clips,
                                                destination: .originalFolder(tempDir), deleteOriginalAfterExport: true)
        let job = try XCTUnwrap(enqueued)
        manager.pauseJob(job.id)
        return (manager, project, source, job)
    }

    private func reopenQueue(with job: ExportJob) throws -> ExportManager {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let root = tempDir.appendingPathComponent("jobs")
        try encoder.encode([job]).write(to: root.appendingPathComponent("jobs.json"))
        return ExportManager(jobsRootDir: root)
    }

    private func waitForExport(_ manager: ExportManager) async throws -> ExportJob {
        for _ in 0..<500 {
            if let job = manager.jobs.first, job.status != .queued && job.status != .running { return job }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("The export worker did not finish")
        return try XCTUnwrap(manager.jobs.first)
    }

    func testSyncSampleBoundaries() async throws {
        let (_, _, source, job) = try await makeQueueFixture()
        let asset = await AVURLAsset.editingAsset(for: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let aligned = await ExportTimeline.canCopyVideo(source: source, track: track, ranges: [.init(start: .zero, duration: CMTime(value: 1, timescale: 1))])
        XCTAssertTrue(aligned)
        let unaligned = await ExportTimeline.canCopyVideo(source: source, track: track, ranges: [.init(start: .zero, duration: CMTime(value: 1, timescale: 2))])
        XCTAssertFalse(unaligned)
        let clips = try XCTUnwrap(job.keptClips)
        let dir = tempDir.appendingPathComponent("key")
        let result = try await MediaEngine.exportDirectPassthrough(sourceURL: source, keptClips: clips, outputDir: dir,
            sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(result)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
    }

    func testStalledVerificationReleasesWorkerBeforeLateCallback() async throws {
        for cancel in [true, false] {
            let session = ActiveExportSessionBox()
            let (requests, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
            let verification = Task {
                try await ExportTimeline.verifyOutput(session: session, timeout: cancel ? .seconds(2) : .milliseconds(50)) { _ in
                    await withCheckedContinuation { reply in
                        started.yield(reply)
                    }
                    return nil
                }
            }
            var iterator = requests.makeAsyncIterator()
            let pending = await iterator.next()
            defer { pending?.resume() }
            if cancel { session.cancel(forBackground: true) }
            do {
                _ = try await verification.value
                XCTFail("An unanswered verification cannot authorize delivery")
            } catch MediaEngineError.exportCancelled {
                XCTAssertTrue(cancel)
            } catch is ExportTimeline.VerificationTimeout {
                XCTAssertFalse(cancel)
            }
        }
    }

    func testPauseResumeWhileVerifyingDrainsBothJobs() async throws {
        let (manager, project, source, waiting) = try await makeQueueFixture()
        let next = await manager.enqueue(project: project, sourceURL: source, keptClips: project.clips,
            destination: .originalFolder(tempDir), deleteOriginalAfterExport: false)
        let active = try XCTUnwrap(next)
        var pausedStamp: ExportFileStamp?
        let observer = manager.$jobs.first { jobs in
            jobs.contains { $0.id == active.id && $0.status == .running && $0.progress == 0.96 && $0.renderedFile != nil }
        }.sink { _ in
            Task { @MainActor in
                manager.pauseJob(active.id)
                let paused = manager.jobs.first { $0.id == active.id }
                XCTAssertEqual(paused?.status, .paused)
                pausedStamp = paused?.renderedFile
                manager.resumeJob(active.id)
                manager.resumeJob(waiting.id)
            }
        }
        defer { observer.cancel() }
        for _ in 0..<500 {
            if manager.jobs.allSatisfy({ $0.status == .completed }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(pausedStamp)
        XCTAssertEqual(manager.jobs.map(\.status), [.completed, .completed])
        XCTAssertEqual(manager.jobs.first?.renderedFile, pausedStamp)
        XCTAssertEqual(manager.jobs.map(\.encodingMode), [.passthrough, .passthrough])
    }

    func testVerificationAndDeliveryPublishTheirOwnStages() async throws {
        let (manager, _, _, job) = try await makeQueueFixture()
        var stages = [Int: String]()
        let observer = manager.$jobs.sink { jobs in
            guard let current = jobs.first(where: { $0.id == job.id }), current.status == .running,
                  current.renderedFile != nil, let stage = current.stageDetail else { return }
            stages[Int((current.progress * 100).rounded())] = stage
        }
        defer { observer.cancel() }
        manager.resumeJob(job.id)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(stages[96], L10n.t("export.stage.verifying"))
        XCTAssertEqual(stages[97], L10n.t("export.stage.delivering"))
        XCTAssertEqual(stages[98], L10n.t("export.stage.delivering"))
    }

    func testImmediatePauseAndResumeKeepsNewRequestAndRunsDirectly() async throws {
        let (manager, _, source, job) = try await makeQueueFixture()
        let before = try Data(contentsOf: source)
        manager.resumeJob(job.id)
        let finished = try await waitForExport(manager)
        XCTAssertEqual(finished.status, .completed, finished.errorMessage ?? "")
        XCTAssertEqual(finished.encodingMode, .passthrough)
        XCTAssertTrue(finished.chunkModes?.isEmpty ?? true)
        XCTAssertEqual(finished.completedChunkIndices, [0, 1])
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertEqual(finished.outputFileName, "clip_v1.mp4")
    }

    func testExportClosesEditorOnceAndQueueFinishesAfterTeardown() async throws {
        let (_, project, source, _) = try await makeQueueFixture()
        let manager = ExportManager(jobsRootDir: tempDir.appendingPathComponent("editor-jobs"))
        var saved = 0
        var closed = 0
        let vm = EditorViewModel(project: project, videoURL: source,
                                 source: EditorSource(asset: AVURLAsset(url: source), decoder: nil),
                                 cacheDir: nil, persist: { _ in saved += 1 })
        vm.showBatchModal = true
        await vm.startExport(to: .originalFolder(tempDir), manager: manager) {
            XCTAssertEqual(manager.jobs.first?.status, .queued)
            XCTAssertEqual(saved, 1)
            XCTAssertNil(vm.player.currentItem)
            closed += 1
        }
        await vm.startExport(to: .originalFolder(tempDir), manager: manager) { closed += 1 }
        vm.returnHome { closed += 1 }
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(vm.showBatchModal)
        XCTAssertEqual(manager.jobs.count, 1)
        let finished = try await waitForExport(manager)
        XCTAssertEqual(finished.status, .completed, finished.errorMessage ?? "")
    }

    func testRejectedExportLeavesEditorOpen() async throws {
        let (manager, project, source, _) = try await makeQueueFixture()
        let vm = EditorViewModel(project: project, videoURL: source,
                                 source: EditorSource(asset: AVURLAsset(url: source), decoder: nil),
                                 cacheDir: nil, persist: { _ in })
        defer { vm.teardown() }
        try FileManager.default.removeItem(at: source)
        await vm.startExport(to: .photos, manager: manager) { XCTFail("Rejected export closed the editor") }
        vm.returnHome { XCTAssertNil(vm.player.currentItem) }
    }

    func testReloadedTaskRejectsDuplicateAndWrongFolder() async throws {
        let (_, project, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .paused
        job.pauseReason = .needsReauthorization
        let manager = try reopenQueue(with: job)
        let same = await manager.enqueue(project: project, sourceURL: source, keptClips: project.clips,
                                   destination: .originalFolder(tempDir), deleteOriginalAfterExport: true)
        XCTAssertEqual(same?.id, job.id)
        let other = tempDir.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let wrong = other.appendingPathComponent("clip.mp4")
        try Data("unrelated".utf8).write(to: wrong)
        await manager.relinkJob(job.id, to: other)
        XCTAssertEqual(manager.jobs.first?.pauseReason, .needsReauthorization)
        XCTAssertEqual(try Data(contentsOf: wrong), Data("unrelated".utf8))
        await manager.relinkJob(job.id, to: tempDir)
        let finished = try await waitForExport(manager)
        XCTAssertEqual(finished.status, .completed, finished.errorMessage ?? "")
    }

    func testLegacyJobRequiresFolderAndRestartsWithoutReplacingOriginal() async throws {
        let (_, _, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .running
        job.sourceIdentity = nil
        job.sourceFolderBookmark = nil
        let before = try Data(contentsOf: source)
        let manager = try reopenQueue(with: job)
        manager.resumeBackgroundPausedJobs()
        let paused = try await waitForExport(manager)
        XCTAssertEqual(paused.pauseReason, .needsReauthorization)
        await manager.relinkJob(job.id, to: tempDir)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed)
        XCTAssertFalse(result.deleteOriginalAfterExport)
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func testForegroundResumeDropsUnfinishedMuxProgress() async throws {
        let (manager, _, _, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .paused
        job.pauseReason = .background
        for previous in [0.475, 0.95] {
            job.progress = previous
            let resumed = manager.restoringProgress(of: job)
            XCTAssertEqual(resumed.progress, 0)
            XCTAssertNil(resumed.renderedFile)
            XCTAssertEqual(resumed.keptClips, job.keptClips)
        }
    }

    func testVerifiedOutputSurvivesRestartWithoutRenderingAgain() async throws {
        let (_, _, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .running
        job.deleteOriginalAfterExport = false
        job.deliveryState = .verified
        job.encodingMode = .passthrough
        job.preferCheckpoints = true
        let dir = tempDir.appendingPathComponent("jobs").appendingPathComponent(job.id.uuidString)
        let output = try await MediaEngine.exportDirectPassthrough(
            sourceURL: source, keptClips: try XCTUnwrap(job.keptClips), outputDir: dir,
            sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        job.renderedFile = try XCTUnwrap(ExportFileStamp(XCTUnwrap(output)))
        let bytes = try Data(contentsOf: XCTUnwrap(output))
        let manager = try reopenQueue(with: job)
        XCTAssertEqual(manager.jobs.first?.progress, 0.96)
        manager.resumeBackgroundPausedJobs()
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertNil(result.chunkModes)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("clip_v1.mp4")), bytes)
    }

    func testInterruptedDeliveryCannotReplayOrMarkOriginalAsCompleted() async throws {
        let (_, _, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .running
        job.deliveryState = .delivering
        job.deliveredOutputPath = source.path
        let manager = try reopenQueue(with: job)
        manager.resumeBackgroundPausedJobs()
        manager.resumeJob(job.id)
        XCTAssertEqual(manager.jobs.first?.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}

@MainActor
extension ExportAndCacheTests {
    private func reviewSource(video: Double, audio: Double) async throws -> (ProjectStore, VideoProject, URL) {
        let folder = tempDir.appendingPathComponent("media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("source.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=\(video)",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=\(audio)",
            "-c:v", "libx264", "-g", "60", "-c:a", "aac", url.path
        ])
        let store = makeIsolatedStore()
        try await store.selectFolder(folder)
        return (store, try XCTUnwrap(store.projects.first), url)
    }

    private func reviewClip(_ from: Double, _ to: Double) -> ClipSegment {
        ClipSegment(id: ClipSegment.newID(), srcStart: from, srcEnd: to, markedDelete: false, tag: "")
    }

    private func reviewEnqueue(_ store: ProjectStore, _ project: VideoProject, _ url: URL,
                               clips: [ClipSegment], replace: Bool) async throws -> (ExportManager, ExportJob) {
        let manager = ExportManager(jobsRootDir: tempDir.appendingPathComponent("jobs"))
        manager.attachStore(store)
        let enqueued = await manager.enqueue(
            project: project, sourceURL: url, keptClips: clips,
            destination: .originalFolder(url.deletingLastPathComponent()), deleteOriginalAfterExport: replace)
        let job = try XCTUnwrap(enqueued)
        return (manager, job)
    }

    func testReviewAudioTail() async throws {
        let (store, project, url) = try await reviewSource(video: 2, audio: 2.2)
        XCTAssertGreaterThan(project.duration, 2.15)
        let (manager, _) = try await reviewEnqueue(store, project, url, clips: project.clips, replace: false)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
    }

    func testReviewCutOutsideAudioRange() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 1)
        let (manager, _) = try await reviewEnqueue(store, project, url, clips: [reviewClip(2, 4)], replace: false)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
    }

    func testReviewReplacedCheckpointCannotOverwriteSourceWithMissingAudio() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 4)
        let before = try Data(contentsOf: url)
        let (first, job) = try await reviewEnqueue(store, project, url,
                                             clips: [reviewClip(0, 1), reviewClip(2, 3)], replace: true)
        first.pauseJob(job.id)
        var record = job
        record.status = .running
        record.completedChunkIndices = [0, 1]
        record.preferCheckpoints = true
        let dir = tempDir.appendingPathComponent("jobs").appendingPathComponent(job.id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var receipts = [Int: ExportCheckpoint]()
        for chunk in job.chunks {
            let actual = try await MediaEngine.exportSingleChunk(
                sourceURL: url, chunk: chunk,
                outputURL: dir.appendingPathComponent("chunk_\(chunk.index).mp4"),
                sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
            receipts[chunk.index] = try XCTUnwrap(ExportCheckpoint(chunk, at: actual.outputURL))
        }
        record.checkpoints = receipts
        // Simulate a same-duration, silent checkpoint replacing the second valid fragment.
        try runFFmpeg(["-f", "lavfi", "-i", "color=black:size=160x90:rate=30:duration=1",
                       "-c:v", "libx264", dir.appendingPathComponent("chunk_1.mp4").path])
        let manager = try reopenQueue(with: record)
        XCTAssertEqual(manager.jobs.first?.completedChunkIndices, [0])
        manager.attachStore(store)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let audio = try await asset.loadTracks(withMediaType: .audio).first?.load(.timeRange).duration.seconds
        XCTAssertEqual(try Data(contentsOf: store.trashedVideoURL(for: project)), before)
        XCTAssertEqual(duration, 2, accuracy: 0.05)
        XCTAssertEqual(audio ?? 0, 2, accuracy: 0.05, "Source replaced with incomplete audio")
    }

    func testReviewOrphanedBackup() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 4)
        let before = try Data(contentsOf: url)
        let pending = await store.backupOriginalToTrash(sourceURL: url, projectID: project.id)
        let backup = try XCTUnwrap(pending)
        XCTAssertEqual(try Data(contentsOf: backup), before)
        XCTAssertFalse(try isExcludedFromBackup(url))
        let next = makeIsolatedStore()
        try await next.selectFolder(url.deletingLastPathComponent())
        let item = try XCTUnwrap(next.projects.first)
        let (manager, _) = try await reviewEnqueue(next, item, url, clips: [reviewClip(0, 2)], replace: true)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(next.trashedProjects.count, 2)
        XCTAssertEqual(Set(next.trashedProjects.map(\.id)).count, 2)
        for saved in next.trashedProjects {
            XCTAssertEqual(try Data(contentsOf: next.trashedVideoURL(for: saved)), before)
        }
    }

    func testReviewTrashIndexFailure() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 4)
        let before = try Data(contentsOf: url)
        // Make the trash index unwritable without changing machine permissions.
        let index = store.trashDir.deletingLastPathComponent().appendingPathComponent("trash.json")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        let (manager, _) = try await reviewEnqueue(store, project, url, clips: [reviewClip(1, 3)], replace: true)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(store.trashedProjects.isEmpty)
    }

    func testValidationRejectsPartialAudioAndVideoEvenWhenContainerMatches() async throws {
        for (video, audio) in [(4, 1), (1, 4)] {
            let url = tempDir.appendingPathComponent("short-\(video).mp4")
            try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=30:duration=\(video)",
                           "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=\(audio)",
                           "-c:v", "libx264", "-c:a", "aac", url.path])
            do {
                try await MediaEngine.validateExportedVideo(at: url, expectedDuration: 4, expectVideo: true, expectAudio: true)
                XCTFail("Missing track coverage should block replacement")
            } catch MediaEngineError.exportFailed { }
        }
    }

    func testRelinkingAnIdenticalCopyRestartsWithoutReplacement() async throws {
        let (_, _, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .paused
        job.pauseReason = .needsReauthorization
        job.preferCheckpoints = true
        let folder = tempDir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        let before = try Data(contentsOf: copy)
        let manager = try reopenQueue(with: job)
        await manager.relinkJob(job.id, to: folder)
        let finished = try await waitForExport(manager)
        XCTAssertEqual(finished.status, .completed, finished.errorMessage ?? "")
        XCTAssertFalse(finished.deleteOriginalAfterExport)
        XCTAssertNil(finished.chunkModes)
        XCTAssertEqual(try Data(contentsOf: copy), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("clip_v1.mp4").path))
    }

    func testBackgroundReservationRejectsLateLaunchAndExpiration() {
        var state = ExportTaskReservation()
        XCTAssertTrue(state.reserve(1))
        state.finish(1)
        XCTAssertFalse(state.reserve(2))
        XCTAssertNil(state.launch())
        XCTAssertTrue(state.reserve(2))
        state.reject(1)
        XCTAssertEqual(state.launch(), 2)
        state.finish(1)
        XCTAssertEqual(state.current, 2)
        state.finish(2)
        XCTAssertTrue(state.reserve(3))
        state.reject(3)
        XCTAssertTrue(state.reserve(4))
    }

    func testLegacyOrphanIsVisibleAndCanBeRestored() async throws {
        let (store, project, source) = try await reviewSource(video: 2, audio: 2)
        let backup = store.trashedVideoURL(for: project)
        try FileManager.default.copyItem(at: source, to: backup)
        let next = makeIsolatedStore()
        try await next.selectFolder(source.deletingLastPathComponent())
        XCTAssertEqual(next.trashedProjects.first?.id, project.id)
        let restored = await next.restoreFromTrash(project.id)
        XCTAssertTrue(restored)
        XCTAssertEqual(Set(next.projects.map(\.id)).count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    private func isExcludedFromBackup(_ url: URL) throws -> Bool {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    func testExistingProjectsVideosAndTrashAreExcludedWithoutMovingFiles() throws {
        let root = tempDir.appendingPathComponent("Documents/ClipFlow", isDirectory: true)
        let videos = root.appendingPathComponent("Videos", isDirectory: true)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: videos, withIntermediateDirectories: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let original = videos.appendingPathComponent("source.mp4")
        let index = root.appendingPathComponent("projects.json")
        try Data("original".utf8).write(to: original)
        try Data("[]".utf8).write(to: index)
        var files = [URL]()
        for i in 0..<40 {
            let url = trash.appendingPathComponent("\(UUID().uuidString)_clip_\(i).mp4")
            try Data([UInt8(i)]).write(to: url)
            files.append(url)
        }
        for _ in 0..<2 {
            let store = makeIsolatedStore()
            XCTAssertEqual(store.trashDir.path, trash.path)
            XCTAssertEqual(store.trashedProjects.count, files.count)
            XCTAssertTrue(try isExcludedFromBackup(trash))
            XCTAssertTrue(try isExcludedFromBackup(root.appendingPathComponent("trash.json")))
            XCTAssertEqual(try files.filter { try isExcludedFromBackup($0) }.count, files.count)
            for (i, url) in files.enumerated() {
                XCTAssertEqual(try Data(contentsOf: url), Data([UInt8(i)]))
            }
            for url in [root, videos, original, index, store.coversDir] {
                XCTAssertTrue(try isExcludedFromBackup(url))
            }
            XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
            XCTAssertFalse(try isExcludedFromBackup(root.deletingLastPathComponent()))
        }
    }

    func testInternalRestoreAndNewProjectWritesStayLocal() async throws {
        let store = makeIsolatedStore()
        let folder = store.rootDir.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("new.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=96x54:rate=25:duration=1",
                       "-c:v", "libx264", "-preset", "ultrafast", url.path])
        let bytes = try Data(contentsOf: url)
        try await store.selectFolder(folder)
        let project = try XCTUnwrap(store.projects.first)
        XCTAssertTrue(try isExcludedFromBackup(url))
        let moved = await store.moveToTrash(sourceURL: url, projectID: project.id)
        XCTAssertTrue(moved)
        let restored = await store.restoreFromTrash(project.id)
        XCTAssertTrue(restored)
        XCTAssertTrue(try isExcludedFromBackup(url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        for name in ["projects.json", "trash.json", "folder_bookmark.bin"] {
            XCTAssertTrue(try isExcludedFromBackup(store.rootDir.appendingPathComponent(name)))
        }
        let jobs = store.rootDir.appendingPathComponent("ExportJobs")
        _ = ExportManager(jobsRootDir: jobs)
        XCTAssertTrue(try isExcludedFromBackup(jobs))
    }

    func testVideosLinkAndSharedFileLeaveExternalOriginalAlone() throws {
        let fm = FileManager.default
        let root = tempDir.appendingPathComponent("Documents/ClipFlow", isDirectory: true)
        let external = tempDir.appendingPathComponent("Documents/ClipFlow-other", isDirectory: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = external.appendingPathComponent("active.mp4")
        try Data([1, 2]).write(to: source)
        let videos = root.appendingPathComponent("Videos")
        try fm.createSymbolicLink(at: videos, withDestinationURL: external)
        _ = makeIsolatedStore()
        XCTAssertFalse(try isExcludedFromBackup(external))
        XCTAssertFalse(try isExcludedFromBackup(source))
        try fm.removeItem(at: videos)
        try fm.createDirectory(at: videos, withIntermediateDirectories: false)
        try fm.linkItem(at: source, to: videos.appendingPathComponent("linked.mp4"))
        _ = makeIsolatedStore()
        XCTAssertTrue(try isExcludedFromBackup(videos))
        XCTAssertFalse(try isExcludedFromBackup(source))
    }

    func testTrashBackupExclusionDoesNotFollowSharedFiles() throws {
        let root = tempDir.appendingPathComponent("Documents/ClipFlow", isDirectory: true)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let source = tempDir.appendingPathComponent("active.mp4")
        let other = tempDir.appendingPathComponent("other.mp4")
        try Data([1]).write(to: source)
        try Data([2]).write(to: other)
        try fm.linkItem(at: source, to: trash.appendingPathComponent("shared.mp4"))
        try fm.createSymbolicLink(at: trash.appendingPathComponent("alias.mp4"), withDestinationURL: other)
        let store = makeIsolatedStore()
        XCTAssertTrue(try isExcludedFromBackup(store.trashDir))
        XCTAssertFalse(try isExcludedFromBackup(source))
        XCTAssertFalse(try isExcludedFromBackup(other))
    }

    func testTrashMigrationDoesNotFollowDirectoryLinkToVideos() throws {
        let root = tempDir.appendingPathComponent("Documents/ClipFlow", isDirectory: true)
        let videos = tempDir.appendingPathComponent("External", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: videos, withIntermediateDirectories: true)
        let source = videos.appendingPathComponent("\(UUID().uuidString)_active.mp4")
        try Data([1]).write(to: source)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Trash"), withDestinationURL: videos)
        let store = makeIsolatedStore()
        XCTAssertTrue(store.trashedProjects.isEmpty)
        XCTAssertFalse(try isExcludedFromBackup(videos))
        XCTAssertFalse(try isExcludedFromBackup(source))
    }

    func testBackgroundTrashMoveAndRestorePreserveBytes() async throws {
        let (store, project, url) = try await reviewSource(video: 2, audio: 2)
        let original = try Data(contentsOf: url)
        let moved = await store.moveToTrash(sourceURL: url, projectID: project.id)
        XCTAssertTrue(moved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: store.trashedVideoURL(for: project)), original)
        XCTAssertTrue(try isExcludedFromBackup(store.trashedVideoURL(for: project)))
        XCTAssertTrue(try isExcludedFromBackup(store.rootDir.appendingPathComponent("trash.json")))
        let restored = await store.restoreFromTrash(project.id)
        XCTAssertTrue(restored)
        XCTAssertTrue(store.trashedProjects.isEmpty)
        XCTAssertFalse(try isExcludedFromBackup(url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testPreExportCacheRejectsReplacedMedia() throws {
        let chunk = ExportChunk(index: 0, srcStart: 0, srcEnd: 1)
        let url = PreExportCache.chunkURL(in: tempDir, stamp: "source", chunk: chunk)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: url)
        let stamp = try XCTUnwrap(ExportFileStamp(url))
        try JSONEncoder().encode(stamp).write(to: url.appendingPathExtension("receipt"))
        let out = tempDir.appendingPathComponent("chunk_0.mp4")
        XCTAssertNotNil(PreExportCache.reuseCachedChunk(in: tempDir, stamp: "source", chunk: chunk, to: out))
        try Data("other".utf8).write(to: url, options: .atomic)
        XCTAssertNil(PreExportCache.reuseCachedChunk(in: tempDir, stamp: "source", chunk: chunk, to: out))
    }

    func testUnstampedCheckpointIsDiscardedOnReload() async throws {
        let (_, _, _, job) = try await makeQueueFixture()
        var record = job
        record.status = .running
        record.completedChunkIndices = [0]
        let dir = tempDir.appendingPathComponent("jobs").appendingPathComponent(job.id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("chunk_0.mp4"))
        let manager = try reopenQueue(with: record)
        XCTAssertEqual(manager.jobs.first?.completedChunkIndices, [])
    }
}

@MainActor
extension ExportAndCacheTests {
    func testCorruptIndexPreservedAcrossRecoveryAndRestart() async throws {
        let root = tempDir.appendingPathComponent("Documents/ClipFlow")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let index = root.appendingPathComponent("projects.json")
        let damaged = Data("[{\"id\":".utf8)
        try damaged.write(to: index)
        let (store, project, source) = try await reviewSource(video: 2, audio: 2)
        XCTAssertNotNil(store.indexWarning)
        let clips = [reviewClip(0.5, 1.5)]
        store.updateClips(projectID: project.id, clips: clips)
        let next = makeIsolatedStore()
        try await next.selectFolder(source.deletingLastPathComponent())
        XCTAssertEqual(next.projects.first?.clips, clips)
        XCTAssertEqual(try Data(contentsOf: index), damaged)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("projects.unreadable.json")), damaged)
        try damaged.write(to: root.appendingPathComponent("projects.recovery.json"))
        let locked = makeIsolatedStore()
        try await locked.selectFolder(source.deletingLastPathComponent())
        XCTAssertTrue(locked.projects.isEmpty)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("projects.recovery.json")), damaged)
    }

    func testPrivateUUIDImportMigratesWithoutBookmarkOrFileMetadata() throws {
        let root = tempDir.appendingPathComponent("Documents/ClipFlow")
        let videos = root.appendingPathComponent("Videos")
        try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
        let id = UUID()
        let name = id.uuidString + ".mp4"
        try Data([7]).write(to: videos.appendingPathComponent(name))
        let legacy = VideoProject(id: id, title: "old", videoFileName: name, duration: 4,
                                  createdAt: Date(), updatedAt: Date(), clips: [reviewClip(1, 3)])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let index = root.appendingPathComponent("projects.json")
        try encoder.encode([legacy]).write(to: index)
        for _ in 0..<2 {
            _ = makeIsolatedStore()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let items = try decoder.decode([VideoProject].self, from: Data(contentsOf: index))
            XCTAssertEqual(items.count, 1)
            XCTAssertNotNil(items.first?.folderKey)
            XCTAssertEqual(items.first?.id, id)
            XCTAssertEqual(items.first?.clips, legacy.clips)
        }
    }

    func testMovedFolderKeepsCompletedListCutsAndCoversAcrossRestart() async throws {
        let (store, _, source) = try await reviewSource(video: 4, audio: 4)
        let fm = FileManager.default
        let folder = source.deletingLastPathComponent()
        for n in 1...9 {
            try fm.copyItem(at: source, to: folder.appendingPathComponent("copy-\(n).mp4"))
        }
        await store.refreshFolder()
        let items = store.projects
        XCTAssertEqual(items.count, 10)
        let edited = [reviewClip(0, 1), reviewClip(1, 2), reviewClip(2, 4)]
        for item in items.prefix(8) { store.toggleCompleted(item.id) }
        for item in [try XCTUnwrap(items.first), try XCTUnwrap(items.last)] {
            var cuts = edited
            cuts[1].markedDelete = true
            store.updateClips(projectID: item.id, clips: cuts)
        }
        let expected = store.projects
        let covers = try fm.contentsOfDirectory(atPath: store.coversDir.path).sorted()
        XCTAssertEqual(covers.count, 10)
        let moved = tempDir.appendingPathComponent("new-container")
        try fm.moveItem(at: folder, to: moved)
        for _ in 0..<2 {
            let reopened = makeIsolatedStore()
            try await reopened.selectFolder(moved)
            XCTAssertEqual(reopened.projects.count, 10)
            XCTAssertEqual(reopened.projects.filter(\.completed).count, 8)
            for old in expected {
                let current = try XCTUnwrap(reopened.projects.first { $0.id == old.id })
                XCTAssertNotEqual(current.folderKey, old.folderKey)
                XCTAssertEqual(current.clips, old.clips)
                XCTAssertEqual(current.completed, old.completed)
                XCTAssertEqual(current.coverFileName, old.coverFileName)
                XCTAssertEqual(reopened.projectCacheDir(for: current), store.projectCacheDir(for: old))
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: reopened.coversDir.path).sorted(), covers)
            let index = try Data(contentsOf: reopened.rootDir.appendingPathComponent("projects.json"))
            XCTAssertEqual((try JSONSerialization.jsonObject(with: index) as? [Any])?.count, 10)
        }
    }

    func testHardLinkedNamesInDifferentFoldersDoNotStealCompletedProjects() async throws {
        let (store, project, source) = try await reviewSource(video: 4, audio: 4)
        store.toggleCompleted(project.id)
        let other = tempDir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: source, to: other.appendingPathComponent(source.lastPathComponent))
        try await store.selectFolder(other)
        let separate = try XCTUnwrap(store.projects.first)
        XCTAssertNotEqual(separate.id, project.id)
        XCTAssertFalse(separate.completed)
        try await store.selectFolder(source.deletingLastPathComponent())
        XCTAssertEqual(store.projects.first?.id, project.id)
        XCTAssertEqual(store.projects.first?.completed, true)
    }

    func testSameNameAndIdenticalBytesKeepIndependentEditsAfterMigration() async throws {
        let (store, project, source) = try await reviewSource(video: 4, audio: 4)
        let a = source.deletingLastPathComponent()
        let b = tempDir.appendingPathComponent("media-2")
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: b.appendingPathComponent(source.lastPathComponent))
        var legacy = project
        legacy.folderKey = nil
        legacy.clips = [reviewClip(0, 1)]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([legacy]).write(to: store.rootDir.appendingPathComponent("projects.json"))
        let migrated = makeIsolatedStore()
        try await migrated.selectFolder(a)
        XCTAssertEqual(migrated.projects.first?.clips, legacy.clips)
        try await migrated.selectFolder(b)
        let second = try XCTUnwrap(migrated.projects.first)
        XCTAssertNotEqual(second.id, legacy.id)
        let otherEdits = [reviewClip(2, 4)]
        migrated.updateClips(projectID: second.id, clips: otherEdits)
        let reopened = makeIsolatedStore()
        try await reopened.selectFolder(a)
        XCTAssertEqual(reopened.projects.first?.clips, legacy.clips)
        try await reopened.selectFolder(b)
        XCTAssertEqual(reopened.projects.first?.clips, otherEdits)
        XCTAssertNil(reopened.originalForExport(sourceURL: source, projectID: legacy.id))
    }

    func testSmartRenderPreservesPortraitHEVC() async throws {
        let base = tempDir.appendingPathComponent("base.mp4")
        let url = tempDir.appendingPathComponent("portrait.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=12",
                       "-c:v", "libx265", "-x265-params", "log-level=error:keyint=60:open-gop=0",
                       "-tag:v", "hvc1", base.path])
        try runFFmpeg(["-display_rotation:v:0", "90", "-i", base.path, "-c", "copy", url.path])
        let asset = await AVURLAsset.editingAsset(for: url)
        let clips = [reviewClip(0.5, 11.5)]
        let result = try await MediaEngine.exportMixed(sourceURL: url, asset: asset, clips: clips,
            outputDir: tempDir, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(result)
        let inputTransform = try await asset.loadTracks(withMediaType: .video).first?.load(.preferredTransform)
        let outputTransform = try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first?.load(.preferredTransform)
        XCTAssertEqual(inputTransform, outputTransform)
        XCTAssertNotEqual(inputTransform, .identity)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
        try runFFmpeg(["-xerror", "-i", output.path, "-f", "null", "-"])
    }

    func testShortMixedFallbackCopiesIndependentlyAlignedChunk() async throws {
        let (manager, project, source, _) = try await makeQueueFixture()
        let clips = [reviewClip(0, 1), reviewClip(2.25, 3.75)]
        let queued = await manager.enqueue(project: project, sourceURL: source, keptClips: clips,
            destination: .originalFolder(tempDir), deleteOriginalAfterExport: false)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.id, queued?.id)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.chunkModes, [0: .passthrough, 1: .reencode])
    }

    func testInterruptedFastExportResumesWithoutEncodingWholeMovie() async throws {
        let (store, project, url) = try await reviewSource(video: 30, audio: 30)
        let clips = [reviewClip(0.37, 12.5), reviewClip(15.25, 29.74)]
        let (first, initial) = try await reviewEnqueue(store, project, url, clips: clips, replace: false)
        first.pauseJob(initial.id)
        var job = initial
        job.status = .queued
        job.preferCheckpoints = true
        job.mixedExportRevision = 4
        let manager = try reopenQueue(with: job)
        manager.attachStore(store)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.encodingMode, .mixed)
        XCTAssertNil(result.chunkModes)
        XCTAssertNotEqual(result.forceReencode, true)
    }

    func testSmartRenderCopiesInteriorAndPreservesCuts() async throws {
        let (store, project, url) = try await reviewSource(video: 30, audio: 30)
        let clips = [reviewClip(0.37, 12.5), reviewClip(15.25, 29.74)]
        let asset = await AVURLAsset.editingAsset(for: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let parts = await ExportTimeline.smartParts(source: url, track: try XCTUnwrap(tracks.first), clips: clips)
        XCTAssertEqual(parts?.map(\.copy), [false, true, false, false, true, false])
        XCTAssertEqual(parts?.filter(\.copy).map { $0.range.duration.seconds }, [10, 12])
        let (manager, _) = try await reviewEnqueue(store, project, url, clips: clips, replace: false)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.encodingMode, .mixed)
        let file = url.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(result.outputFileName))
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(file)
        try await timeline.validatePictures(file, comparing: asset, clips: clips)
        try runFFmpeg(["-xerror", "-i", file.path, "-f", "null", "-"])
    }

    func testMidGOPCutReencodesWithoutMovingSelection() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 4)
        let clips = [reviewClip(0.37, 1.5), reviewClip(2.25, 3.74)]
        let before = try Data(contentsOf: url)
        let direct = try await MediaEngine.exportDirectPassthrough(sourceURL: url, keptClips: clips, outputDir: tempDir,
            sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        XCTAssertNil(direct)
        let (manager, _) = try await reviewEnqueue(store, project, url, clips: clips, replace: false)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.encodingMode, .reencode)
        XCTAssertEqual(result.keptClips, clips)
        let file = url.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(result.outputFileName))
        let seconds = try await AVURLAsset(url: file).load(.duration).seconds
        XCTAssertEqual(seconds, 2.62, accuracy: 0.07)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testBadCachedPassthroughReencodesEvenWithMatchingDurationAndTracks() async throws {
        let (_, _, source, initial) = try await makeQueueFixture()
        var job = initial
        job.status = .running
        job.encodingMode = .passthrough
        let dir = tempDir.appendingPathComponent("jobs").appendingPathComponent(job.id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bad = dir.appendingPathComponent("stitched.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "color=white:size=160x90:rate=30:duration=2",
                       "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", "2",
                       "-c:v", "libx264", "-c:a", "aac", bad.path])
        job.renderedFile = try XCTUnwrap(ExportFileStamp(bad))
        let bytes = try Data(contentsOf: source)
        let manager = try reopenQueue(with: job)
        manager.resumeBackgroundPausedJobs()
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.forceReencode, true)
        XCTAssertEqual(result.encodingMode, .reencode)
        XCTAssertEqual(result.chunkModes, [0: .reencode, 1: .reencode])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}

extension ExportAndCacheTests {
    func testLegacySplitRecoveryDistinguishesCheckpointsAndAdjacentCuts() {
        for size in [12.0, 30.0, 90.0] {
            let chunks = [
                ExportChunk(index: 0, srcStart: 0, srcEnd: size),
                ExportChunk(index: 1, srcStart: size, srcEnd: size + 3),
                ExportChunk(index: 2, srcStart: size + 3, srcEnd: size + 5),
                ExportChunk(index: 3, srcStart: size + 5.01, srcEnd: size + 8)
            ]
            let clips = MediaEngine.reconstructClips(from: chunks.reversed(), expectedCount: 3)
            XCTAssertEqual(clips.map(\.srcEnd), [size + 3, size + 5, size + 8])
            XCTAssertEqual(clips.last?.srcStart, size + 5.01)
            XCTAssertEqual(MediaEngine.reconstructClips(from: chunks, expectedCount: 4).count, 4)
        }
    }

    func testLegacySplitRecoveryRequiresExactProjectCoverage() {
        let chunks = (0..<3).map { ExportChunk(index: $0, srcStart: Double($0 * 12), srcEnd: Double($0 * 12 + 12)) }
        let original = [
            ClipSegment(id: "1", srcStart: 0, srcEnd: 12, markedDelete: false, tag: "A"),
            ClipSegment(id: "2", srcStart: 12, srcEnd: 36, markedDelete: false, tag: "B")
        ]
        XCTAssertEqual(MediaEngine.reconstructClips(from: chunks, expectedCount: 2, originalClips: original), original)
        var unrelated = original
        unrelated[0].srcStart = 1
        let ambiguous = MediaEngine.reconstructClips(from: chunks, expectedCount: 2, originalClips: unrelated)
        XCTAssertEqual(ambiguous.map(\.srcStart), [0])
        XCTAssertEqual(ambiguous.map(\.srcEnd), [36])
    }

    func testSplitJSONUsesMeasuredChunkEndsAndPreservesSourceTimes() throws {
        let chunks = [ExportChunk(index: 0, srcStart: 2, srcEnd: 14),
                      ExportChunk(index: 1, srcStart: 14, srcEnd: 17),
                      ExportChunk(index: 2, srcStart: 17, srcEnd: 19)]
        let clips = MediaEngine.reconstructClips(from: chunks, expectedCount: 2)
        let timing = ExportSplitTiming(duration: 17.0736, editEnds: [12.033, 15.0614, 17.0736])
        let video = tempDir.appendingPathComponent("output.mp4")
        let url = try XCTUnwrap(MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: video, sourceFileName: "source.mp4", title: "test",
            keptClips: clips, timing: timing, chunks: chunks))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc = try decoder.decode(ExportSplitPointsDocument.self, from: Data(contentsOf: url))
        XCTAssertEqual(doc.splitPoints, [15.061])
        XCTAssertEqual(doc.segments.map(\.sourceEnd), [17, 19])
        XCTAssertEqual(doc.segments[1].start, doc.segments[0].end)
        XCTAssertEqual(doc.segments[1].duration, 2.013)
        XCTAssertEqual(doc.totalDuration, 17.074)
        let flat = ExportSplitTiming(duration: 17.01, editEnds: [17.01])
        XCTAssertEqual(flat.boundaries(clips: clips, chunks: chunks), [15, 17.01])
        let stale = ExportSplitTiming(duration: 18, editEnds: [15, 18])
        XCTAssertNil(stale.boundaries(clips: clips, chunks: chunks))
    }
}

extension ExportAndCacheTests {
    func testMixedEdgeAllowsOnlyTimebaseRounding() throws {
        let requested = CMTime(value: 29056, timescale: 76800)
        let actual = CMTime(value: 5811, timescale: 15360)
        let start = CMTime(value: 3, timescale: 15360)
        let range = CMTimeRange(start: start, duration: actual)
        XCTAssertEqual(ExportTimeline.encodedEdgeRange(range, requested: requested), range)
        let shorter = CMTimeRange(start: start, duration: CMTime(value: 5810, timescale: 15360))
        XCTAssertNil(ExportTimeline.encodedEdgeRange(shorter, requested: requested))
        let coarse = CMTimeRange(start: .zero, duration: CMTime(value: 21, timescale: 60))
        XCTAssertNil(ExportTimeline.encodedEdgeRange(coarse, requested: requested))
        XCTAssertNil(ExportTimeline.encodedEdgeRange(.invalid, requested: requested))
        XCTAssertNil(ExportTimeline.encodedEdgeRange(range, requested: .zero))
        let shorterCut = CMTime(value: 1, timescale: 4)
        XCTAssertEqual(ExportTimeline.encodedEdgeRange(range, requested: shorterCut),
                       CMTimeRange(start: start, duration: shorterCut))
    }

    func testCheckpointProgressAfterMixedFallback() {
        let progress = ExportRenderProgress(completed: 0.02, displayed: 0.38)
        XCTAssertEqual(progress.map(0.02), 0.38)
        XCTAssertGreaterThan(progress.map(0.03), 0.38)
        XCTAssertEqual(progress.map(0.96), 0.96, accuracy: 0.000001)
        XCTAssertEqual(ExportRenderProgress(completed: 0.2, displayed: 0).map(0.21), 0.21)
    }

    @MainActor
    func testLegacyReencodeRetriesMixedOnceWithoutDiscardingCheckpoint() async throws {
        let (store, project, url) = try await reviewSource(video: 30, audio: 30)
        let clips = [reviewClip(0.37, 12.5), reviewClip(15.25, 29.74)]
        let (first, initial) = try await reviewEnqueue(store, project, url, clips: clips, replace: false)
        first.pauseJob(initial.id)
        var job = initial
        job.status = .running
        job.forceReencode = true
        job.preferCheckpoints = true
        job.completedChunkIndices = [0]
        job.mixedExportRevision = 2
        let dir = tempDir.appendingPathComponent("jobs").appendingPathComponent(job.id.uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let part = try await MediaEngine.exportSingleChunk(
            sourceURL: url, chunk: job.chunks[0], outputURL: dir.appendingPathComponent("chunk_0.mp4"),
            sessionBox: ActiveExportSessionBox(), forceReencode: true, progressHandler: { _ in })
        job.checkpoints = [0: try XCTUnwrap(ExportCheckpoint(job.chunks[0], at: part.outputURL))]
        job.chunkModes = [0: .reencode]
        let manager = try reopenQueue(with: job)
        let loaded = try XCTUnwrap(manager.jobs.first)
        XCTAssertEqual(loaded.completedChunkIndices, [0])
        XCTAssertTrue(loaded.shouldRetryMixedExport)
        var interrupted = loaded
        interrupted.mixedExportRevision = 7
        interrupted.forceReencode = nil
        interrupted.preferCheckpoints = nil
        interrupted.mixedFallback = "plan"
        XCTAssertTrue(interrupted.shouldRetryMixedExport)
        interrupted.mixedExportRevision = ExportJob.currentMixedRevision
        XCTAssertFalse(interrupted.shouldRetryMixedExport)
        job.mixedExportRevision = ExportJob.currentMixedRevision
        XCTAssertFalse(job.shouldRetryMixedExport)
        manager.attachStore(store)
        let result = try await waitForExport(manager)
        XCTAssertEqual(result.id, job.id)
        XCTAssertEqual(result.status, .completed, result.errorMessage ?? "")
        XCTAssertEqual(result.encodingMode, .mixed)
        XCTAssertEqual(result.mixedExportRevision, ExportJob.currentMixedRevision)
        XCTAssertNotEqual(result.forceReencode, true)
        XCTAssertEqual(result.chunkModes, [0: .reencode])
    }
}

extension ExportAndCacheTests {
    func testHeadTrimKeepsExactLastTick() {
        let start = 8.766666666666662
        let range = ExportTimeline.range(start: start, duration: 2808.7966666666666 - start)
        XCTAssertEqual(range.start, CMTime(value: 5260, timescale: 600))
        XCTAssertEqual(range.end, CMTime(value: 1685278, timescale: 600))
        let fractional = ExportTimeline.range(start: 2.8631797533237338, duration: 2808.7966666666666 - 2.8631797533237338)
        XCTAssertEqual(fractional.end, range.end)
    }

    func testPacketMoviePreservesCutsAndAudioEdits() async throws {
        let input = tempDir.appendingPathComponent("untrimmed.mp4")
        let source = tempDir.appendingPathComponent("ordered.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=60:duration=13",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=13",
            "-c:v", "libx264", "-bf", "0", "-g", "120", "-c:a", "aac", "-use_editlist", "0", input.path
        ])
        // Write an explicit zero-origin edit on each track. AVFoundation
        // synthesizes a nonzero AAC priming offset on files without edits.
        try runFFmpeg(["-i", input.path, "-c", "copy", "-use_editlist", "1", source.path])
        let asset = AVURLAsset(url: source)
        let video = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(video.first)
        let clips = [(0.0, 4.95), (6.37, 12.48)].map {
            ClipSegment(id: ClipSegment.newID(), srcStart: $0.0, srcEnd: $0.1, markedDelete: false, tag: "")
        }
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let parts = try XCTUnwrap(plan)
        let work = tempDir.appendingPathComponent("edges")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let output = try await PacketMovie.write(source: source, asset: asset, video: track, parts: parts,
                                                 clips: clips, work: work, session: ActiveExportSessionBox(),
                                                 progress: { _ in })
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
        let result = AVURLAsset(url: output)
        let audio = try await result.loadTracks(withMediaType: .audio)
        let edits = try await XCTUnwrap(audio.first).load(.segments)
        let audioID = try XCTUnwrap(audio.first).trackID
        let firstEdit = CMTime(value: 2970, timescale: 600)
        XCTAssertFalse(try MovieBoxes.hasZeroOriginEdit(output, trackID: audioID, duration: firstEdit))
        let originalAudio = try await asset.loadTracks(withMediaType: .audio)
        let originalTrack = try XCTUnwrap(originalAudio.first)
        let originalRange = try await originalTrack.load(.timeRange)
        XCTAssertTrue(try MovieBoxes.hasZeroOriginEdit(source, trackID: originalTrack.trackID, duration: originalRange.duration))
        XCTAssertEqual(edits.count, 2)
        XCTAssertFalse(edits.contains(where: \.isEmpty))
        XCTAssertEqual(edits.first?.timeMapping.target.end.seconds ?? 0, 4.95, accuracy: 0.001)
        XCTAssertEqual(edits.last?.timeMapping.target.start.seconds ?? 0, 4.95, accuracy: 0.001)
        let duration = try await result.load(.duration)
        XCTAssertEqual(duration.seconds, 11.06, accuracy: 0.001)
        try runFFmpeg(["-xerror", "-i", output.path, "-map", "0:v", "-map", "0:a",
                       "-fps_mode", "passthrough", "-enc_time_base:v", "demux", "-f", "null", "-"])

        // Trim the already mixed MOV again. This crosses both H.264
        // configuration switches and an existing, non-packet-aligned AAC edit.
        let trim = [ClipSegment(id: ClipSegment.newID(), srcStart: 0.77, srcEnd: 11.06,
                                markedDelete: false, tag: "")]
        let tracks = try await result.loadTracks(withMediaType: .video)
        let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
        XCTAssertGreaterThan(formats.count, 1)
        let nextDir = tempDir.appendingPathComponent("second")
        let second = try await MediaEngine.exportMixed(sourceURL: output, asset: result, clips: trim,
                                                      outputDir: nextDir, sessionBox: ActiveExportSessionBox(),
                                                      progressHandler: { _ in })
        let trimmed = try XCTUnwrap(second)
        let expected = try await ExportTimeline.native(asset: result, clips: trim)
        try await expected.validate(trimmed)
        try await expected.validatePictures(trimmed, comparing: result, clips: trim)
        let secondAsset = AVURLAsset(url: trimmed)
        let sound = try await secondAsset.loadTracks(withMediaType: .audio)
        let spans = try await XCTUnwrap(sound.first).load(.segments)
        XCTAssertEqual(spans.count, 2)
        XCTAssertFalse(spans.contains(where: \.isEmpty))
        XCTAssertEqual(spans.first?.timeMapping.target.end.seconds ?? 0, 4.18, accuracy: 0.001)
        XCTAssertEqual(spans.last?.timeMapping.target.end.seconds ?? 0, 10.29, accuracy: 0.001)
        try runFFmpeg(["-xerror", "-i", trimmed.path, "-map", "0:v", "-map", "0:a",
                       "-fps_mode", "passthrough", "-enc_time_base:v", "demux", "-f", "null", "-"])
    }
}

@MainActor
extension ExportAndCacheTests {
    func testUnreadableIndicesArePreservedAndOrphansOnlyRemovedAfterValidLoad() throws {
        let store = makeIsolatedStore()
        let root = store.rootDir
        let bad = Data("truncated".utf8)
        for name in ["trash", "jobs"] {
            try bad.write(to: root.appendingPathComponent(name + ".json"))
        }
        let orphan = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        _ = makeIsolatedStore()
        _ = ExportManager(jobsRootDir: root)
        for name in ["trash", "jobs"] {
            for suffix in [".json", ".unreadable.json"] {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name + suffix)), bad)
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        try Data("[]".utf8).write(to: root.appendingPathComponent("jobs.json"))
        _ = ExportManager(jobsRootDir: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testPreExportQuotaProtectsActiveWritesAndEvictsReceiptWithMedia() throws {
        let directory = PreExportCache.directory(in: tempDir.appendingPathComponent("project"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let media = directory.appendingPathComponent("piece.mp4")
        let receipt = media.appendingPathExtension("receipt")
        let active = directory.appendingPathComponent("tmp_active.mp4")
        for file in [active, media, receipt] { try Data(count: 100).write(to: file) }
        MediaCacheManager.pruneExpired(in: tempDir, quota: 100)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.path))
    }

    func testRestoringModifiedBackupKeepsEditsAfterScan() async throws {
        let (store, project, url) = try await reviewSource(video: 4, audio: 4)
        let edits = [reviewClip(0.5, 3)]
        store.updateClips(projectID: project.id, clips: edits)
        let moved = await store.moveToTrash(sourceURL: url, projectID: project.id)
        XCTAssertTrue(moved)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -120)],
                                             ofItemAtPath: store.trashedVideoURL(for: project).path)
        let restored = await store.restoreFromTrash(project.id)
        XCTAssertTrue(restored)
        await store.refreshFolder()
        XCTAssertEqual(store.projects.first?.clips, edits)
    }

    func testMixedAudioTailAndAdjacentCuts() async throws {
        let (_, _, source) = try await reviewSource(video: 12, audio: 12.2)
        let asset = AVURLAsset(url: source)
        let clips = [reviewClip(0, 4.95), reviewClip(4.95, 6.2), reviewClip(7.93, 12.2)]
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        let result = try await MediaEngine.exportMixed(sourceURL: source, asset: asset, clips: clips,
            outputDir: tempDir, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(result)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
        let actual = try await AVURLAsset(url: output).load(.duration)
        XCTAssertEqual(actual.seconds, timeline.duration, accuracy: 0.01)
    }

    func testStitchDoesNotAccumulatePaddedAudio() async throws {
        let (_, _, source) = try await reviewSource(video: 1, audio: 1.02)
        let result = try await MediaEngine.stitchChunks(chunkURLs: Array(repeating: source, count: 26),
            outputURL: tempDir.appendingPathComponent("many.mp4"), sessionBox: ActiveExportSessionBox(),
            plannedDurations: Array(repeating: CMTime(value: 1, timescale: 1), count: 26), progressHandler: { _ in })
        try await ExportTimeline.full(duration: 26, video: true, audio: true).validate(result.outputURL)
    }

    func testPacketMovieAdjacentAndSubPacketCutsAtFractionalRate() async throws {
        let source = tempDir.appendingPathComponent("fractional.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24000/1001:duration=16",
                       "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=16.2",
                       "-c:v", "libx264", "-bf", "0", "-g", "48", "-video_track_timescale", "90000",
                       "-c:a", "aac", source.path])
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(tracks.first)
        let clips = [reviewClip(0, 4.08), reviewClip(4.08, 9.75), reviewClip(9.755, 15.55)]
        let plan = await ExportTimeline.smartParts(source: source, track: video, clips: clips)
        let parts = try XCTUnwrap(plan)
        XCTAssertTrue(parts.allSatisfy { $0.copy || $0.range.duration.seconds >= 0.09999 })
        let work = tempDir.appendingPathComponent("edges")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let result = try await PacketMovie.write(source: source, asset: asset, video: video, parts: parts,
            clips: clips, work: work, session: ActiveExportSessionBox(), progress: { _ in })
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(result)
        try await timeline.validatePictures(result, comparing: asset, clips: clips)
    }
}

@MainActor
extension ExportAndCacheTests {
    func testTrashSplitPointsStayInTheirOriginalFolder() async throws {
        let (store, project, source) = try await reviewSource(video: 4, audio: 4)
        let other = tempDir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let copy = other.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        store.updateClips(projectID: project.id, clips: [reviewClip(0, 1), reviewClip(2, 4)])
        let moved = await store.moveToTrash(sourceURL: source, projectID: project.id)
        XCTAssertTrue(moved)
        try await store.selectFolder(other)
        let item = try XCTUnwrap(store.projects.first)
        store.toggleCompleted(item.id)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let json = try Data(contentsOf: MediaEngine.splitPointsURL(for: copy))
        let document = try decoder.decode(ExportSplitPointsDocument.self, from: json)
        XCTAssertEqual(document.segmentCount, 1)
        XCTAssertTrue(document.splitPoints.isEmpty)
    }
}

@MainActor
extension ExportAndCacheTests {
    func testBatchVideoReferencesPersistAndDeduplicate() async throws {
        let fm = FileManager.default
        let a = tempDir.appendingPathComponent("A", isDirectory: true)
        let b = tempDir.appendingPathComponent("B", isDirectory: true)
        for folder in [a, b] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = a.appendingPathComponent("same.mp4")
        let second = b.appendingPathComponent("same.mp4")
        try runFFmpeg(["-f", "lavfi", "-i", "testsrc2=size=96x54:duration=1", "-c:v", "libx264", first.path])
        try fm.copyItem(at: first, to: second)
        let link = tempDir.appendingPathComponent("link.mp4")
        try fm.createSymbolicLink(at: link, withDestinationURL: first)
        let hardLink = tempDir.appendingPathComponent("hard.mp4")
        try fm.linkItem(at: second, to: hardLink)
        let other = tempDir.appendingPathComponent("note.txt")
        try Data("Hello".utf8).write(to: other)
        let store = makeIsolatedStore()
        await store.addVideoReferences([first, first, link, second, other, a])
        XCTAssertNil(store.selectedFolderURL)
        XCTAssertEqual(store.projects.count, 2)
        let originals = Set([first, second].map { $0.resolvingSymlinksInPath().path })
        XCTAssertEqual(Set(store.projects.map { store.videoURL(for: $0).path }), originals)
        let item = try XCTUnwrap(store.projects.first)
        store.rename(item.id, to: "Local title")
        await store.addVideoReferences([hardLink, first, second])
        XCTAssertEqual(store.projects.count, 2)
        let reopened = makeIsolatedStore()
        XCTAssertEqual(reopened.projects.first { $0.id == item.id }?.title, "Local title")
        XCTAssertEqual(Set(reopened.projects.map { reopened.videoURL(for: $0).path }), originals)
        reopened.removeReference(item)
        XCTAssertEqual(makeIsolatedStore().projects.count, 1)
        XCTAssertTrue(originals.allSatisfy { fm.fileExists(atPath: $0) })
        XCTAssertTrue(reopened.trashedProjects.isEmpty)
        let videos = fm.enumerator(atPath: store.rootDir.path)?.allObjects as? [String]
        XCTAssertFalse(try XCTUnwrap(videos).contains { $0.hasSuffix(".mp4") })
    }

    func testBatchReferencesAndFolderShareOneList() async throws {
        let (store, original, url) = try await reviewSource(video: 1, audio: 1)
        let other = tempDir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: other)
        await store.addVideoReferences([url, other])
        await store.refreshFolder()
        XCTAssertEqual(store.projects.count, 2)
        XCTAssertEqual(store.projects.first { $0.referencedPath == nil }?.id, original.id)
        let external = try XCTUnwrap(store.projects.first { $0.referencedPath != nil })
        XCTAssertEqual(store.videoURL(for: external).path, other.resolvingSymlinksInPath().path)
        XCTAssertEqual(store.originalForExport(sourceURL: store.videoURL(for: external), projectID: external.id)?.id, external.id)
    }

    func testWriteSplitPointsJSONWithOriginalTimeAndMultiPassReEdit() throws {
        let dir = tempDir.appendingPathComponent("orig_time_json", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. First pass from root RAW.mp4 (120s), keeping [10, 30] and [50, 80] -> RAW_v1.mp4 (50s)
        let v1URL = dir.appendingPathComponent("RAW_v1.mp4")
        try Data("v1".utf8).write(to: v1URL)
        let v1Clips = [
            ClipSegment(id: "c1", srcStart: 10, srcEnd: 30, markedDelete: false, tag: ""),
            ClipSegment(id: "c2", srcStart: 50, srcEnd: 80, markedDelete: false, tag: "")
        ]
        let v1JSON = try XCTUnwrap(MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: v1URL,
            sourceFileName: "RAW.mp4",
            title: "RAW",
            keptClips: v1Clips,
            sourceDuration: 120,
            parentDocument: nil,
            useOriginalTime: true
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1JSON.path))

        let v1Doc = try XCTUnwrap(MediaEngine.splitDocument(for: v1URL))
        XCTAssertEqual(v1Doc.originalSourceFileName, "RAW.mp4")
        XCTAssertEqual(v1Doc.originalDuration ?? -1, 120, accuracy: 0.001)
        XCTAssertEqual(v1Doc.sourceDuration ?? -1, 120, accuracy: 0.001)
        XCTAssertEqual(v1Doc.timeReference, "original")
        XCTAssertEqual(v1Doc.totalDuration, 50, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments.count, 2)
        XCTAssertEqual(v1Doc.segments[0].sourceStart, 10, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[0].sourceEnd, 30, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[0].relativeStart ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[0].relativeEnd ?? -1, 30, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[1].sourceStart, 50, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[1].sourceEnd, 80, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[1].relativeStart ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(v1Doc.segments[1].relativeEnd ?? -1, 80, accuracy: 0.001)

        // 2. Second pass from RAW_v1.mp4 (50s), keeping [5, 25] (crosses boundary 20) and [35, 45] -> RAW_v2.mp4 (30s)
        let v2URL = dir.appendingPathComponent("RAW_v2.mp4")
        try Data("v2".utf8).write(to: v2URL)
        let v2Clips = [
            ClipSegment(id: "d1", srcStart: 5, srcEnd: 25, markedDelete: false, tag: ""),
            ClipSegment(id: "d2", srcStart: 35, srcEnd: 45, markedDelete: false, tag: "")
        ]
        XCTAssertNotNil(MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: v2URL,
            sourceFileName: "RAW_v1.mp4",
            title: "RAW_v1",
            keptClips: v2Clips,
            sourceDuration: 50,
            parentDocument: v1Doc,
            useOriginalTime: true
        ))

        let v2Doc = try XCTUnwrap(MediaEngine.splitDocument(for: v2URL))
        XCTAssertEqual(v2Doc.originalSourceFileName, "RAW.mp4")
        XCTAssertEqual(v2Doc.originalDuration ?? -1, 120, accuracy: 0.001)
        XCTAssertEqual(v2Doc.sourceDuration ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(v2Doc.timeReference, "original")
        XCTAssertEqual(v2Doc.totalDuration, 30, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segmentCount, 3)
        XCTAssertEqual(v2Doc.splitPoints.count, 2)
        // [5, 20] -> original [15, 30]
        XCTAssertEqual(v2Doc.segments[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[0].end, 15, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[0].sourceStart, 15, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[0].sourceEnd, 30, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[0].relativeStart ?? -1, 5, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[0].relativeEnd ?? -1, 20, accuracy: 0.001)
        // [20, 25] -> original [50, 55]
        XCTAssertEqual(v2Doc.segments[1].start, 15, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[1].end, 20, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[1].sourceStart, 50, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[1].sourceEnd, 55, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[1].relativeStart ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[1].relativeEnd ?? -1, 25, accuracy: 0.001)
        // [35, 45] -> original [65, 75]
        XCTAssertEqual(v2Doc.segments[2].start, 20, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[2].end, 30, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[2].sourceStart, 65, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[2].sourceEnd, 75, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[2].relativeStart ?? -1, 35, accuracy: 0.001)
        XCTAssertEqual(v2Doc.segments[2].relativeEnd ?? -1, 45, accuracy: 0.001)

        // 3. Third pass from RAW_v2.mp4 (30s), keeping [10, 25] -> spans all 3 segments back to RAW.mp4
        let v3URL = dir.appendingPathComponent("RAW_v3.mp4")
        try Data("v3".utf8).write(to: v3URL)
        let v3Clips = [ClipSegment(id: "e1", srcStart: 10, srcEnd: 25, markedDelete: false, tag: "")]
        XCTAssertNotNil(MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: v3URL,
            sourceFileName: "RAW_v2.mp4",
            title: "RAW_v2",
            keptClips: v3Clips,
            sourceDuration: 30,
            parentDocument: v2Doc,
            useOriginalTime: true
        ))

        let v3Doc = try XCTUnwrap(MediaEngine.splitDocument(for: v3URL))
        XCTAssertEqual(v3Doc.originalSourceFileName, "RAW.mp4")
        XCTAssertEqual(v3Doc.originalDuration ?? -1, 120, accuracy: 0.001)
        XCTAssertEqual(v3Doc.sourceDuration ?? -1, 30, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segmentCount, 3)
        XCTAssertEqual(v3Doc.segments[0].sourceStart, 25, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segments[0].sourceEnd, 30, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segments[1].sourceStart, 50, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segments[1].sourceEnd, 55, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segments[2].sourceStart, 65, accuracy: 0.001)
        XCTAssertEqual(v3Doc.segments[2].sourceEnd, 70, accuracy: 0.001)

        // 4. Disabled mode writes none of the new optional fields
        let legacyURL = dir.appendingPathComponent("LEGACY.mp4")
        try Data("legacy".utf8).write(to: legacyURL)
        XCTAssertNotNil(MediaEngine.writeSplitPointsJSON(
            forExportedVideoURL: legacyURL,
            sourceFileName: "RAW.mp4",
            title: "LEGACY",
            keptClips: v1Clips,
            sourceDuration: 120,
            parentDocument: v1Doc,
            useOriginalTime: false
        ))
        let legacyDoc = try XCTUnwrap(MediaEngine.splitDocument(for: legacyURL))
        XCTAssertNil(legacyDoc.originalSourceFileName)
        XCTAssertNil(legacyDoc.originalDuration)
        XCTAssertNil(legacyDoc.sourceDuration)
        XCTAssertNil(legacyDoc.timeReference)
        XCTAssertNil(legacyDoc.segments[0].relativeStart)
        XCTAssertNil(legacyDoc.segments[0].relativeEnd)
    }
}
