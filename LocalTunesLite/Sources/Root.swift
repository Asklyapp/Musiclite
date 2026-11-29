import UIKit

/// Tabs + the mini player that sits right above the tab bar.
final class RootViewController: UIViewController {
    private let tabs = UITabBarController()
    private let mini = MiniPlayerView()
    private let miniHeight: CGFloat = 60
    private var observers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        func nav(_ vc: UIViewController, _ title: String) -> UINavigationController {
            vc.title = title
            let n = UINavigationController(rootViewController: vc)
            n.tabBarItem = UITabBarItem(title: title, image: nil, tag: 0)
            return n
        }
        let listen = nav(ListenNowViewController(), "Listen Now")
        let search = nav(SearchViewController(), "Search")
        let library = nav(LibraryViewController(), "Library")
        let settings = nav(SettingsViewController(), "Settings")
        listen.tabBarItem.image = Icon.play.image(26, color: .gray)
        search.tabBarItem.image = Self.searchIcon()
        library.tabBarItem.image = Icon.list.image(26, color: .gray)
        settings.tabBarItem.image = Icon.more.image(26, color: .gray)
        tabs.viewControllers = [listen, search, library, settings]

        addChild(tabs)
        tabs.view.frame = view.bounds
        tabs.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(tabs.view)
        tabs.didMove(toParent: self)

        mini.isHidden = true
        mini.onTap = { [weak self] in self?.openPlayer() }
        view.addSubview(mini)

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.updateMini() })
        observers.append(nc.addObserver(forName: .syncAlert, object: nil, queue: .main) { [weak self] n in
            guard let s = self, let t = n.userInfo?["title"] as? String else { return }
            (s.presentedViewController ?? s).showAlert(t, n.userInfo?["message"] as? String)
        })
    }

    private static func searchIcon() -> UIImage {
        let s: CGFloat = 26
        return UIGraphicsImageRenderer(size: CGSize(width: s, height: s)).image { _ in
            UIColor.gray.setStroke()
            let c = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 14, height: 14)); c.lineWidth = 2.4; c.stroke()
            let h = UIBezierPath(); h.lineWidth = 2.8; h.lineCapStyle = .round
            h.move(to: CGPoint(x: 16, y: 16)); h.addLine(to: CGPoint(x: 22, y: 22)); h.stroke()
        }.withRenderingMode(.alwaysOriginal)
    }

    private func updateMini() {
        let show = LitePlayer.shared.current != nil
        if mini.isHidden == show {
            mini.isHidden = !show
            let inset: CGFloat = show ? miniHeight : 0
            for c in tabs.viewControllers ?? [] { c.additionalSafeAreaInsets.bottom = inset }
            view.setNeedsLayout()
        }
        mini.refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bar = tabs.tabBar
        let barTop = view.convert(bar.frame, from: tabs.view).minY
        mini.frame = CGRect(x: 0, y: barTop - miniHeight, width: view.bounds.width, height: miniHeight)
    }

    private func openPlayer() {
        let vc = NowPlayingViewController()
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }
}

final class MiniPlayerView: UIView {
    var onTap: (() -> Void)?
    private let art = ArtView()
    private let title = UILabel()
    private let sub = UILabel()
    private let play = UIButton(type: .custom)
    private let next = UIButton(type: .custom)
    private let progress = UIView()
    private let spinner = UIActivityIndicatorView(style: .gray)
    private var tickObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.97, alpha: 1)
        layer.shadowColor = UIColor.black.cgColor; layer.shadowOpacity = 0.12; layer.shadowRadius = 3; layer.shadowOffset = CGSize(width: 0, height: -1)
        title.font = .boldSystemFont(ofSize: 15); sub.font = .systemFont(ofSize: 13); sub.textColor = Theme.secondary
        progress.backgroundColor = Theme.accent
        play.addTarget(self, action: #selector(playTap), for: .touchUpInside)
        next.addTarget(self, action: #selector(nextTap), for: .touchUpInside)
        next.setImage(Icon.next.image(30), for: .normal)
        let texts = UIStackView(arrangedSubviews: [title, sub]); texts.axis = .vertical
        for v in [art, texts, play, next, spinner, progress] as [UIView] { addSubview(v) }
        for v in [art, texts, play, next, spinner] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), art.centerYAnchor.constraint(equalTo: centerYAnchor),
            art.widthAnchor.constraint(equalToConstant: 44), art.heightAnchor.constraint(equalToConstant: 44),
            texts.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 10), texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: play.leadingAnchor, constant: -8),
            next.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), next.centerYAnchor.constraint(equalTo: centerYAnchor),
            next.widthAnchor.constraint(equalToConstant: 44), next.heightAnchor.constraint(equalToConstant: 44),
            play.trailingAnchor.constraint(equalTo: next.leadingAnchor), play.centerYAnchor.constraint(equalTo: centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 44), play.heightAnchor.constraint(equalToConstant: 44),
            spinner.centerXAnchor.constraint(equalTo: play.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: play.centerYAnchor)
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        tickObserver = NotificationCenter.default.addObserver(forName: .playerTick, object: nil, queue: .main) { [weak self] _ in self?.updateProgress() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = tickObserver { NotificationCenter.default.removeObserver(o) } }

    override func layoutSubviews() { super.layoutSubviews(); updateProgress() }

    func refresh() {
        let p = LitePlayer.shared
        guard let t = p.current else { return }
        title.text = t.title
        sub.text = p.isLoading ? "Loading\u{2026}" : (p.errorText != nil ? "Couldn\u{2019}t load this song" : t.artist)
        art.show(t, maxPixel: 120)
        play.setImage((p.isPlaying ? Icon.pause : Icon.play).image(30), for: .normal)
        play.isHidden = p.isLoading
        if p.isLoading { spinner.startAnimating() } else { spinner.stopAnimating() }
        updateProgress()
    }
    private func updateProgress() {
        let p = LitePlayer.shared
        let f = p.duration > 0 ? CGFloat(min(1, p.time / p.duration)) : 0
        progress.frame = CGRect(x: 0, y: 0, width: bounds.width * f, height: 2)
    }
    @objc private func tap() { onTap?() }
    @objc private func playTap() { LitePlayer.shared.togglePlay() }
    @objc private func nextTap() { LitePlayer.shared.next() }
}

// MARK: - Now Playing

final class NowPlayingViewController: UIViewController {
    private let art = ArtView()
    private let title = UILabel()
    private let sub = UILabel()
    private let slider = UISlider()
    private let elapsed = UILabel()
    private let remaining = UILabel()
    private let play = UIButton(type: .custom)
    private let prev = UIButton(type: .custom)
    private let next = UIButton(type: .custom)
    private let shuffle = UIButton(type: .custom)
    private let rep = UIButton(type: .custom)
    private let heart = UIButton(type: .custom)
    private let queueBtn = UIButton(type: .custom)
    private let close = UIButton(type: .custom)
    private let status = UILabel()
    private var dragging = false
    private var observers: [NSObjectProtocol] = []
    private var shownID: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        close.setImage(Icon.down.image(30, color: .black), for: .normal)
        close.addTarget(self, action: #selector(dismissMe), for: .touchUpInside)
        title.font = .boldSystemFont(ofSize: 22); title.textAlignment = .center
        sub.font = .systemFont(ofSize: 17); sub.textColor = Theme.secondary; sub.textAlignment = .center
        status.font = .systemFont(ofSize: 13); status.textColor = Theme.accent; status.textAlignment = .center; status.numberOfLines = 2
        for l in [elapsed, remaining] { l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); l.textColor = Theme.secondary }
        remaining.textAlignment = .right
        slider.minimumTrackTintColor = Theme.accent
        slider.addTarget(self, action: #selector(dragStart), for: .touchDown)
        slider.addTarget(self, action: #selector(dragEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        slider.addTarget(self, action: #selector(dragMove), for: .valueChanged)
        play.addTarget(self, action: #selector(playTap), for: .touchUpInside)
        prev.setImage(Icon.prev.image(40), for: .normal); prev.addTarget(self, action: #selector(prevTap), for: .touchUpInside)
        next.setImage(Icon.next.image(40), for: .normal); next.addTarget(self, action: #selector(nextTap), for: .touchUpInside)
        shuffle.addTarget(self, action: #selector(shuffleTap), for: .touchUpInside)
        rep.addTarget(self, action: #selector(repTap), for: .touchUpInside)
        heart.addTarget(self, action: #selector(heartTap), for: .touchUpInside)
        queueBtn.setImage(Icon.list.image(26), for: .normal); queueBtn.addTarget(self, action: #selector(queueTap), for: .touchUpInside)

        let times = UIStackView(arrangedSubviews: [elapsed, remaining]); times.distribution = .fillEqually
        let transport = UIStackView(arrangedSubviews: [prev, play, next]); transport.distribution = .equalSpacing
        let extras = UIStackView(arrangedSubviews: [shuffle, heart, queueBtn, rep]); extras.distribution = .equalSpacing
        let col = UIStackView(arrangedSubviews: [title, sub, status, slider, times, transport, extras])
        col.axis = .vertical; col.spacing = 14

        for v in [close, art, col] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        let side = art.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.7)
        side.priority = .defaultHigh
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(equalTo: g.topAnchor, constant: 4), close.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            close.widthAnchor.constraint(equalToConstant: 60), close.heightAnchor.constraint(equalToConstant: 40),
            art.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 8), art.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            side, art.heightAnchor.constraint(equalTo: art.widthAnchor),
            art.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.42),
            col.topAnchor.constraint(equalTo: art.bottomAnchor, constant: 18),
            col.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            col.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            col.leadingAnchor.constraint(greaterThanOrEqualTo: g.leadingAnchor, constant: 24),
            col.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -24),
            col.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -48).withPriority(.defaultHigh),
            play.widthAnchor.constraint(equalToConstant: 64), play.heightAnchor.constraint(equalToConstant: 64),
            prev.widthAnchor.constraint(equalToConstant: 56), next.widthAnchor.constraint(equalToConstant: 56),
            shuffle.widthAnchor.constraint(equalToConstant: 44), rep.widthAnchor.constraint(equalToConstant: 44),
            heart.widthAnchor.constraint(equalToConstant: 44), queueBtn.widthAnchor.constraint(equalToConstant: 44),
            shuffle.heightAnchor.constraint(equalToConstant: 44)
        ])
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        observers.append(nc.addObserver(forName: .playerTick, object: nil, queue: .main) { [weak self] _ in self?.tick() })
        observers.append(nc.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in self?.refreshHeart() })
        refresh()
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let i = Int(s); return String(format: "%d:%02d", i / 60, i % 60)
    }

    private func refresh() {
        let p = LitePlayer.shared
        guard let t = p.current else { dismiss(animated: true); return }
        if shownID != t.id { shownID = t.id; art.show(t, maxPixel: 700); art.layer.cornerRadius = 10 }
        title.text = t.title; sub.text = t.artist
        status.text = p.isLoading ? "Loading\u{2026}" : (p.errorText ?? "")
        play.setImage((p.isPlaying ? Icon.pause : Icon.play).image(64), for: .normal)
        shuffle.setImage(Icon.shuffle.image(26, color: p.shuffle ? Theme.accent : .black), for: .normal)
        let rIcon: Icon = p.repeatMode == .one ? .repeatOne : .repeatAll
        rep.setImage(rIcon.image(26, color: p.repeatMode == .off ? .black : Theme.accent), for: .normal)
        refreshHeart()
        tick()
    }
    private func refreshHeart() {
        guard let t = LitePlayer.shared.current else { return }
        let fav = Library.shared.isFavorite(t)
        heart.setImage((fav ? Icon.heartFill : Icon.heart).image(26, color: fav ? Theme.accent : .black), for: .normal)
    }
    private func tick() {
        let p = LitePlayer.shared
        let d = p.duration
        if !dragging { slider.maximumValue = Float(max(1, d)); slider.value = Float(p.time) }
        elapsed.text = fmt(dragging ? Double(slider.value) : p.time)
        remaining.text = "-" + fmt(max(0, d - (dragging ? Double(slider.value) : p.time)))
    }

    @objc private func dismissMe() { dismiss(animated: true) }
    @objc private func playTap() { LitePlayer.shared.togglePlay() }
    @objc private func prevTap() { LitePlayer.shared.previous() }
    @objc private func nextTap() { LitePlayer.shared.next() }
    @objc private func shuffleTap() { LitePlayer.shared.shuffle.toggle(); refresh() }
    @objc private func repTap() {
        let p = LitePlayer.shared
        p.repeatMode = p.repeatMode == .off ? .all : (p.repeatMode == .all ? .one : .off)
        refresh()
    }
    @objc private func heartTap() { if let t = LitePlayer.shared.current { Library.shared.toggleFavorite(t) } }
    @objc private func queueTap() { present(UINavigationController(rootViewController: QueueViewController()), animated: true) }
    @objc private func dragStart() { dragging = true }
    @objc private func dragMove() { tick() }
    @objc private func dragEnd() { dragging = false; LitePlayer.shared.seek(to: Double(slider.value)) }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint { priority = p; return self }
}

/// "Up Next": the queue; tap a song to jump to it.
final class QueueViewController: SongListViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Up Next"
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        tracks = LitePlayer.shared.queue
    }
    @objc private func done() { dismiss(animated: true) }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        LitePlayer.shared.jump(to: indexPath.row)
    }
}
