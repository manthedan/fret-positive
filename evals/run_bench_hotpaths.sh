#!/bin/bash
# Builds and runs the hot-path microbenchmark + parity harness (evals/bench_hotpaths.swift).
#
#   evals/run_bench_hotpaths.sh --dump-golden          # baseline: write goldens to .hillclimb_artifacts/
#   evals/run_bench_hotpaths.sh --check-golden         # after a change: parity vs. goldens (exit 1 on failure)
#   evals/run_bench_hotpaths.sh --only=jit,drums       # sections: jit,tracker,drums,ear,ui
#   evals/run_bench_hotpaths.sh --only=ui --dump-frames=DIR   # also write the parity frames as PNGs
#
# Two binaries are built against the app's own sources with the app's own flags (-O, see live_jam/build_app.sh):
#   bench_hotpaths        everything build_app.sh compiles except LiveJamApp.swift (timed, no instrumentation)
#   bench_hotpaths_prof   JITMPECore + the harness with -DJITMPE_PROFILE (per-stage breakdown only)
#
# JITMPE_SRC overrides the JITMPECore source for the profiled build only (used once, to take the pre-edit
# stage breakdown from an instrumented scratch copy without touching product code).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${BENCH_BUILD_DIR:-.hillclimb_artifacts/build}"
mkdir -p "$OUT"
CORE=(live_jam/StateMachines.swift live_jam/ChordChart.swift live_jam/StudioDrumRack.swift live_jam/LiveMusicalEar.swift
      live_jam/JITMPECore.swift live_jam/PolyphonicGuitarTracker.swift live_jam/LiveBandBrain.swift live_jam/AudioEngine.swift)
GUI=(live_jam/gui/StageSignal.swift live_jam/gui/StageTheme.swift live_jam/gui/ChordShapes.swift live_jam/gui/RousseauStageView.swift
     live_jam/gui/FretboardGlowView.swift live_jam/gui/StageViews.swift live_jam/gui/ChartViews.swift live_jam/gui/DeckViews.swift
     live_jam/gui/JamStudioViewModel.swift live_jam/gui/JamStudioView.swift)

swiftc -I live_jam/RealtimeAudio -O -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK -parse-as-library \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework CoreAudio -framework AudioToolbox \
  -framework Accelerate -framework UniformTypeIdentifiers \
  "${CORE[@]}" "${GUI[@]}" evals/bench_hotpaths.swift -o "$OUT/bench_hotpaths"

swiftc -O -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK -parse-as-library -DJITMPE_PROFILE \
  -framework AVFoundation -framework Accelerate \
  "${JITMPE_SRC:-live_jam/JITMPECore.swift}" evals/bench_hotpaths.swift -o "$OUT/bench_hotpaths_prof"

status=0
"$OUT/bench_hotpaths" "$@" || status=$?
case " $* " in
  *" --only="*) [[ "$*" == *jit* ]] && "$OUT/bench_hotpaths_prof" ;;
  *) "$OUT/bench_hotpaths_prof" ;;
esac
exit $status
