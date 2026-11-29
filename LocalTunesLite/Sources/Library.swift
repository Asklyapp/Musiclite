import UIKit
import AVFoundation

/// Playlists + the songs found in the app's Files folder. Every method is safe to call from any thread
/// (they all take `dataLock`, which SyncEngine shares), and every change posts `.libraryChanged` on the main thread.
final class Library {
    static let shared = Library()
    static let exts: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "caf"]
    static let favoritesName = "Favorites"

    private var _tracks: [Track] = []
    private var _playlists: [Playlist] = []
    let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var loading = false
    private let plURL = appSupportDir().appendingPathComponent("playlists.json")

    var tracks: [Track] { dataLock.lock(); defer { dataLock.unlock() }; return _tracks }
    var playlists: [Playlist] {
        get { dataLock.lock(); defer { dataLock.unlock() }; return _playlists }
        set { dataLock.lock(); _playlists = newValue; dataLock.unlock(); changed(save: true) }
    }

    private init() {
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("Music"), withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: plURL), let p = try? JSONDecoder().decode([Playlist].self, from: d) { _playlists = p }
    }

    private func changed(save: Bool) {
        if save {
            dataLock.lock(); let snapshot = _playlists; dataLock.unlock()
            DiskWriter.shared.schedule(plURL, delay: 0.3) { try? JSONEncoder().encode(snapshot) }
        }
        post(.libraryChanged)
    }

    // MARK: Local files

    func refresh(done: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            dataLock.lock()
            if self.loading { dataLock.unlock(); return }
            self.loading = true
            let old = Dictionary(self._tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            dataLock.unlock()

            var out: [Track] = []
            if let en = FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
                for case let u as URL in en where Library.exts.contains(u.pathExtension.lowercased()) {
                    let rel = u.path.replacingOccurrences(of: self.root.path, with: "")
                    let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    if let o = old[rel], o.modified == m { out.append(o) } else { out.append(Library.load(u, id: rel, mod: m)) }
                }
            }
            out.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            dataLock.lock()
            let same = out.map { $0.id } == self._tracks.map { $0.id } && out.count == old.count
            self._tracks = out
            self.loading = false
            dataLock.unlock()
            if !same { post(.libraryChanged) }
            DispatchQueue.main.async { done?() }
        }
    }

    private static func load(_ u: URL, id: String, mod: Date) -> Track {
        let asset = AVURLAsset(url: u)
        var title = u.deletingPathExtension().lastPathComponent
        var artist = "Unknown Artist", album = "Unknown Album", year = 0
        var art: UIImage?
        let d = CMTimeGetSeconds(asset.duration)
        let dur = d.isFinite ? d : 0
        for i in asset.commonMetadata {
            guard let key = i.commonKey?.rawValue else { continue }
            switch key {
            case "title": if let v = i.stringValue, !v.isEmpty { title = v }
            case "artist": if let v = i.stringValue, !v.isEmpty { artist = v }
            case "albumName": if let v = i.stringValue, !v.isEmpty { album = v }
            case "creationDate": if let v = i.stringValue, let y = Int(v.prefix(4)) { year = y }
            case "artwork": if art == nil, let data = i.dataValue { art = UIImage.downsample(data, maxPixel: 400) }
            default: break
            }
        }
        if year == 0 { year = Calendar.current.component(.year, from: mod) }
        return Track(id: id, url: u, title: title, artist: artist, album: album, year: year, duration: dur, artwork: art, modified: mod)
    }

    /// Local songs and every saved online song (for the "Songs" list).
    func lookup(_ id: String) -> Track? {
        if id.hasPrefix("dz:") { return OnlineStore.shared.lookup(id) }
        return tracks.first { $0.id == id }
    }

    // MARK: Playlists

    func playlist(_ id: UUID) -> Playlist? { playlists.first { $0.id == id } }

    func updatePlaylist(_ id: UUID, _ body: (inout Playlist) -> Void) {
        dataLock.lock()
        guard let i = _playlists.firstIndex(where: { $0.id == id }) else { dataLock.unlock(); return }
        var p = _playlists[i]
        body(&p)
        _playlists[i] = p
        dataLock.unlock()
        changed(save: true)
    }
    func insertRemote(_ p: Playlist) { dataLock.lock(); _playlists.append(p); dataLock.unlock(); changed(save: true) }
    func removePlaylistLocally(_ id: UUID) { dataLock.lock(); _playlists.removeAll { $0.id == id }; dataLock.unlock(); changed(save: true) }

    func reassignPlaylist(from old: UUID, to new: UUID) {
        dataLock.lock()
        guard old != new, let i = _playlists.firstIndex(where: { $0.id == old }) else { dataLock.unlock(); return }
        if _playlists.contains(where: { $0.id == new }) { _playlists.remove(at: i) } else { _playlists[i].id = new }
        dataLock.unlock()
        changed(save: true)
    }
    func unlink(_ id: UUID) {
        updatePlaylist(id) { p in
            p.linked = false; p.bigVersion = 0; p.infoVersion = 0; p.songsVersion = 0; p.remoteSongsVersion = 0; p.remoteCount = nil
            p.entries.removeAll { $0.deleted }
            for i in p.entries.indices { p.entries[i].version = 0 }
        }
    }
    func unlinkAll() { for p in playlists { unlink(p.id) } }

    func nameTaken(_ name: String, except id: UUID? = nil) -> Bool {
        let k = Playlist.key(name)
        return playlists.contains { $0.id != id && $0.nameKey == k }
    }

    @discardableResult
    func rename(_ id: UUID, to name: String) -> PlaylistError? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return .emptyName }
        dataLock.lock()
        guard let i = _playlists.firstIndex(where: { $0.id == id }), _playlists[i].name != n else { dataLock.unlock(); return nil }
        if nameTaken(n, except: id) { dataLock.unlock(); return .nameTaken }
        _playlists[i].name = n
        let linked = _playlists[i].linked
        dataLock.unlock()
        changed(save: true)
        if linked { SyncEngine.shared.record(SyncOp(kind: .rename, playlistID: id, name: n)) }
        return nil
    }

    func deletePlaylist(_ id: UUID) {
        dataLock.lock()
        let wasLinked = _playlists.first(where: { $0.id == id })?.linked ?? false
        _playlists.removeAll { $0.id == id }
        dataLock.unlock()
        changed(save: true)
        if wasLinked { SyncEngine.shared.record(SyncOp(kind: .delete, playlistID: id)) }
    }

    // Favorites (the heart) live in a normal playlist called "Favorites".
    func isFavorite(_ t: Track) -> Bool {
        playlists.first { $0.name == Self.favoritesName }?.entries.contains { !$0.deleted && $0.trackID == t.id } ?? false
    }
    func toggleFavorite(_ t: Track) {
        OnlineStore.shared.remember(t, played: false)
        if let p = playlists.first(where: { $0.name == Self.favoritesName }) {
            if let e = p.live.first(where: { $0.trackID == t.id }) { removeEntries([e.id], from: p.id) } else { add(t, to: p.id) }
        } else {
            insertPlaylist(Playlist(name: Self.favoritesName, trackIDs: [t.id]), at: 0)
        }
    }

    @discardableResult
    func createPlaylist(_ name: String) -> PlaylistError? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return .emptyName }
        if nameTaken(n) { return .nameTaken }
        insertPlaylist(Playlist(name: n), at: nil)
        return nil
    }

    private func insertPlaylist(_ p0: Playlist, at index: Int?) {
        var p = p0
        let sync = SyncEngine.shared
        if sync.isActive { p.linked = true }
        dataLock.lock()
        if let i = index, i <= _playlists.count { _playlists.insert(p, at: i) } else { _playlists.append(p) }
        dataLock.unlock()
        changed(save: true)
        guard p.linked else { return }
        sync.record(SyncOp(kind: .create, playlistID: p.id, name: p.name))
        let oes = p.live.compactMap { SyncEngine.opEntry($0) }
        if !oes.isEmpty { sync.record(SyncOp(kind: .add, playlistID: p.id, entries: oes)) }
    }

    private func nextSort(_ p: Playlist) -> Int64 { (p.entries.map { $0.sort }.max() ?? 0) + PlaylistEntry.gap }

    func add(_ t: Track, to pid: UUID) {
        OnlineStore.shared.remember(t, played: false)
        dataLock.lock()
        guard let i = _playlists.firstIndex(where: { $0.id == pid }) else { dataLock.unlock(); return }
        if _playlists[i].linked, t.isOnline, let msg = SyncEngine.shared.limitMessage(adding: 1) {
            dataLock.unlock()
            SyncEngine.shared.raise(title: "Library Full", message: msg)
            return
        }
        var pl = _playlists[i]
        let e = PlaylistEntry(trackID: t.id, sort: nextSort(pl))
        pl.entries.append(e)
        _playlists[i] = pl
        dataLock.unlock()
        changed(save: true)
        if pl.linked, let oe = SyncEngine.opEntry(e) { SyncEngine.shared.record(SyncOp(kind: .add, playlistID: pl.id, entries: [oe])) }
    }

    func removeEntries(_ ids: Set<UUID>, from pid: UUID) {
        dataLock.lock()
        guard let i = _playlists.firstIndex(where: { $0.id == pid }) else { dataLock.unlock(); return }
        var p = _playlists[i]
        let syncable = Set(p.entries.filter { ids.contains($0.id) && !$0.deleted && $0.trackID.hasPrefix("dz:") }.map { $0.id })
        var cancellable = Set<UUID>()
        if p.linked {
            let neverSent = Set(p.entries.filter { syncable.contains($0.id) && $0.version == 0 }.map { $0.id })
            cancellable = SyncEngine.shared.cancelPendingAdds(playlist: pid, entryIDs: neverSent)
        }
        var drop = Set<UUID>(), tomb: [UUID] = []
        for idx in p.entries.indices where ids.contains(p.entries[idx].id) && !p.entries[idx].deleted {
            let id = p.entries[idx].id
            if !p.linked || !syncable.contains(id) || cancellable.contains(id) { drop.insert(id) }
            else { p.entries[idx].deleted = true; p.entries[idx].trackID = ""; tomb.append(id) }
        }
        p.entries.removeAll { drop.contains($0.id) }
        _playlists[i] = p
        dataLock.unlock()
        changed(save: true)
        if !tomb.isEmpty { SyncEngine.shared.record(SyncOp(kind: .remove, playlistID: pid, entryIDs: tomb)) }
    }

    /// The song at row `from` moved to row `to` (live order, as shown).
    func moveRow(in pid: UUID, from: Int, to: Int) {
        guard let p = playlist(pid) else { return }
        var order = p.live.map { $0.id }
        guard from >= 0, from < order.count, to >= 0, to < order.count, from != to else { return }
        let moved = order.remove(at: from)
        order.insert(moved, at: to)
        place(moved, after: to > 0 ? order[to - 1] : nil, playlist: pid)
    }

    private func place(_ id: UUID, after prev: UUID?, playlist pid: UUID) {
        dataLock.lock()
        guard let i = _playlists.firstIndex(where: { $0.id == pid }) else { dataLock.unlock(); return }
        var p = _playlists[i]
        guard let k = p.entries.firstIndex(where: { $0.id == id }) else { dataLock.unlock(); return }
        let others = p.live.filter { $0.id != id }
        var lo: Int64? = nil, hi: Int64? = nil
        var at = 0
        if let prevID = prev {
            guard let pi = others.firstIndex(where: { $0.id == prevID }) else { dataLock.unlock(); return }
            lo = others[pi].sort
            at = pi + 1
            if pi + 1 < others.count { hi = others[pi + 1].sort }
        } else {
            hi = others.first?.sort
        }
        if let l = lo, let h = hi, h - l < 2 {
            var order = others
            order.insert(p.entries[k], at: at)
            for (n, e) in order.enumerated() {
                if let j = p.entries.firstIndex(where: { $0.id == e.id }) { p.entries[j].sort = Int64(n + 1) * PlaylistEntry.gap }
            }
        } else if let l = lo, let h = hi {
            p.entries[k].sort = l + (h - l) / 2
        } else if let l = lo {
            p.entries[k].sort = l + PlaylistEntry.gap
        } else if let h = hi {
            p.entries[k].sort = h - PlaylistEntry.gap
        } else {
            p.entries[k].sort = PlaylistEntry.gap
        }
        _playlists[i] = p
        dataLock.unlock()
        changed(save: true)
        guard p.linked, p.entries[k].trackID.hasPrefix("dz:") else { return }
        let live = p.live
        var after: UUID? = nil
        if var j = live.firstIndex(where: { $0.id == id }) {
            j -= 1
            while j >= 0 { if live[j].trackID.hasPrefix("dz:") { after = live[j].id; break }; j -= 1 }
        }
        SyncEngine.shared.record(SyncOp(kind: .move, playlistID: pid, entryIDs: [id], afterID: after))
    }

    func rows(in p: Playlist) -> [PlaylistRow] {
        let local = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return p.live.compactMap { e in (local[e.trackID] ?? OnlineStore.shared.lookup(e.trackID)).map { PlaylistRow(id: e.id, track: $0) } }
    }
    func tracks(in p: Playlist) -> [Track] { rows(in: p).map { $0.track } }
}
