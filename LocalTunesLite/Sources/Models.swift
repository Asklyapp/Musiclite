import UIKit

struct Track: Hashable {
    let id: String
    let url: URL
    var title: String, artist: String, album: String
    var year: Int
    var duration: Double
    var artwork: UIImage? = nil          // local files: cover from the file
    var modified: Date = Date()
    var artworkURL: URL? = nil           // online songs: cover to download
    static func == (a: Track, b: Track) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
    /// Songs from the online library have ids like "dz:12345" (Deezer track id).
    var isOnline: Bool { id.hasPrefix("dz:") }
}

struct PlaylistEntry: Codable, Identifiable, Hashable {
    static let gap: Int64 = 1024
    var id = UUID()
    var trackID: String                // empty for a removed song (never shown)
    var sort: Int64
    var dup: Int = 0
    var version: Int64 = 0             // songs version at which the server last changed it (0 = not confirmed yet)
    var deleted = false
}

struct PlaylistRow { let id: UUID; let track: Track }

struct Playlist: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var entries: [PlaylistEntry] = []
    var linked = false                     // this playlist exists on the server
    var bigVersion: Int64 = 0
    var infoVersion: Int64 = 0
    var songsVersion: Int64 = 0
    var remoteSongsVersion: Int64 = 0
    var remoteCount: Int? = nil

    init(id: UUID = UUID(), name: String, trackIDs: [String] = []) {
        self.id = id
        self.name = name
        self.entries = trackIDs.enumerated().map { PlaylistEntry(trackID: $0.element, sort: Int64($0.offset + 1) * PlaylistEntry.gap) }
    }
    enum CodingKeys: String, CodingKey {
        case id, name, entries, trackIDs, linked, bigVersion, infoVersion, songsVersion, remoteSongsVersion, remoteCount
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        if let e = try c.decodeIfPresent([PlaylistEntry].self, forKey: .entries) { entries = e }
        else if let ids = try c.decodeIfPresent([String].self, forKey: .trackIDs) {
            entries = ids.enumerated().map { PlaylistEntry(trackID: $0.element, sort: Int64($0.offset + 1) * PlaylistEntry.gap) }
        }
        linked = try c.decodeIfPresent(Bool.self, forKey: .linked) ?? false
        bigVersion = try c.decodeIfPresent(Int64.self, forKey: .bigVersion) ?? 0
        infoVersion = try c.decodeIfPresent(Int64.self, forKey: .infoVersion) ?? 0
        songsVersion = try c.decodeIfPresent(Int64.self, forKey: .songsVersion) ?? 0
        remoteSongsVersion = try c.decodeIfPresent(Int64.self, forKey: .remoteSongsVersion) ?? 0
        remoteCount = try c.decodeIfPresent(Int.self, forKey: .remoteCount)
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(entries, forKey: .entries)
        try c.encode(linked, forKey: .linked)
        try c.encode(bigVersion, forKey: .bigVersion)
        try c.encode(infoVersion, forKey: .infoVersion)
        try c.encode(songsVersion, forKey: .songsVersion)
        try c.encode(remoteSongsVersion, forKey: .remoteSongsVersion)
        try c.encodeIfPresent(remoteCount, forKey: .remoteCount)
    }

    var live: [PlaylistEntry] {
        entries.filter { !$0.deleted }.sorted { ($0.sort, $0.id.uuidString) < ($1.sort, $1.id.uuidString) }
    }
    var trackIDs: [String] { live.map { $0.trackID } }
    var liveCount: Int { entries.reduce(0) { $0 + ($1.deleted ? 0 : 1) } }
    var displayCount: Int {
        if linked, remoteSongsVersion > songsVersion, let r = remoteCount { return r }
        return liveCount
    }
    var nameKey: String { Playlist.key(name) }
    static func key(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }
}

enum PlaylistError: LocalizedError {
    case emptyName, nameTaken
    var errorDescription: String? {
        switch self {
        case .emptyName: return "Please enter a name."
        case .nameTaken: return "You already have a playlist with that name. Choose a different name."
        }
    }
}

// MARK: - Sync outbox

struct OpEntry: Codable {
    var id: UUID
    var trackID: String
    var title: String
    var artist: String
    var album: String
    var year: Int
    var duration: Double
    var cover: String?
}

struct SyncOp: Codable, Identifiable {
    enum Kind: String, Codable { case create, rename, delete, add, remove, move }
    var id = UUID()
    var kind: Kind
    var playlistID: UUID
    var name: String? = nil
    var entries: [OpEntry]? = nil
    var entryIDs: [UUID]? = nil
    var afterID: UUID? = nil
    var initial = false
}

struct RemoteTrackMeta {
    var id: String, title: String, artist: String, album: String
    var year: Int, duration: Double
    var cover: String?
}

// MARK: - Deezer result types

struct DZAlbum: Hashable { let id: Int; let title: String; let artist: String; let cover: URL? }
struct DZArtist: Hashable { let id: Int; let name: String; let picture: URL? }
struct DZTrackDetails { var albumID: Int?; var cover: URL?; var artistID: Int?; var artistPicture: URL?; var trackNo: Int?; var released: String? }
struct DZResults { var songs: [Track] = []; var artists: [DZArtist] = []; var albums: [DZAlbum] = [] }
