import Foundation
import SwiftUI

/// 独立高频播放头时钟：
/// - `currentTime` 仅由 `TimelineTrackView` 订阅（60/120Hz 轨道丝滑平移）
/// - `formattedTime` 仅在 0.1s 刻度变化时才发布（10Hz），供顶部时间码与播放头胶囊订阅
/// 从而避免搓轨时触发 `EditorRootView`、`PreviewStageView`、`HeaderBarView`、`TrackToolbarView` 全树重绘。
@MainActor
final class PlayheadClock: ObservableObject {
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var formattedTime: String = "00:00.0"

    private var lastTenthBucket: Int = 0

    func set(_ newTime: Double) {
        guard newTime.isFinite else { return }
        let clamped = max(0, newTime)
        guard let bucket = Int(exactly: (clamped * 10).rounded()) else { return }
        if clamped != currentTime {
            currentTime = clamped
        }
        if bucket != lastTenthBucket {
            lastTenthBucket = bucket
            formattedTime = ClipFlowTheme.fmtShort(clamped)
        }
    }
}

/// 展示保留时长与视频总时长的轻量时间码组件（左侧保留时长 / 右侧视频总时长）
struct TimecodeReadoutView: View {
    let keptDuration: Double
    let totalDuration: Double

    var body: some View {
        HStack(spacing: 2) {
            Text(ClipFlowTheme.fmtShort(keptDuration))
                .foregroundStyle(keptDuration < totalDuration - 0.05 ? ClipFlowTheme.iosGreen : .white)
            Text("/ \(ClipFlowTheme.fmtShort(totalDuration))")
                .foregroundStyle(ClipFlowTheme.textMuted)
        }
        .font(ClipFlowTheme.mono(11, weight: .semibold))
        .fixedSize()
    }
}
