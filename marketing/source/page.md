---
title: Fret Positive
tagline: Play guitar. The band follows.
summary: >-
  A native Mac app that listens to an acoustic guitar through the microphone
  and plays a backing band that follows it. Pick gently and the band stays
  out of the way. Strum and it digs in. Leave a gap and the horns answer your
  last lick. All of the listening happens on your Mac.
kind: A backing band that listens
year: '2026'
order: 4
theme: fret
mascot: fret-ring
links:
  - label: Source
    href: https://github.com/manthedan/fret-positive
facts:
  - label: Runs on
    value: macOS 15 or later, with the built-in microphone or an interface
  - label: Built with
    value: Swift, SwiftUI, AVAudioEngine and Accelerate; no third-party packages
  - label: Listening
    value: On-device. A 404 KB note model and a beat-aware ear, 5 ms at a time
  - label: Sounds
    value: >-
      Its own built-in acoustic drum kit and the Mac’s system instruments;
      Logic Pro’s sampler instruments when its sound library is installed.
      No third-party samples in the download
film:
  src: /media/fret-positive/film.mp4
  poster: /media/fret-positive/film.jpg
  duration: '0:56'
  caption: >-
    Sound on. Everything you hear is the app: the guitar it was given and the
    band it played back.
cover:
  src: /media/fret-positive/follow.mp4
  poster: /media/fret-positive/follow.jpg
claims:
  - Strum harder.
  - They dig in.
features:
  - chapter: First it listens
    title: Every note, named
    note: It heard that.
    body: >-
      Solo Glow is the app with the band sent home. Play, and each note lights
      up where you fretted it, with the chord named above. One click turns the
      chords it heard into a chart to jam on.
    video: /media/fret-positive/listen.mp4
    poster: /media/fret-positive/listen.jpg
  - chapter: Then it plays along
    title: A band that reads the room
    note: Strum harder. They dig in.
    body: >-
      Press Space for four clicks, then play. The band decides bar by bar how
      much to give you: a sparse pocket under quiet picking, the full section
      when you strum, and a lift behind you when you take a lead.
    video: /media/fret-positive/follow.mp4
    poster: /media/fret-positive/follow.jpg
  - title: Leave a gap, get an answer
    note: The horns answer your lick.
    body: >-
      Stop for a bar and the flute and French horn play your last phrase back
      to you. Come back in and the whole band lands on the downbeat with you.
    video: /media/fret-positive/answer.mp4
    poster: /media/fret-positive/answer.jpg
  - title: Three ways to watch it
    note: On the neck. Or a piano. Your call.
    body: >-
      Stage shows the chord you are on, the one coming next and how to grip
      both. Piano drops your notes onto a keyboard. Fretboard lights them on
      the neck, capo included.
    video: /media/fret-positive/lenses.mp4
    poster: /media/fret-positive/lenses.jpg
  - title: It ends when you do
    note: Everyone stops. On purpose.
    body: >-
      Call a shared ending and the band lands the last chord with you. Then
      comes the debrief: how far ahead of or behind the beat you sat, how
      many bars you comped, led and left empty, and what the band did about
      it.
    video: /media/fret-positive/ending.mp4
    poster: /media/fret-positive/ending.jpg
  - chapter: Four bands on call
    flip: true
    title: Orchestra, funk, blues, neo-soul
    note: Also fluent in funk.
    body: >-
      Each style has its own drummer, bass, keys and horns, and its own ideas
      about answering you. Type any chart, tap a tempo, set a capo, or drop in
      a recording and let the app work out the chords.
    video: /media/fret-positive/funk.mp4
    poster: /media/fret-positive/funk.jpg
table:
  title: The four bands
  intro: >-
    Every style starts on a chart you can play straight away and change
    whenever you like.
  columns: [Style, Players, Starts on]
  rows:
    - [Orchestra, 'Percussion, contrabass, string ensemble, French horns, solo flute', 'D | Am | C | G at 126']
    - [Funk, 'Drum kit, electric bass, Rhodes, brass stabs', 'Am7 | D7 at 115']
    - [Blues, 'Drum kit, electric bass, Rhodes, brass stabs', '12-bar shuffle in E at 105']
    - [Neo-Soul, 'Drum kit, upright bass, Rhodes', 'Em9 | A9 at 92']
internals:
  - title: An ear with a sense of time
    body: >-
      Audio is read 256 samples at a time, about 5 ms at 48 kHz. Each hop
      updates the level, catches picked notes, and measures how far each one
      landed from the beat. Every bar is summed up as comping, lead or
      silence.
  - title: A 404 KB note model
    body: >-
      JIT-MPE, an MIT-licensed pitch model of 86,000 parameters, ported to
      Swift on Accelerate. It names the notes for Solo Glow, the piano and
      the fretboard, chords included.
  - title: A band with rules
    body: >-
      One state machine arranges the band. It picks an intensity for each
      bar, and it knows a handful of moves: quote the riff, answer the lick,
      drop to a hush, slam back in, land the ending. Notes are scheduled on
      the audio clock just ahead of when they sound.
  - title: Bluetooth without the phone-call sound
    body: >-
      Opening a headset’s microphone drops it to call quality. The app listens
      on the Mac’s own microphone instead, so AirPods stay in stereo. On
      laptop speakers a bleed guard keeps it from mistaking the band for you.
  - title: Every jam can be replayed
    body: >-
      A session saves your dry guitar. The same file can be run back through
      the same ear and band offline, faster than real time, to test a change
      or to render the mix.
  - title: Filmed without a camera
    body: >-
      The film above was made that way. A guitar take went through the real
      listening and band code, the interface was drawn frame by frame from
      what they did, and the soundtrack is the band’s own mix.
---
