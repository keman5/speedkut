import Foundation
import Combine
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case en = "en"

    var id: String { rawValue }

    var displayNameKey: String {
        switch self {
        case .system: return "lang.system"
        case .zhHans: return "lang.zh_hans"
        case .en: return "lang.en"
        }
    }
}

/// 线程安全的中英双语本地化入口，支持「跟随系统 / 简体中文 / English」实时切换
enum L10n {
    fileprivate static let storageKey = PreferenceKey.language.rawValue
    private static let lock = NSLock()
    private static var cachedLanguage: AppLanguage = {
        if let raw = UserDefaults.standard.string(forKey: storageKey),
           let lang = AppLanguage(rawValue: raw) {
            return lang
        }
        return .system
    }()

    static var currentLanguage: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return cachedLanguage
    }

    static func setLanguage(_ language: AppLanguage) {
        lock.lock()
        cachedLanguage = language
        lock.unlock()
        UserDefaults.standard.set(language.rawValue, forKey: storageKey)
    }

    static var resolvedCode: String {
        let lang = currentLanguage
        switch lang {
        case .zhHans:
            return "zh-Hans"
        case .en:
            return "en"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }

    static var locale: Locale {
        Locale(identifier: resolvedCode == "zh-Hans" ? "zh_Hans" : "en_US")
    }

    private static var activeBundle: Bundle {
        if let path = Bundle.main.path(forResource: resolvedCode, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return Bundle.main
    }

    static func t(_ key: String) -> String {
        activeBundle.localizedString(forKey: key, value: nil, table: "Localizable")
    }

    static func f(_ key: String, _ args: CVarArg...) -> String {
        let format = t(key)
        return String(format: format, locale: locale, arguments: args)
    }
}

@MainActor
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()

    @Published var language: AppLanguage {
        didSet {
            L10n.setLanguage(language)
        }
    }

    var locale: Locale {
        _ = language
        return L10n.locale
    }

    private var preferenceObserver: AnyCancellable?

    private init() {
        self.language = L10n.currentLanguage
        preferenceObserver = SettingsSync.shared.applied.sink { [weak self] keys in
            if keys.contains(.language), let raw = UserDefaults.standard.string(forKey: L10n.storageKey),
               let language = AppLanguage(rawValue: raw) { self?.language = language }
        }
    }
}
