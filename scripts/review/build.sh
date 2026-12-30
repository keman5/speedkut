#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
if [[ "${1:-}" == --ui ]]; then bash scripts/review/check-ui.sh; fi
arch="$(uname -m)"
if command -v go >/dev/null; then go clean -cache; fi
bash scripts/codecs/build.sh macosx "$arch"
xcodegen generate --spec project.yml

work="$root/Build/VerifyReview"
if [[ -d "$work" ]]; then
  mv "$work" "$(mktemp -d "$root/Build/ReviewHistory.XXXXXXXX")/VerifyReview"
fi
mkdir -p "$work/TestUser/Documents" "$work/TestUser/Library/Caches"
export TEST_RUNNER_CFFIXED_USER_HOME="$work/TestUser"

# Keep the individual XCTest failures and timing samples even on a failed run.
result="$work/Review.xcresult"
status=0
selectors=(-only-testing:SpeedCutMacTests/ReviewRegressionTests)
minimum=25
if [[ "${1:-}" == --safety ]]; then
  selectors=()
  for test in ExternalSidecarSurvivesCopyExport RenamePreservesExternalSidecars RenameMovesOwnedSidecar \
      ReplacementBeforeEnqueueCannotOverwriteNewSource ReplacementAfterEnqueueIsRejected \
      SameMetadataReplacementInvalidatesEditsAndMedia LegacyMigrationWhenOtherFolderScannedFirst \
      RestoreSurvivesProjectIndexWriteFailure BatchChangesPublishOnce BatchLatency \
      ClampedTrimDoesNotChangeHistory ManifestFailureIsDistinctFromSourceFailure; do
    selectors+=("-only-testing:SpeedCutMacTests/ReviewRegressionTests/test$test")
  done
  for test in CacheFingerprintInvalidationAndStaleReadyRejection MediaCacheManagerEvictsAudioGroupAtomicallyAndKeepsRecentTemp \
      MediaCacheManagerDoesNotOrphanFreshPCMWithOldReadyMarker BackgroundTrashMoveAndRestorePreserveBytes \
      RestoringModifiedBackupKeepsEditsAfterScan TrashSplitPointsStayInTheirOriginalFolder \
      SameNameAndIdenticalBytesKeepIndependentEditsAfterMigration BatchVideoReferencesPersistAndDeduplicate \
      ExportClosesEditorOnceAndQueueFinishesAfterTeardown RejectedExportLeavesEditorOpen \
      DirectPassthroughMultiClipExportAndValidation NineClipDirectExportPreservesOriginalInTrash; do
    selectors+=("-only-testing:SpeedCutMacTests/ExportAndCacheTests/test$test")
  done
  minimum=$((${#selectors[@]} + 14))
  selectors+=(-only-testing:SpeedCutMacTests/TimelineAndPlaybackTests)
elif [[ "${1:-}" == --timing ]]; then
  selectors=(-only-testing:SpeedCutMacTests/ExportTimingTests
             -only-testing:SpeedCutMacTests/ReviewRegressionTests/testAdjacentFractionalFramesKeepOriginalDuration)
  for test in HeadTrimKeepsExactLastTick PacketMovieAdjacentAndSubPacketCutsAtFractionalRate \
      PacketMoviePreservesCutsAndAudioEdits MixedAudioTailAndAdjacentCuts MixedEdgeAllowsOnlyTimebaseRounding \
      StitchDoesNotAccumulatePaddedAudio HierarchicalStitch35ChunksPreservesDurationAndMonotonicPTS \
      PreExportCacheRejectsReplacedMedia PreExportPruneStalePreservesActiveTempFiles \
      DirectPassthroughMultiClipExportAndValidation ExportSingleChunkAndStitchPreservePassthroughAndExtension \
      InterruptedFastExportResumesWithoutEncodingWholeMovie ShortMixedFallbackCopiesIndependentlyAlignedChunk; do
    selectors+=("-only-testing:SpeedCutMacTests/ExportAndCacheTests/test$test")
  done
  for test in BadPassthroughCannotBeDeliveredAsCopy RejectedFinalMovieKeepsValidReencodedCheckpoint \
      RejectedLinkedCheckpointIsInvalidated RejectedCopiedCheckpointIsInvalidated CachedVerificationTimeoutReleasesStuckRender; do
    selectors+=("-only-testing:SpeedCutMacTests/ReviewRegressionTests/test$test")
  done
  for test in MPEGTSNonZeroStartTimeAndNegativePTSAudio DecodedExportKeepsPQAndHLGInMain10 \
      RotatedVideoMetadataAndDecodedExportPreservesOrientation ChangingTransportAudioLayoutAndRate; do
    selectors+=("-only-testing:SpeedCutMacTests/DecoderAndLoaderTests/test$test")
  done
  selectors+=(-only-testing:SpeedCutMacTests/ExportAndCacheTests/testStalledVerificationReleasesWorkerBeforeLateCallback)
  minimum=$((${#selectors[@]} + 10))
elif [[ "${1:-}" == --audio ]]; then
  selectors=(-only-testing:SpeedCutMacTests/ScrubAudioEngineTests
             -only-testing:SpeedCutMacTests/TimelineAndPlaybackTests
             -only-testing:SpeedCutMacTests/ExportAndCacheTests/testCacheFingerprintInvalidationAndStaleReadyRejection
             -only-testing:SpeedCutMacTests/ExportAndCacheTests/testNineClipDirectExportPreservesOriginalInTrash)
  for test in AudioStartsAtPresentationTimeAfterLongGap NativeDelayedAudioAndStreamingTail \
      EngineRecoversAfterInterruptedStart SilentProxyRestoresOriginalAfterEngineStop ReplayWaitsForSeekBeforeAdvancing; do
    selectors+=("-only-testing:SpeedCutMacTests/ReviewRegressionTests/test$test")
  done
  for test in UncachedScrubReadsRequestedPositionAndFadesEdges StreamDecodedPCMHandlesCancelWithoutWritingValidCount \
      DecodedAudioAssetIsPlayableViaResourceLoader MPEGTSNonZeroStartTimeAndNegativePTSAudio \
      ChangingTransportAudioLayoutAndRate MappedPCMReplacementAndCappedExtraction; do
    selectors+=("-only-testing:SpeedCutMacTests/DecoderAndLoaderTests/test$test")
  done
  minimum=33
elif [[ "${1:-}" == --audio-gap ]]; then
  selectors=(-only-testing:SpeedCutMacTests/ReviewRegressionTests/testAudioStartsAtPresentationTimeAfterLongGap
             -only-testing:SpeedCutMacTests/ReviewRegressionTests/testNativeDelayedAudioAndStreamingTail
             -only-testing:SpeedCutMacTests/DecoderAndLoaderTests/testStreamDecodedPCMHandlesCancelWithoutWritingValidCount
             -only-testing:SpeedCutMacTests/DecoderAndLoaderTests/testMPEGTSNonZeroStartTimeAndNegativePTSAudio
             -only-testing:SpeedCutMacTests/DecoderAndLoaderTests/testChangingTransportAudioLayoutAndRate
             -only-testing:SpeedCutMacTests/DecoderAndLoaderTests/testMappedPCMReplacementAndCappedExtraction)
  minimum=6
elif [[ "${1:-}" == --ui ]]; then
  selectors=(-only-testing:SpeedCutMacTests/TimelineAndPlaybackTests)
  for test in OverviewReusesWaveformFor120PlayheadSteps CoverReusesPixelsAndRejectsStaleContent \
      PlayheadIgnoresNonFiniteTime BatchChangesPublishOnce BatchLatency SameMetadataReplacementInvalidatesEditsAndMedia; do
    selectors+=("-only-testing:SpeedCutMacTests/ReviewRegressionTests/test$test")
  done
  for test in FitAndDeleteRenderAndExportOnlyRetainedSpans TimelineTracksNativeAudioAtDifferentZoomLevelsAndAfterTrim \
      TenMinuteAudioPreservesIsolatedBurstsWithoutInterpolation; do
    selectors+=("-only-testing:SpeedCutMacTests/DecoderAndLoaderTests/test$test")
  done
  for test in PreExportPruneStalePreservesActiveTempFiles PreExportQuotaProtectsActiveWritesAndEvictsReceiptWithMedia \
      MediaCacheManagerEvictsAudioGroupAtomicallyAndKeepsRecentTemp BatchVideoReferencesPersistAndDeduplicate \
      BatchReferencesAndFolderShareOneList NineClipDirectExportPreservesOriginalInTrash; do
    selectors+=("-only-testing:SpeedCutMacTests/ExportAndCacheTests/test$test")
  done
  minimum=29
fi
xcodebuild -project SpeedCut.xcodeproj -scheme SpeedCutMacTests \
  -destination "platform=macOS,arch=$arch" -derivedDataPath "$work/DerivedData" \
  -resultBundlePath "$result" -parallel-testing-enabled NO "${selectors[@]}" \
  GENERATE_INFOPLIST_FILE=YES INFOPLIST_KEY_LSBackgroundOnly=YES CODE_SIGNING_ALLOWED=NO \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) SPEEDCUT_REVIEW' \
  SWIFT_OPTIMIZATION_LEVEL=-O test > "$work/review.log" 2>&1 || status=$?
echo "详细日志 $work/review.log"
grep -E 'error: -\[|: error:|^Overview steps=|^invertAllMarks clips=|^Cache before return|Test Case .* (passed|failed) ' "$work/review.log" || true
if [[ ! -d "$result" ]]; then
  tail -n 20 "$work/review.log"
  exit 1
fi
xcrun xcresulttool get test-results summary --path "$result" > "$work/summary.json"
python3 - "$work/summary.json" "$minimum" <<'PY'
import json
import pathlib
import sys

summary = json.loads(pathlib.Path(sys.argv[1]).read_text())
passed = summary["passedTests"]
failed = summary["failedTests"]
skipped = summary["skippedTests"]
print(f"严格验收通过 {passed} 项，失败 {failed} 项，跳过 {skipped} 项")
if passed < int(sys.argv[2]) or failed or skipped or summary.get("expectedFailures", 0):
    sys.exit(1)
PY
exit "$status"
