import SwiftUI

enum PlatformSupport {
    @MainActor
    static var isDesktopOrPad: Bool {
        #if os(macOS)
        return true
        #elseif os(iOS)
        return ProcessInfo.processInfo.isiOSAppOnMac || UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    static var isRunningOnMac: Bool {
        #if os(macOS)
        return true
        #elseif os(iOS)
        return ProcessInfo.processInfo.isiOSAppOnMac
        #else
        return false
        #endif
    }
}

#if os(iOS)
import UIKit

typealias PlatformImage = UIImage

extension Image {
    init(platformImage: PlatformImage) {
        self.init(uiImage: platformImage)
    }
}

@MainActor
final class PlatformHaptics {
    private let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let notifyGenerator = UINotificationFeedbackGenerator()

    func light() {
        lightGenerator.impactOccurred()
    }

    func medium() {
        mediumGenerator.impactOccurred()
    }

    func notifySuccess() {
        notifyGenerator.notificationOccurred(.success)
    }

    func notifyWarning() {
        notifyGenerator.notificationOccurred(.warning)
    }

    func notifyError() {
        notifyGenerator.notificationOccurred(.error)
    }
}

/// 真实硬件键盘事件捕获器（兼容 iPad 与「My Mac (Designed for iPad)」，不依赖触控替代）
struct HardwareKeyCatcher: UIViewControllerRepresentable {
    let isEnabled: Bool
    let onKeyDown: (UIKey) -> Bool

    func makeUIViewController(context: Context) -> KeyCatcherViewController {
        let vc = KeyCatcherViewController()
        vc.isEnabled = isEnabled
        vc.onKeyDown = onKeyDown
        return vc
    }

    func updateUIViewController(_ uiViewController: KeyCatcherViewController, context: Context) {
        let wasEnabled = uiViewController.isEnabled
        uiViewController.isEnabled = isEnabled
        uiViewController.onKeyDown = onKeyDown
        if isEnabled && !wasEnabled {
            uiViewController.claimFocusIfAppropriate()
        } else if isEnabled && !uiViewController.isFirstResponder {
            uiViewController.claimFocusIfAppropriate()
        }
    }

    final class KeyCatcherViewController: UIViewController {
        var isEnabled: Bool = true
        var onKeyDown: ((UIKey) -> Bool)?

        override var canBecomeFirstResponder: Bool { true }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if isEnabled {
                claimFocusIfAppropriate()
            }
        }

        func claimFocusIfAppropriate() {
            guard isEnabled, view.window != nil else { return }
            if let existing = Self.findFirstResponder(in: view.window),
               existing !== self,
               (existing is UITextInput || existing is UITextField || existing is UITextView) {
                return
            }
            becomeFirstResponder()
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard isEnabled else {
                super.pressesBegan(presses, with: event)
                return
            }

            var unhandled: Set<UIPress> = []
            for press in presses {
                if let key = press.key, onKeyDown?(key) == true {
                    continue
                }
                unhandled.insert(press)
            }

            if !unhandled.isEmpty {
                super.pressesBegan(unhandled, with: event)
            }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            super.pressesEnded(presses, with: event)
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            super.pressesCancelled(presses, with: event)
        }

        private static func findFirstResponder(in view: UIView?) -> UIResponder? {
            guard let view else { return nil }
            if view.isFirstResponder { return view }
            for sub in view.subviews {
                if let found = findFirstResponder(in: sub) {
                    return found
                }
            }
            return nil
        }
    }
}

#elseif os(macOS)
import AppKit

typealias PlatformImage = NSImage

extension NSImage {
    convenience init(cgImage: CGImage) {
        self.init(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    func jpegData(compressionQuality: CGFloat) -> Data? {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        return rep.representation(
            using: .jpeg,
            properties: [.compressionFactor: compressionQuality]
        )
    }

    func preparingForDisplay() -> NSImage? {
        self
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        self.init(nsImage: platformImage)
    }
}

@MainActor
final class PlatformHaptics {
    func light() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    func medium() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    func notifySuccess() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    func notifyWarning() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    func notifyError() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

/// 直接挂载的 AppKit 本地键盘监听控制器（不依赖 0×0 NSViewRepresentable 生命周期与视图焦点）
@MainActor
final class MacKeyMonitor: ObservableObject {
    nonisolated(unsafe) private var monitor: Any?
    var isEnabled: Bool = true
    var handler: ((NSEvent) -> Bool)?

    func start(handler: @escaping (NSEvent) -> Bool) {
        self.handler = handler
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  self.isEnabled,
                  NSApp.isActive,
                  NSApp.modalWindow == nil,
                  (event.window == nil || event.window?.isKeyWindow == true) else {
                return event
            }
            if self.handler?(event) == true {
                return nil
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        handler = nil
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}
#endif
