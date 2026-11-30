import Foundation
import AVFoundation

// MARK: - Analysis result (cached on disk)

/// Everything the planner knows about a song. The analysis itself (tempo, beat grid, bar lines, sections, drum / vocal curves, key)
/// is done by the C++ core (AutomixCore/automix_analyze.cpp); this struct only stores its results so they survive app restarts.
struct TrackAnalysis: Codable {
    var v: Int
    var modified: Double
    var period: Double        // seconds per beat (0 = unknown)
    var tempoConf: Double     // how sharp the beat is over the whole song
    var musicStart: Double    // first audible moment (skips leading silence)
    var musicEnd: Double      // last audible moment (skips trailing silence)
    /// Level of the song's loud parts in dB (a loudness proxy).
    var refDb: Double? = nil
    /// Musical key: 0...11 = major (C, C#, D ...), 12...23 = minor. `keyConf` says how clear it is (0...1).
    var key: Int? = nil
    var keyConf: Double? = nil
    /// Every beat of the whole song (seconds), from a drift-following beat tracker.
    var beats: [Double]? = nil
    /// Beat-list index of every bar start. The bar phase can change inside a song, so this is a list, not one number.
    var bars: [Int32]? = nil
    /// How much stronger the onsets are on the beats than between them (higher = steadier, clearer beat).
    var clarity: Double? = nil
    /// Curves every `curveStep` seconds from time 0: full band, bass, mids, highs, drums, vocal-ness (see AM_CURVE_*).
    var curveStep: Double? = nil
    var curves: [Data]? = nil
    /// Song sections, 6 numbers each: start, end, energy dB, vocal 0...1, drum dB, kind (verse / drop / break / intro / outro).
    var sections: [Double]? = nil

    var bpm: Double { period > 0 ? 60 / period : 0 }
    var clarityAll: Double? { clarity }

    /// Used when analysis fails: no beat info, the planner then has nothing to work with and a plain crossfade is used.
    static func neutral(modified: Double) -> TrackAnalysis {
        TrackAnalysis(v: AutomixStore.version, modified: modified, period: 0, tempoConf: 0, musicStart: 0, musicEnd: 1e9)
    }
}

// MARK: - Cache + background queue

final class AutomixStore {
    static let shared = AutomixStore()
    static let version = 7   // 7: analysis moved to the C++ core (bar list, sections, drum / vocal curves); every song is re-analyzed

    private let lock = NSLock()
    private var dict: [String: TrackAnalysis] = [:]
    private var pending = Set<String>()
    private let queue = DispatchQueue(label: "automix.analysis", qos: .utility)

    private var fileURL: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("automix.json")
    }

    private init() {
        if let d = try? Data(contentsOf: fileURL),
           let m = try? JSONDecoder().decode([String: TrackAnalysis].self, from: d) { dict = m }
    }

    /// Lite: a song's `modified` is not stable for online songs (play date), so the file's own modification date is the cache key.
    static func stamp(_ t: Track) -> Double {
        let d = (try? FileManager.default.attributesOfItem(atPath: t.url.path)[.modificationDate] as? Date) ?? nil
        return d?.timeIntervalSince1970 ?? 0
    }

    private func valid(_ a: TrackAnalysis?, _ t: Track) -> TrackAnalysis? {
        guard let a = a, a.v == Self.version, abs(a.modified - Self.stamp(t)) < 1 else { return nil }
        return a
    }

    func get(_ t: Track) -> TrackAnalysis? {
        lock.lock(); defer { lock.unlock() }
        return valid(dict[t.id], t)
    }

    /// Queues a background analysis if this song has not been analyzed yet.
    func request(_ t: Track) {
        lock.lock()
        if valid(dict[t.id], t) != nil || pending.contains(t.id) { lock.unlock(); return }
        pending.insert(t.id)
        lock.unlock()
        let id = t.id, url = t.url, mod = Self.stamp(t)
        queue.async { [weak self] in
            let result = AutomixAnalyzer.analyze(url: url, modified: mod) ?? TrackAnalysis.neutral(modified: mod)
            guard let self = self else { return }
            self.lock.lock()
            self.dict[id] = result
            self.pending.remove(id)
            let snapshot = self.dict
            self.lock.unlock()
            if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: self.fileURL) }
        }
    }
}

// MARK: - Analyzer: decode the song, let the C++ core analyse it

enum AutomixAnalyzer {
    /// The core is tuned for 22.05 kHz mono.
    static let sr = 22050.0

    /// Decodes the whole song to mono float samples (22.05 kHz) with AVAssetReader.
    private static func decode(url: URL) -> [Float]? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sr
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading() else { return nil }

        var samples: [Float] = []
        let seconds = asset.duration.seconds
        if seconds.isFinite && seconds > 0 { samples.reserveCapacity(Int(seconds * sr) + 4096) }
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let len = CMBlockBufferGetDataLength(bb)
            let count = len / MemoryLayout<Float>.size
            if count == 0 { continue }
            var chunk = [Float](repeating: 0, count: count)
            let ok = chunk.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: base) == kCMBlockBufferNoErr
            }
            if ok { samples.append(contentsOf: chunk) }
        }
        if reader.status == .failed { return nil }
        return samples
    }

    static func analyze(url: URL, modified: Double) -> TrackAnalysis? {
        guard var samples = decode(url: url), samples.count > Int(sr * 20) else { return nil }
        let count = Int64(samples.count)
        let handle: UnsafeMutableRawPointer? = samples.withUnsafeBufferPointer { bp -> UnsafeMutableRawPointer? in
            return am_analyze(bp.baseAddress, count, sr)
        }
        samples = []                                  // the song is no longer needed: free the memory before copying the results
        guard let h = handle else { return nil }
        defer { am_analysis_free(h) }

        var info = AMAnalysisInfo()
        am_analysis_info(h, &info)
        guard info.nBeats >= 40, info.nBars >= 10, info.nCurve > 8 else { return nil }

        var beats = [Double](repeating: 0, count: Int(info.nBeats))
        beats.withUnsafeMutableBufferPointer { bp in am_analysis_beats(h, bp.baseAddress) }

        var bars = [Int32](repeating: 0, count: Int(info.nBars))
        bars.withUnsafeMutableBufferPointer { bp in am_analysis_bars(h, bp.baseAddress) }

        var curves: [Data] = []
        for c in 0..<Int(AM_NCURVES) {
            var bytes = [UInt8](repeating: 0, count: Int(info.nCurve))
            bytes.withUnsafeMutableBufferPointer { bp in am_analysis_curve(h, Int32(c), bp.baseAddress) }
            curves.append(Data(bytes))
        }

        var sections = [Double](repeating: 0, count: Int(info.nSections) * 6)
        if info.nSections > 0 {
            sections.withUnsafeMutableBufferPointer { bp in am_analysis_sections(h, bp.baseAddress) }
        }

        var a = TrackAnalysis(v: AutomixStore.version, modified: modified, period: info.period, tempoConf: info.tempoConf,
                              musicStart: info.musicStart, musicEnd: info.musicEnd)
        a.refDb = info.refDb
        a.key = info.key >= 0 ? Int(info.key) : nil
        a.keyConf = info.keyConf
        a.beats = beats
        a.bars = bars
        a.clarity = info.clarity
        a.curveStep = info.curveStep
        a.curves = curves
        a.sections = sections
        return a
    }
}
