# Licensing and asset audit

What is in this repository, where each asset came from, what may be redistributed,
and what the owner has to do before the GitHub repository is made public.

Audited on 24 November 2026 on branch `packaging-sprint`. This is an engineering
audit, not legal advice. Rows marked **owner to confirm** rest on facts that are not
recorded in the repository.

## Summary

| | State |
| --- | --- |
| Source code | MIT ([`LICENSE`](LICENSE)) |
| Release bundles (`.zip` / `.dmg` from `scripts/package_release.sh`) | **Clean.** No third-party audio. `package_release.sh` fails the build if `kit_socal` or any audio or sampler file is found in the bundle |
| The repository as it stands | **Not ready to be public.** It tracks Apple sample content (`live_jam/kit_socal/`, one Apple Loops fixture) and four fixtures of unrecorded origin. See [Before the repository goes public](#before-the-repository-goes-public) |

## Asset table

"In release" means inside `FretPositive.app` as built by `REDISTRIBUTABLE=1
./live_jam/build_app.sh`, which is what `scripts/package_release.sh` ships.

### Sounds the app plays

| Asset | Origin | Licence / terms | In repo | In release | Status |
| --- | --- | --- | --- | --- | --- |
| **Built-in acoustic drum kit** (`BuiltInAcousticKit` in `live_jam/StudioDrumRack.swift`) | Original. Synthesised at launch from code: tuned membranes, modal resonators, FM and filtered noise, a small algorithmic room. 11 General MIDI articulations, 26 one-shots, stereo at the device rate. No recordings and no third-party data | MIT, with the rest of the source | Yes (code only) | Yes (code only) | **Clear** |
| **`live_jam/kit_socal/`**: 26 WAV one-shots and `kit_manifest.json`, 4.7 MB | Cut from Apple's Drum Kit Designer "SoCal" kit by `jam_bench/extract_studio_kit.py`, which reads `/Library/Application Support/Logic/EXS Factory Samples/Drum Kit Designer Consolidated/…` | Apple Logic Pro / GarageBand Software License Agreement, §2B–§2C (permitted uses and restrictions; audio content). Apple's sample content may be used royalty-free in your own music, but individual samples may not be distributed on a standalone basis or repackaged as samples or sound libraries. A folder of one-shots is exactly that | Yes, tracked | **No.** Left out by `REDISTRIBUTABLE=1`; its absence is checked | **Restricted. Must leave the repository and its history before it is public** |
| **Logic Pro sampler instruments** (`Upright Jazz Bass`, `Fingerstyle Electric Bass`, `String Ensemble`, `French Horns Legato`, `Full Brass Staccato`, `Flute Solo Legato`) | Read at run time from `/Library/Application Support/Logic/Sampler Instruments/…` on Macs where the user has installed Apple's sound library | The user's own Apple licence. The app loads them in place through `AVAudioUnitSampler`. It never copies, bundles or exports them | No | No | **Clear** (runtime only) |
| **macOS General MIDI sound bank** (`gs_instruments.dls`) | Part of macOS (CoreAudio), © Roland Corporation, licensed to Apple. Loaded by the system sampler when a Logic instrument is not installed | Part of the user's macOS. Never copied or bundled | No | No | **Clear** (runtime only) |

The drum source the app chooses, in order: an external kit folder if one is
installed (inside a local development bundle, next to the binary, in the working
directory, or at `~/Library/Application Support/FretPositive/kit_socal`), then the
built-in acoustic kit, then Apple GM percussion. The interface names the one in use:
`Studio Kit (SoCal)`, `Studio Kit (Built-in Acoustic)` or `Apple GM Percussion`.

### Model

| Asset | Origin | Licence / terms | In repo | In release | Status |
| --- | --- | --- | --- | --- | --- |
| `live_jam/models/jit_mpe_s1.bin` (413,568 bytes) | Weights of [JIT-MPE](https://github.com/Frieve-A/jit-mpe), © 2026 Yoshiyuki Kobayashi (Frieve-A) | MIT. The notice has to travel with the weights | Yes | Yes, as `Resources/jit_mpe_s1.bin` | **Clear** |
| `live_jam/models/JIT_MPE_LICENSE.txt` | Upstream licence file, unmodified | MIT | Yes | Yes, as `Resources/JIT_MPE_LICENSE.txt`, and again inside `Resources/THIRD_PARTY_LICENSES.md` | **Clear** |
| `live_jam/JITMPECore.swift`, `PolyphonicGuitarTracker.swift` | This project's Swift and Accelerate port of the JIT-MPE inference path | MIT (this project), derived from MIT work credited in `THIRD_PARTY_LICENSES.md` | Yes | Compiled in | **Clear** |

### Test fixtures (`fixtures/`, 14.8 MB)

None of these are in any app bundle; `build_app.sh` never reads `fixtures/`. They are
all tracked in git, although `.gitignore` lists `fixtures/drop_the_funk*.wav` and
`fixtures/acoustic_bench/` (they were added deliberately in `df6a306`, for CI).

| File | What it is | Provenance | Status |
| --- | --- | --- | --- |
| `real_guitar/solo_mic_dry.wav` (2.7 MB, 28.5 s) | A dry-guitar session recording made by the app (48 kHz mono, 16-bit) | The owner's own playing, recorded with this app | **Clear, owner to confirm** it is their own performance of their own material |
| `real_guitar/new_recording.m4a` (79 KB, 9 s) | A Voice Memos guitar recording | The owner's own recording | **Clear, owner to confirm** as above |
| `chicago_acoustic_d_126bpm.wav` (2.9 MB, 30.5 s) | A synthetic strummed guitar, D–Am–C–G at 126 BPM | Rendered by `jam_bench/render_chicago_guitar.swift` through the macOS General MIDI sound bank. An original render of a common four-chord progression; no recording of anyone's performance | **Clear to keep.** A render made with system sounds is the owner's own output. The file name and comments in the renderer refer to a commercial song for its feel; rename if that association is unwanted |
| `drop_the_funk_cm_120bpm.wav` (3.1 MB, 32 s) | Two Apple Loops layered and tiled | Built by `jam_bench/fixtures.py` from `Drop the Funk Wah Guitar.caf` and `Drop the Funk Lead Guitar.caf` in `/Library/Audio/Apple Loops/` | **Restricted.** Apple Loops, redistributed here as a bare audio file. Remove from the repository and its history. Anyone with the loops installed can rebuild it with `jam_bench/fixtures.py` |
| `acoustic_bench/acoustic_chill_bm_100.wav`, `acoustic_contrails_bm_110.wav`, `blues_backroad_e_80.wav`, `blues_backroad_lead_e_80.wav` (1.7–2.3 MB each, 8.7–12 s, 48 kHz mono float) | Acoustic and blues guitar phrases | **Not recorded in the repository.** No script produces them. The names (title, key, tempo) follow loop-library naming | **Unknown: owner to confirm.** Treat as restricted until the source is known. If they are Apple Loops or from a commercial pack, remove them; if they are the owner's own playing, say so here and keep them |

Which checks read which fixture:

| Fixture | Used by |
| --- | --- |
| `real_guitar/*` | Guitar benchmark rows 7–8 (`evals/bench_guitar_notes.swift`), hot-path golden (`evals/bench_hotpaths.swift`), one self-test |
| `chicago_acoustic_d_126bpm.wav` | Self-tests 13 and 51b (they skip when it is missing), the README's replay example |
| `drop_the_funk_cm_120bpm.wav` | `evals/eval_ear.py` (1 of 10 cases) |
| `acoustic_bench/*` | `evals/eval_ear.py` (4 of 10 cases); two informational "Real Studio" printouts after the guitar benchmark, outside its 8-benchmark mean |

### Images, film and site

| Asset | Origin | Licence / terms | Status |
| --- | --- | --- | --- |
| App icon (`Resources/AppIcon.icns`) | Drawn at build time by `live_jam/gui/make_icon.swift` | MIT, original | **Clear** |
| `docs/media/` (7.2 MB): `icon.png`, `social-card.png`, `demo.gif`, six screenshots | Renders of this app's own interface | Original | **Clear** |
| `marketing/site/media/` (27 MB): `film.mp4` (20.7 MB, 56 s), five feature loops (0.6–1.7 MB each) and their posters | The app's interface rendered frame by frame from a real run of the listening and band code. The soundtrack is the band's offline mix over a guitar take | Original picture. The soundtrack is a finished mix, which is the use Apple's audio-content terms allow even where the band's sounds came from Apple's library (it is music made with the sounds, not the samples themselves) | **Clear, owner to confirm** that the guitar take is their own performance. The size is a repository-weight question, not a licence one: consider Git LFS or external hosting for `film.mp4` |
| `marketing/site/assets/*.woff`, `*.woff2` (Barlow Condensed, Inter, JetBrains Mono, Newsreader) | Open-source typefaces bundled by the site's build | SIL Open Font License 1.1. Redistribution is allowed with the licence and copyright notices, which are in `THIRD_PARTY_LICENSES.md` | **Clear.** Website only; the app uses system fonts |
| `marketing/site/index.html`, stylesheets, `marketing/source/` | The owner's page and its export | Original | **Clear** |

### Code and tooling

| Asset | Licence / terms | Status |
| --- | --- | --- |
| Everything under `live_jam/`, `evals/`, `jam_bench/`, `scripts/`, `research/` that is source code or notes | MIT, this project | **Clear** |
| Apple frameworks (SwiftUI, AppKit, AVFoundation, CoreAudio, AudioToolbox, Accelerate, UniformTypeIdentifiers) and the Swift runtime | Linked dynamically from the user's macOS. Nothing of Apple's is copied into the bundle | **Clear** |
| Python tools used by `evals/` and `jam_bench/` (NumPy, SoundFile) | BSD-style; installed by the developer into `.venv/`, not in the repository or the app | **Clear** |
| Swift packages, CocoaPods, vendored libraries | None | n/a |

## Before the repository goes public

A private repository holding these files for the owner's own development is one
thing. A public one distributes them to everyone who clones it, old commits
included. Deleting the files in a new commit is not enough.

### 1. Take the restricted files out of the working tree

```sh
git rm -r live_jam/kit_socal
git rm fixtures/drop_the_funk_cm_120bpm.wav
# and, unless the owner confirms they are their own recordings:
git rm -r fixtures/acoustic_bench
git commit -m "Remove Apple sample content ahead of public release"
```

Keep a private copy first. To go on developing against the SoCal kit, put it where
the app looks for a user-installed kit:

```sh
mkdir -p ~/Library/Application\ Support/FretPositive
cp -R live_jam/kit_socal ~/Library/Application\ Support/FretPositive/kit_socal
```

`jam_bench/extract_studio_kit.py` can rebuild it on any Mac with Logic Pro's sound
library installed. After moving it, point `KIT_DIR` in that script at the same
folder.

### 2. Rewrite history

The files are in every commit since they were added, on every branch. Either:

**a. Publish a fresh history** (simplest, and the only option with no leftovers):

```sh
git checkout --orphan public-main
git add -A
git commit -m "Fret Positive 2.0"
# push public-main as main of a NEW GitHub repository; keep the old one private
```

**b. Or filter the existing history** with
[`git filter-repo`](https://github.com/newren/git-filter-repo):

```sh
git filter-repo --invert-paths \
  --path live_jam/kit_socal \
  --path fixtures/drop_the_funk_cm_120bpm.wav \
  --path fixtures/acoustic_bench
git remote add origin git@github.com:manthedan/fret-positive.git
git push --force --all origin
git push --force --tags origin
```

`filter-repo` rewrites every commit hash, so every clone and open branch has to be
re-cloned or rebased, and stale branches on the remote (`hillclimb-ux`,
`marketing/readme-and-site`) have to be deleted or force-pushed too. GitHub keeps
unreachable commits reachable by hash until it garbage-collects them; ask GitHub
Support to purge them, or use route (a).

Check the result before flipping the repository to public:

```sh
git log --all --oneline -- live_jam/kit_socal fixtures/drop_the_funk_cm_120bpm.wav fixtures/acoustic_bench
# must print nothing
git rev-list --all --objects | grep -E '\.(wav|caf|aif|aiff|exs|sf2|dls)$'
# must list only fixtures you have cleared
```

### 3. Mend what leaned on the removed files

| What | Effect of the removal | Fix |
| --- | --- | --- |
| The app and release builds | None. They already play the built-in kit when no external kit is found | Nothing to do |
| Self-tests 43, 52 and 68 (`live_jam/SelfTests.swift`) | They fail: each builds its fixture from `LiveJamEngine.resolveStudioKitURL()` and throws when there is no external kit | Install the kit under Application Support as above, or port the three fixtures to `loadBuiltInAcousticKit()` |
| Self-tests 10 and 21 | None. They fall back to the built-in kit | Nothing to do |
| Drum section of `evals/run_bench_hotpaths.sh --check-golden` | Skipped: it loads `live_jam/kit_socal` by path, and its golden hash is of SoCal audio | Re-point it at the built-in kit and regenerate that golden |
| `evals/eval_ear.py` | Loses 1 case (`drop_the_funk`), or 5 if `acoustic_bench/` goes too | Replace them with the owner's own recordings and re-baseline |
| Guitar benchmark (`evals/bench_guitar_notes.swift`) | The 8-benchmark mean is unaffected (it uses `real_guitar/` and synthesised cases). The two "Real Studio" printouts that read `acoustic_bench/` go | Drop or re-point those two printouts |
| `.gitignore` | Already lists `fixtures/drop_the_funk*.wav` and `fixtures/acoustic_bench/` | Nothing to do; the files stay local once untracked |

### 4. Owner confirmations

- [ ] `fixtures/real_guitar/*` are the owner's own performances.
- [ ] `fixtures/acoustic_bench/*`: where each file came from.
- [ ] The guitar take under `marketing/site/media/film.mp4` is the owner's own.
- [ ] The Logic Pro / GarageBand licence section numbers quoted above match the
      agreement shipped with the owner's installed version (Logic Pro → *Logic Pro*
      menu → *About* → *License Agreement*). The clause itself, no standalone
      redistribution of samples, has been in every version.
- [ ] Whether to keep song and artist references in preset names, comments and the
      `chicago_…` fixture name. Titles and chord progressions are not protected, so
      this is a matter of taste and trademark caution, not a blocker.
- [ ] The copyright line in `LICENSE` reads as the owner wants it.

## Release bundle contents

What `scripts/package_release.sh` verifies is in `FretPositive.app` and nothing else
of note:

```
Contents/Info.plist
Contents/MacOS/FretPositive
Contents/Resources/AppIcon.icns
Contents/Resources/jit_mpe_s1.bin
Contents/Resources/JIT_MPE_LICENSE.txt
Contents/Resources/LICENSE
Contents/Resources/THIRD_PARTY_LICENSES.md
Contents/_CodeSignature/
```

The script stops with an error if `Resources/kit_socal` exists or if any `.wav`,
`.caf`, `.aif`, `.aiff`, `.exs`, `.dls` or `.sf2` file is anywhere in the bundle.
