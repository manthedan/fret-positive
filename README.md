<p align="center">
  <img src="docs/media/icon.png" width="120" alt="Fret Positive app icon: a guitar soundhole with a beat ring around it">
</p>

<h1 align="center">Fret Positive</h1>

<p align="center"><em>Play guitar. The band follows.</em></p>

<p align="center">
  <img alt="macOS 15 or later" src="https://img.shields.io/badge/macOS-15%2B-1e120e?logo=apple&logoColor=fccc7a&labelColor=1e120e&color=3a2a20">
  <img alt="Written in Swift" src="https://img.shields.io/badge/Swift-SwiftUI-1e120e?logo=swift&logoColor=fccc7a&labelColor=1e120e&color=3a2a20">
  <img alt="No third-party dependencies" src="https://img.shields.io/badge/dependencies-none-1e120e?labelColor=1e120e&color=3a2a20">
  <img alt="Listening runs on-device" src="https://img.shields.io/badge/listening-on--device-1e120e?labelColor=1e120e&color=3a2a20">
  <a href="LICENSE"><img alt="MIT licence" src="https://img.shields.io/badge/licence-MIT-1e120e?labelColor=1e120e&color=3a2a20"></a>
</p>

<p align="center">
  <img src="docs/media/demo.gif" width="760" alt="A lead line on the fretboard, then the player stops, the horns answer the lick, and the whole band comes back in">
</p>

Fret Positive is a native Mac app that listens to an acoustic guitar through the
microphone and plays a backing band that follows it. Pick gently and the band stays
out of the way. Strum and it digs in. Take a solo and it lifts behind you. Stop for a
bar and the horns play your last lick back. Call an ending and everyone lands the
last chord together.

The listening runs on your Mac. There is no account, no network code and nothing
to install besides the app.

## What it does

| | |
| --- | --- |
| ![The Stage lens during a jam: the current chord in a beat ring, the next chord and both fret diagrams](docs/media/stage.jpg) | **A band that reads the room.** Press Space for four clicks, then play. Every bar the band decides how much to give you: a sparse pocket under quiet picking, the full section when you strum, and more again behind a lead. |
| ![The band's caption reads: Solo Flute + French Horn answered 7 notes!](docs/media/answer.jpg) | **Leave a gap, get an answer.** Go quiet for a bar and the flute and French horn quote the phrase you just played. Come back in and the band slams in on the downbeat with you. |
| ![Solo Glow on the fretboard, naming a D chord from A3, D4 and F♯4](docs/media/solo.jpg) | **Solo Glow.** The app with the band sent home. Each note lights up where you fretted it and the chord is named above. *Jam These* turns the chords it heard into a chart. |
| ![The Piano lens: notes falling onto a keyboard](docs/media/piano.jpg) | **Three ways to watch.** *Stage* shows the chord you are on, the one coming next and how to grip both. *Piano* drops your notes onto a keyboard. *Fretboard* lights them on the neck, capo included. |
| ![The post-jam debrief: +16 ms, laid-back behind the beat](docs/media/debrief.jpg) | **A debrief that is honest about your timing.** After every jam: how far ahead of or behind the beat you sat, a histogram of every picked note, how many bars you comped, led and left empty, and what the band did about it. |
| ![The Funk band mid-jam, with the caption: Rhodes quoted 5 notes + drummer answered!](docs/media/funk.jpg) | **Four bands.** Orchestra, Funk, Blues and Neo-Soul, each with its own players and its own way of answering you. |

## Build and run

You need macOS 15 or later and Xcode (or just its Command Line Tools) for `swiftc`.
There is no Xcode project and there are no packages to resolve.

```sh
git clone https://github.com/manthedan/fret-positive.git
cd fret-positive
./live_jam/build_app.sh      # about a minute
open FretPositive.app
```

macOS asks for microphone access the first time you start a jam. The build is signed
ad hoc, for running on the Mac that built it. To make a build for other people, see
[Packaging and release](#packaging-and-release).

For the best sound, wear headphones: the microphone then hears only your guitar.
Bluetooth headphones are fine. The app listens on the Mac’s own microphone, so
AirPods stay in stereo instead of dropping to call quality. On the laptop’s own
speakers the app switches to **Couch** mode, which keeps it from mistaking the band
for you.

### Sounds

Fret Positive ships its own drum kit. The built-in acoustic kit (kick, snare, rim,
closed, pedal and open hi-hat, three toms, crash and ride, each with round-robin
takes) is synthesised by the app’s own code when the band starts, so the drums
sound the same on every Mac. The other players use the General MIDI instruments
that come with macOS.

If Logic Pro’s sound library is installed, the app finds it and plays Logic’s
sampler instruments instead (upright and electric bass, string ensemble, French
horns, brass, flute). It reads them where Apple installed them and never copies
them. Each player’s strip names the sound in use.

A release contains no third-party audio: no samples, loops or sound banks. A
kit of your own (a folder of WAV one-shots with a `kit_manifest.json`) placed at
`~/Library/Application Support/FretPositive/kit_socal` takes the built-in kit’s
place. [`LICENSING_AND_ASSETS.md`](LICENSING_AND_ASSETS.md) has the detail.

## Playing

Everything has a key, so your hands can stay on the guitar.

| Setting up | |
| --- | --- |
| <kbd>⌘1</kbd> – <kbd>⌘4</kbd> | Switch style |
| <kbd>T</kbd> | Tap tempo |
| <kbd>↑</kbd> <kbd>↓</kbd> | Tempo ±1 (<kbd>⇧</kbd> for ±5) |
| <kbd>⌘E</kbd> | Type the chart |
| <kbd>⌘O</kbd> | Learn chords from a recording |
| <kbd>⌘K</kbd> | Calibrate latency |
| <kbd>⌘R</kbd> | Record sessions on or off |
| <kbd>Space</kbd> | Start the jam |

| While jamming | |
| --- | --- |
| <kbd>Space</kbd> or <kbd>N</kbd> | Nod: ask the band to answer |
| <kbd>B</kbd> | Breakdown: drop to a hush |
| <kbd>E</kbd> | Shared ending: land it together |
| <kbd>R</kbd> | Reset riff: forget my riff |
| <kbd>Esc</kbd> | Stop |

| The stage and the band | |
| --- | --- |
| <kbd>P</kbd> | Cycle Stage, Piano, Fretboard |
| <kbd>S</kbd> | Solo Glow (guitar only) |
| <kbd>G</kbd> | Fret diagrams on or off |
| <kbd>1</kbd> – <kbd>5</kbd> | Mute a player, left to right |
| <kbd>⇧1</kbd> – <kbd>⇧5</kbd> | Solo a player |

Charts are typed the way you would write them on paper. One or two chords per bar,
slash chords, and `%` to repeat the bar before:

```
D | Am | C | G
Fmaj7 | Em7 | Dm7 G7 | Cmaj7
D | D/F# | G | %
```

| Style | Players | Starts on |
| --- | --- | --- |
| Orchestra | Percussion, contrabass, string ensemble, French horns, solo flute | `D \| Am \| C \| G` at 126 |
| Funk | Drum kit, electric bass, Rhodes, brass stabs | `Am7 \| D7` at 115 |
| Blues | Drum kit, electric bass, Rhodes, brass stabs | 12-bar shuffle in E at 105 |
| Neo-Soul | Drum kit, upright bass, Rhodes | `Em9 \| A9` at 92 |

## How it works

```mermaid
flowchart LR
  mic([Microphone]) --> ear[Ear<br/>5 ms hops]
  mic --> notes[Note tracker<br/>JIT-MPE, 404 KB]
  ear -- "each bar: comping, lead or silence,<br/>energy, timing" --> brain[Band brain]
  chart[Chord chart] --> brain
  brain -- "notes, scheduled on the audio clock" --> band[Samplers and drum rack]
  band --> out([Headphones])
  notes --> lenses[Stage, Piano, Fretboard]
  ear --> debrief[Debrief]
```

- **The ear** (`LiveMusicalEar.swift`) reads audio 256 samples at a time, about 5 ms
  at 48 kHz. Each hop updates the level, catches picked notes and measures how far
  each one landed from the beat. Every bar is summed up as comping, lead or silence.
- **The note tracker** (`PolyphonicGuitarTracker.swift`, `JITMPECore.swift`) names the
  notes you are holding, chords included. It is a Swift and Accelerate port of
  JIT-MPE, a pitch model of 86,000 parameters whose weights are 404 KB.
- **The band brain** (`LiveBandBrain.swift`, `StateMachines.swift`) arranges the band.
  It picks an intensity for each bar and knows a handful of moves: quote the riff,
  answer the lick, drop to a hush, slam back in, land the ending.
- **The audio engine** (`AudioEngine.swift`, `StudioDrumRack.swift`) is an
  `AVAudioEngine` graph. It chooses the microphone, measures latency, and plays the
  band’s notes on the audio clock, just ahead of when they sound.
- **The interface** (`live_jam/gui/`) is SwiftUI.

## Replay, tests and the command line

A jam saves your dry guitar to `~/Documents/FretPositiveSessions` (<kbd>⌘R</kbd> turns
that off). Any recording can be run back through the same ear and band offline, far
faster than real time, which is how changes to the listening get tested.

The same engine builds as a command-line tool:

```sh
cd live_jam
swiftc -I RealtimeAudio -target "$(uname -m)-apple-macosx15.0" -O -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK \
  -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework Accelerate \
  StateMachines.swift ChordChart.swift StudioDrumRack.swift LiveMusicalEar.swift JITMPECore.swift \
  PolyphonicGuitarTracker.swift LiveBandBrain.swift AudioEngine.swift SelfTests.swift main.swift -o live_jam
cd ..

./live_jam/live_jam --self-test          # 89 checks of the audio graph, drum kits, state machines and chart parser
./live_jam/live_jam --style orchestra --chords "D | Am | C | G" \
  --replay fixtures/chicago_acoustic_d_126bpm.wav --render-mix mix.wav
```

The replay prints what the ear heard and what the band decided, bar by bar, then the
same debrief the app shows:

```
Bar  8 | role=comping onsets=12 | T2 [groove     ] | G  | Active comping -> Tier 2 full pocket
Bar 10 | role=lead    onsets= 8 | T3 [groove     ] | Am | Lead solo / high energy -> Tier 3 driving support
Bar 12 | role=silent  onsets= 0 | T3 [lick_answer] | G  | Solo Flute + French Horn answered 7 notes!
Bar 13 | role=comping onsets=11 | T3 [slam_in    ] | D  | Pickup at beat 0.03 -> slammed back in!

Timing Pocket: median +16.4 ms (IQR 9.1..20.6 ms) -> laid-back behind the beat
Role Balance:  Comping=12 bars | Lead=2 bars | Space/Breathing=2 bars
```

`live_jam --help` lists the rest, including `--detect-chords <file>` to work out a
chart from a recording and a live mode that jams from the terminal.

## Packaging and release

`./live_jam/build_app.sh` makes a development build. One script makes a release:

```sh
./scripts/package_release.sh
```

It builds the app without any development-only samples, checks the bundle (the
`Info.plist`, the licence files, the code signature, and that no audio files are
inside), and writes three files to `dist/`:

| File | What it is |
| --- | --- |
| `FretPositive-v2.0-macos-arm64.dmg` | Disk image with the app and a shortcut to Applications |
| `FretPositive-v2.0-macos-arm64.zip` | The same app, zipped |
| `SHA256SUMS.txt` | Checksums of both |

Without a signing identity the release is signed ad hoc, which only opens on the
Mac that built it. For a build that opens anywhere, sign it with an Apple Developer
ID and have Apple notarize it:

```sh
xcrun notarytool store-credentials fretpositive \
  --apple-id you@example.com --team-id TEAMID --password app-specific-password   # once

SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=fretpositive \
  ./scripts/package_release.sh
```

That signs with the Hardened Runtime and the microphone entitlement
(`live_jam/entitlements.plist`), then notarizes and staples the app and the disk
image. `VERSION=2.1 ./scripts/package_release.sh` sets the version.

## Repository

| Path | What is in it |
| --- | --- |
| `live_jam/` | The app: listening, band, audio engine, and the SwiftUI interface in `gui/` |
| `live_jam/models/` | JIT-MPE weights and their licence |
| `scripts/` | `package_release.sh`, which builds and packages a release |
| `evals/` | Benchmarks for note tracking and the ear |
| `jam_bench/` | Fixture rendering and the offline bench the band logic was prototyped in |
| `fixtures/` | Guitar takes used by the tests |
| `research/` | Notes and prototypes from the listening and interface work |
| `marketing/` | The marketing page and its source |

## Licensing

Fret Positive is released under the [MIT licence](LICENSE).

- [`THIRD_PARTY_LICENSES.md`](THIRD_PARTY_LICENSES.md) carries the notices for what
  the project builds on: the JIT-MPE model, Apple’s frameworks and system sounds,
  and the fonts on the marketing page.
- [`LICENSING_AND_ASSETS.md`](LICENSING_AND_ASSETS.md) is an audit of every asset in
  the repository: where it came from, what may be redistributed, and what is kept
  out of releases.

Logic Pro and GarageBand are trademarks of Apple Inc. Fret Positive is not
affiliated with or endorsed by Apple.

## Credits

Note tracking uses [JIT-MPE](https://github.com/Frieve-A/jit-mpe) by Yoshiyuki
Kobayashi, under the MIT licence. Its licence is in `live_jam/models/JIT_MPE_LICENSE.txt`
and is included in every build of the app.
