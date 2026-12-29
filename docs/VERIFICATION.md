# SpeedCut Verification Spec v2

本文档定义轻剪（SpeedCut / ClipFlow）在修改**媒体解码、实时音频、时间轴状态机、导出拼接与磁盘缓存**时必须满足的工程红线与自动化验证门禁。

## 1. 架构红线不变量（Invariants）

| 编号 | 不变量 | 强制约束 |
|---|---|---|
| INV-1 | **跨线程指针生命周期同寿** | 任何传给后台或 C 线程的裸指针（`mapped`、`SCScrubSharedState` 等），必须由统一的 `PCMStreamContext` 强持有并在 `deinit` 中释放；后台任务必须捕获 `context` 直至 C/Swift 写入彻底返回。取消路径（`ok == false`）严禁再写入 `validSampleCount`。 |
| INV-2 | **跨线程原子配对序与独占性** | `SCAtomicLoadU64` 必须使用 `memory_order_acquire`，`SCAtomicStoreU64` 必须使用 `memory_order_release`。所有并发读写的原子状态统一置于堆分配 C 结构体 `SCScrubSharedState` 中，严禁对 Swift class 存储属性并发 `&` 取址。 |
| INV-3 | **时间轴半开区间与单调播放** | `resolve(timelineTime:)` 必须按 `[tlStart, tlEnd)` 映射（仅尾段闭区间含 `total`）。播放期间必须锁定 `activePlaybackClipIndex`，禁止因 `outputLatency` 补偿回写 `currentTime` 导致跨切点死循环；切段判定统一基于同一延迟补偿基准并带尾音兜底超时。 |
| INV-4 | **缓存完整性与源文件指纹绑定** | PCM、波形、720p 代理与预导出缓存全部绑定 `mtime_size` 指纹。创建新流式 PCM 文件前必须先移除旧 `.ready` 标记；大体积缓存一律放在 `Library/Caches` 并标记 `isExcludedFromBackup = true`，统一受 `MediaCacheManager` 1.5 GB LRU 配额管理。整个 `Documents/ClipFlow` 排除系统备份，包含原片、回收站、封面、项目索引、书签和导出任务。恢复到内部目录时继续排除，恢复到外部目录时清除轻剪的排除标记。 |
| INV-5 | **单写者与预导出取消隔离** | 任何新编辑或正式导出开始前必须先取消 `PreExportCoordinator` 在途任务；`PreExportCache.pruneStale` 跳过 `tmp_` 前缀文件，严禁误删活跃临时分片。 |
| INV-6 | **音频永不静默降级与无爆音包络** | `hasSamples(at:)` 必须校验 `isReady && engine.isRunning`。引擎恢复失败立刻降级回 `AVPlayer` 原声，且播放中途不在当前片段内硬切静音。增益变化必须经过限速斜坡（≥ 8ms）与半余弦交叉淡化（≥ 5ms）；快搓/跳搓绝不能将速度归零静音。 |
| INV-7 | **实时路径零阻塞** | CoreAudio 渲染回调零锁、零堆分配、零 ObjC。120Hz `onDisplayLinkTick` 零磁盘 I/O 与零 XPC 查询（`outputLatency` 仅通过通知缓存）。项目打开时的 `open` / `ftruncate` / `mmap` / `madvise` / JSON 读取全部在后台线程执行。 |
| INV-8 | **后台媒体任务三门控** | 后台缩略图、720p 全 I 帧代理与预导出均需遵守 `InteractionGate`、低电量模式与热状态（`thermalState >= .serious`）让路或休眠策略。 |
| INV-9 | **导出分片保真与资源加载契约** | 超过 24/32 分片的大型导出必须采用分层 `AVMutableComposition` + `AVAssetExportPresetPassthrough` 归并，禁止丢弃 MP4 Edit List（`elst`）的裸压缩包平移拼接。`AVAssetResourceLoaderDelegate` 必须用两个独立 `if` 处理 `contentInformationRequest` 与 `dataRequest`。 |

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

## 3. 验证命令

```bash
bash scripts/verify.sh
```

脚本按顺序执行：
1. 静态红线扫描（INV-1/2/6/9 关键模式检查 + 死函数/重复 include 检查）
2. `xcodegen generate` 同步工程
3. `SpeedCutMacTests` 全量单元测试
4. `SpeedCutMacTests`（开启 `-enableThreadSanitizer YES`）并发安全压测
5. `SpeedCutMac`（macOS）与 `SpeedCut`（iOS `generic/platform=iOS`）构建验证

## 4. 提交准出标准（Definition of Done）

1. `bash scripts/verify.sh` 全部阶段退出码为 0。
2. 涉及音频/解码/并发/导出/缓存的每次改动，均需补充或更新对应回归测试。
3. 替换旧通路时同步清理死代码与废弃导出符号。
4. 若复审中发现新盲区，必须同步更新本文档、`scripts/verify.sh` 与 `SpeedCutTests`。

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
