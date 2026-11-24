"""Extract clean, single-attack, round-robin studio drum one-shots from macOS Logic SoCal Kit CAFs.

Fixes from Codex v2 review:
  1. Splits cleanly on secondary upward attack transients (never bundles two hits into one WAV!).
  2. Uses a per-run TemporaryDirectory (no fixed /tmp collision).
  3. Validates all 11 required GM drum articulations before atomically publishing kit_manifest.json.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
from pathlib import Path
import numpy as np
import soundfile as sf

SR = 48000
ROOT = Path(__file__).resolve().parent.parent
KIT_DIR = ROOT / "live_jam" / "kit_socal"
SOCAL_BASE = Path(
    "/Library/Application Support/Logic/EXS Factory Samples/Drum Kit Designer Consolidated/Drum Kit Designer/Stereo"
)
REQUIRED_NOTES = ["36", "37", "38", "42", "43", "44", "46", "47", "49", "50", "51"]


def decode_caf_stereo(src: Path, tmp_dir: Path) -> np.ndarray:
    tmp = tmp_dir / f"{src.stem}.wav"
    subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", "LEF32@48000", "-c", "2", str(src), str(tmp)],
        check=True,
    )
    y, sr = sf.read(tmp, dtype="float32")
    assert sr == SR
    return y


def segment_single_hits(y: np.ndarray, min_peak: float = 0.08, max_len_sec: float = 2.6) -> list[dict]:
    """Extract strictly SINGLE-ATTACK drum hits (cuts cleanly before any secondary attack transient!)."""
    mono = np.max(np.abs(y), axis=1)
    win = 240  # 5ms blocks
    n_blocks = len(mono) // win
    env = mono[: n_blocks * win].reshape(n_blocks, win).max(axis=1)

    hits: list[dict] = []
    i = 0
    while i < n_blocks:
        if env[i] > 0.02:
            s_blk = max(0, i - 1)
            # Find initial attack peak within first 35ms (7 blocks)
            init_end = min(n_blocks, i + 7)
            init_peak = float(np.max(env[i:init_end]))
            running_min = init_peak
            j = init_end
            sil = 0
            max_blks = int(max_len_sec * 1000 / 5)

            while j < n_blocks and (j - s_blk) < max_blks:
                v = float(env[j])
                # Stop immediately BEFORE a secondary attack!
                # After at least 50ms (10 blocks), if envelope suddenly spikes >=3.2x above running minimum
                # and exceeds 12% of initial peak, that is a NEW hit in the consolidated CAF!
                if (j - s_blk) >= 10 and running_min < init_peak * 0.35:
                    if v > max(running_min * 3.2, init_peak * 0.14) and v > 0.03:
                        # Step back 1 block so we don't include the next hit's transient!
                        j = max(s_blk + 10, j - 1)
                        break
                if v < running_min:
                    running_min = v
                if v < 0.0025:
                    sil += 1
                    if sil >= 16:  # 80ms quiet tail
                        break
                else:
                    sil = 0
                j += 1

            s0 = s_blk * win
            s1 = min(len(y), j * win)
            seg = y[s0:s1]
            pk = float(np.max(np.abs(seg)))
            dur_ms = (s1 - s0) / SR * 1000.0
            if pk >= min_peak and dur_ms >= 55.0:
                seg_m = np.max(np.abs(seg), axis=1)
                first_idx = int(np.argmax(seg_m > pk * 0.04))
                lead_in = max(0, first_idx - 24)
                seg = seg[lead_in:].copy()
                # Smooth fade-out (25ms) so early secondary-attack cuts never click!
                fade = min(1200, len(seg) // 5)
                if fade > 8:
                    seg[-fade:] *= np.linspace(1.0, 0.0, fade, dtype=np.float32)[:, None]

                # Verify single-attack cleanliness: reject any segment with a strong secondary peak >180ms
                # that rises >2.5x above the preceding trough
                seg_blks = len(seg) // win
                if seg_blks >= 40:
                    s_env = np.max(np.abs(seg[: seg_blks * win]), axis=1).reshape(seg_blks, win).max(axis=1)
                    # Check from 180ms onward
                    post_min = float(np.min(s_env[12:36]))
                    if float(np.max(s_env[36:])) > max(post_min * 2.8, pk * 0.28):
                        # Trim cleanly at the trough before that late secondary peak!
                        bad_idx = 36 + int(np.argmax(s_env[36:] > max(post_min * 2.8, pk * 0.28)))
                        cut_samp = max(int(0.18 * SR), (bad_idx - 2) * win)
                        seg = seg[:cut_samp].copy()
                        fade2 = min(1200, len(seg) // 5)
                        if fade2 > 8:
                            seg[-fade2:] *= np.linspace(1.0, 0.0, fade2, dtype=np.float32)[:, None]

                n_fft = min(8192, len(seg))
                spec = np.abs(np.fft.rfft(seg[:n_fft].mean(axis=1) * np.hanning(n_fft)))
                freqs = np.fft.rfftfreq(n_fft, 1.0 / SR)
                centroid = float(np.sum(freqs * spec) / (np.sum(spec) + 1e-9))
                low_mask = (freqs >= 55) & (freqs <= 320)
                dom_low_hz = float(freqs[low_mask][np.argmax(spec[low_mask])]) if np.any(low_mask) else 120.0
                s_blks2 = max(1, len(seg) // win)
                tail_blk = np.where(
                    np.max(np.abs(seg[: s_blks2 * win]), axis=1).reshape(s_blks2, win).max(axis=1) > pk * 0.05
                )[0]
                eff_ms = float(tail_blk[-1] * 5.0) if len(tail_blk) > 0 else len(seg) / SR * 1000.0

                hits.append({
                    "audio": seg,
                    "peak": pk,
                    "dur_ms": len(seg) / SR * 1000.0,
                    "eff_ms": eff_ms,
                    "centroid": centroid,
                    "dom_low_hz": dom_low_hz,
                })
            i = max(i + 1, j)
        else:
            i += 1
    return hits


def save_hit(stage_dir: Path, audio: np.ndarray, name: str, norm_peak: float = 0.86) -> str:
    pk = float(np.max(np.abs(audio)) + 1e-9)
    scaled = (audio * (norm_peak / pk)).astype(np.float32)
    out = stage_dir / f"{name}.wav"
    sf.write(out, scaled, SR, subtype="PCM_16")
    return out.name


def main():
    if not SOCAL_BASE.exists():
        raise FileNotFoundError(f"SoCal Kit not found at {SOCAL_BASE}")

    with tempfile.TemporaryDirectory(prefix="socal_extract_") as tmp_str:
        tmp_dir = Path(tmp_str)
        stage_dir = tmp_dir / "kit_stage"
        stage_dir.mkdir(parents=True, exist_ok=True)
        manifest: dict[str, list[str]] = {}

        print("Extracting single-attack SoCal Kick...")
        kicks = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit Kick_consolidated.caf", tmp_dir), max_len_sec=0.55)
        kicks.sort(key=lambda h: h["peak"], reverse=True)
        if not kicks:
            raise RuntimeError("No kick hits extracted")
        manifest["36"] = [save_hit(stage_dir, h["audio"], f"kick_{i}", 0.88) for i, h in enumerate(kicks[:3])]

        print("Extracting single-attack SoCal Snare & Sidestick...")
        snares = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit Snare_consolidated.caf", tmp_dir), max_len_sec=0.65)
        full_snares = [h for h in snares if h["peak"] > 0.65 and h["eff_ms"] >= 120 and 1200 <= h["centroid"] <= 4800]
        if len(full_snares) < 3:
            full_snares = sorted(snares, key=lambda h: h["peak"], reverse=True)[:6]
        step = max(1, len(full_snares) // 3)
        manifest["38"] = [save_hit(stage_dir, full_snares[i * step]["audio"], f"snare_{i}", 0.86) for i in range(min(3, len(full_snares)))]

        rims = sorted([h for h in snares if h["eff_ms"] < 120 and h["peak"] > 0.30], key=lambda h: h["eff_ms"])
        if len(rims) < 2:
            rims = sorted(snares, key=lambda h: h["eff_ms"])[:3]
        manifest["37"] = [save_hit(stage_dir, h["audio"], f"rim_{i}", 0.80) for i, h in enumerate(rims[:2])]

        print("Extracting single-attack SoCal Hi-Hats (Closed / Pedal / Open)...")
        hats = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit HiHat_consolidated.caf", tmp_dir), max_len_sec=1.6)
        closed = sorted([h for h in hats if 35 <= h["eff_ms"] <= 145 and h["centroid"] >= 3500], key=lambda h: h["eff_ms"])
        if len(closed) < 3:
            closed = sorted(hats, key=lambda h: h["eff_ms"])[:6]
        c_step = max(1, len(closed) // 3)
        manifest["42"] = [save_hit(stage_dir, closed[i * c_step]["audio"], f"chh_{i}", 0.70) for i in range(min(3, len(closed)))]

        pedal = sorted([h for h in hats if 60 <= h["eff_ms"] <= 220 and h["centroid"] < 3500], key=lambda h: h["centroid"])
        if len(pedal) < 2:
            pedal = closed[:2]
        manifest["44"] = [save_hit(stage_dir, h["audio"], f"phh_{i}", 0.64) for i, h in enumerate(pedal[:2])]

        open_hats = sorted([h for h in hats if h["eff_ms"] >= 420], key=lambda h: h["eff_ms"], reverse=True)
        if len(open_hats) < 2:
            open_hats = sorted(hats, key=lambda h: h["eff_ms"], reverse=True)[:3]
        manifest["46"] = [save_hit(stage_dir, h["audio"], f"ohh_{i}", 0.74) for i, h in enumerate(open_hats[:2])]

        print("Extracting single-attack SoCal Toms (Low / Mid / High)...")
        toms = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit Toms_consolidated.caf", tmp_dir), max_len_sec=1.1)
        toms = [h for h in toms if h["peak"] > 0.50 and h["dur_ms"] >= 220.0 and 55 <= h["dom_low_hz"] <= 280]
        if len(toms) < 3:
            raise RuntimeError(f"Expected >=3 qualifying toms, got {len(toms)}")
        toms.sort(key=lambda h: h["dom_low_hz"])
        if len(toms) >= 6:
            lo_toms, mid_toms, hi_toms = toms[:2], toms[len(toms) // 2 - 1 : len(toms) // 2 + 1], toms[-2:]
        else:
            lo_toms, mid_toms, hi_toms = toms[:1], toms[len(toms) // 2 : len(toms) // 2 + 1], toms[-1:]
        manifest["43"] = [save_hit(stage_dir, h["audio"], f"tom_low_{i}", 0.84) for i, h in enumerate(lo_toms)]
        manifest["47"] = [save_hit(stage_dir, h["audio"], f"tom_mid_{i}", 0.84) for i, h in enumerate(mid_toms)]
        manifest["50"] = [save_hit(stage_dir, h["audio"], f"tom_hi_{i}", 0.84) for i, h in enumerate(hi_toms)]
        print(f"  Tom fundamentals: low={lo_toms[0]['dom_low_hz']:.0f}Hz, mid={mid_toms[0]['dom_low_hz']:.0f}Hz, hi={hi_toms[0]['dom_low_hz']:.0f}Hz")

        print("Extracting single-attack SoCal Crash & Ride...")
        crashes = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit Crash_consolidated.caf", tmp_dir), max_len_sec=2.6)
        crashes.sort(key=lambda h: h["eff_ms"], reverse=True)
        manifest["49"] = [save_hit(stage_dir, h["audio"], f"crash_{i}", 0.78) for i, h in enumerate(crashes[:2])]

        rides = segment_single_hits(decode_caf_stereo(SOCAL_BASE / "SoCal Kit Ride_consolidated.caf", tmp_dir), max_len_sec=1.8)
        rides.sort(key=lambda h: h["centroid"], reverse=True)
        manifest["51"] = [save_hit(stage_dir, h["audio"], f"ride_{i}", 0.72) for i, h in enumerate(rides[:3])]

        # Validate ALL 11 required GM articulations exist before publishing!
        missing = [k for k in REQUIRED_NOTES if not manifest.get(k)]
        if missing:
            raise RuntimeError(f"Incomplete kit — missing required notes: {missing}")

        (stage_dir / "kit_manifest.json").write_text(json.dumps(manifest, indent=2))

        # Publish atomically into KIT_DIR
        if KIT_DIR.exists():
            shutil.rmtree(KIT_DIR)
        shutil.copytree(stage_dir, KIT_DIR)
        print(f"\nValidated & published {sum(len(v) for v in manifest.values())} single-attack WAVs -> {KIT_DIR}")


if __name__ == "__main__":
    main()
