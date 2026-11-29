import UIKit

// MARK: - Library home

final class LibraryViewController: UITableViewController {
    private let items = ["Playlists", "Songs", "Downloaded", "Recently Played"]
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = 52
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let c = UITableViewCell(style: .default, reuseIdentifier: nil)
        c.textLabel?.text = items[ip.row]; c.accessoryType = .disclosureIndicator
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        let vc: UIViewController
        switch ip.row {
        case 0: vc = PlaylistsViewController()
        case 1: vc = LibrarySongsViewController(kind: .songs)
        case 2: vc = LibrarySongsViewController(kind: .downloaded)
        default: vc = LibrarySongsViewController(kind: .recent)
        }
        vc.title = items[ip.row]
        navigationController?.pushViewController(vc, animated: true)
    }
}

/// Songs in the Files folder, songs saved from the online catalog, what is on the iPad, or what was played lately.
final class LibrarySongsViewController: SongListViewController {
    enum Kind { case songs, downloaded, recent }
    private let kind: Kind
    private var obs: [NSObjectProtocol] = []
    init(kind: Kind) { self.kind = kind; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        addPlayHeader()
        reload()
        let nc = NotificationCenter.default
        for n in [Notification.Name.libraryChanged, .onlineChanged, .fileReady] {
            obs.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        }
        if kind == .songs { Library.shared.refresh() }
    }
    deinit { obs.forEach { NotificationCenter.default.removeObserver($0) } }

    private func reload() {
        switch kind {
        case .songs:
            let all = Library.shared.tracks + OnlineStore.shared.allTracks.filter { OnlineStore.shared.isPinned($0.id) || OnlineStore.shared.isOnDisk($0.id) }
            tracks = all.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .downloaded: tracks = OnlineStore.shared.downloaded
        case .recent: tracks = OnlineStore.shared.recent
        }
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if !tracks.isEmpty { return nil }
        switch kind {
        case .songs: return "Put music files in the BB Music Lite folder in the Files app, or download songs from Search."
        case .downloaded: return "Songs you download appear here and play without a connection."
        case .recent: return "Songs you play appear here."
        }
    }
}

// MARK: - Playlists

final class PlaylistsViewController: UITableViewController {
    private var lists: [Playlist] = []
    private var obs: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(RowCell.self, forCellReuseIdentifier: RowCell.id)
        tableView.rowHeight = 64
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .add, target: self, action: #selector(add))
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(pull), for: .valueChanged)
        let nc = NotificationCenter.default
        for n in [Notification.Name.libraryChanged, .onlineChanged] {
            obs.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        }
        obs.append(nc.addObserver(forName: .syncChanged, object: nil, queue: .main) { [weak self] _ in
            if !SyncEngine.shared.status().busy { self?.refreshControl?.endRefreshing() }
        })
        reload()
    }
    deinit { obs.forEach { NotificationCenter.default.removeObserver($0) } }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        SyncEngine.shared.syncNowAsync()          // opening the Playlists tab asks the server for news
    }

    private func reload() { lists = Library.shared.playlists; tableView.reloadData() }
    @objc private func pull() {
        SyncEngine.shared.syncNowAsync()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshControl?.endRefreshing() }
    }
    @objc private func add() {
        SongActions.promptName(title: "New Playlist", initial: "", from: self) { [weak self] name in
            if let e = Library.shared.createPlaylist(name) { self?.showAlert("Couldn\u{2019}t create", e.localizedDescription) }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { lists.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        lists.isEmpty ? "No playlists yet. Tap + to make one." : nil
    }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let p = lists[ip.row]
        let c = tableView.dequeueReusableCell(withIdentifier: RowCell.id, for: ip) as! RowCell
        c.textLabel?.text = p.name
        c.detailTextLabel?.text = "\(p.displayCount) songs" + (p.linked ? " \u{00B7} synced" : "")
        c.art.show(Library.shared.tracks(in: p).first)
        c.accessoryType = .disclosureIndicator
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        navigationController?.pushViewController(PlaylistViewController(id: lists[ip.row].id), animated: true)
    }
    override func tableView(_ tableView: UITableView, commit style: UITableViewCell.EditingStyle, forRowAt ip: IndexPath) {
        guard style == .delete else { return }
        let p = lists[ip.row]
        let a = UIAlertController(title: "Delete \u{201C}\(p.name)\u{201D}?", message: p.linked ? "It will be deleted on your other devices too." : nil, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in Library.shared.deletePlaylist(p.id) })
        present(a, animated: true)
    }
}

final class PlaylistViewController: UITableViewController {
    private let id: UUID
    private var rows: [PlaylistRow] = []
    private var obs: [NSObjectProtocol] = []

    init(id: UUID) { self.id = id; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(SongCell.self, forCellReuseIdentifier: SongCell.id)
        tableView.rowHeight = 64
        let h = PlayHeader(width: view.bounds.width)
        h.onPlay = { [weak self] in guard let s = self, !s.rows.isEmpty else { return }; LitePlayer.shared.play(s.rows.map { $0.track }) }
        h.onShuffle = { [weak self] in guard let s = self, !s.rows.isEmpty else { return }; LitePlayer.shared.play(s.rows.map { $0.track }, startAt: Int.random(in: 0..<s.rows.count), shuffled: true) }
        tableView.tableHeaderView = h
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "\u{2022}\u{2022}\u{2022}", style: .plain, target: self, action: #selector(menu))
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(pull), for: .valueChanged)
        let nc = NotificationCenter.default
        for n in [Notification.Name.libraryChanged, .onlineChanged, .playerChanged, .fileReady] {
            obs.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        }
        reload()
        SyncEngine.shared.pullPlaylistAsync(id)        // opening a playlist asks the server for newer songs
    }
    deinit { obs.forEach { NotificationCenter.default.removeObserver($0) } }

    private func reload() {
        guard let p = Library.shared.playlist(id) else { navigationController?.popViewController(animated: true); return }
        title = p.name
        rows = Library.shared.rows(in: p)
        tableView.reloadData()
    }
    @objc private func pull() {
        SyncEngine.shared.pullPlaylistAsync(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshControl?.endRefreshing() }
    }

    @objc private func menu() {
        let s = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        s.addAction(UIAlertAction(title: tableView.isEditing ? "Done Editing" : "Edit / Reorder", style: .default) { [weak self] _ in
            guard let t = self?.tableView else { return }; t.setEditing(!t.isEditing, animated: true)
        })
        s.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self] _ in
            guard let self = self, let p = Library.shared.playlist(self.id) else { return }
            SongActions.promptName(title: "Rename Playlist", initial: p.name, from: self) { name in
                if let e = Library.shared.rename(self.id, to: name) { self.showAlert("Couldn\u{2019}t rename", e.localizedDescription) }
            }
        })
        s.addAction(UIAlertAction(title: "Download All Songs", style: .default) { [weak self] _ in self?.downloadAll() })
        s.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let p = s.popoverPresentationController { p.barButtonItem = navigationItem.rightBarButtonItem }
        present(s, animated: true)
    }

    private func downloadAll() {
        let online = rows.map { $0.track }.filter { $0.isOnline }
        OnlineStore.shared.pin(online)
        for t in online { OnlineStore.shared.ensureFile(t, urgent: false, completion: nil) }
        showAlert("Downloading", "\(online.count) songs will be saved on this iPad, one at a time.")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard let p = Library.shared.playlist(id) else { return nil }
        return rows.isEmpty ? (p.liveCount > 0 ? "Loading songs\u{2026}" : "No songs yet. Use the \u{2022}\u{2022}\u{2022} button on a song to add it here.") : nil
    }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let t = rows[ip.row].track
        let c = tableView.dequeueReusableCell(withIdentifier: SongCell.id, for: ip) as! SongCell
        c.configure(t, playing: LitePlayer.shared.current == t)
        c.onMore = { [weak self, weak c] in guard let s = self else { return }; SongActions.present(for: t, from: s, source: c?.more) }
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        LitePlayer.shared.play(rows.map { $0.track }, startAt: ip.row)
    }
    override func tableView(_ tableView: UITableView, canEditRowAt ip: IndexPath) -> Bool { true }
    override func tableView(_ tableView: UITableView, canMoveRowAt ip: IndexPath) -> Bool { true }
    override func tableView(_ tableView: UITableView, commit style: UITableViewCell.EditingStyle, forRowAt ip: IndexPath) {
        guard style == .delete else { return }
        let r = rows.remove(at: ip.row)
        tableView.deleteRows(at: [ip], with: .automatic)
        Library.shared.removeEntries([r.id], from: id)
    }
    override func tableView(_ tableView: UITableView, moveRowAt from: IndexPath, to: IndexPath) {
        let before = rows
        guard from.row < before.count, to.row < before.count else { return }
        let moved = before[from.row].id
        let target = before[to.row].id
        let r = rows.remove(at: from.row)
        rows.insert(r, at: to.row)
        // `rows` skips songs whose details are not known yet, so find the positions among all live entries
        guard let p = Library.shared.playlist(id) else { return }
        let live = p.live.map { $0.id }
        if let fromIdx = live.firstIndex(of: moved), let toIdx = live.firstIndex(of: target) {
            Library.shared.moveRow(in: id, from: fromIdx, to: toIdx)
        }
    }
}
