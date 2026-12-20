#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGE="$ROOT/app/MacAmbientJev"

python3 -B "$ROOT/scripts/test_check_doc_references.py"
python3 "$ROOT/scripts/check_doc_references.py" "$ROOT"
python3 -B "$ROOT/scripts/test_check_pins.py"
python3 -B "$ROOT/scripts/check_pins.py" "$ROOT"
python3 "$ROOT/scripts/test_japanese_numeral_exclusions.py"
python3 -B "$ROOT/scripts/check_test_time_limits.py"

if [[ "${RUN_MODEL_TESTS:-0}" == "1" ]]; then
  : "${ASR_SMOKE_AUDIO:?RUN_MODEL_TESTS=1 requires ASR_SMOKE_AUDIO to name an absolute WAV file}"
  : "${MAC_AMBIENT_JEV_TEST_APP_SUPPORT:?RUN_MODEL_TESTS=1 requires an explicit isolated MAC_AMBIENT_JEV_TEST_APP_SUPPORT root}"
  if [[ "$ASR_SMOKE_AUDIO" != /* ]]; then
    echo "ASR_SMOKE_AUDIO must be an absolute path: $ASR_SMOKE_AUDIO" >&2
    exit 1
  fi
  if [[ "$MAC_AMBIENT_JEV_TEST_APP_SUPPORT" != /* ]]; then
    echo "MAC_AMBIENT_JEV_TEST_APP_SUPPORT must be an absolute path: $MAC_AMBIENT_JEV_TEST_APP_SUPPORT" >&2
    exit 1
  fi
  if [[ ! -f "$ASR_SMOKE_AUDIO" || ! -r "$ASR_SMOKE_AUDIO" ]]; then
    echo "ASR_SMOKE_AUDIO must be a readable file: $ASR_SMOKE_AUDIO" >&2
    exit 1
  fi
  export RUN_MODEL_TESTS ASR_SMOKE_AUDIO MAC_AMBIENT_JEV_TEST_APP_SUPPORT
fi

python3 -B "$ROOT/scripts/fetch_onnxruntime.py"
swift package --package-path "$PACKAGE" resolve
swift build --package-path "$PACKAGE" --build-tests
# The ONNX tests use pinned Silero; the Mac VAD parity test uses the pinned FluidAudio model.
SILERO_TEST_MODEL="$(python3 -B "$ROOT/scripts/fetch_silero_vad.py")"
VAD_TEST_ROOT="$(python3 -B "$ROOT/scripts/fetch_mac_vad_model.py")"
EVENT_PATH="$ROOT/.build/test-events/macos-$(python3 -c 'import uuid; print(uuid.uuid4())').jsonl"
printf 'Swift test event stream: %s\n' "$EVENT_PATH"
env -u RUN_MODEL_TESTS MAC_AMBIENT_JEV_TEST_APP_SUPPORT="$VAD_TEST_ROOT" MAC_AMBIENT_JEV_SILERO_MODEL="$SILERO_TEST_MODEL" python3 -B "$ROOT/scripts/run_swift_tests.py" \
  --package-path "$PACKAGE" \
  --skip-build \
  --event-stream-output-path "$EVENT_PATH"
swift build \
  --package-path "$PACKAGE" \
  --product MacAmbientJevProcessRecording
python3 "$ROOT/scripts/verify_cli_inputs.py" \
  "$(swift build --package-path "$PACKAGE" --show-bin-path)/MacAmbientJevProcessRecording"
swift build \
  --package-path "$PACKAGE" \
  --product MacAmbientJevEvaluateSession

if [[ "${RUN_MODEL_TESTS:-0}" == "1" ]]; then
  MODEL_EVENT_PATH="$ROOT/.build/test-events/macos-asr-smoke-$(python3 -c 'import uuid; print(uuid.uuid4())').jsonl"
  printf 'Runtime ASR smoke event stream: %s\n' "$MODEL_EVENT_PATH"
  python3 -B "$ROOT/scripts/run_swift_tests.py" --package-path "$PACKAGE" --skip-build --filter ASRIntegrationTests --event-stream-output-path "$MODEL_EVENT_PATH"
fi

echo "V1 tests verification passed"
