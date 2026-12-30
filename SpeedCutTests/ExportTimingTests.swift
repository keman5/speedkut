import AVFoundation
import XCTest
@testable import SpeedCutMac

/// Independent packet and decoded-frame checks for the two compressed export paths.
final class ExportTimingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> String {
        let paths = ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + tool }
        let executable = try XCTUnwrap(paths.first(where: FileManager.default.isExecutableFile(atPath:)))
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["-v", "error"] + arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0, arguments.joined(separator: " "))
        return String(decoding: data, as: UTF8.self)
    }

    private func movie(_ name: String, _ arguments: [String]) throws -> URL {
        let url = directory.appendingPathComponent(name + ".mp4")
        _ = try run("ffmpeg", ["-nostdin"] + arguments + [url.path])
        return url
    }

    private func clip(_ start: Double, _ end: Double) -> ClipSegment {
        ClipSegment(id: ClipSegment.newID(), srcStart: start, srcEnd: end, markedDelete: false, tag: "")
    }

    private func keyframes(_ file: URL) throws -> [CMTime] {
        let packets = try run("ffprobe", ["-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                                         "-of", "csv=p=0", file.path])
        // All generated fixtures have exact boundaries on the editor's 600 Hz clock.
        return packets.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: ",")
            guard fields.count >= 2, fields[1].contains("K"), !fields[1].contains("D"),
                  let pts = Double(fields[0]), pts > 0 else { return nil }
            return CMTime(value: Int64((pts * 600).rounded()), timescale: 600)
        }
    }

    private func videoTrack(_ asset: AVURLAsset) async throws -> AVAssetTrack {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        return try XCTUnwrap(tracks.first)
    }

    private func frameHashes(_ url: URL, trim: CMTimeRange? = nil) throws -> [Substring] {
        var args = ["-copyts", "-i", url.path, "-map", "0:v:0"]
        if let trim {
            args += ["-vf", "trim=start=\(trim.start.seconds):end=\(trim.end.seconds)"]
        }
        let result = try run("ffmpeg", args + ["-fps_mode", "passthrough", "-f", "framemd5", "-"])
        return result.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: ",").last }
    }

    func testNegativeAACPrimingKeepsMovieZero() throws {
        for container in ["mpegts", "matroska"] {
            let file = directory.appendingPathComponent(container)
            _ = try run("ffmpeg", ["-nostdin", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=1",
                "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=1", "-c:v", "libx264", "-bf", "0",
                "-c:a", "aac", "-avoid_negative_ts", "disabled", "-muxdelay", "0", "-f", container, file.path])
            let start = try run("ffprobe", ["-show_entries", "format=start_time", "-of", "csv=p=0", file.path])
            XCTAssertLessThan(try XCTUnwrap(Double(start.trimmingCharacters(in: .whitespacesAndNewlines))), -0.02)
            let video = try XCTUnwrap(SCOpen(file.path, false, nil))
            defer { SCClose(video) }
            var pixels = [UInt8](repeating: 0, count: 96 * 64 * 4)
            XCTAssertTrue(SCReadVideo(video, 0, &pixels, 96, 64, 96 * 4))
            XCTAssertEqual(SCVideoFrameTime(video), 0, accuracy: 0.00001)
            let audio = try XCTUnwrap(SCOpen(file.path, true, nil))
            defer { SCClose(audio) }
            var pcm = [Float](repeating: 0, count: 960)
            XCTAssertTrue(SCReadMonoAudio(audio, 0, 960, &pcm))
            XCTAssertGreaterThan(pcm.reduce(0) { $0 + abs($1) } / 960, 0.05)
        }
    }

    func testAACCutRetainsPrecedingTransformWindow() async throws {
        let source = try movie("windows", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=9",
            "-f", "lavfi", "-i", "sine=frequency=773:sample_rate=48000:duration=9", "-ac", "2",
            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "30", "-sc_threshold", "0", "-c:a", "aac"])
        let asset = AVURLAsset(url: source)
        let video = try await videoTrack(asset)
        let clips = [clip(0, 3.2), clip(5.12, 8.5)]
        let plan = await ExportTimeline.smartParts(source: source, track: video, clips: clips)
        let parts = try XCTUnwrap(plan)
        let output = try await PacketMovie.write(source: source, asset: asset, video: video, parts: parts,
            clips: clips, work: directory, session: ActiveExportSessionBox(), progress: { _ in })
        // Decode raw media, then apply the actual edit offsets independently. A
        // missing predecessor changes the first 1024 samples after the splice.
        func samples(_ url: URL, name: String) throws -> [Float] {
            let raw = directory.appendingPathComponent(name)
            _ = try run("ffmpeg", ["-nostdin", "-ignore_editlist", "1", "-i", url.path,
                "-map", "0:a:0", "-ac", "1", "-f", "f32le", raw.path])
            return try Data(contentsOf: raw).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        func offsets(_ url: URL) async throws -> [Int] {
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            let segments = try await XCTUnwrap(tracks.first).load(.segments)
            return segments.filter { !$0.isEmpty }.map { Int(($0.timeMapping.source.start.seconds * 48000).rounded()) }
        }
        // Reading raw media alone cannot detect Apple's implicit 2112-sample
        // trim. Match a decoded window on the actual presentation clock.
        func nativePCM(_ url: URL) async throws -> [Float] {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
            ])
            reader.add(output)
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
            guard reader.startReading() else { throw PacketMovie.Failure.sample }
            var bytes = Data()
            while let sample = output.copyNextSampleBuffer(), let block = sample.dataBuffer {
                var buffer = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
                let size = buffer.count
                XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: &buffer), noErr)
                bytes.append(contentsOf: buffer)
            }
            XCTAssertEqual(reader.status, .completed)
            return bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        let inputPCM = try await nativePCM(source)
        let outputPCM = try await nativePCM(output)
        let window = 24000..<36000
        XCTAssertGreaterThanOrEqual(min(inputPCM.count, outputPCM.count), window.upperBound)
        if min(inputPCM.count, outputPCM.count) >= window.upperBound {
            XCTAssertLessThan(zip(inputPCM[window], outputPCM[window]).map { abs($0 - $1) }.max() ?? 1, 0.001)
        }
        let original = try samples(source, name: "input.pcm")
        let result = try samples(output, name: "output.pcm")
        let before = try await offsets(source)
        let after = try await offsets(output)
        XCTAssertEqual(after.count, 2)
        let base = try XCTUnwrap(before.first)
        for (clip, start) in zip(clips, after) {
            let reference = base + Int((clip.srcStart * 48000).rounded())
            let actual = result.dropFirst(start).prefix(1024)
            let expected = original.dropFirst(reference).prefix(1024)
            XCTAssertEqual(actual.count, 1024)
            XCTAssertEqual(expected.count, 1024)
            XCTAssertLessThan(zip(actual, expected).map { abs($0 - $1) }.max() ?? 1, 0.001)
        }
    }

    func testSequentialWritersReplaceOnlyCompletedMovies() async throws {
        let source = try movie("writer", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
            "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2", "-c:v", "libx264", "-c:a", "aac"])
        let output = directory.appendingPathComponent("export.mp4")
        for index in 0..<8 {
            let length = 0.6 + Double(index) / 10
            try await DecodedExport.write(source: source, clips: [clip(0, length)], output: output,
                                          session: ActiveExportSessionBox(), progress: { _ in })
            let asset = AVURLAsset(url: output)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, length, accuracy: 0.035)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertEqual(tracks.count, 1)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(files.contains { $0.hasPrefix("tmp_") })
    }

    func testSharedFractionalBoundariesAndCacheKeys() {
        for rate in [24_000, 30_000, 60_000] {
            let step = 11 * 1001.0 / Double(rate)
            var cursor = CMTime.zero
            for index in 0..<300 {
                let start = Double(index) * step
                let end = Double(index + 1) * step
                let range = ExportTimeline.range(start: start, duration: end - start)
                XCTAssertEqual(range.start, cursor)
                cursor = cursor + range.duration
                XCTAssertEqual(cursor, CMTime(value: Int64((index + 1) * 11 * 1001), timescale: Int32(rate)))
            }
        }
        func key(_ end: Double) -> String {
            PreExportCache.fileName(stamp: "sample", chunk: ExportChunk(index: 0, srcStart: 0, srcEnd: end))
        }
        XCTAssertNotEqual(key(1), key(1 + 1.0 / 48_000))
        XCTAssertEqual(key(1), key(1.nextDown))
    }

    func testDecoderReplaysAfterDrainingShortMovie() throws {
        let url = try movie("tail", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.8",
            "-f", "lavfi", "-i", "sine=frequency=550:sample_rate=48000:duration=0.8",
            "-c:v", "libx264", "-bf", "2", "-c:a", "aac"
        ])
        let video = try XCTUnwrap(SCOpen(url.path, false, nil))
        defer { SCClose(video) }
        let audio = try XCTUnwrap(SCOpen(url.path, true, nil))
        defer { SCClose(audio) }
        func frame(_ second: Double) -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: 96 * 64 * 4)
            XCTAssertTrue(SCReadVideo(video, second, &pixels, 96, 64, 96 * 4))
            return pixels
        }
        let head = frame(0.08)
        let tail = frame(0.96)
        XCTAssertNotEqual(head, tail)
        XCTAssertEqual(frame(0.08), head)
        var samples = [Float](repeating: 0, count: 48_000)
        XCTAssertTrue(SCReadMonoAudio(audio, 0, 48_000, &samples))
        for offset in [38_100, 4_800] {
            var replay = [Float](repeating: 0, count: 240)
            XCTAssertTrue(SCReadMonoAudio(audio, Int64(offset), 240, &replay))
            XCTAssertGreaterThan(replay.map { abs($0) }.max() ?? 0, 0.05)
            let error = zip(replay, samples[offset...]).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThan(error, 0.01)
        }
    }

    func testReeditMixedMovieWithShortAudioAndSubTenthCut() async throws {
        let source = try movie("short-sound", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=14",
            "-f", "lavfi", "-i", "sine=sample_rate=44100:duration=13.6",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-bf", "0", "-c:a", "aac"
        ])
        let asset = AVURLAsset(url: source)
        let track = try await videoTrack(asset)
        let clips = [clip(0, 4.5), clip(5.5, 14)]
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let work = directory.appendingPathComponent("first")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let first = try await PacketMovie.write(source: source, asset: asset, video: track,
            parts: XCTUnwrap(plan), clips: clips, work: work, session: ActiveExportSessionBox(), progress: { _ in })
        let expected = try await ExportTimeline.native(asset: asset, clips: clips)
        try await expected.validate(first)
        let edited = AVURLAsset(url: first)
        let video = try await videoTrack(edited)
        let formats = try await video.load(.formatDescriptions)
        XCTAssertGreaterThan(formats.count, 1)
        let audio = try await edited.loadTracks(withMediaType: .audio)
        let sound = try await XCTUnwrap(audio.first).load(.timeRange)
        XCTAssertEqual(sound.end.seconds, 12.6, accuracy: 0.025)
        // The isolated 2-frame selection cannot use PacketMovie's 100 ms edge encoder.
        let cuts = [clip(0, 2.0 / 30), clip(2, 11)]
        let second = try await MediaEngine.exportMixed(sourceURL: first, asset: edited, clips: cuts,
            outputDir: work, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(second)
        let timeline = try await ExportTimeline.native(asset: edited, clips: cuts)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: edited, clips: cuts)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: work.path).allSatisfy { !$0.hasPrefix("edges-") })
    }

    func testMixedPlanMapsDiscontinuousVideoEditsOnBothSidesOfCut() async throws {
        let source = try movie("raw", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=40",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-bf", "0"
        ])
        let url = directory.appendingPathComponent("edited.mov")
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        try movie.writeHeader(to: url, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: url, options: nil)
        let input = AVURLAsset(url: source)
        for (i, start) in [0.5, 13.25, 27.5].enumerated() {
            try movie.insertTimeRange(ExportTimeline.range(start: start, duration: 10), of: input,
                at: CMTime(value: Int64(10 * i), timescale: 1), copySampleData: true)
        }
        try movie.writeHeader(to: url, fileType: .mov, options: [])
        let asset = AVURLAsset(url: url)
        let video = try await videoTrack(asset)
        let segments = try await video.load(.segments)
        XCTAssertEqual(segments.count, 3)
        let clips = [clip(0, 6.25), clip(12.5, 29.5)]
        let plan = await ExportTimeline.smartParts(source: url, track: video, clips: clips)
        let copies = try XCTUnwrap(plan).filter(\.copy)
        XCTAssertEqual(copies.map { $0.range.start.seconds }, [1.5, 12.75])
        XCTAssertEqual(copies.map { $0.range.end.seconds }, [5.5, 28.5])
        let split = await ExportTimeline.smartParts(source: url, track: video, clips: clips, splitEdits: true)
        let packetParts = try XCTUnwrap(split)
        XCTAssertTrue(packetParts.allSatisfy { part in
            segments.contains { edit in
                edit.timeMapping.target.containsTime(part.range.start) && part.range.end <= edit.timeMapping.target.end
            }
        })
        let direct = await ExportTimeline.canCopyVideo(source: url, track: video,
            ranges: [CMTimeRange(start: .zero, duration: CMTime(value: 30, timescale: 1))])
        XCTAssertFalse(direct)
        let result = try await MediaEngine.exportMixed(sourceURL: url, asset: asset, clips: clips,
            outputDir: directory, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(result)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
    }

    func testLongUncopyableSelectionPreservesBothNeighbors() async throws {
        let source = try movie("isolated-gop", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=108",
            "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=108",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "3000", "-sc_threshold", "0",
            "-bf", "0", "-force_key_frames", "0,4,100,104", "-c:a", "aac"
        ])
        let asset = AVURLAsset(url: source)
        let track = try await videoTrack(asset)
        let clips = [clip(0, 4), clip(5, 97), clip(100, 104)]
        let ranges = clips.map { ExportTimeline.range(start: $0.srcStart, duration: $0.duration) }
        let allowed = await ExportTimeline.copyableRanges(source: source, track: track, ranges: ranges)
        XCTAssertEqual(allowed, [true, false, true])
        let allSafe = await ExportTimeline.canCopyVideo(source: source, track: track, ranges: ranges)
        XCTAssertFalse(allSafe)
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let parts = try XCTUnwrap(plan)
        XCTAssertEqual(parts.map(\.copy), [true, false, true])
        XCTAssertEqual(parts.map(\.range), ranges)
        XCTAssertEqual(parts.map { $0.targetStart.seconds }, [0, 4, 96])
        let result = try await MediaEngine.exportMixed(sourceURL: source, asset: asset, clips: clips,
            outputDir: directory, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let output = try XCTUnwrap(result)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
        func packetHashes(_ file: URL) throws -> [String] {
            let json = try run("ffprobe", ["-select_streams", "v:0", "-show_packets", "-show_data_hash", "sha256",
                "-show_entries", "packet=data_hash", "-of", "json", file.path])
            let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            let packets = try XCTUnwrap(object?["packets"] as? [[String: Any]])
            return try packets.map { try XCTUnwrap($0["data_hash"] as? String) }
        }
        let original = try packetHashes(source)
        let exported = try packetHashes(output)
        XCTAssertEqual(original.count, 1080)
        XCTAssertEqual(Array(exported.prefix(40)), Array(original.prefix(40)))
        XCTAssertEqual(Array(exported.suffix(40)), Array(original.dropFirst(1000).prefix(40)))
        let rejected = await ExportTimeline.smartParts(source: source, track: track, clips: [clips[1]])
        XCTAssertNil(rejected)
    }

    func testOneBadSyncPointOnlyRejectsItsAdjacentRanges() async throws {
        let source = try movie("shared-edge", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=10",
            "-c:v", "libx264", "-g", "48", "-sc_threshold", "0", "-bf", "3"
        ])
        let asset = AVURLAsset(url: source)
        defer { withExtendedLifetime(asset) {} }
        let video = try await videoTrack(asset)
        let times = [0.0, 2, 4.25, 6, 8]
        let ranges = zip(times, times.dropFirst()).map { ExportTimeline.range(start: $0, duration: $1 - $0) }
        let checked = await ExportTimeline.copyableRanges(source: source, track: video, ranges: ranges)
        XCTAssertEqual(checked, [true, false, false, true])
        var mask = [UInt8](repeating: 1, count: 4)
        SCVideoSyncMask(source.path, [2, .nan, 4.25, 6], 4, &mask)
        XCTAssertEqual(mask, [1, 0, 0, 1])
    }

    func testLongCheckpointJoinCopiesSamplesAndPreservesEdits() async throws {
        let source = try movie("checkpoint", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=48",
            "-f", "lavfi", "-i", "sine=sample_rate=44100:duration=48",
            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-c:a", "aac"
        ])
        let clips = [clip(0, 46.5), clip(0, 47)]
        let durations = clips.map { ExportTimeline.range(start: 0, duration: $0.duration).duration }
        let result = try await MediaEngine.stitchChunks(chunkURLs: [source, source],
            outputURL: directory.appendingPathComponent("joined.mp4"), sessionBox: ActiveExportSessionBox(),
            plannedDurations: durations, progressHandler: { _ in })
        XCTAssertTrue(result.usedPassthrough)
        XCTAssertEqual(result.outputURL.pathExtension, "mov")
        let asset = AVURLAsset(url: source)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(result.outputURL)
        try await timeline.validatePictures(result.outputURL, comparing: asset, clips: clips)
        let hashes = try frameHashes(source)
        XCTAssertEqual(try frameHashes(result.outputURL), Array(hashes.prefix(465)) + Array(hashes.prefix(470)))
    }

    func testPictureSamplingStaysInsideEditsAndSkipsGaps() throws {
        func range(_ start: Double, _ duration: Double) -> CMTimeRange {
            ExportTimeline.range(start: start, duration: duration)
        }
        let edits = (0..<20).map { range(Double($0), 1) }
        let movie = ExportTimeline(duration: 20, video: edits, audio: [])
        let samples = movie.pictureSamples(clips: [clip(0, 20)])
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(try XCTUnwrap(samples.first).time.seconds, 0.12, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(samples.last).time.seconds, 19.88, accuracy: 0.001)
        for sample in samples {
            let edit = try XCTUnwrap(edits.first { $0.containsTime(sample.time) })
            XCTAssertGreaterThan(sample.before, .zero)
            XCTAssertGreaterThan(sample.after, .zero)
            XCTAssertTrue(edit.containsTime(sample.time - sample.before))
            XCTAssertTrue(edit.containsTime(sample.time + sample.after))
        }
        let gap = ExportTimeline(duration: 30, video: [range(1, 3), range(12, 2), range(25, 4)], audio: [])
        let checks = gap.pictureSamples(clips: [clip(0, 30)])
        XCTAssertEqual(checks.count, 3)
        for (sample, span) in zip(checks, gap.video) {
            XCTAssertTrue(span.containsTime(sample.time))
        }
        let full = ExportTimeline.full(duration: 20, video: true, audio: false)
        let cut = full.pictureSamples(clips: [clip(0, 10), clip(13, 23)])
        let middle = try XCTUnwrap(cut.dropFirst().first)
        XCTAssertGreaterThan((middle.time - middle.before).seconds, 10)
        XCTAssertLessThan((middle.time + middle.after).seconds, 11)
    }

    func testVerificationProgressCannotExtendTotalBudget() async throws {
        do {
            _ = try await ExportTimeline.verifyOutput(session: ActiveExportSessionBox(),
                timeout: .seconds(1), budget: .milliseconds(150)) { checked in
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(25))
                    checked()
                }
                return nil
            }
            XCTFail("A late result must not authorize delivery")
        } catch is ExportTimeline.VerificationTimeout {}
    }

    func testVerificationKeepsWorkingWhilePicturesComplete() async throws {
        _ = try await ExportTimeline.verifyOutput(session: ActiveExportSessionBox(), timeout: .seconds(1)) { checked in
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(300))
                checked()
            }
            return nil
        }
    }

    func testLongFractionalCutsCopyInteriorAcrossAdjacentSelections() async throws {
        let source = try movie("long-cuts", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30000/1001:duration=647",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=647",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "120", "-bf", "3", "-c:a", "aac"
        ])
        let clips = [clip(8.083333333333295, 132.47516636821567), clip(141.2085, 268.9296),
                     clip(276.94627, 374.240515), clip(386.5905, 409.79695), clip(415.36362, 423.50357),
                     clip(436.29, 619.90160075), clip(619.90160075, 646.63479)]
        let asset = await AVURLAsset.editingAsset(for: source)
        let track = try await videoTrack(asset)
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let parts = try XCTUnwrap(plan)
        XCTAssertGreaterThan(parts.filter(\.copy).reduce(0.0) { $0 + $1.range.duration.seconds }, 530)
        let output = try await MediaEngine.exportMixed(sourceURL: source, asset: asset, clips: clips,
            outputDir: directory, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
        let file = try XCTUnwrap(output)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(file)
        try await timeline.validatePictures(file, comparing: asset, clips: clips)
    }

    func testPacketMovieCopiesTrimmedVideoWithFractionalPreroll() async throws {
        let base = try movie("uncut", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=2997/100:duration=125",
            "-f", "lavfi", "-i", "sine=sample_rate=44100:duration=125",
            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "250",
            "-sc_threshold", "0", "-video_track_timescale", "11988", "-c:a", "aac"
        ])
        let source = try movie("trimmed", ["-ss", "2.233", "-i", base.path, "-t", "120",
                                            "-c", "copy", "-video_track_timescale", "11988"])
        let asset = await AVURLAsset.editingAsset(for: source)
        let track = try await videoTrack(asset)
        let edits = try await track.load(.segments)
        let offset = try XCTUnwrap(edits.first?.timeMapping.source.start)
        XCTAssertEqual(offset.seconds, 2.233, accuracy: 0.001)
        let clips = [clip(0, 51.41), clip(58.34, 104.75), clip(109.4, 120)]
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let parts = try XCTUnwrap(plan)
        XCTAssertEqual(parts.first?.copy, false)
        let work = directory.appendingPathComponent("edges")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let identity = try XCTUnwrap(ExportSourceIdentity.capture(for: source))
        for limit in [0.51, 0.99] {
            let interrupted = ActiveExportSessionBox()
            do {
                _ = try await PacketMovie.write(source: source, asset: asset, video: track, parts: parts,
                    clips: clips, work: work, resumeSource: identity, session: interrupted,
                    progress: { if $0 >= limit { interrupted.cancel(forBackground: true) } })
                XCTFail("Partial movie published")
            } catch MediaEngineError.exportCancelled {
                XCTAssertTrue(interrupted.wasCancelledForBackground)
            }
            XCTAssertEqual(interrupted.decodedWriteCount, limit == 0.51 ? parts.filter { !$0.copy }.count : 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("stitched.mov").path))
        }
        let session = ActiveExportSessionBox()
        let output = try await PacketMovie.write(source: source, asset: asset, video: track, parts: parts,
            clips: clips, work: work, resumeSource: identity, session: session, progress: { _ in })
        XCTAssertEqual(session.decodedWriteCount, 0)
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)

        func payloads(_ file: URL) throws -> [Substring] {
            let text = try run("ffprobe", ["-ignore_editlist", "1", "-select_streams", "v:0",
                "-show_entries", "packet=data_hash", "-show_data_hash", "sha256", "-of", "csv=p=0", file.path])
            return text.split(separator: "\n")
        }
        let original = Set(try payloads(source))
        let copied = try payloads(output).filter { original.contains($0) }
        XCTAssertGreaterThan(copied.count, 2000)
    }

    func testPacketMovieSeeksAcrossCutsAndChecksEachReference() async throws {
        let source = try movie("alternating", [
            "-f", "lavfi", "-i", "color=black:size=320x180:rate=24:duration=18",
            "-vf", "negate=enable='between(t,6,12)'", "-c:v", "libx264", "-preset", "ultrafast",
            "-bf", "0", "-g", "48", "-sc_threshold", "0"
        ])
        let asset = AVURLAsset(url: source)
        let track = try await videoTrack(asset)
        let clips = [clip(0.5, 5.5), clip(6.5, 11.5), clip(12.5, 17.5)]
        let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
        let parts = try XCTUnwrap(plan)
        XCTAssertEqual(parts.filter { !$0.copy }.count, 6)
        let work = directory.appendingPathComponent("edges")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let output = try await PacketMovie.write(source: source, asset: asset, video: track, parts: parts,
            clips: clips, work: work, session: ActiveExportSessionBox(), progress: { _ in })
        let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
        try await timeline.validate(output)
        try await timeline.validatePictures(output, comparing: asset, clips: clips)
        // Only the middle reference differs. Container duration and all cut times still match.
        do {
            try await timeline.validatePictures(output, comparing: asset, clips: [clips[0], clips[0], clips[2]])
            XCTFail("Expected a mismatched middle picture to fail verification")
        } catch MediaEngineError.exportFailed(let message) {
            XCTAssertEqual(message, L10n.t("export.error.validation_failed"))
        }
    }

    func testPacketMovieRejectsReorderingBeforeEncodingEdges() async throws {
        // Repeat complete 100 s GOP sequences for long inputs without spending an hour encoding.
        for (bFrames, gop, repeats) in [(0, 24, 1), (2, 24, 6), (3, 120, 36), (6, 48, 1)] {
            var args = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=12:duration=100",
                        "-c:v", "libx264", "-preset", "ultrafast", "-g", String(gop), "-bf", String(bFrames),
                        "-x264-params", "b-adapt=0:scenecut=0"]
            if bFrames == 6 {
                args += ["-force_key_frames", "5,12,17,31,64,89", "-movflags", "+frag_keyframe+delay_moov"]
            }
            let base = try movie("base-\(bFrames)", args)
            let source = repeats == 1 ? base : try movie("long-\(repeats)", [
                "-stream_loop", String(repeats - 1), "-i", base.path, "-c", "copy"
            ])
            let asset = AVURLAsset(url: source)
            let track = try await videoTrack(asset)
            let length = Double(100 * repeats)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, length, accuracy: 0.001)
            let pictureTypes = try run("ffprobe", ["-select_streams", "v", "-read_intervals", "%+2",
                                                   "-show_entries", "frame=pict_type", "-of", "csv=p=0", source.path])
            let pictures = pictureTypes.split(separator: "\n").compactMap(\.first)
            let runs = pictures.split(whereSeparator: { $0 != "B" })
            XCTAssertEqual(runs.map(\.count).max() ?? 0, bFrames)
            let keys = try keyframes(source)
            XCTAssertGreaterThan(keys.count, 2)
            let intervals = Set(zip(keys, keys.dropFirst()).map { $1 - $0 })
            XCTAssertEqual(intervals.count > 1, bFrames == 6)
            XCTAssertEqual(intervals.max()?.seconds, Double(gop) / 12)
            let copyable = await ExportTimeline.canCopyVideo(source: source, track: track, ranges: keys.map {
                CMTimeRange(start: .zero, end: $0)
            })
            XCTAssertTrue(copyable, source.lastPathComponent)
            let lastKey = try XCTUnwrap(keys.last)
            for delta in [-1, 1] {
                let time = lastKey + CMTime(value: Int64(delta), timescale: 12)
                let accepted = await ExportTimeline.canCopyVideo(source: source, track: track,
                                                                ranges: [CMTimeRange(start: .zero, end: time)])
                XCTAssertFalse(accepted, source.lastPathComponent)
            }
            let reader = SCOpenPackets(source.path, false)
            XCTAssertEqual(reader == nil, bFrames > 0)
            SCFreePackets(reader)
            let clips = [clip(0.5, length - 0.5)]
            let plan = await ExportTimeline.smartParts(source: source, track: track, clips: clips)
            let parts = try XCTUnwrap(plan, source.lastPathComponent)
            XCTAssertEqual(parts.map(\.copy), [false, true, false])
            let work = directory.appendingPathComponent("edges-\(bFrames)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let session = ActiveExportSessionBox()
            do {
                _ = try await PacketMovie.write(source: source, asset: asset, video: track, parts: parts,
                                                clips: clips, work: work, session: session, progress: { _ in })
                XCTAssertEqual(bFrames, 0)
            } catch PacketMovie.Failure.unsupported {
                XCTAssertGreaterThan(bFrames, 0)
            }
            XCTAssertEqual(session.decodedWriteCount, bFrames == 0 ? 2 : 0, source.lastPathComponent)
            if bFrames == 6 {
                let fallback = ActiveExportSessionBox()
                let output = try await MediaEngine.exportMixed(sourceURL: source, asset: asset, clips: clips,
                    outputDir: directory, sessionBox: fallback, progressHandler: { _ in })
                let exported = try XCTUnwrap(output)
                let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
                try await timeline.validate(exported)
                try await timeline.validatePictures(exported, comparing: asset, clips: clips)
                XCTAssertEqual(fallback.decodedWriteCount, 0)
            }
        }
    }

    func testReorderedTransportStreamWithNegativeStart() throws {
        let file = directory.appendingPathComponent("negative.ts")
        _ = try run("ffmpeg", ["-nostdin", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=8",
                               "-c:v", "libx264", "-bf", "3", "-g", "48", "-sc_threshold", "0",
                               "-muxdelay", "0", "-avoid_negative_ts", "disabled", "-output_ts_offset", "-0.5", file.path])
        let start = try run("ffprobe", ["-show_entries", "format=start_time", "-of", "csv=p=0", file.path])
        XCTAssertEqual(try XCTUnwrap(Double(start.trimmingCharacters(in: .whitespacesAndNewlines))), -0.5)
        let offsets = try keyframes(file).map { $0.seconds + 0.5 }
        XCTAssertEqual(offsets, [2, 4, 6])
        XCTAssertTrue(SCVideoCutsAreSync(file.path, offsets, Int32(offsets.count)))
        XCTAssertFalse(SCVideoCutsAreSync(file.path, [2 + 1.0 / 24], 1))
    }

    func testSyncCutsMatchFFprobeAndExportedFrames() async throws {
        let inputs = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=10",
                      "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=10", "-c:a", "aac"]
        let h264 = inputs + ["-c:v", "libx264", "-g", "48", "-bf", "3", "-x264-params", "b-adapt=0:scenecut=0"]
        let base = try movie("original", h264)
        let delayed = ["-itsoffset", "0.5", "-i", base.path]
        let twoInputs = delayed + ["-i", base.path]
        let negative = try movie("negative", h264 + ["-output_ts_offset", "-0.5", "-avoid_negative_ts", "disabled",
                                                    "-movflags", "+frag_keyframe+delay_moov"])
        let start = try run("ffprobe", ["-show_entries", "format=start_time", "-of", "csv=p=0", negative.path])
        XCTAssertLessThan(try XCTUnwrap(Double(start.trimmingCharacters(in: .whitespacesAndNewlines))), 0)
        let priming = try run("ffprobe", ["-select_streams", "a:0", "-read_intervals", "%+#1",
                                          "-show_entries", "packet=pts_time", "-of", "csv=p=0", base.path])
        XCTAssertTrue(priming.hasPrefix("-"))
        let sources = [
            base, negative,
            try movie("audio-first", twoInputs + ["-map", "0:v", "-map", "1:a", "-c", "copy"]),
            try movie("video-first", twoInputs + ["-map", "1:v", "-map", "0:a", "-c", "copy"]),
            try movie("both-delayed", delayed + ["-c", "copy"]),
            try movie("trimmed", ["-ss", "0.5", "-i", base.path, "-t", "8", "-c", "copy"]),
            try movie("hevc", inputs + ["-c:v", "libx265", "-tag:v", "hvc1", "-x265-params",
                                        "keyint=48:scenecut=0:open-gop=0:b-adapt=0:log-level=error"])
        ]
        for source in sources {
            let asset = AVURLAsset(url: source)
            let track = try await videoTrack(asset)
            let keys = try keyframes(source)
            let name = source.lastPathComponent
            XCTAssertGreaterThanOrEqual(keys.count, 3, name)
            for key in keys {
                for delta in [-1, 0, 1] {
                    let time = key + CMTime(value: Int64(delta), timescale: 24)
                    if time <= .zero { continue }
                    let accepted = await ExportTimeline.canCopyVideo(source: source, track: track,
                                                                    ranges: [CMTimeRange(start: .zero, end: time)])
                    XCTAssertEqual(accepted, delta == 0, "\(name) @ \(time.seconds)")
                }
            }
            let range = CMTimeRange(start: try XCTUnwrap(keys.first),
                                    end: try XCTUnwrap(keys.dropFirst(2).first))
            let output = try await MediaEngine.exportDirectPassthrough(
                sourceURL: source, keptClips: [clip(range.start.seconds, range.end.seconds)],
                outputDir: directory, sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
            let exported = try XCTUnwrap(output, name)
            let expected = try frameHashes(source, trim: range)
            XCTAssertEqual(expected.count, 96, name)
            let actual = try frameHashes(exported)
            XCTAssertEqual(actual.count, expected.count, name)
            XCTAssertTrue(actual == expected, "\(name): a decoded frame moved or changed")

            let second = try await MediaEngine.exportDirectPassthrough(
                sourceURL: exported, keptClips: [clip(2, 4)], outputDir: directory.appendingPathComponent("recut"),
                sessionBox: ActiveExportSessionBox(), progressHandler: { _ in })
            let recut = try frameHashes(XCTUnwrap(second, name))
            XCTAssertTrue(recut.elementsEqual(expected.suffix(48)), "\(name): second cut shifted frames")
        }
    }
}
