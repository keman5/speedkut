import Combine
import Foundation

/// Only these preferences can cross devices. Never copy the defaults domain,
/// project metadata, folder bookmarks or export jobs into iCloud.
enum PreferenceKey: String, CaseIterable {
    case language = "speedcut_app_language"
    case sortField = "speedcut.projectList.sortField"
    case sortAscending = "speedcut.projectList.sortAscending"
    case filter = "speedcut.projectList.selectedFilter"
    case hideCovers = "speedcut.projectList.hideCovers"
    case deleteOriginal = "speedcut.export.deleteOriginalAfterExport"
    case returnHomeAfterExport = "speedcut.export.returnHomeAfterExport"
    case exportBySegment = "speedcut.export.bySegment"
    case jsonTimeBasedOnOriginal = "speedcut.export.jsonTimeBasedOnOriginal"
    case keepAwake = "speedcut.export.keepScreenAwake"
    case shortcuts = "clipflow.shortcuts.v3"

    func validated(_ value: Any?) -> NSObject? {
        guard let value = value as? NSObject else { return nil }
        switch self {
        case .language:
            guard let raw = value as? String, AppLanguage(rawValue: raw) != nil else { return nil }
        case .sortField:
            guard let raw = value as? String, ProjectSort.Field(rawValue: raw) != nil else { return nil }
        case .filter:
            guard let raw = value as? String, ProjectFilter(rawValue: raw) != nil else { return nil }
        case .sortAscending, .hideCovers, .deleteOriginal, .returnHomeAfterExport, .exportBySegment, .jsonTimeBasedOnOriginal, .keepAwake:
            guard CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        case .shortcuts:
            guard let data = value as? Data, data.count < 16384,
                  let map = try? JSONDecoder().decode([String: ShortcutKey].self, from: data),
                  map.allSatisfy({ ShortcutAction(rawValue: $0.key) != nil && $0.value.isValidBinding })
            else { return nil }
            let keys = ShortcutAction.allCases.map { map[$0.rawValue] ?? $0.defaultKey }
            guard Set(keys).count == keys.count else { return nil }
        }
        return value
    }
}

protocol PreferenceStorage: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension NSUbiquitousKeyValueStore: PreferenceStorage {}
extension UserDefaults: PreferenceStorage {}

@MainActor
final class SettingsSync {
    static let shared = SettingsSync(local: .standard, cloud: NSUbiquitousKeyValueStore.default)
    let applied = PassthroughSubject<Set<PreferenceKey>, Never>()
    private let local: UserDefaults
    private let cloud: PreferenceStorage
    private var lastSeen: [PreferenceKey: NSObject] = [:]
    private var observers = Set<AnyCancellable>()

    init(local: UserDefaults, cloud: PreferenceStorage) {
        self.local = local
        self.cloud = cloud
    }

    func start() {
        guard observers.isEmpty else { return }
        let notifications = NotificationCenter.default
        notifications.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                guard reason != NSUbiquitousKeyValueStoreQuotaViolationChange else { return }
                let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
                self?.pull(keys?.compactMap(PreferenceKey.init(rawValue:)) ?? PreferenceKey.allCases)
            }.store(in: &observers)
        notifications.publisher(for: UserDefaults.didChangeNotification, object: local)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.pushChanges() }
            .store(in: &observers)
        (cloud as? NSUbiquitousKeyValueStore)?.synchronize()
        // Prefer existing cloud values, then seed only preferences set on this device.
        pull(PreferenceKey.allCases)
        pushChanges()
    }

    func pull(_ keys: [PreferenceKey]) {
        var changed = Set<PreferenceKey>()
        for key in keys {
            guard let value = key.validated(cloud.object(forKey: key.rawValue)) else { continue }
            lastSeen[key] = value
            if value != local.object(forKey: key.rawValue) as? NSObject {
                local.set(value, forKey: key.rawValue)
                changed.insert(key)
            }
        }
        if !changed.isEmpty { applied.send(changed) }
    }

    func pushChanges() {
        for key in PreferenceKey.allCases {
            guard let raw = local.object(forKey: key.rawValue) as? NSObject, raw != lastSeen[key],
                  let value = key.validated(raw) else { continue }
            lastSeen[key] = value
            cloud.set(value, forKey: key.rawValue)
        }
    }
}
