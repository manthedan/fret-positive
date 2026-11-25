#!/usr/bin/env bash
# One command that proves the repository is healthy. Exit 0 = every gate passed.
#
#   ./scripts/verify.sh --quick    after every edit (about two minutes)
#       lint -> CLI build -> strict-concurrency typechecks -> RT gate (CLI) -> --self-test -> GUI property tests
#
#   ./scripts/verify.sh            before a merge (about five minutes)
#       1 lint                       scripts/lint_repo.py, and its own rule self-test
#       2 builds                     FretPositive.app + CLI with zero warnings; strict-concurrency typecheck of both targets
#       3 real-time gate             disassembly of the render / capture callbacks in the built binaries
#       4 self-tests                 ./live_jam/live_jam --self-test
#       5 GUI property tests         evals/test_gui_properties.swift against the real mapper and view model
#       6 ear eval                   .venv/bin/python evals/eval_ear.py, 10/10
#       7 golden parity              evals/run_bench_hotpaths.sh --check-golden
#       8 offscreen render           research/hillclimb_benchmarks/SnapshotMain.swift writes real PNGs
#       9 summary table
#
# Nothing here opens a window, plays audio or reads the microphone. Test binaries are built and run in a
# temp dir under /tmp with their own empty home folder, and everything they leave behind is removed.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

MODE=full
for arg in "$@"; do
  case "$arg" in
    --quick) MODE=quick ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "verify.sh: unknown argument: $arg (use --quick or no argument)" >&2; exit 2 ;;
  esac
done

WORK="$(mktemp -d /tmp/fretpositive-verify.XXXXXX)"
GUI_TEST_BIN="fretpositive_gui_property_tests"
SNAPSHOT_BIN="fretpositive_verify_snapshot"
REPORT="evals/latest_report.json"
mkdir -p "$WORK/home" "$WORK/frames"

cleanup() {
  # Un-bundled test binaries get a preferences domain named after themselves: remove it.
  for domain in "$GUI_TEST_BIN" "$SNAPSHOT_BIN"; do
    defaults delete "$domain" >/dev/null 2>&1
    rm -f "$HOME/Library/Preferences/$domain.plist"
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

CORE=(StateMachines ChordChart StudioDrumRack LiveMusicalEar JITMPECore PolyphonicGuitarTracker LiveBandBrain AudioEngine)
GUI=(StageSignal StageTheme ChordShapes RousseauStageView FretboardGlowView StageViews ChartViews DeckViews JamStudioViewModel JamStudioView)
CORE_SRC=(); for f in "${CORE[@]}"; do CORE_SRC+=("live_jam/$f.swift"); done
GUI_SRC=(); for f in "${GUI[@]}"; do GUI_SRC+=("live_jam/gui/$f.swift"); done
FLAGS=(-I live_jam/RealtimeAudio -target "$(uname -m)-apple-macosx15.0" -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK)
CLI_FRAMEWORKS=(-framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework Accelerate)
GUI_FRAMEWORKS=(-framework SwiftUI -framework AppKit "${CLI_FRAMEWORKS[@]}" -framework UniformTypeIdentifiers)

build_app()      { ./live_jam/build_app.sh; }
build_cli()      { swiftc "${FLAGS[@]}" -O "${CLI_FRAMEWORKS[@]}" "${CORE_SRC[@]}" live_jam/SelfTests.swift live_jam/main.swift -o live_jam/live_jam; }
typecheck_app()  { swiftc -strict-concurrency=complete -typecheck "${FLAGS[@]}" -parse-as-library "${CORE_SRC[@]}" "${GUI_SRC[@]}" live_jam/gui/LiveJamApp.swift; }
typecheck_cli()  { swiftc -strict-concurrency=complete -typecheck "${FLAGS[@]}" "${CORE_SRC[@]}" live_jam/SelfTests.swift live_jam/main.swift; }
build_gui_test() { swiftc "${FLAGS[@]}" -O -parse-as-library "${GUI_FRAMEWORKS[@]}" "${CORE_SRC[@]}" "${GUI_SRC[@]}" evals/test_gui_properties.swift -o "$WORK/$GUI_TEST_BIN"; }
build_snapshot() { swiftc "${FLAGS[@]}" -O -parse-as-library "${GUI_FRAMEWORKS[@]}" "${CORE_SRC[@]}" "${GUI_SRC[@]}" research/hillclimb_benchmarks/SnapshotMain.swift -o "$WORK/$SNAPSHOT_BIN"; }

NAMES=(); RESULTS=(); TIMES=(); NOTES=(); FAILED=0

record() {   # name result seconds note
  NAMES+=("$1"); RESULTS+=("$2"); TIMES+=("$3"); NOTES+=("$4")
  printf '%-4s %-38s %4ss  %s\n' "$2" "$1" "$3" "$4"
  [ "$2" = PASS ] || FAILED=1
}

show_log() { echo "---- last lines of $1 ----"; tail -n "${2:-40}" "$WORK/$1.log" | cut -c1-400; echo "----"; }

# Compiles are independent, so they all start at once and each stage collects its own.
start() {    # job command...
  local job="$1"; shift
  ( t=$SECONDS; "$@" >"$WORK/$job.log" 2>&1; echo $? >"$WORK/$job.rc"; echo $((SECONDS - t)) >"$WORK/$job.sec" ) &
  echo $! >"$WORK/$job.pid"
}

# A compile passes only with exit 0 and not one warning.
finish_compile() {   # job stage-name
  wait "$(cat "$WORK/$1.pid")" 2>/dev/null
  local rc warnings secs
  rc="$(cat "$WORK/$1.rc" 2>/dev/null || echo 1)"
  secs="$(cat "$WORK/$1.sec" 2>/dev/null || echo 0)"
  warnings="$(grep -c 'warning:' "$WORK/$1.log")"
  if [ "$rc" = 0 ] && [ "$warnings" = 0 ]; then
    record "$2" PASS "$secs" "0 warnings, 0 errors"
    return 0
  fi
  record "$2" FAIL "$secs" "exit $rc, $warnings warning(s)"
  grep -E -A6 'warning:|error:' "$WORK/$1.log" | head -60 | cut -c1-400
  return 1
}

# A check passes on exit 0; its last matching line is the evidence in the table.
run_check() {   # stage-name job evidence-pattern command...
  local name="$1" job="$2" pattern="$3"; shift 3
  local t=$SECONDS rc evidence
  "$@" >"$WORK/$job.log" 2>&1; rc=$?
  evidence="$(grep -E "$pattern" "$WORK/$job.log" | tail -n 1 | sed 's/^ *//' | cut -c1-128)"
  if [ "$rc" = 0 ] && [ -n "$evidence" ]; then
    record "$name" PASS $((SECONDS - t)) "$evidence"
    return 0
  fi
  record "$name" FAIL $((SECONDS - t)) "exit $rc${evidence:+: $evidence}"
  show_log "$job"
  return 1
}

skip() { record "$1" SKIP 0 "not run: $2 failed"; }

# 10/10, and the tracked report stays byte-identical when only hop timings moved.
ear_eval() {
  [ -x .venv/bin/python ] || { echo "missing .venv/bin/python: python3 -m venv .venv && .venv/bin/pip install numpy soundfile"; return 1; }
  [ -f "$REPORT" ] && cp "$REPORT" "$WORK/report.before.json"
  .venv/bin/python evals/eval_ear.py || return 1
  python3 - "$REPORT" "$WORK/report.before.json" <<'PY'
import json, os, shutil, sys
new_path, old_path = sys.argv[1], sys.argv[2]
def behaviour(path):
    report = json.load(open(path))
    for result in report.get("results", []):
        for key in ("mean_hop_ms", "p99_hop_ms"):
            result.get("metrics", {}).pop(key, None)
    return report
new = json.load(open(new_path))
if new.get("passed") != new.get("total") or new.get("total") != 10:
    sys.exit(f"ear eval: {new.get('passed')}/{new.get('total')} (need 10/10)")
if not os.path.exists(old_path):
    print("ear eval report: created")
elif behaviour(new_path) == behaviour(old_path):
    shutil.copyfile(old_path, new_path)
    print("ear eval report: behaviour identical, tracked file restored (only hop timings moved)")
else:
    print("ear eval report: BEHAVIOUR CHANGED, evals/latest_report.json updated: review the diff")
PY
}

gui_properties() { CFFIXED_USER_HOME="$WORK/home" "$WORK/$GUI_TEST_BIN"; }

# The offscreen renderer must hand back real, non-trivial PNGs of the real views.
snapshot_smoke() {
  CFFIXED_USER_HOME="$WORK/home" "$WORK/$SNAPSHOT_BIN" "$WORK/frames" || return 1
  local count=0 f
  for f in "$WORK/frames"/*.png; do
    [ -f "$f" ] || continue
    [ "$(head -c 8 "$f" | xxd -p)" = "89504e470d0a1a0a" ] || { echo "not a PNG: $f"; return 1; }
    [ "$(stat -f %z "$f")" -gt 20000 ] || { echo "blank or truncated PNG: $f"; return 1; }
    count=$((count + 1))
  done
  [ "$count" -gt 0 ] || { echo "the renderer wrote no PNG"; return 1; }
  echo "offscreen render: $count non-empty PNGs of the real SwiftUI views"
}

echo "verify.sh ($MODE) in $ROOT"
STARTED=$SECONDS

start cli build_cli
start typecheck_app typecheck_app
start typecheck_cli typecheck_cli
start gui_test build_gui_test
if [ "$MODE" = full ]; then
  start app build_app
  start snapshot build_snapshot
fi

run_check "1 lint: source + docs" lint 'lint_repo.py: OK' python3 scripts/lint_repo.py
run_check "1 lint: every rule fires" lint_selftest 'rule checks passed' python3 scripts/lint_repo.py --self-test

APP_OK=1; CLI_OK=1
if [ "$MODE" = full ]; then finish_compile app "2 build: FretPositive.app" || APP_OK=0; fi
finish_compile cli "2 build: CLI (live_jam)" || CLI_OK=0
finish_compile typecheck_app "2 strict concurrency: app target"
finish_compile typecheck_cli "2 strict concurrency: CLI target"
wait   # let the remaining test builds finish, so nothing competes with the timed stages below

if [ "$MODE" = full ]; then
  if [ "$APP_OK" = 1 ]; then
    run_check "3 real-time gate: app binary" rt_app 'RT disassembly gate: OK' \
      python3 scripts/lint_repo.py --check-rt-binary FretPositive.app/Contents/MacOS/FretPositive
  else
    skip "3 real-time gate: app binary" "the app build"
  fi
fi
if [ "$CLI_OK" = 1 ]; then
  run_check "3 real-time gate: CLI binary" rt_cli 'RT disassembly gate: OK' python3 scripts/lint_repo.py --check-rt-binary live_jam/live_jam
  run_check "4 self-tests" selftest 'Self-test result: ALL [0-9]+ PASSED' ./live_jam/live_jam --self-test
else
  skip "3 real-time gate: CLI binary" "the CLI build"
  skip "4 self-tests" "the CLI build"
fi

if finish_compile gui_test "5 GUI property tests: build"; then
  run_check "5 GUI property tests: run" gui_run 'GUI property tests: ALL PASSED' gui_properties
else
  skip "5 GUI property tests: run" "its build"
fi

if [ "$MODE" = full ]; then
  if [ "$CLI_OK" = 1 ]; then
    run_check "6 ear eval" ear '^ear eval report: behaviour identical|^ear eval report: created|^ear eval report: BEHAVIOUR' ear_eval
    grep -E 'Eval Scorecard' "$WORK/ear.log" | sed 's/^/     /'
  else
    skip "6 ear eval" "the CLI build"
  fi
  run_check "7 hot-path golden parity" golden 'ALL PARITY CHECKS PASSED' evals/run_bench_hotpaths.sh --check-golden
  if finish_compile snapshot "8 offscreen render: build"; then
    run_check "8 offscreen render: run" snapshot_run '^offscreen render: [0-9]+ non-empty PNGs' snapshot_smoke
  else
    skip "8 offscreen render: run" "its build"
  fi
fi
wait

echo
echo "================================ verify.sh ($MODE) summary ================================"
printf '%-6s %-38s %6s  %s\n' RESULT STAGE TIME EVIDENCE
for i in "${!NAMES[@]}"; do
  printf '%-6s %-38s %5ss  %s\n' "${RESULTS[$i]}" "${NAMES[$i]}" "${TIMES[$i]}" "${NOTES[$i]}"
done
echo "==========================================================================================="
if [ "$FAILED" = 0 ]; then
  echo "verify.sh ($MODE): ALL ${#NAMES[@]} GATES PASSED in $((SECONDS - STARTED))s"
  exit 0
fi
echo "verify.sh ($MODE): FAILED in $((SECONDS - STARTED))s. Fix the first FAIL above; later stages may depend on it."
exit 1
