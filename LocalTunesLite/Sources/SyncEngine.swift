import UIKit

extension Notification.Name {
    static let syncAlert = Notification.Name("lite.syncAlert")     // userInfo: title, message
}

struct SyncStatus {
    var used = 0, maxSongs = 500, playlistCount = 0, pending = 0
    var busy = false
    var lastSync: Date?
    var lastError: String?
    var waitingForRoom = 0
}

/// Keeps the playlists of this device and the server in step (a port of the main app's engine to iOS 12).
///  - Changes are sent right away (RPC), or saved in the outbox while offline.
///  - The server is asked for news when the app opens / returns, and when the Playlists tab or a playlist is opened.
///
/// Threading: there is no async/await on iOS 12, so the network calls BLOCK a background thread. All state is protected by
/// `dataLock` (shared with Library, so the two can never wait for each other). The lock is released while a request is
/// in flight (`rpcNet`), so the screens never wait for the network. Only one sync job runs at a time (`worker`).
final class SyncEngine {
    static let shared = SyncEngine()
    static let enabledKey = "syncEnabled"

    private struct SyncState: Codable {
        var userID: String?
        var libraryVersion: Int64 = 0
        var ops: [SyncOp] = []
        var lastSync: Date?
    }

    private var used = 0
    private var maxSongs = 500
    private var playlistCount = 0
    private var busy = false
    private var lastSync: Date?
    private var lastError: String?
    private var libraryVersion: Int64 = 0

    private var lib: Library? { Library.shared }
    private var state = SyncState()
    private var flushing = false
    private var activity = 0
    private var retryScheduled = false
    private var inflightOpID: UUID?
    private var topUpNeeded = false
    private let worker = DispatchQueue(label: "sync.worker", qos: .utility)
    private var syncQueued = false

    var wantsSync: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    var isActive: Bool { wantsSync && AccountStore.shared.isSignedIn }

    private static let stateURL = appSupportDir().appendingPathComponent("sync-state.json")

    private init() {
        if let d = try? Data(contentsOf: Self.stateURL), let s = try? JSONDecoder().decode(SyncState.self, from: d) { state = s }
        libraryVersion = state.libraryVersion
        lastSync = state.lastSync
        let ud = UserDefaults.standard
        used = ud.integer(forKey: "sync.used")
        maxSongs = (ud.object(forKey: "sync.max") as? Int) ?? 500
        playlistCount = ud.integer(forKey: "sync.playlists")
    }

    func status() -> SyncStatus {
        dataLock.lock(); defer { dataLock.unlock() }
        var s = SyncStatus()
        s.used = used; s.maxSongs = maxSongs; s.playlistCount = playlistCount
        s.pending = state.ops.count; s.busy = busy; s.lastSync = lastSync; s.lastError = lastError
        s.waitingForRoom = waitingForRoom
        return s
    }

    /// Shows a message on screen (the root screen listens).
    func raise(title: String, message: String) {
        post(.syncAlert, ["title": title, "message": message])
    }

    // dataLock must be held
    private func commit() {
        state.libraryVersion = libraryVersion
        state.lastSync = lastSync
        let snapshot = state
        DiskWriter.shared.schedule(Self.stateURL, delay: 0.2) { try? JSONEncoder().encode(snapshot) }
        post(.syncChanged)
    }
    private func begin() { activity += 1; busy = true; post(.syncChanged) }
    private func end() { activity = max(0, activity - 1); busy = activity > 0; post(.syncChanged) }

    /// Runs `f` WITHOUT the lock (for a network call), then takes it back. Only valid when the lock is held exactly once.
    private func net<T>(_ f: () throws -> T) rethrows -> T {
        dataLock.unlock()
        defer { dataLock.lock() }
        return try f()
    }
    private func rpcNet(_ fn: String, _ body: [String: Any] = [:]) throws -> [String: Any] {
        try net { try AccountStore.shared.rpc(fn, body) }
    }

    // MARK: Entry points (any thread; none of them blocks the caller)

    func flushAsync() { worker.async { dataLock.lock(); defer { dataLock.unlock() }; self.flushLocked() } }

    func syncNowAsync() {
        dataLock.lock()
        if syncQueued { dataLock.unlock(); return }
        syncQueued = true
        dataLock.unlock()
        worker.async {
            dataLock.lock(); defer { dataLock.unlock() }
            self.syncQueued = false
            self.syncNowLocked()
        }
    }
    func pullPlaylistAsync(_ id: UUID) { worker.async { dataLock.lock(); defer { dataLock.unlock() }; self.pullPlaylistLocked(id) } }
    func pullChangedAsync() { worker.async { dataLock.lock(); defer { dataLock.unlock() }; self.pullChangedLocked() } }

    // MARK: Account / switch

    func accountDidChange() {
        dataLock.lock()
        if let uid = AccountStore.shared.userID {
            if let old = state.userID, old != uid { resetLinks() }
            state.userID = uid
            commit()
            dataLock.unlock()
            if isActive { syncNowAsync() }
        } else {
            dataLock.unlock()
        }
    }

    private func resetLinks() {
        state.ops = []
        libraryVersion = 0
        lastSync = nil
        lib?.unlinkAll()
        commit()
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        post(.syncChanged)
        if on { syncNowAsync() }
    }

    // MARK: Library hooks

    func record(_ op: SyncOp) {
        dataLock.lock()
        state.ops.append(op)
        commit()
        dataLock.unlock()
        if isActive { flushAsync() }
    }

    static func opEntry(_ e: PlaylistEntry) -> OpEntry? {
        guard e.trackID.hasPrefix("dz:"), let t = OnlineStore.shared.lookup(e.trackID) else { return nil }
        return OpEntry(id: e.id, trackID: e.trackID, title: t.title, artist: t.artist, album: t.album,
                       year: t.year, duration: t.duration, cover: t.artworkURL?.absoluteString)
    }

    func cancelPendingAdds(playlist pid: UUID, entryIDs: Set<UUID>) -> Set<UUID> {
        dataLock.lock(); defer { dataLock.unlock() }
        guard !entryIDs.isEmpty else { return [] }
        var cancelled = Set<UUID>()
        for i in state.ops.indices.reversed() {
            let op = state.ops[i]
            guard op.kind == .add, op.playlistID == pid, op.id != inflightOpID, var es = op.entries else { continue }
            let hit = es.filter { entryIDs.contains($0.id) }.map { $0.id }
            if hit.isEmpty { continue }
            es.removeAll { entryIDs.contains($0.id) }
            cancelled.formUnion(hit)
            if es.isEmpty { state.ops.remove(at: i) } else { state.ops[i].entries = es }
        }
        if !cancelled.isEmpty {
            state.ops.removeAll { op in
                op.kind == .move && op.playlistID == pid && (op.entryIDs ?? []).contains(where: { cancelled.contains($0) })
            }
            commit()
        }
        return cancelled
    }

    func limitMessage(adding n: Int) -> String? {
        dataLock.lock(); defer { dataLock.unlock() }
        guard isActive else { return nil }
        let adds = state.ops.filter { $0.kind == .add }.reduce(0) { $0 + ($1.entries?.count ?? 0) }
        let removes = state.ops.filter { $0.kind == .remove }.reduce(0) { $0 + ($1.entryIDs?.count ?? 0) }
        if used + adds - removes + n > maxSongs {
            return "Your synced library can hold \(maxSongs) songs on your current membership. Remove some songs from your playlists to add more."
        }
        return nil
    }

    private func pendingRemoveIDs(_ pid: UUID) -> Set<UUID> {
        var s = Set<UUID>()
        for op in state.ops where op.kind == .remove && op.playlistID == pid { s.formUnion(op.entryIDs ?? []) }
        return s
    }
    private func hasPending(_ kind: SyncOp.Kind, _ pid: UUID) -> Bool {
        state.ops.contains { $0.kind == kind && $0.playlistID == pid }
    }

    // MARK: Pushing (outbox)  (dataLock held once)

    private func flushLocked() {
        guard isActive, !flushing else { return }
        flushing = true
        begin()
        defer { flushing = false; end() }
        outer: while true {
            while let op = state.ops.first {
                guard isActive else { return }
                inflightOpID = op.id
                do {
                    try send(op)
                    inflightOpID = nil
                    state.ops.removeAll { $0.id == op.id }
                    commit()
                } catch let e as BackendError {
                    inflightOpID = nil
                    switch e {
                    case .offline:
                        lastError = "Offline"
                        scheduleRetry()
                        return
                    case .notSignedIn:
                        lastError = "Sign in again to keep syncing."
                        return
                    default:
                        lastError = e.localizedDescription
                        if e.isPermanent {
                            state.ops.removeAll { $0.id == op.id }
                            commit()
                            lib?.updatePlaylist(op.playlistID) { $0.songsVersion = 0 }
                        } else {
                            scheduleRetry()
                            return
                        }
                    }
                } catch {
                    inflightOpID = nil
                    lastError = error.localizedDescription
                    scheduleRetry()
                    return
                }
            }
            if topUpNeeded {
                topUpNeeded = false
                if queueMissing() { continue outer }
            }
            break
        }
        lastError = nil
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self else { return }
            dataLock.lock(); self.retryScheduled = false; dataLock.unlock()
            self.flushAsync()
        }
    }

    private func send(_ op: SyncOp) throws {
        let pid = op.playlistID.uuidString
        let r: [String: Any]
        switch op.kind {
        case .create:
            r = try rpcNet("create_playlist", ["p_id": pid, "p_name": op.name ?? ""])
        case .rename:
            r = try rpcNet("rename_playlist", ["p_id": pid, "p_name": op.name ?? ""])
        case .delete:
            r = try rpcNet("delete_playlist", ["p_id": pid])
        case .add:
            let list: [[String: Any]] = (op.entries ?? []).map { e in
                ["entry_id": e.id.uuidString, "track_key": e.trackID, "title": e.title, "artist": e.artist,
                 "album": e.album, "year": e.year, "duration": e.duration, "cover_url": e.cover ?? ""]
            }
            r = try rpcNet("add_songs", ["p_playlist_id": pid, "p_songs": list])
        case .remove:
            r = try rpcNet("remove_songs", ["p_playlist_id": pid, "p_entry_ids": (op.entryIDs ?? []).map { $0.uuidString }])
        case .move:
            guard let e = op.entryIDs?.first else { return }
            var body: [String: Any] = ["p_playlist_id": pid, "p_entry_id": e.uuidString]
            if let a = op.afterID { body["p_after_entry_id"] = a.uuidString } else { body["p_after_entry_id"] = NSNull() }
            r = try rpcNet("move_song", body)
        }
        ingestStatus(r)
        if r.bool("ok") == true {
            try handleSuccess(op, r)
        } else {
            try handleFailure(op, r)
        }
    }

    private func handleSuccess(_ op: SyncOp, _ r: [String: Any]) throws {
        // the library version only moves forward by one when nothing else changed in between
        if let v = r.int64("library_version"), v == libraryVersion + 1 { libraryVersion = v }
        let header = r.dict("playlist")
        switch op.kind {
        case .create:
            if let h = header { applyHeader(h) }
            if op.initial { try finishInitial(op.playlistID, serverCount: header?.int("song_count") ?? 0) }
        case .rename:
            if let h = header { applyHeader(h) }
        case .delete:
            topUpNeeded = true
        case .add:
            applySongs(r.array("songs"), to: op.playlistID, header: header)
            let rejected = ((r["rejected"] as? [String]) ?? []).compactMap { UUID(uuidString: $0) }
            if !rejected.isEmpty { handleRejected(rejected, op: op) }
        case .remove:
            applySongs(r.array("songs"), to: op.playlistID, header: header)
            topUpNeeded = true
        case .move:
            applySongs(r.array("songs"), to: op.playlistID, header: header)
        }
    }

    private func handleFailure(_ op: SyncOp, _ r: [String: Any]) throws {
        let err = r.string("error") ?? "unknown"
        switch err {
        case "name_taken":
            if op.kind == .create, let rid = r.string("existing_id").flatMap({ UUID(uuidString: $0) }) {
                // a playlist with this name already exists in the account: merge into it
                try adopt(local: op.playlistID, remote: rid, initial: op.initial)
            } else if op.kind == .rename {
                if let cur = r.string("current_name") { lib?.updatePlaylist(op.playlistID) { $0.name = cur } }
                raise(title: "Name Already Used", message: "You already have a playlist with that name.")
            }
        case "not_found":
            if op.kind != .delete { try resolveMissing(op.playlistID) }
        case "playlist_limit":
            lib?.unlink(op.playlistID)
            raise(title: "Playlist Limit", message: "You can\u{2019}t sync more playlists on your current membership. This playlist stays on this device.")
        case "not_signed_in":
            lastError = "Sign in again to keep syncing."
        default:
            lastError = "Couldn\u{2019}t sync a change (\(err))."
        }
    }

    private func handleRejected(_ ids: [UUID], op: SyncOp) {
        let set = Set(ids)
        if op.initial {
            raise(title: "Library Full", message: "Your synced library can hold \(maxSongs) songs. Some songs weren\u{2019}t synced and stay on this device only.")
        } else {
            lib?.updatePlaylist(op.playlistID) { p in p.entries.removeAll { set.contains($0.id) } }
            raise(title: "Library Full", message: "Your synced library can hold \(maxSongs) songs on your current membership. Remove some songs to add more.")
        }
    }

    /// The server does not know this playlist: it was deleted on another device, or it never arrived.
    private func resolveMissing(_ pid: UUID) throws {
        let r = try rpcNet("get_playlist_changes",
                                                  ["p_playlist_id": pid.uuidString, "p_info_version": 0, "p_songs_version": 0])
        if r.bool("deleted") == true {
            lib?.removePlaylistLocally(pid)
            state.ops.removeAll { $0.playlistID == pid }
        } else if r.string("error") == "not_found" {
            lib?.unlink(pid)                                   // uploaded again on the next sync
            state.ops.removeAll { $0.playlistID == pid }
        }
        commit()
    }

    // MARK: First upload / merging with a playlist that already exists on the server

    private func queueUnlinked() {
        guard let lib = lib else { return }
        for p in lib.playlists where !p.linked {
            lib.updatePlaylist(p.id) { $0.linked = true; $0.songsVersion = 0; $0.infoVersion = 0; $0.bigVersion = 0 }
            state.ops.append(SyncOp(kind: .create, playlistID: p.id, name: p.name, initial: true))
        }
        commit()
    }

    private func adopt(local lid: UUID, remote rid: UUID, initial: Bool) throws {
        guard let lib = lib, lib.playlist(lid) != nil else { return }
        for i in state.ops.indices where state.ops[i].playlistID == lid { state.ops[i].playlistID = rid }
        lib.reassignPlaylist(from: lid, to: rid)
        lib.updatePlaylist(rid) { $0.linked = true; $0.songsVersion = 0; $0.infoVersion = 0 }
        commit()
        if initial { try finishInitial(rid, serverCount: 1) }
    }

    /// After a playlist exists on the server: take what the server already has (without duplicating songs),
    /// then upload this device's songs that the server doesn't have.
    private func finishInitial(_ pid: UUID, serverCount: Int) throws {
        guard let lib = lib, lib.playlist(pid) != nil else { return }
        if serverCount > 0 {
            let r = try rpcNet("get_playlist_changes",
                                                      ["p_playlist_id": pid.uuidString, "p_info_version": 0, "p_songs_version": 0])
            if r.bool("ok") == true {
                let songs = r.array("songs")
                ingestTracks(songs)
                var remoteCounts: [String: Int] = [:]
                for s in songs where s.bool("is_deleted") != true {
                    if let k = s.string("track_key") { remoteCounts[k, default: 0] += 1 }
                }
                lib.updatePlaylist(pid) { p in
                    var counts = remoteCounts
                    // songs this device has that the server already has: keep the server's copy
                    p.entries.removeAll { e in
                        guard !e.deleted, e.version == 0, e.trackID.hasPrefix("dz:") else { return false }
                        if let c = counts[e.trackID], c > 0 { counts[e.trackID] = c - 1; return true }
                        return false
                    }
                    Self.merge(songs, into: &p, protected: [])
                    if let h = r.dict("playlist") {
                        p.songsVersion = h.int64("songs_version") ?? p.songsVersion
                        p.infoVersion = max(p.infoVersion, h.int64("info_version") ?? 0)
                        p.bigVersion = max(p.bigVersion, h.int64("big_version") ?? 0)
                        p.remoteSongsVersion = h.int64("songs_version") ?? 0
                        p.remoteCount = h.int("song_count")
                        if let n = h.string("name"), !n.isEmpty { p.name = n }
                    }
                    // what is left only exists here: it goes after the server's songs
                    let top = p.entries.filter { $0.version > 0 }.map { $0.sort }.max() ?? 0
                    var k: Int64 = 0
                    for idx in p.entries.indices.sorted(by: { p.entries[$0].sort < p.entries[$1].sort }) where p.entries[idx].version == 0 && !p.entries[idx].deleted {
                        k += 1
                        p.entries[idx].sort = top + k * PlaylistEntry.gap
                    }
                }
            }
        }
        enqueueInitialAdds(pid)
    }

    /// Songs this device has that never reached the server (the library was full at the time).
    /// If there is room now, upload as many as fit. Returns true when something was queued.
    @discardableResult
    private func queueMissing() -> Bool {
        guard let lib = lib else { return false }
        var covered = Set<UUID>()
        var pendingAdds = 0, pendingRemoves = 0
        for op in state.ops {
            if op.kind == .add { for e in op.entries ?? [] { covered.insert(e.id) }; pendingAdds += op.entries?.count ?? 0 }
            else if op.kind == .remove { pendingRemoves += op.entryIDs?.count ?? 0 }
        }
        var room = maxSongs - used - pendingAdds + pendingRemoves
        var queued = false
        for p in lib.playlists where p.linked && room > 0 {
            let missing = p.live.filter { $0.version == 0 && $0.trackID.hasPrefix("dz:") && !covered.contains($0.id) }
            let oes = Array(missing.compactMap { SyncEngine.opEntry($0) }.prefix(room))
            var i = 0
            while i < oes.count {
                state.ops.append(SyncOp(kind: .add, playlistID: p.id, entries: Array(oes[i..<min(i + 100, oes.count)]), initial: true))
                i += 100
                queued = true
            }
            room -= oes.count
        }
        if queued { commit() }
        return queued
    }

    /// How many songs on this device are waiting for room in the library.
    var waitingForRoom: Int {
        guard isActive, state.ops.isEmpty, let lib = lib else { return 0 }
        return lib.playlists.filter { $0.linked }.reduce(0) { n, p in
            n + p.live.filter { $0.version == 0 && $0.trackID.hasPrefix("dz:") }.count
        }
    }

    private func enqueueInitialAdds(_ pid: UUID) {
        guard let p = lib?.playlist(pid) else { return }
        var covered = Set<UUID>()
        for op in state.ops where op.kind == .add && op.playlistID == pid { for e in op.entries ?? [] { covered.insert(e.id) } }
        let list = p.live.filter { $0.version == 0 && $0.trackID.hasPrefix("dz:") && !covered.contains($0.id) }
        let oes = list.compactMap { SyncEngine.opEntry($0) }
        var i = 0
        while i < oes.count {
            let chunk = Array(oes[i..<min(i + 100, oes.count)])
            state.ops.append(SyncOp(kind: .add, playlistID: pid, entries: chunk, initial: true))
            i += 100
        }
        commit()
    }

    // MARK: Pulling

    private func report(_ e: BackendError) {
        switch e {
        case .offline: lastError = "Offline"
        case .notSignedIn: lastError = "Sign in again to keep syncing."
        default: lastError = e.localizedDescription
        }
    }

    private func applyLibrary(_ r: [String: Any]) {
        guard let lib = lib else { return }
        for h in r.array("playlists") {
            guard let id = h.string("id").flatMap({ UUID(uuidString: $0) }) else { continue }
            if h.bool("is_deleted") == true {
                if lib.playlist(id) != nil { lib.removePlaylistLocally(id) }
                continue
            }
            let name = h.string("name") ?? ""
            let info = h.int64("info_version") ?? 0
            let big = h.int64("big_version") ?? 0
            let sv = h.int64("songs_version") ?? 0
            let count = h.int("song_count")
            if lib.playlist(id) != nil {
                let renamePending = hasPending(.rename, id)
                lib.updatePlaylist(id) { p in
                    p.linked = true
                    if info > p.infoVersion, !name.isEmpty, !renamePending { p.name = name }
                    p.infoVersion = max(p.infoVersion, info)
                    p.bigVersion = max(p.bigVersion, big)
                    p.remoteSongsVersion = sv
                    p.remoteCount = count
                }
            } else {
                var np = Playlist(id: id, name: name)
                np.linked = true
                np.infoVersion = info
                np.bigVersion = big
                np.remoteSongsVersion = sv
                np.remoteCount = count
                lib.insertRemote(np)
            }
        }
        libraryVersion = r.int64("library_version") ?? libraryVersion
        lastSync = Date()
        commit()
    }

    /// Realtime is not available on iOS 12: when the app opens, comes back, or the Playlists tab opens, these are pulled.
    private func pullChangedLocked() {
        guard isActive, let lib = lib else { return }
        let ids = lib.playlists.filter { $0.linked && $0.songsVersion > 0 && $0.remoteSongsVersion > $0.songsVersion }.map { $0.id }
        for id in ids { pullPlaylistLocked(id) }
    }

    /// A playlist was opened: ask for what is newer than our info version and songs version.
    private func pullPlaylistLocked(_ id: UUID) {
        guard isActive, let lib = lib, let p0 = lib.playlist(id), p0.linked else { return }
        flushLocked()
        guard !state.ops.contains(where: { $0.playlistID == id }) else { return }
        guard let p = lib.playlist(id) else { return }
        do {
            let r = try rpcNet("get_playlist_changes",
                                                      ["p_playlist_id": id.uuidString,
                                                       "p_info_version": p.infoVersion,
                                                       "p_songs_version": p.songsVersion])
            if r.bool("ok") != true {
                if r.string("error") == "not_found" { try resolveMissing(id) }
                return
            }
            if r.bool("deleted") == true { lib.removePlaylistLocally(id); return }
            let songs = r.array("songs")
            ingestTracks(songs)
            let reset = r.bool("reset") == true
            let protected = pendingRemoveIDs(id)
            lib.updatePlaylist(id) { pl in
                if reset { pl.entries.removeAll { $0.version > 0 } }
                if let info = r.dict("info"), let n = info.string("name"), !n.isEmpty { pl.name = n }
                Self.merge(songs, into: &pl, protected: protected)
                if let h = r.dict("playlist") {
                    pl.songsVersion = h.int64("songs_version") ?? pl.songsVersion
                    pl.infoVersion = max(pl.infoVersion, h.int64("info_version") ?? 0)
                    pl.bigVersion = max(pl.bigVersion, h.int64("big_version") ?? 0)
                    pl.remoteSongsVersion = h.int64("songs_version") ?? 0
                    pl.remoteCount = h.int("song_count")
                }
            }
            lastError = nil
        } catch let e as BackendError {
            report(e)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Merging server rows into a local playlist

    /// Rows the server sent. A row we already have is updated (that is how a moved song arrives: same id, new sort order).
    /// A removed song becomes an empty row (no title): the app never shows it, it only remembers the version.
    private static func merge(_ songs: [[String: Any]], into p: inout Playlist, protected: Set<UUID>) {
        var index: [UUID: Int] = [:]
        for (i, e) in p.entries.enumerated() { index[e.id] = i }
        for s in songs {
            guard let id = s.string("id").flatMap({ UUID(uuidString: $0) }) else { continue }
            let version = s.int64("version") ?? 0
            let sort = s.int64("sort_order") ?? 0
            let deleted = s.bool("is_deleted") ?? false
            if let i = index[id] {
                if deleted {
                    p.entries[i].deleted = true
                    p.entries[i].trackID = ""
                } else {
                    if p.entries[i].deleted && protected.contains(id) { continue }   // we are removing it right now
                    p.entries[i].deleted = false
                    if let k = s.string("track_key") { p.entries[i].trackID = k }
                    if let d = s.int("dup_index") { p.entries[i].dup = d }
                }
                p.entries[i].sort = sort
                p.entries[i].version = version
            } else {
                var e = PlaylistEntry(id: id, trackID: deleted ? "" : (s.string("track_key") ?? ""), sort: sort)
                e.dup = s.int("dup_index") ?? 0
                e.version = version
                e.deleted = deleted
                index[id] = p.entries.count
                p.entries.append(e)
            }
        }
    }

    /// Result of our own add / remove / move.
    private func applySongs(_ songs: [[String: Any]], to pid: UUID, header: [String: Any]?) {
        guard lib?.playlist(pid) != nil else { return }
        ingestTracks(songs)
        let protected = pendingRemoveIDs(pid)
        lib?.updatePlaylist(pid) { p in
            Self.merge(songs, into: &p, protected: protected)
            if let h = header {
                let sv = h.int64("songs_version") ?? 0
                // only move our songs version forward when this change directly follows it (otherwise we missed something: the next pull gets it)
                if sv == p.songsVersion + 1 || sv == p.songsVersion { p.songsVersion = sv }
            }
        }
        if let h = header { applyHeader(h) }
    }

    private func applyHeader(_ h: [String: Any]) {
        guard let id = h.string("id").flatMap({ UUID(uuidString: $0) }) else { return }
        lib?.updatePlaylist(id) { p in
            p.bigVersion = max(p.bigVersion, h.int64("big_version") ?? 0)
            p.infoVersion = max(p.infoVersion, h.int64("info_version") ?? 0)
            p.remoteSongsVersion = h.int64("songs_version") ?? p.remoteSongsVersion
            p.remoteCount = h.int("song_count")
        }
    }

    /// Songs that came from another device need their title / artist / cover to show up here.
    private func ingestTracks(_ songs: [[String: Any]]) {
        var items: [RemoteTrackMeta] = []
        for s in songs where s.bool("is_deleted") != true {
            guard let k = s.string("track_key"), !k.isEmpty else { continue }
            items.append(RemoteTrackMeta(id: k, title: s.string("title") ?? "", artist: s.string("artist") ?? "",
                                         album: s.string("album") ?? "", year: s.int("year") ?? 0,
                                         duration: s.double("duration") ?? 0, cover: s.string("cover_url")))
        }
        if !items.isEmpty { OnlineStore.shared.rememberRemote(items) }
    }

    private func ingestStatus(_ r: [String: Any]) {
        guard let st = r.dict("status") else { return }
        used = st.int("used_songs") ?? used
        maxSongs = st.int("max_songs") ?? maxSongs
        playlistCount = st.int("playlists") ?? playlistCount
        let ud = UserDefaults.standard
        ud.set(used, forKey: "sync.used")
        ud.set(maxSongs, forKey: "sync.max")
        ud.set(playlistCount, forKey: "sync.playlists")
    }

    // MARK: Pulling

    /// App opened / came back: send what is waiting, then ask for the library version.
    private func syncNowLocked() {
        guard isActive, lib != nil else { return }
        begin()
        defer { end() }
        queueUnlinked()
        flushLocked()
        if queueMissing() { flushLocked() }
        guard state.ops.isEmpty else { return }
        do {
            let r = try rpcNet("get_library_changes", ["p_since": libraryVersion])
            ingestStatus(r)
            guard r.bool("ok") == true else { lastError = "Couldn\u{2019}t sync (\(r.string("error") ?? "error"))."; return }
            applyLibrary(r)
            lastError = nil
        } catch let e as BackendError {
            report(e)
        } catch {
            lastError = error.localizedDescription
        }
        post(.libraryChanged)
        // the playlists that were already opened and have news
        pullChangedLocked()
    }


    // MARK: Developer info
    var debugSummary: String { "library v\(libraryVersion) \u{00B7} \(state.ops.count) pending" }
}
