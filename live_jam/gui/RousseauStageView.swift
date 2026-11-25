import SwiftUI
import AppKit

// MARK: - Rousseau-Grade Guitar → Piano Glow
//
// The guitar's notes (hybrid JIT-MPE + SuperFlux tracker) light a concert keyboard and rise as luminous
// ribbons. Event-driven and backdated to the physical pluck, sampled by a 120 Hz Canvas — nothing here
// is published at audio rate. Used as the `Piano` lens while jamming and as one of Solo Glow's two stages.
// `RousseauVisualizerState` and `GlowStageHeader` are shared with the `Fretboard` lens (FretboardGlowView).

struct RisingGuitarRibbon {
    let voiceID: UInt64
    let midi: Int
    let onsetHostSec: Double     // Backdated exact acoustic pluck timestamp (preserves 134 ms 16th-note rhythm!)
    var releaseHostSec: Double?  // nil while the string is actively ringing
    let velocity: Double
}

struct GlowParticle {
    let midi: Int
    let xJitter: Double          // in white-key widths
    let vx: Double
    let vy: Double
    let radius: Double
    let bornAt: Double
    let lifetime: Double
}

@MainActor
final class RousseauVisualizerState: ObservableObject {
    // Sampled by the Canvas every frame (deliberately NOT @Published).
    var ribbons: [RisingGuitarRibbon] = [] { didSet { ribbonsVersion &+= 1 } }
    /// Bumped by every change to `ribbons` (`ingest`, `prune`, `reset`, design-time seeding): a per-frame
    /// consumer compares one integer instead of diffing the array.
    private(set) var ribbonsVersion: UInt64 = 0
    var particles: [GlowParticle] = []
    /// Per-key envelope state, evaluated continuously from elapsed time (zero 10 Hz pulsing).
    var keyState: [Int: (onsetHost: Double, releaseHost: Double?, velocity: Double)] = [:]
    var lastHorizonPulseHost: Double = -10.0
    var lastHorizonPulseStrength: Double = 0.0

    /// What the guitar is playing right now: a chord name when two or more notes ring, else the note.
    @Published private(set) var heroLabel: String? = nil
    /// MIDI notes currently ringing (sorted low → high).
    @Published private(set) var voicing: [Int] = []
    /// The most recent non-empty voicing, shown dimmed after the strings stop.
    @Published private(set) var lastVoicing: [Int] = []
    /// The chord trail: the last few distinct chords the tracker heard, oldest first (Solo Glow shows it
    /// as `D → A → Bm → G` with a one-click "Jam These"). Immediate repeats are folded into one entry.
    @Published private(set) var recentChords: [String] = []

    static let chordTrailLength = 8
    /// A chord has to ring this long before it joins the trail, so a passing mis-read never does.
    private static let chordTrailSettleSec = 0.28

    private var activeVoicePitches: [UInt64: Int] = [:]
    private var activeChordLabel: String? = nil
    private var pendingTrailChord: (label: String, since: Double)? = nil

    /// Design-time override (snapshot tooling / previews): when set, the canvases sample this instant
    /// instead of the live clock, so a seeded scene renders the same frame every time.
    var previewHostTime: Double? = nil
    /// The clock every glow canvas draws against.
    var hostTime: Double { previewHostTime ?? ProcessInfo.processInfo.systemUptime }

    /// Guitar range the tracker reports (E2 ... C6).
    static let minMidi = 40
    static let maxMidi = 84
    /// Keyboard drawn on screen (C2 ... C7) — proper piano proportions, edge to edge.
    static let visMinMidi = 36
    static let visMaxMidi = 96

    /// `keepingChordTrail`: a Solo Glow take restart (Rec toggled mid-solo) keeps what was already heard.
    func reset(keepingChordTrail: Bool = false) {
        ribbons.removeAll()
        particles.removeAll()
        keyState.removeAll()
        activeVoicePitches.removeAll()
        activeChordLabel = nil
        pendingTrailChord = nil
        if !keepingChordTrail, !recentChords.isEmpty { recentChords = [] }
        lastHorizonPulseHost = -10.0
        lastHorizonPulseStrength = 0.0
        if heroLabel != nil { heroLabel = nil }
        if !voicing.isEmpty { voicing = [] }
        if !lastVoicing.isEmpty { lastVoicing = [] }
    }

    /// Consumes exact timestamped `GuitarVisualEvent`s from `PolyphonicGuitarTracker`.
    func ingest(events: [GuitarVisualEvent], jamStartHostSec: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        var readoutDirty = false

        for ev in events {
            switch ev.kind {
            case .onsetPulse(let strength):
                // Immediate ~15 ms tactile LED horizon pulse (never flashes a wrong provisional key!)
                lastHorizonPulseHost = now
                lastHorizonPulseStrength = max(lastHorizonPulseStrength * 0.5, strength)

            case .noteOn(let voiceID, let midi, let onsetSec, let velocity, _):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                // Backdate the ribbon head to the exact physical pluck time (clamped to avoid stale jumps)
                let estOnsetHost = min(now, max(now - 0.12, jamStartHostSec + onsetSec))

                // Close any earlier open ribbon on this exact key at the exact pluck boundary
                for i in ribbons.indices where ribbons[i].midi == m && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = estOnsetHost
                }
                ribbons.append(RisingGuitarRibbon(voiceID: voiceID, midi: m, onsetHostSec: estOnsetHost, releaseHostSec: nil, velocity: velocity))
                keyState[m] = (onsetHost: estOnsetHost, releaseHost: nil, velocity: velocity)
                activeVoicePitches[voiceID] = m
                spawnSparks(forMidi: m, count: Int(8 + velocity * 10), now: now)
                readoutDirty = true

            case .noteOff(let voiceID, let midi):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                let relHost = min(now, max(now - 0.05, jamStartHostSec + ev.commitTimeSec))
                for i in ribbons.indices where ribbons[i].voiceID == voiceID && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = relHost
                }
                activeVoicePitches.removeValue(forKey: voiceID)
                // Only release the key glow if no newer voice owns this exact key
                if !activeVoicePitches.values.contains(m), let ks = keyState[m], ks.releaseHost == nil {
                    keyState[m] = (onsetHost: ks.onsetHost, releaseHost: relHost, velocity: ks.velocity)
                }
                readoutDirty = true

            case .chordUpdate(let label):
                activeChordLabel = label
                pendingTrailChord = label.map { (label: $0, since: now) }
                readoutDirty = true
            }
        }
        settleChordTrail(now: now)

        if readoutDirty {
            let notes = Array(Set(activeVoicePitches.values)).sorted()
            if voicing != notes { voicing = notes }
            if !notes.isEmpty {
                if lastVoicing != notes { lastVoicing = notes }
                let hero: String?
                if let ch = activeChordLabel, notes.count >= 2 {
                    hero = ch
                } else if let latest = ribbons.last?.midi {
                    hero = Self.midiNoteName(latest)
                } else {
                    hero = heroLabel
                }
                if heroLabel != hero { heroLabel = hero }
            }
        }
    }

    // MARK: Chord trail

    /// Promotes the chord that has been ringing long enough into the trail (called at event and prune rate).
    private func settleChordTrail(now: Double) {
        guard let pending = pendingTrailChord, now - pending.since >= Self.chordTrailSettleSec else { return }
        pendingTrailChord = nil
        guard pending.label == activeChordLabel else { return }
        appendToChordTrail(pending.label)
    }

    private func appendToChordTrail(_ label: String) {
        let chord = label.trimmingCharacters(in: .whitespaces)
        guard ChordSymbol.parse(chord) != nil, recentChords.last != chord else { return }
        var trail = recentChords
        trail.append(chord)
        if trail.count > Self.chordTrailLength { trail.removeFirst(trail.count - Self.chordTrailLength) }
        recentChords = trail
    }

    /// Design-time / snapshot helper: show a trail as if these chords had just been played in this order.
    func seedRecentChords(_ chords: [String]) {
        recentChords = []
        pendingTrailChord = nil
        for chord in chords { appendToChordTrail(chord) }
    }

    func prune(now: Double) {
        settleChordTrail(now: now)
        func expired(_ r: RisingGuitarRibbon) -> Bool {
            if let rel = r.releaseHostSec { return (now - rel) > 3.2 }
            return (now - r.onsetHostSec) > 9.0
        }
        // Only touch the array (and bump `ribbonsVersion`) when a ribbon actually left.
        if ribbons.contains(where: expired) { ribbons.removeAll(where: expired) }
        particles.removeAll { (now - $0.bornAt) > $0.lifetime }
        for (m, ks) in keyState {
            if let rel = ks.releaseHost, (now - rel) > 0.65 {
                keyState.removeValue(forKey: m)
            }
        }
    }

    /// A burst of velocity sparks off the horizon: harder plucks throw more, faster, brighter embers.
    private func spawnSparks(forMidi midi: Int, count: Int, now: Double) {
        for _ in 0..<count {
            particles.append(GlowParticle(
                midi: midi,
                xJitter: Double.random(in: -0.34...0.34),
                vx: Double.random(in: -30...30),
                vy: Double.random(in: 58...210),
                radius: Double.random(in: 1.1...3.0),
                bornAt: now,
                lifetime: Double.random(in: 0.50...1.20)
            ))
        }
        if particles.count > 340 {
            particles.removeFirst(particles.count - 280)
        }
    }

    /// Design-time / snapshot helper: the sparks every ringing note would be throwing at `now`, laid out
    /// deterministically (no random source), so a seeded scene renders the same embers every time.
    func seedPreviewSparks(at now: Double) {
        particles.removeAll()
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func unit() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
        }
        for r in ribbons {
            let fresh = now - r.onsetHostSec < 1.6
            let count = Int((fresh ? 12 : 5) + r.velocity * (fresh ? 9 : 3))
            for _ in 0..<count {
                let life = 0.50 + unit() * 0.70
                let age = fresh ? min(life * 0.82, 0.04 + unit() * max(0.05, now - r.onsetHostSec)) : life * (0.10 + unit() * 0.55)
                particles.append(GlowParticle(
                    midi: r.midi,
                    xJitter: (unit() - 0.5) * 0.68,
                    vx: (unit() - 0.5) * 60.0,
                    vy: 58.0 + unit() * 152.0,
                    radius: 1.1 + unit() * 1.9,
                    bornAt: now - age,
                    lifetime: life
                ))
            }
        }
    }

    // MARK: Keyboard geometry & names

    /// ASCII note name ("F#4") — also the spelling written to `solo_events.json` (from the engine's queue).
    nonisolated static func midiNoteName(_ midi: Int) -> String {
        let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        let pc = ((midi % 12) + 12) % 12
        let oct = (midi / 12) - 1
        return "\(names[pc])\(oct)"
    }

    /// Display spelling with real accidentals ("F♯4").
    static func prettyNoteName(_ midi: Int) -> String {
        midiNoteName(midi).replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
    }

    static func isBlackKey(_ midi: Int) -> Bool {
        let pc = ((midi % 12) + 12) % 12
        return pc == 1 || pc == 3 || pc == 6 || pc == 8 || pc == 10
    }

    static let whiteKeys: [Int] = (visMinMidi...visMaxMidi).filter { !isBlackKey($0) }
    static let blackKeys: [Int] = (visMinMidi...visMaxMidi).filter { isBlackKey($0) }
    private static let whiteIndex: [Int: Int] = Dictionary(uniqueKeysWithValues: whiteKeys.enumerated().map { ($1, $0) })

    /// Key centre as a fraction of the keyboard width, for every drawn key (`visMinMidi...visMaxMidi`).
    /// Black keys sit slightly off the seam, like a real piano.
    static let keyCenterNormLUT: [Double] = (visMinMidi...visMaxMidi).map { m in
        let total = Double(whiteKeys.count)
        if let idx = whiteIndex[m] {
            return (Double(idx) + 0.5) / total
        }
        guard let leftIdx = whiteIndex[m - 1] else { return 0.5 }
        let nudge: Double
        switch ((m % 12) + 12) % 12 {
        case 1:  nudge = -0.07
        case 3:  nudge = 0.07
        case 6:  nudge = -0.09
        case 10: nudge = 0.09
        default: nudge = 0.0
        }
        return (Double(leftIdx) + 1.0 + nudge) / total
    }

    /// Key centre as a fraction of the keyboard width (pitches off the keyboard clamp to its end keys).
    static func keyCenterNorm(midi: Int) -> Double {
        keyCenterNormLUT[max(visMinMidi, min(visMaxMidi, midi)) - visMinMidi]
    }
}

// MARK: - 120 Hz Canvas (obsidian stage · rising ribbons · LED horizon · 3D keys)

/// One bitmap per static layer. Rasterize at device resolution and keep the original
/// point coordinates so strokes and text align with the live Canvas, including at 2×.
///
/// Owned by a lens's cache object (never a process-wide static), so the pixels are released when the lens
/// goes away, and stored in the destination's own colour space so the per-frame blit needs no conversion.
@MainActor
final class StageBitmap {
    private struct Key: Equatable {
        let size: CGSize
        let bounds: CGRect
        let scale: CGFloat
        let style: JamStyle
        let layout: CGFloat
        let scheme: ColorScheme
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The colour space of the display the app is on (Display P3 on every current Mac panel); sRGB when
    /// there is no screen or its profile cannot back a bitmap.
    static var displayColorSpace: CGColorSpace {
        if let space = NSScreen.main?.colorSpace?.cgColorSpace, space.model == .rgb, space.supportsOutput { return space }
        return sRGB
    }

    let colorSpace: CGColorSpace
    private var key: Key?
    private var image: Image?

    /// `colorSpace: nil` stores the pixels in the display's own colour space.
    init(colorSpace: CGColorSpace? = nil) {
        self.colorSpace = colorSpace ?? Self.displayColorSpace
    }

    private func makeContext(_ pixelBounds: CGRect) -> CGContext? {
        func context(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: Int(pixelBounds.width), height: Int(pixelBounds.height), bitsPerComponent: 8,
                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        return context(colorSpace) ?? context(Self.sRGB)
    }

    /// `paint` is only evaluated when the bitmap is stale, so a frame that reuses it never builds the closure
    /// (a closure over a whole scene is a heap box every time it is formed).
    func draw(in ctx: inout GraphicsContext, size: CGSize, bounds: CGRect, style: JamStyle, layout: CGFloat,
              paint makePaint: @autoclosure () -> @MainActor (inout GraphicsContext) -> Void) {
        let environment = ctx.environment
        let scale = max(1, environment.displayScale)
        let pixelBounds = bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let rect = pixelBounds.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        let next = Key(size: size, bounds: rect, scale: scale, style: style, layout: layout, scheme: environment.colorScheme)
        if key != next {
            let paint = makePaint()
            let layer = Canvas { context, _ in
                context.translateBy(x: -rect.minX, y: -rect.minY)
                paint(&context)
            }
            .frame(width: rect.width, height: rect.height)
            .environment(\.self, environment)
            let renderer = ImageRenderer(content: layer)
            renderer.scale = scale
            renderer.proposedSize = ProposedViewSize(rect.size)
            guard let bitmap = makeContext(pixelBounds) else {
                paint(&ctx)
                return
            }
            renderer.render(rasterizationScale: scale) { _, render in
                bitmap.scaleBy(x: scale, y: scale)
                render(bitmap)
            }
            guard let pixels = bitmap.makeImage() else {
                paint(&ctx)
                return
            }
            image = Image(decorative: pixels, scale: scale).interpolation(.none)
            key = next
        }
        if let image { ctx.draw(image, in: rect) }
    }
}

/// Resolved `Text` labels for a 120 Hz canvas. Drawing a fresh `Text` costs ~120 heap allocations and ~30 µs
/// every frame; a label resolved once and redrawn costs a tenth of that. Entries live until the layout
/// metric, venue, display scale or colour scheme changes.
@MainActor
struct StageLabelCache {
    private struct Stamp: Equatable {
        let size: CGSize
        let layout: CGFloat
        let style: JamStyle
        let scale: CGFloat
        let scheme: ColorScheme
    }

    private var stamp: Stamp?
    private var entries: [Int: GraphicsContext.ResolvedText] = [:]

    /// Once per frame, before any `resolved` lookup.
    mutating func prepare(size: CGSize, layout: CGFloat, style: JamStyle, in ctx: GraphicsContext) {
        let environment = ctx.environment
        let next = Stamp(size: size, layout: layout, style: style, scale: environment.displayScale, scheme: environment.colorScheme)
        if stamp != next {
            stamp = next
            entries.removeAll(keepingCapacity: true)
        }
    }

    mutating func resolved(_ id: Int, in ctx: GraphicsContext, _ make: () -> Text) -> GraphicsContext.ResolvedText {
        if let hit = entries[id] { return hit }
        let text = ctx.resolve(make())
        entries[id] = text
        return text
    }
}

/// Everything the Piano lens keeps between frames: the three static bitmaps, the venue's precomputed paints,
/// the resolved octave labels and the ribbon-column scratch. View-owned (`@StateObject`), so switching lens
/// or closing the window frees it.
@MainActor
final class RousseauCanvasCache: ObservableObject {
    fileprivate let backdrop: StageBitmap
    fileprivate let ivoryKeys: StageBitmap
    fileprivate let ebonyKeys: StageBitmap
    fileprivate var paints: RousseauCanvas.Paints? { didSet { haloMemo = Array(repeating: [], count: RousseauCanvas.Paints.noteCount) } }
    fileprivate var columns: [RousseauCanvas.Column] = []
    /// A ringing ribbon keeps its pitch and velocity. As it rises only the middle stop moves.
    private struct RibbonPaint {
        let rgb: RGB
        let velocity: Double
        var gradient: Gradient
    }
    private var ribbonPaints: [RibbonPaint] = []

    fileprivate func trimRibbonPaints() {
        if ribbonPaints.count > columns.count { ribbonPaints.removeLast(ribbonPaints.count - columns.count) }
    }

    fileprivate func ribbonGradient(_ column: RousseauCanvas.Column, at index: Int) -> Gradient {
        let middle = min(0.5, 30 / Double(column.rect.height))
        if index < ribbonPaints.count, ribbonPaints[index].rgb == column.rgb, ribbonPaints[index].velocity == column.vel {
            if ribbonPaints[index].gradient.stops[1].location != middle {
                ribbonPaints[index].gradient.stops[1].location = middle
            }
        } else {
            let gradient = Gradient(stops: [
                .init(color: column.rgb.mix(.white, 0.46).color(opacity: 0.98), location: 0),
                .init(color: column.rgb.mix(.white, 0.10).color(opacity: 0.92 * column.vel + 0.05), location: middle),
                .init(color: column.rgb.color(opacity: 0.88 * column.vel + 0.04), location: 1)
            ])
            let paint = RibbonPaint(rgb: column.rgb, velocity: column.vel, gradient: gradient)
            if index == ribbonPaints.count { ribbonPaints.append(paint) } else { ribbonPaints[index] = paint }
        }
        return ribbonPaints[index].gradient
    }

    fileprivate var labels = StageLabelCache()

    private struct Halo {
        var intensity: Int
        var gradient: Gradient
    }
    private static let haloLevels = 32
    private static let haloAlphaScale = 384.0 // finer than one 8-bit channel step at the gradient stop
    private var haloMemo: [[Halo?]] = Array(repeating: [], count: RousseauCanvas.Paints.noteCount)

    /// Each note has 32 brightness slots across 0...0.42. Keep the stop alpha precise for overlapping
    /// additive halos. A second slot within the same row handles collisions between nearby intensities.
    fileprivate func halo(note: Int, rgb: RGB, alpha: Double) -> Gradient {
        let band = min(Self.haloLevels - 1, max(0, Int(alpha * Double(Self.haloLevels) / 0.42)))
        let intensity = Int((alpha * Self.haloAlphaScale).rounded())
        let alternate = intensity % Self.haloLevels
        if haloMemo[note].isEmpty { haloMemo[note] = Array(repeating: nil, count: Self.haloLevels) }
        if let hit = haloMemo[note][band], hit.intensity == intensity { return hit.gradient }
        if let hit = haloMemo[note][alternate], hit.intensity == intensity { return hit.gradient }
        let slot = haloMemo[note][band] == nil ? band : alternate
        let color = rgb.color(opacity: Double(intensity) / Self.haloAlphaScale)
        if haloMemo[note][slot] == nil {
            haloMemo[note][slot] = Halo(intensity: intensity, gradient: Gradient(colors: [color, rgb.color(opacity: 0)]))
        } else {
            haloMemo[note][slot]?.gradient.stops[0].color = color
            haloMemo[note][slot]?.intensity = intensity
        }
        return haloMemo[note][slot]!.gradient
    }

    /// `colorSpace: nil` (the app) stores the bitmaps in the display's own colour space.
    init(colorSpace: CGColorSpace? = nil) {
        backdrop = StageBitmap(colorSpace: colorSpace)
        ivoryKeys = StageBitmap(colorSpace: colorSpace)
        ebonyKeys = StageBitmap(colorSpace: colorSpace)
    }
}

struct RousseauCanvas: View {
    let vis: RousseauVisualizerState
    let theme: StageTheme
    /// Solo Glow owns the whole window, so the keyboard takes a smaller share of a much taller canvas
    /// and the top scrim also shelters the `HEARD …` pill under the header.
    var solo: Bool = false

    @StateObject private var cache = RousseauCanvasCache()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: vis.previewHostTime != nil)) { timeline in
            Canvas { ctx, size in
                let _ = timeline.date
                RousseauCanvas.draw(&ctx, size: size, vis: vis, theme: theme, now: vis.hostTime, solo: solo, cache: cache)
            }
        }
        .accessibilityHidden(true)
    }

    nonisolated static let obsidian = Color(red: 0.031, green: 0.035, blue: 0.055)   // #08090E

    // Venue-independent paints, built once (a `Gradient` made inside the draw path costs 2–6 heap
    // allocations each time; these are drawn up to 36 times a frame).
    private static let ivory = Gradient(stops: [
        .init(color: Color(red: 0.730, green: 0.722, blue: 0.700), location: 0.0),
        .init(color: Color(red: 0.900, green: 0.894, blue: 0.872), location: 0.07),
        .init(color: Color(red: 0.956, green: 0.951, blue: 0.931), location: 0.24),
        .init(color: Color(red: 0.990, green: 0.986, blue: 0.970), location: 0.72),
        .init(color: Color(red: 0.966, green: 0.960, blue: 0.940), location: 1.0),
    ])
    private static let lipShade = Gradient(stops: [
        .init(color: Color(red: 0.16, green: 0.13, blue: 0.10).opacity(0.13), location: 0.0),
        .init(color: Color(red: 0.16, green: 0.13, blue: 0.10).opacity(0.28), location: 0.55),
        .init(color: Color(red: 0.10, green: 0.08, blue: 0.07).opacity(0.52), location: 1.0),
    ])
    private static let bevelShade = Gradient(colors: [Color.black.opacity(0.20), Color.black.opacity(0.11)])
    private static let railShade = Gradient(colors: [Color(white: 0.085), Color(white: 0.015)])
    private static let fallboardShadow = Gradient(stops: [
        .init(color: Color.black.opacity(0.66), location: 0.0),
        .init(color: Color.black.opacity(0.30), location: 0.22),
        .init(color: Color.black.opacity(0.10), location: 0.60),
        .init(color: Color.black.opacity(0.0), location: 1.0),
    ])
    /// White-hot filament down a ribbon; drawn through a context whose opacity carries the pluck velocity.
    private static let filament = Gradient(colors: [Color.white.opacity(0.46), Color.white.opacity(0.20)])
    private static let ebonyBody = Gradient(colors: [Color(red: 0.115, green: 0.115, blue: 0.130), Color(red: 0.022, green: 0.022, blue: 0.028)])
    private static let ebonyFace = Gradient(colors: [Color(red: 0.250, green: 0.250, blue: 0.275), Color(red: 0.085, green: 0.085, blue: 0.098)])
    private static let ebonyGloss = Gradient(colors: [Color.white.opacity(0.26), Color.white.opacity(0.0)])
    private static let bed = Color(white: 0.030)
    // Dark graphite on ivory: ≈ 8:1 (the old 0.46 was barely 3.4:1).
    private static let labelInk = Color(red: 0.10, green: 0.10, blue: 0.13).opacity(0.80)

    /// The paints that depend only on the venue and the canvas layout, rebuilt when either changes.
    fileprivate struct Paints {
        let style: JamStyle
        let size: CGSize
        let solo: Bool
        /// Note colour per MIDI pitch 40...84 (`StageTheme.ribbon` is flat outside that range).
        let rgb: [RGB]
        let mask: Gradient
        let scrim: Gradient
        let bloom: Gradient
        let accentClear: Color

        static let noteCount = 45
        @inline(__always) func index(_ midi: Int) -> Int { min(Self.noteCount - 1, max(0, midi - 40)) }

        init(theme: StageTheme, size: CGSize, solo: Bool, stageH: CGFloat, headerFloor: CGFloat, fadeLen: CGFloat,
             scrimSolid: CGFloat, scrimH: CGFloat) {
            style = theme.style
            self.size = size
            self.solo = solo
            rgb = (40...84).map { theme.ribbon(midi: $0) }
            mask = Gradient(stops: [
                .init(color: Color.white.opacity(0.0), location: 0.0),
                .init(color: Color.white.opacity(0.0), location: Double(headerFloor / stageH)),
                .init(color: Color.white.opacity(0.30), location: Double((headerFloor + fadeLen * 0.42) / stageH)),
                .init(color: Color.white, location: Double((headerFloor + fadeLen) / stageH)),
                .init(color: Color.white, location: 1.0),
            ])
            scrim = Gradient(stops: [
                .init(color: obsidian.opacity(0.98), location: 0.0),
                .init(color: obsidian.opacity(0.95), location: Double(scrimSolid / scrimH)),
                .init(color: obsidian.opacity(0.0), location: 1.0),
            ])
            bloom = Gradient(stops: [
                .init(color: theme.glowA.opacity(0.115), location: 0.0),
                .init(color: theme.glowA.opacity(0.075), location: 0.42),
                .init(color: theme.glowA.opacity(0.022), location: 0.74),
                .init(color: theme.glowA.opacity(0.0), location: 1.0),
            ])
            accentClear = theme.accent.opacity(0.0)
        }
    }

    fileprivate struct Column {
        let rect: CGRect
        let cx: CGFloat
        let rad: CGFloat
        let rgb: RGB
        let vel: Double
        let held: Bool
    }

    private static func roundedBottom(_ rect: CGRect, _ radius: CGFloat) -> Path {
        Path(roundedRect: rect,
             cornerRadii: RectangleCornerRadii(topLeading: 0, bottomLeading: radius, bottomTrailing: radius, topTrailing: 0),
             style: .continuous)
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, vis: RousseauVisualizerState, theme: StageTheme, now: Double,
                     solo: Bool = false, cache: RousseauCanvasCache) {
        let W = size.width
        let H = size.height
        guard W > 40, H > 80 else { return }

        // Band lens: the keyboard is a real instrument, a quarter of the (short) stage. Solo Glow: ~21%
        // of a much taller canvas — the same physical key length, more sky for the ribbons.
        let kbH = solo ? min(168, max(104, H * 0.21)) : min(148, max(106, H * 0.255))
        let railH: CGFloat = 6
        let ledH: CGFloat = 3
        let stageH = H - kbH - railH          // the horizon: where notes are born
        let keysY = stageH + railH
        let whites = RousseauVisualizerState.whiteKeys
        let whiteW = W / CGFloat(max(1, whites.count))
        let blackW = whiteW * 0.58
        let blackH = kbH * 0.635

        func keyX(_ midi: Int) -> CGFloat { CGFloat(RousseauVisualizerState.keyCenterNorm(midi: midi)) * W }

        // Ribbons and sparks are fully lit near the keys and dissolve to nothing by `headerFloor` — the bottom
        // of the chord header (and of the `HEARD … Jam These →` pill in Solo Glow).
        let headerFloor = min(stageH * 0.46, GlowStageHeader.height + 2 + (solo ? SoloChordTrail.shelter : 0))
        let fadeLen = min(110, (stageH - headerFloor) * 0.40)
        let scrimSolid = min(stageH * 0.42, GlowStageHeader.height - 5 + (solo ? SoloChordTrail.shelter : 0))
        let scrimH = min(stageH * 0.58, scrimSolid + 84)

        let paints: Paints
        if let cached = cache.paints, cached.style == theme.style, cached.size == size, cached.solo == solo {
            paints = cached
        } else {
            paints = Paints(theme: theme, size: size, solo: solo, stageH: stageH, headerFloor: headerFloor, fadeLen: fadeLen,
                            scrimSolid: scrimSolid, scrimH: scrimH)
            cache.paints = paints
        }
        let labelSize = min(11.5, whiteW * 0.33)
        cache.labels.prepare(size: size, layout: labelSize, style: theme.style, in: ctx)

        var light = ctx
        light.blendMode = .plusLighter

        cache.backdrop.draw(in: &ctx, size: size, bounds: CGRect(x: 0, y: 0, width: W, height: stageH),
                            style: theme.style, layout: stageH, paint: { ctx in
            // 1) Deep obsidian canvas
            ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: stageH)), with: .linearGradient(
                Gradient(colors: [obsidian, Color(red: 0.040, green: 0.044, blue: 0.068)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: stageH)))
            // A breath of the venue's own ambient colour over the obsidian, strongest at the top and along the
            // sides, so the stage reads as a darker pool of the same room rather than a pasted black box.
            ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: stageH)), with: .linearGradient(
                Gradient(stops: [
                    .init(color: theme.baseTop.opacity(0.62), location: 0.0),
                    .init(color: theme.baseTop.opacity(0.26), location: 0.55),
                    .init(color: theme.baseTop.opacity(0.10), location: 1.0),
                ]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: stageH)))

            // Octave lanes (a C line per octave, a fainter F line) so the eye can follow a ribbon to its key
            for (idx, m) in whites.enumerated() {
                let pc = m % 12
                guard pc == 0 || pc == 5, idx > 0 else { continue }
                var p = Path()
                let x = CGFloat(idx) * whiteW
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: stageH))
                ctx.stroke(p, with: .color(Color.white.opacity(pc == 0 ? 0.050 : 0.024)), lineWidth: 1)
            }

        })

        // 2) Luminous rising ribbons + 3) velocity sparks, drawn in one layer behind an alpha mask, so a long
        //    sustain can never rise behind the type, whatever the scrim above it is doing.
        let risePerSec = Double(stageH) / 2.7
        cache.columns.removeAll(keepingCapacity: true)
        for r in vis.ribbons {
            let ageStart = max(0.0, now - r.onsetHostSec)
            let ageEnd = r.releaseHostSec.map { max(0.0, now - $0) } ?? 0.0
            let yBottom = stageH - CGFloat(ageEnd * risePerSec)
            guard yBottom > headerFloor - 8 else { continue }
            let h = max(7, CGFloat((ageStart - ageEnd) * risePerSec))
            let w = RousseauVisualizerState.isBlackKey(r.midi) ? blackW * 0.84 : whiteW * 0.60
            let cx = keyX(r.midi)
            let note = paints.index(r.midi)
            cache.columns.append(Column(rect: CGRect(x: cx - w / 2, y: yBottom - h, width: w, height: h), cx: cx,
                                        rad: min(w / 2, 6.5), rgb: paints.rgb[note],
                                        vel: 0.60 + 0.40 * min(1.0, max(0.0, r.velocity)), held: r.releaseHostSec == nil))
        }
        cache.trimRibbonPaints()
        let columns = cache.columns
        let particles = vis.particles
        if !columns.isEmpty || !particles.isEmpty {
            ctx.drawLayer { layer in
                layer.clipToLayer { mask in
                    mask.fill(Path(CGRect(x: 0, y: 0, width: W, height: stageH + railH)), with: .linearGradient(
                        paints.mask, startPoint: .zero, endPoint: CGPoint(x: 0, y: stageH)))
                }

                if !columns.isEmpty {
                    // Bloom: two soft-focus additive passes, so each column sits in continuous light — no stepped
                    // halo, no ring around it.
                    layer.drawLayer { g in
                        g.addFilter(.blur(radius: 9))
                        g.blendMode = .plusLighter
                        for c in columns {
                            g.fill(Path(roundedRect: c.rect.insetBy(dx: -4.5, dy: -3), cornerRadius: c.rad + 4.5), with: .rgb(c.rgb, 0.42 * c.vel))
                        }
                    }
                    layer.drawLayer { g in
                        g.addFilter(.blur(radius: 2.8))
                        g.blendMode = .plusLighter
                        for c in columns {
                            g.fill(Path(roundedRect: c.rect.insetBy(dx: -1.2, dy: -1), cornerRadius: c.rad + 1.2), with: .rgb(c.rgb, 0.36 * c.vel))
                        }
                    }
                    // The column itself: a hair of focus blur melts its edge into the bloom, and it keeps its
                    // own colour all the way down (no darkened foot), so a sustained note is one seamless beam.
                    layer.drawLayer { g in
                        g.addFilter(.blur(radius: 0.7))
                        for (index, c) in columns.enumerated() {
                            let rect = c.rect
                            let body = c.held
                                ? Path(roundedRect: rect, cornerRadii: RectangleCornerRadii(topLeading: c.rad, bottomLeading: 1.5, bottomTrailing: 1.5, topTrailing: c.rad), style: .continuous)
                                : Path(roundedRect: rect, cornerRadius: c.rad, style: .continuous)
                            g.fill(body, with: .linearGradient(
                                cache.ribbonGradient(c, at: index),
                                startPoint: CGPoint(x: c.cx, y: rect.minY), endPoint: CGPoint(x: c.cx, y: rect.maxY)))
                        }
                    }
                }
                var hot = layer
                hot.blendMode = .plusLighter
                // The filament's brightness is the pluck velocity, carried in this context's opacity.
                var glow = hot
                for c in columns {
                    let rect = c.rect
                    // White-hot filament down the middle
                    if rect.height > 12 {
                        let core = rect.insetBy(dx: rect.width * 0.33, dy: 3)
                        glow.opacity = c.vel
                        glow.fill(Path(roundedRect: core, cornerRadius: core.width / 2), with: .linearGradient(
                            filament, startPoint: CGPoint(x: c.cx, y: core.minY), endPoint: CGPoint(x: c.cx, y: core.maxY)))
                    }
                    // Attack cap on the leading edge (separates fast same-string re-plucks): a highlight, not a lid.
                    let capH = min(4.0, rect.height * 0.5)
                    let cap = CGRect(x: rect.minX + 2, y: rect.minY + 1.2, width: max(2, rect.width - 4), height: capH)
                    layer.fill(Path(roundedRect: cap, cornerRadius: capH / 2), with: .white(0.74))
                }

                // Velocity sparks: embers thrown off the horizon by every pluck (soft halo, hot core, they
                // slow as they climb and cool from white-gold to the note's own register colour)
                for p in particles {
                    let age = now - p.bornAt
                    guard age >= 0, age < p.lifetime else { continue }
                    let frac = age / p.lifetime
                    let alpha = (1.0 - frac) * (1.0 - frac * 0.6)
                    let px = keyX(p.midi) + CGFloat(p.xJitter) * whiteW + CGFloat(p.vx * age * (1.0 - 0.30 * frac))
                    let py = stageH - CGFloat(3.0 + p.vy * age * (1.0 - 0.38 * frac))
                    guard py >= headerFloor, py <= stageH else { continue }
                    let rad = CGFloat(p.radius * (1.0 - frac * 0.45))
                    let note = paints.index(p.midi)
                    let halo = rad * 3.4
                    let gradient = cache.halo(note: note, rgb: paints.rgb[note], alpha: 0.34 * alpha)
                    hot.fill(Path(ellipseIn: CGRect(x: px - halo, y: py - halo, width: halo * 2, height: halo * 2)), with: .radialGradient(
                        gradient, center: CGPoint(x: px, y: py), startRadius: 0, endRadius: halo))
                    hot.fill(Path(ellipseIn: CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)),
                             with: .rgb(paints.rgb[note].mix(.white, 0.30 + 0.45 * (1.0 - frac)), min(1.0, alpha * 1.05)))
                }
            }
        }

        // 4) Top scrim (the musical overlay keeps ≥ 12:1 on the lanes behind it) + venue-tinted bloom
        ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: scrimH)), with: .linearGradient(
            paints.scrim, startPoint: .zero, endPoint: CGPoint(x: 0, y: scrimH)))
        // A soft circular bloom from above the stage: fades to nothing well inside its own edge.
        let bloomR = max(W * 0.50, stageH * 0.9)
        let bloomC = CGPoint(x: W * 0.58, y: -bloomR * 0.42)
        light.fill(Path(ellipseIn: CGRect(x: bloomC.x - bloomR, y: bloomC.y - bloomR, width: bloomR * 2, height: bloomR * 2)), with: .radialGradient(
            paints.bloom, center: bloomC, startRadius: 0, endRadius: bloomR))

        // Continuous time-based key glow (attack flash → sustain → release)
        let keyStates = vis.keyState
        func keyGlow(_ midi: Int) -> Double {
            guard let ks = keyStates[midi] else { return 0.0 }
            if let rel = ks.releaseHost {
                let dt = max(0.0, now - rel)
                return ks.velocity * 0.72 * exp(-dt / 0.14)
            }
            let age = max(0.0, now - ks.onsetHost)
            let attackFlash = 0.35 * exp(-age / 0.08)
            let sustainLevel = ks.velocity * (0.58 + 0.24 * exp(-age / 1.4))
            return min(1.0, sustainLevel + attackFlash)
        }

        // 5) LED horizon bar: breathes with every physical SuperFlux pluck (~15 ms)
        let pulseAge = now - vis.lastHorizonPulseHost
        let pulse = (pulseAge >= 0 && pulseAge < 0.7) ? exp(-pulseAge / 0.12) * min(1.0, vis.lastHorizonPulseStrength) : 0.0
        let accent = theme.accentRGB
        if pulse > 0.01 {
            let washH: CGFloat = 54
            light.fill(Path(CGRect(x: 0, y: stageH - washH, width: W, height: washH)), with: .linearGradient(
                Gradient(stops: [.init(color: paints.accentClear, location: 0), .init(color: accent.color(opacity: 0.26 * pulse), location: 1)]),
                startPoint: CGPoint(x: 0, y: stageH - washH), endPoint: CGPoint(x: 0, y: stageH)))
        }
        // Light spilling up from every sounding key
        for (m, _) in keyStates {
            let g = keyGlow(m)
            guard g > 0.03 else { continue }
            let c = CGPoint(x: keyX(m), y: stageH)
            let gr = whiteW * 1.9
            let note = paints.index(m)
            let gradient = cache.halo(note: note, rgb: paints.rgb[note], alpha: 0.42 * g)
            light.fill(Path(ellipseIn: CGRect(x: c.x - gr, y: c.y - gr, width: gr * 2, height: gr * 2)), with: .radialGradient(
                gradient, center: c, startRadius: 0, endRadius: gr))
        }
        // Fallboard rail under the LED
        ctx.fill(Path(CGRect(x: 0, y: stageH, width: W, height: railH)), with: .linearGradient(
            railShade, startPoint: CGPoint(x: 0, y: stageH), endPoint: CGPoint(x: 0, y: keysY)))
        // The felt line where the fallboard meets the keys: a whisper of the venue accent, not a hard stripe.
        ctx.fill(Path(CGRect(x: 0, y: keysY - 1.0, width: W, height: 1.0)), with: .rgb(accent, 0.20))
        let led = CGRect(x: 0, y: stageH - ledH, width: W, height: ledH)
        ctx.fill(Path(led), with: .rgb(accent, 0.34 + 0.66 * pulse))
        ctx.fill(Path(CGRect(x: 0, y: stageH - ledH, width: W, height: 1)), with: .white(0.10 + 0.55 * pulse))
        if pulse > 0.01 {
            light.fill(Path(CGRect(x: 0, y: stageH - ledH - 9, width: W, height: 12)), with: .linearGradient(
                Gradient(stops: [.init(color: paints.accentClear, location: 0), .init(color: accent.color(opacity: 0.50 * pulse), location: 1)]),
                startPoint: CGPoint(x: 0, y: stageH - ledH - 9), endPoint: CGPoint(x: 0, y: stageH)))
        }

        let keyboardRect = CGRect(x: 0, y: keysY, width: W, height: kbH)
        let scale = ctx.environment.displayScale
        let blackKeys = RousseauVisualizerState.blackKeys
        func octaveLabel(_ m: Int) -> Text {
            Text("C\(m / 12 - 1)")
                .font(.system(size: labelSize, weight: .bold, design: .rounded))
                .foregroundStyle(labelInk)
        }
        /// `live`: drawn straight into the 120 Hz canvas (a lit key), so the octave label comes from the
        /// resolved-text cache; the static ivory bitmap draws its labels once and needs no cache.
        func whiteKey(_ ctx: inout GraphicsContext, index idx: Int, midi m: Int, glow g: Double, live: Bool) {
            let lipH = min(8, max(6, kbH * 0.052))
            let x = CGFloat(idx) * whiteW
            let keyRect = CGRect(x: x + 0.6, y: keysY, width: max(2, whiteW - 1.2), height: kbH - 1)
            let keyPath = roundedBottom(keyRect, 3.5)
            let top = CGPoint(x: x, y: keysY)
            let bottom = CGPoint(x: x, y: keysY + kbH)
            ctx.fill(keyPath, with: .linearGradient(ivory, startPoint: top, endPoint: bottom))

            if g > 0.03 {
                let rgb = paints.rgb[paints.index(m)]
                ctx.fill(keyPath, with: .linearGradient(
                    Gradient(stops: [
                        .init(color: rgb.color(opacity: min(1.0, 1.12 * g)), location: 0.0),
                        .init(color: rgb.mix(.white, 0.22).color(opacity: min(1.0, 0.84 * g)), location: 0.55),
                        .init(color: rgb.mix(.white, 0.50).color(opacity: 0.46 * g), location: 1.0),
                    ]), startPoint: top, endPoint: bottom))
                ctx.fill(Path(CGRect(x: keyRect.minX, y: keysY, width: keyRect.width, height: 2)), with: .white(0.75 * g))
            }

            // Front lip: the playing surface ends in a bright edge, then the key front falls into shade.
            let lip = CGRect(x: keyRect.minX, y: keyRect.maxY - lipH, width: keyRect.width, height: lipH)
            ctx.fill(roundedBottom(lip, 3.5), with: .linearGradient(
                lipShade, startPoint: CGPoint(x: x, y: lip.minY), endPoint: CGPoint(x: x, y: lip.maxY)))
            ctx.fill(Path(CGRect(x: keyRect.minX + 1, y: lip.minY - 1, width: keyRect.width - 2, height: 1)), with: .white(0.85))
            // Bevel down both long edges: lit on the left, in shade on the right.
            ctx.fill(Path(CGRect(x: keyRect.minX, y: keysY + 2, width: 1, height: kbH - lipH - 4)), with: .white(0.62))
            ctx.fill(Path(CGRect(x: keyRect.maxX - 1.2, y: keysY + 2, width: 1.2, height: kbH - 6)), with: .linearGradient(
                bevelShade, startPoint: top, endPoint: bottom))

            if m % 12 == 0, whiteW >= 20 {
                let at = CGPoint(x: x + whiteW / 2, y: keysY + kbH - lipH - labelSize * 0.5 - 6)
                if live {
                    ctx.draw(cache.labels.resolved(m, in: ctx) { octaveLabel(m) }, at: at)
                } else {
                    ctx.draw(octaveLabel(m), at: at)
                }
            }
        }
        cache.ivoryKeys.draw(in: &ctx, size: size, bounds: keyboardRect, style: theme.style, layout: keysY, paint: { layer in
            layer.fill(Path(keyboardRect), with: .color(bed))
            for (idx, midi) in whites.enumerated() { whiteKey(&layer, index: idx, midi: midi, glow: 0, live: false) }
        })
        for (idx, midi) in whites.enumerated() {
            let g = keyGlow(midi)
            guard g > 0.03 else { continue }
            // Restore the dark key bed to avoid accumulating alpha on antialiased edges.
            let x0 = (CGFloat(idx) * whiteW * scale).rounded() / scale
            let x1 = (CGFloat(idx + 1) * whiteW * scale).rounded() / scale
            ctx.fill(Path(CGRect(x: x0, y: keysY, width: x1 - x0, height: kbH)), with: .color(bed))
            whiteKey(&ctx, index: idx, midi: midi, glow: g, live: true)
        }
        // The shadow the fallboard casts on the key tops: a crisp dark line right under the rail, then a
        // soft penumbra — the keys visibly slide in under the fallboard.
        let shadowH: CGFloat = 20
        ctx.fill(Path(CGRect(x: 0, y: keysY, width: W, height: shadowH)), with: .linearGradient(
            fallboardShadow, startPoint: CGPoint(x: 0, y: keysY), endPoint: CGPoint(x: 0, y: keysY + shadowH)))
        ctx.fill(Path(CGRect(x: 0, y: keysY, width: W, height: 1.5)), with: .black(0.55))

        // 7) Raised glossy black keys. A sounding key is a solid, luminous pressed key — a warm glowing
        //    top face, a crisp specular rim and light pooling on the ivory below — never a hollow outline.
        func blackKey(_ ctx: inout GraphicsContext, midi m: Int, glow g: Double) {
            let cx = keyX(m)
            let rect = CGRect(x: cx - blackW / 2, y: keysY, width: blackW, height: blackH)
            let top = CGPoint(x: cx, y: keysY)
            let bottom = CGPoint(x: cx, y: keysY + blackH)
            let lit = g > 0.03
            let k = min(1.0, g * 1.18)
            let rgb = paints.rgb[paints.index(m)]
            // Cast shadow on the ivory (a pressed key sits lower, so its shadow tightens and deepens)
            ctx.fill(roundedBottom(rect.offsetBy(dx: lit ? 1.0 : 1.8, dy: lit ? 3.4 : 2.4).insetBy(dx: -0.8, dy: 0), 3.5),
                     with: .black(lit ? 0.36 + 0.16 * k : 0.36))
            if lit {
                // Warm light spilling down onto the white keys from the glowing key front. Ivory is already
                // near white, so this is a tint (normal blend) — additive light would only bleach it.
                let pool = CGRect(x: cx - blackW * 1.35, y: keysY + blackH - 8, width: blackW * 2.7, height: 34)
                ctx.fill(Path(ellipseIn: pool), with: .radialGradient(
                    Gradient(colors: [rgb.mix(RGB(1.0, 0.62, 0.30), 0.35).color(opacity: 0.40 * k), rgb.color(opacity: 0.0)]),
                    center: CGPoint(x: cx, y: pool.midY - 4), startRadius: 0, endRadius: blackW * 1.35))
            }
            let bodyPath = roundedBottom(rect, 3)
            ctx.fill(bodyPath, with: .linearGradient(ebonyBody, startPoint: top, endPoint: bottom))
            let lip = max(5, blackH * 0.11)
            let press: CGFloat = lit ? 1.6 * CGFloat(k) : 0
            let face = CGRect(x: rect.minX + blackW * 0.13, y: keysY, width: blackW * 0.74, height: blackH - lip + press)
            if lit {
                // Solid glowing body: the whole key is lit from within, darker toward its sides and front lip
                ctx.fill(bodyPath, with: .linearGradient(
                    Gradient(stops: [
                        .init(color: rgb.mix(RGB(0.10, 0.06, 0.05), 0.30).color(opacity: k), location: 0.0),
                        .init(color: rgb.mix(RGB(0.10, 0.06, 0.05), 0.46).color(opacity: k), location: 0.82),
                        .init(color: rgb.mix(RGB(0.06, 0.04, 0.04), 0.66).color(opacity: k), location: 1.0),
                    ]), startPoint: top, endPoint: bottom))
                // Luminous top face
                ctx.fill(roundedBottom(face, 2), with: .linearGradient(
                    Gradient(stops: [
                        .init(color: rgb.mix(.white, 0.20).color(opacity: k), location: 0.0),
                        .init(color: rgb.mix(.white, 0.44).color(opacity: k), location: 0.46),
                        .init(color: rgb.mix(.white, 0.16).color(opacity: k), location: 1.0),
                    ]), startPoint: top, endPoint: CGPoint(x: cx, y: face.maxY)))
                // Crisp specular rim: bright front edge of the face, a lit left edge, a hot streak
                ctx.fill(Path(roundedRect: CGRect(x: face.minX + 0.6, y: face.maxY - 1.6, width: face.width - 1.2, height: 1.6), cornerRadius: 0.8),
                         with: .white(0.92 * k))
                ctx.fill(Path(CGRect(x: face.minX, y: keysY + 2, width: 1.1, height: face.height - 4)), with: .white(0.62 * k))
                ctx.fill(Path(CGRect(x: face.maxX - 1.1, y: keysY + 2, width: 1.1, height: face.height - 4)), with: .white(0.26 * k))
                ctx.fill(Path(roundedRect: CGRect(x: cx - face.width * 0.16, y: keysY + 5, width: face.width * 0.32, height: face.height * 0.54), cornerRadius: face.width * 0.16),
                         with: .linearGradient(Gradient(colors: [Color.white.opacity(0.50 * k), Color.white.opacity(0.0)]),
                                               startPoint: CGPoint(x: cx, y: keysY + 5), endPoint: CGPoint(x: cx, y: keysY + 5 + face.height * 0.54)))
                ctx.stroke(roundedBottom(rect.insetBy(dx: 0.5, dy: 0.5), 3), with: .rgb(rgb.mix(.white, 0.30), 0.80 * k), lineWidth: 1.0)
                // Bloom around the key
                var bloom = ctx
                bloom.blendMode = .plusLighter
                bloom.fill(Path(roundedRect: rect.insetBy(dx: -4.5, dy: -3), cornerRadius: 7), with: .rgb(rgb, 0.20 * k))
            } else {
                // Raised top face with a front bevel
                ctx.fill(roundedBottom(face, 2), with: .linearGradient(ebonyFace, startPoint: top, endPoint: CGPoint(x: cx, y: face.maxY)))
                ctx.fill(Path(CGRect(x: face.minX + 1, y: face.maxY - 1, width: face.width - 2, height: 1)), with: .white(0.16))
                // Gloss streak
                ctx.fill(Path(CGRect(x: face.minX + 1.2, y: keysY + 3, width: 1.4, height: face.height * 0.62)), with: .linearGradient(
                    ebonyGloss, startPoint: CGPoint(x: 0, y: keysY + 3), endPoint: CGPoint(x: 0, y: keysY + 3 + face.height * 0.62)))
            }
        }
        // Raised keys cast onto the ivory and lit keys can spill onto their neighbours.
        // Blit consecutive idle runs in MIDI order, interleaving only the live keys.
        let ebonyBounds = CGRect(x: 0, y: keysY, width: W, height: blackH + 5)
        func idleRun(from first: Int, to end: Int) {
            guard first < end else { return }
            var layer = ctx
            if first > 0 || end < blackKeys.count {
                func boundary(_ i: Int) -> CGFloat {
                    if i == 0 { return 0 }
                    if i == blackKeys.count { return W }
                    let mid = (keyX(blackKeys[i - 1]) + keyX(blackKeys[i])) / 2
                    return (mid * scale).rounded() / scale
                }
                let x = boundary(first)
                layer.clip(to: Path(CGRect(x: x, y: keysY, width: boundary(end) - x, height: blackH + 5)))
            }
            cache.ebonyKeys.draw(in: &layer, size: size, bounds: ebonyBounds, style: theme.style, layout: keysY, paint: { image in
                for m in blackKeys { blackKey(&image, midi: m, glow: 0) }
            })
        }
        var firstIdle = 0
        for (i, midi) in blackKeys.enumerated() {
            let g = keyGlow(midi)
            // At thumbnail sizes adjacent shadows overlap the cached run boundary.
            if g > 0.03 || whiteW < 18 {
                idleRun(from: firstIdle, to: i)
                blackKey(&ctx, midi: midi, glow: g)
                firstIdle = i + 1
            }
        }
        idleRun(from: firstIdle, to: blackKeys.count)
    }
}

// MARK: - Four countable beat pips  ● ○ ○ ○

struct BeatPips: View {
    let signal: StageSignal
    let theme: StageTheme
    var radius: CGFloat = 5
    var spacing: CGFloat = 16
    var lively: Bool = true

    var body: some View {
        TimelineView(.animation(minimumInterval: lively ? 1.0 / 60.0 : 1.0 / 30.0)) { _ in
            Canvas { ctx, size in
                BeatPips.draw(&ctx, center: CGPoint(x: size.width / 2, y: size.height / 2), radius: radius, spacing: spacing,
                              theme: theme, f: signal.frame())
            }
        }
        .frame(width: spacing * 3 + radius * 4 + 8, height: radius * 4 + 6)
        .accessibilityHidden(true)
    }

    /// The current beat is a solid dot (downbeat a touch larger); the other three are open rings.
    static func draw(_ ctx: inout GraphicsContext, center: CGPoint, radius: CGFloat, spacing: CGFloat, theme: StageTheme, f: StageSignal.Frame) {
        let locked = f.clock == .live || f.clock == .steps
        let running = locked || f.clock == .idle
        // Idle rests on beat 1: the pips never walk a bar the band is not playing.
        let current = f.clock == .steps ? (f.stepIndex % 4) : (f.clock == .idle ? 0 : f.beatIndex)
        var light = ctx
        light.blendMode = .plusLighter
        for i in 0..<4 {
            let r = radius * (i == 0 ? 1.18 : 1.0)
            let c = CGPoint(x: center.x + (CGFloat(i) - 1.5) * spacing, y: center.y)
            let dot = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            if running, i == current {
                if locked {
                    let gr = r * (2.0 + 0.9 * CGFloat(f.beatPulse))
                    light.fill(Path(ellipseIn: CGRect(x: c.x - gr, y: c.y - gr, width: gr * 2, height: gr * 2)), with: .radialGradient(
                        Gradient(colors: [theme.accent.opacity(0.55 * (0.35 + 0.65 * f.beatPulse)), theme.accent.opacity(0.0)]),
                        center: c, startRadius: r * 0.6, endRadius: gr))
                }
                ctx.fill(dot, with: .color(locked ? theme.accent : theme.ink.opacity(0.90)))
            } else {
                // Open rings are drawn crisp and bright over a dark under-stroke, so they keep their edge
                // against ribbons, wood or a lit soundhole alike.
                let lw = max(1.8, r * 0.28)
                let ring = Path(ellipseIn: CGRect(x: c.x - r + lw / 2, y: c.y - r + lw / 2, width: r * 2 - lw, height: r * 2 - lw))
                ctx.stroke(ring, with: .color(Color.black.opacity(0.42)), lineWidth: lw + 1.6)
                ctx.stroke(ring, with: .color(theme.ink.opacity(locked ? 0.94 : 0.82)), lineWidth: lw)
            }
        }
    }
}

// MARK: - Glow stage chrome (shared by the Piano and Fretboard lenses)

extension View {
    /// The one stage container both glow lenses wear: 12 pt continuous corners and a 1 px hairline, so
    /// switching Stage / Piano / Fretboard never moves or resizes anything.
    /// The top edge has no hard line: the hairline fades out toward it, so the stage melts into the venue.
    func glowStageFrame() -> some View {
        self
            .clipShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(stops: [
                            .init(color: Color.white.opacity(0.0), location: 0.0),
                            .init(color: Color.white.opacity(0.035), location: 0.14),
                            .init(color: Color.white.opacity(0.10), location: 0.34),
                            .init(color: Color.white.opacity(0.10), location: 1.0),
                        ], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
            )
    }

    /// Worn by the glow canvases (never by the header text above them): the top of the obsidian stage
    /// dissolves into the venue's ambient light instead of ending in a black box.
    func glowStageTopBlend() -> some View {
        self.mask(
            VStack(spacing: 0) {
                LinearGradient(stops: [
                    .init(color: Color.black.opacity(0.10), location: 0.0),
                    .init(color: Color.black.opacity(0.46), location: 0.34),
                    .init(color: Color.black.opacity(0.84), location: 0.70),
                    .init(color: Color.black, location: 1.0),
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: GlowStageHeader.height * 0.92)
                Color.black
            }
        )
    }
}

// MARK: - The centred musical header
//
// Everything you read while playing sits in a single strip at the top centre, sized for a music stand
// three metres away:   BAR 6 · 2 OF 2            NEXT →
//                                 D7   ● ○ ○ ○   Am7
// Now on the left, the countable beat in the middle, what is coming on the right — one glance, no corners.
// In Solo Glow the same strip simply names what your guitar is sounding. Below it, one quiet line spells
// the voicing (and, on the fretboard, where on the neck it sits).

struct GlowStageHeader: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState
    var instrument: SoloVisualizerMode = .piano
    /// Fretboard only: the neck zone of the shape that is sounding (or, dimmed, the last one that was).
    /// Read whenever the voicing changes — event rate, never per frame.
    var neckZone: (() -> (label: String, sounding: Bool)?)? = nil

    /// 12 pt inset + captions (20) + chords (88) + 3 + voicing line (24): sized to read from three metres —
    /// a 76 pt hero and a 54 pt NEXT chord whose quality suffix (`m7`, `♯11`, `♭5`) is heavy enough to carry.
    nonisolated static let height: CGFloat = 147

    nonisolated private static let heroSize: CGFloat = 76
    private static let nextSize: CGFloat = 54
    private static let cellWidth: CGFloat = 320
    private static let gap: CGFloat = 28
    private static let captionSize: CGFloat = 13
    private static let captionHeight: CGFloat = 20
    private static let chordHeight: CGFloat = 88

    var body: some View {
        let theme = vm.theme
        VStack(spacing: 3) {
            if solo {
                soloHeader(theme: theme)
            } else {
                lockup(theme: theme)
            }
            voicingLine(theme: theme)
                .frame(height: 24)
        }
        .padding(.horizontal, 22)
        .padding(.top, 12)
    }

    private var solo: Bool { vm.phase == .soloMonitor }

    private var isCountIn: Bool {
        if case .countingIn = vm.phase { return true }
        return false
    }

    private var heroCaption: String {
        switch vm.phase {
        case .jamming: return vm.barPositionCaption      // `BAR 1 OF 4` — the loop count lives in the narration strip
        case .countingIn: return "COUNT-IN"
        default: return "NOW"
        }
    }

    // MARK: Band lockup: now · beat · next

    private func lockup(theme: StageTheme) -> some View {
        let anticipating = vm.isAnticipatingChange
        let ahead = vm.lookahead
        let cueColor: Color = anticipating ? theme.accent : theme.ink.opacity(ahead.isHold ? 0.80 : 0.90)
        let pips = BeatPips(signal: vm.signal, theme: theme, radius: 8.5, spacing: 27, lively: vm.phase != .idle)
        // Count-in: the right cell names the chord you enter on. Otherwise: the next *different* chord.
        let cueTitle = isCountIn ? "ENTRY" : ahead.title
        // `HOLD · 3 BARS` rides quietly in front of the arrival cue (`A7 AT BAR 5 →`) where it fits.
        let cueDetail = isCountIn ? nil : ahead.detail
        let cueChord = isCountIn ? vm.currentChord : (ahead.chord ?? vm.currentChord)
        let cueArrow = isCountIn || ahead.chord != nil
        let cueOpacity = isCountIn || anticipating ? 1.0 : (ahead.chord == nil ? 0.46 : (ahead.isHold ? 0.88 : 0.96))
        return VStack(spacing: 0) {
            // Captions share one line…
            HStack(spacing: GlowStageHeader.gap) {
                Text(heroCaption)
                    .stageLabel(vm.phase == .jamming ? theme.accent : theme.ink.opacity(0.92), size: GlowStageHeader.captionSize)
                    .monospacedDigit()
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                    .frame(width: GlowStageHeader.cellWidth, alignment: .trailing)
                pips.hidden().frame(height: 1)
                ViewThatFits(in: .horizontal) {
                    cueCaption(title: cueTitle, detail: cueDetail, arrow: cueArrow, color: cueColor, theme: theme)
                    cueCaption(title: cueTitle, detail: nil, arrow: cueArrow, color: cueColor, theme: theme)
                }
                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                .frame(width: GlowStageHeader.cellWidth, alignment: .leading)
            }
            .frame(height: GlowStageHeader.captionHeight)
            // …and the two chords share one baseline, with the beat counted between them.
            HStack(alignment: .firstTextBaseline, spacing: GlowStageHeader.gap) {
                Group {
                    if case .countingIn(let beat, _) = vm.phase {
                        Text("\(beat)")
                            .font(.system(size: GlowStageHeader.heroSize, weight: theme.heroWeight, design: theme.heroDesign))
                            .monospacedDigit()
                            .foregroundStyle(beat == 1 ? theme.accent : Color.white)
                    } else {
                        ChordGlyph(label: vm.currentChord, size: GlowStageHeader.heroSize, design: theme.heroDesign, weight: theme.heroWeight,
                                   color: .white, bassColor: theme.accent, minScale: 0.55)
                            .id(vm.currentChord)
                            .transition(.opacity)
                    }
                }
                .shadow(color: .black.opacity(0.50), radius: 6, y: 2)
                .frame(width: GlowStageHeader.cellWidth, alignment: .trailing)
                pips
                    .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + GlowStageHeader.heroSize * 0.34 }
                ChordGlyph(label: cueChord, size: GlowStageHeader.nextSize,
                           design: theme.heroDesign, weight: theme.heroWeight,
                           color: Color.white.opacity(cueOpacity), bassColor: theme.accent, minScale: 0.55)
                    .id(cueChord)
                    .transition(.opacity)
                    .shadow(color: .black.opacity(0.50), radius: 5, y: 2)
                    .frame(width: GlowStageHeader.cellWidth, alignment: .leading)
            }
            .frame(height: GlowStageHeader.chordHeight)
        }
        .animation(.easeOut(duration: 0.14), value: vm.currentChord)
        .animation(.easeOut(duration: 0.16), value: cueChord)
        .animation(.easeOut(duration: 0.16), value: anticipating)
    }

    private func cueCaption(title: String, detail: String?, arrow: Bool, color: Color, theme: StageTheme) -> some View {
        HStack(spacing: 7) {
            if let detail = detail {
                Text(detail).stageLabel(theme.ink.opacity(0.66), size: GlowStageHeader.captionSize * 0.90)
                    .monospacedDigit()
                    .lineLimit(1)
                Circle().fill(theme.ink.opacity(0.36)).frame(width: 3, height: 3)
            }
            Text(title).stageLabel(color, size: GlowStageHeader.captionSize)
                .monospacedDigit()
                .lineLimit(1)
            if arrow {
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .heavy))
                    .foregroundStyle(color)
            }
        }
        .fixedSize()
    }

    // MARK: Solo header: just what your guitar is sounding

    private func soloHeader(theme: StageTheme) -> some View {
        VStack(spacing: 0) {
            Text("YOU'RE PLAYING")
                .stageLabel(theme.ink.opacity(0.90), size: GlowStageHeader.captionSize)
                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                .frame(height: GlowStageHeader.captionHeight)
            Group {
                if let hero = vis.heroLabel {
                    ChordGlyph(label: hero, size: GlowStageHeader.heroSize, design: theme.heroDesign, weight: theme.heroWeight,
                               color: .white, bassColor: theme.accent, minScale: 0.55)
                } else {
                    Text("Listening…")
                        .font(.system(size: 44, weight: .bold, design: theme.heroDesign))
                        .foregroundStyle(Color.white.opacity(0.92))
                }
            }
            .shadow(color: .black.opacity(0.50), radius: 6, y: 2)
            .frame(height: GlowStageHeader.chordHeight)
            .frame(maxWidth: 560)
        }
    }

    // MARK: Voicing line: the notes ringing now (+ where on the neck)

    @ViewBuilder
    private func voicingLine(theme: StageTheme) -> some View {
        let sounding = vis.voicing
        let shown = sounding.isEmpty ? vis.lastVoicing : sounding
        if !shown.isEmpty, vm.phase == .jamming || solo {
            HStack(spacing: 7) {
                Image(systemName: "music.note")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(theme.accent.opacity(sounding.isEmpty ? 0.70 : 1.0))
                Text(shown.map { RousseauVisualizerState.prettyNoteName($0) }.joined(separator: "  •  "))
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(sounding.isEmpty ? 0.74 : 0.95))
                    .lineLimit(1)
                if let zone = neckZone?() {
                    neckPill(zone.label, lit: zone.sounding && !sounding.isEmpty, theme: theme)
                        .padding(.leading, 5)
                }
            }
        } else {
            Text(voicingHint)
                .font(.system(size: 13.5, weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.84))
                .lineLimit(1)
        }
    }

    /// `OPEN POSITION` / `FRETS 5–8`: a quiet capsule in the venue accent, never louder than the notes.
    private func neckPill(_ label: String, lit: Bool, theme: StageTheme) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(theme.accent.opacity(lit ? 0.95 : 0.60))
                .frame(width: 4.5, height: 4.5)
            Text(label.uppercased())
                .stageLabel(theme.ink.opacity(lit ? 0.90 : 0.72), size: 9.5)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: 18)
        .background(Capsule().fill(theme.accent.opacity(lit ? 0.13 : 0.07)))
        .overlay(Capsule().strokeBorder(theme.accent.opacity(lit ? 0.34 : 0.20), lineWidth: 1))
        .accessibilityLabel(Text("Neck position: \(label)"))
    }

    private var voicingHint: String {
        let fretboard = instrument == .fretboard
        switch vm.phase {
        case .soloMonitor:
            return fretboard
                ? "Pluck a string or strum a chord — every note lights its fret"
                : "Pluck a string or strum a chord — every note lights its key"
        case .jamming:     return "Play along — the notes you sound appear here"
        case .countingIn:  return "Four clicks, then you're in"
        default:
            guard fretboard else { return "Press Space to jam, and your guitar lights up the keys" }
            let chord = ChordParts(vm.currentChord).plain
            if let shape = vm.capoShapeCaption(for: vm.currentChord) {
                return "\(chord) waits on the neck as a \(shape) above the capo — press Space to light it up"
            }
            return "\(chord) waits on the neck — press Space to jam and light it up"
        }
    }
}

// MARK: - Solo Glow chord trail  ·  HEARD  D → A → Bm → G  [ Jam These → ]
//
// A dark frosted capsule docked directly under the header band: the last few chords your guitar sounded,
// and one click that turns them into the chart and hands you to the band. It is nearly opaque (0.94) with
// a crisp hairline, and both glow canvases extend their top scrim beneath it (`shelter`), so a rising
// ribbon can never tangle with its text.

struct SoloChordTrail: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    nonisolated static let height: CGFloat = 36
    /// Extra top scrim the glow canvases keep solid in Solo Glow: the pill plus its breathing room.
    nonisolated static let shelter: CGFloat = height + 14

    var body: some View {
        let theme = vm.theme
        let chords = vis.recentChords
        Group {
            if vm.phase == .soloMonitor, !chords.isEmpty {
                HStack(spacing: 12) {
                    Text("HEARD")
                        .stageLabel(theme.ink.opacity(0.80), size: 10)
                    HStack(spacing: 8) {
                        ForEach(Array(chords.enumerated()), id: \.offset) { idx, chord in
                            if idx > 0 {
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 8.5, weight: .heavy))
                                    .foregroundStyle(theme.ink.opacity(0.56))
                            }
                            Text(ChordParts(chord).plain)
                                .font(.system(size: 15.5, weight: .bold, design: .rounded))
                                .foregroundStyle(idx == chords.count - 1 ? theme.accent : Color.white.opacity(0.94))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    Button { vm.jamFromSoloChordTrail() } label: {
                        HStack(spacing: 5) {
                            Text("Jam These")
                                .font(.system(size: 12, weight: .heavy, design: .rounded))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .heavy))
                        }
                        .foregroundStyle(Color.black.opacity(0.86))
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background(Capsule().fill(theme.accent.opacity(0.94)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(StagePressStyle(scale: 0.95))
                    .help("Use these chords as the chart, close Solo Glow and land on the Stage — then press Space")
                    .accessibilityLabel(Text("Jam on these chords"))
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                .frame(height: SoloChordTrail.height)
                .background(Capsule().fill(Color.white.opacity(0.045)))
                .background(Capsule().fill(Color(red: 0.035, green: 0.038, blue: 0.055).opacity(0.94)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.20), lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 9, y: 3)
                .fixedSize()
                .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
        .animation(.easeOut(duration: 0.22), value: chords)
        .padding(.top, GlowStageHeader.height + 5)
    }
}

// MARK: - Piano stage (canvas + the shared header)

struct RousseauStageView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    var body: some View {
        ZStack(alignment: .top) {
            RousseauCanvas(vis: vis, theme: vm.theme, solo: vm.phase == .soloMonitor)
                .glowStageTopBlend()
            GlowStageHeader(vm: vm, vis: vis, instrument: .piano)
            SoloChordTrail(vm: vm, vis: vis)
        }
        .glowStageFrame()
    }
}
