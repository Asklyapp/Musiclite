import Foundation
import AVFoundation

/// A finished, pre-rendered transition: a short audio file that starts with the end of the outgoing song
/// (identical audio, so the switch is invisible), blends into the incoming song and ends inside it.
struct RenderedTransition {
    let key: String                       // "currentID>nextID"
    let url: URL
    let plan: AMPlan
    let fileStart: Double                 // outgoing-song time of the file's first frame
    let cueTime: Double                   // file time at which the incoming song's cue lands
    let spliceTime: Double                // file time at which playback can hand over to the plain incoming song
    let spliceSong: Double                // incoming-song time at that moment
    let duration: Double                  // file length in seconds
    let knots: [(file: Double, song: Double)]   // file time -> incoming-song time (piecewise linear)

    /// Incoming-song time at a given file time.
    func songTime(atFile t: Double) -> Double {
        guard let first = knots.first else { return t }
        if t <= first.file { return first.song }
        for i in 1..<knots.count where t <= knots[i].file {
            let a = knots[i - 1], b = knots[i]
            let u = (t - a.file) / max(1e-9, b.file - a.file)
            return a.song + u * (b.song - a.song)
        }
        return knots.last?.song ?? t
    }
}

/// Plans and renders transitions with the C++ core (AutomixCore) and Rubber Band.
enum TransitionRenderer {
    static let directory: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("automix-transitions", isDirectory: true)
        try? FileManager.default.removeItem(at: d)          // leftovers of a previous run
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Builds the C song description (pointers valid only inside `body`).
    private static func withSong<R>(_ a: TrackAnalysis, duration: Double, _ body: (UnsafePointer<AMSong>) -> R) -> R? {
        guard let beats = a.beats, beats.count >= 40,
              let bars = a.bars, bars.count >= 10,
              let curves = a.curves, curves.count == Int(AM_NCURVES),
              let step = a.curveStep else { return nil }
        let n = curves.map { $0.count }.min() ?? 0
        guard n > 8 else { return nil }
        let secs: [Double] = a.sections ?? []
        // all six curves in one contiguous block: curve c starts at c * n
        var flat: [UInt8] = []
        flat.reserveCapacity(6 * n)
        for c in curves { flat.append(contentsOf: c.prefix(n)) }
        return beats.withUnsafeBufferPointer { (bp: UnsafeBufferPointer<Double>) -> R in
            bars.withUnsafeBufferPointer { (brp: UnsafeBufferPointer<Int32>) -> R in
                secs.withUnsafeBufferPointer { (sp: UnsafeBufferPointer<Double>) -> R in
                    flat.withUnsafeBufferPointer { (fp: UnsafeBufferPointer<UInt8>) -> R in
                        var s = AMSong()
                        s.beats = bp.baseAddress
                        s.nBeats = Int32(bp.count)
                        s.bars = brp.baseAddress
                        s.nBars = Int32(brp.count)
                        s.duration = duration
                        s.musicStart = a.musicStart
                        s.musicEnd = min(a.musicEnd, duration)
                        s.key = Int32(a.key ?? -1)
                        s.keyConf = a.keyConf ?? 0
                        s.clarity = a.clarity ?? 0
                        s.tempoConf = a.tempoConf
                        s.curveStep = step
                        s.nCurve = Int32(n)
                        let base = fp.baseAddress!
                        s.full = UnsafePointer(base)
                        s.low = UnsafePointer(base + n)
                        s.mid = UnsafePointer(base + 2 * n)
                        s.high = UnsafePointer(base + 3 * n)
                        s.perc = UnsafePointer(base + 4 * n)
                        s.vocal = UnsafePointer(base + 5 * n)
                        s.sections = sp.baseAddress
                        s.nSections = Int32(sp.count / 6)
                        return body(&s)
                    }
                }
            }
        }
    }

    /// The style the previous transition used: the planner prefers a different one when it is nearly as good (variety).
    private static let styleLock = NSLock()
    private static var lastStyleValue: Int32 = -1
    static var lastStyle: Int32 {
        get { styleLock.lock(); defer { styleLock.unlock() }; return lastStyleValue }
        set { styleLock.lock(); lastStyleValue = newValue; styleLock.unlock() }
    }

    /// Picks the exit point in the outgoing song and the entry point in the incoming one. Fast; safe on the main thread.
    static func plan(a: TrackAnalysis, aDuration: Double, b: TrackAnalysis, bDuration: Double, notBefore: Double, exclude: UInt32 = 0) -> AMPlan? {
        var plan = AMPlan()
        let last = lastStyle
        let ok: Int32? = withSong(a, duration: aDuration) { (pa: UnsafePointer<AMSong>) -> Int32 in
            let r: Int32? = withSong(b, duration: bDuration) { (pb: UnsafePointer<AMSong>) -> Int32 in
                // `exclude` = styles whose render already failed for this pair: the next-best style is planned instead of a plain crossfade.
                return am_plan_ex(pa, pb, notBefore, exclude, last, &plan)
            }
            return r ?? 0
        }
        guard let r = ok, r == 1, plan.ok == 1 else { return nil }
        return plan
    }

    /// Why `plan` found nothing (for the log only).
    static func whyNoPlan(a: TrackAnalysis?, b: TrackAnalysis?) -> String {
        guard let a = a, let b = b else { return "analysis of one of the songs is not finished yet" }
        func problem(_ x: TrackAnalysis, _ who: String) -> String? {
            if x.beats == nil || x.bars == nil || x.curves == nil { return "\(who): analysis has no whole-song beat grid (analysis failed or old cache)" }
            return nil
        }
        if let m = problem(a, "outgoing") { return m }
        if let m = problem(b, "incoming") { return m }
        return String(format: "none of the transition styles fit (tempo %.0f vs %.0f BPM, beat clarity %.2f / %.2f)",
                      a.bpm, b.bpm, a.clarityAll ?? 0, b.clarityAll ?? 0)
    }

    private static func statusText(_ s: Int32) -> String {
        switch s {
        case 1: return "bad input (audio window or time map out of range)"
        case 2: return "time-stretch failed"
        case 3: return "the two songs' beats could not be brought together"
        default: return "code \(s)"
        }
    }

    private struct Window {
        var l: [Float]
        var r: [Float]
        var sampleRate: Double
        var start: Double
    }

    /// Reads part of a song with the same decoder the player uses, so frame positions match playback.
    private static func readWindow(_ url: URL, from: Double, to: Double) -> Window? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let fmt = f.processingFormat
        let sr = fmt.sampleRate
        guard sr > 0 else { return nil }
        let start = max(0, Int64((from * sr).rounded(.down)))
        let end = min(f.length, Int64((to * sr).rounded(.up)))
        guard end - start > 4096 else { return nil }
        f.framePosition = start
        let total = AVAudioFrameCount(end - start)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total) else { return nil }
        do { try f.read(into: buf, frameCount: total) } catch { return nil }
        let n = Int(buf.frameLength)
        guard n > 4096, let ch = buf.floatChannelData else { return nil }
        let left = Array(UnsafeBufferPointer(start: ch[0], count: n))
        let right = fmt.channelCount > 1 ? Array(UnsafeBufferPointer(start: ch[1], count: n)) : left
        return Window(l: left, r: right, sampleRate: sr, start: Double(start) / sr)
    }

    /// Renders the transition into a temporary file. Slow (a few seconds): call from a background queue.
    static func render(plan p: AMPlan, cur: Track, next: Track, key: String) -> RenderedTransition? {
        let t0 = Date()
        guard let wa = readWindow(cur.url, from: p.aFrom, to: p.aTo),
              let wb = readWindow(next.url, from: p.bFrom, to: p.bTo) else {
            AutomixLog.shared.log("RENDER FAILED  \(AutomixLog.name(cur)) -> \(AutomixLog.name(next)): could not read audio from the files")
            return nil
        }
        var plan = p
        var info = AMRenderInfo()
        let handle: UnsafeMutableRawPointer? = wa.l.withUnsafeBufferPointer { al in
            wa.r.withUnsafeBufferPointer { ar in
                wb.l.withUnsafeBufferPointer { bl in
                    wb.r.withUnsafeBufferPointer { br -> UnsafeMutableRawPointer? in
                        var aa = AMAudio(left: al.baseAddress, right: ar.baseAddress, frames: Int64(al.count),
                                         sampleRate: wa.sampleRate, startTime: wa.start)
                        var ba = AMAudio(left: bl.baseAddress, right: br.baseAddress, frames: Int64(bl.count),
                                         sampleRate: wb.sampleRate, startTime: wb.start)
                        return am_render(&plan, &aa, &ba, 0, &info)
                    }
                }
            }
        }
        guard let h = handle, info.status == 0, info.frames > 4096, info.sampleRate > 0 else {
            AutomixLog.shared.log("RENDER FAILED  \(AutomixLog.name(cur)) -> \(AutomixLog.name(next)): " + statusText(info.status))
            return nil
        }
        defer { am_render_free(h) }

        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: info.sampleRate, channels: 2, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(info.frames)),
              let ch = buf.floatChannelData else { return nil }
        am_render_copy(h, ch[0], ch[1])
        buf.frameLength = AVAudioFrameCount(info.frames)

        let url = directory.appendingPathComponent(UUID().uuidString + ".caf")
        do {
            var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                                     commonFormat: .pcmFormatFloat32, interleaved: false)
            try file?.write(from: buf)
            file = nil                                       // closes the file
        } catch {
            try? FileManager.default.removeItem(at: url)
            AutomixLog.shared.log("RENDER FAILED  \(AutomixLog.name(cur)) -> \(AutomixLog.name(next)): could not write the transition file (\(error.localizedDescription))")
            return nil
        }

        var knots: [(file: Double, song: Double)] = []
        var i: Int32 = 0
        var ft = 0.0, st = 0.0
        while am_render_knot(h, i, &ft, &st) != 0 {
            knots.append((file: ft, song: st))
            i += 1
        }
        guard knots.count >= 2 else {
            try? FileManager.default.removeItem(at: url)
            AutomixLog.shared.log("RENDER FAILED  \(AutomixLog.name(cur)) -> \(AutomixLog.name(next)): empty time map")
            return nil
        }
        let styleName = String(cString: am_style_name(p.style))
        var fxBuf = [CChar](repeating: 0, count: 120)
        am_fx_describe(p.fx, &fxBuf, 120)
        let fxName = String(cString: fxBuf)
        if p.style >= Int32(AM_STYLE_FILTER_FADE) {
            // No tempo lock in these styles: the new song lands on its own grid; `lagMs` is how far it was moved to sit on the old song's kicks.
            AutomixLog.shared.log(String(format: "RENDER OK      %@ -> %@ (%@, effects: %@): %.1fs of audio rendered in %.1fs | new song moved %.1f ms to sit on the old song's beat (agreeing beats %.0f of 8), loudness trim %.1f dB, peak %.2f",
                                         AutomixLog.name(cur), AutomixLog.name(next), styleName, fxName, Double(info.frames) / info.sampleRate,
                                         Date().timeIntervalSince(t0), info.lagMs, info.lagConf, info.trimDb, info.peak))
        } else {
            AutomixLog.shared.log(String(format: "RENDER OK      %@ -> %@ (%@, effects: %@): %.1fs of audio rendered in %.1fs | tempo: outgoing x%.3f, incoming x%.3f | beat offset corrected %.1f ms (confidence %.1f), drift left %.1f ms, grid drift fixed (old song %.1f ms, new song %.1f ms), loudness trim %.1f dB, peak %.2f",
                                         AutomixLog.name(cur), AutomixLog.name(next), styleName, fxName, Double(info.frames) / info.sampleRate,
                                         Date().timeIntervalSince(t0), 1.0 / max(0.01, p.vA), p.rhoB, info.lagMs, info.lagConf, info.residualMs, info.gridFixA, info.gridFixB, info.trimDb, info.peak))
        }
        lastStyle = p.style
        return RenderedTransition(key: key, url: url, plan: p, fileStart: info.fileStart, cueTime: info.cueTime,
                                  spliceTime: info.spliceTime, spliceSong: info.spliceSong,
                                  duration: Double(info.frames) / info.sampleRate, knots: knots)
    }
}
