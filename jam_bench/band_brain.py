"""Reactive Band Brain (Drums + Bass + Rhodes) implementing the Council-Hardened Design.

Key principles:
  1. Band owns the tempo grid (no circular tempo chasing).
  2. Subtle ADAM-style phase-correction micro-timing (±10ms max) for cooperative pocket.
  3. 4 intensity tiers switched at bar boundaries with audible beat-4 fills as telegraphs.
  4. 'Drummer Who Remembers Your Riff': quotes repeated syncopated guitar accents on toms
     during open space while kick & bass hold the groove.
  5. Silence breakdowns (thin to hi-hat), beat-1 slam re-entry, Rhodes lick quote-back
     after Lead bars, and shared ending detection.
  6. Hard scheduling deadlines: late decisions are dropped cleanly rather than landing late.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional
import numpy as np

from musical_ear import BarSummary, EarFrame

# General MIDI Drum Notes
KICK = 36
RIM = 37
SNARE = 38
HANDCLAP = 39
LOW_TOM = 43
CHH = 42       # Closed Hi-Hat
PEDAL_HH = 44
MID_TOM = 47
OHH = 46       # Open Hi-Hat
CRASH = 49
HI_TOM = 50
RIDE = 51

def dorian_pcs(root_midi: int) -> list[int]:
    r = root_midi % 12
    return [(r + interval) % 12 for interval in (0, 2, 3, 5, 7, 9, 10)]


def quantize_to_scale(midi_note: int, pcs: list[int]) -> int:
    best = midi_note
    best_dist = 99
    for delta in range(-2, 3):
        cand = midi_note + delta
        if (cand % 12) in pcs and abs(delta) < best_dist:
            best = cand
            best_dist = abs(delta)
    return best


@dataclass
class BandDecision:
    bar_idx: int
    tier: int
    mode: str                 # "groove" | "riff_quote" | "lick_answer" | "breakdown" | "slam_in" | "ending"
    reason: str
    phase_nudge_ms: float
    quoted_slots: list[int]
    quoted_lick: list[int]


class ReactiveBandBrain:
    """Bar-level + intra-bar causal arranger driven by CausalMusicalEar observations."""

    def __init__(self, bpm: float, total_bars: int, root_midi: int = 36, key_name: str = "Cm"):
        self.bpm = bpm
        self.total_bars = total_bars
        self.root_midi = root_midi  # e.g. C2=36, E2=40, A2=45
        self.key_name = key_name
        self.scale_pcs = dorian_pcs(root_midi)
        # Keys center octave (near C4=60..B4=71)
        self.keys_root = 60 + (root_midi % 12)
        if self.keys_root > 66:
            self.keys_root -= 12
        self.beat_sec = 60.0 / bpm
        self.bar_sec = self.beat_sec * 4.0
        self.slot16_sec = self.beat_sec / 4.0

        self.events: list[dict] = []
        self.decisions: list[BandDecision] = []

        # Band state
        self.current_tier = 1
        self.prev_tier = 1
        self.consecutive_high_bars = 0
        self.in_breakdown = False
        self.phase_nudge_ms = 0.0

        # Memory of player's distinctive riff & lead lick
        self.remembered_riff: Optional[list[float]] = None
        self.riff_confirmed = False
        self.riff_bars_ago = 99
        self.last_lead_lick: list[tuple[int, int, float]] = []
        self.lick_bars_ago = 99

        # Intra-bar live state (allows mid-bar space detection & beat-1 slam re-entry!)
        self._bar_started_silent_frames = 0
        self._bar_active_frames = 0
        self._bar_scheduled: set[int] = set()
        self._pending_fill_bar: Optional[int] = None

    def _add(self, track: str, time_sec: float, note: int, vel: int, dur_sec: float, nudge_ms: float = 0.0):
        t = max(0.0, time_sec + nudge_ms / 1000.0)
        v = int(np.clip(vel, 15, 127))
        self.events.append({
            "track": track,
            "time_sec": round(t, 5),
            "note": int(note),
            "vel": v,
            "dur_sec": round(max(0.04, dur_sec), 5),
        })

    def schedule_opening_bar(self):
        """Bar 0 starts with a crisp Tier 1 groove (count-in pocket) before Ear has a full bar."""
        self._emit_bar_events(bar_idx=0, tier=1, mode="groove", reason="Opening pocket (Band owns clock)")
        self._bar_scheduled.add(0)

    def on_bar_complete(self, summary: BarSummary, next_bar_idx: int):
        """Called causally at the boundary between summary.bar_idx and next_bar_idx."""
        if next_bar_idx >= self.total_bars:
            return

        # 1) Update subtle ADAM phase-correction micro-timing (gain=0.25, capped ±10ms)
        if summary.onset_count >= 3 and summary.dominant_role != "silent":
            target_nudge = float(np.clip(summary.mean_offset_ms * 0.25, -10.0, 10.0))
            self.phase_nudge_ms = 0.5 * self.phase_nudge_ms + 0.5 * target_nudge
        else:
            self.phase_nudge_ms *= 0.6

        # 2) Update riff memory & lead lick memory
        self.riff_bars_ago += 1
        self.lick_bars_ago += 1

        strong_slots = [i for i, a in enumerate(summary.accents) if a >= 0.30]
        if summary.dominant_role != "silent" and 3 <= len(strong_slots) <= 13:
            if summary.riff_similarity_prev >= 0.62:
                self.remembered_riff = list(summary.accents)
                self.riff_confirmed = True
                self.riff_bars_ago = 0
            elif self.remembered_riff is None or self.riff_bars_ago >= 3:
                self.remembered_riff = list(summary.accents)
                self.riff_confirmed = False
                self.riff_bars_ago = 0

        if summary.dominant_role == "lead" and len(summary.lick_notes) >= 2:
            self.last_lead_lick = list(summary.lick_notes)
            self.lick_bars_ago = 0

        # 3) Decide next bar's musical state based on what just happened (causal!)
        # Note: we also check intra-bar silence early in next_bar_idx (within beat 1)
        # for space/quote-back and slam re-entry!
        prev_tier = self.current_tier
        tier = self.current_tier
        mode = "groove"
        reason = f"role={summary.dominant_role}, E={summary.mean_energy:.3f}, onsets={summary.onset_count}"

        if summary.dominant_role == "silent":
            tier = 0
            mode = "breakdown"
            self.in_breakdown = True
            self.consecutive_high_bars = 0
            reason = "Guitar dropped out -> thinning to hi-hat breakdown"
        else:
            if self.in_breakdown:
                tier = 3 if summary.mean_energy > 0.085 else 2
                mode = "slam_in"
                self.in_breakdown = False
                reason = "Guitar re-entered after silence -> slamming back on beat 1!"
            elif summary.dominant_role == "lead" or summary.mean_energy > 0.095:
                tier = 3
                self.consecutive_high_bars += 1
                # Anti-ratchet arc: pull back slightly if pinned at max for 4+ bars
                if self.consecutive_high_bars >= 4:
                    tier = 2
                    self.consecutive_high_bars = 0
                    reason = "Anti-ratchet arc: pulling back to Tier 2 to create breathing room"
                else:
                    reason = f"High energy / Lead solo (E={summary.mean_energy:.3f}) -> Tier 3 driving support"
            elif summary.mean_energy > 0.048 or summary.onset_count >= 5:
                tier = 2
                self.consecutive_high_bars = 0
                reason = f"Active funk comping (onsets={summary.onset_count}) -> Tier 2 full pocket"
            else:
                tier = 1
                self.consecutive_high_bars = 0
                reason = f"Gentle comping (E={summary.mean_energy:.3f}) -> Tier 1 sparse pocket"

        self.prev_tier = prev_tier
        self.current_tier = tier

        # Defer scheduling of next_bar_idx slightly? NO — Beat 1 must fire AT bar boundary!
        # So we emit Beat 1 immediately (or with slam/fill), and allow an intra-bar response
        # decision at Beat 1.5 (after 240ms) if the player leaves space for a riff quote or ending!
        self._emit_bar_events(bar_idx=next_bar_idx, tier=tier, mode=mode, reason=reason, defer_response_beats=True)
        self._bar_scheduled.add(next_bar_idx)

    def on_frame(self, ef: EarFrame):
        """Causal intra-bar check: detects early-bar space (riff quote / lick answer),
        beat-1 re-entry slam during breakdown, and held-chord shared ending!"""
        bar_idx = ef.bar_idx
        if bar_idx == 0 or bar_idx >= self.total_bars:
            return

        # Reset intra-bar counters on beat 0
        if ef.beat_in_bar < 0.08:
            self._bar_started_silent_frames = 0
            self._bar_active_frames = 0
            self._bar_early_onsets = 0
            self._bar_decided_mid = False
            self._bar_ending_fired = False

        if ef.is_silent:
            self._bar_started_silent_frames += 1
        else:
            self._bar_active_frames += 1
        if ef.onset and ef.beat_in_bar < 0.75:
            self._bar_early_onsets = getattr(self, "_bar_early_onsets", 0) + 1

        # A) Early Re-entry Slam! If we were in a silence breakdown (Tier 0) and the guitarist
        # jumps back in right on Beat 1 (within first 120ms), immediately bring in Crash + Full Band!
        if (
            self.decisions
            and self.decisions[-1].bar_idx == bar_idx
            and self.decisions[-1].mode == "breakdown"
            and ef.onset
            and ef.beat_in_bar < 0.35
            and not getattr(self, "_bar_decided_mid", False)
        ):
            self._bar_decided_mid = True
            self.in_breakdown = False
            self.current_tier = 3
            bar_t0 = bar_idx * self.bar_sec
            # Schedule beat 1.5 pickup + full beats 2-4 slam!
            self._add("drums", bar_t0 + 1.0 * self.beat_sec, CRASH, 112, 0.9)
            self._emit_groove_slice(bar_idx, tier=3, start_slot=4, end_slot=16)
            self.decisions[-1].mode = "slam_in"
            self.decisions[-1].tier = 3
            self.decisions[-1].reason = f"Mid-bar pickup detected at beat {ef.beat_in_bar:.2f} -> slammed back in!"
            return

        # B) Mid-bar Space Detection (at Beat 0.75 = ~360ms into bar):
        # If the guitarist left open space right after a remembered riff or lead lick,
        # schedule a Riff Quote (toms!) or Lick Answer (Rhodes + toms!) for Beats 2-4!
        # Hard scheduling deadline: must decide before slot 4 (Beat 2 = 480ms), giving >=120ms headroom!
        if 0.65 <= ef.beat_in_bar <= 0.85 and not getattr(self, "_bar_decided_mid", False):
            self._bar_decided_mid = True
            bar_t0 = bar_idx * self.bar_sec
            # Ignore brief ring-out tail from previous bar: space means >=12 silent frames AND zero new picks!
            player_left_space = (
                self._bar_started_silent_frames >= 12
                and getattr(self, "_bar_early_onsets", 0) == 0
            )

            if player_left_space and self.lick_bars_ago <= 1 and len(self.last_lead_lick) >= 2:
                # Trading 4s / 2s Lick Quote-Back (Rhodes melody answer + Tom accents!)
                quoted_slots, quoted_lick = self._emit_lick_and_riff_answer(bar_idx)
                self.lick_bars_ago = 99
                self.riff_bars_ago = 99
                self.decisions[-1].mode = "lick_answer"
                self.decisions[-1].quoted_slots = quoted_slots
                self.decisions[-1].quoted_lick = quoted_lick
                self.decisions[-1].reason = (
                    f"Space after Lead call -> Rhodes quoted {len(quoted_lick)} notes + drums answered!"
                )
            elif player_left_space and self.remembered_riff is not None and self.riff_bars_ago <= 1:
                # GPT Astra 6.2's MVP: Drummer quotes guitarist's syncopated accents on toms!
                quoted_slots = self._emit_drummer_riff_quote(bar_idx, self.remembered_riff)
                self.riff_bars_ago = 99
                self.decisions[-1].mode = "riff_quote"
                self.decisions[-1].quoted_slots = quoted_slots
                self.decisions[-1].reason = (
                    f"Space after {'confirmed ' if self.riff_confirmed else ''}riff -> "
                    f"Drummer quoted accents on slots {quoted_slots} (toms) while bass held pocket!"
                )
            elif player_left_space:
                # Pure silence without a recent riff -> thin to Breakdown hi-hat for beats 2-4!
                self._emit_breakdown_slice(bar_idx, start_slot=4, end_slot=16)
                self.in_breakdown = True
                self.current_tier = 0
                self.decisions[-1].mode = "breakdown"
                self.decisions[-1].tier = 0
                self.decisions[-1].reason = "Open space detected -> dropped to hi-hat breakdown"
            else:
                # Player is still playing! Emit normal beats 2-4 groove (+ audible fill if high energy)
                self._emit_groove_slice(bar_idx, tier=self.current_tier, start_slot=4, end_slot=16)

        # C) Shared Ending Detection (final bar: beat-1 hit followed by held sustain / decay with no new picks):
        if (
            bar_idx == self.total_bars - 1
            and 1.35 <= ef.beat_in_bar <= 2.20
            and ef.is_held_sustain
            and not getattr(self, "_bar_ending_fired", False)
        ):
            self._bar_ending_fired = True
            bar_t0 = bar_idx * self.bar_sec
            # Remove events scheduled after beat 2.5 in final bar so the band stops cleanly together!
            cutoff = bar_t0 + 2.4 * self.beat_sec
            self.events = [e for e in self.events if e["time_sec"] < cutoff]
            # Shared final hit on Beat 3 (syncopated funk button ending!)
            end_t = bar_t0 + 2.5 * self.beat_sec
            self._add("drums", end_t, KICK, 118, 0.3)
            self._add("drums", end_t, SNARE, 115, 0.25)
            self._add("drums", end_t, CRASH, 118, 1.4)
            self._add("bass", end_t, self.root_midi, 115, 1.1)
            self._add("bass", end_t, self.root_midi + 12, 92, 1.1)
            kr = self.keys_root
            for interval in [0, 3, 7, 10, 14]:  # min9 final chord!
                self._add("keys", end_t, kr + interval, 88, 1.3)
            self.decisions[-1].mode = "ending"
            self.decisions[-1].reason = f"Held final chord sustain detected -> executed shared {self.key_name}9 band ending!"

    def _emit_bar_events(
        self,
        bar_idx: int,
        tier: int,
        mode: str,
        reason: str,
        defer_response_beats: bool = False,
    ):
        bar_t0 = bar_idx * self.bar_sec
        if mode == "slam_in":
            self._add("drums", bar_t0, CRASH, 116, 1.0)
            self._add("drums", bar_t0, KICK, 120, 0.22)
        elif tier >= 2 and self.prev_tier < tier:
            self._add("drums", bar_t0, CRASH, 102, 0.8)

        end_slot = 4 if defer_response_beats else 16
        if mode == "breakdown" or tier == 0:
            self._emit_breakdown_slice(bar_idx, start_slot=0, end_slot=end_slot)
        else:
            self._emit_groove_slice(bar_idx, tier=tier, start_slot=0, end_slot=end_slot)

        self.decisions.append(
            BandDecision(
                bar_idx=bar_idx,
                tier=tier,
                mode=mode,
                reason=reason,
                phase_nudge_ms=round(self.phase_nudge_ms, 2),
                quoted_slots=[],
                quoted_lick=[],
            )
        )

    def _emit_breakdown_slice(self, bar_idx: int, start_slot: int, end_slot: int):
        """Tier 0: minimal crisp hi-hat pulse keeping time rock-solid while player rests."""
        bar_t0 = bar_idx * self.bar_sec
        for s in range(start_slot, end_slot):
            t = bar_t0 + s * self.slot16_sec
            if s % 4 == 0:
                self._add("drums", t, CHH, 68, 0.08, self.phase_nudge_ms)
            elif s % 4 == 2:
                self._add("drums", t, PEDAL_HH, 54, 0.08, self.phase_nudge_ms)

    def _emit_groove_slice(self, bar_idx: int, tier: int, start_slot: int, end_slot: int):
        """Sample-accurate funk trio pocket (drums + A-Dorian bass + Rhodes)."""
        if tier <= 0:
            self._emit_breakdown_slice(bar_idx, start_slot=start_slot, end_slot=end_slot)
            return
        bar_t0 = bar_idx * self.bar_sec
        nudge = self.phase_nudge_ms

        r = self.root_midi
        kr = self.keys_root
        # 2-bar Dorian funk vamp (i7 on even-index bars -> IV7 on odd-index bars, e.g., Cm7 -> F7)
        is_iv = (bar_idx % 2 == 1)
        br = r + 5 if is_iv else r
        # Smooth voice-leading: Cm7 = [C, Eb, G, Bb], F7 = [C, Eb, F, A]
        chord_a = [kr, kr + 3, kr + 5, kr + 9] if is_iv else [kr, kr + 3, kr + 7, kr + 10]
        chord_b = [kr + 2, kr + 5, kr + 9, kr + 12] if is_iv else [kr, kr + 3, kr + 7, kr + 12]

        # Kick / Snare / Hat templates by tier (transposed cleanly to self.root_midi Dorian!)
        if tier == 1:
            kicks = {0: 94, 10: 82}
            snares = {4: (RIM, 86), 12: (RIM, 88)}
            hats = {s: (CHH, 62 if s % 4 == 0 else 44) for s in range(0, 16, 2)}
            bass_pat = [(0, br + 12, 90, 0.40), (0, br, 86, 0.40), (10, br + 10, 82, 0.24), (12, br + 12, 86, 0.32)]
            keys_pat = [(0, chord_a, 58, 0.42)]
        elif tier == 2:
            kicks = {0: 108, 7: 84, 10: 102}
            snares = {4: (SNARE, 104), 9: (SNARE, 46), 12: (SNARE, 108), 15: (SNARE, 50)}
            hats = {s: (OHH if s == 14 else CHH, 78 if s % 4 == 0 else (58 if s % 2 == 0 else 38)) for s in range(16)}
            bass_pat = [
                (0, br, 106, 0.22), (0, br + 12, 76, 0.16), (3, br + 12, 82, 0.14), (6, br + 3 if not is_iv else br + 4, 92, 0.18),
                (8, br + 5 if not is_iv else br + 7, 96, 0.20), (10, br + 12, 96, 0.18), (12, br + 7, 98, 0.22), (14, br + 10, 90, 0.16),
            ]
            keys_pat = [
                (0, chord_a, 68, 0.20),
                (6, chord_b, 62, 0.18),
                (10, chord_a, 66, 0.22),
            ]
        else:  # Tier 3: Driving peak / solo support
            kicks = {0: 116, 3: 88, 7: 92, 10: 110, 14: 90}
            snares = {4: (SNARE, 114), 9: (SNARE, 58), 12: (SNARE, 118), 15: (SNARE, 68)}
            hats = {s: (RIDE if s % 2 == 0 else CHH, 88 if s % 4 == 0 else 64) for s in range(16)}
            bass_pat = [
                (0, br, 112, 0.22), (2, br + 12, 92, 0.14), (3, br + 12, 88, 0.14),
                (6, br + 3 if not is_iv else br + 4, 100, 0.18), (8, br + 5 if not is_iv else br + 7, 104, 0.20), (10, br + 7, 104, 0.18),
                (12, br + 10, 108, 0.18), (14, br + 9, 96, 0.14), (15, br + 7, 92, 0.12),
            ]
            keys_pat = [
                (0, chord_a, 74, 0.36),
                (6, chord_b, 68, 0.20),
                (11, chord_a, 72, 0.28),
            ]

        # Audible fill telegraph on Beat 4 of every 4th bar (or Tier 3 peak bars)
        do_fill = (tier >= 2) and ((bar_idx % 4 == 3) or (tier == 3 and bar_idx % 2 == 1))

        for s in range(start_slot, end_slot):
            t = bar_t0 + s * self.slot16_sec
            if do_fill and s >= 12:
                # Crisp tom/snare turnaround fill leading cleanly into next bar's Beat 1!
                fill_map = {12: (SNARE, 112), 13: (HI_TOM, 98), 14: (MID_TOM, 104), 15: (LOW_TOM, 112)}
                note, vel = fill_map[s]
                self._add("drums", t, note, vel, 0.15, nudge)
                if s == 14:
                    self._add("drums", t, OHH, 82, 0.22, nudge)
                continue

            if s in kicks:
                self._add("drums", t, KICK, kicks[s], 0.18, 0.0)  # Kick stays dead-on clock!
            if s in snares:
                sn_note, sn_vel = snares[s]
                self._add("drums", t, sn_note, sn_vel, 0.14, nudge)
            if s in hats:
                h_note, h_vel = hats[s]
                self._add("drums", t, h_note, h_vel, 0.09 if h_note == CHH else 0.25, nudge)

        for s, note, vel, dur in bass_pat:
            if start_slot <= s < end_slot:
                self._add("bass", bar_t0 + s * self.slot16_sec, note, vel, dur, 0.0)

        for s, chord, vel, dur in keys_pat:
            if start_slot <= s < end_slot:
                for n in chord:
                    self._add("keys", bar_t0 + s * self.slot16_sec, n, vel, dur, nudge * 0.5)

    def _emit_drummer_riff_quote(self, bar_idx: int, riff_accents: list[float]) -> list[int]:
        """Quote the guitarist's exact syncopated 16th-note accents on toms + snare (slots 4..15)
        while kick & bass keep the pocket grounded!"""
        bar_t0 = bar_idx * self.bar_sec
        nudge = self.phase_nudge_ms

        # Keep anchor bass & kick pulse so the groove NEVER gets lost
        r = self.root_midi
        self._add("drums", bar_t0 + 8 * self.slot16_sec, KICK, 96, 0.18)
        self._add("bass", bar_t0 + 4 * self.slot16_sec, r + 12, 92, 0.32)
        self._add("bass", bar_t0 + 10 * self.slot16_sec, r + 3, 90, 0.24)
        self._add("bass", bar_t0 + 12 * self.slot16_sec, r + 5, 94, 0.32)

        # Pick strongest rhythmic slots from the guitarist's riff (map slots 0..11 -> response slots 4..15)
        tom_cycle = [HI_TOM, MID_TOM, SNARE, LOW_TOM]
        quoted: list[int] = []
        # Use direct beat-relative slots 4..15 if they have accents, else map slots 0..11 forward
        active_direct = [s for s in range(4, 16) if riff_accents[s] >= 0.28]
        if len(active_direct) >= 2:
            target_slots = active_direct
        else:
            target_slots = [min(15, s + 4) for s in range(12) if riff_accents[s] >= 0.28]
        if not target_slots:
            target_slots = [4, 7, 10, 12, 14]

        for idx, s in enumerate(target_slots):
            strength = riff_accents[s] if riff_accents[s] >= 0.25 else riff_accents[max(0, s - 4)]
            vel = int(np.clip(86 + strength * 36, 86, 122))
            drum_note = tom_cycle[idx % len(tom_cycle)]
            self._add("drums", bar_t0 + s * self.slot16_sec, drum_note, vel, 0.16, nudge)
            quoted.append(s)

        # Keep quiet pedal hi-hat on quarter beats for pulse
        for s in [4, 8, 12]:
            self._add("drums", bar_t0 + s * self.slot16_sec, PEDAL_HH, 64, 0.08, nudge)
        return quoted

    def _emit_lick_and_riff_answer(self, bar_idx: int) -> tuple[list[int], list[int]]:
        """Trading 4s / 2s answer: Rhodes quotes back a transposed variation of the player's
        YIN-tracked melody, while the drummer lightly answers the rhythm!"""
        bar_t0 = bar_idx * self.bar_sec
        quoted_slots = self._emit_drummer_riff_quote(
            bar_idx,
            self.remembered_riff if self.remembered_riff else [0.5 if i in (4, 7, 10, 14) else 0.0 for i in range(16)],
        )
        # Transpose player's lick up a diatonic 3rd (+3/+4 semitones quantized to A Dorian) in Rhodes register
        quoted_notes: list[int] = []
        seen_slots: set[int] = set()
        for slot16, midi_p, strength in self.last_lead_lick[:8]:
            resp_slot = slot16 if slot16 >= 4 else (slot16 + 4)
            if resp_slot >= 16 or resp_slot in seen_slots:
                continue
            seen_slots.add(resp_slot)
            # Bring into warm Rhodes register (C4=60 .. C6=84) and shift up a musical 3rd!
            note = midi_p + 3
            while note < 60:
                note += 12
            while note > 81:
                note -= 12
            note = quantize_to_scale(note, self.scale_pcs)
            vel = int(np.clip(78 + strength * 30, 78, 112))
            t = bar_t0 + resp_slot * self.slot16_sec
            self._add("keys", t, note, vel, 0.24)
            # Add warm lower harmony (a 6th below in scale) for Rhodes fullness
            harm = quantize_to_scale(note - 9, self.scale_pcs)
            self._add("keys", t, harm, int(vel * 0.72), 0.24)
            quoted_notes.append(note)
        return quoted_slots, quoted_notes
