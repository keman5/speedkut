import SwiftUI

enum ClipFlowTheme {
    // 核心背景色（对齐原型 CSS 变量）
    static let bgStage = Color(hex: 0x050508)
    static let bgPhone = Color(hex: 0x0B0B0E)
    static let bgPreview = Color(hex: 0x07070A)
    static let bgTrack = Color(hex: 0x101016)
    static let bgWaveform = Color(hex: 0x0C0C12)
    static let bgSurface = Color(hex: 0x18181D)
    static let bgCard = Color(hex: 0x22222A)
    static let bgCardHover = Color(hex: 0x2C2C36)

    // 描边
    static let borderSubtle = Color.white.opacity(0.09)
    static let borderStrong = Color.white.opacity(0.16)

    // 文字
    static let textPrimary = Color(hex: 0xF5F5F7)
    static let textSecondary = Color(hex: 0xF5F5F7).opacity(0.68)
    static let textMuted = Color(hex: 0xF5F5F7).opacity(0.42)

    // 语义强调色
    static let accentOrange = Color(hex: 0xFF6B2C)
    static let iosBlue = Color(hex: 0x0A84FF)
    static let iosCyan = Color(hex: 0x32ADE6)
    static let iosGreen = Color(hex: 0x30D158)
    static let iosRed = Color(hex: 0xFF453A)
    static let iosRedDeep = Color(hex: 0xD70015)
    static let iosAmber = Color(hex: 0xFF9F0A)
    static let iosYellow = Color(hex: 0xFFD60A)
    static let playheadRed = Color(hex: 0xFF3B30)
    static let waveKeep = Color(hex: 0x38BDF8).opacity(0.82)
    static let waveNG = Color(hex: 0xFF9F0A).opacity(0.55)

    // 常用渐变
    static let cutGradient = LinearGradient(
        colors: [accentOrange, playheadRed],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let batchGradient = LinearGradient(
        colors: [iosBlue, iosCyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let deleteGradient = LinearGradient(
        colors: [iosRed, iosRedDeep],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let exportProgressGradient = LinearGradient(
        colors: [iosBlue, iosGreen],
        startPoint: .leading,
        endPoint: .trailing
    )

    // 字体
    static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func fmtShort(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalSecs = Int(clamped)
        let tenths = Int(((clamped - Double(totalSecs)) * 10).rounded())
        let carrySecs = totalSecs + (tenths >= 10 ? 1 : 0)
        let finalTenths = tenths >= 10 ? 0 : tenths
        let hours = carrySecs / 3600
        let mins = (carrySecs % 3600) / 60
        let secs = carrySecs % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, finalTenths)
        }
        return String(format: "%02d:%02d.%d", mins, secs, finalTenths)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

/// 红色斜向条纹遮罩（用于已标删片段与预览画布覆盖层）
struct DiagonalStripesView: View {
    var stripeColor: Color = ClipFlowTheme.iosRed.opacity(0.36)
    var backgroundColor: Color = Color.black.opacity(0.56)
    var stripeWidth: CGFloat = 5
    var spacing: CGFloat = 10

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(backgroundColor))
            var path = Path()
            let period = stripeWidth + spacing
            let diagonal = size.width + size.height
            var x: CGFloat = -size.height
            while x < diagonal {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + stripeWidth, y: size.height))
                path.addLine(to: CGPoint(x: x + stripeWidth + size.height, y: 0))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                path.closeSubpath()
                x += period
            }
            context.fill(path, with: .color(stripeColor))
        }
        .allowsHitTesting(false)
    }
}
