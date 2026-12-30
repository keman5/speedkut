# SpeedCut Verification Spec v4

本文档定义轻剪（SpeedCut / ClipFlow）在修改**媒体解码、实时音频、时间轴状态机、导出拼接与磁盘缓存**时必须满足的工程红线与自动化验证门禁。

提交验收使用 `bash scripts/verify.sh --strict`。第 2.6 节列出逐项断言和需要另行实测的项目。第 5 节以提交号记录验收结果，历史记录只适用于对应版本。

## 1. 架构红线不变量（Invariants）

| 编号 | 不变量 | 强制约束 |
|---|---|---|
| INV-1 | **跨线程指针生命周期同寿** | 任何传给后台或 C 线程的裸指针（`mapped`、`SCScrubSharedState` 等），必须由统一的 `PCMStreamContext` 强持有并在 `deinit` 中释放；后台任务必须捕获 `context` 直至 C/Swift 写入彻底返回。取消路径（`ok == false`）严禁再写入 `validSampleCount`。 |
| INV-2 | **跨线程原子配对序与独占性** | `SCAtomicLoadU64` 必须使用 `memory_order_acquire`，`SCAtomicStoreU64` 必须使用 `memory_order_release`。所有并发读写的原子状态统一置于堆分配 C 结构体 `SCScrubSharedState` 中，严禁对 Swift class 存储属性并发 `&` 取址。 |
| INV-3 | **时间轴半开区间与单调播放** | `resolve(timelineTime:)` 必须按 `[tlStart, tlEnd)` 映射（仅尾段闭区间含 `total`）。播放期间必须锁定 `activePlaybackClipIndex`，禁止因 `outputLatency` 补偿回写 `currentTime` 导致跨切点死循环；切段判定统一基于同一延迟补偿基准并带尾音兜底超时。 |
| INV-4 | **缓存完整性与源文件指纹绑定** | 项目、PCM、波形、720p 代理与预导出使用可跨重启比较的同一源文件身份，详见第 2.6 节。创建新流式 PCM 文件前必须先移除旧 `.ready` 标记；大体积缓存一律放在 `Library/Caches` 并标记 `isExcludedFromBackup = true`，统一受 `MediaCacheManager` 1.5 GB LRU 配额管理。整个 `Documents/ClipFlow` 排除系统备份，包含原片、回收站、封面、项目索引、书签和导出任务。恢复到内部目录时继续排除，恢复到外部目录时清除轻剪的排除标记。 |
| INV-5 | **单写者与预导出取消隔离** | 任何新编辑或正式导出开始前必须先取消 `PreExportCoordinator` 在途任务；`PreExportCache.pruneStale` 跳过 `tmp_` 前缀文件，严禁误删活跃临时分片。 |
| INV-6 | **音频永不静默降级与无爆音包络** | `hasSamples(at:)` 必须校验 `isReady && engine.isRunning`。引擎恢复失败立刻降级回 `AVPlayer` 原声，且播放中途不在当前片段内硬切静音。增益变化必须经过限速斜坡（≥ 8ms）与半余弦交叉淡化（≥ 5ms）；快搓/跳搓绝不能将速度归零静音。 |
| INV-7 | **实时路径零阻塞** | CoreAudio 渲染回调零锁、零堆分配、零 ObjC。120Hz `onDisplayLinkTick` 零磁盘 I/O 与零 XPC 查询（`outputLatency` 仅通过通知缓存）。项目打开时的 `open` / `ftruncate` / `mmap` / `madvise` / JSON 读取全部在后台线程执行。 |
| INV-8 | **后台媒体任务三门控** | 后台缩略图、720p 全 I 帧代理与预导出均需遵守 `InteractionGate`、低电量模式与热状态（`thermalState >= .serious`）让路或休眠策略。 |
| INV-9 | **导出分片保真与资源加载契约** | 超过 24/32 分片的大型导出必须采用分层 `AVMutableComposition` + `AVAssetExportPresetPassthrough` 归并，禁止丢弃 MP4 Edit List（`elst`）的裸压缩包平移拼接。`AVAssetResourceLoaderDelegate` 必须用两个独立 `if` 处理 `contentInformationRequest` 与 `dataRequest`。 |
| INV-10 | **预览缓存一致性与主流素材对等性** | `MobileScrubPreview` 内存预算淘汰帧时必须同步移出 `completePages` 并清理空页；`cache(_:at:)` 因距离淘汰拒绝缓存来帧时，`loadNext()` 严禁将该页标为 `complete`。移动端预览清晰度（≥ 768px 长边）与关键帧窗口划分必须对 **HEVC 及 90°/180°/270° 旋转竖屏 H.264** 保持对等，禁止静默降级至 320×180 BGRA 糊图。NV12→BGRA 展开必须具备短期复用缓存或非阻塞预热，禁止 120Hz 主线程反复分配 1.3 MB `CGContext`。 |
| INV-11 | **混合导出快速预判、时间基对齐与音频切点连续性** | `SCOpenPackets` 必须可靠检测 B-frame / `video_delay`（在编码任何边缘片段前快速决策），严禁先重编码全部边缘再在拷贝首包阶段抛错回退。`SCVideoCutsAreSync` 必须以视频流自身 `start_time` 为基准且兼容 B-frame 重排索引，严禁混用容器最小 `file->start_time` 或仅检查 seek 后单包。`PacketMovie` 混合导出在非连续音频切点必须保留前置 MDCT priming 包并消除伪造首帧 3 连复写导致的瞬态瑕疵。 |
| INV-12 | **跨层契约单真相源与状态变更原子性** | 时间轴连续切点判定阈值必须在视图层（`TimelineTrackView` 手柄/拼接标记渲染）与 `EditorViewModel`（`mergeAdjacentClips` / `trimBoundary`）之间共享单一常量；视图渲染出的每一个可交互切分手柄必须 100% 可拖拽与合并，且无实质位移时不得压入空 Undo 记录或误报微调成功。对 `clips` 的批量/多字段变更（`invertAllMarks` / `clearAllMarks` / `mergeAdjacentClips`）必须先在局部变量构建后单次赋回，禁止在循环中触发 O(N) 次 `didSet` 与并发磁盘扫描。 |
| INV-13 | **代理降级闭环、音频图稳定性与故障可恢复性** | 720p 无音轨代理激活（`isUsingProxy == true`）期间若 `ScrubAudioEngine` 异常停止，应急降级必须先将 `AVPlayer` 切回原片音视频轨道再取消静音，严禁仅对无音轨代理取消静音造成假降级。禁止在运行中的 `AVAudioEngine` 上动态 `attach/connect` 节点触发 `AVAudioEngineConfigurationChange` 与 `detachPreview()` 自相踩踏；`ScrubAudioEngine` 会话恢复失败不得永久锁死 `isReady = false`，必须允许后续中断结束/显式操作重试。导出 `manifestLocked` 必须向 UI 暴露可见错误原因而非误报「源文件不可用」；`.reencode` 校验失败不得在 `markFailed` 前清空全部有效分片检查点。 |
| INV-14 | **120Hz 主线程性能预算、统一指纹与死代码零残留** | 时间轴波形层与播放头层必须分离（全览 `fitsTimeline` 或未滚动帧必须复用缓存图像/路径，严禁 120Hz 每帧对百万级 bins 重算 `vDSP` 与数千段 Bezier 路径）；项目/回收站列表封面图必须经异步解码与有界内存缓存（`NSCache`）渲染，严禁在 SwiftUI `body` 同步执行 `PlatformImage(contentsOfFile:)`。项目/媒体缓存指纹（`MediaEngine.sourceFingerprint`、`ProjectStore.refreshFolder`）必须与 `PreExportCache.sourceStamp` 统一到 `inode + 亚秒 mtime + size`。替换旧通路后必须在同一提交删除废弃死函数（如 `PreExportCache.pruneExpired`）并在 `verify.sh` 加入禁令。 |

## 2. 自动化测试套件（`SpeedCutMacTests`）

- **Suite A — 时间轴与播放状态机**（`TimelineAndPlaybackTests.swift`）
  - 验证 `resolve(timelineTime:)` 严格半开区间与尾段边界。
  - 验证跨切点连续播放（含 `outputLatency = 0 / 0.025 / 0.22s`）不回跳、不死循环、不提前截断。
  - 验证连续快滑飞轮加速（叠档递增、反向归零、慢速 1:1 跟手、轻点刹停）。
  - 验证撤销/重做与区间标删状态幂等。
- **Suite B — 音频爆音/无声根治与并发安全**（`ScrubAudioEngineTests.swift`）
  - 持续正拖和反拖一秒，检查 440 Hz 测试音的正向过零次数、有效音量和相邻采样跳变。仅检查音量会漏掉变调尖声。
  - 验证启停、大幅跳变、模式切换的最大相邻样本差值满足 anti-pop 门限。
  - 验证正常播放、慢速搓轨、中速搓轨、快速甩滑（> 0.5s 跨度）均保持有效 RMS 音量，绝不静音。
  - 验证 `PCMStreamContext` 在 50 次高速创建 + 流式写入 + 随机延迟释放下 0 Crash / 0 TSan Data Race。
  - 验证音频线程与主线程高频并发调用 `render`、`jumpTo`、`setScrubTarget`、`updateValidSampleCount` 时 TSan 0 告警。
- **Suite C — C 解码器与 ResourceLoader 契约**（`DecoderAndLoaderTests.swift`）
  - 模拟低电量模式禁止空闲预读，在同一位置直接开始拖动 29.97 fps、关键帧间隔 250 帧的 H.264 视频。验证交互仍能填充缓存，连续正反拖动 100 次逐帧核对时间和图层像素。只允许当前页和沿滑动方向的相邻页使用交互优先级。
  - 长视频打开后持续正反拖动，验证 iOS 预览持续换帧、快速波形先显示、完整分析在交互结束后写入缓存，以及取消后旧帧不会覆盖落点。
  - iOS 原生预览用 5 秒关键帧间隔的 H.264 测试片，预热后以 0.1 秒步长跨页正反拖动，逐帧渲染播放器和预览图层，检查相邻画面像素变化、原路折返像素一致及时间戳。验证冷启动立即松手时落点预览可先显示、播放器就绪后清除、半开片段边界、旧请求回写及切源失效。离屏渲染覆盖图层合成，真机触摸到屏幕刷新的耗时需在设备上测量。
  - 缓存未覆盖拖动位置时，交替跳到有声和静音区，验证短片段的内容、48 kHz 输出和首尾淡化。
  - 使用 `ffmpeg` 合成 H.264/AAC MP4、90° 旋转竖屏、BT.709、MKV (VP9/Opus)、MPEG-TS（含负 PTS / 非零 start_time）样本。
  - 验证 AVPlayer 和 `SCReadVideoFast` 在同一 GOP 内正反向拖动时显示不同帧，连续寻帧后停在最后请求的位置。
  - 验证拖动预览跟随试听时间，反拖时画面持续后退，切段时清除上一段的时间偏差。
  - macOS 用 250 帧间隔的 H.264 视频模拟反向慢寻帧，检查相邻预览按时间倒序显示、每组最多 96 帧且长边不超过 480 像素，松手后移除预览图层内容并精确定位原片。
  - 验证 `SCExtractPCMIntoMappedBuffer` 负 PTS 裁剪及取消后不再写入 `validSamplesAtomic`。
  - 验证 `SCOpen` 解析旋转元数据与 `DecodedExport` 输出方向和时长误差。
- **Suite D & E — 导出保真与缓存治理**（`ExportAndCacheTests.swift`）
  - 验证 1 分片、5 分片、35 分片（强制触发分层归并路径）导出产物经 `ffprobe` 检查：总时长误差 ≤ 2 帧、PTS 严格单调递增、无重复帧/回跳、音画时长差 ≤ 50ms。
  - 验证 `PreExportCache.pruneStale` 跳过 `tmp_` 临时文件，`PreExportCoordinator` 编辑/导出并发不产生竞态。
  - 验证损坏/中断 `.ready` 标记不命中缓存、源文件替换使缓存失效、`Library/Caches` 与 `isExcludedFromBackup` 配置生效。
  - 用 40 个旧版回收站视频连续启动两次，核对文件内容和备份标记。覆盖移入、导出替换、恢复、索引原子重写及硬链接和符号链接，确保轻剪目录内的数据仅保存在本机，外部文件夹的备份策略不变。
- **设置同步**（`SettingsSyncTests.swift`）
  - 仅允许语言、排序字段和方向、筛选、导出后删除原片、导出时常亮及快捷键使用同一个 iCloud 键值存储。验证首次合并、双向更新、无效值过滤和防止回写。
  - 在签名的 iOS 和 macOS 应用中核对 `com.apple.developer.ubiquity-kvstore-identifier` 相同。用相同 Apple 账户验证实际同步，后台单元测试使用隔离存储。

- **编辑内容和索引保护**（`DecoderAndLoaderTests.swift`、`ExportAndCacheTests.swift`）
  - Mac 全览随窗口和剪辑时长变化，定位后恢复原缩放。检查立即删段、跨切点反向删除、撤销、重做与智能标删，验证拼接后的新位置。12 秒样片剪去第 2 至 6 秒，检查成品为 8 秒，原文件字节保持一致。
  - 验证片头、片中、片尾不足 0.4 秒的语音不会在智能标删后消失。仅已解码的 PCM 可以生成预览，完整分析结束后才能标删。旧版波形失效时复用完整 PCM 重建。
  - 10 分钟 MP4 从原片第 580 秒开剪，连续跳转到第 301 秒，验证整片分析让路时可见分段优先显示、往回拖复用、退出丢弃未完成预览。测试附件记录分段就绪时间和实际时间线像素。
  - 10 分钟 MKV 的短音之间必须保持静音。裁剪后的 MP4 在 10、20、160 pt/s 下，强弱、短音和静音位置均与源音频对应，测试附件保留时间线截图。
  - 覆盖 MPEG-TS 中途切换采样率与声道数，以及 PQ 和 HLG 的 10 位 HEVC 解码导出。
  - 不同目录的同名视频必须独立保存并可在重启后恢复。索引损坏时保留原始字节并另存新编辑，恢复文件也损坏时暂停编辑。
- **导出安全回归**（`ExportAndCacheTests.swift`）
  - 原片默认保留。仅复制完整关键帧组。普通 H.264 和 HEVC 素材在切点附近局部编码，其余画面直接复制，混合导出为 MOV。检查双片段剪切时间、音轨覆盖、竖屏方向和完整解码。不满足混合条件或校验失败时回退到分片重编码。仅解码器路径预导出。验证同长度、同轨道的错误画面会触发一次清空分片后的重编码，失败时不替换原片。
  - 校验每轨有效区间，覆盖音轨超出视频尾部、选段不含音频、成品仅部分音频或视频、缺失半秒的情形。
  - 断点恢复需拒绝无记录和已变化的分片，同时保留未变化的分片。重新关联副本时重建任务并保留副本。
  - 回收站索引不可写时禁止替换原片。重启可认领已完成的备份和旧版孤儿文件，迟到的后台任务回调不得接管新任务。
  - 点击返回直接关闭编辑页，边缘手势独立控制拖动，不附加第二次滑出。横屏返回需在真机检查旋转时机。

## 2.5 对抗性验证矩阵与性能预算（Suite F，针对 v2 收敛盲区强制补全）

- **媒体形态笛卡尔积矩阵**
  - 必须覆盖：H.264 无 B 帧、H.264 含 B 帧、HEVC SDR、HEVC 10-bit PQ & HLG、90° & 270° 旋转竖屏、音频 priming 负 `start_time`、MKV、MPEG-TS 变采样率/声道、无音轨纯视频、60 分钟长片。
  - 要求预览清晰度、混合导出、二次混合剪辑、无损直出、代理降级全部通过上述矩阵，禁止仅用单一种合成无 B 帧正置 H.264 样片代表全量素材。

- **缓存与状态机对抗测试**
  - **64 MiB 满载淘汰后折返**：断言被淘汰页从 `completePages` 同步清除、空页从 `pages` 移除、往返补解命中率恢复且不出现永久空洞；`cache(_:at:)` 拒绝来帧时对应页不得被标为 `complete`。
  - **`PacketMovie` B-frame 长片快速拒绝**：用 `ffprobe` 核对连续 B 帧数与关键帧间隔。10 分钟（2 B 帧）、60 分钟（3 B 帧、长 GOP）及变长 GOP 的分片 MP4（6 B 帧）均须在边缘编码前回退。`SCOpenPackets` 拒绝这些视频，`DecodedExport.write` 调用次数为 0。无 B 帧对照组应完成首尾 2 次编码。分片 MP4 另走 `MediaEngine.exportMixed`，验证回退后的成片。
  - **`SCVideoCutsAreSync` 时间基与重排**：通过视频轨编辑列表把电影切点映射到原始视频时间，再以视频流自身起点定位。按 `ffprobe` 的关键帧 PTS 核对合法切点，前后各偏一帧必须拒绝。覆盖 AAC 负首包、负容器起点、音视频错开 0.5 秒、整体延迟、裁去片头的编辑列表、H.264 和 HEVC。首剪与二次直出均逐帧对照原片。另测负起点的 MPEG-TS 重排寻址。
  - **无音轨代理降级闭环**：在 `isUsingProxy == true` 时强制停止 `ScrubAudioEngine`，断言 `AVPlayer` 自动切回含音轨原片且取消静音恢复播放。
  - **`AVAudioEngine` 运行期未缓存试听与会话恢复**：运行中触发未缓存试听，断言不触发 `AVAudioEngineConfigurationChange` 自相踩踏且有有效输出；模拟一次会话恢复失败后再次中断结束可恢复 `isReady == true`。
  - **跨层契约与空 Undo 防护**：对 `0.0001s` / `0.01s` / `0.049s` / `0.051s` 边界间距验证 UI 手柄判定与 `mergeAdjacentClips` / `trimBoundary` 完全一致；拖拽被 0.5s 夹紧无实质位移时 `undoStack.count` 不增加且不误报微调成功。
  - **导出故障闭环**：`.reencode` 单分片校验失败后保留有效检查点供断点重试；`jobs.json` 读权限错误触发 `manifestLocked` 时 UI 显示明确锁定错误而非「源文件不可用」。

- **120Hz 性能与主线程预算门禁（量化红线）**
  - 1 小时视频全览（`fitsTimeline == true`）下连续 120 次播放头步进：波形绘制路径重建次数 ≤ 1（仅首次），单帧主线程耗时 P99 < 2ms。
  - `EditorViewModel` 50 段片段执行 `invertAllMarks` / `clearAllMarks` / `mergeAdjacentClips`：`clips` 发布次数与 `PreExportCoordinator.schedule` 调用次数严格为 1（O(1)）。
  - `MobileScrubPreview` 同一页内 2 秒区间往返搓轨 60 次：NV12→BGRA 转换次数 ≤ 唯一帧数（禁止重复主线程重分配 1.3 MB `CGContext`）。
  - 静态检查禁止 `PlatformImage(contentsOfFile:)` 出现在 `ProjectListView` / `GridProjectCardView` / `TrashSheetView` 的 `body` 中。

- **`scripts/verify.sh` 的静态与运行时检查**
  - 禁止死符号 `PreExportCache.pruneExpired` 残留。
  - 禁止在 `SpeedCut/Views/` 中直接同步调用 `PlatformImage(contentsOfFile:)`。
  - 禁止视图层硬编码 `0.05` 连续切点阈值与 ViewModel `0.000001` 分裂（强制共享单一常量）。
  - 增加 iOS 模拟器专项单元测试执行，禁止仅依赖 `generic/platform=iOS` 编译门禁覆盖 iOS 独占路径。

## 2.6 严格回归（Suite G）

本地临时目录内生成样片、书签、项目、缓存、回收站和任务清单。每个用例用独立目录。测试从正常入口发起操作，通过文件字节、重新加载的记录、解码结果或状态订阅检查结果。故障注入限定在测试目录内。下表用例名省略 `test` 前缀。

| 风险与用例 | 如何触发 | 验收条件 |
|---|---|---|
| 原片身份 · `ReplacementBeforeEnqueueCannotOverwriteNewSource`、`ReplacementAfterEnqueueIsRejected` | 扫描 4 秒测试片 A。把同路径换成 4 秒彩条 B，使用 A 的前 2 秒剪辑计划并开启替换原片。分别在入队前、入队暂停后换片 | 禁止按 A 的计划交付 B。B 原路径字节完全一致，回收站无 B。入队后换片必须暂停并提示重新授权 |
| 外部文件 · `ExternalSidecarSurvivesCopyExport` | 目录有 `sample.mp4` 和第三方 `sample_v1.json`，以保留原片方式导出 | 已有 JSON 逐字节保留。视频和分割记录共同避让冲突文件名，两者均可读且互相对应 |
| 恢复原子性 · `RestoreSurvivesProjectIndexWriteFailure` | 剪出 1–3 秒，移入回收站。恢复时临时让 `projects.json` 无法写入，解除故障并重建 Store | 成功返回时，重启必须取回同一剪辑。失败时至少保有一份可恢复记录与对应视频 |
| 旧索引 · `LegacyMigrationWhenOtherFolderScannedFirst` | A 留有书签，旧项目缺少文件夹键。B 有相同名称、大小、时间和内容的副本，启动先扫 B 再扫 A | B 获得独立 ID，A 保有原 ID 与剪辑。与既有 A→B 测试配对 |
| 换片缓存 · `SameMetadataReplacementInvalidatesEditsAndMedia` | 两部可播放的 MP4 补齐至等长，固定同一 mtime，原子替换后重启 | 预导出、波形、PCM、代理和项目识别结果一致。新片不继承旧剪辑。自动用例检查预导出指纹、波形和重启后的剪辑 |
| 校验范围 · `BadPassthroughCannotBeDeliveredAsCopy` | 在清单中模拟一个生成时已出错、记录与文件相符的成品。轨道和时长正确，画面全白，选择保留原片 | 禁止把错误成品交付为成功。可重新生成正确画面或报告失败。和已有替换原片用例对照 |
| 断点 · `RejectedFinalMovieKeepsValidReencodedCheckpoint` | 留下真实重编码分片及凭据，注入同长度白屏拼接结果，重启校验 | 拒绝错误成品，保留独立有效的分片字节与凭据。再次重启仍能验证该分片 |
| 错误反馈 · `ManifestFailureIsDistinctFromSourceFailure` | 原片正常，`jobs.json` 路径为目录，编辑页发起导出 | 编辑页仍在，任务数为零，错误明确指向任务记录。另测源文件缺失和只读目录 |
| 累计误差 · `AdjacentFractionalFramesKeepOriginalDuration` | 9,000 帧、30000/1001 fps，每 30 帧切一刀，保留全部 300 段 | 计划时长与整片相差最多一帧。另需核对成品帧数、帧序及 JSON 最后边界。参考值从原始帧数与帧率计算 |
| 稀疏音轨 · `AudioStartsAtPresentationTimeAfterLongGap` | 17 秒 MKV，音频首包在第 15 秒，用 ffprobe 读包 PTS | 48 kHz PCM 首次超过 0.01 的时间误差 ≤ 2 ms，波形首峰误差 ≤ 1 个 10 ms 区间。前方静音不可出现提前的音频块 |
| 预览 · `HEVCPreviewKeepsDetail`、`ReturningToEvictedPageRefillsCache` | 1280×720 HEVC 慢拖，另用 18 秒旋转 H.264 从第 9 秒预热三页后回到 0.25 秒 | 检查缓存命中后的实际图像长边 ≥ 768。缓存 ≤ 64 MiB，折返 2 秒内恢复命中。单帧随机取图不能证明缓存已恢复 |
| 状态 · `ClampedTrimDoesNotChangeHistory`、`BatchChangesPublishOnce` | 把已在 0.5 秒下限的切点拖到 0.25 秒。另对 50 段依次反选、清除、合并，订阅每次 `$clips` | 无位移不压入撤销历史。三个批量操作各发布一次。每次订阅得到的总长均为 50 秒 |
| 性能 · `BatchLatency` | Swift `-O`，依次构造 50、250、500、1,000 段。每档热身一次，计时 10 次同步反选。关闭预导出缓存且无额外订阅 | 每档中位数 < 8.33 ms，记录最大值。该值只衡量主线程同步调用。完整绘制另按第 2.5 节检查 |

### 仍需独立证据

- **文件生命周期**。同一路径在打开、入队、分片完成、交付前再次校验。项目与缓存共同保存卷、文件 ID、亚秒修改时间和大小，文件提供方缺少可靠身份时禁用破坏性操作。覆盖同 inode 改写、等长同秒换片、同名不同扩展名、版本号冲突、改名、JSON 写失败。每次替换、恢复、重命名都在各持久化步骤前后模拟中止，再启动两次，核对字节、剪辑、备份和任务回执。
- **成片内容**。独立提取源轨道时间戳，覆盖 23.976、29.97、59.94、可变帧率与非零起点。对连续切割、删除间隔、二次剪辑分别检查计划、成片与 JSON。无损路径逐帧比对，重编码路径使用带帧号样片。AAC 使用不同频率和短脉冲标识相邻片段，解码首尾及每个非连续切点两侧各 100 ms，与独立解码后再裁剪的 PCM 比较。记录瞬态、错位和缺样，禁止仅以能播放、轨道存在、时长正确验收。
- **性能与设备**。缓存发生真实淘汰与拒收时分别记录页面完整位、空页、补解次数和峰值内存。macOS 全览用 Instruments 记录 120 次播放头变化期间实际路径重建次数及 P99。iOS 真机验证未缓存试听、代理播放中断后原声音量恢复、后台到期及再次恢复。同账户的签名双端检查 iCloud 设置写入和读取。记录机型、系统、供电和热状态。
- **构建隔离**。构建前后对比项目外工具缓存，禁止清空全局 Go 缓存。验证本机安装助手在场及缺失两条路径，原 Bundle ID、团队与签名要求必须匹配。

## 3. 验证命令

```bash
bash scripts/verify.sh --strict
```

脚本按顺序执行：
1. 静态红线扫描（INV-1/2/6/9 关键模式检查 + 死函数/重复 include 检查）
2. `xcodegen generate` 同步工程，随后运行 `scripts/preview/build.sh` 的独立预览检查。
3. `SpeedCutMacTests` 全量单元测试，含 `ExportTimingTests`。样片由本机 `ffmpeg` 合成，`ffprobe` 提供独立的包时间戳，解码画面用 `framemd5` 逐帧核对。
4. `SpeedCutMacTests`（开启 `-enableThreadSanitizer YES`）并发安全压测。随后创建临时 iPhone 模拟器，在后台运行 `SpeedCutIOSTests`，验证音频中断通知、后台导出配置与过期回调。测试退出时只删除本次创建的模拟器。模拟器不覆盖真实来电或系统调度到期。
5. `SpeedCutMac`（macOS）与 `SpeedCut`（iOS `generic/platform=iOS`）构建验证
6. `--strict` 追加运行 `bash scripts/review/build.sh`，独立清理测试产物、启用 `SPEEDCUT_REVIEW` 和 Swift 优化，后台运行 Suite G。可单独运行该脚本复查。日志、测试结果和统计在 `Build/VerifyReview/`，复跑前保存上次证据。

普通、TSan 和模拟器测试各自保留 `Build/TestRuns/<套件>.<随机标识>/` 下的日志、结果包和统计文件。`scripts/tests/check-results.py` 对比实际用例标识和源码清单。每个测试类使用与类名相同的文件名，普通套件排除单独执行的预览与严格回归用例。测试缺失、重复、跳过、预期失败或没有产出结果时均返回非零状态。

## 4. 提交准出标准（Definition of Done）

1. `bash scripts/verify.sh --strict` 全部阶段退出码为 0。普通与 TSan 逐项对照测试清单，Suite G 至少 25 项。空跑、跳过、预期失败、异常中断均不得记为通过。无参数入口仅报告基础检查。
2. 涉及音频/解码/并发/导出/缓存的每次改动，均需补充或更新对应回归测试。
3. 替换旧通路时同步清理死代码与废弃导出符号。
4. 新发现的场景按第 4.1 节判断是否属于本轮。只有现有验证入口无法覆盖本轮必验项时，才按需调整验证脚本和规范。
5. 每个问题记录触发提交或遗留来源、修复前失败证据、修复后同一用例结果、相邻状态对照和复测版本。涉及设备或实际绘制的项目须附独立证据。汇总时列出通过、失败和待测项，按用例统计，单个用例的多条失败断言只计一次。

<a id="review-stop"></a>

### 4.1 审查停止规则

1. **先定范围。** 开始前用一句话写清用户要完成的操作、预期结果和适用的验收项。默认只检查本次改动及直接受影响的路径。全项目审查需要用户明确提出。
2. **只修有证据的问题。** 本轮只处理用户指定的问题、违反既定验收项的缺陷和本次改动引入的回归。以复现步骤、失败测试、日志或可直接证明的错误代码路径为依据。优先做最小修复，禁止因假设新增兜底分支、状态、重试机制或顺手重构。范围外有确凿证据的重大风险单独告知用户。
3. **一次检查，最多一次复验。** 只要求审查时，首轮汇总后结束。已授权修复时，集中修复后只复验原失败用例、直接相关路径和既定必验项。提交验收仍须执行第 4 节的严格检查。换文件、换检查角度或发现新场景都不能重置轮次。
4. **到点停止。** 适用验收项全部通过就立即交付。复验后仍有失败或缺少必要证据，标明未通过或未验证，给出具体阻塞项和已有证据，结束本轮。禁止放宽断言、跳过必验项或自动开始下一轮。
5. **重新开启。** 仅在用户明确要求继续，或出现能推翻原结论的新证据（如新的复现样本、崩溃日志、后续改动导致原用例失败）时，针对受影响项重开。历史记录和推测本身不能触发复审。

## 5. 复审迭代记录（Review Log）

### Round 1（2026-12-28）
- **新增捕获缺陷**：
  1. `MediaDecoder.c`: `resetFromFastKeyMode` 清空 `position=-1` 后，`seekTo` 在 MPEG-TS `< 5s` 场景误跳过 `byte-0` seek，导致快搓后切回精确帧直接 EOF。→ 新增 `needsSeek` 标志强制回卷，并补充 `testMPEGTSNonZeroStartTimeAndNegativePTSAudio`。
  2. `MediaDecoder.c`: `SCExtractPCMIntoMappedBuffer` 原先每 32 帧检查一次取消，导致 20ms Opus 帧在第 32 帧前已发布 24,840 样本。→ 改为首帧 + 每 8 帧 + 发布前 + 尾部 flush 前四重取消检查。
  3. `ScrubAudioEngine.swift`: 慢速 60Hz 持续拖动时，到达 `goal` 瞬间立即把 `targetGain` 置 0 会引起 8ms 反复淡入淡出斩波感。→ 增加 20ms（960 样本）holdover 保持窗口，并新增 `continuous slow drag AM drop-out` 回归测试。
  4. `EditorViewModel.swift`: 连续切点切换时仍显式调用 `showVideoFrame(..., exact: true)`，引入不必要的画面 seek 抖动。→ 仅在跳过已删段（非连续切点）时显式 seek。
  5. `ExportManager.swift`: `MediaCacheManager` 独立按 `modDate` 淘汰可能拆散 `.pcm` 与 `.ready`，且 `attachStore` 双遍扫描 `PreExport`。→ 收敛为单遍扫描 + 同指纹原子缓存组淘汰 + 10 分钟活跃 `tmp_` 保护窗口，补充两项回归测试。
  6. `VideoProject.swift` / `ProjectStore.swift`: 仅靠 `fileSize` 无法检测同字节数文件替换。→ 增加可选 `sourceModifiedAt` 字段（向后兼容旧 `projects.json`）。
- **验证规范增量更新**：
  - INV-4 补充「成组原子淘汰（`.pcm` / `.ready` / `wave_`）+ 10 分钟 `tmp_` 保护窗口」。
  - INV-6 补充「慢速持续搓轨必须保留 ≥ 20ms holdover，防止 60Hz 斩波」。
  - Suite C 强制包含 MPEG-TS `< 5s` 快搓→精确帧切换与 `shouldCancel` 首帧零发布验证。
  - `scripts/verify.sh` 增加禁止 `ProjectListView` / `RootTabView` 顶层 `@ObservedObject.*ExportManager` 误订阅检查。

### Round 2（2026-12-28）
- **新增捕获缺陷**：
  1. `ScrubAudioEngine.swift`: Round 1 引入的 20ms holdover 在 `pos` 到达 `goal` 时停住 `pos` 但维持 `gain = 0.65`，会形成一段非零直流（DC）定格平台，在低音或人声波峰处产生嗡嗡杂音；而且仅用 RMS 断言无法识别该直流定格。→ 改为 holdover 期间沿 `lastScrubDir` 做受限微滚动（`0.35x`，偏离不超过 960 样本且严守边界），保证输出真实交流波形（AC）而非直流定格。
  2. `ScrubAudioEngine.swift`: 微滚动偏离 `goal` 超过 `arriveThreshold`（96 样本）后，若无锁定标志会再次跌回追赶分支形成静止振荡、永远无法淡出静音。→ 新增 `lastScrubGoal` + `isScrubHolding` 锁存状态，仅在 `goal` 真实变化 > 1 样本、模式切换或 `jumpSeq` 更新时解除；到点 20ms holdover 后 8ms 平滑归零收敛。
- **验证规范增量更新**：
  - INV-6 增加 **Anti-DC-Freeze & Anti-Oscillation 红线**：「音频断言不能只测 RMS，必须同时校验交流标准差（`stdDev > 0.08`），且停手固定 `targetSample` 40ms 后尾部 10ms 必须收敛至绝对静音（`rms < 0.001` 且末样本 `< 0.001`）」。
  - `ScrubAudioEngineTests.testPlaybackAndScrubStayAudibleWithoutPops` 增加 `minBlockStdDev > 0.08` 与静止收敛静音断言。
  - `scripts/verify.sh` 作为全量收敛门禁，确保 `maxStep` / `stdDev` / 静止收敛断言每次必跑。

### 2026-12-29 导出和缓存回归检查

- 混合导出使用源视频和 48 kHz 边界编码器的共同时间刻度。单用源刻度时，15,360 Hz 轨道无法精确表示 4.95 秒的剪切点。保留二次剪辑测试，另测 23.976 fps、90 kHz 视频、连续剪切与 5 ms 删除间隔。两个剪切点落在同一个 AAC 包时，两个编辑区间都要能读取该包。
- 拼接按原计划的时长推进，避免把 AAC 填充误当作额外片长。分别检查 26 个带填充分片的多层拼接、原片真实音频尾段和竖屏方向。
- 清单损坏时保留原文件，备份到同目录的 jobs.unreadable.json 或 trash.unreadable.json，后续记录写入对应的 recovery 文件。读文件失败时禁止覆盖。仅在主任务清单成功解码后清理无任务引用的 UUID 目录。
- 重新打开同一项目时，旧映射仍可写入自己的文件，不能给新文件发布就绪标记。两种音频解码路径写满 24,000 个样本后都应成功，已发布样本数不能超过容量。配额测试将预导出媒体及其凭据成组淘汰，同时保留活跃的临时文件。
- 预览帧缓存按实际行跨度计费，上限 64 MiB。该值不含播放器、解码器和临时渲染缓冲。检查静音 HEVC 旋转 90° 和 270° 后的中断续读，以及标注 BT.601 的高清素材。
- 编辑器检查无效区间保留起点、适应窗口时退出边界调整、播放时切割合并会暂停。快捷键检查包含未显式同步的默认绑定。

### Round 3（2026-12-29 深度复审）
- **为何 v2 未彻底收敛（5 个方法论缺陷）**：
  1. **补丁拟合式测试**：测试仅围绕当日修过的窄场景构造，未验证相邻状态转换（如 64 MiB 淘汰后回读、`manifestLocked` 向上透传、`.reencode` 失败保留检查点）。
  2. **理想化/Mock 媒体偏差**：样本集中于无 B 帧、正置 `transform.isIdentity` H.264，系统性漏掉了 HEVC、90°/270° 旋转竖屏、H.264 B-frame 重排及 AAC 负 `start_time` priming。
  3. **跨层契约漂移（无单真相源）**：UI 层与 ViewModel 层分别硬编码连续切点阈值（`0.05` vs `0.000001`），缓存指纹（`sourceFingerprint` vs `sourceStamp` vs `refreshFolder`）三套标准并行。
  4. **缺少 120Hz / 主线程性能预算**：`verify.sh` 只测功能正确性与 TSan，对每帧全览波形 `vDSP` 重算、主线程 NV12→BGRA 分配、列表 `body` 同步读盘解码及循环触发 O(N) `didSet` 毫无量化门禁。
  5. **仅在 macOS 运行单测**：iOS 仅做 `generic/platform=iOS` 构建校验，导致 `MobileScrubPreview`、`isUsingProxy` 降级与真机音频图切换等 iOS 独占路径未受运行时测试约束。

- **新增捕获的 13 项明显缺陷**：
  1. **[高危/逻辑] `MobileScrubPreview.swift:302-321, 480`**：64 MiB 淘汰时未同步清除 `completePages` 与空页；`cache(_:at:)` 拒绝来帧时 `loadNext()` 仍无条件执行 `completePages.insert(index)`，导致永久空洞。
  2. **[高危/逻辑] `MobileScrubPreview.swift:170-171`**：仅 `H264` + `transform.isIdentity` 启用 `VideoDecoder` / `ScrubWindows` / `ScrubPixels`（768px NV12）；HEVC 与旋转竖屏 H.264 静默降级到 `AVAssetReader` + 320×180 BGRA 糊图。
  3. **[高危/性能&逻辑] `MediaDecoder.c:681` + `PacketMovie.swift:240-274`**：`SCOpenPackets` 仅检查 `video_delay`（MP4 解复用常为 0），未在编码边缘前识别 B-frame，`PacketMovie.write` 先重编码全部边缘片段后才在首包读取抛错回退。
  4. **[高危/逻辑] `MediaDecoder.c:195-210`**：`SCVideoCutsAreSync` 使用容器级最小 `file->start_time`（含 AAC 负 priming）而非视频流自身 `start_time`，且 seek 后仅检查首个视频包，易在 B-frame / 负起点素材上误拒合法切点。
  5. **[高危/音频] `PacketMovie.swift:178-183`**：`AudioWriter.write` 在 `mediaTime == .zero` 时将首包 AAC 复写 3 次（`for _ in 0..<3`），且非连续切点跳过前置 priming 包，破坏 MDCT 重叠相加连续性。
  6. **[高危/音频] `EditorViewModel.swift:456-475, 1106-1116`**：`isUsingProxy == true`（无音轨 720p 代理）期间若 `ScrubAudioEngine` 异常停止，应急降级仅取消 `player.isMuted` 而未切回含音轨原片，造成假降级无声。
  7. **[高危/音频] `ScrubAudioEngine.swift:427-439, 624-627, 722-745`**：在运行中的 `AVAudioEngine` 上动态 `attach/connect` 未缓存试听节点会触发 `AVAudioEngineConfigurationChange` 与 `detachPreview()` 自相踩踏；且 `startAudioSessionAndEngine()` 失败一次置 `isReady = false` 后会永久阻断后续 `ensureRunning()` 恢复。
  8. **[中高危/契约] `TimelineTrackView.swift:539, 683` vs `EditorViewModel.swift:1420, 1440`**：视图层按 `< 0.05` 渲染连续切分手柄与合并按钮，ViewModel 按 `< 0.000001` 放行；且被 0.5s 夹紧无位移的边界拖拽仍会压入空 Undo 并提示微调成功。
  9. **[中高危/数据安全] `ExportManager.swift:1799-1801, 1863` + `EditorViewModel.swift:1834-1844`**：`manifestLocked` 导致 `enqueue` 返回 `nil`，但编辑页统一误报 `export.error.source_unavailable`；`ExportManager.swift:1173-1175` 在 `.reencode` 校验失败时于 `markFailed` 前清空全部有效分片检查点。
  10. **[中高危/缓存一致性] `MediaEngine.swift:393-398` + `ProjectStore.swift:531-533` vs `MediaCacheManager.swift:15-19`**：三处源文件指纹标准不一致（`sourceFingerprint` 取整 mtime 且无 inode，`refreshFolder` 容忍 1.5s 漂移且无 inode，仅 `sourceStamp` 包含 inode + 亚秒 mtime + size）。
  11. **[性能/120Hz] `TimelineTrackView.swift:145-160, 415-445`**：播放头高频跳动时即使在 `fitsTimeline` 全览模式或未滚动状态下也每帧重算完整 `TimelineWaveform.path`（含 `vDSP` 与数千段曲线）。
  12. **[性能/120Hz] `EditorViewModel.swift:124-132, 1635-1652`**：`invertAllMarks` / `clearAllMarks` / `mergeAdjacentClips` 在循环或连续赋值中触发多次 `clips.didSet`，引发 O(N) 次 `schedulePersist`、`requestVisibleWaveform` 与 `PreExportCache.pruneStale` 磁盘扫描；另 `MobileScrubPreview.swift:98-117` 主线程反复分配 `CGContext` 做 NV12→BGRA 转换。
  13. **[性能&卫生] `ProjectListView.swift:851, 1315, 1587` + `MediaCacheManager.swift:98-141`**：列表/网格/回收站视图在 `body` 内同步调用 `PlatformImage(contentsOfFile:)` 阻塞主线程；`PreExportCache.pruneExpired` 已被 `MediaCacheManager.pruneExpired` 替代但仍作为死函数残留。

### Round 3 第 3、4 项验收（2026-12-29）

- 旧版在构造读取器时已经检查首包。部分分片 MP4 通过了打开阶段的检查，在首包被拒绝。第 3 项增加轨道重排预判和 FFmpeg 限量探测。三组含 B 帧的样片均在边缘编码前回退，`DecodedExport.write` 各调用 0 次，无 B 帧对照组调用 2 次。10 分钟与 60 分钟长片由 100 秒的完整 GOP 序列循环封装生成。
- 第 4 项复现了裁去开头 0.5 秒后，第 2 秒的原始关键帧映射到 1.5 秒却被误拒的问题。修复后，7 组 MP4 的关键帧及前后相邻帧判定均符合预期，每组首剪 96 帧、二次剪辑 48 帧，合计 1,008 帧的解码画面与原片对应区间一致。负起点 MPEG-TS 单独验证包寻址。
- `bash scripts/verify.sh` 通过。macOS 普通测试与 Thread Sanitizer 各通过 124/124 项，均含 3 项 `ExportTimingTests`。macOS、iOS 目标均构建成功。

### Round 4（2026-12-29，UTC+8）

审查范围为 `615faa5..5744684`，本地所有分支当日共 17 个提交，47 个文件。动态测试针对最终代码，提交对照表包含当天重构沿用的旧逻辑。

**严格验收失败。** Mac mini M4、macOS 27.2.1、Xcode 27.3。普通与 TSan 各通过 124/124 项，均跳过 0 项，macOS 和 iOS 目标构建成功。新增 Suite G 通过 1 项、失败 15 项、跳过 0 项。通过项是入队后换片的对照组。失败项包括同一根因的不同表现，合计 29 条断言。严格入口返回非零退出码。

| 反选片段数 | 50 | 250 | 500 | 1,000 |
|---|---:|---:|---:|---:|
| 同步调用中位数（ms） | 0.58 | 4.20 | 10.91 | 35.84 |
| 同步调用最大值（ms） | 0.65 | 5.70 | 11.60 | 37.82 |

500 段和 1,000 段均超过本次设定的 120 Hz 单帧预算。测量范围为 `invertAllMarks()` 返回前的主线程工作，渲染耗时另测。旋转视频折返前实测缓存 67,092,480 字节，上限 67,108,864 字节。

| 提交 | 复核路径与结论 |
|---|---|
| `4b85b23`、`63afe26` | iOS 搓轨、图像清晰度和缓存预算。HEVC 细节与满缓存折返均有失败用例 |
| `24b9d5a`、`27cfba9`、`b5b44ea`、`12850b0` | 暂停恢复、任务身份、交付和回收站。入队后换片能拦截，入队前换片会覆盖新片；索引写失败时恢复会丢失编辑 |
| `ea57b21`、`1cdef18` | 备份标记、设置同步与签名。原有硬链接、符号链接、隔离设置存储用例通过。签名双端云同步待实测 |
| `c5ca9e6` | 项目迁移与成片校验。反序扫描同名副本会认领旧记录；普通副本导出缺少内容比对 |
| `ca767bc`、`8d40394` | 波形、分段优先级、全览和立即删除。连续静音测试通过，稀疏音频首包提前。批量编辑暴露中间状态 |
| `55fca4a`、`372aa6e`、`cb3f649` | 混合导出、分割记录、选区删除。原有反向选区和跨切点删除测试通过，成品与 JSON 冲突、重编码失败清空断点仍可复现 |
| `8bbad22`、`a05c5c9`、`5744684` | 轨道时钟、B 帧、解码、缓存及构建。原有 B 帧早退和关键帧用例通过。非整刻度连续切分仍累计漂移，换片后缓存判断仍不一致 |

#### 已复现的文件和内容风险

1. **高，换片后覆盖新素材**。`ExportManager.swift:425` 在入队时才采集源身份，`EditorViewModel.swift:1838` 复核剪辑与设置。入队前替换成 4 秒彩条后，旧项目仍按原来的 2 秒选区完成替换，完整彩条在回收站。入队暂停后做同样替换会触发重新授权。
2. **高，外部 JSON 被改写**。`MediaEngine.swift:1185` 只检查视频名，`ExportManager.swift:1603` 传入 `overwrite: true`。保留原片导出时，第三方 14 字节的 `sample_v1.json` 被分割记录取代。覆盖开关源自 12 月 25 日的 `9c93449`。同一提交的 `ProjectStore.swift:810` 在改名时也会移除目标 JSON，此分支只做了代码检查。
3. **高，恢复成功后剪辑消失**。`ProjectStore.swift:1045` 先移除回收站记录，随后 `saveIndex()` 捕获失败且无返回值。模拟项目索引写失败后，恢复返回成功，重新打开时视频还在，原 1–3 秒剪辑变回 0–4 秒，回收站也无原记录。
4. **高，目录和缓存串用**。`ProjectStore.swift:522` 在书签指向 A 时仍允许先扫描的 B 按大小与时间认领 A 的旧项目。另一组换片用例中，`MediaEngine.swift:402` 用整秒及大小作为键，`ProjectStore.swift:532` 容忍 1.5 秒偏差，`MediaCacheManager.swift:15` 则使用 inode 与亚秒时间。同路径等长等时换片后，预导出检测到变化，旧波形和剪辑仍命中。
5. **高，错误画面通过交付**。`ExportManager.swift:1164` 在保留原片、直接复制的分支跳过逐点源图对照。注入一个与清单匹配、轨道和时长正确的白屏渲染文件后，恢复任务将该文件逐字节交付并报告完成。该用例验证校验漏洞，白屏由测试注入。
6. **高，长静音后的声音提前**。`MediaDecoder.c:532,584` 将单次跳过的空白限制为 10 秒。ffprobe 读到音频首包为 15 秒，完整 PCM 与波形在 10 秒就出现第一个音频块。此限制在昨日已有，今日波形分析沿用。原生路径 `MediaEngine.swift:675` 也有限制，需独立实测。
7. **高，连续切点累计偏差**。`ExportTimeline.swift:9` 对每段起点和时长按 600 Hz 换算，`native` 再累加。原片 300.300 秒，完全保留的 300 段计划只有 300.100 秒。此处测得的是计划时长，成片帧数和音画偏移待逐帧核验。

#### 已复现的恢复、交互和性能问题

- `ExportManager.swift:1173,1200,1215` 在重编码成品校验失败后，连同已验证的独立分片一起清空。重启后的有效断点从 1 变成 0。清单路径不可读时，`EditorViewModel.swift:1842` 提示无法读取原视频，原片实际可读。
- `MobileScrubPreview.swift:169,279` 只给正置 H.264 使用高清路径。1280×720 HEVC 缓存图长边实测 320 像素。`cache` 在第 315 行拒收帧或第 316 行淘汰帧，第 480 行仍可标记整页完成。旋转视频从第 9 秒折返到 0.25 秒，2 秒后缓存仍未命中。测试在 Mac 上直接调用共用预览代码。
- `EditorViewModel.swift:1435` 开始拖动即压栈，夹紧后内容相同仍多 1 次撤销。`TimelineTrackView.swift:683,765` 使用 50 ms 判据并无条件提示成功，模型第 1445 行使用 1 μs 判据。
- `EditorViewModel.swift:1427,1635,1645` 逐字段和逐段写入。50 段反选、清除、合并分别发布 50、50、4 次，合并过程中订阅者可读到 51 秒的临时时间线。批量循环源自早期版本，今日新增的波形请求和既有持久化调度都受到影响。预导出仅在兼容解码等条件满足时启动，发布次数与实际磁盘扫描次数应分别统计。

#### 还需运行时验证的代码风险

- 无音轨代理激活后，`EditorViewModel.swift:1106` 仅取消静音并继续播放。引擎启动失败会清除 `isReady`，`ScrubAudioEngine.swift:721` 的重试又要求它为真。需要真机中断、蓝牙切换、未缓存试听和恢复后有效音量证据。
- `PacketMovie.swift:174` 仍重复写入首个 AAC 包三次，非连续区间直接跳到目标包。需检查切点瞬态；当前测试只证明编辑区间和可解码性。
- `TimelineTrackView.swift:138,435` 将播放头与波形绘制放在同一观察路径，`MobileScrubPreview.swift:102,521` 在展示时申请位图，`ProjectListView.swift:851,1315,1587` 同步加载封面。实际重建频率、主线程 P99 和掉帧数待采样。
- `a05c5c9` 在 `scripts/macos/build.sh:20` 加入全局 `go clean -cache`，会清空其他项目共享的 Go 编译缓存。安装助手缺失时第 77 行附近的覆盖分支只比对 Bundle ID，缺少原签名要求比对。此次审查只运行测试构建。

<a id="mobile-scrub-120"></a>

## iOS 拖动预览保护记录（2026-12-30）

保护用户在音轨上连续反拖、折返和减速时看到的真实画面变化。适用 INV-8、INV-10 和第 2.5 节。此记录是长期回归基线，不授权扩大第 4.1 节的复验范围。

### 触发与修复

- 2026-12-29 的 `8bbad22` 在三种素材正反拖动中均为 120 次换帧、120 次命中。当天 21:47 的 `a05c5c9` 引入 64 MiB 逐帧淘汰，页首被删或后续帧拒收时仍保留整页完成标记，且只能按末帧续读。12 月 30 日的 `863e54b` 仍使用相同预览代码。竖屏折返后旧版缓存占 67,092,480 字节，返回 0.25 秒等待 2 秒仍未补齐。1280×720 HEVC 的预览长边仅 320 像素。
- 保留 64 MiB 预览页预算，按真实行跨度计费。在关键帧窗口内按帧大小细分，优先填充当前页和行进方向的邻页。按优先级从低到高裁掉页尾，留下连续前缀。裁剪即撤销完整标记，空页删除，拒收最后一批也不能报完整。折返从保留末帧继续。严禁通过增加预算或降低清晰度掩盖缺帧。
- 常规 H.264、旋转 H.264 与 HEVC 共用索引和 NV12 读取。正常比例高清素材按 768px 长边预览，按源方向显示。细搓时用已转换位图替换对应帧并按实际增量计费。预热仅准备下一张显示图，不可直接覆盖图层。测量不包括播放器、解码器或临时显示缓冲。采样档位按素材时间计，不能直接换算成屏幕帧率。

### 固定验收

`bash scripts/preview/build.sh` 运行独立的后台优化测试。它是 `zsh scripts/build.sh` 和 `bash scripts/verify.sh` 的前置检查，单独通过不代表整个项目通过严格验收。日志、XCTest 结果和摘要在 `Build/PreviewGate/run.*/`。正常构建不得跳过此检查。

1. 使用 ffmpeg 生成 960×540、30 fps、24 秒、GOP 180、无 B 帧的 testsrc2。另生成旋转 90° 的同一 H.264 码流和 HEVC。每个素材从 9 秒开始预热 2 秒，三段连续执行，不重建缓存。
2. 每段按 120 Hz 请求一次，共 120 次。先从 9 秒以 −75 ms 步长回到 0，再以 +75 ms 步长回到 9 秒，最后以 +50 ms 步长推进到 15 秒。每次对比 160×90 离屏图层像素，取图前独立计缓存命中。逐段要求换帧 ≥110、命中 ≥110、连续重复 ≤2、超期 ≤10、总耗时 <1.1 秒、预览缓存 ≤64 MiB。三段都检查输出尺寸与方向，禁止跨段取平均。
3. 同一页 2 秒区间往返 60 次，验证 40 个采样位置各自复用同一张图。并保留旋转视频满载折返、HEVC 细节、低电量、跨页像素一致性、冷松手和中断恢复用例。缺用例、跳过、缺少任何一段记录均须失败。
4. 该检查测量 Mac 后台宿主中的移动端预览图层，未包含 UIKit 触摸、波形合成、真机刷新调度与温控。真机触摸到显示的延迟须另测。

### 版本对比

每格依次为换帧次数 / 缓存命中次数 / 最长连续重复次数。三项均按每段 120 次请求统计。

| 版本 | 素材 | 反拖 | 正拖 | 减速 |
|---|---|---|---|---|
| 8bbad22 | H.264 | 120/120/0 | 120/120/0 | 93/120/2 |
| 8bbad22 | 竖屏 H.264 | 120/120/0 | 120/120/0 | 93/120/2 |
| 8bbad22 | HEVC | 120/120/0 | 120/120/0 | 93/120/2 |
| a05c5c9 | H.264 | 111/111/9 | 116/112/4 | 93/120/2 |
| a05c5c9 | 竖屏 H.264 | 107/91/5 | 111/92/4 | 90/120/2 |
| a05c5c9 | HEVC | 113/97/2 | 113/98/4 | 93/120/2 |
| 863e54b | H.264 | 111/111/9 | 117/112/2 | 96/120/2 |
| 863e54b | 竖屏 H.264 | 111/91/3 | 112/92/4 | 96/120/2 |
| 863e54b | HEVC | 111/97/3 | 114/98/4 | 93/120/2 |
| 1.0.41 (42) | H.264 | 120/120/0 | 120/120/0 | 120/120/0 |
| 1.0.41 (42) | 竖屏 H.264 | 120/120/0 | 120/120/0 | 120/120/0 |
| 1.0.41 (42) | HEVC | 120/120/0 | 120/120/0 | 120/120/0 |

2026-12-30 定向复验使用 `863e54b` 上的修复工作区，MacBook Pro arm64、macOS 27.2.1、Swift 优化构建，记录位于 `Build/PreviewGate/run.x19fYYwH/`。10 项通过，0 失败，0 跳过。9 段共 1,080 次画面变化，最大页缓存采样值 67,018,752 字节。竖屏反拖有 1 次请求处理超过当次预定采样时刻，其余 8 段均无超期。独立满载用例折返前为 67,046,400 字节，0.25 秒处先未命中，随后在 2 秒限时内成功补回。HEVC 长边及旋转方向通过。iOS Debug 版本 1.0.41 (42) 已安装到 iPhone.17，未启动应用，未做真机触摸帧率测量。本次为定向复验，未执行全项目严格准出。

### 2026-12-30 HEVC 长 GOP 拖动修复

同一 Mac 后台优化宿主，固定素材和请求轨迹不变。每格为换帧 / 命中 / 最长连续重复。峰值按预览缓存字节计。

| 版本 | 素材 | 反拖 | 正拖 | 减速 | 峰值 |
|---|---|---|---|---|---|
| 1.0.45 (46) | H.264 | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |
| 1.0.45 (46) | 竖屏 H.264 | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |
| 1.0.45 (46) | HEVC | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |
| 1.0.46 (47) | H.264 | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |
| 1.0.46 (47) | 竖屏 H.264 | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |
| 1.0.46 (47) | HEVC | 120/120/0 | 120/120/0 | 120/120/0 | 67018752 |

前后日志为 `Build/PreviewGate/run.IRYMHgKi/test.log` 和 `Build/PreviewGate/run.wPY7XVCE/test.log`。修复版 12 项通过，含长甩滑 13 段与新增的 1080p HEVC、GOP 250、带 B 帧的 180 个不同时间戳检查。竖屏反拖、正拖分别超期 1、4 次，其余 7 段无超期。

另用本地 674.934 秒 1080p HEVC 原片验证，12 至 18 秒独立时间戳从 92 恢复至 180。下表为每段 120 次请求的离屏像素变化次数。短代理由完整原片生成，覆盖前 60 秒，生成耗时 3.00 秒。两组各预热 2 秒，段间沿用缓存。原片直接快滑仍有明显停顿，短代理就绪后两组最长连续重复均为 0。日志见 `Build/fpre-result.log`。

| 起点与输入 | −75 ms | +75 ms | +50 ms | −250 ms | +250 ms |
|---|---|---|---|---|---|
| 9 秒，旧原片路径 | 119 | 113 | 88 | 58 | 50 |
| 9 秒，新原片路径 | 119 | 116 | 120 | 55 | 64 |
| 9 秒，短代理 | 120 | 120 | 120 | 120 | 120 |
| 32 秒，旧原片路径 | 106 | 115 | 89 | 40 | 50 |
| 32 秒，新原片路径 | 106 | 118 | 120 | 36 | 37 |
| 32 秒，短代理 | 120 | 120 | 120 | 120 | 120 |

iPhone.17 已回读 Debug 1.0.46 (47)，未启动应用或测量真机触摸帧率。未执行全项目严格准出。

### 2026-12-30 混合导出复验（未通过）

- 复验版本为 `f54ad4d` 工作区加混合导出修订 7。iPhone 1.0.47（48）旧任务记录显示修订 6 尝试后 8 个分片全量编码约 316 秒，拼接约 424 秒，96% 校验超时。旧记录没有快速路径退出原因，未在真机复现具体分支。
- 遗留路径中，音频末尾没有覆盖整个选择区间会让 PacketMovie 拒绝，存在多组 H.264 参数时又会跳过混合拼接。新增短音轨、二次剪辑两帧、校验持续推进用例通过。原有校验停滞与取消对照通过。
- `bash scripts/verify.sh --strict` 返回 1。预览 12/12，iOS 模拟器 2/2，双端 Debug 构建通过。普通和 TSan 各 142/143，均无跳过。同一个失败用例 `testLongCheckpointJoinCopiesSamplesAndPreservesEdits` 的两个分片共 93.5 秒，得到 MP4，预期快速路径生成 MOV。时长、画面与逐帧比对通过，快速路径没有命中。Suite G 未执行。未安装，未进行真机重导或测速。
- 本地证据见 `Build/export-fix-1798620804912.log`、`Build/TestRuns/mac.2TzMP9sS/summary.json`、`Build/TestRuns/tsan.TwRf5RPy/summary.json`。

### 2026-12-30 多段 MOV 再剪辑（混合修订 8）

- 重开依据为 iPhone.17 上 1.0.49（50）的新任务，修订 7 记录 `mixedFallback=plan`，8 个分片均已生成。经授权从 AuvPlayer 的共享文档目录读取原片副本，大小、首尾及中段抽样均匹配。素材为 11988 Hz 时间基的 H.264，视频轨包含 9 个不连续的原始媒体区间，旧版只接受一个区间。保留区间为 0–46.5876288566 秒和 60.9542955233–687.7384884885 秒。
- `f54ad4d` 工作区修订 8 在 Mac 隔离测试中按上述切点调用混合导出，规划直接复制 666.004 秒。写出耗时 0.91 秒，含时间、轨道和画面对照共 4.88 秒。成品 673.371788 秒，忽略编辑列表读取压缩视频包，21503 个中有 21499 个的 SHA-256 与原片包匹配。未在手机重跑或试听，未修改源文件。另用三段不连续编辑的合成素材核对两边关键帧位置和成品画面。
- 上轮长分片失败在独立实验中表现为从组合轨道分两次插入 46 秒得到 138 秒，改为直接按各源文件的零点插入后得到 92 秒。93.5 秒回归用例的快速路径、轨道时长与逐帧比对均已通过。
- `bash scripts/verify.sh --strict` 返回 0。预览 12/12，普通及 TSan 各 144/144，iOS 模拟器 2/2，Suite G 31/31，双端 Debug 构建通过。测试日志 `Build/multi-edit-1798621983264.log` 和 `Build/multi-edit-actual.log`。预览 3 种素材 9 段轨迹每段均换帧 120 次、命中 120 次、最长重复 0，峰值 67018752 字节。
- 已安装并回读 iPhone.17 Release 1.0.50（51）和 macOS 1.0.36（37）。安装前手机无运行或排队任务，安装后回读原 MOV 与配套 JSON 仍在。未启动手机应用。

### 2026-12-30 单个保留片段回退（混合修订 9）

- 修订 8（`4ee8373`）对所有复制候选共用一个同步检查结果。任意切点验证失败，或超过 90 秒的片段找不到完整关键帧区间，都会退出整个混合计划。修订 9 批量核对各点，只让依赖异常点的候选退出复制。不能复制的片段按原时间位置编码。
- 合成 H.264 + AAC 保留 0–4、5–97、100–104 秒，中间 92 秒没有关键帧。结果为复制、编码、复制。前后各 40 个压缩视频包 SHA-256 与原片对应包一致，时长、轨道、画面校验通过。单独选择中间段时不标为混合。另测 B 帧素材的共享非同步点，仅两侧相邻候选被拒。
- `bash scripts/verify.sh --strict` 返回 0。预览 12/12，普通与 TSan 各 146/146，模拟器 2/2，Suite G 31/31，双端构建通过。日志 `Build/local-fallback-1798622881765.log`。预览 9 段轨迹各换帧和命中 120 次，最长重复 0，峰值 67018752 字节。
- 已安装并回读 iPhone.17 Release 1.0.51（52）和 macOS 1.0.37（38）。旧版 1.0.50 任务记录为混合模式，校验时达到 96%，随后从清单消失，未核实交付。安装前队列没有活动任务。未在新版真机重新导出。

### 2026-12-30 成品校验时限与系统进度

- 旧版的每次画面核对都可重新开始 90 秒计时，最多检查 24 对精确时间画面。iOS 后台进度在混合封装后缺少校验与保存阶段的更新，此前手机任务曾记录为 96% 校验中。新实现只抽检头、中、尾，附近画面差异过大时在该点精确复核。6 秒没有校验进展或总计达到 10 秒即超时。交付前保留原片身份、时长、音视频轨道覆盖和画面对照检查。
- 以与手机任务指纹一致的 9 段 MOV 副本及同一组切点在 Mac 隔离测试。上次记录的校验约 3.97 秒，本次混合导出 0.825 秒，成品校验含分割点读取 0.361 秒，三次画面检查均完成。单次观测，非真机速度。数据见 `Build/verify-fast-device-file.log`，未将素材加入项目。
- 基于 `4a17ebf` 的工作区，`bash scripts/verify.sh --strict` 返回 0，日志 `Build/verify-fast-1798623754692.log`。普通和 TSan 各 149/149，预览 12/12，iOS 模拟器 2/2，Suite G 31/31，双端构建通过。覆盖附近取帧不跨切点或空档、持续进展下的总超时、错画面拦截、暂停恢复及 96%～98% 阶段更新。
- 已安装并回读 iPhone.17 Release 1.0.52（53）和 macOS 1.0.38（39）。安装前手机无活动任务，未在真机重导或实测系统进度显示。

### 2026-12-30 多段 MOV 起播、AAC 同步与后台恢复（混合修订 10）

- 本轮范围为两份手机成品的起播和音画同步，以及同一份 9 段 MOV 再剪辑时两次切后台后的进度与成品。保留画面对照和交付前校验，未调整拖动预览。
- 原第一份在 macOS 静音 AVPlayer 中首次出画的媒体时钟为 3.134 秒。原第二份按编辑列表核对 AAC 包时间正确，但 AVAssetReader 解出的声音相对原片提前 2112 个采样（44.1 kHz 下约 47.9 毫秒）。对临时副本只补 AAC roll 分组后，首个音频窗口在原始媒体中的偏移从 5187 回到编辑列表指定的 3075 个采样。
- 用原片及对应的 9 段、10 段保留范围在 Mac 隔离导出。两个成品用 play 和 playImmediately 起播时，首帧的媒体时间均为 0，前 4 秒各读到 120 帧。每个保留范围抽查 3 个 200 毫秒音频窗口，57 个窗口中 48 个相关系数至少 0.99，相对原片同一切点的音频偏移绝对值不超过 0.1 毫秒，其余窗口不作判断。
- 再剪辑按 0–46.5876288566 秒和 60.9542955233–687.7384884885 秒保留。在混合写出进度 0.502、0.998 触发后台取消，对应任务进度约 48% 和 95%。三次执行启动切口编码的次数依次为 12、0、0。最后一次恢复到写完 1.11 秒，画面、时长和轨道校验通过。成品 673.372 秒，20191 个展示视频包中有 18892 个与源文件压缩包的 SHA-256 匹配。数据见 `Build/avsync-resume-actual.log`。未复现真机系统的后台到期通知，未在 AuvPlayer 真机试听。
- `b13d7df` 工作区执行 `bash scripts/verify.sh --strict`，日志 `Build/avsync-resume-1798627863572.log`。预览 12/12，三类素材共九段轨迹各换帧 120 次、命中 120 次、最长重复 0，峰值 67018752 字节。macOS 普通和 TSan 各 152/152，双端 Debug 构建通过。
- 严格验收未通过。iOS 27.0 模拟器启动测试宿主失败，NSPOSIXErrorDomain 3（No such process），后台导出注册和音频中断两项均未执行。证据见 `Build/TestRuns/ios.LqbihZyI/summary.json` 与同目录的 `result.xcresult`。Suite G 未执行，依第 4.1 节停止，未复跑或安装。iPhone.17 随后显示不可用。
