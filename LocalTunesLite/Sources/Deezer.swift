import Foundation

/// Deezer's public API (no key needed). Only metadata and artwork come from here; the audio comes from PythonResolver.
/// Every call answers on the main thread.
enum Deezer {
    private struct List<T: Decodable>: Decodable { let data: [T] }
    private struct JArtist: Decodable { let id: Int?; let name: String?; let picture_big: String?; let picture_xl: String? }
    private struct JAlbum: Decodable {
        let id: Int?; let title: String?; let cover_big: String?; let cover_xl: String?; let release_date: String?
        let artist: JArtist?
    }
    private struct JTrack: Decodable {
        let id: Int; let title: String?; let duration: Int?; let artist: JArtist?; let album: JAlbum?
        let track_position: Int?; let release_date: String?
    }
    private struct JAlbumFull: Decodable {
        let id: Int?; let title: String?; let cover_big: String?; let cover_xl: String?; let release_date: String?
        let artist: JArtist?; let tracks: List<JTrack>?
    }
    private struct JChart: Decodable { let tracks: List<JTrack>?; let albums: List<JAlbum>?; let artists: List<JArtist>? }

    private static func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], _ done: @escaping (Result<T, Error>) -> Void) {
        guard var c = URLComponents(string: "https://api.deezer.com/" + path) else { return }
        c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let u = c.url else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, err in
            let r: Result<T, Error>
            if let d = data, let v = try? JSONDecoder().decode(T.self, from: d) { r = .success(v) }
            else { r = .failure(err ?? BackendError.offline) }
            DispatchQueue.main.async { done(r) }
        }.resume()
    }

    private static func url(_ s: String?) -> URL? { s.flatMap { $0.isEmpty ? nil : URL(string: $0) } }

    private static func track(_ t: JTrack, fallback: JAlbum? = nil) -> Track {
        let al = t.album ?? fallback
        let id = "dz:\(t.id)"
        let year = Int((al?.release_date ?? fallback?.release_date ?? "").prefix(4)) ?? 0
        return Track(id: id, url: OnlineStore.fileURL(id), title: t.title ?? "Unknown", artist: t.artist?.name ?? "Unknown Artist",
                     album: al?.title ?? "Single", year: year, duration: Double(t.duration ?? 0), artwork: nil, modified: Date(),
                     artworkURL: url(al?.cover_big ?? al?.cover_xl))
    }
    private static func album(_ a: JAlbum) -> DZAlbum? {
        guard let id = a.id else { return nil }
        return DZAlbum(id: id, title: a.title ?? "Album", artist: a.artist?.name ?? "", cover: url(a.cover_big ?? a.cover_xl))
    }
    private static func artist(_ a: JArtist) -> DZArtist? {
        guard let id = a.id else { return nil }
        return DZArtist(id: id, name: a.name ?? "Artist", picture: url(a.picture_big ?? a.picture_xl))
    }

    static func search(_ q: String, _ done: @escaping (Result<DZResults, Error>) -> Void) {
        let group = DispatchGroup()
        var songs: List<JTrack>?, artists: List<JArtist>?, albums: List<JAlbum>?
        var failure: Error?
        group.enter(); get("search", ["q": q, "limit": "40"]) { (r: Result<List<JTrack>, Error>) in
            switch r { case .success(let v): songs = v; case .failure(let e): failure = e }; group.leave() }
        group.enter(); get("search/artist", ["q": q, "limit": "8"]) { (r: Result<List<JArtist>, Error>) in
            if case .success(let v) = r { artists = v }; group.leave() }
        group.enter(); get("search/album", ["q": q, "limit": "12"]) { (r: Result<List<JAlbum>, Error>) in
            if case .success(let v) = r { albums = v }; group.leave() }
        group.notify(queue: .main) {
            if let s = songs {
                done(.success(DZResults(songs: s.data.map { track($0) },
                                        artists: (artists?.data ?? []).compactMap(artist),
                                        albums: (albums?.data ?? []).compactMap(album))))
            } else { done(.failure(failure ?? BackendError.offline)) }
        }
    }

    static func trackDetails(_ trackNumber: Int, _ done: @escaping (DZTrackDetails?) -> Void) {
        get("track/\(trackNumber)") { (r: Result<JTrack, Error>) in
            guard case .success(let t) = r else { done(nil); return }
            done(DZTrackDetails(albumID: t.album?.id, cover: url(t.album?.cover_big ?? t.album?.cover_xl),
                                artistID: t.artist?.id, artistPicture: url(t.artist?.picture_big ?? t.artist?.picture_xl),
                                trackNo: t.track_position, released: t.release_date ?? t.album?.release_date))
        }
    }

    static func chart(_ done: @escaping (Result<DZResults, Error>) -> Void) {
        get("chart", ["limit": "30"]) { (r: Result<JChart, Error>) in
            done(r.map { c in DZResults(songs: (c.tracks?.data ?? []).map { track($0) },
                                        artists: (c.artists?.data ?? []).compactMap(artist),
                                        albums: (c.albums?.data ?? []).compactMap(album)) })
        }
    }

    static func albumTracks(_ id: Int, _ done: @escaping (Result<[Track], Error>) -> Void) {
        get("album/\(id)") { (r: Result<JAlbumFull, Error>) in
            done(r.map { a in
                let fb = JAlbum(id: a.id, title: a.title, cover_big: a.cover_big, cover_xl: a.cover_xl, release_date: a.release_date, artist: a.artist)
                return (a.tracks?.data ?? []).map { track($0, fallback: fb) }
            })
        }
    }

    static func artistTop(_ id: Int, _ done: @escaping (Result<[Track], Error>) -> Void) {
        get("artist/\(id)/top", ["limit": "50"]) { (r: Result<List<JTrack>, Error>) in done(r.map { $0.data.map { track($0) } }) }
    }

    static func artistAlbums(_ id: Int, _ done: @escaping (Result<[DZAlbum], Error>) -> Void) {
        get("artist/\(id)/albums", ["limit": "30"]) { (r: Result<List<JAlbum>, Error>) in done(r.map { $0.data.compactMap(album) }) }
    }
}
