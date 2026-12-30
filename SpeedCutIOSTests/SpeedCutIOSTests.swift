import AVFoundation
import XCTest
@testable import SpeedCut

@MainActor
final class SpeedCutIOSTests: XCTestCase {
    func testAudioSessionInterruptionStopsAndRestoresCoverage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let mapping = try XCTUnwrap(MappedPCMFile(createAt: url, sampleCount: 48_000))
        let context = try XCTUnwrap(PCMStreamContext(mapped: mapping, initialValidSamples: 48_000))
        let engine = ScrubAudioEngine()
        defer { engine.teardown() }
        XCTAssertTrue(engine.load(context: context))
        XCTAssertTrue(engine.hasSamples(at: 0.5))
        for type in [AVAudioSession.InterruptionType.began, .ended] {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(), userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
            let expected = type == .ended
            for _ in 0..<100 where engine.hasSamples(at: 0.5) != expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(engine.hasSamples(at: 0.5), expected)
        }
    }

    func testBackgroundExportRegistrationAndStaleCallbacks() throws {
        let allowed = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        XCTAssertTrue(allowed.contains("com.speedcut.clipflow.export.*"))
        let modes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        XCTAssertTrue(modes.contains("processing"))
        let task = ExportBackgroundTask.shared
        XCTAssertFalse(task.isActive)
        task.update(for: 42, title: "Test", subtitle: "", progress: 0.4)
        task.finish(for: 42, success: false)
        XCTAssertFalse(task.isActive)
        var slots = ExportTaskReservation()
        XCTAssertTrue(slots.reserve(1))
        slots.finish(1)
        XCTAssertNil(slots.launch())
        XCTAssertTrue(slots.reserve(2))
        slots.reject(1)
        XCTAssertEqual(slots.launch(), 2)
    }
}
