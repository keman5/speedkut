# 轻剪 ClipFlow (SpeedCut iOS & macOS)

参照原型 `轻剪 ClipFlow - 极速搓轨与批量删段模式.html` 实现的原生 iOS / macOS 极速搓轨剪辑应用（SwiftUI + AVFoundation，最低支持 iOS 17.0 / macOS 14.0）。

已完全移除演示模式，启动即进入**视频文件列表（项目库）**，支持选择文件夹扫描本地视频并逐项目自动保存剪辑进度。

## 核心功能

- **视频文件列表（首页）**：
  - 支持通过右上角 **+** 菜单多选 **从相册导入**（`PhotosPicker`）或 **从文件导入**（`fileImporter`）。
  - 视频自动复制到应用沙盒 `Documents/ClipFlow/Videos/`，封面图缓存于 `Covers/`，索引以相对路径保存于 `projects.json`。
  - 列表卡片展示封面、时长角标、标题、片段数 / 保留时长、待删角标与相对编辑时间；支持左滑删除、长按重命名与删除确认（不影响系统相册原视频）。
  - 每个项目的片段与标删状态在编辑时防抖自动保存，退出编辑器或退到后台时立即落盘，下次打开无缝衔接。
- **真实视频播放与预览**：
  - 以 `AVPlayer` 真实时钟驱动播放与进度推进，连续片段间不触发 seek，避免卡顿。
  - 在预览区右上角可隐藏或显示视频画面。Mac 使用文字按钮，iOS 使用眼睛图标。
  - 支持 **原片预览 / 跳删预览** 实时切换，跳删模式下自动跳过已标删片段。
  - 应用启动时配置 `.playback` 音频会话，静音模式下也可正常发声。
- **高性能视口窗口时间轴**：
  - 使用单张视口尺寸 `Canvas` 仅渲染当前可见窗口内的刻度尺、胶片缩略图、音频波形、片段遮罩与 `⚡` 拼接标记，长视频也能流畅搓轨与缩放。
  - 波形从 48 kHz 单声道音频逐段计算，按时间戳对齐，每秒最多显示 192 个峰值。优先解析播放头附近约 4 秒的分段，再补齐可见区域。整片分析在编辑期间后台运行，完成后可使用智能标删。未解码的部分留空，无音轨时只显示中线。
- **极速搓轨与批量删段**：
  - 固定居中红白播放头 + 惯性滑行 + 帧级微调（`◀` / `▶` ±0.1s）+ 触觉反馈。
  - 双指捏合可连续缩小到完整时间轴铺满窗口，长视频也能看全。全览时点按或拖动定位，再张开双指从当前比例放大，最高 `8×`。
  - 点播放头上的剪刀可单独切割。支持 **切并标删左**、**切并标删右**、点击片段切换标删、拖拽连续边界手柄微调与顶部 `×` 合并。
  - 底部工具栏的**删除**（⇧⌫）只移除刚选中的待删区域并自动拼接。选区用实线框标出，拖动播放头不会改变删除目标。先点「标记」再移到区间另一端，可用「删除选区」直接剪去这段。批量面板的垃圾桶可单独删除指定片段。操作仅修改剪辑记录，可撤销。
  - **智能标删** 基于真实音轨能量自动识别静音停顿区间并切出标删。
  - 最多 40 步 **撤销 / 重做**。
  - **「批量操作 · 片段管理」毛玻璃弹窗**：统计总段数/保留/待删，支持快捷标删废片、反选、清空、批量删除并无缝拼接，以及通过 `AVMutableComposition` + `AVAssetExportSession` 导出保留片段至系统相册。
- **横竖屏自适应与 macOS 桌面端**：
  - iOS 支持横屏主编辑布局与竖屏布局（含独立时间码与跳删切换子条）。
  - 双端均内置独立 `ScrubAudioEngine` 实时搓轨音频引擎：滑动或惯性滑行轨道时按播放头位置播放带淡入/淡出的原声片段，松手或开始正常播放自动无缝切换回 `AVPlayer`。
  - macOS（`SpeedCutMac` target）共享同一套核心代码与暗黑极速剪辑布局，针对桌面端做了原生适配：
    - 文件列表采用自适应**多列网格卡片**（1 行多个，16:9 封面、悬停高亮、右上角待删角标）。
    - **适应窗口**（⌘0）将整条时间线铺满窗口。点击或拖动波形定位播放头，再按 ⌘0 恢复原有缩放。
    - 鼠标按住滑轨拖拽即可 1:1 搓轨（带 `openHand` / `closedHand` / `resizeLeftRight` 光标反馈），松手支持惯性滑行与轻点切换标删。
    - 鼠标滚轮 / 触控板双指滚动沿时间轴搓轨；按住 `⌥` 或 `⌘` 滚动无级缩放时间轴。
    - **全单键可自定义快捷键**（点击顶部「快捷键」按钮可实时录入修改并自动处理按键冲突，持久化于 `UserDefaults`）：
      - 默认：`Del` 标记/取消标记、`X` 切割、`Tab` 播放/暂停、`Space` 区间标记/结束标记、`Q` 切并标删左、`E` 切并标删右、`←`/`→` ±0.1s 微调、`=`/`-` 缩放、`V` 原片/跳删预览、`A` 智能标删、`Z` 撤销、`Y` 重做、`R` 撤销全切、`B` 批量操作面板、`O` 快速导出（同时保留 `⌘Z`/`⇧⌘Z` 与 `Esc` 关闭弹窗）。

## 项目结构

```text
SpeedCut/
├── project.yml                          # XcodeGen 工程配置（iOS + macOS 双 Target）
├── SpeedCut.xcodeproj                   # 生成的 Xcode 工程
└── SpeedCut/
    ├── Info.plist                       # iOS Info.plist
    ├── macOS/
    │   ├── Info.plist                   # macOS Info.plist
    │   └── SpeedCutMac.entitlements     # macOS 沙盒、文件夹书签与相册权限
    ├── SpeedCutApp.swift                # 应用入口（双端窗口尺寸 / iOS 音频会话 + 深色模式）
    ├── Theme/
    │   └── ClipFlowTheme.swift          # 颜色变量、等宽字体、斜纹遮罩
    ├── Models/
    │   ├── ClipSegment.swift            # 片段模型、时间轴映射、历史快照
    │   └── VideoProject.swift           # 项目元数据模型（仅存相对文件名）
    ├── Services/
    │   ├── PlatformSupport.swift        # iOS / macOS 跨平台图像与触觉兼容层
    │   ├── ScrubAudioEngine.swift       # 双端实时搓轨音频引擎（AVAudioEngine）
    │   ├── ShortcutStore.swift          # macOS 单键自定义快捷键存储与冲突互换
    │   ├── ProjectStore.swift           # 本地文件夹扫描与安全书签持久化
    │   └── MediaEngine.swift            # 封面/缩略图、PTS 波形提取、静音检测、AVFoundation 导出
    ├── ViewModels/
    │   ├── PlayheadClock.swift          # 独立高频播放头时钟
    │   └── EditorViewModel.swift        # 真实视频播放、搓轨、剪辑、自动保存与导出状态机
    └── Views/
        ├── ProjectListView.swift        # 文件列表首页（iOS 单列 / macOS 多列网格）
        ├── EditorRootView.swift         # 编辑器根视图（双端布局 + macOS 快捷键监听）
        ├── HeaderBarView.swift          # 顶部导航栏（返回、标题、撤销重做、智能标删、快捷键、批量角标）
        ├── PreviewStageView.swift       # AVPlayer 视频预览画布（UIView / NSView 双端）
        ├── TrackToolbarView.swift       # 贴轨操作条（播放、微调、缩放、区间标记、删除、导出）
        ├── TimelineTrackView.swift      # 视口窗口 Canvas 时间轴、鼠标/滚轮搓轨、手柄、手势
        ├── BatchOperationsSheet.swift   # 批量操作与导出进度毛玻璃弹窗
        ├── ShortcutSettingsSheet.swift  # macOS 快捷键录入与设置弹窗
        └── ToastOverlayView.swift       # 轻提示胶囊
```

## 构建与运行

构建需要 Xcode 16+、Python 3 和 pkg-config。首次构建时，脚本会在 `Build/Codecs/tools` 中自动安装 Meson 和 Ninja，下载并校验 FFmpeg 和 dav1d 源码，再在本地编译解码库。App 自带解码器，支持直接编辑 AV1、MKV 和 WebM 等素材。兼容解码时按需读取原片，导出为 H.264 MP4，有音轨时使用 AAC。

```bash
# 本机 Mac 安装和 iOS 真机包构建
./scripts/macos/build.sh
./scripts/build.sh --build-only

# 编译并安装到已连接的 iPhone，默认启动 App
zsh scripts/build.sh

# 从 Xcode 直接运行前，按目标平台准备依赖
bash scripts/codecs/build.sh macosx arm64
bash scripts/codecs/build.sh iphoneos arm64
bash scripts/codecs/build.sh iphonesimulator arm64
```

**运行步骤**：
- **macOS**：打开 `SpeedCut.xcodeproj`，选择 Scheme `SpeedCutMac` → `My Mac`；在 **Signing & Capabilities** 中选择你的 Team（或本地开发签名）后直接 Run。
- **iOS 真机**：打开 `SpeedCut.xcodeproj`，选择 Scheme `SpeedCut`，在 **Signing & Capabilities** 中选择你的 Apple Developer **Team**（必要时调整 Bundle Identifier），连接 iPhone 后点击 Run。
