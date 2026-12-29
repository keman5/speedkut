import XCTest
@testable import SpeedCutMac

@MainActor
final class SettingsSyncTests: XCTestCase {
    private final class Cloud: NSObject, PreferenceStorage {
        var values: [String: Any] = [:]
        var writes = 0
        func object(forKey key: String) -> Any? { values[key] }
        func set(_ value: Any?, forKey key: String) {
            writes += 1
            values[key] = value
        }
    }

    func testSyncOnlySeedsPreferencesAndRejectsUnknownOrInvalidValues() throws {
        let name = UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { local.removePersistentDomain(forName: name) }
        let cloud = Cloud()
        let settings = SettingsSync(local: local, cloud: cloud)
        let keys: [PreferenceKey: Any] = [
            .language: "en", .sortField: "name", .sortAscending: false, .filter: "completed",
            .deleteOriginal: false, .keepAwake: true,
            .shortcuts: try JSONEncoder().encode(["cut": ShortcutKey(code: "x")])
        ]
        for (key, value) in keys { local.set(value, forKey: key.rawValue) }
        local.set(Data([1]), forKey: "folder_bookmark.bin")
        local.set("clip.mp4", forKey: "speedcut.recentVideo")
        cloud.values = ["projects.json": "private", PreferenceKey.language.rawValue: "zh-Hans"]
        settings.start()
        XCTAssertEqual(local.string(forKey: PreferenceKey.language.rawValue), "zh-Hans")
        XCTAssertEqual(cloud.writes, keys.count - 1)
        XCTAssertNil(local.object(forKey: "projects.json"))
        XCTAssertNil(cloud.values["speedcut.recentVideo"])
        XCTAssertNil(cloud.values["folder_bookmark.bin"])
        XCTAssertEqual(cloud.values[PreferenceKey.deleteOriginal.rawValue] as? Bool, false)
        cloud.values[PreferenceKey.deleteOriginal.rawValue] = "true"
        cloud.values[PreferenceKey.sortField.rawValue] = "invalid"
        cloud.values[PreferenceKey.shortcuts.rawValue] = Data([0])
        settings.pull([.deleteOriginal, .sortField, .shortcuts])
        XCTAssertFalse(local.bool(forKey: PreferenceKey.deleteOriginal.rawValue))
        XCTAssertEqual(local.string(forKey: PreferenceKey.sortField.rawValue), "name")
        XCTAssertEqual(local.data(forKey: PreferenceKey.shortcuts.rawValue), keys[.shortcuts] as? Data)
    }

    func testIncomingChangeDoesNotEchoAndLocalEditsPropagate() async throws {
        let name = UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { local.removePersistentDomain(forName: name) }
        let cloud = Cloud()
        let settings = SettingsSync(local: local, cloud: cloud)
        settings.start()
        settings.start()
        let key = PreferenceKey.sortField.rawValue
        cloud.values[key] = "date"
        let applied = expectation(description: "Remote change applied")
        let observer = settings.applied.sink { keys in
            XCTAssertEqual(keys, [.sortField])
            applied.fulfill()
        }
        defer { observer.cancel() }
        NotificationCenter.default.post(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                        object: cloud, userInfo: [NSUbiquitousKeyValueStoreChangedKeysKey: [key]])
        await fulfillment(of: [applied], timeout: 2)
        XCTAssertEqual(local.string(forKey: key), "date")
        settings.pushChanges()
        XCTAssertEqual(cloud.writes, 0)
        local.set("duration", forKey: key)
        for _ in 0..<100 where cloud.writes == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(cloud.values[key] as? String, "duration")
        XCTAssertEqual(cloud.writes, 1)
    }
}

extension SettingsSyncTests {
    func testShortcutValidationIncludesImplicitDefaults() throws {
        func accepted(_ keys: [String: String]) throws -> Bool {
            let data = try JSONEncoder().encode(keys.mapValues { ShortcutKey(code: $0) })
            return PreferenceKey.shortcuts.validated(data) != nil
        }
        for code in ["", "\n", "Z", "play", "z", "tab"] {
            XCTAssertFalse(try accepted(["cut": code]))
        }
        XCTAssertFalse(try accepted(["cut": "s", "undo": "s"]))
        XCTAssertTrue(try accepted(["cut": "z", "undo": "x"]))
    }
}
