"""End-to-end Jam Bench Runner:
  1. Builds real studio guitar test fixtures (or loads a custom/YouTube WAV).
  2. Runs the strictly causal Musical Ear + Reactive Band Brain.
  3. Runs the Council's Yoked Control (same guitar mixed with band reacting to an alternate take!).
  4. Renders sample-accurate studio Drums+Bass+Rhodes via Swift CoreAudio (`midi_render`).
  5. Mixes audible stereo WAVs + writes full telemetry JSON for inspection & visualization.
"""

from __future__ import annotations

import json
import subprocess
import time
from pathlib import Path
import numpy as np
import soundfile as sf

from fixtures import SR, build_alt_yoked_session, build_realistic_funk_session
from musical_ear import HOP, CausalMusicalEar
from band_brain import ReactiveBandBrain

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "outputs"
MIDI_RENDER_BIN = Path(__file__).resolve().parent / "midi_render"


def run_causal_session(guitar_wav: Path, bpm: float, root_midi: int = 36, key_name: str = "Cm") -> dict:
    audio, sr = sf.read(guitar_wav, dtype="float32")
    assert sr == SR
    if audio.ndim > 1:
        audio = audio.mean(axis=1)

    bar_sec = (60.0 / bpm) * 4.0
    total_bars = int(round((len(audio) / sr) / bar_sec))

    ear = CausalMusicalEar(bpm=bpm, sr=sr)
    brain = ReactiveBandBrain(bpm=bpm, total_bars=total_bars, root_midi=root_midi, key_name=key_name)
    brain.schedule_opening_bar()

    t0 = time.perf_counter()
    hop_times_ms: list[float] = []

    for start in range(0, len(audio), HOP):
        h0 = time.perf_counter()
        hop = audio[start : start + HOP]
        ef, completed_bar = ear.process_hop(hop, start + len(hop))
        if completed_bar is not None:
            brain.on_bar_complete(completed_bar, completed_bar.bar_idx + 1)
        brain.on_frame(ef)
        hop_times_ms.append((time.perf_counter() - h0) * 1000.0)

    ear.finalize_remaining()
    total_proc_ms = (time.perf_counter() - t0) * 1000.0

    return {
        "audio": audio,
        "duration_sec": len(audio) / sr,
        "bpm": bpm,
        "total_bars": total_bars,
        "ear": ear,
        "brain": brain,
        "perf": {
            "total_proc_ms": round(total_proc_ms, 2),
            "mean_hop_ms": round(float(np.mean(hop_times_ms)), 3),
            "p99_hop_ms": round(float(np.percentile(hop_times_ms, 99)), 3),
            "hop_budget_ms": round(HOP / sr * 1000.0, 2),
            "realtime_factor": round((len(audio) / sr) / (total_proc_ms / 1000.0), 1),
        },
    }


def render_band_wav(events: list[dict], duration_sec: float, stem_wav: Path):
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    spec_path = stem_wav.with_suffix(".json")
    spec = {
        "sample_rate": SR,
        "duration_sec": duration_sec + 1.5,  # tail room for final crash ring-out
        "events": events,
    }
    spec_path.write_text(json.dumps(spec))
    subprocess.run([str(MIDI_RENDER_BIN), str(spec_path), str(stem_wav)], check=True)


def mix_guitar_and_band(guitar_mono: np.ndarray, band_wav: Path, out_wav: Path):
    band, sr = sf.read(band_wav, dtype="float32")
    assert sr == SR
    n = max(len(guitar_mono), len(band))
    mix = np.zeros((n, 2), dtype=np.float32)
    mix[: len(band)] += band * 0.92
    # Pan guitar very slightly right (+12%) so it sits cleanly in a stereo soundstage with the band
    g_l = guitar_mono * 0.62
    g_r = guitar_mono * 0.74
    mix[: len(guitar_mono), 0] += g_l
    mix[: len(guitar_mono), 1] += g_r
    # Soft-clip limiter for punch without harsh digital clipping
    peak = float(np.max(np.abs(mix)) + 1e-9)
    if peak > 0.95:
        mix = mix * (0.95 / peak)
    sf.write(out_wav, mix, SR, subtype="PCM_16")


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    guitar_a, meta_a = build_realistic_funk_session()
    guitar_b, meta_b = build_alt_yoked_session()

    print(f"\n=== Running Causal Musical Ear + Reactive Band on {meta_a['name']} ({meta_a['bpm']} BPM, {meta_a['key']}) ===")
    res_a = run_causal_session(guitar_a, bpm=meta_a["bpm"], root_midi=meta_a["root_midi"], key_name=meta_a["key"])
    print("Ear+Brain CPU Perf:", json.dumps(res_a["perf"]))

    print("\n--- Bar-by-Bar Causal Decisions (Reactive Band A) ---")
    for d, bs in zip(res_a["brain"].decisions, res_a["ear"].bar_summaries):
        print(
            f"Bar {d.bar_idx + 1:2d} | role={bs.dominant_role:7s} onsets={bs.onset_count:2d} "
            f"sim={bs.riff_similarity_prev:.2f} | Tier {d.tier} [{d.mode:11s}] | {d.reason}"
        )

    print(f"\n=== Running Yoked Control (Band reacting to DIFFERENT take {meta_b['name']}) ===")
    res_b = run_causal_session(guitar_b, bpm=meta_b["bpm"], root_midi=meta_b["root_midi"], key_name=meta_b["key"])

    # Render stereo mixes:
    # 1. Reactive Jam: Guitar A + Band reacting to Guitar A
    band_a_wav = OUT_DIR / "band_cm_reactive_stem.wav"
    mix_reactive_wav = OUT_DIR / "01_cm_funk_reactive.wav"
    render_band_wav(res_a["brain"].events, res_a["duration_sec"], band_a_wav)
    mix_guitar_and_band(res_a["audio"], band_a_wav, mix_reactive_wav)

    # 2. Yoked Control: Guitar A + Band reacting to Guitar B (Council's blinded control!)
    band_b_wav = OUT_DIR / "band_cm_yoked_stem.wav"
    mix_yoked_wav = OUT_DIR / "02_cm_funk_yoked.wav"
    render_band_wav(res_b["brain"].events, res_a["duration_sec"], band_b_wav)
    mix_guitar_and_band(res_a["audio"], band_b_wav, mix_yoked_wav)

    # Save telemetry JSON for interactive visual timeline
    telemetry = {
        "meta": meta_a,
        "perf": res_a["perf"],
        "bars": [
            {
                "bar": d.bar_idx + 1,
                "role": bs.dominant_role,
                "onsets": bs.onset_count,
                "active_ratio": round(bs.active_ratio, 3),
                "mean_energy": round(bs.mean_energy, 4),
                "riff_sim": round(bs.riff_similarity_prev, 3),
                "mean_offset_ms": round(bs.mean_offset_ms, 2),
                "accents": [round(a, 2) for a in bs.accents],
                "tier": d.tier,
                "mode": d.mode,
                "reason": d.reason,
                "phase_nudge_ms": d.phase_nudge_ms,
                "quoted_slots": d.quoted_slots,
                "quoted_lick": d.quoted_lick,
            }
            for d, bs in zip(res_a["brain"].decisions, res_a["ear"].bar_summaries)
        ],
        "yoked_bars": [
            {"bar": d.bar_idx + 1, "tier": d.tier, "mode": d.mode}
            for d in res_b["brain"].decisions
        ],
    }
    telem_path = OUT_DIR / "telemetry.json"
    telem_path.write_text(json.dumps(telemetry, indent=2))
    print(f"\nSaved outputs:\n  Reactive: {mix_reactive_wav}\n  Yoked:    {mix_yoked_wav}\n  Telemetry:{telem_path}")


if __name__ == "__main__":
    main()
