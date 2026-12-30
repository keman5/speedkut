#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--strict" ) ]]; then
  echo "用法: bash scripts/verify.sh [--strict]" >&2
  exit 2
fi

echo "=== [1/5] 静态红线扫描 ==="
# Suite F compares the editor's cut decisions against independently probed packet timestamps.
for tool in ffmpeg ffprobe; do
  if [[ ! -x "/opt/homebrew/bin/$tool" && ! -x "/usr/local/bin/$tool" ]]; then
    echo "FAIL: Suite F 需要 $tool" >&2
    exit 1
  fi
done
# 1. 禁止重复 include <stdatomic.h>
if [[ "$(grep -c '#include <stdatomic.h>' SpeedCut/Services/MediaDecoder.c)" -gt 1 ]]; then
  echo "FAIL: MediaDecoder.c contains duplicate #include <stdatomic.h>" >&2
  exit 1
fi

# 2. INV-2: 禁止 SCAtomicLoadU64/SCAtomicStoreU64 使用 memory_order_relaxed
if grep -n 'memory_order_relaxed' SpeedCut/Services/MediaDecoder.c; then
  echo "FAIL: INV-2 violation - memory_order_relaxed found in MediaDecoder.c" >&2
  exit 1
fi

# 3. INV-9: 禁止 AVAssetResourceLoaderDelegate 使用 else if let data = request.dataRequest
if grep -rn 'else if let data = request\.dataRequest' SpeedCut/Services/; then
  echo "FAIL: INV-9 violation - mutually exclusive contentInformationRequest/dataRequest handling" >&2
  exit 1
fi

# 4. 禁止废弃死符号重新出现
if grep -rnE 'SCExtractPCMToFile|prepareAudioPCMAndWaveform|WaveformCancelFlag|stitchChunksSequentialRemux|RemuxSession' SpeedCut/; then
  echo "FAIL: Dead/banned symbol reintroduced" >&2
  exit 1
fi

# 5. INV-4: 禁止将 cacheDir 设回 Documents 目录
if grep -rnE 'cacheDir[[:space:]]*=[[:space:]]*rootDir\.appendingPathComponent\("Cache"' SpeedCut/; then
  echo "FAIL: INV-4 violation - cacheDir must live under Library/Caches, not Documents" >&2
  exit 1
fi

# 6. INV-7: 禁止在主循环或 render 中每帧读 AVAudioSession outputLatency（仅限 refreshCachedLatency）
latency_hits="$(grep -rc 'AVAudioSession\.sharedInstance()\.outputLatency' SpeedCut/ | awk -F: '{n += $NF} END {print n+0}' || true)"
if [[ "$latency_hits" -gt 1 ]]; then
  echo "FAIL: INV-7 violation - AVAudioSession.sharedInstance().outputLatency accessed in multiple places ($latency_hits)" >&2
  exit 1
fi

# 7. INV-9: 禁止在 ExportManager/MediaEngine 丢失 edit list 的裸重封装路径；确保分层归并存在
if ! grep -q 'stitchBatchWithComposition' SpeedCut/Services/MediaEngine.swift; then
  echo "FAIL: INV-9 violation - missing hierarchical stitchBatchWithComposition" >&2
  exit 1
fi

# 8. INV-2: 确保不再从 Swift 裸传 Swift class 属性地址给 SCAtomic（仅允许堆分配的 shared.pointee）
if grep -rnE 'SCAtomic(Load|Store)U64\(&state\.' SpeedCut/Services/ScrubAudioEngine.swift | grep -v 'state\.shared\.pointee\.'; then
  echo "FAIL: INV-2 violation - direct Swift class field address passed to SCAtomic" >&2
  exit 1
fi

# 9. Round 1 新增：禁止在 RootTabView/ProjectListView 顶层订阅 ExportManager.shared（防止后台导出进度拖累前台重绘）
if awk '/struct RootTabView/,/struct ProjectListView/' SpeedCut/Views/ProjectListView.swift | grep -q '@ObservedObject.*ExportManager\.shared'; then
  echo "FAIL: Performance invariant - RootTabView must not observe ExportManager.shared" >&2
  exit 1
fi
if awk '/struct ProjectListView/,/MARK: - 顶部标题栏/' SpeedCut/Views/ProjectListView.swift | grep -q '@ObservedObject.*ExportManager\.shared'; then
  echo "FAIL: Performance invariant - ProjectListView must not observe ExportManager.shared" >&2
  exit 1
fi

# 编辑器只能在手势拖动时水平移出，点击返回和导出关闭不能附加右滑转场。
if awk '/EditorRootView\(project:/,/\.zIndex\(10\)/' SpeedCut/Views/ProjectListView.swift | grep -Fq '.transition(.move(edge: .trailing))'; then
  echo "FAIL: 编辑器退出不能使用向右移出的转场" >&2
  exit 1
fi

bash scripts/review/check-ui.sh
echo "PASS: 静态红线扫描通过"

echo "=== [2/5] 生成 Xcode 工程 ==="
xcodegen generate --spec project.yml
# Both apps must use the same settings store, even though their bundle IDs differ.
for entitlements in SpeedCut/SpeedCut.entitlements SpeedCut/macOS/SpeedCutMac.entitlements; do
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.ubiquity-kvstore-identifier' "$entitlements")" != '$(TeamIdentifierPrefix)com.speedcut.clipflow' ]]; then
    echo "FAIL: iCloud settings store mismatch in $entitlements" >&2
    exit 1
  fi
done

bash scripts/preview/build.sh

echo "=== [3/5] 后台运行 SpeedCutMacTests（含短语音与完整波形、变声道、HDR、跨目录记录、损坏索引、关键帧与校验回退、项目和回收站备份排除、外部视频保护、iCloud 设置同步、搓轨音调、未缓存试听、长 GOP 反滑预览、松手定位、音画同步、iOS 波形、低电量实时解码、跨页正反拖动像素对比、冷启动松手落帧） ==="
test_host_settings=(GENERATE_INFOPLIST_FILE=YES INFOPLIST_KEY_LSBackgroundOnly=YES)
echo "Suite F：验证 B 帧提前回退、视频时间基与逐帧导出结果"
isolate_test_home() {
  local home
  home="$(mktemp -d "$ROOT/Build/TestHome.XXXXXXXX")"
  mkdir -p "$home/Documents" "$home/Library/Caches"
  export TEST_RUNNER_CFFIXED_USER_HOME="$home"
}
isolate_test_home
TEST_DD="$ROOT/Build/VerifyTests"
xcodebuild -quiet -project SpeedCut.xcodeproj \
  -scheme SpeedCutMacTests \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$TEST_DD" \
  "${test_host_settings[@]}" \
  CODE_SIGNING_ALLOWED=NO \
  test

echo "=== [4/5] 运行 SpeedCutMacTests (Thread Sanitizer) ==="
isolate_test_home
TSAN_DD="$ROOT/Build/VerifyTSan"
xcodebuild -quiet -project SpeedCut.xcodeproj \
  -scheme SpeedCutMacTests \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$TSAN_DD" \
  "${test_host_settings[@]}" \
  -enableThreadSanitizer YES \
  CODE_SIGNING_ALLOWED=NO \
  test

echo "=== [5/5] 验证 macOS 与 iOS 目标构建 ==="
MAC_DD="$ROOT/Build/VerifyMac"
xcodebuild -quiet -project SpeedCut.xcodeproj \
  -scheme SpeedCutMac \
  -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$MAC_DD" \
  CODE_SIGNING_ALLOWED=NO \
  build

IOS_DD="$ROOT/Build/VerifyiOS"
xcodebuild -quiet -project SpeedCut.xcodeproj \
  -scheme SpeedCut \
  -configuration Debug \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$IOS_DD" \
  CODE_SIGNING_ALLOWED=NO \
  build

if [[ "${1:-}" == "--strict" ]]; then
  echo "=== 严格验收：文件交付、恢复、时间基、缓存和批量操作 ==="
  bash scripts/review/build.sh
  echo "基础检查与严格验收均通过"
else
  echo "基础检查通过。提交验收请运行 bash scripts/verify.sh --strict"
fi
