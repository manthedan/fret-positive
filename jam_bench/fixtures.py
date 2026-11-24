"""Fixture loader & builder for clean guitar test tracks (Apple Loops, local WAV/CAF, YouTube)."""

from __future__ import annotations

import subprocess
from pathlib import Path
import numpy as np
import soundfile as sf

SR = 48000
ROOT = Path(__file__).resolve().parent.parent
FIXTURES_DIR = ROOT / "fixtures"
APPLE_LOOPS = Path("/Library/Audio/Apple Loops/Apple")


def convert_to_wav_48k_mono(src: Path, dst: Path) -> Path:
    """Use macOS built-in afconvert to decode .caf/.m4a/.aif/.wav into 48 kHz mono float WAV."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "afconvert",
            "-f", "WAVE",
            "-d", "LEF32@48000",
            "-c", "1",
            str(src),
            str(dst),
        ],
        check=True,
    )
    return dst


def load_loop_mono(caf_path: Path, target_bars: int, bpm: float) -> np.ndarray:
    """Decode an Apple Loop and exact-length trim/pad it to target_bars at bpm."""
    tmp = FIXTURES_DIR / "_decoded" / f"{caf_path.stem}.wav"
    if not tmp.exists():
        convert_to_wav_48k_mono(caf_path, tmp)
    audio, sr = sf.read(tmp, dtype="float32")
    assert sr == SR
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    bar_samples = int(round((60.0 / bpm) * 4.0 * SR))
    target_samples = bar_samples * target_bars
    if len(audio) >= target_samples:
        audio = audio[:target_samples]
    else:
        audio = np.pad(audio, (0, target_samples - len(audio)))
    # Normalize gently to -14 dBFS RMS-ish peak safe level
    peak = np.max(np.abs(audio)) + 1e-8
    audio = audio * (0.75 / peak)
    return audio.astype(np.float32)


def fade_edges(x: np.ndarray, fade_ms: float = 12.0) -> np.ndarray:
    n = min(int(SR * fade_ms / 1000.0), len(x) // 4)
    if n <= 1:
        return x
    out = x.copy()
    ramp = np.linspace(0.0, 1.0, n, dtype=np.float32)
    out[:n] *= ramp
    out[-n:] *= ramp[::-1]
    return out


def build_realistic_funk_session() -> tuple[Path, dict]:
    """
    Build a cohesive 16-bar funk guitar jam fixture at 120.0 BPM in C Minor
    using ONE matched studio session family ('Drop the Funk': Wah Rhythm + Lead Guitar,
    both natively recorded in C minor at 120.00 BPM, 4/4).
    """
    bpm = 120.0
    bar_s = (60.0 / bpm) * 4.0  # exact 2.000 sec per bar
    bar_n = int(round(bar_s * SR))
    total_bars = 16
    session = np.zeros(bar_n * total_bars, dtype=np.float32)

    wah = load_loop_mono(APPLE_LOOPS / "09 Disco Funk/Drop the Funk Wah Guitar.caf", 2, bpm)
    lead = load_loop_mono(APPLE_LOOPS / "09 Disco Funk/Drop the Funk Lead Guitar.caf", 4, bpm)

    def place(bar_idx_0: int, clip: np.ndarray, gain: float = 1.0):
        start = bar_idx_0 * bar_n
        end = min(len(session), start + len(clip))
        session[start:end] += fade_edges(clip[: end - start], fade_ms=10.0) * gain

    # Bars 1-2 (idx 0-1): Clean 2-bar C-minor funk wah groove (intro)
    place(0, wah, gain=0.68)
    # Bars 3-4 (idx 2-3): Same 2-bar funk groove repeated stronger (establishes riff!)
    place(2, wah[:bar_n], gain=0.95)
    place(3, wah[:bar_n], gain=0.98)
    # Bar 5 (idx 4): Open space -> Drummer quotes syncopated accents on toms!
    # Bar 6 (idx 5): Re-entry with bar 2 of the wah groove
    place(5, wah[bar_n : 2 * bar_n], gain=0.90)
    # Bars 7-8 (idx 6-7): Matched C-minor Lead Solo (first 2 bars of the 4-bar studio solo)
    place(6, lead[: 2 * bar_n], gain=1.02)
    # Bar 9 (idx 8): Open space -> Rhodes quotes transposed C-Dorian lick + drums answer!
    # Bar 10 (idx 9): Second bar of silence -> Band drops to Hi-Hat Breakdown!
    # Bars 11-12 (idx 10-11): Slam back in on Beat 1 with full 2-bar wah groove!
    place(10, wah, gain=1.02)
    # Bars 13-14 (idx 12-13): Second half of the C-minor Lead Solo (bars 3-4 of studio solo)
    place(12, lead[2 * bar_n : 4 * bar_n], gain=1.02)
    # Bar 15 (idx 14): Open space -> Trading-2s Rhodes + Drum answer!
    # Bar 16 (idx 15): Clean single final hit on Beat 1 decaying smoothly -> Shared Cm9 Ending!
    hit_n = int(SR * 0.28)
    first_hit = wah[:hit_n].copy()
    tail_len = int(bar_n * 0.72)
    ring = np.zeros(tail_len, dtype=np.float32)
    ring[:hit_n] = first_hit
    grain = first_hit[int(SR * 0.08) : int(SR * 0.16)]
    g_win = np.hanning(len(grain)).astype(np.float32)
    pos = int(SR * 0.14)
    hop_g = len(grain) // 2
    while pos + len(grain) < tail_len:
        ring[pos : pos + len(grain)] += grain * g_win * 0.85
        pos += hop_g
    decay = np.exp(-np.linspace(0.0, 2.8, tail_len, dtype=np.float32))
    ring *= decay
    place(15, ring, gain=0.95)

    out_path = FIXTURES_DIR / "drop_the_funk_cm_120bpm.wav"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    sf.write(out_path, session, SR, subtype="PCM_16")
    meta = {
        "name": "drop_the_funk_cm_120bpm",
        "bpm": bpm,
        "key": "Cm",
        "root_midi": 36,  # C2 (with C3 octave punch)
        "bars": total_bars,
        "sections": [
            {"bars": "1-2", "label": "Clean C-Minor Funk Wah Intro"},
            {"bars": "3-4", "label": "Repeated Syncopated Riff (Call)"},
            {"bars": "5", "label": "Open Space (Drummer Riff Quote)"},
            {"bars": "6", "label": "Groove Re-entry"},
            {"bars": "7-8", "label": "C-Minor Lead Guitar Solo (Pt. 1)"},
            {"bars": "9", "label": "Open Space (Rhodes Lick Quote-Back)"},
            {"bars": "10", "label": "Silence Breakdown (Hi-Hat Only)"},
            {"bars": "11-12", "label": "Beat-1 Slam Back In"},
            {"bars": "13-14", "label": "C-Minor Lead Guitar Solo (Pt. 2)"},
            {"bars": "15", "label": "Open Space (Rhodes + Drum Answer)"},
            {"bars": "16", "label": "Held Chord Fade (Shared Cm9 Ending)"},
        ],
    }
    return out_path, meta


def build_alt_yoked_session() -> tuple[Path, dict]:
    """
    Build a DIFFERENT 16-bar take from the SAME C-minor 120 BPM family,
    with DIFFERENT dropout bars and shifted accents for the Council's yoked control test!
    """
    bpm = 120.0
    bar_n = int(round((60.0 / bpm) * 4.0 * SR))
    total_bars = 16
    session = np.zeros(bar_n * total_bars, dtype=np.float32)

    wah = load_loop_mono(APPLE_LOOPS / "09 Disco Funk/Drop the Funk Wah Guitar.caf", 2, bpm)
    lead = load_loop_mono(APPLE_LOOPS / "09 Disco Funk/Drop the Funk Lead Guitar.caf", 4, bpm)
    alt_wah = np.roll(wah[:bar_n], bar_n // 8)  # shifted by an 8th note

    def place(bar_idx_0: int, clip: np.ndarray, gain: float = 1.0):
        start = bar_idx_0 * bar_n
        end = min(len(session), start + len(clip))
        session[start:end] += fade_edges(clip[: end - start], fade_ms=10.0) * gain

    place(0, lead[: 2 * bar_n], gain=0.95)  # Loud lead right on bars 1-2
    # Bar 3 silent
    place(3, alt_wah, gain=0.90)
    place(4, alt_wah, gain=0.92)            # Plays right through Bar 5 (where Session A dropped out!)
    place(5, alt_wah, gain=0.88)
    # Bars 7-8 silent (where Session A soloed!)
    place(8, lead[: 2 * bar_n], gain=1.00)  # Plays loud right through Bars 9-10!
    # Bars 11-12 silent!
    place(12, wah, gain=0.85)
    place(14, lead[2 * bar_n : 4 * bar_n], gain=0.95)

    out_path = FIXTURES_DIR / "drop_the_funk_yoked_alt_120bpm.wav"
    sf.write(out_path, session, SR, subtype="PCM_16")
    return out_path, {"name": "drop_the_funk_yoked_alt_120bpm", "bpm": bpm, "key": "Cm", "root_midi": 36, "bars": total_bars}


def download_youtube_clip(url: str, name: str, start_sec: float = 0.0, duration_sec: float = 32.0) -> Path:
    """Optional helper: fetch audio from YouTube via yt-dlp and convert to 48kHz mono WAV."""
    raw_dir = FIXTURES_DIR / "_yt_raw"
    raw_dir.mkdir(parents=True, exist_ok=True)
    out_tpl = str(raw_dir / f"{name}.%(ext)s")
    subprocess.run(
        ["yt-dlp", "-f", "bestaudio", "-o", out_tpl, url],
        check=True,
    )
    matches = sorted(raw_dir.glob(f"{name}.*"))
    if not matches:
        raise FileNotFoundError(f"yt-dlp did not produce a file for {name}")
    wav_full = FIXTURES_DIR / f"{name}_full.wav"
    convert_to_wav_48k_mono(matches[0], wav_full)
    audio, sr = sf.read(wav_full, dtype="float32")
    s0 = int(start_sec * sr)
    s1 = int((start_sec + duration_sec) * sr)
    trimmed = audio[s0:s1]
    out_path = FIXTURES_DIR / f"{name}.wav"
    sf.write(out_path, trimmed, sr, subtype="PCM_16")
    return out_path


if __name__ == "__main__":
    p1, m1 = build_realistic_funk_session()
    p2, m2 = build_alt_yoked_session()
    print("Built fixtures:", p1, p2)
