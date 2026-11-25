# Feature Map

A sitemap of everything a player can see or touch in Fret Positive, and where it lives in the source. Read it before
changing the GUI; update it in the same change when a view, control, shortcut or route state is added or removed.

Phases are the `StudioPhase` cases charted in [STATE_CHARTS.md](STATE_CHARTS.md). All GUI source is in
`live_jam/gui/`; the single source of UI truth is `JamStudioViewModel` (`JamStudioViewModel.swift`).

## Window layout

One window (`LiveJamApp.swift`, min 1040 x 700, default 1320 x 860, dark). Top to bottom in `JamStudioView`:

| Region | View (file) | Shown in | What it holds |
| --- | --- | --- | --- |
| Backdrop | `StageBackdrop` (StageViews) | always | venue-coloured light that breathes with the band |
| Top bar | `TopBar` (JamStudioView) | always | brand, venue tabs, audio route capsule, shortcuts button |
| Stage bar | `StageBar` (StageViews) | every phase except Solo Glow | lens switch, Solo Glow pill (idle), Grips toggle (Stage lens), Rec pill |
| Error banner | `JamStudioView.errorBanner` | when set | message, Open Microphone Settings, dismiss |
| Stage | `HeroStage`, `RousseauStageView` or `FretboardGlowView` | always | the active lens (next section) |
| Narration | `NarrationStrip` (StageViews) | band phases | what the band just did, elapsed / tempo / loop, band energy 1 to 3 |
| Chart | `ChartLane`, `BarEditor` (ChartViews) | band phases | the chord chart, bar by bar, with the playhead |
| Deck | `SetupRow`, `WarmupRow` or `CuePadRow` (DeckViews) | idle / warming up / jamming | setup, count-in guidance, cue pads |
| Band | `BandRow` (DeckViews) | band phases | five player strips: drums, bass, keys, horns, winds |
| Solo footer | `SoloFooter` (DeckViews) | Solo Glow | solo lens switch, Rec pill, Stop |

## Lenses

The lens decides what the stage draws. `P` cycles it; `JamStudioViewModel.stageVisualizer` is the one place that
maps phase and lens to a view.

| Lens | Picker label | View | Shows |
| --- | --- | --- | --- |
| `Stage` | Stage | `HeroStage` + `SoundholeView` | the soundhole pulsing on the beat, current and next chord, optional grip diagrams (`ChordGripView`) |
| `Piano Glow` | Piano | `RousseauStageView` | every note you play as a rising ribbon over a concert keyboard, with `GlowStageHeader` (chord, look-ahead, beat pips) |
| `Fretboard Glow` | Fretboard | `FretboardGlowView` | every note as a gem on a six-string neck, voiced by `GuitarFingeringMapper`; neck-zone readout; capo bar and ghost chord shape |
| `Solo Glow` | Solo Glow (S) | Piano Glow or Fretboard Glow, no band | guitar only: no count-in, no chart. `SoloChordTrail` lists the chords it heard and offers "Jam on these chords" |

Lens rules: the stage lens (`StageDisplayMode`) and the Solo Glow lens (`SoloVisualizerMode`) are separate settings and
never overwrite each other. While starting or calibrating, the stage always shows the soundhole.

## Controls

| Control | Where | Works in | Effect |
| --- | --- | --- | --- |
| Venue tabs: Orchestra, Funk, Blues, Neo-Soul | top bar, Venue menu | idle | `selectStyle`: loads that room's tempo, key, chart and players |
| Songbook | setup row (`PresetBook` popover), Venue menu | idle | `applyPreset`: six ready-made progressions |
| Tempo: minus, slider, plus, Tap | setup row | idle | 60 to 180 BPM |
| Key / Home chord tile | setup row (`KeyPicker` popover) | idle | built-in changes: pick the key. Custom chart: transpose every chord. Also holds the Capo row |
| Capo 0 to 7 | `KeyPicker` popover, Stage menu | any | a reading aid: grips and the fretboard move, the band stays in concert pitch |
| Chart bars | chart lane | idle | click a bar to edit, plus adds a bar, reset returns to the built-in changes |
| Type the chart | chart lane text field | idle | `C \| G/B \| Am7 \| F G`; `%` repeats a bar; an unparseable chart blocks Start |
| Learn song | setup row, or drop an audio file on the window | idle | on-device chord detection from a WAV / MP3 / M4A |
| Start / Stop | transport button, Jam menu | any | four clicks, then the band enters; Stop works everywhere |
| Cue pads: Nod, Breakdown, Shared Ending, Reset Riff | deck | jamming | `sendCue` to the band brain |
| Player strip: mute, solo, level | band row | any band phase | mute always silences; a solo silences everyone else; empty chairs (Standby) ignore both |
| Lens switch | stage bar, Stage menu | idle, counting in, jamming | Stage / Piano / Fretboard |
| Grips | stage bar (Stage lens), Stage menu | any | fret diagrams for the current and next chord |
| Rec pill | stage bar, solo footer, Jam menu | idle (arms); Solo Glow (restarts the take) | records each take to `~/Documents/FretPositiveSessions` |
| Solo Glow pill | stage bar | idle | enters Solo Glow |
| Audio route capsule | top bar | any | opens `AudioRoutePopover` |
| Shortcuts button | top bar | any | opens the shortcut sheet |

## Keyboard shortcuts

Installed in `LiveJamApp.installKeyboardShortcuts` (plain keys) and the app menus (Command keys). Plain keys are
ignored while a text field, sheet or panel has focus.

| Key | When | Action |
| --- | --- | --- |
| Space | idle | start the jam |
| Space, N | jamming | Nod: ask the band to answer |
| B | jamming | Breakdown |
| E | jamming | Shared Ending |
| R | jamming | Reset Riff |
| Esc | live, mic test, or shortcut sheet open | stop / close |
| 1 to 5 | band phases | mute a player, left to right |
| Shift 1 to 5 | band phases | solo a player |
| P | idle, jamming, Solo Glow | cycle the lens (Solo Glow: Piano / Fretboard) |
| S | idle | Solo Glow |
| T | idle | tap tempo |
| Up, Down | idle | tempo plus or minus 1 (Shift: 5) |
| G | any | grip diagrams on / off |
| ? or / | any | shortcut sheet |
| Cmd 1 to 4 | idle | switch venue |
| Cmd E | idle | type the chart |
| Cmd O | idle | learn chords from an audio file |
| Cmd K | idle | calibrate latency |
| Cmd R | idle | record sessions on / off |

## Popovers and sheets

| Surface | View | Opened by | Contents |
| --- | --- | --- | --- |
| `AudioRoutePopover` | JamStudioView | route capsule in the top bar | input mic list, input channel, system output, latency and Calibrate, Test Mic level, Speaker-Bleed Guard |
| Chart Editor | `BarEditor` popover and the chart text field (ChartViews) | click a bar, or Cmd E | root and quality pads per bar, Split bar / One chord, Remove; free-text chart with a live valid / invalid mark |
| Songbook | `PresetBook` (DeckViews) | Songbook tile | the six presets |
| Key / Capo | `KeyPicker` (DeckViews) | key tile | key or home-chord transpose, capo fret |
| Shortcuts | `ShortcutSheet` (JamStudioView) | `?`, the top-bar button, Jam menu | every key above, grouped: setting up, the band, while jamming, the stage |
| Debrief | `DebriefSheet` (JamStudioView) | automatically after a jam with at least one bar or note | pocket timing histogram, bars by role, answers and breakdowns, shared ending, Reveal in Finder |
| Microphone permission | system alert, then the error banner | first Start, Solo Glow, Calibrate or Test Mic | the banner offers Open Microphone Settings when access was denied |

## Hardware route states

The app re-reads the route on every device change and again at Start. All of this is `JamStudioViewModel`
(`refreshOutputDevice`, `selectInputDevice`, `selectInputChannel`) over `AudioEngine.swift`.

| State | Trigger | What the app does | Where the player sees it |
| --- | --- | --- | --- |
| `AirPods / BT Avoidance` | output is Bluetooth | never opens the Bluetooth mic (that would drop the headphones to call quality): picks the built-in or external mic instead; delays the band by the route estimate (about 145 ms) until calibrated | route capsule; "BT Safe" badge and the bypassed mic's name in the popover; latency shown with `~` |
| `Couch Mode / Speaker-Bleed Guard` | output is the Mac's speakers (auto-on when the route changes to them), or the toggle | raises the pick gate and trims the band so it cannot bleed into the mic | toggle in the popover and Jam menu; changeable in idle and Solo Glow, locked during a jam |
| `Multi-Channel Pinning` | the input device has more than one channel | Auto listens to the whole device; pinning `Ch N` listens to that one input of an interface | Input Channel picker in the popover (idle only) |
| `Calibration` | Calibrate Latency (Cmd K) | four clicks: measures noise floor, then your taps; stores gate and offset per route (output + input + channel) and reuses them whenever that route returns | popover: "N/4 hits matched", offset in ms; uncalibrated routes show "Route default" |
| Wired / built-in | anything else | 15 ms route default | "Wired, low-latency output." |
| Route change mid-take | the output or input device changes while live | stops cleanly (the take is saved), re-reads the route, returns to idle | caption "Audio route changed — stopped cleanly" |

## Sessions on disk

A recorded take is a folder in `~/Documents/FretPositiveSessions` (WAV plus JSON event logs). Launch repairs any WAV
left with an unfinished header by a crash. Packaging and what may ship are covered by
[LICENSING_AND_ASSETS.md](../LICENSING_AND_ASSETS.md).
