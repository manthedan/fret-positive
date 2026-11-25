# State Charts

Every finite state machine in Fret Positive, drawn from the source. `scripts/lint_repo.py` fails the build when an
enum case below is missing, or when a diagram names a state the code no longer has, so these charts cannot drift.

| Machine | Enum | Source | Owner thread |
| --- | --- | --- | --- |
| Session lifecycle | `SessionState`, `SessionEvent` | `live_jam/StateMachines.swift` | engine control queue |
| Player activity | `PlayerActivityState` | `live_jam/StateMachines.swift` | ear analysis (per hop) |
| Band arrangement | `BandMode` | `live_jam/StateMachines.swift`, driven by `LiveBandBrain` | band brain (per bar) |
| Bar scheduling | `BarSchedulePhase` | `live_jam/StateMachines.swift`, driven by `LiveBandBrain` | band brain (per bar) |
| Studio window | `StudioPhase` | `live_jam/gui/JamStudioViewModel.swift` | main actor |

Property tests walk these machines with seeded random input on every `./scripts/verify.sh`:
`--self-test` P1 to P3 (session, player, band) and `evals/test_gui_properties.swift` G2 (studio window).

## Session lifecycle: `SessionState` driven by `SessionEvent`

`SessionLifecycleFSM.send(_:)` is the only writer. An event that is not on an arrow below is rejected (`send` returns
`false`) and the state does not move. `stopped` is terminal: it absorbs every later event.

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> calibratingNoise : beginNoiseCalibration
    calibratingNoise --> calibratingCountIn : freezeNoiseBeginCountIn
    calibratingCountIn --> calibratingTaps : beginTapCapture
    calibratingTaps --> idle : finishCalibration
    idle --> countingIn : beginJamCountIn
    countingIn --> jamming : startJam
    idle --> jamming : startJam
    jamming --> ending : scheduleEnding
    idle --> stopped : stop
    calibratingNoise --> stopped : stop
    calibratingCountIn --> stopped : stop
    calibratingTaps --> stopped : stop
    countingIn --> stopped : stop
    jamming --> stopped : stop
    ending --> stopped : stop
    stopped --> [*]
```

| Event | Legal from | Lands in |
| --- | --- | --- |
| `beginNoiseCalibration` | `idle` | `calibratingNoise` |
| `freezeNoiseBeginCountIn` | `calibratingNoise` | `calibratingCountIn` |
| `beginTapCapture` | `calibratingCountIn` | `calibratingTaps` |
| `finishCalibration` | `calibratingTaps` | `idle` |
| `beginJamCountIn` | `idle` | `countingIn` |
| `startJam` | `countingIn`, `idle` | `jamming` |
| `scheduleEnding` | `jamming` | `ending` |
| `stop` | every state except `stopped` | `stopped` |

## Player activity: `PlayerActivityState`

`PlayerActivityFSM.step` runs once per analysis hop. The silence gate is a duration (about 150 ms of quiet hops),
derived from the real hop length so every sample rate behaves the same.

```mermaid
stateDiagram-v2
    [*] --> silent
    silent --> attacking : energy back above the gate
    attacking --> attacking : new onset
    attacking --> sustaining : no onset for 0.42 s
    sustaining --> attacking : new onset
    attacking --> silent : about 150 ms below the gate
    sustaining --> silent : about 150 ms below the gate
    silent --> silent : 0.45 s of silence clears stale role history once
```

## Band arrangement: `BandMode`

`LiveBandBrain` picks a mode for every bar from what the ear heard in the last completed bar, and may overlay an
answer on beat 2 of the current bar. `opening` exists only for bar 1. `breakdown` and `ending` can be entered from
every mode that is still playing; the diagram draws the common paths.

```mermaid
stateDiagram-v2
    [*] --> opening
    opening --> groove : next bar
    groove --> groove : tier 1 to 3 follows the guitar's energy
    groove --> riffQuote : space after a riff, or Nod
    groove --> lickAnswer : space after a lick, or Nod
    riffQuote --> groove : next bar
    lickAnswer --> groove : next bar
    groove --> breakdown : guitar silent for a bar, or Breakdown cue
    opening --> breakdown : guitar silent for a bar, or Breakdown cue
    breakdown --> breakdown : still no fresh guitar
    breakdown --> slamIn : guitar re-enters
    slamIn --> groove : carry the momentum
    slamIn --> breakdown : guitar drops out again
    groove --> ending : held final chord, or Shared Ending cue
    breakdown --> ending : Shared Ending cue
    riffQuote --> ending : Shared Ending cue
    lickAnswer --> ending : Shared Ending cue
    slamIn --> ending : Shared Ending cue
    ending --> [*]
```

| Mode | Tier | What the band plays |
| --- | --- | --- |
| `opening` | 1 | the band owns the clock for bar 1 |
| `groove` | 1 to 3 | sparse pocket, full pocket, driving support |
| `riffQuote` | 2 | the drummer quotes the riff's accents |
| `lickAnswer` | 3 | a melodic answer in the space you left |
| `breakdown` | 0 | hi-hat only (orchestra: a string whisper) |
| `slamIn` | 2 or 3 | beat-1 slam when the guitar comes back |
| `ending` | 3 | one shared final hit, then the jam stops |

## Bar scheduling: `BarSchedulePhase`

Each bar is scheduled twice at most: a full-bar baseline ahead of time, then one overlay from beat 2 once the ear has
heard beat 1. A bar that already carries an overlay is never rewritten, which is what keeps cues from double-firing.

```mermaid
stateDiagram-v2
    [*] --> unscheduled
    unscheduled --> baselineScheduled : jam starts, bar 1 baseline
    baselineScheduled --> baselineScheduled : next bar baseline
    baselineScheduled --> overlayCommitted : beat-2 overlay (answer, slam, breakdown or keep)
    overlayCommitted --> baselineScheduled : next bar baseline
    overlayCommitted --> overlayCommitted : Nod carried into the next bar
    baselineScheduled --> ended : shared ending scheduled
    overlayCommitted --> ended : shared ending scheduled
    ended --> [*]
```

## Studio window: `StudioPhase`

What the window is doing. Setup controls (style, tempo, key, chart, record) are live only in `idle`; the mixer, the
lens and the capo work in every phase. Esc, the Stop button and any failure return to `idle` from every phase.

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> starting : Space (start the jam)
    starting --> countingIn : first count-in click
    countingIn --> countingIn : each click
    countingIn --> jamming : the band enters
    jamming --> idle : Esc, shared ending done, or audio route changed
    starting --> idle : Esc or setup failed
    countingIn --> idle : Esc
    idle --> calibrating : Calibrate Latency (Cmd-K)
    calibrating --> calibrating : warmup, noise, count-in, taps, done
    calibrating --> idle : finished, failed or Esc
    idle --> soloMonitor : S (Solo Glow)
    soloMonitor --> idle : S, Esc or audio route changed
```

| Phase | Stage shows | Deck shows |
| --- | --- | --- |
| `idle` | the stage lens with a preview of bar 1 | setup row |
| `starting` | the soundhole stage | warm-up row |
| `calibrating` | the soundhole stage with the calibration step | warm-up row |
| `countingIn` | the stage lens, counting | warm-up row |
| `jamming` | the stage lens, live | cue pads |
| `soloMonitor` | Solo Glow (Piano or Fretboard), no band | solo footer |
