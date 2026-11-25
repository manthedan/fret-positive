# Third-party licenses

Fret Positive is released under the MIT License (see [`LICENSE`](LICENSE)). This file lists everything in the
app and in this repository that comes from someone else, and the terms it is used under.
[`LICENSING_AND_ASSETS.md`](LICENSING_AND_ASSETS.md) audits every asset file by file.

The app links no third-party code libraries. It has no package dependencies.

| Component | Where | License | Shipped in `FretPositive.app` |
| --- | --- | --- | --- |
| JIT-MPE model weights | `live_jam/models/jit_mpe_s1.bin` | MIT | Yes, with its license |
| Apple system frameworks | linked at run time | Apple SDK and macOS license | No (part of macOS) |
| macOS General MIDI sound bank | `/System/Library/.../gs_instruments.dls`, read at run time | macOS license | No (part of macOS) |
| Logic Pro / GarageBand sampler instruments | `/Library/Application Support/Logic/...`, read at run time if installed | Logic Pro / GarageBand license | No (the user's own copy) |
| Barlow Condensed, Inter, JetBrains Mono, Newsreader | `marketing/site/assets/` | SIL Open Font License 1.1 | No (marketing site only) |

## 1. JIT-MPE

The note tracker (`live_jam/JITMPECore.swift`, `live_jam/PolyphonicGuitarTracker.swift`) is a Swift port of
JIT-MPE by Yoshiyuki Kobayashi (Frieve-A), <https://github.com/Frieve-A/jit-mpe>. The app bundles the model's
`S-s1` weights as `live_jam/models/jit_mpe_s1.bin`, which is copied to
`FretPositive.app/Contents/Resources/jit_mpe_s1.bin`.

The license below is reproduced verbatim from `live_jam/models/JIT_MPE_LICENSE.txt`. Every build of the app
carries it as `FretPositive.app/Contents/Resources/JIT_MPE_LICENSE.txt`, next to this file.

```
MIT License

Copyright (c) 2026 Yoshiyuki Kobayashi (Frieve-A)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 2. Apple system frameworks

The app links, at run time, frameworks that are part of macOS: SwiftUI, AppKit, AVFoundation, CoreAudio,
AudioToolbox, Accelerate, UniformTypeIdentifiers, Foundation and the Swift runtime. They are Apple's, are
installed with macOS, and are not copied into the app or this repository. Using them is covered by the Xcode
and Apple SDKs Agreement (for building) and the macOS Software License Agreement (for running).

## 3. Sounds read at run time, never redistributed

Fret Positive redistributes no Apple audio content. Two kinds of Apple sound are *read from the user's own
Mac* while the app runs:

- **macOS General MIDI sound bank.** `gs_instruments.dls` ships inside macOS at
  `/System/Library/Components/CoreAudio.component/Contents/Resources/`. The app asks Apple's own
  `AVAudioUnitSampler` to load instruments from it (bass, electric piano, brass, strings, flute, and
  percussion as a last-resort fallback). The bank carries Roland Corporation copyright notices and is licensed
  to Apple. It stays where macOS put it.
- **Logic Pro / GarageBand sampler instruments.** If the user has installed Apple's sound library, the app
  detects sampler instruments (`.exs`) under `/Library/Application Support/Logic/Sampler Instruments/` and
  loads them in place: Upright Jazz Bass, Fingerstyle Electric Bass, String Ensemble, French Horns Legato,
  Full Brass Staccato and Flute Solo Legato. These belong to the user's licensed copy of Logic Pro or
  GarageBand. The app works without them.

Neither is included in the app bundle, the release archives or (for the sampler instruments) this repository.
"Logic Pro", "GarageBand" and "macOS" are trademarks of Apple Inc. Fret Positive is not affiliated with or
endorsed by Apple.

The drum kit every release plays is the app's own: it is synthesised in memory by
`StudioDrumRack.loadBuiltInAcousticKit()` and is covered by the project's MIT License.

## 4. Web fonts (marketing site only)

`marketing/site/assets/` contains subsetted WOFF and WOFF2 files of four font families, used by the static
marketing page in `marketing/site/`. They are not part of the app. All four are licensed under the SIL Open
Font License, Version 1.1. The copyright lines are the ones embedded in the font files.

| Family | Files | Copyright |
| --- | --- | --- |
| Barlow Condensed | `barlow-condensed-*.woff`, `barlow-condensed-*.woff2` | Copyright 2017 The Barlow Project Authors (https://github.com/jpt/barlow) |
| Inter | `inter-*.woff2` | Copyright 2016 The Inter Project Authors (https://github.com/rsms/inter) |
| JetBrains Mono | `jetbrains-mono-*.woff2` | Copyright 2020 The JetBrains Mono Project Authors (https://github.com/JetBrains/JetBrainsMono) |
| Newsreader | `newsreader-*.woff2` | Copyright 2020 The Newsreader Project Authors (http://github.com/productiontype/Newsreader) |

```
This Font Software is licensed under the SIL Open Font License, Version 1.1.
This license is copied below, and is also available with a FAQ at:
https://openfontlicense.org


-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and derivatives,
however, cannot be released under any other type of license. The
requirement for fonts to remain under this license does not apply
to any document created using the fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components as
distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributed to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the corresponding
Copyright Holder. This restriction only applies to the primary font name as
presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to promote, endorse or advertise any
Modified Version, except to acknowledge the contribution(s) of the
Copyright Holder(s) and the Author(s) or with their explicit written
permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and must not be
distributed under any other license. The requirement for fonts to
remain under this license does not apply to any document created
using the Font Software.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO ANY WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF THE USE OR INABILITY TO USE THE FONT SOFTWARE OR FROM
OTHER DEALINGS IN THE FONT SOFTWARE.
```

## 5. Development tools (not distributed)

The benchmark and fixture scripts in `evals/` and `jam_bench/` run on Python with NumPy and SoundFile (both
BSD-licensed). They are installed by the developer, are not in this repository and are not part of the app.
