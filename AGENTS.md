# AGENTS.md

Fret Positive is a macOS app that listens to one acoustic guitar and plays a live band around it.
Everything checkable is a script. This file holds only what a script cannot judge.

## Run these, do not re-derive them

| When | Command |
| --- | --- |
| After every edit | `./scripts/verify.sh --quick` (lint, CLI build, strict concurrency, self-tests, GUI property tests) |
| Before a merge | `./scripts/verify.sh` (adds the app build, RT-callback disassembly, ear eval, golden parity, offscreen render) |
| Lint only | `./scripts/lint_repo.py` (each violation prints WHY and HOW to fix it) |
| Before a release | `./scripts/package_release.sh`, then `./scripts/lint_repo.py --check-release-bundle FretPositive.app` |

A red gate is the task. Fix the cause; never weaken the gate, add an escape-hatch comment, or skip a stage.
If a rule is wrong, change `scripts/lint_repo.py` in the same change and say why.

## Read before you touch

- `docs/FEATURE_MAP.md`: every view, lens, control, shortcut, popover and hardware route state.
- `docs/STATE_CHARTS.md`: every state machine. The lint keeps it in sync with the enums.
- `LICENSING_AND_ASSETS.md`: what may ship. `scripts/package_release.sh` enforces it.

## Judgment calls

**Never look at the screen.** Never run `open FretPositive.app` or `screencapture`: they steal the user's
display and audio. To see the UI, render offscreen with `ImageRenderer`
(`research/hillclimb_benchmarks/SnapshotMain.swift`, which `verify.sh` already smoke-tests) and read the PNG.

**Guitar in the lap, three metres away.** The player's hands are busy and the screen is across the room.
- The current chord, the next chord and the beat must read at a glance from 3 m. Bigger and fewer beats clever.
- Visual calm: nothing moves unless the music moved it. No decoration that competes with the chord.
- Every control needs a one-key shortcut or it does not exist mid-song. Keep `FEATURE_MAP.md` honest about it.

**Musical taste.** The band supports; the guitarist leads.
- Leave space. An answer lands in the gap the player left, never on top of them.
- Silence is a legitimate arrangement. Prefer dropping out to guessing.
- A late note is worse than a missing one: when timing headroom is gone, skip the fill.
- Judge a change by listening logic (pocket, dynamics, tension and release), not by event counts.

**Keep the production Swift compact.** `live_jam/*.swift` and `live_jam/gui/*.swift` are a small set of
whole-subsystem files on purpose. Do not split them or add layers; add to the file that owns the idea.
Comments explain a non-obvious WHY in one line. Names carry the WHAT. Delete a comment rather than update it.

**Real-time audio.** The render and capture callbacks are sacred: no locks, allocation, ObjC or printing.
The lint proves it on the binary. If a feature needs data in a callback, design the lock-free hand-off first.

**Fix causes, in the core.** When a property test finds a bug, fix the function, not the test or the caller.
Logic that both the CLI and the app need lives in `live_jam/*.swift`, where the self-tests can reach it.

**Leave the tree clean; write plain commit messages.** Scratch files go in a temp dir, never in the repo. Commit verified checkpoints locally (push only when asked) using plain, external-facing messages—describe what changed for a reader, with no internal jargon, codenames, or agent names.
