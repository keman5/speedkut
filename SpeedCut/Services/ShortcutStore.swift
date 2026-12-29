import Foundation
import Combine
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum ShortcutAction: String, CaseIterable, Identifiable, Codable {
    case toggleMark
    case cut
    case playPause
    case rangeMark
    case cutMarkLeft
    case cutMarkRight
    case stepBack
    case stepForward
    case zoomIn
    case zoomOut
    case toggleSkipMode
    case smartMark
    case undo
    case redo
    case resetCuts
    case openBatch
    case exportVideo

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .toggleMark: return "shortcut.action.toggle_mark"
        case .cut: return "shortcut.action.cut"
        case .playPause: return "shortcut.action.play_pause"
        case .rangeMark: return "shortcut.action.range_mark"
        case .cutMarkLeft: return "shortcut.action.cut_left"
        case .cutMarkRight: return "shortcut.action.cut_right"
        case .stepBack: return "shortcut.action.step_back"
        case .stepForward: return "shortcut.action.step_forward"
        case .zoomIn: return "shortcut.action.zoom_in"
        case .zoomOut: return "shortcut.action.zoom_out"
        case .toggleSkipMode: return "shortcut.action.toggle_skip"
        case .smartMark: return "shortcut.action.smart_mark"
        case .undo: return "shortcut.action.undo"
        case .redo: return "shortcut.action.redo"
        case .resetCuts: return "shortcut.action.reset_cuts"
        case .openBatch: return "shortcut.action.open_batch"
        case .exportVideo: return "shortcut.action.export"
        }
    }

    var localizedTitle: String {
        L10n.t(titleKey)
    }

    var defaultKey: ShortcutKey {
        switch self {
        case .toggleMark: return .deleteKey
        case .cut: return ShortcutKey(code: "x")
        case .playPause: return .tabKey
        case .rangeMark: return .space
        case .cutMarkLeft: return ShortcutKey(code: "q")
        case .cutMarkRight: return ShortcutKey(code: "e")
        case .stepBack: return .leftArrow
        case .stepForward: return .rightArrow
        case .zoomIn: return ShortcutKey(code: "=")
        case .zoomOut: return ShortcutKey(code: "-")
        case .toggleSkipMode: return ShortcutKey(code: "v")
        case .smartMark: return ShortcutKey(code: "a")
        case .undo: return ShortcutKey(code: "z")
        case .redo: return ShortcutKey(code: "y")
        case .resetCuts: return ShortcutKey(code: "r")
        case .openBatch: return ShortcutKey(code: "b")
        case .exportVideo: return ShortcutKey(code: "o")
        }
    }
}

struct ShortcutKey: Codable, Equatable, Hashable {
    let code: String

    static let space = ShortcutKey(code: "space")
    static let leftArrow = ShortcutKey(code: "left")
    static let rightArrow = ShortcutKey(code: "right")
    static let upArrow = ShortcutKey(code: "up")
    static let downArrow = ShortcutKey(code: "down")
    static let returnKey = ShortcutKey(code: "return")
    static let deleteKey = ShortcutKey(code: "delete")
    static let tabKey = ShortcutKey(code: "tab")

    var isValidBinding: Bool {
        if [Self.space, .leftArrow, .rightArrow, .upArrow, .downArrow, .returnKey, .deleteKey, .tabKey].contains(self) { return true }
        guard code.utf8.count == 1, let byte = code.utf8.first else { return false }
        return (33...126).contains(byte) && !(65...90).contains(byte)
    }

    var displayLabel: String {
        switch code {
        case "space": return "Space"
        case "return": return "↩"
        case "delete": return "Del"
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        case "tab": return "Tab"
        default: return code.uppercased()
        }
    }

    #if os(macOS)
    static func from(event: NSEvent) -> ShortcutKey? {
        // 排除 Escape（保留用于取消录入 / 关闭弹窗）
        if event.keyCode == 53 { return nil }

        // 排除携带 Command / Control / Option 修饰键的组合键（保留方向键的 numericPad / function 标志）
        let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
        if !event.modifierFlags.intersection(disallowed).isEmpty {
            return nil
        }

        switch event.keyCode {
        case 49: return .space
        case 36, 76: return .returnKey
        case 51, 117: return .deleteKey
        case 123: return .leftArrow
        case 124: return .rightArrow
        case 126: return .upArrow
        case 125: return .downArrow
        case 48: return .tabKey
        default: break
        }

        // 优先使用 ANSI 物理 keyCode 映射，确保中文拼音输入法下按键依然稳定识别
        if let code = ansiKeyCodeMap[event.keyCode] {
            return ShortcutKey(code: code)
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(),
              chars.count == 1,
              let scalar = chars.unicodeScalars.first,
              scalar.isASCII,
              scalar.value >= 33 && scalar.value <= 126 else {
            return nil
        }
        return ShortcutKey(code: chars)
    }

    private static let ansiKeyCodeMap: [UInt16: String] = [
        // 字母键
        0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h",
        34: "i", 38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p",
        12: "q", 15: "r", 1: "s", 17: "t", 32: "u", 9: "v", 13: "w", 7: "x",
        16: "y", 6: "z",
        // 数字键
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
        22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        // 常用标点符号键
        27: "-", 24: "=", 33: "[", 30: "]", 42: "\\",
        41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 50: "`"
    ]
    #elseif os(iOS)
    static func from(uiKey: UIKey) -> ShortcutKey? {
        if uiKey.keyCode == .keyboardEscape { return nil }

        let disallowed: UIKeyModifierFlags = [.command, .control, .alternate]
        if !uiKey.modifierFlags.intersection(disallowed).isEmpty {
            return nil
        }

        switch uiKey.keyCode {
        case .keyboardSpacebar: return .space
        case .keyboardReturnOrEnter, .keypadEnter: return .returnKey
        case .keyboardDeleteOrBackspace, .keyboardDeleteForward: return .deleteKey
        case .keyboardLeftArrow: return .leftArrow
        case .keyboardRightArrow: return .rightArrow
        case .keyboardUpArrow: return .upArrow
        case .keyboardDownArrow: return .downArrow
        case .keyboardTab: return .tabKey
        default: break
        }

        if let code = hidUsageMap[uiKey.keyCode] {
            return ShortcutKey(code: code)
        }

        let chars = uiKey.charactersIgnoringModifiers.lowercased()
        if chars.count == 1,
           let scalar = chars.unicodeScalars.first,
           scalar.isASCII,
           scalar.value >= 33 && scalar.value <= 126 {
            return ShortcutKey(code: chars)
        }
        return nil
    }

    private static let hidUsageMap: [UIKeyboardHIDUsage: String] = [
        // 字母键
        .keyboardA: "a", .keyboardB: "b", .keyboardC: "c", .keyboardD: "d",
        .keyboardE: "e", .keyboardF: "f", .keyboardG: "g", .keyboardH: "h",
        .keyboardI: "i", .keyboardJ: "j", .keyboardK: "k", .keyboardL: "l",
        .keyboardM: "m", .keyboardN: "n", .keyboardO: "o", .keyboardP: "p",
        .keyboardQ: "q", .keyboardR: "r", .keyboardS: "s", .keyboardT: "t",
        .keyboardU: "u", .keyboardV: "v", .keyboardW: "w", .keyboardX: "x",
        .keyboardY: "y", .keyboardZ: "z",
        // 数字键
        .keyboard1: "1", .keyboard2: "2", .keyboard3: "3", .keyboard4: "4",
        .keyboard5: "5", .keyboard6: "6", .keyboard7: "7", .keyboard8: "8",
        .keyboard9: "9", .keyboard0: "0",
        // 常用标点符号键
        .keyboardHyphen: "-", .keyboardEqualSign: "=",
        .keyboardOpenBracket: "[", .keyboardCloseBracket: "]",
        .keyboardBackslash: "\\", .keyboardSemicolon: ";",
        .keyboardQuote: "'", .keyboardComma: ",",
        .keyboardPeriod: ".", .keyboardSlash: "/",
        .keyboardGraveAccentAndTilde: "`"
    ]
    #endif
}

@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()

    private static let storageKey = PreferenceKey.shortcuts.rawValue

    @Published private(set) var bindings: [ShortcutAction: ShortcutKey] = [:]

    private var preferenceObserver: AnyCancellable?

    private init() {
        load()
        preferenceObserver = SettingsSync.shared.applied.sink { [weak self] keys in
            if keys.contains(.shortcuts) { self?.load() }
        }
    }

    func key(for action: ShortcutAction) -> ShortcutKey {
        bindings[action] ?? action.defaultKey
    }

    func action(for key: ShortcutKey) -> ShortcutAction? {
        for action in ShortcutAction.allCases {
            if self.key(for: action) == key {
                return action
            }
        }
        return nil
    }

    /// 设置某操作的快捷键；若与其他操作冲突，自动互换原按键，确保所有操作都保持绑定。
    /// 返回被互换的冲突操作（若有）。
    @discardableResult
    func setKey(_ newKey: ShortcutKey, for action: ShortcutAction) -> ShortcutAction? {
        guard newKey.isValidBinding else { return nil }
        let oldKey = key(for: action)
        if oldKey == newKey {
            return nil
        }

        var swappedAction: ShortcutAction?
        if let existing = ShortcutAction.allCases.first(where: { $0 != action && key(for: $0) == newKey }) {
            bindings[existing] = oldKey
            swappedAction = existing
        }

        bindings[action] = newKey
        save()
        return swappedAction
    }

    func resetDefaults() {
        var fresh: [ShortcutAction: ShortcutKey] = [:]
        for action in ShortcutAction.allCases {
            fresh[action] = action.defaultKey
        }
        bindings = fresh
        save()
    }

    func load() {
        var merged: [ShortcutAction: ShortcutKey] = [:]
        for action in ShortcutAction.allCases {
            merged[action] = action.defaultKey
        }

        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ShortcutKey].self, from: data) {
            for action in ShortcutAction.allCases {
                if let saved = decoded[action.rawValue] {
                    merged[action] = saved
                }
            }
        }
        bindings = merged
    }

    private func save() {
        var rawMap: [String: ShortcutKey] = [:]
        for (action, key) in bindings {
            rawMap[action.rawValue] = key
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(rawMap) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
