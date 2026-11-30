import UIKit

/// Square cover that loads its picture (from a file's tags or from the web) and shows a note icon until then.
final class ArtView: UIImageView {
    private var token = ""
    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        backgroundColor = Theme.placeholder
        layer.cornerRadius = 8
    }
    required init?(coder: NSCoder) { fatalError() }
    convenience init() { self.init(frame: .zero) }

    func show(_ t: Track?, maxPixel: CGFloat = 200) { show(url: t?.artworkURL, local: t?.artwork, key: t?.id ?? "", maxPixel: maxPixel) }

    func show(url: URL?, local: UIImage? = nil, key: String? = nil, maxPixel: CGFloat = 200) {
        let k = key ?? url?.absoluteString ?? ""
        token = k
        if let l = local { image = l; return }
        image = Icon.note.image(30, color: UIColor(white: 0.65, alpha: 1))
        contentMode = .center
        guard let u = url else { return }
        Art.load(u, maxPixel: maxPixel) { [weak self] img in
            guard let self = self, self.token == k, let img = img else { return }
            self.contentMode = .scaleAspectFill
            self.image = img
        }
    }
}

/// A row: cover, two lines of text and an optional "..." button.
final class SongCell: UITableViewCell {
    static let id = "SongCell"
    let art = ArtView()
    let title = UILabel()
    let sub = UILabel()
    let status = UILabel()
    let more = UIButton(type: .custom)
    var onMore: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        title.font = .systemFont(ofSize: 17, weight: .medium)
        sub.font = .systemFont(ofSize: 14)
        sub.textColor = Theme.secondary
        status.font = .systemFont(ofSize: 11)
        status.textColor = Theme.secondary
        more.setImage(Icon.more.image(24, color: Theme.secondary), for: .normal)
        more.addTarget(self, action: #selector(tapMore), for: .touchUpInside)
        let texts = UIStackView(arrangedSubviews: [title, sub])
        texts.axis = .vertical; texts.spacing = 2
        for v in [art, texts, status, more] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        status.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            art.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            art.widthAnchor.constraint(equalToConstant: 52), art.heightAnchor.constraint(equalToConstant: 52),
            texts.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 14),
            texts.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: texts.trailingAnchor, constant: 6),
            status.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            more.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 4),
            more.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            more.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 36), more.heightAnchor.constraint(equalToConstant: 44),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 68)
        ])
        separatorInset = UIEdgeInsets(top: 0, left: 82, bottom: 0, right: 0)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tapMore() { onMore?() }

    func configure(_ t: Track, playing: Bool) {
        title.text = t.title
        title.textColor = playing ? Theme.accent : .black
        sub.text = t.artist + (t.album.isEmpty ? "" : " \u{00B7} " + t.album)
        art.show(t)
        status.text = t.isOnline && OnlineStore.shared.isOnDisk(t.id) ? "\u{2193}" : ""
    }
}

/// A plain row with a title, an optional subtitle and a cover.
final class RowCell: UITableViewCell {
    static let id = "RowCell"
    let art = ArtView()
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .subtitle, reuseIdentifier: reuseIdentifier)
        art.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(art)
        detailTextLabel?.textColor = Theme.secondary
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            art.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            art.widthAnchor.constraint(equalToConstant: 48), art.heightAnchor.constraint(equalToConstant: 48),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 64)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let x = layoutMargins.left + 48 + 12
        textLabel?.frame.origin.x = x
        detailTextLabel?.frame.origin.x = x
    }
}

/// Two buttons at the top of a list of songs.
final class PlayHeader: UIView {
    var onPlay: (() -> Void)?
    var onShuffle: (() -> Void)?
    init(width: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 64))
        autoresizingMask = [.flexibleWidth]
        let play = Self.button("Play", Icon.play.image(20, color: Theme.accent), #selector(playTap))
        let shuf = Self.button("Shuffle", Icon.shuffle.image(20, color: Theme.accent), #selector(shuffleTap))
        let stack = UIStackView(arrangedSubviews: [play, shuf])
        stack.axis = .horizontal; stack.spacing = 12; stack.distribution = .fillEqually
        stack.frame = bounds.insetBy(dx: 16, dy: 10)
        stack.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(stack)
        for b in [play, shuf] { b.addTarget(self, action: b === play ? #selector(playTap) : #selector(shuffleTap), for: .touchUpInside) }
    }
    required init?(coder: NSCoder) { fatalError() }
    private static func button(_ t: String, _ icon: UIImage, _ sel: Selector) -> UIButton {
        let b = UIButton(type: .custom)
        b.setTitle("  " + t, for: .normal)
        b.setImage(icon, for: .normal)
        b.setTitleColor(Theme.accent, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        b.backgroundColor = Theme.accentSoft
        b.layer.cornerRadius = 12
        return b
    }
    @objc private func playTap() { onPlay?() }
    @objc private func shuffleTap() { onShuffle?() }
}

// MARK: - Song actions (the "..." menu)

enum SongActions {
    static func present(for t: Track, from vc: UIViewController, source: UIView?) {
        let sheet = UIAlertController(title: t.title, message: t.artist, preferredStyle: .actionSheet)
        let player = LitePlayer.shared
        sheet.addAction(UIAlertAction(title: "Play Next", style: .default) { _ in player.playNext(t) })
        sheet.addAction(UIAlertAction(title: "Add to Queue", style: .default) { _ in player.addToQueue(t) })
        sheet.addAction(UIAlertAction(title: "Add to Playlist\u{2026}", style: .default) { _ in addToPlaylist(t, from: vc, source: source) })
        let fav = Library.shared.isFavorite(t)
        sheet.addAction(UIAlertAction(title: fav ? "Remove from Favorites" : "Add to Favorites", style: .default) { _ in Library.shared.toggleFavorite(t) })
        if t.isOnline {
            let on = OnlineStore.shared.isOnDisk(t.id)
            sheet.addAction(UIAlertAction(title: on ? "Downloaded" : "Download", style: .default) { _ in
                guard !on else { return }
                OnlineStore.shared.remember(t, played: false)
                OnlineStore.shared.pin([t])
                OnlineStore.shared.ensureFile(t, urgent: false, completion: nil)
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        pop(sheet, vc, source)
        vc.present(sheet, animated: true)
    }

    static func addToPlaylist(_ t: Track, from vc: UIViewController, source: UIView?) {
        let lists = Library.shared.playlists
        let sheet = UIAlertController(title: "Add to Playlist", message: lists.isEmpty ? "You don\u{2019}t have a playlist yet." : nil, preferredStyle: .actionSheet)
        for p in lists { sheet.addAction(UIAlertAction(title: p.name, style: .default) { _ in Library.shared.add(t, to: p.id) }) }
        sheet.addAction(UIAlertAction(title: "New Playlist\u{2026}", style: .default) { _ in
            promptName(title: "New Playlist", initial: "", from: vc) { name in
                if let e = Library.shared.createPlaylist(name) { vc.showAlert("Couldn\u{2019}t create", e.localizedDescription); return }
                if let p = Library.shared.playlists.first(where: { $0.nameKey == Playlist.key(name) }) { Library.shared.add(t, to: p.id) }
            }
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        pop(sheet, vc, source)
        vc.present(sheet, animated: true)
    }

    static func promptName(title: String, initial: String, from vc: UIViewController, done: @escaping (String) -> Void) {
        let a = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        a.addTextField { $0.text = initial; $0.placeholder = "Name"; $0.autocapitalizationType = .words }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Save", style: .default) { _ in done(a.textFields?.first?.text ?? "") })
        vc.present(a, animated: true)
    }

    private static func pop(_ sheet: UIAlertController, _ vc: UIViewController, _ source: UIView?) {
        if let p = sheet.popoverPresentationController {       // iPad: an action sheet needs something to point at
            let v = source ?? vc.view!
            p.sourceView = v
            p.sourceRect = source == nil ? CGRect(x: v.bounds.midX, y: v.bounds.midY, width: 1, height: 1) : v.bounds
        }
    }
}

// MARK: - A list of songs (used by albums, artists, search, playlists, recents...)

class SongListViewController: UITableViewController {
    var tracks: [Track] = [] { didSet { if isViewLoaded { tableView.reloadData() } } }
    private var observers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(SongCell.self, forCellReuseIdentifier: SongCell.id)
        tableView.rowHeight = 68
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.tableView.reloadData() })
        observers.append(nc.addObserver(forName: .fileReady, object: nil, queue: .main) { [weak self] _ in self?.tableView.reloadData() })
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func addPlayHeader() {
        let h = PlayHeader(width: view.bounds.width)
        h.onPlay = { [weak self] in guard let s = self, !s.tracks.isEmpty else { return }; LitePlayer.shared.play(s.tracks) }
        h.onShuffle = { [weak self] in guard let s = self, !s.tracks.isEmpty else { return }; LitePlayer.shared.play(s.tracks, startAt: Int.random(in: 0..<s.tracks.count), shuffled: true) }
        tableView.tableHeaderView = h
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { tracks.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let c = tableView.dequeueReusableCell(withIdentifier: SongCell.id, for: indexPath) as! SongCell
        let t = tracks[indexPath.row]
        c.configure(t, playing: LitePlayer.shared.current == t)
        c.onMore = { [weak self, weak c] in guard let s = self else { return }; SongActions.present(for: t, from: s, source: c?.more) }
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        LitePlayer.shared.play(tracks, startAt: indexPath.row)
    }
}


// MARK: - Section headers and horizontal carousels (the look of the new Music app)

enum SectionHeader {
    static func make(_ text: String, width: CGFloat) -> UIView {
        let v = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 46))
        v.backgroundColor = .white
        let l = UILabel(frame: CGRect(x: 16, y: 10, width: width - 32, height: 30))
        l.autoresizingMask = [.flexibleWidth]
        l.text = text
        l.font = .systemFont(ofSize: 22, weight: .bold)
        v.addSubview(l)
        return v
    }
}

struct CardItem {
    var title: String
    var subtitle: String
    var url: URL? = nil
    var local: UIImage? = nil
    var key: String
    var round = false
}

final class CardCell: UICollectionViewCell {
    static let id = "CardCell"
    private let art = ArtView()
    private let title = UILabel()
    private let sub = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 15, weight: .medium)
        sub.font = .systemFont(ofSize: 13); sub.textColor = Theme.secondary
        for v in [art, title, sub] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        NSLayoutConstraint.activate([
            art.topAnchor.constraint(equalTo: contentView.topAnchor), art.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            art.trailingAnchor.constraint(equalTo: contentView.trailingAnchor), art.heightAnchor.constraint(equalTo: contentView.widthAnchor),
            title.topAnchor.constraint(equalTo: art.bottomAnchor, constant: 8),
            title.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), title.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            sub.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), sub.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        art.layer.cornerRadius = isRound ? contentView.bounds.width / 2 : 10
    }
    private var isRound = false
    func configure(_ c: CardItem) {
        isRound = c.round
        title.text = c.title; sub.text = c.subtitle
        title.textAlignment = c.round ? .center : .natural
        sub.textAlignment = c.round ? .center : .natural
        art.show(url: c.url, local: c.local, key: c.key, maxPixel: 360)
        setNeedsLayout()
    }
}

/// One table row that holds a horizontally scrolling row of covers.
final class CarouselCell: UITableViewCell, UICollectionViewDataSource, UICollectionViewDelegate {
    static let id = "CarouselCell"
    static var cardSize: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 184 : 150 }
    static var height: CGFloat { cardSize + 60 }
    var items: [CardItem] = [] { didSet { collection.reloadData() } }
    var onSelect: ((Int) -> Void)?
    private let collection: UICollectionView

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = CGSize(width: CarouselCell.cardSize, height: CarouselCell.cardSize + 50)
        layout.minimumLineSpacing = 14
        layout.sectionInset = UIEdgeInsets(top: 4, left: 16, bottom: 0, right: 16)
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        collection.backgroundColor = .clear
        collection.showsHorizontalScrollIndicator = false
        collection.register(CardCell.self, forCellWithReuseIdentifier: CardCell.id)
        collection.dataSource = self; collection.delegate = self
        collection.frame = contentView.bounds
        collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(collection)
        separatorInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: .greatestFiniteMagnitude)    // no line under a carousel
    }
    required init?(coder: NSCoder) { fatalError() }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: CardCell.id, for: ip) as! CardCell
        c.configure(items[ip.item])
        return c
    }
    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) { onSelect?(ip.item) }
}
