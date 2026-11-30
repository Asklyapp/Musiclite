import UIKit

// MARK: - Listen Now

final class ListenNowViewController: UITableViewController {
    private var chart = DZResults()
    private var recent: [Track] = []
    private var loading = false
    private var failed = false
    private var observers: [NSObjectProtocol] = []

    private enum Section { case recent, songs, albums, artists }
    private var sections: [Section] {
        var s: [Section] = []
        if !recent.isEmpty { s.append(.recent) }
        if !chart.songs.isEmpty { s.append(.songs) }
        if !chart.albums.isEmpty { s.append(.albums) }
        if !chart.artists.isEmpty { s.append(.artists) }
        return s
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(SongCell.self, forCellReuseIdentifier: SongCell.id)
        tableView.register(RowCell.self, forCellReuseIdentifier: RowCell.id)
        tableView.register(CarouselCell.self, forCellReuseIdentifier: CarouselCell.id)
        tableView.rowHeight = 68
        tableView.tableFooterView = UIView()
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(load), for: .valueChanged)
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.tableView.reloadData() })
        observers.append(nc.addObserver(forName: .onlineChanged, object: nil, queue: .main) { [weak self] _ in self?.updateRecent() })
        updateRecent()
        load()
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    private func updateRecent() { recent = Array(OnlineStore.shared.recent.prefix(10)); tableView.reloadData() }

    @objc private func load() {
        Deezer.chart { [weak self] r in
            guard let self = self else { return }
            self.refreshControl?.endRefreshing()
            switch r {
            case .success(let c): self.chart = c; self.failed = false
            case .failure: self.failed = self.chart.songs.isEmpty
            }
            self.tableView.reloadData()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { max(1, sections.count) }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard section < sections.count else { return nil }
        switch sections[section] { case .recent: return "Recently Played"; case .songs: return "Top Songs"; case .albums: return "Top Albums"; case .artists: return "Top Artists" }
    }
    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let t = self.tableView(tableView, titleForHeaderInSection: section) else { return nil }
        return SectionHeader.make(t, width: tableView.bounds.width)
    }
    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { section < sections.count ? 46 : 0 }
    override func tableView(_ tableView: UITableView, heightForRowAt ip: IndexPath) -> CGFloat {
        guard ip.section < sections.count else { return 64 }
        switch sections[ip.section] { case .songs: return 68; default: return CarouselCell.height }
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard section < sections.count else { return 1 }
        switch sections[section] { case .songs: return chart.songs.count; default: return 1 }       // the others are one carousel row
    }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        guard ip.section < sections.count else {
            let c = UITableViewCell(style: .default, reuseIdentifier: nil)
            c.textLabel?.text = failed ? "Can\u{2019}t reach the music catalog. Pull down to try again." : "Loading\u{2026}"
            c.textLabel?.textColor = Theme.secondary; c.textLabel?.numberOfLines = 0; c.selectionStyle = .none
            return c
        }
        switch sections[ip.section] {
        case .songs:
            let t = chart.songs[ip.row]
            let c = tableView.dequeueReusableCell(withIdentifier: SongCell.id, for: ip) as! SongCell
            c.configure(t, playing: LitePlayer.shared.current == t)
            c.onMore = { [weak self, weak c] in guard let s = self else { return }; SongActions.present(for: t, from: s, source: c?.more) }
            return c
        case .recent:
            let c = tableView.dequeueReusableCell(withIdentifier: CarouselCell.id, for: ip) as! CarouselCell
            c.items = recent.map { CardItem(title: $0.title, subtitle: $0.artist, url: $0.artworkURL, local: $0.artwork, key: $0.id) }
            c.onSelect = { [weak self] i in guard let s = self, i < s.recent.count else { return }; LitePlayer.shared.play(s.recent, startAt: i) }
            return c
        case .albums:
            let c = tableView.dequeueReusableCell(withIdentifier: CarouselCell.id, for: ip) as! CarouselCell
            c.items = chart.albums.map { CardItem(title: $0.title, subtitle: $0.artist, url: $0.cover, key: "al\($0.id)") }
            c.onSelect = { [weak self] i in guard let s = self, i < s.chart.albums.count else { return }; s.navigationController?.pushViewController(AlbumViewController(album: s.chart.albums[i]), animated: true) }
            return c
        case .artists:
            let c = tableView.dequeueReusableCell(withIdentifier: CarouselCell.id, for: ip) as! CarouselCell
            c.items = chart.artists.map { CardItem(title: $0.name, subtitle: "Artist", url: $0.picture, key: "ar\($0.id)", round: true) }
            c.onSelect = { [weak self] i in guard let s = self, i < s.chart.artists.count else { return }; s.navigationController?.pushViewController(ArtistViewController(artist: s.chart.artists[i]), animated: true) }
            return c
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        guard ip.section < sections.count else { return }
        if sections[ip.section] == .songs { LitePlayer.shared.play(chart.songs, startAt: ip.row) }       // carousels handle their own taps
    }
}

// MARK: - Album / Artist

final class AlbumViewController: SongListViewController {
    private let album: DZAlbum
    init(album: DZAlbum) { self.album = album; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = album.title
        addPlayHeader()
        Deezer.albumTracks(album.id) { [weak self] r in if case .success(let t) = r { self?.tracks = t } }
    }
}

final class ArtistViewController: SongListViewController {
    private let artist: DZArtist
    private var albums: [DZAlbum] = []
    init(artist: DZArtist) { self.artist = artist; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = artist.name
        tableView.register(RowCell.self, forCellReuseIdentifier: RowCell.id)
        addPlayHeader()
        Deezer.artistTop(artist.id) { [weak self] r in if case .success(let t) = r { self?.tracks = t } }
        Deezer.artistAlbums(artist.id) { [weak self] r in if case .success(let a) = r { self?.albums = a; self?.tableView.reloadData() } }
    }
    override func numberOfSections(in tableView: UITableView) -> Int { albums.isEmpty ? 1 : 2 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { section == 0 ? "Top Songs" : "Albums" }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? tracks.count : albums.count }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        if ip.section == 0 { return super.tableView(tableView, cellForRowAt: ip) }
        let a = albums[ip.row]
        let c = tableView.dequeueReusableCell(withIdentifier: RowCell.id, for: ip) as! RowCell
        c.textLabel?.text = a.title; c.detailTextLabel?.text = a.artist; c.art.show(url: a.cover); c.accessoryType = .disclosureIndicator
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        if ip.section == 0 { super.tableView(tableView, didSelectRowAt: ip); return }
        tableView.deselectRow(at: ip, animated: true)
        navigationController?.pushViewController(AlbumViewController(album: albums[ip.row]), animated: true)
    }
}

// MARK: - Search

final class SearchViewController: UITableViewController, UISearchBarDelegate {
    private let search = UISearchController(searchResultsController: nil)
    private var results = DZResults()
    private var message = "Search for songs, artists and albums."
    private var pending: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    private enum Section { case songs, artists, albums }
    private var sections: [Section] {
        var s: [Section] = []
        if !results.songs.isEmpty { s.append(.songs) }
        if !results.artists.isEmpty { s.append(.artists) }
        if !results.albums.isEmpty { s.append(.albums) }
        return s
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(SongCell.self, forCellReuseIdentifier: SongCell.id)
        tableView.register(RowCell.self, forCellReuseIdentifier: RowCell.id)
        tableView.rowHeight = 68
        tableView.keyboardDismissMode = .onDrag
        search.obscuresBackgroundDuringPresentation = false
        search.hidesNavigationBarDuringPresentation = false
        search.searchBar.placeholder = "Songs, artists, albums"
        search.searchBar.delegate = self
        search.searchBar.autocapitalizationType = .none
        navigationItem.searchController = search
        definesPresentationContext = true
        observers.append(NotificationCenter.default.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.tableView.reloadData() })
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        pending?.cancel()
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { results = DZResults(); message = "Search for songs, artists and albums."; tableView.reloadData(); return }
        let w = DispatchWorkItem { [weak self] in self?.run(q) }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        pending?.cancel()
        let q = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { run(q) }
        searchBar.resignFirstResponder()
    }
    private func run(_ q: String) {
        message = "Searching\u{2026}"
        Deezer.search(q) { [weak self] r in
            guard let self = self, q == (self.search.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            switch r {
            case .success(let v): self.results = v; self.message = v.songs.isEmpty ? "No results." : ""
            case .failure: self.results = DZResults(); self.message = "Can\u{2019}t reach the music catalog. Check your connection."
            }
            self.tableView.reloadData()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { max(1, sections.count) }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard section < sections.count else { return nil }
        switch sections[section] { case .songs: return "Songs"; case .artists: return "Artists"; case .albums: return "Albums" }
    }
    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let t = self.tableView(tableView, titleForHeaderInSection: section) else { return nil }
        return SectionHeader.make(t, width: tableView.bounds.width)
    }
    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { section < sections.count ? 46 : 0 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard section < sections.count else { return 1 }
        switch sections[section] { case .songs: return results.songs.count; case .artists: return results.artists.count; case .albums: return results.albums.count }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        guard ip.section < sections.count else {
            let c = UITableViewCell(style: .default, reuseIdentifier: nil)
            c.textLabel?.text = message; c.textLabel?.textColor = Theme.secondary; c.textLabel?.numberOfLines = 0; c.selectionStyle = .none
            return c
        }
        switch sections[ip.section] {
        case .songs:
            let t = results.songs[ip.row]
            let c = tableView.dequeueReusableCell(withIdentifier: SongCell.id, for: ip) as! SongCell
            c.configure(t, playing: LitePlayer.shared.current == t)
            c.onMore = { [weak self, weak c] in guard let s = self else { return }; SongActions.present(for: t, from: s, source: c?.more) }
            return c
        case .artists:
            let a = results.artists[ip.row]
            let c = tableView.dequeueReusableCell(withIdentifier: RowCell.id, for: ip) as! RowCell
            c.textLabel?.text = a.name; c.detailTextLabel?.text = "Artist"; c.art.show(url: a.picture); c.art.layer.cornerRadius = 24; c.accessoryType = .disclosureIndicator
            return c
        case .albums:
            let a = results.albums[ip.row]
            let c = tableView.dequeueReusableCell(withIdentifier: RowCell.id, for: ip) as! RowCell
            c.textLabel?.text = a.title; c.detailTextLabel?.text = a.artist; c.art.show(url: a.cover); c.accessoryType = .disclosureIndicator
            return c
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        guard ip.section < sections.count else { return }
        switch sections[ip.section] {
        case .songs: LitePlayer.shared.play(results.songs, startAt: ip.row)
        case .artists: navigationController?.pushViewController(ArtistViewController(artist: results.artists[ip.row]), animated: true)
        case .albums: navigationController?.pushViewController(AlbumViewController(album: results.albums[ip.row]), animated: true)
        }
    }
}
