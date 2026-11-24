import Foundation
import AVFoundation
import AudioToolbox

/// Renders a realistic 16-bar Acoustic Guitar performance of Sufjan Stevens' "Chicago"
/// Progression: D -> Am -> C -> G (126 BPM, 4/4, standard tuning open voicings)
/// Designed to showcase every live orchestral reaction:
///   Bars 1-4:  Gentle open arpeggiated strums (Tier 1 chamber strings + contrabass)
///   Bars 5-8:  Brisk driving 8th-note acoustic strumming (Tier 2 marching drums + strings + French horns + flute!)
///   Bars 9-10: High acoustic melody line (Tier 3 symphonic climax + octave-up violins!)
///   Bar 11:    1 bar of breathing space (Solo Flute + French Horn melodic lick answer!)
///   Bar 12:    2nd bar of space (subito piano orchestral string whisper breakdown!)
///   Bars 13-15: Triumphant strum slam back in (Full orchestra crash + horn swell slam-in!)
///   Bar 16:    Single big held ringing chord fade-out (Shared symphonic ending!)

struct GNote {
    let timeSec: Double
    let note: UInt8
    let vel: UInt8
    let durSec: Double
}

let bpm = 126.0
let beatSec = 60.0 / bpm
let barSec = beatSec * 4.0
let totalBars = 16
let durationSec = Double(totalBars) * barSec

// Standard open acoustic guitar voicings for D -> Am -> C -> G
let chords: [[UInt8]] = [
    [50, 57, 62, 66],         // D  (D3, A3, D4, F#4)
    [45, 52, 57, 60, 64],     // Am (A2, E3, A3, C4, E4)
    [48, 52, 55, 60, 64],     // C  (C3, E3, G3, C4, E4)
    [43, 47, 50, 55, 59, 67], // G  (G2, B2, D3, G3, B3, G4)
]

var notes: [GNote] = []

func addStrum(bar: Int, beat: Double, chord: [UInt8], vel: Int, dur: Double, upstroke: Bool = false) {
    let baseT = Double(bar) * barSec + beat * beatSec
    let ordered = upstroke ? Array(chord.reversed()) : chord
    let spread = upstroke ? 0.010 : 0.014
    for (idx, n) in ordered.enumerated() {
        let v = max(32, min(124, vel - (upstroke ? 10 : 0) + (idx == 0 ? 6 : 0)))
        notes.append(GNote(timeSec: baseT + Double(idx) * spread, note: n, vel: UInt8(v), durSec: dur))
    }
}

// Bars 0..3 (Bars 1-4): Gentle intimate chamber opening (soft downstrokes + fingerpicked shimmer)
for b in 0..<4 {
    let c = chords[b % 4]
    addStrum(bar: b, beat: 0.0, chord: c, vel: 68, dur: beatSec * 1.9)
    notes.append(GNote(timeSec: Double(b) * barSec + 1.5 * beatSec, note: c.last!, vel: 54, durSec: beatSec * 0.9))
    addStrum(bar: b, beat: 2.0, chord: Array(c.suffix(3)), vel: 60, dur: beatSec * 1.8)
    notes.append(GNote(timeSec: Double(b) * barSec + 3.5 * beatSec, note: c[max(0, c.count - 2)], vel: 52, durSec: beatSec * 0.6))
}

// Bars 4..7 (Bars 5-8): Driving Sufjan "Chicago" 8th-note acoustic strumming!
for b in 4..<8 {
    let c = chords[b % 4]
    for eighth in 0..<8 {
        let up = (eighth % 2 == 1)
        let accent = (eighth == 0 || eighth == 4) ? 106 : (eighth % 2 == 0 ? 92 : 76)
        let subChord = up ? Array(c.suffix(min(4, c.count))) : c
        addStrum(bar: b, beat: Double(eighth) * 0.5, chord: subChord, vel: accent, dur: beatSec * (up ? 0.42 : 0.58), upstroke: up)
    }
}

// Bars 8..9 (Bars 9-10): High acoustic melody line over D -> Am ("All things go, all things go...")
let melBar8: [(Double, UInt8, Double)] = [
    (0.0, 74, 0.45), (0.5, 78, 0.45), (1.0, 81, 0.70), (1.75, 78, 0.35),
    (2.0, 76, 0.45), (2.5, 74, 0.45), (3.0, 78, 0.45), (3.5, 74, 0.45),
]
let melBar9: [(Double, UInt8, Double)] = [
    (0.0, 76, 0.45), (0.5, 72, 0.45), (1.0, 76, 0.65), (1.75, 74, 0.35),
    (2.0, 72, 0.45), (2.5, 69, 0.45), (3.0, 72, 0.45), (3.5, 76, 0.45),
]
for (bt, n, d) in melBar8 {
    notes.append(GNote(timeSec: 8.0 * barSec + bt * beatSec, note: n, vel: 112, durSec: d * beatSec))
}
for (bt, n, d) in melBar9 {
    notes.append(GNote(timeSec: 9.0 * barSec + bt * beatSec, note: n, vel: 114, durSec: d * beatSec))
}

// Bar 10 (Bar 11): SPACE — Solo Flute + French Horn answer the melody!
// Bar 11 (Bar 12): 2nd bar of SPACE — subito piano String Ensemble whisper!

// Bars 12..14 (Bars 13-15): Big triumphant strum slam back in!
for b in 12..<15 {
    let c = chords[b % 4]
    for eighth in 0..<8 {
        let up = (eighth % 2 == 1)
        let accent = (eighth == 0) ? 116 : (eighth == 4 ? 108 : (up ? 82 : 96))
        let subChord = up ? Array(c.suffix(min(4, c.count))) : c
        addStrum(bar: b, beat: Double(eighth) * 0.5, chord: subChord, vel: accent, dur: beatSec * (up ? 0.42 : 0.62), upstroke: up)
    }
}

// Bar 15 (Bar 16): Big ringing final G -> resolves cleanly into D shared ending!
addStrum(bar: 15, beat: 0.0, chord: chords[3], vel: 108, dur: barSec * 1.05)

// Render via AVAudioEngine offline with Logic Acoustic Guitar EXS (or GM Nylon/Steel Acoustic fallback)
let sr = 48000.0
let totalSamples = Int64((durationSec * sr).rounded())
let engine = AVAudioEngine()
let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
let guitar = AVAudioUnitSampler()
let eq = AVAudioUnitEQ(numberOfBands: 2)
eq.bands[0].filterType = .highPass
eq.bands[0].frequency = 95.0
eq.bands[0].bypass = false
eq.bands[1].filterType = .highShelf
eq.bands[1].frequency = 5500.0
eq.bands[1].gain = 2.5
eq.bands[1].bypass = false
let reverb = AVAudioUnitReverb()
reverb.loadFactoryPreset(.smallRoom)
reverb.wetDryMix = 12.0

engine.attach(guitar)
engine.attach(eq)
engine.attach(reverb)
engine.connect(guitar, to: eq, format: fmt)
engine.connect(eq, to: reverb, format: fmt)
engine.connect(reverb, to: engine.mainMixerNode, format: fmt)

let maxChunk: AVAudioFrameCount = 512
try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: maxChunk)
try engine.start()

let exsPath = "/Library/Application Support/Logic/Sampler Instruments/08 Guitars/Acoustic Guitar.exs"
let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
var srcLabel = "Apple GM Steel Acoustic Guitar"
if FileManager.default.fileExists(atPath: exsPath) {
    do {
        try guitar.loadInstrument(at: URL(fileURLWithPath: exsPath))
        srcLabel = "Logic Studio Acoustic Guitar (EXS)"
    } catch {
        try guitar.loadSoundBankInstrument(at: bankURL, program: 25, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }
} else {
    try guitar.loadSoundBankInstrument(at: bankURL, program: 25, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
}

struct Act {
    let sample: Int64
    let isOn: Bool
    let note: UInt8
    let vel: UInt8
}
var acts: [Act] = []
for n in notes {
    let sOn = max(Int64(0), Int64((n.timeSec * sr).rounded()))
    let sOff = min(totalSamples, max(sOn + 128, Int64(((n.timeSec + n.durSec) * sr).rounded())))
    acts.append(Act(sample: sOn, isOn: true, note: n.note, vel: n.vel))
    acts.append(Act(sample: sOff, isOn: false, note: n.note, vel: 0))
}
acts.sort { a, b in a.sample != b.sample ? a.sample < b.sample : (!a.isOn && b.isOn) }

var mono = [Float](repeating: 0, count: Int(totalSamples))
let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxChunk)!
var cur: Int64 = 0
var idx = 0
while cur < totalSamples {
    while idx < acts.count && acts[idx].sample <= cur {
        let a = acts[idx]
        if a.isOn { guitar.startNote(a.note, withVelocity: a.vel, onChannel: 0) }
        else { guitar.stopNote(a.note, onChannel: 0) }
        idx += 1
    }
    var nextBound = min(totalSamples, cur + Int64(maxChunk))
    if idx < acts.count && acts[idx].sample < nextBound { nextBound = acts[idx].sample }
    let frames = AVAudioFrameCount(max(Int64(1), nextBound - cur))
    if try engine.renderOffline(frames, to: buf) == .success, let ch = buf.floatChannelData {
        let n = Int(buf.frameLength)
        let base = Int(cur)
        for i in 0..<n { mono[base + i] = 0.5 * (ch[0][i] + ch[1][i]) }
        cur += Int64(n)
    } else { break }
}
engine.stop()

var pk: Float = 1e-6
for v in mono { pk = max(pk, abs(v)) }
let scale: Float = 0.72 / pk
for i in 0..<mono.count { mono[i] *= scale }

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "fixtures/chicago_acoustic_d_126bpm.wav"
let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
func writeMonoWav(samples: [Float], sr: Double, to outURL: URL) throws {
    let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)!
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sr,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let outFile = try AVAudioFile(forWriting: outURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let wBuf = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: 4096)!
    var pos = 0
    while pos < samples.count {
        let n = min(4096, samples.count - pos)
        wBuf.frameLength = AVAudioFrameCount(n)
        if let dst = wBuf.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { s in _ = memcpy(dst, s.baseAddress! + pos, n * MemoryLayout<Float>.size) }
        }
        try outFile.write(from: wBuf)
        pos += n
    }
}
try writeMonoWav(samples: mono, sr: sr, to: outURL)
print("Rendered Chicago Acoustic Guitar (\(srcLabel), 16 bars, D->Am->C->G @ 126 BPM) -> \(outPath)")
