set -u
mkdir -p hang
python3 -B scripts/fetch_onnxruntime.py
export MAC_AMBIENT_JEV_SILERO_MODEL="$(python3 -B scripts/fetch_silero_vad.py)"
swift build --build-tests --package-path app/MacAmbientJev 2>&1 | tail -3
if grep -q quitInterruptionIsNotReportedAsHeat app/MacAmbientJev/Tests/MacAmbientJevAppTests/QuitFlowTests.swift; then
  for run in $(seq 15); do
    swift test --skip-build --package-path app/MacAmbientJev --filter 'quitInterruptionIsNotReportedAsHeat|heatHoldIsReportedAsHeat' 2>&1 | tail -1
  done
fi
for run in 1 2 3 4 5; do
  swift test --skip-build --package-path app/MacAmbientJev > hang/run$run.log 2>&1 &
  test_pid=$!
  for tick in $(seq 60); do
    sleep 10
    kill -0 $test_pid 2>/dev/null || break
  done
  if kill -0 $test_pid 2>/dev/null; then
    echo "run $run stopped making progress"
    for pid in $(pgrep -f 'swiftpm-testing|swiftpm-xctest|MacAmbientJevPackageTests'); do sample $pid 5 -file hang/sample$run-$pid.txt >/dev/null 2>&1; ps -o pid,pcpu,command -p $pid; done
    pkill -f swiftpm-testing; pkill -f swift-test; sleep 3
  else
    grep -E 'Test run with|✘' hang/run$run.log | tail -4
  fi
done
