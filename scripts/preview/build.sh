#!/usr/bin/env bash
# iOS 拖动预览必须在独立、优化、无前台窗口的宿主中验证。
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
if command -v go >/dev/null; then go clean -cache; fi
bash scripts/codecs/build.sh macosx "$(uname -m)"
work="$root/Build/PreviewGate"
mkdir -p "$work"
run="$(mktemp -d "$work/run.XXXXXXXX")"
mkdir -p "$run/home/Documents" "$run/home/Library/Caches"
export TEST_RUNNER_CFFIXED_USER_HOME="$run/home"
tests=(
  DecoderAndLoaderTests/testMobileScrub120
  DecoderAndLoaderTests/testHEVCScrubRetainsBFrames
  DecoderAndLoaderTests/testLongSwipeAudit
  DecoderAndLoaderTests/testMobileScrubReusesDisplayedFrames
  DecoderAndLoaderTests/testMobileScrubPreservesFineLinesAndColor
  DecoderAndLoaderTests/testMobileScrubKeepsUpdatingWhileWaveformIsPending
  DecoderAndLoaderTests/testMobileScrubPreparesBidirectionalFramesAndRejectsLateReads
  DecoderAndLoaderTests/testMobileScrubStillDecodesWhenIdlePreloadingIsDisabled
  DecoderAndLoaderTests/testMobileColdReleaseShowsLandingUntilPlayerIsReady
  DecoderAndLoaderTests/testPortraitHEVCPreviewResumesAfterInterruptionWithinBudget
  ReviewRegressionTests/testReturningToEvictedPageRefillsCache
  ReviewRegressionTests/testHEVCPreviewKeepsDetail
)
selectors=()
for test in "${tests[@]}"; do selectors+=("-only-testing:SpeedCutMacTests/$test"); done
echo "检查拖动预览，日志 $run/test.log"
result=0
xcodebuild -project SpeedCut.xcodeproj -scheme SpeedCutMacTests \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$work/DerivedData" \
  -resultBundlePath "$run/tests.xcresult" -parallel-testing-enabled NO \
  GENERATE_INFOPLIST_FILE=YES INFOPLIST_KEY_LSBackgroundOnly=YES CODE_SIGNING_ALLOWED=NO \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SPEEDCUT_REVIEW SPEEDCUT_PREVIEW_GATE' \
  SWIFT_OPTIMIZATION_LEVEL=-O "${selectors[@]}" test > "$run/test.log" 2>&1 || result=$?
grep -E '^STRESS |^SCRUB120 |^Cache before return|: error:|^Test Case .* failed|^\*\* TEST' "$run/test.log" | head -35 || true
if [[ "$result" -ne 0 ]]; then tail -12 "$run/test.log"; exit "$result"; fi
xcrun xcresulttool get test-results summary --path "$run/tests.xcresult" > "$run/summary.json"
python3 - "$run" "${#tests[@]}" <<'PY'
import json, pathlib, sys
run = pathlib.Path(sys.argv[1])
summary = json.loads((run / 'summary.json').read_text())
if summary['passedTests'] != int(sys.argv[2]) or any(summary.get(k) for k in ('skippedTests','failedTests','expectedFailures')):
    sys.exit('预览测试未全部通过')
rows = [line.split() for line in (run / 'test.log').read_text().splitlines() if line.startswith('SCRUB120 ')]
expected = {(f + '.mp4', phase) for f in ('normal', 'portrait', 'hevc') for phase in ('back', 'forward', 'hot')}
if len(rows) != 9 or {(row[1], row[2]) for row in rows} != expected:
    sys.exit('缺少完整的三组素材、三段轨迹实测记录')
print(f"预览检查通过，共 {summary['passedTests']} 项")
PY
