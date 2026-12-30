#!/usr/bin/env bash
# Called by verify.sh after project generation and the independent preview gate.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
suite="${1:?mac, tsan or ios}"
arch="$(uname -m)"
scheme=SpeedCutMacTests
destination="platform=macOS,arch=$arch"
settings=(GENERATE_INFOPLIST_FILE=YES INFOPLIST_KEY_LSBackgroundOnly=YES CODE_SIGNING_ALLOWED=NO)
case "$suite" in
  mac) dd=VerifyTests ;;
  tsan) dd=VerifyTSan; settings+=(-enableThreadSanitizer YES) ;;
  ios) dd=VerifySimulator; scheme=SpeedCutIOSTests; settings=(ONLY_ACTIVE_ARCH=YES) ;;
  *) exit 2 ;;
esac
mkdir -p Build/TestRuns
run="$(mktemp -d "$root/Build/TestRuns/$suite.XXXXXXXX")"
echo "$suite 日志 $run/test.log"
if [[ "$suite" == ios ]]; then
  bash scripts/codecs/build.sh iphonesimulator "$arch" > "$run/codecs.log" 2>&1
  # Never launch Simulator.app or reuse a personal simulator's data.
  read -r device runtime < <(xcrun simctl list devices available -j | python3 -c '
import json, sys, re
devices = json.load(sys.stdin)["devices"]
options = [(tuple(map(int, re.findall(r"\d+", key))), d["deviceTypeIdentifier"], key)
           for key, entries in devices.items() if ".iOS-" in key
           for d in entries if ".iPhone-" in d.get("deviceTypeIdentifier", "")]
if not options:
    sys.exit("缺少可用的 iPhone 模拟器运行时")
print(*max(options)[1:])')
  udid="$(xcrun simctl create "SpeedCut-Tests-$$" "$device" "$runtime")"
  trap 'xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true; xcrun simctl delete "$udid"' EXIT
  xcrun simctl boot "$udid"
  destination="platform=iOS Simulator,id=$udid"
else
  mkdir -p "$run/home/Documents" "$run/home/Library/Caches"
  export TEST_RUNNER_CFFIXED_USER_HOME="$run/home"
fi

status=0
xcodebuild -quiet -project SpeedCut.xcodeproj -scheme "$scheme" -configuration Debug \
  -destination "$destination" -derivedDataPath "$root/Build/$dd" \
  -resultBundlePath "$run/result.xcresult" -parallel-testing-enabled NO \
  "${settings[@]}" test > "$run/test.log" 2>&1 || status=$?
if [[ "$status" != 0 ]]; then
  grep -E 'error:|failed \(|Failing tests:' "$run/test.log" | tail -22 || true
  tail -8 "$run/test.log"
fi
xcrun xcresulttool get test-results summary --path "$run/result.xcresult" > "$run/summary.json"
xcrun xcresulttool get test-results tests --path "$run/result.xcresult" > "$run/tests.json"
python3 scripts/tests/check-results.py "$run" "$suite"
exit "$status"
