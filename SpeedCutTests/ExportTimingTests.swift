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
            #if DEBUG
            XCTAssertEqual(session.decodedWriteCount, bFrames == 0 ? 2 : 0, source.lastPathComponent)
            #endif
            if bFrames == 6 {
                let fallback = ActiveExportSessionBox()
                let output = try await MediaEngine.exportMixed(sourceURL: source, asset: asset, clips: clips,
                    outputDir: directory, sessionBox: fallback, progressHandler: { _ in })
                let exported = try XCTUnwrap(output)
                let timeline = try await ExportTimeline.native(asset: asset, clips: clips)
                try await timeline.validate(exported)
                try await timeline.validatePictures(exported, comparing: asset, clips: clips)
                #if DEBUG
                XCTAssertEqual(fallback.decodedWriteCount, 0)
                #endif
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
