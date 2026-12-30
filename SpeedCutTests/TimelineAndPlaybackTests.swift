import AVFoundation
import XCTest
@testable import SpeedCutMac

@MainActor
final class TimelineAndPlaybackTests: XCTestCase {
    func testScrubFrameClockFollowsAudioWithoutReversingBetweenGrains() throws {
        var clock = ScrubFrameClock()
        var frame = try XCTUnwrap(clock.frameTime(target: 2, clip: 0, audio: nil))
        for tick in 1...30 {
            let target = 2 - Double(tick) / 60
            let heard = target + Double(tick % 3) / 60
            let next = try XCTUnwrap(clock.frameTime(target: target, clip: 0, audio: heard))
            XCTAssertLessThan(next, frame)
            XCTAssertGreaterThanOrEqual(next, target)
            XCTAssertLessThanOrEqual(next - target, 0.05)
            frame = next
        }
        XCTAssertGreaterThan(frame, 1.5)
        XCTAssertNil(clock.frameTime(target: 1.5, clip: 0, audio: 1.52))
        XCTAssertEqual(clock.frameTime(target: 1.6, clip: 0, audio: 1.7), 1.6)
        XCTAssertEqual(clock.frameTime(target: 7.0, clip: 1, audio: 1.5), 7.0)
    }

    private func makeTempVideoURL(duration: Double = 30.0) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeedCutTests_VM_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("dummy.mp4")
        try Data("placeholder".utf8).write(to: url)
        return url
    }

    private func makeViewModel(clips: [ClipSegment], duration: Double = 30.0) throws -> EditorViewModel {
        let url = try makeTempVideoURL(duration: duration)
        let project = VideoProject(
            id: UUID(),
            title: "Test",
            originalBaseName: "Test",
            videoFileName: url.lastPathComponent,
            coverFileName: nil,
            duration: duration,
            fileSize: 11,
            createdAt: Date(),
            updatedAt: Date(),
            clips: clips
        )
        let source = EditorSource(asset: AVURLAsset(url: url), decoder: nil)
        return EditorViewModel(
            project: project,
            videoURL: url,
            source: source,
            cacheDir: nil,
            persist: { _ in }
        )
    }

    func testResolveUsesHalfOpenIntervalsAndNeverFallsBackAtBoundary() throws {
        let clips = [
            ClipSegment(id: "c0", srcStart: 0, srcEnd: 10, markedDelete: false, tag: ""),
            ClipSegment(id: "c1", srcStart: 10, srcEnd: 20, markedDelete: false, tag: ""),
            ClipSegment(id: "c2", srcStart: 20, srcEnd: 30, markedDelete: false, tag: ""),
        ]
        let vm = try makeViewModel(clips: clips)
        defer {
            vm.teardown()
            try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent())
        }

        let r0 = try XCTUnwrap(vm.resolve(timelineTime: 0.0))
        XCTAssertEqual(r0.index, 0)
        XCTAssertEqual(r0.srcTime, 0.0, accuracy: 0.0001)

        // Exact boundary 10.0 MUST belong to clip #1, NOT clip #0
        let r1 = try XCTUnwrap(vm.resolve(timelineTime: 10.0))
        XCTAssertEqual(r1.index, 1)
        XCTAssertEqual(r1.srcTime, 10.0, accuracy: 0.0001)

        // Exact boundary 20.0 MUST belong to clip #2, NOT clip #1
        let r2 = try XCTUnwrap(vm.resolve(timelineTime: 20.0))
        XCTAssertEqual(r2.index, 2)
        XCTAssertEqual(r2.srcTime, 20.0, accuracy: 0.0001)

        // Total end 30.0 stays inside final clip #2
        let rEnd = try XCTUnwrap(vm.resolve(timelineTime: 30.0))
        XCTAssertEqual(rEnd.index, 2)
        XCTAssertEqual(rEnd.srcTime, 30.0, accuracy: 0.0001)
    }

    func testSplitUndoRedoAndRangeMarkIdempotence() throws {
        let clips = [
            ClipSegment(id: "c0", srcStart: 0, srcEnd: 20, markedDelete: false, tag: ""),
        ]
        let vm = try makeViewModel(clips: clips, duration: 20)
        defer {
            vm.teardown()
            try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent())
        }

        vm.currentTime = 8.0
        vm.splitAtPlayhead()
        XCTAssertEqual(vm.clips.count, 2)
        XCTAssertEqual(vm.clips[0].srcEnd, 8.0, accuracy: 0.01)
        XCTAssertEqual(vm.clips[1].srcStart, 8.0, accuracy: 0.01)

        // Range mark [5.0, 12.0] across existing split should merge into one marked delete segment
        vm.currentTime = 5.0
        vm.toggleRangeMark()
        XCTAssertTrue(vm.isMarkingRange)
        vm.currentTime = 12.0
        vm.toggleRangeMark()
        XCTAssertFalse(vm.isMarkingRange)
        let marked = vm.clips.filter(\.markedDelete)
        XCTAssertEqual(marked.count, 1)
        XCTAssertEqual(marked[0].srcStart, 5.0, accuracy: 0.05)
        XCTAssertEqual(marked[0].srcEnd, 12.0, accuracy: 0.05)

        // Undo restores the 2-clip state
        vm.undo()
        XCTAssertEqual(vm.clips.count, 2)
        XCTAssertTrue(vm.clips.allSatisfy { !$0.markedDelete })

        // Redo reapplies range mark
        vm.redo()
        XCTAssertEqual(vm.clips.filter(\.markedDelete).count, 1)
    }

    func testRippleDeletionKeepsOtherMarksAndUndoRestoresPlayhead() throws {
        let clips = [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 10, markedDelete: true, tag: "a"),
            ClipSegment(id: "b", srcStart: 10, srcEnd: 20, markedDelete: false, tag: "b"),
            ClipSegment(id: "c", srcStart: 20, srcEnd: 30, markedDelete: false, tag: "c")
        ]
        let vm = try makeViewModel(clips: clips)
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.currentTime = 15
        XCTAssertFalse(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips, clips)
        XCTAssertFalse(vm.canUndo)
        vm.handleTapOnTrack(at: 15)
        let marked = vm.clips
        XCTAssertTrue(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips, [clips[0], clips[2]])
        XCTAssertEqual(vm.totalDuration, 20)
        XCTAssertEqual(vm.currentTime, 10)
        XCTAssertEqual(vm.currentResolution?.srcTime, 20)
        XCTAssertEqual(vm.markedDeleteCount, 1)
        vm.mergeAdjacentClips(at: 0)
        vm.trimBoundary(at: 0, to: 12)
        XCTAssertEqual(vm.clips, [clips[0], clips[2]])
        vm.undo()
        XCTAssertEqual(vm.clips, marked)
        XCTAssertTrue(vm.canDeleteImmediately)
        XCTAssertEqual(vm.currentTime, 15)
        vm.redo()
        vm.currentTime = 14
        vm.executeBatchDelete()
        XCTAssertEqual(vm.currentTime, 4)
        XCTAssertEqual(vm.currentResolution?.srcTime, 24)
        XCTAssertFalse(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips, [clips[2]])
        XCTAssertEqual(EditorViewModel.markSilence(in: vm.clips, silence: [(0, 22)]).first?.srcStart, 20)
    }

    func testFinishedRangeDeletesOnlyLatestSelectionEvenAtNextClipBoundary() throws {
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "all", srcStart: 0, srcEnd: 30, markedDelete: false, tag: "")
        ])
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        for (start, end) in [(2.0, 5.0), (5.0, 12.0)] {
            vm.currentTime = start
            vm.toggleRangeMark()
            vm.currentTime = end
            vm.toggleRangeMark()
        }
        XCTAssertEqual(vm.currentResolution?.clip.srcStart, 12)
        XCTAssertTrue(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [0, 2, 12])
        XCTAssertEqual(vm.clips.map(\.srcEnd), [2, 5, 30])
        XCTAssertEqual(vm.clips.map(\.markedDelete), [false, true, false])
        XCTAssertEqual(vm.currentTime, 5)
        XCTAssertFalse(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.totalDuration, 23)
        vm.undo()
        vm.currentTime = 25
        vm.deleteImmediately()
        XCTAssertEqual(vm.currentTime, 18)
        XCTAssertEqual(vm.currentResolution?.srcTime, 25)
        XCTAssertEqual(vm.totalDuration, 23)
    }

    func testSelectionIncludesShortOverlapAcrossCutWithoutDeletingOlderMarks() throws {
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 10, markedDelete: true, tag: ""),
            ClipSegment(id: "b", srcStart: 10, srcEnd: 30, markedDelete: false, tag: "")
        ])
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.currentTime = 9.95
        vm.toggleRangeMark()
        vm.currentTime = 15
        vm.toggleRangeMark()
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [0, 15])
        XCTAssertEqual(vm.clips.map(\.srcEnd), [9.95, 30])
        XCTAssertEqual(vm.clips.map(\.markedDelete), [true, false])
    }

    func testFinishedReverseRangeAcrossGapDeletesAllSelectedPieces() throws {
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 10, markedDelete: false, tag: ""),
            ClipSegment(id: "b", srcStart: 20, srcEnd: 30, markedDelete: false, tag: "")
        ])
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.currentTime = 13
        vm.toggleRangeMark()
        vm.currentTime = 6
        vm.toggleRangeMark()
        XCTAssertEqual(vm.selectedDeleteIDs.count, 2)
        vm.currentTime = 1
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [0, 23])
        XCTAssertEqual(vm.clips.map(\.srcEnd), [6, 30])
        XCTAssertEqual(vm.currentTime, 1)
    }

    func testTapAndSplitSelectMarkedSideAndUnmarkClearsDeleteTarget() throws {
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 10, markedDelete: false, tag: ""),
            ClipSegment(id: "b", srcStart: 10, srcEnd: 30, markedDelete: false, tag: "")
        ])
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.currentTime = 18
        vm.handleTapOnTrack(at: 2)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.id), ["b"])
        XCTAssertEqual(vm.currentTime, 8)
        vm.splitAtPlayhead(markSide: .left)
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [18])
        vm.undo()
        vm.handleTapOnTrack(at: 2)
        XCTAssertFalse(vm.canDeleteImmediately)
        vm.deleteImmediately()
        XCTAssertEqual(vm.totalDuration, 20)
        vm.currentTime = 12
        vm.toggleRangeMark()
        vm.handleTapOnTrack(at: 16)
        vm.currentTime = 3
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcEnd), [18, 22])
        XCTAssertEqual(vm.currentTime, 3)
    }

    func testReverseRangeDeletePreservesExistingGapsAndRefusesEmptyTimeline() throws {
        let clips = [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 10, markedDelete: false, tag: ""),
            ClipSegment(id: "b", srcStart: 20, srcEnd: 30, markedDelete: false, tag: "")
        ]
        let vm = try makeViewModel(clips: clips)
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.currentTime = 13
        vm.toggleRangeMark()
        vm.currentTime = 6
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [0, 23])
        XCTAssertEqual(vm.clips.map(\.srcEnd), [6, 30])
        XCTAssertEqual(vm.totalDuration, 13)
        XCTAssertEqual(vm.currentResolution?.srcTime, 23)
        XCTAssertFalse(vm.isMarkingRange)
        vm.undo()
        XCTAssertEqual(vm.clips, clips)
        vm.currentTime = 0
        vm.toggleRangeMark()
        vm.currentTime = vm.totalDuration
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips, clips)
        XCTAssertFalse(vm.canUndo)
        vm.cancelRangeMark()
        vm.deleteClip(id: "b")
        XCTAssertEqual(vm.currentTime, 10)
        vm.currentTime = 2
        vm.toggleRangeMark()
        vm.currentTime = 9
        vm.deleteImmediately()
        XCTAssertEqual(vm.clips.map(\.srcStart), [0, 9])
        XCTAssertEqual(vm.clips.map(\.srcEnd), [2, 10])
        XCTAssertNotEqual(vm.clips[0].id, vm.clips[1].id)
    }

    func testLongTimelineZoomReachesOverviewAndZoomsBackFromActualScale() throws {
        let duration = 3.0 * 3600
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "long", srcStart: 0, srcEnd: duration, markedDelete: false, tag: "")
        ], duration: duration)
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.requestVisibleWaveform(width: 390)
        vm.currentTime = duration / 4
        vm.setZoom(0.0037)
        XCTAssertEqual(vm.zoom, 0.0037, accuracy: 1e-10)
        XCTAssertFalse(vm.fitsTimeline)
        XCTAssertGreaterThanOrEqual(TimelineLayout.rulerStep(pointsPerSecond: vm.pxPerSec) * vm.pxPerSec, 76)
        for _ in 0..<10 { vm.setZoom(vm.zoom / 1.2) }
        XCTAssertTrue(vm.fitsTimeline)
        for width in [390.0, 844.0, 1440.0] {
            vm.requestVisibleWaveform(width: width)
            XCTAssertEqual(vm.zoom * vm.basePxPerSec * duration, width, accuracy: 1e-8)
            for time in [0, vm.currentTime, duration] {
                let layout = TimelineLayout(viewport: width, manualWidth: vm.trackWidthPt,
                                            duration: duration, time: time, fit: vm.fitsTimeline)
                XCTAssertEqual(layout.offset, 0)
                XCTAssertEqual(layout.width, width)
                XCTAssertEqual(layout.playhead, width * time / duration, accuracy: 1e-8)
            }
        }
        vm.setZoom(vm.zoom * 1.2)
        XCTAssertFalse(vm.fitsTimeline)
        XCTAssertEqual(vm.trackWidthPt, 1440 * 1.2, accuracy: 1e-8)
        XCTAssertEqual(vm.currentTime, duration / 4)
        vm.setZoom(100)
        XCTAssertEqual(vm.zoom, 8)
    }

    func testFitFollowsResizingAndDeletionWithoutMovingThePlayhead() throws {
        let vm = try makeViewModel(clips: [
            ClipSegment(id: "a", srcStart: 0, srcEnd: 120, markedDelete: false, tag: ""),
            ClipSegment(id: "b", srcStart: 120, srcEnd: 600, markedDelete: false, tag: "")
        ], duration: 600)
        defer { vm.teardown(); try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent()) }
        vm.setZoom(2)
        vm.currentTime = 150
        vm.requestVisibleWaveform(width: 1000)
        vm.toggleTimelineFit()
        XCTAssertEqual(vm.trackWidthPt, 1000)
        for width: CGFloat in [860, 1180, 1920] {
            vm.requestVisibleWaveform(width: width)
            let layout = TimelineLayout(viewport: width, manualWidth: 24000, duration: vm.totalDuration,
                                        time: vm.currentTime, fit: vm.fitsTimeline)
            XCTAssertEqual(layout.width, width)
            XCTAssertEqual(layout.offset, 0)
            XCTAssertEqual(layout.playhead, width / 4)
            XCTAssertGreaterThanOrEqual(TimelineLayout.rulerStep(pointsPerSecond: width / 600) * width / 600, 76)
        }
        vm.deleteClip(id: "a")
        XCTAssertEqual(vm.currentTime, 30)
        XCTAssertEqual(vm.currentResolution?.srcTime, 150)
        XCTAssertEqual(vm.trackWidthPt, 1920)
        vm.toggleTimelineFit()
        XCTAssertEqual(vm.trackWidthPt, 480 * 40)
        vm.toggleTimelineFit()
        vm.setZoom(3)
        XCTAssertFalse(vm.fitsTimeline)
    }

    func testFlywheelComboAccelerationAndReverseReset() throws {
        let clips = [
            ClipSegment(id: "c0", srcStart: 0, srcEnd: 600, markedDelete: false, tag: ""),
        ]
        let vm = try makeViewModel(clips: clips, duration: 600)
        defer {
            vm.teardown()
            try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent())
        }

        vm.currentTime = 300
        // First fast flick to the right (dx > 0 -> velocity > 0)
        _ = vm.onTrackTouchDown()
        vm.beginScrub(initialDx: 10)
        vm.applyInertia(releasePtsPerSec: 600)
        let tAfterFirst = vm.currentTime

        // Touch down while coasting and flick same direction quickly -> should keep flywheel combo
        let wasSliding = vm.onTrackTouchDown()
        XCTAssertTrue(wasSliding)
        vm.beginScrub(initialDx: 10)
        vm.scrubStep(deltaDx: 25, dt: 1.0 / 60.0, fingerPtsPerSec: 600, trackW: 12000, total: 600)
        let deltaCombo = abs(vm.currentTime - tAfterFirst)

        // Now reverse direction -> resets flywheel back to 1:1 tracking
        let beforeReverse = vm.currentTime
        vm.scrubStep(deltaDx: -10, dt: 1.0 / 60.0, fingerPtsPerSec: -100, trackW: 12000, total: 600)
        let expectedReverse = (10.0 / 12000.0) * 600.0
        let actualReverse = vm.currentTime - beforeReverse
        XCTAssertEqual(actualReverse, expectedReverse, accuracy: 0.001)
        XCTAssertGreaterThan(deltaCombo, (25.0 / 12000.0) * 600.0, "Flywheel combo must boost step beyond 1:1")
    }

    func testPlayheadBoundaryAdvanceSimulatedWithBluetoothLatency() {
        // Pure simulation of the locked-clip playback advancement invariant with 0/25ms/220ms latency.
        let clips = [
            ClipSegment(id: "c0", srcStart: 0, srcEnd: 1.0, markedDelete: false, tag: ""),
            ClipSegment(id: "c1", srcStart: 1.0, srcEnd: 2.0, markedDelete: true, tag: ""),
            ClipSegment(id: "c2", srcStart: 2.0, srcEnd: 3.0, markedDelete: false, tag: ""),
            ClipSegment(id: "c3", srcStart: 3.0, srcEnd: 4.0, markedDelete: false, tag: ""),
        ]
        let latencies: [Double] = [0.0, 0.025, 0.220]
        for latency in latencies {
            var activeIdx = 0
            var playhead = 0.0
            var tlTime = 0.0
            var visited: [Int] = [0]
            var waitStart: Double?
            var now = 0.0
            let dt = 1.0 / 60.0

            for _ in 0..<600 {
                now += dt
                let clip = clips[activeIdx]
                let tlStart = clips.prefix(activeIdx).reduce(0.0) { $0 + $1.duration }
                playhead = min(clip.srcEnd, playhead + dt)
                let audioSec = max(0.0, playhead - latency)
                let clampedSrc = min(clip.srcEnd, max(clip.srcStart, audioSec))
                let nextTl = tlStart + (clampedSrc - clip.srcStart)
                XCTAssertGreaterThanOrEqual(nextTl + 0.0001, tlTime, "Timeline time must remain monotonic at latency \(latency)")
                tlTime = nextTl

                let heardEnd = audioSec >= clip.srcEnd - 0.012
                let rawHeadAtEnd = playhead >= clip.srcEnd - 0.004
                var timedOut = false
                if rawHeadAtEnd {
                    if let ws = waitStart {
                        timedOut = (now - ws) >= (latency + 0.05)
                    } else {
                        waitStart = now
                    }
                } else {
                    waitStart = nil
                }

                if heardEnd || timedOut {
                    waitStart = nil
                    if let nextIdx = ((activeIdx + 1)..<clips.count).first(where: { !clips[$0].markedDelete }) {
                        activeIdx = nextIdx
                        playhead = clips[nextIdx].srcStart
                        tlTime = clips.prefix(nextIdx).reduce(0.0) { $0 + $1.duration }
                        visited.append(nextIdx)
                    } else {
                        break
                    }
                }
            }
            XCTAssertEqual(visited, [0, 2, 3], "Unexpected clip traversal order for latency \(latency)")
        }
    }
}

extension TimelineAndPlaybackTests {
    func testFailedRangeKeepsAnchorAndEditEndsPlaybackAndTrim() throws {
        let vm = try makeViewModel(clips: [])
        defer {
            vm.teardown()
            try? FileManager.default.removeItem(at: vm.videoURL.deletingLastPathComponent())
        }
        vm.currentTime = 0.05
        vm.toggleRangeMark()
        vm.currentTime = 1
        vm.toggleRangeMark()
        XCTAssertEqual(vm.markRangeAnchor, 0.05)
        vm.cancelRangeMark()
        vm.isPlaying = true
        vm.splitAtPlayhead()
        XCTAssertFalse(vm.isPlaying)
        vm.beginTrimBoundary()
        vm.toggleTimelineFit()
        XCTAssertFalse(vm.isTrimmingBoundary)
        vm.isPlaying = true
        vm.mergeAdjacentClips(at: 0)
        XCTAssertFalse(vm.isPlaying)
    }
}
