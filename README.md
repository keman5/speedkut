# 轻剪 ClipFlow (SpeedCut iOS)

参照原型 `轻剪 ClipFlow - 极速搓轨与批量删段模式.html` 实现的原生 iOS 极速搓轨剪辑应用（SwiftUI + AVFoundation，最低支持 iOS 17.0）。

已完全移除演示模式，启动即进入**视频文件列表（项目库）**，支持多选导入真实视频并逐项目自动保存剪辑进度。

## 核心功能

- **视频文件列表（首页）**：
  - 支持通过右上角 **+** 菜单多选 **从相册导入**（`PhotosPicker`）或 **从文件导入**（`fileImporter`）。
  - 视频自动复制到应用沙盒 `Documents/ClipFlow/Videos/`，封面图缓存于 `Covers/`，索引以相对路径保存于 `projects.json`。
  - 列表卡片展示封面、时长角标、标题、片段数 / 保留时长、待删角标与相对编辑时间；支持左滑删除、长按重命名与删除确认（不影响系统相册原视频）。
  - 每个项目的片段与标删状态在编辑时防抖自动保存，退出编辑器或退到后台时立即落盘，下次打开无缝衔接。
- **真实视频播放与预览**：
  - 以 `AVPlayer` 真实时钟驱动播放与进度推进，连续片段间不触发 seek，避免卡顿。
  - 支持 **原片预览 / 跳删预览** 实时切换，跳删模式下自动跳过已标删片段。
  - 应用启动时配置 `.playback` 音频会话，静音模式下也可正常发声。
- **高性能视口窗口时间轴**：
  - 使用单张视口尺寸 `Canvas` 仅渲染当前可见窗口内的刻度尺、胶片缩略图、音频波形、片段遮罩与 `⚡` 拼接标记，长视频也能流畅搓轨与缩放。
  - 波形按 8 kHz 单声道并结合每帧 PTS 精准分桶提取，避免长视频波形被截断拉伸；无音轨视频诚实显示平直线，不会误检静音。
- **极速搓轨与批量删段**：
  - 固定居中红白播放头 + 惯性滑行 + 帧级微调（`◀` / `▶` ±0.1s）+ 触觉反馈。
  - `0.5x ~ 8.0x` 双指捏合无级缩放与滑块控制，自适应刻度尺粒度与毛玻璃 HUD。
  - 支持 **切割**、**切并标删左**、**切并标删右**、点击片段切换标删、拖拽连续边界手柄微调与顶部 `×` 合并。
  - **智能标删** 基于真实音轨能量自动识别静音停顿区间并切出标删。
  - 最多 40 步 **撤销 / 重做**。
  - **「批量操作 · 片段管理」毛玻璃弹窗**：统计总段数/保留/待删，支持快捷标删废片、反选、清空、一键批量删除并无缝拼接，以及通过 `AVMutableComposition` + `AVAssetExportSession` 导出保留片段至系统相册。
- **横竖屏自适应**：支持横屏主编辑布局与竖屏布局（含独立时间码与跳删切换子条）。

## 项目结构

```text
SpeedCut/
├── project.yml                          # XcodeGen 工程配置
├── SpeedCut.xcodeproj                   # 生成的 Xcode 工程
└── SpeedCut/
    ├── Info.plist
    ├── SpeedCutApp.swift                # 应用入口（音频会话 + 深色模式）
    ├── Theme/
    │   └── ClipFlowTheme.swift          # 颜色变量、等宽字体、斜纹遮罩
    ├── Models/
    │   ├── ClipSegment.swift            # 片段模型、时间轴映射、历史快照
    │   └── VideoProject.swift           # 项目元数据模型（仅存相对文件名）
    ├── Services/
    │   ├── ProjectStore.swift           # 本地视频库管理与 JSON 持久化
    │   └── MediaEngine.swift            # 封面/缩略图、PTS 波形提取、静音检测、AVFoundation 导出
    ├── ViewModels/
    │   └── EditorViewModel.swift        # 真实视频播放、搓轨、剪辑、自动保存与导出状态机
    └── Views/
        ├── ProjectListView.swift        # 文件列表首页（多选导入、重命名、删除）
        ├── EditorRootView.swift         # 编辑器根视图（横竖屏自适应 + 退后台落盘）
        ├── HeaderBarView.swift          # 顶部导航栏（返回、标题、撤销重做、智能标删、批量角标）
        ├── PreviewStageView.swift       # AVPlayer 视频预览画布与标删遮罩
        ├── TrackToolbarView.swift       # 贴轨操作条（播放、微调、缩放、切割、标删）
        ├── TimelineTrackView.swift      # 视口窗口 Canvas 时间轴、播放头、手柄、手势
        ├── BatchOperationsSheet.swift   # 批量操作与导出进度毛玻璃弹窗
        └── ToastOverlayView.swift       # 轻提示胶囊
```

## 构建与运行

环境要求：Xcode 16+（支持 iOS 17.0+ SDK）、[XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
# 重新生成 Xcode 工程（如修改了 project.yml 或增删文件）
xcodegen generate

# 命令行验证模拟器构建（免签名）
xcodebuild -project SpeedCut.xcodeproj -scheme SpeedCut \
  -destination "generic/platform=iOS Simulator" \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

**真机运行步骤**：
1. 打开 `SpeedCut.xcodeproj`。
2. 在 Target `SpeedCut` → **Signing & Capabilities** 中选择你的 Apple Developer **Team**（必要时调整 Bundle Identifier）。
3. 连接 iPhone，选择真机目标后点击 Run。
