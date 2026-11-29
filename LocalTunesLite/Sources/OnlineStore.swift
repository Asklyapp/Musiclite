import UIKit

/// Everything about online songs that has to survive a restart (details, which YouTube video was matched)
/// plus the on-disk audio. Plain class + a private lock: it is called from several threads.
final class OnlineStore {
    static let shared = OnlineStore()

    struct Meta: Codable {
        var id: String, title: String, artist: String, album: String
        var year: Int, duration: Double
        var cover: String?
        var played: Date?
        var ytID: String?
        var pinned: Bool?             // downloaded on purpose: never removed by the cache cleaner
    }

    private let lock = NSLock()
    private var known: [String: Meta] = [:]
    private var onDisk = Set<String>()
    private var waiters: [String: [(Error?) -> Void]] = [:]
    private var urgentWanted = Set<String>()
    private var skipped = Set<String>()
    private var bumpPending = false

    static let dir: URL = {
        let fm = FileManager.default
        var base = appSupportDir().appendingPathComponent("Audio", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? base.setResourceValues(v)
        return base
    }()
    static func fileURL(_ id: String) -> URL { dir.appendingPathComponent(id.replacingOccurrences(of: ":", with: "_") + ".m4a") }
    static func id(fromFile u: URL) -> String {
        var n = u.deletingPathExtension().lastPathComponent
        if let r = n.range(of: "_") { n.replaceSubrange(r, with: ":") }
        return n
    }
    static func partURL(_ id: String) -> URL { fileURL(id).appendingPathExtension("part") }
    private let metaURL = appSupportDir().appendingPathComponent("online.json")

    init() {
        if let d = try? Data(contentsOf: metaURL), let m = try? JSONDecoder().decode([String: Meta].self, from: d) { known = m }
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] where f.pathExtension == "m4a" {
            if ((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 20_000 { onDisk.insert(Self.id(fromFile: f)) }
        }
    }

    private func save() {
        DiskWriter.shared.schedule(metaURL, delay: 0.5) { [weak self] in
            guard let self = self else { return nil }
            self.lock.lock(); let snapshot = self.known; self.lock.unlock()
            return try? JSONEncoder().encode(snapshot)
        }
        lock.lock()
        if bumpPending { lock.unlock(); return }
        bumpPending = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); self.bumpPending = false; self.lock.unlock()
            NotificationCenter.default.post(name: .onlineChanged, object: nil)
        }
    }

    // MARK: Saved songs

    private func track(_ m: Meta) -> Track {
        Track(id: m.id, url: Self.fileURL(m.id), title: m.title, artist: m.artist, album: m.album, year: m.year,
              duration: m.duration, artwork: nil, modified: m.played ?? .distantPast, artworkURL: m.cover.flatMap { URL(string: $0) })
    }
    var allTracks: [Track] { lock.lock(); defer { lock.unlock() }; return known.values.map(track) }
    /// Songs that were played, newest first.
    var recent: [Track] {
        lock.lock(); defer { lock.unlock() }
        return known.values.filter { $0.played != nil }.sorted { ($0.played ?? .distantPast) > ($1.played ?? .distantPast) }.map(track)
    }
    /// Songs that are downloaded for good, or at least on the iPad right now.
    var downloaded: [Track] {
        lock.lock(); defer { lock.unlock() }
        return known.values.filter { onDisk.contains($0.id) }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }.map(track)
    }
    func lookup(_ id: String) -> Track? { lock.lock(); defer { lock.unlock() }; return known[id].map(track) }

    private static func meta(_ t: Track) -> Meta {
        Meta(id: t.id, title: t.title, artist: t.artist, album: t.album, year: t.year, duration: t.duration,
             cover: t.artworkURL?.absoluteString, played: nil, ytID: nil)
    }

    func remember(_ t: Track, played: Bool) {
        guard t.isOnline else { return }
        lock.lock()
        var changed = false
        if known[t.id] == nil { known[t.id] = Self.meta(t); changed = true }
        if played { known[t.id]?.played = Date(); changed = true }
        lock.unlock()
        if changed { save() }
    }

    func rememberRemote(_ items: [RemoteTrackMeta]) {
        lock.lock()
        var changed = false
        for i in items where known[i.id] == nil {
            known[i.id] = Meta(id: i.id, title: i.title, artist: i.artist, album: i.album, year: i.year, duration: i.duration,
                               cover: (i.cover?.isEmpty ?? true) ? nil : i.cover, played: nil, ytID: nil)
            changed = true
        }
        lock.unlock()
        if changed { save() }
    }

    func isPinned(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return known[id]?.pinned == true }
    func pin(_ tracks: [Track]) {
        lock.lock()
        var changed = false
        for t in tracks where t.isOnline {
            if known[t.id] == nil { known[t.id] = Self.meta(t); changed = true }
            if known[t.id]?.pinned != true { known[t.id]?.pinned = true; changed = true }
        }
        lock.unlock()
        if changed { save() }
    }

    // MARK: Audio files

    func fileReady(_ t: Track) -> Bool {
        if !t.isOnline { return FileManager.default.fileExists(atPath: t.url.path) }
        lock.lock(); let hit = onDisk.contains(t.id); lock.unlock()
        if hit { return true }
        let n = (try? FileManager.default.attributesOfItem(atPath: t.url.path)[.size] as? Int) ?? 0
        if n > 20_000 { lock.lock(); onDisk.insert(t.id); lock.unlock(); return true }
        return false
    }
    func isOnDisk(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return onDisk.contains(id) }
    func removeFile(_ t: Track) {
        try? FileManager.default.removeItem(at: t.url)
        lock.lock(); onDisk.remove(t.id); lock.unlock()
    }

    /// Makes sure the song's audio file is on disk (finding it with Python and downloading it if needed).
    /// `urgent` = the user is waiting for this song (it goes first). `completion` runs on the main thread.
    func ensureFile(_ t: Track, urgent: Bool = true, completion: ((Error?) -> Void)? = nil) {
        if fileReady(t) { completion.map { c in onMain { c(nil) } }; return }
        lock.lock()
        if urgent { skipped.remove(t.id); urgentWanted.insert(t.id) }
        let running = waiters[t.id] != nil
        if let c = completion { waiters[t.id, default: []].append(c) } else if !running { waiters[t.id] = [] }
        lock.unlock()
        if running { if urgent { PythonResolver.shared.promote(key: t.id) }; return }
        startFetch(t, urgent: urgent)
    }

    private func startFetch(_ t: Track, urgent: Bool) {
        lock.lock(); let vid = known[t.id]?.ytID; lock.unlock()
        PythonResolver.shared.fetch(artist: t.artist, title: t.title, album: t.album, duration: t.duration, videoID: vid,
                                    dest: Self.fileURL(t.id), urgent: urgent, key: t.id) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let video):
                self.lock.lock(); self.known[t.id]?.ytID = video; self.onDisk.insert(t.id); self.lock.unlock()
                self.save()
                self.trim()
                self.finish(t.id, nil)
                NotificationCenter.default.post(name: .fileReady, object: nil, userInfo: ["id": t.id])
            case .failure(let e):
                self.lock.lock()
                let retry = "\(e)".contains("cancelled") && self.urgentWanted.contains(t.id) && !self.skipped.contains(t.id) && !urgent
                self.lock.unlock()
                if retry { self.startFetch(t, urgent: true) }       // a background download was stopped for another song: do it now
                else { self.finish(t.id, e) }
            }
        }
    }

    private func finish(_ id: String, _ err: Error?) {
        lock.lock()
        let list = waiters.removeValue(forKey: id) ?? []
        urgentWanted.remove(id)
        lock.unlock()
        for c in list { c(err) }
    }

    /// The user skipped a song that was still being found / downloaded: stop it so the next song gets the downloader.
    func cancelDownload(_ t: Track) {
        guard t.isOnline, !fileReady(t) else { return }
        lock.lock(); let busy = waiters[t.id] != nil; if busy { skipped.insert(t.id) }; lock.unlock()
        guard busy else { return }
        PythonResolver.shared.abort(key: t.id)
        try? FileManager.default.removeItem(at: Self.partURL(t.id))
    }

    /// Next songs in the queue: fetched quietly in the background. Errors are ignored (playing the song tries again).
    func prefetch(_ t: Track) {
        guard t.isOnline, !fileReady(t) else { return }
        remember(t, played: false)
        ensureFile(t, urgent: false, completion: nil)
    }

    // MARK: Cache

    static var cacheBytes: Int {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    func clearCache() {
        let fm = FileManager.default
        for u in (try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: u) }
        lock.lock()
        onDisk.removeAll()
        for k in Array(known.keys) { known[k]?.pinned = nil }
        lock.unlock()
        save()
    }
    /// Keeps songs that were only played under ~1 GB (oldest first). Downloaded (pinned) songs are never touched.
    private func trim(limit: Int = 1_000_000_000) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            var files = ((try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: keys)) ?? [])
                .filter { $0.pathExtension == "m4a" && !self.isPinned(Self.id(fromFile: $0)) }
                .map { u -> (url: URL, size: Int, date: Date) in
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    return (url: u, size: v?.fileSize ?? 0, date: v?.contentModificationDate ?? .distantPast)
                }
            var total = files.reduce(0) { $0 + $1.size }
            guard total > limit else { return }
            files.sort { $0.date < $1.date }
            let now = Date()
            for f in files where total > limit {
                if now.timeIntervalSince(f.date) < 1800 { continue }
                total -= f.size
                try? fm.removeItem(at: f.url)
                self.lock.lock(); self.onDisk.remove(Self.id(fromFile: f.url)); self.lock.unlock()
            }
        }
    }
}
