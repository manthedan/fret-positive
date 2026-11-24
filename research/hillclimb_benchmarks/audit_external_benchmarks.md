# Fixed External Production Audit Benchmarks — Live Acoustic Jam Studio

Every codebase audit round is graded strictly against shipping macOS pro-audio software standards (Logic Pro, Ableton Live, Rogue Amoeba, Apple CoreAudio Technical Notes):

## 1. Anchor A: Real-Time Audio Safety (CoreAudio / Ross Bencina "Real-Time Audio Programming 101")
- No priority inversion (`NSLock`/`os_unfair_lock` on IO thread avoided in favor of atomic SPSC/lock-free patterns where feasible, or strictly wait-free bounded paths).
- No memory allocation, file I/O, Objective-C messaging, Swift ARC churn, or `print`/logging inside audio render or mic sink callbacks.
- Clean teardown with zero dangling callbacks, timers, or audio-tap retain cycles on stop/deinit/route-change.

## 2. Anchor B: macOS Hardware, Sample Rate & Permission Resilience
- Graceful handling of: AirPods connect/disconnect mid-jam, aggregate/USB multi-channel interfaces, 44.1 / 48 / 88.2 / 96 kHz sample rates, TCC Microphone permission denied/restricted/re-granted, missing Logic EXS soundbanks (graceful fallback), and disk-full / session-dir write failures.

## 3. Anchor C: Concurrency, Memory Safety & Swift 6 Hygiene
- Zero data races across `@MainActor`, `sessionQueue`, `midiQueue`, `workQueue`, and audio render threads.
- Zero retain cycles in `Timer`, `DispatchSource`, `NotificationCenter`, or audio engine closures; deterministic cancellation when switching styles/stopping rapidly or closing the window.
- Zero force-unwraps or unchecked array bounds on untrusted user inputs (chord parser, WAV/M4A drag-and-drop decoder, model binary loader).

## 4. Anchor D: Musical, DSP & UX Correctness
- ChordChart parser edge cases (slash chords, extensions, unicode `♯/♭`, empty/malformed bars, split-bar voicing).
- LiveBandBrain & StudioDrumRack musical invariants (voice stealing, tempo bounds, zero stuck MIDI notes on stop/mute/ending, sample-accurate timing).
- Clean error reporting to user (actionable, calm, never silent crashes or zombie "starting..." phases).

## Scoring Dimensions (Fixed Rubric — Scored Strictly Out of 10)
1. **Real-Time Audio Safety & Lock Discipline**
2. **Concurrency, Lifecycle & Memory Leak Safety**
3. **Hardware, Sample-Rate & I/O Resilience**
4. **Input Validation, Parsing & Error Handling**
5. **DSP, Musical Correctness & Test Coverage**
6. **Architecture Clarity & Maintainability**
