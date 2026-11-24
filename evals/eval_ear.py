"""Mockery-style quantitative evaluation suite for LiveMusicalEar & LiveBandBrain.

Runs the compiled Swift `live_jam` binary across real studio acoustic/blues/funk clips
AND synthetic adversarial fixtures (silence, 60Hz hum/thumps, octave dyads, ground-truth
shuffled & straight clicks) so DSP/Ear tweaks are always measured objectively.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
from pathlib import Path
import numpy as np
import soundfile as sf

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "live_jam" / "live_jam"
EVAL_DIR = ROOT / "evals"
SR = 48000


def run_replay(wav_path: Path, bpm: float, key: str, style: str) -> dict:
    out = subprocess.check_output(
        [str(BIN), "--replay", str(wav_path), "--bpm", str(bpm), "--key", key, "--style", style],
        text=True,
    )
    bars = []
    for line in out.splitlines():
        m = re.match(
            r"Bar\s+(\d+)\s+\|\s+role=(\w+)\s+onsets=\s*(\d+)\s+sim=([0-9.]+)\s+\|\s+T(\d+)\s+\[([^\]]+)\]",
            line.strip(),
        )
        if m:
            bars.append({
                "bar": int(m.group(1)),
                "role": m.group(2),
                "onsets": int(m.group(3)),
                "sim": float(m.group(4)),
                "tier": int(m.group(5)),
                "mode": m.group(6).strip(),
            })
    m_on = re.search(r"Picked onsets:\s*(\d+)", out)
    m_poc = re.search(r"Timing Pocket:\s*median\s*([+-]?[0-9.]+)\s*ms", out)
    m_role = re.search(r"Comping=(\d+)\s+bars\s+\|\s+Lead=(\d+)\s+bars\s+\|\s+Space/Breathing=(\d+)", out)
    m_mom = re.search(r"Riff/Lick Answers=(\d+)\s+\|\s+Breakdowns=(\d+)\s+\|\s+Shared Ending=(Yes|No)", out)
    m_perf = re.search(r"mean\s+([0-9.]+)\s+ms/hop\s+\|\s+p99\s+([0-9.]+)\s+ms/hop", out)
    if not (m_on and m_role and m_mom and m_perf):
        raise RuntimeError(f"Failed to parse required replay metrics from live_jam output:\n{out[:400]}")
    total_onsets = int(m_on.group(1))
    if total_onsets > 0 and not m_poc:
        raise RuntimeError(f"Expected Timing Pocket line when total_onsets={total_onsets}")
    return {
        "bars": bars,
        "total_onsets": total_onsets,
        "median_offset_ms": float(m_poc.group(1)) if m_poc else None,
        "comping_bars": int(m_role.group(1)),
        "lead_bars": int(m_role.group(2)),
        "space_bars": int(m_role.group(3)),
        "answers": int(m_mom.group(1)),
        "breakdowns": int(m_mom.group(2)),
        "ending": (m_mom.group(3) == "Yes"),
        "mean_hop_ms": float(m_perf.group(1)),
        "p99_hop_ms": float(m_perf.group(2)),
    }


def make_synthetic_fixtures(tmp: Path) -> dict[str, Path]:
    rng = np.random.default_rng(42)
    out = {}

    # 1) Pure room noise (-50 dBFS pink-ish noise, 8 sec) -> MUST have 0 false onsets!
    n8 = SR * 8
    noise = (rng.normal(0, 0.0018, n8)).astype(np.float32)
    p_noise = tmp / "neg_room_noise.wav"
    sf.write(p_noise, noise, SR, subtype="PCM_16")
    out["room_noise"] = p_noise

    # 2) Sub-70 Hz hum + desk thumps (50 Hz + 60 Hz rumble, 8 sec) -> HPF must reject!
    t8 = np.arange(n8, dtype=np.float32) / SR
    hum = 0.04 * np.sin(2 * np.pi * 55.0 * t8) + 0.03 * np.sin(2 * np.pi * 60.0 * t8)
    p_hum = tmp / "neg_sub70_hum.wav"
    sf.write(p_hum, hum.astype(np.float32), SR, subtype="PCM_16")
    out["sub70_hum"] = p_hum

    # 3) Two-tone E2 + E3 octave dyad across all 4 bars (Codex adversarial case!) -> MUST classify comping, NOT lead!
    dyad = np.zeros(n8, dtype=np.float32)
    for b in range(16):
        s0 = int(b * 0.5 * SR)
        seg_n = min(int(0.45 * SR), n8 - s0)
        tt = np.arange(seg_n, dtype=np.float32) / SR
        env = np.exp(-tt * 5.0)
        sig = (0.30 * np.sin(2 * np.pi * 82.41 * tt) + 0.30 * np.sin(2 * np.pi * 164.81 * tt)) * env
        dyad[s0 : s0 + seg_n] += sig
    p_dyad = tmp / "adv_octave_dyad.wav"
    sf.write(p_dyad, dyad, SR, subtype="PCM_16")
    out["octave_dyad"] = p_dyad

    # 4) Ground-truth plucked acoustic-like hits on exact 120 BPM quarter + offbeat grid (4 bars = 8 sec, 16 hits)
    gt_straight = np.zeros(n8, dtype=np.float32)
    hit_times = [b * 2.0 + s * 0.5 for b in range(4) for s in range(4)]
    for ht in hit_times:
        s0 = int(ht * SR)
        seg_n = int(0.32 * SR)
        tt = np.arange(seg_n, dtype=np.float32) / SR
        # Woody harmonic pluck + brief pick click
        env = np.exp(-tt * 11.0)
        click = rng.normal(0, 0.25, min(240, seg_n)) * np.exp(-np.arange(min(240, seg_n)) / 50.0)
        body = (0.32 * np.sin(2 * np.pi * 220.0 * tt) + 0.18 * np.sin(2 * np.pi * 440.0 * tt) + 0.10 * np.sin(2 * np.pi * 660.0 * tt)) * env
        body[: len(click)] += click
        gt_straight[s0 : s0 + seg_n] += body.astype(np.float32)
    p_gt = tmp / "gt_plucks_120bpm.wav"
    sf.write(p_gt, gt_straight, SR, subtype="PCM_16")
    out["gt_plucks_120"] = p_gt

    # 5) Ground-truth Blues triplet shuffle hits at 80 BPM (beats 0, 0.667, 1.0, 1.667 ... -> 4 bars = 12s, 32 hits)
    n12 = SR * 12
    gt_blues = np.zeros(n12, dtype=np.float32)
    beat_s = 60.0 / 80.0
    for bar in range(4):
        for beat in range(4):
            for frac in (0.0, 2.0 / 3.0):
                ht = (bar * 4 + beat + frac) * beat_s
                s0 = int(ht * SR)
                seg_n = min(int(0.20 * SR), n12 - s0)
                if seg_n <= 0:
                    continue
                tt = np.arange(seg_n, dtype=np.float32) / SR
                env = np.exp(-tt * 16.0)
                sig = (0.32 * np.sin(2 * np.pi * 164.81 * tt) + 0.20 * np.sin(2 * np.pi * 246.94 * tt) + 0.15 * np.sin(2 * np.pi * 329.63 * tt)) * env
                gt_blues[s0 : s0 + seg_n] += sig.astype(np.float32)
    p_gt_b = tmp / "gt_blues_shuffle_80bpm.wav"
    sf.write(p_gt_b, gt_blues, SR, subtype="PCM_16")
    out["gt_blues_80"] = p_gt_b

    return out


def main():
    assert BIN.exists(), f"Compile live_jam first: {BIN}"
    EVAL_DIR.mkdir(parents=True, exist_ok=True)
    results = []

    with tempfile.TemporaryDirectory(prefix="jam_eval_") as tmp_str:
        syn = make_synthetic_fixtures(Path(tmp_str))

        cases = [
            (
                "Real Funk Comp+Lead+Space (120 BPM Cm)",
                ROOT / "fixtures/drop_the_funk_cm_120bpm.wav",
                120, "Cm", "funk",
                lambda r: len(r["bars"]) == 16 and r["comping_bars"] >= 6 and r["lead_bars"] >= 4 and r["answers"] >= 3 and r["breakdowns"] >= 1 and r["ending"],
            ),
            (
                "Real Dry Acoustic Chords (100 BPM Bm)",
                ROOT / "fixtures/acoustic_bench/acoustic_chill_bm_100.wav",
                100, "Bm", "neosoul",
                lambda r: len(r["bars"]) == 4 and r["comping_bars"] == 4 and r["lead_bars"] == 0 and r["median_offset_ms"] is not None and abs(r["median_offset_ms"]) <= 20.0,
            ),
            (
                "Real Dry Acoustic Contrails (110 BPM Bm)",
                ROOT / "fixtures/acoustic_bench/acoustic_contrails_bm_110.wav",
                110, "Bm", "funk",
                lambda r: len(r["bars"]) == 4 and r["comping_bars"] == 4 and r["lead_bars"] == 0 and r["median_offset_ms"] is not None and abs(r["median_offset_ms"]) <= 20.0,
            ),
            (
                "Real Blues Rhythm (80 BPM E Shuffle)",
                ROOT / "fixtures/acoustic_bench/blues_backroad_e_80.wav",
                80, "E", "blues",
                lambda r: len(r["bars"]) == 4 and r["comping_bars"] == 4 and r["lead_bars"] == 0,
            ),
            (
                "Real Blues Lead Solo (80 BPM E Shuffle)",
                ROOT / "fixtures/acoustic_bench/blues_backroad_lead_e_80.wav",
                80, "E", "blues",
                lambda r: len(r["bars"]) == 4 and r["lead_bars"] >= 3,
            ),
            (
                "Neg Control: Room Noise (-50 dBFS)",
                syn["room_noise"],
                120, "Am", "funk",
                lambda r: r["total_onsets"] == 0 and r["comping_bars"] == 0 and r["lead_bars"] == 0,
            ),
            (
                "Neg Control: Sub-70Hz Hum (HPF Check)",
                syn["sub70_hum"],
                120, "Am", "funk",
                lambda r: r["total_onsets"] == 0,
            ),
            (
                "Adversarial: E2+E3 Octave Dyad (Not Lead)",
                syn["octave_dyad"],
                120, "Em", "funk",
                lambda r: r["lead_bars"] == 0 and r["comping_bars"] == 4,
            ),
            (
                "GT Plucks (120 BPM, 16 Exact Hits)",
                syn["gt_plucks_120"],
                120, "Am", "funk",
                lambda r: len(r["bars"]) == 4 and 15 <= r["total_onsets"] <= 17 and r["median_offset_ms"] is not None and abs(r["median_offset_ms"]) <= 18.0 and all(b["sim"] >= 0.90 for b in r["bars"][2:]),
            ),
            (
                "GT Blues Shuffle (80 BPM, 32 Triplet Hits)",
                syn["gt_blues_80"],
                80, "E", "blues",
                lambda r: len(r["bars"]) == 4 and 30 <= r["total_onsets"] <= 34 and all(b["onsets"] == 8 for b in r["bars"][1:]) and r["median_offset_ms"] is not None and abs(r["median_offset_ms"]) <= 18.0 and all(b["sim"] >= 0.72 for b in r["bars"][1:]),
            ),
        ]

        print("=== Live Acoustic Jam Studio — Automated Ear Eval Suite ===")
        passed = 0
        for name, wav, bpm, key, style, check_fn in cases:
            if not wav.exists():
                print(f"  [FAIL] {name} (missing fixture {wav})")
                results.append({"name": name, "pass": False, "error": f"missing {wav}"})
                continue
            r = run_replay(wav, bpm, key, style)
            ok = bool(check_fn(r))
            if ok:
                passed += 1
            status = "PASS" if ok else "FAIL"
            med_s = f"{r['median_offset_ms']:+5.1f}ms" if r["median_offset_ms"] is not None else "  n/a  "
            print(
                f"  [{status}] {name:42s} | bars={len(r['bars']):2d} onsets={r['total_onsets']:3d} med={med_s} "
                f"C/L/S={r['comping_bars']}/{r['lead_bars']}/{r['space_bars']} p99={r['p99_hop_ms']:.3f}ms"
            )
            results.append({"name": name, "pass": ok, "metrics": r})

    total = len(results)
    summary = {"passed": passed, "total": total, "results": results}
    report_path = EVAL_DIR / "latest_report.json"
    report_path.write_text(json.dumps(summary, indent=2))
    print(f"\nEval Scorecard: {passed}/{total} PASSED -> {report_path}")
    raise SystemExit(0 if passed == total else 1)


if __name__ == "__main__":
    main()
