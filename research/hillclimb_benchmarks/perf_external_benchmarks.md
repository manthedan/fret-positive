# Fixed External Performance Benchmarks — Live Acoustic Jam Studio

Every optimization pass is evaluated strictly against real-world pro-audio DSP and Apple Silicon budgets (NOT in isolation):

## 1. Anchor A: Real-Time CoreAudio I/O Quantum Budget (Logic Pro / Ableton Live / AudioKit)
- **Hard real-time constraint:** At 48 kHz / 256-frame hardware I/O (`5.33 ms` quantum), real-time audio callbacks (`StudioDrumRack` render block, `AVAudioSinkNode` mic capture) MUST take `< 3%` of quantum (`< 0.16 ms`) with **ZERO heap allocations**, **ZERO Swift CoW copies**, **ZERO ObjC message sends**, and **ZERO unbounded lock contention**.
- **Target p99:** `StudioDrumRack` 256-frame stereo render `< 0.08 ms` (p99 `< 0.12 ms`), `0` bytes allocated per render.

## 2. Anchor B: Real-Time Neural Audio Inference on Apple Silicon (RTNeural / CoreML / ONNX Runtime)
- **Baseline (`4ef40fb`):** `JITMPECore.stepAudioFrame` runs at `~0.96 ms` per 20 ms frame (`~20.9×` real-time) on M5 Max, with multiple per-frame `[Float]` heap allocations (`xNorm`, `curOnsetD40`, `Array(rawAccumForNeural.prefix(...))`, `Array(self.micDrainScratch[0..<n])`) and scalar inner loops in depthwise conv, LayerNorm, harmonic gather, and GRU gates.
- **External Benchmark Target:** Best-in-class Accelerate/vDSP + pre-allocated scratch buffers on Apple Silicon achieve **`> 50×–100×` real-time** (`< 0.25–0.40 ms` median per 20 ms frame, p99 `< 0.50 ms`), **zero steady-state heap allocations per frame**, and **exact numerical parity** (`maxAbsDiff < 1e-4` vs. PyTorch reference, zero accuracy regression across all 8 guitar benchmarks!).

## 3. Anchor C: 5.33 ms Hop Front-End (`PolyphonicGuitarTracker` + `LiveMusicalEar`)
- **Target:** Combined `PolyphonicGuitarTracker.processSamples(256)` + `LiveMusicalEar.processHop(256)` median `< 0.10 ms` (p99 `< 0.35 ms` including 20 ms neural step), zero per-hop array slicing allocations (`Array(scratch[0..<n])`, `rawAccumForNeural.removeFirst(hop)` O(n) memmove eliminated via ring index).

## 4. Anchor D: 120 Hz ProMotion UI Frame Budget (`RousseauStageView` / `StageViews`)
- **Target:** Frame draw & state update `< 1.5 ms` at 120 Hz (`8.33 ms` frame budget), zero `@Published` invalidation storms during 100+ Hz audio telemetry, pre-computed keyboard geometry, zero per-frame allocations inside `Canvas` draw loops.

## Scoring Dimensions (Fixed Rubric — Scored Strictly Out of 10)
1. **Neural Hot-Path Speed (`JITMPECore` ms/frame & real-time multiplier)**
2. **Real-Time Audio & DSP Allocation Hygiene (0-alloc audio/hop paths, ring-buffer discipline)**
3. **Front-End & Synth Hot Paths (`PolyphonicGuitarTracker`, `LiveMusicalEar`, `StudioDrumRack`, `LiveBandBrain`)**
4. **120 Hz UI Rendering & Telemetry Efficiency (`Canvas`, `StageSignal`, `RousseauVisualizerState`)**
5. **Numerical Parity & Accuracy Preservation (exact parity `< 1e-4`, 8-benchmark guitar suite, 16/16 self-tests, 10/10 ear evals)**
6. **Code Cleanliness, Maintainability & Zero Unsafe UB**
