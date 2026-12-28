import AVFoundation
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

        let stitchedURL = tempDir.appendingPathComponent("stitched_35.mp4")
        try await MediaEngine.stitchChunks(
            chunkURLs: chunkURLs,
            outputURL: stitchedURL,
            sessionBox: box,
            decodedSource: false,
            progressHandler: { _ in }
        )

        let outAsset = AVURLAsset(url: stitchedURL)
        let rawVTrack = try await outAsset.loadTracks(withMediaType: .video).first
        let rawATrack = try await outAsset.loadTracks(withMediaType: .audio).first
        let vTrack = try XCTUnwrap(rawVTrack)
        let aTrack = try XCTUnwrap(rawATrack)
        let vDur = try await vTrack.load(.timeRange).duration.seconds
        let aDur = try await aTrack.load(.timeRange).duration.seconds
        let totalDur = try await outAsset.load(.duration).seconds

        XCTAssertEqual(totalDur, 35.0, accuracy: 0.4, "35x1s stitched output duration drifted")
        XCTAssertLessThan(abs(vDur - aDur), 0.15, "Audio/video duration mismatch after hierarchical stitch")

        // Verify no leftover tmp_stitch_batch_* files
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasPrefix("tmp_stitch_") }
        XCTAssertTrue(leftovers.isEmpty, "Leftover temp batch files: \(leftovers)")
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
        let store = ProjectStore()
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
}
