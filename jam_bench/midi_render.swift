import Foundation
import AVFoundation

struct NoteEvent: Decodable {
    let track: String
    let time_sec: Double
    let note: UInt8
    let vel: UInt8
    let dur_sec: Double
}

struct RenderSpec: Decodable {
    let sample_rate: Double
    let duration_sec: Double
    let events: [NoteEvent]
}

struct ScheduledAction {
    let noteId: UInt64
    let sample: Int64
    let track: String
    let isNoteOn: Bool
    let note: UInt8
    let vel: UInt8
}

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: midi_render <events.json> <output.wav>\n", stderr)
    exit(1)
}

let specURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])

do {
    let data = try Data(contentsOf: specURL)
    let spec = try JSONDecoder().decode(RenderSpec.self, from: data)
    let sr = spec.sample_rate
    let totalSamples = Int64((spec.duration_sec * sr).rounded())

    let engine = AVAudioEngine()
    let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!

    let drums = AVAudioUnitSampler()
    let bass = AVAudioUnitSampler()
    let keys = AVAudioUnitSampler()

    engine.attach(drums)
    engine.attach(bass)
    engine.attach(keys)

    engine.connect(drums, to: engine.mainMixerNode, format: format)
    engine.connect(bass, to: engine.mainMixerNode, format: format)
    engine.connect(keys, to: engine.mainMixerNode, format: format)

    drums.volume = 0.95
    bass.volume = 0.85
    keys.volume = 0.60

    let maxChunk: AVAudioFrameCount = 512
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxChunk)
    try engine.start()

    let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
    try drums.loadSoundBankInstrument(
        at: bankURL, program: 0,
        bankMSB: UInt8(kAUSampler_DefaultPercussionBankMSB),
        bankLSB: UInt8(kAUSampler_DefaultBankLSB)
    )
    try bass.loadSoundBankInstrument(
        at: bankURL, program: 33, // Electric Bass (Finger)
        bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
        bankLSB: UInt8(kAUSampler_DefaultBankLSB)
    )
    try keys.loadSoundBankInstrument(
        at: bankURL, program: 4, // Electric Piano 1 (Rhodes)
        bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
        bankLSB: UInt8(kAUSampler_DefaultBankLSB)
    )

    var actions: [ScheduledAction] = []
    actions.reserveCapacity(spec.events.count * 2)
    var nextNoteId: UInt64 = 1
    for ev in spec.events {
        let onSample = max(Int64(0), Int64((ev.time_sec * sr).rounded()))
        let offSample = min(totalSamples, max(onSample + 64, Int64(((ev.time_sec + ev.dur_sec) * sr).rounded())))
        if onSample < totalSamples {
            let nid = nextNoteId
            nextNoteId += 1
            actions.append(ScheduledAction(noteId: nid, sample: onSample, track: ev.track, isNoteOn: true, note: ev.note, vel: ev.vel))
            actions.append(ScheduledAction(noteId: nid, sample: offSample, track: ev.track, isNoteOn: false, note: ev.note, vel: 0))
        }
    }
    // Sort by sample; run noteOff before noteOn on exact same sample so retriggering is clean
    actions.sort { a, b in
        if a.sample != b.sample { return a.sample < b.sample }
        return !a.isNoteOn && b.isNoteOn
    }

    let outSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sr,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let outFile = try AVAudioFile(forWriting: outURL, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxChunk)!
    var activeNotes: [String: [UInt8: UInt64]] = ["drums": [:], "bass": [:], "keys": [:]]

    func dispatch(_ act: ScheduledAction) {
        let unit: AVAudioUnitSampler
        switch act.track {
        case "drums": unit = drums
        case "bass":  unit = bass
        case "keys":  unit = keys
        default: return
        }
        if act.isNoteOn {
            if activeNotes[act.track]?[act.note] != nil {
                unit.stopNote(act.note, onChannel: 0)
            }
            activeNotes[act.track]?[act.note] = act.noteId
            unit.startNote(act.note, withVelocity: act.vel, onChannel: 0)
        } else {
            if activeNotes[act.track]?[act.note] == act.noteId {
                unit.stopNote(act.note, onChannel: 0)
                activeNotes[act.track]?.removeValue(forKey: act.note)
            }
        }
    }

    var curSample: Int64 = 0
    var actionIdx = 0
    var consecutiveRetries = 0
    while curSample < totalSamples {
        while actionIdx < actions.count && actions[actionIdx].sample <= curSample {
            dispatch(actions[actionIdx])
            actionIdx += 1
        }
        var nextBoundary = min(totalSamples, curSample + Int64(maxChunk))
        if actionIdx < actions.count && actions[actionIdx].sample < nextBoundary {
            nextBoundary = actions[actionIdx].sample
        }
        let framesToRender = AVAudioFrameCount(max(Int64(1), nextBoundary - curSample))
        let status = try engine.renderOffline(framesToRender, to: buffer)
        switch status {
        case .success:
            if buffer.frameLength > 0 {
                try outFile.write(from: buffer)
                curSample += Int64(buffer.frameLength)
                consecutiveRetries = 0
            } else {
                consecutiveRetries += 1
                if consecutiveRetries > 16 {
                    throw NSError(domain: "midi_render", code: 3, userInfo: [NSLocalizedDescriptionKey: "Persistent zero-frame renderOffline"])
                }
            }
        case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
            consecutiveRetries += 1
            if consecutiveRetries > 16 {
                throw NSError(domain: "midi_render", code: 4, userInfo: [NSLocalizedDescriptionKey: "renderOffline stalled with status \(status.rawValue)"])
            }
        case .error:
            throw NSError(domain: "midi_render", code: 2, userInfo: [NSLocalizedDescriptionKey: "renderOffline error"])
        @unknown default:
            throw NSError(domain: "midi_render", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unknown renderOffline status \(status.rawValue)"])
        }
    }

    engine.stop()
    print("Rendered \(spec.events.count) events (\(String(format: "%.2f", spec.duration_sec))s) -> \(outURL.path)")
} catch {
    fputs("Error: \(error)\n", stderr)
    exit(1)
}
