#if os(macOS)
import AppKit
import Foundation

enum AuvCompressorPreset: String, CaseIterable, Identifiable {
    case `default`
    case high
    case web
    case smallest

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .default: return "默认"
        case .high: return "高质量"
        case .web: return "网页优化"
        case .smallest: return "最小体积"
        }
    }
}

enum AuvCompressorBridge {
    static let autoCompressKey = "speedcut.export.autoCompressWithAuvCompressor"
    static let presetKey = "speedcut.export.auvCompressorPreset"
    static let urlScheme = "auvcompressor"

    static var isAutoCompressEnabled: Bool {
        UserDefaults.standard.bool(forKey: autoCompressKey)
    }

    static var selectedPreset: AuvCompressorPreset {
        let raw = UserDefaults.standard.string(forKey: presetKey) ?? AuvCompressorPreset.default.rawValue
        return AuvCompressorPreset(rawValue: raw) ?? .default
    }

    static var isInstalled: Bool {
        guard let probeURL = URL(string: "\(urlScheme)://compress") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: probeURL) != nil
    }

    static func makeCompressionURL(
        for fileURLs: [URL],
        preset: AuvCompressorPreset = selectedPreset,
        autoStart: Bool = true
    ) -> URL? {
        guard !fileURLs.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = "compress"
        var items = fileURLs.map { URLQueryItem(name: "path", value: $0.standardizedFileURL.path) }
        items.append(URLQueryItem(name: "preset", value: preset.rawValue))
        items.append(URLQueryItem(name: "autostart", value: autoStart ? "1" : "0"))
        components.queryItems = items
        return components.url
    }

    @discardableResult
    static func sendToAuvCompressor(
        fileURL: URL,
        preset: AuvCompressorPreset = selectedPreset,
        autoStart: Bool = true
    ) -> Bool {
        sendToAuvCompressor(fileURLs: [fileURL], preset: preset, autoStart: autoStart)
    }

    @discardableResult
    static func sendToAuvCompressor(
        fileURLs: [URL],
        preset: AuvCompressorPreset = selectedPreset,
        autoStart: Bool = true
    ) -> Bool {
        guard let url = makeCompressionURL(for: fileURLs, preset: preset, autoStart: autoStart) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }
}
#endif
