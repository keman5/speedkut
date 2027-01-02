import AVFoundation
import XCTest
@testable import SpeedCutMac

final class MultiTrackTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeedCutMultiTrackTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeAsset(name: String, duration: Double, hasVideo: Bool = true, hasAudio: Bool = true) -> MediaAssetRef {
        MediaAssetRef(
            id: UUID(),
            displayName: name,
            filePath: tempDir.appendingPathComponent("\(name).mp4").path,
            bookmarkData: nil,
            duration: duration,
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            naturalWidth: hasVideo ? 1280 : nil,
            naturalHeight: hasVideo ? 720 : nil,
            isAudioOnly: !hasVideo
        )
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

    func testMultiTrackTimelineFromSingleVideoAndRepack() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let project = VideoProject(
            id: UUID(),
            title: "Main",
            videoFileName: "main.mp4",
            duration: 20,
            createdAt: now,
            updatedAt: now,
            clips: [
                ClipSegment(id: "c1", srcStart: 0, srcEnd: 6, markedDelete: false, tag: ""),
                ClipSegment(id: "c2", srcStart: 6, srcEnd: 14, markedDelete: false, tag: "")
            ]
        )

        var mt = MultiTrackTimeline.fromSingleVideo(
            project: project,
            videoURL: tempDir.appendingPathComponent("main.mp4"),
            bookmark: nil
        )
        XCTAssertEqual(mt.tracks.count, 1)
        XCTAssertEqual(mt.mainVideoTrack?.clips.count, 2)
        XCTAssertEqual(mt.mainVideoTrack?.clips[1].timelineStart ?? -1, 6.0, accuracy: 0.001)

        let second = makeAsset(name: "Second", duration: 5.0)
        let appended = mt.appendVideoToMainTrack(asset: second)
        XCTAssertEqual(appended.timelineStart, 14.0, accuracy: 0.001)
        XCTAssertEqual(mt.totalDuration, 19.0, accuracy: 0.001)

        // Move appended clip left once -> index 1
        XCTAssertTrue(mt.moveMainClip(clipID: appended.id, offset: -1))
        XCTAssertEqual(mt.mainVideoTrack?.clips[1].id, appended.id)
        XCTAssertEqual(mt.mainVideoTrack?.clips[1].timelineStart ?? -1, 6.0, accuracy: 0.001)
        XCTAssertEqual(mt.mainVideoTrack?.clips[2].timelineStart ?? -1, 11.0, accuracy: 0.001)

        // Delete middle clip -> magnetic repack
        let mainID = mt.mainVideoTrack!.id
        XCTAssertTrue(mt.deleteClip(trackID: mainID, clipID: appended.id))
        XCTAssertEqual(mt.mainVideoTrack?.clips.count, 2)
        XCTAssertEqual(mt.mainVideoTrack?.clips[1].timelineStart ?? -1, 6.0, accuracy: 0.001)
        XCTAssertEqual(mt.totalDuration, 14.0, accuracy: 0.001)
    }

    func testMultiTrackSplitTrimAndFreeTrackMove() {
        var mt = MultiTrackTimeline.empty()
        let v1 = makeAsset(name: "V1", duration: 12)
        mt.appendVideoToMainTrack(asset: v1)
        let mainID = mt.mainVideoTrack!.id
        let firstClipID = mt.mainVideoTrack!.clips[0].id

        // Split main track at 4.0s
        XCTAssertTrue(mt.splitClip(trackID: mainID, clipID: firstClipID, at: 4.0))
        XCTAssertEqual(mt.mainVideoTrack?.clips.count, 2)
        XCTAssertEqual(mt.mainVideoTrack?.clips[0].duration ?? 0, 4.0, accuracy: 0.001)
        XCTAssertEqual(mt.mainVideoTrack?.clips[1].timelineStart ?? 0, 4.0, accuracy: 0.001)
        // Too close to edge must fail
        XCTAssertFalse(mt.splitClip(trackID: mainID, clipID: firstClipID, at: 0.05))

        // Add overlay track and two clips; verify non-overlapping placement
        let overlay = mt.addOverlayVideoTrack()
        let b1 = makeAsset(name: "B1", duration: 3.0)
        let b2 = makeAsset(name: "B2", duration: 3.0)
        let placed1 = mt.insertClip(asset: b1, onTrack: overlay.id, at: 2.0)!
        let placed2 = mt.insertClip(asset: b2, onTrack: overlay.id, at: 3.0)!
        XCTAssertEqual(placed1.timelineStart, 2.0, accuracy: 0.001)
        XCTAssertEqual(placed2.timelineStart, 5.0, accuracy: 0.001, "Overlapping insert must snap after conflicting clip")

        // Moving placed2 onto placed1 snaps to placed1.timelineEnd (5.0), unchanged -> returns false
        XCTAssertFalse(mt.moveFreeClip(trackID: overlay.id, clipID: placed2.id, toTimelineStart: 2.5))
        let snapped2 = mt.clip(trackID: overlay.id, clipID: placed2.id)!
        XCTAssertEqual(snapped2.timelineStart, placed1.timelineEnd, accuracy: 0.001)

        // Moving placed2 to a free position (9.0) succeeds
        XCTAssertTrue(mt.moveFreeClip(trackID: overlay.id, clipID: placed2.id, toTimelineStart: 9.0))
        let moved2 = mt.clip(trackID: overlay.id, clipID: placed2.id)!
        XCTAssertEqual(moved2.timelineStart, 9.0, accuracy: 0.001)

        // Trim placed1 srcStart forward -> right edge stays anchored
        let oldRight = placed1.timelineEnd
        XCTAssertTrue(mt.trimClip(trackID: overlay.id, clipID: placed1.id, newSrcStart: 1.0, newSrcEnd: 3.0))
        let trimmed1 = mt.clip(trackID: overlay.id, clipID: placed1.id)!
        XCTAssertEqual(trimmed1.duration, 2.0, accuracy: 0.001)
        XCTAssertEqual(trimmed1.timelineEnd, oldRight, accuracy: 0.001)
    }

    func testMultiTrackOverlayZOrderCoversMainTrack() {
        var mt = MultiTrackTimeline.empty()
        let mainAsset = makeAsset(name: "Main", duration: 10)
        mt.appendVideoToMainTrack(asset: mainAsset)

        let v2 = mt.addOverlayVideoTrack()
        let v3 = mt.addOverlayVideoTrack()
        let broll2 = makeAsset(name: "Broll2", duration: 4)
        let broll3 = makeAsset(name: "Broll3", duration: 2)
        mt.insertClip(asset: broll2, onTrack: v2.id, at: 2.0)
        mt.insertClip(asset: broll3, onTrack: v3.id, at: 3.0)

        // t=1 -> main
        XCTAssertEqual(mt.activeVideoClip(at: 1.0, skipMarked: true)?.track.name, "V1")
        // t=2.5 -> V2 covers V1
        XCTAssertEqual(mt.activeVideoClip(at: 2.5, skipMarked: true)?.track.name, "V2")
        // t=3.5 -> V3 covers V2 and V1
        XCTAssertEqual(mt.activeVideoClip(at: 3.5, skipMarked: true)?.track.name, "V3")

        // Hide V3 -> falls back to V2
        if let v3Idx = mt.tracks.firstIndex(where: { $0.id == v3.id }) {
            mt.tracks[v3Idx].isHidden = true
        }
        XCTAssertEqual(mt.activeVideoClip(at: 3.5, skipMarked: true)?.track.name, "V2")
    }

    func testMultiTrackCompactedForExport() {
        var mt = MultiTrackTimeline.empty()
        let mainAsset = makeAsset(name: "Main", duration: 12)
        let c0 = mt.appendVideoToMainTrack(asset: mainAsset)
        let mainID = mt.mainVideoTrack!.id
        XCTAssertTrue(mt.splitClip(trackID: mainID, clipID: c0.id, at: 4.0))
        let secondID = mt.mainVideoTrack!.clips[1].id
        XCTAssertTrue(mt.splitClip(trackID: mainID, clipID: secondID, at: 8.0))
        // Mark [0, 4] for deletion on main track
        mt.toggleMarkDelete(trackID: mainID, clipID: mt.mainVideoTrack!.clips[0].id)

        let audio = mt.addAudioTrack()
        let bgm = makeAsset(name: "BGM", duration: 5.0, hasVideo: false, hasAudio: true)
        mt.insertClip(asset: bgm, onTrack: audio.id, at: 6.0)

        let compacted = mt.compactedForExport()
        XCTAssertEqual(compacted.mainVideoTrack?.clips.count, 2)
        XCTAssertEqual(compacted.mainVideoTrack?.clips[0].timelineStart ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(compacted.mainVideoTrack?.clips[1].timelineStart ?? -1, 4.0, accuracy: 0.001)
        // BGM originally at 6.0 shifts left by 4.0s -> 2.0s
        XCTAssertEqual(compacted.audioTracks.first?.clips.first?.timelineStart ?? -1, 2.0, accuracy: 0.001)
    }

    func testMultiTrackCompositionEngineBuildWithRealMedia() async throws {
        let v1URL = tempDir.appendingPathComponent("v1.mp4")
        let v2URL = tempDir.appendingPathComponent("v2.mp4")
        let a1URL = tempDir.appendingPathComponent("a1.m4a")

        try runFFmpeg([
            "-f", "lavfi", "-i", "color=c=blue:s=320x180:r=30:d=2",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", v1URL.path
        ])
        try runFFmpeg([
            "-f", "lavfi", "-i", "color=c=red:s=320x180:r=30:d=1",
            "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000:duration=1",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", v2URL.path
        ])
        try runFFmpeg([
            "-f", "lavfi", "-i", "sine=frequency=220:sample_rate=48000:duration=2",
            "-c:a", "aac", a1URL.path
        ])

        let ref1 = try await XCTUnwrapAsync(await MultiTrackCompositionEngine.probeAsset(url: v1URL, createBookmark: false))
        let ref2 = try await XCTUnwrapAsync(await MultiTrackCompositionEngine.probeAsset(url: v2URL, createBookmark: false))
        let refA = try await XCTUnwrapAsync(await MultiTrackCompositionEngine.probeAsset(url: a1URL, createBookmark: false))

        var mt = MultiTrackTimeline.empty()
        mt.appendVideoToMainTrack(asset: ref1)
        let overlay = mt.addOverlayVideoTrack()
        mt.insertClip(asset: ref2, onTrack: overlay.id, at: 0.5)
        let audio = mt.addAudioTrack()
        mt.insertClip(asset: refA, onTrack: audio.id, at: 0.0)

        let built = try await MultiTrackCompositionEngine.build(timeline: mt, forExport: true)
        defer { built.stopScopedAccess() }

        XCTAssertEqual(built.duration, 2.0, accuracy: 0.15)
        XCTAssertEqual(built.composition.tracks(withMediaType: .video).count, 2)
        XCTAssertEqual(built.composition.tracks(withMediaType: .audio).count, 3)
        let vc = try XCTUnwrap(built.videoComposition)
        // Expected intervals: [0, 0.5], [0.5, 1.5], [1.5, 2.0]
        XCTAssertGreaterThanOrEqual(vc.instructions.count, 3)
        XCTAssertNotNil(built.audioMix)
        XCTAssertEqual(built.audioMix?.inputParameters.count, 3)
    }

    func testVideoProjectBackwardCompatibleCodableWithAndWithoutMultiTrack() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var mt = MultiTrackTimeline.empty()
        mt.appendVideoToMainTrack(asset: makeAsset(name: "ClipA", duration: 8))
        _ = mt.addOverlayVideoTrack()

        let project = VideoProject(
            id: UUID(),
            title: "Multi",
            videoFileName: "multi",
            duration: 8,
            folderKey: "multitrack",
            createdAt: now,
            updatedAt: now,
            clips: [],
            multiTrack: mt
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        let data = try enc.encode(project)
        let roundTrip = try dec.decode(VideoProject.self, from: data)
        XCTAssertTrue(roundTrip.isMultiTrack)
        XCTAssertEqual(roundTrip.trackCount, 2)
        XCTAssertEqual(roundTrip.clipCount, 1)

        // Legacy JSON without multiTrack key must decode cleanly
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict.removeValue(forKey: "multiTrack")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacy = try dec.decode(VideoProject.self, from: legacyData)
        XCTAssertFalse(legacy.isMultiTrack)
        XCTAssertEqual(legacy.trackCount, 1)
    }

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }
}
