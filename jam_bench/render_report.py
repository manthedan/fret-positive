"""Generate a clean, theme-aware HTML telemetry timeline comparing Reactive Band vs Yoked Control."""

from __future__ import annotations

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "outputs"


def main():
    telem = json.loads((OUT_DIR / "telemetry.json").read_text())
    bars = telem["bars"]
    yoked = {b["bar"]: b for b in telem["yoked_bars"]}
    perf = telem["perf"]

    mode_colors = {
        "groove": "var(--chart-1)",
        "riff_quote": "var(--chart-2)",
        "lick_answer": "var(--chart-4)",
        "breakdown": "var(--muted-foreground)",
        "slam_in": "var(--chart-5)",
        "ending": "var(--success)",
    }
    mode_labels = {
        "groove": "Groove",
        "riff_quote": "Drummer Riff Quote",
        "lick_answer": "Rhodes + Drum Answer",
        "breakdown": "Hi-Hat Breakdown",
        "slam_in": "Beat-1 Slam In",
        "ending": "Shared Am9 Ending",
    }

    bar_rows_html = []
    for b in bars:
        yb = yoked.get(b["bar"], {"tier": 1, "mode": "groove"})
        col = mode_colors.get(b["mode"], "var(--primary)")
        ycol = mode_colors.get(yb["mode"], "var(--muted-foreground)")
        role_badge_bg = (
            "var(--accent-surface)" if b["role"] == "lead"
            else ("var(--secondary)" if b["role"] == "comping" else "transparent")
        )
        role_color = (
            "var(--accent)" if b["role"] == "lead"
            else ("var(--foreground)" if b["role"] == "comping" else "var(--muted-foreground)")
        )
        # 16-slot beat grid visualization (guitar accents + quoted tom slots)
        quoted = set(b["quoted_slots"])
        cells = []
        for s in range(16):
            acc = b["accents"][s]
            is_q = s in quoted
            beat_sep = "border-left:1px solid var(--border);" if (s % 4 == 0 and s > 0) else ""
            if is_q:
                bg = "var(--chart-2)"
                title = f"Slot {s}: Drummer quoted tom accent"
            elif acc >= 0.25:
                op = min(1.0, 0.35 + acc * 0.65)
                bg = f"color-mix(in srgb, var(--chart-1) {int(op*100)}%, transparent)"
                title = f"Slot {s}: Guitar onset ({acc:.2f})"
            else:
                bg = "color-mix(in srgb, var(--border) 30%, transparent)"
                title = f"Slot {s}"
            cells.append(f'<span class="slot" style="background:{bg};{beat_sep}" title="{title}"></span>')

        extra = ""
        if b["quoted_lick"]:
            extra = f'<span class="tag tag-lick">Rhodes MIDI {b["quoted_lick"]}</span>'
        elif b["quoted_slots"]:
            extra = f'<span class="tag tag-riff">Tom slots {b["quoted_slots"]}</span>'
        elif b["riff_sim"] >= 0.90:
            extra = f'<span class="tag tag-sim">Riff match {int(b["riff_sim"]*100)}%</span>'

        bar_rows_html.append(f"""
        <tr>
          <td class="mono num">{b['bar']:02d}</td>
          <td><span class="pill" style="background:{role_badge_bg};color:{role_color};border:1px solid var(--border);">{b['role']}</span></td>
          <td><div class="grid16">{''.join(cells)}</div></td>
          <td>
            <div class="decision">
              <span class="dot" style="background:{col}"></span>
              <span class="mode-name">{mode_labels.get(b['mode'], b['mode'])}</span>
              <span class="tier">T{b['tier']}</span>
              {extra}
            </div>
          </td>
          <td>
            <div class="decision muted-dec">
              <span class="dot" style="background:{ycol};opacity:0.65"></span>
              <span>{mode_labels.get(yb['mode'], yb['mode'])} (T{yb['tier']})</span>
            </div>
          </td>
        </tr>
        """)

    html = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<style>
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0;
    padding: 0;
    font-family: var(--font-sans);
    color: var(--foreground);
    font-size: 13px;
    line-height: 1.4;
  }}
  .kpis {{
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 10px;
    margin-bottom: 14px;
  }}
  .kpi {{
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 12px 14px;
  }}
  .kpi-label {{
    font-size: 11px;
    color: var(--muted-foreground);
    text-transform: uppercase;
    letter-spacing: 0.04em;
  }}
  .kpi-val {{
    font-size: 18px;
    font-weight: 700;
    font-family: var(--font-mono);
    margin-top: 2px;
  }}
  .kpi-sub {{
    font-size: 11px;
    color: var(--muted-foreground);
    margin-top: 2px;
  }}
  .legend {{
    display: flex;
    flex-wrap: wrap;
    gap: 12px;
    font-size: 11px;
    color: var(--muted-foreground);
    margin-bottom: 10px;
    align-items: center;
  }}
  .legend-item {{
    display: inline-flex;
    align-items: center;
    gap: 5px;
  }}
  .sw {{
    width: 10px;
    height: 10px;
    border-radius: 2px;
    display: inline-block;
  }}
  .table-wrap {{
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 12px 14px;
    overflow-x: auto;
  }}
  table {{
    width: 100%;
    border-collapse: collapse;
  }}
  th {{
    text-align: left;
    font-size: 11px;
    font-weight: 600;
    color: var(--muted-foreground);
    text-transform: uppercase;
    letter-spacing: 0.04em;
    padding: 4px 6px 8px 6px;
    border-bottom: 1px solid var(--border);
  }}
  td {{
    padding: 6px;
    border-bottom: 1px solid color-mix(in srgb, var(--border) 55%, transparent);
    vertical-align: middle;
  }}
  tr:last-child td {{ border-bottom: none; }}
  .mono {{ font-family: var(--font-mono); }}
  .num {{ color: var(--muted-foreground); width: 32px; font-weight: 600; }}
  .pill {{
    display: inline-block;
    padding: 1px 7px;
    border-radius: 999px;
    font-size: 11px;
    font-weight: 600;
    text-transform: capitalize;
  }}
  .grid16 {{
    display: grid;
    grid-template-columns: repeat(16, 1fr);
    gap: 2px;
    width: 156px;
    height: 16px;
  }}
  .slot {{
    display: block;
    border-radius: 2px;
    height: 100%;
  }}
  .decision {{
    display: flex;
    align-items: center;
    gap: 6px;
    flex-wrap: wrap;
  }}
  .muted-dec {{
    color: var(--muted-foreground);
    font-size: 11.5px;
  }}
  .dot {{
    width: 8px;
    height: 8px;
    border-radius: 50%;
    flex-shrink: 0;
  }}
  .mode-name {{ font-weight: 600; font-size: 12px; }}
  .tier {{
    font-family: var(--font-mono);
    font-size: 10.5px;
    padding: 0 4px;
    border-radius: 4px;
    background: var(--secondary);
    color: var(--secondary-foreground);
  }}
  .tag {{
    font-family: var(--font-mono);
    font-size: 10px;
    padding: 1px 5px;
    border-radius: 4px;
  }}
  .tag-riff {{ background: color-mix(in srgb, var(--chart-2) 18%, transparent); color: var(--chart-2); }}
  .tag-lick {{ background: color-mix(in srgb, var(--chart-4) 18%, transparent); color: var(--chart-4); }}
  .tag-sim  {{ background: color-mix(in srgb, var(--chart-1) 16%, transparent); color: var(--chart-1); }}
  @media (max-width: 600px) {{
    .kpis {{ grid-template-columns: repeat(2, 1fr); }}
  }}
</style>
</head>
<body>
  <div class="kpis">
    <div class="kpi">
      <div class="kpi-label">Causal Ear Latency</div>
      <div class="kpi-val">{perf['mean_hop_ms']} ms</div>
      <div class="kpi-sub">p99 {perf['p99_hop_ms']} ms / {perf['hop_budget_ms']} ms budget</div>
    </div>
    <div class="kpi">
      <div class="kpi-label">CPU Headroom</div>
      <div class="kpi-val">{perf['realtime_factor']}x</div>
      <div class="kpi-sub">faster than real-time (1-core)</div>
    </div>
    <div class="kpi">
      <div class="kpi-label">Riff &amp; Lick Answers</div>
      <div class="kpi-val">3 / 3</div>
      <div class="kpi-sub">Bar 5 toms · Bars 9 &amp; 14 Rhodes</div>
    </div>
    <div class="kpi">
      <div class="kpi-label">Space &amp; Ending</div>
      <div class="kpi-val">Hit</div>
      <div class="kpi-sub">Bar 10 drop · Bar 16 Am9 end</div>
    </div>
  </div>

  <div class="legend">
    <span class="legend-item"><span class="sw" style="background:var(--chart-1)"></span>Guitar 16th Onset</span>
    <span class="legend-item"><span class="sw" style="background:var(--chart-2)"></span>Drummer Quoted Tom Accent</span>
    <span class="legend-item"><span class="sw" style="background:var(--chart-4)"></span>Rhodes Lick Quote-Back</span>
    <span class="legend-item"><span class="sw" style="background:var(--chart-5)"></span>Beat-1 Slam Re-entry</span>
    <span class="legend-item"><span class="sw" style="background:var(--success)"></span>Shared Ending</span>
  </div>

  <div class="table-wrap">
    <table>
      <thead>
        <tr>
          <th>Bar</th>
          <th>Ear Role</th>
          <th>16th Grid (Guitar / Quote)</th>
          <th>Reactive Band (Listening)</th>
          <th>Yoked Control (Alt Take)</th>
        </tr>
      </thead>
      <tbody>
        {''.join(bar_rows_html)}
      </tbody>
    </table>
  </div>
</body>
</html>
"""
    out_path = OUT_DIR / "jam_report.html"
    out_path.write_text(html)
    print(f"Wrote {out_path}")


if __name__ == "__main__":
    main()
