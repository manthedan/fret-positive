"""Council-recommended Magenta RealTime 2 (mrt2_small) MLX streaming benchmark on Apple Silicon.

Measures:
  - Warmup time
  - Per-step frame latency (mean, p50, p95, p99, max) vs. the 40 ms real-time frame budget (25 Hz)
  - Real-time factor (RTF) over a sustained run
  - Mid-stream style prompt switch (testing texture/intensity switching)
  - Saves audible 48kHz stereo WAV to outputs/03_mrt2_small_funk_texture.wav
"""

from __future__ import annotations

import json
import time
from pathlib import Path
import numpy as np

from magenta_rt import MagentaRT2StdMlxfn
from magenta_rt.config import MUSICCOCA

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "outputs"


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    print("Loading MagentaRT2StdMlxfn(size='mrt2_small') on Apple Silicon MLX...")
    t_load0 = time.perf_counter()
    mrt = MagentaRT2StdMlxfn(
        size="mrt2_small",
        temperature=1.2,
        top_k=40,
        cfg_scales={"musiccoca": 3.0, "notes": 0.0, "drums": 1.0},
    )
    load_sec = time.perf_counter() - t_load0
    print(f"Model loaded in {load_sec:.2f}s")

    # Precompute two style embeddings (per GPT Astra 6.2's recommendation: precompute & swap at phrase boundaries!)
    t_emb0 = time.perf_counter()
    emb_sparse = mrt.embed_style("minimal funk Rhodes chords and warm bass pad, A minor, 125 bpm, no guitar", use_mapper=True)
    emb_drive = mrt.embed_style("energetic funky clavinet and punchy brass stabs, A minor, 125 bpm, no guitar", use_mapper=True)
    emb_ms = (time.perf_counter() - t_emb0) * 1000.0
    print(f"Precomputed 2 MusicCoCa style embeddings in {emb_ms:.1f} ms")

    # Warmup (25 frames = 1.0s) so MLX kernels & Metal pipelines are compiled
    print("Running 1.0s (25-frame) warmup...")
    t_w0 = time.perf_counter()
    _, state = mrt.generate(conditioning={MUSICCOCA.key: emb_sparse}, frames=25)
    warmup_sec = time.perf_counter() - t_w0
    print(f"Warmup finished in {warmup_sec:.2f}s")

    # Sustained streaming benchmark: 20 seconds (500 frames @ 25 Hz), stepping in 5-frame (200 ms) control chunks!
    # Switching style embedding cleanly at the 10-second midpoint!
    chunk_frames = 5      # 200 ms control chunk
    num_chunks = 60       # 12.0 seconds total (300 frames)
    chunk_times_ms: list[float] = []
    wav_chunks = []

    print(f"Streaming {num_chunks * chunk_frames} frames ({num_chunks * chunk_frames / 25.0:.1f}s) in {chunk_frames}-frame (200ms) chunks...")
    state = None
    t_stream0 = time.perf_counter()
    for i in range(num_chunks):
        emb = emb_sparse if i < (num_chunks // 2) else emb_drive
        c0 = time.perf_counter()
        wav_chunk, state = mrt.generate(
            conditioning={MUSICCOCA.key: emb},
            frames=chunk_frames,
            state=state,
        )
        elapsed_ms = (time.perf_counter() - c0) * 1000.0
        chunk_times_ms.append(elapsed_ms)
        wav_chunks.append(wav_chunk.samples)
    total_stream_sec = time.perf_counter() - t_stream0

    per_frame_ms = [c / chunk_frames for c in chunk_times_ms]
    audio_sec = (num_chunks * chunk_frames) / 25.0
    rtf = audio_sec / total_stream_sec
    overruns = sum(1 for ms in per_frame_ms if ms > 40.0)

    stats = {
        "model": "mrt2_small (230M, MLX .mlxfn)",
        "hardware": "Apple M5 Max (128GB)",
        "load_sec": round(load_sec, 2),
        "embed_2_prompts_ms": round(emb_ms, 1),
        "warmup_1s_sec": round(warmup_sec, 2),
        "stream_audio_sec": audio_sec,
        "stream_wall_sec": round(total_stream_sec, 2),
        "realtime_factor": round(rtf, 2),
        "frame_budget_ms": 40.0,
        "mean_ms_per_frame": round(float(np.mean(per_frame_ms)), 2),
        "p50_ms_per_frame": round(float(np.percentile(per_frame_ms, 50)), 2),
        "p95_ms_per_frame": round(float(np.percentile(per_frame_ms, 95)), 2),
        "p99_ms_per_frame": round(float(np.percentile(per_frame_ms, 99)), 2),
        "max_ms_per_frame": round(float(np.max(per_frame_ms)), 2),
        "chunk_overruns_over_40ms": overruns,
        "total_chunks": num_chunks,
    }
    print("\n=== MRT2 Small MLX Streaming Benchmark ===")
    print(json.dumps(stats, indent=2))

    # Concatenate and write stereo 48kHz WAV
    import soundfile as sf
    full_audio = np.concatenate(wav_chunks, axis=0)
    out_wav = OUT_DIR / "03_mrt2_small_funk_texture.wav"
    sf.write(out_wav, full_audio, 48000, subtype="PCM_16")
    (OUT_DIR / "mrt2_benchmark.json").write_text(json.dumps(stats, indent=2))
    print(f"Saved MRT2 sample audio -> {out_wav}")


if __name__ == "__main__":
    main()
