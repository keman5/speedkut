import SwiftUI

struct ToastOverlayView: View {
    let message: String?
    let isVisible: Bool

    var body: some View {
        if let message, !message.isEmpty {
            HStack(spacing: 6) {
                Circle()
                    .fill(ClipFlowTheme.accentOrange)
                    .frame(width: 6, height: 6)
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(Color(hex: 0x1C1C24, opacity: 0.96))
            .overlay(
                Capsule().stroke(ClipFlowTheme.borderStrong, lineWidth: 1)
            )
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.65), radius: 12, y: 4)
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : -10)
            .animation(.easeOut(duration: 0.18), value: isVisible)
            .allowsHitTesting(false)
        }
    }
}
