import UIKit

/// Tabs + the floating mini player that sits right above the tab bar.
final class RootViewController: UIViewController {
    private let tabs = UITabBarController()
    private let mini = MiniPlayerView()
    private let miniHeight: CGFloat = 60
    private let miniGap: CGFloat = 8
    private var observers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        func nav(_ vc: UIViewController, _ title: String) -> UINavigationController {
            vc.title = title
            let n = UINavigationController(rootViewController: vc)
            n.navigationBar.prefersLargeTitles = true            // iOS 11+: the big bold titles of the new Music app
            n.navigationBar.tintColor = Theme.accent
            n.tabBarItem = UITabBarItem(title: title, image: nil, tag: 0)
            return n
        }
        let listen = nav(ListenNowViewController(), "Listen Now")
        let search = nav(SearchViewController(), "Search")
        let library = nav(LibraryViewController(), "Library")
        let settings = nav(SettingsViewController(), "Settings")
        listen.tabBarItem.image = Icon.play.image(26).withRenderingMode(.alwaysTemplate)
        search.tabBarItem.image = Self.searchIcon()
        library.tabBarItem.image = Icon.list.image(26).withRenderingMode(.alwaysTemplate)
        settings.tabBarItem.image = Icon.more.image(26).withRenderingMode(.alwaysTemplate)
        tabs.viewControllers = [listen, search, library, settings]
        tabs.tabBar.tintColor = Theme.accent
        if #available(iOS 10.0, *) { tabs.tabBar.unselectedItemTintColor = UIColor(white: 0.55, alpha: 1) }
        tabs.tabBar.isTranslucent = true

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
            UIColor.black.setStroke()
            let c = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 14, height: 14)); c.lineWidth = 2.4; c.stroke()
            let h = UIBezierPath(); h.lineWidth = 2.8; h.lineCapStyle = .round
            h.move(to: CGPoint(x: 16, y: 16)); h.addLine(to: CGPoint(x: 22, y: 22)); h.stroke()
        }.withRenderingMode(.alwaysTemplate)
    }

    private func updateMini() {
        let show = LitePlayer.shared.current != nil
        if mini.isHidden == show {
            mini.isHidden = !show
            let inset: CGFloat = show ? miniHeight + miniGap * 2 : 0
            for c in tabs.viewControllers ?? [] { c.additionalSafeAreaInsets.bottom = inset }
            view.setNeedsLayout()
        }
        mini.refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bar = tabs.tabBar
        let barTop = view.convert(bar.frame, from: tabs.view).minY
        let w = min(view.bounds.width - miniGap * 2, 720)       // a floating card; on the iPad it does not stretch edge to edge
        mini.frame = CGRect(x: (view.bounds.width - w) / 2, y: barTop - miniHeight - miniGap, width: w, height: miniHeight)
    }

    private func openPlayer() {
        let vc = NowPlayingViewController()
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }
}

final class MiniPlayerView: UIView {
    var onTap: (() -> Void)?
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .extraLight))
    private let art = ArtView()
    private let title = UILabel()
    private let sub = UILabel()
    private let play = UIButton(type: .custom)
    private let nextBtn = UIButton(type: .custom)
    private let track = UIView()
    private let progress = UIView()
    private let spinner = UIActivityIndicatorView(style: .gray)
    private var tickObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor; layer.shadowOpacity = 0.18; layer.shadowRadius = 12; layer.shadowOffset = CGSize(width: 0, height: 4)
        blur.frame = bounds; blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.layer.cornerRadius = 16; blur.clipsToBounds = true
        addSubview(blur)
        let host = blur.contentView
        title.font = .systemFont(ofSize: 15, weight: .semibold); sub.font = .systemFont(ofSize: 13); sub.textColor = Theme.secondary
        art.layer.cornerRadius = 8
        track.backgroundColor = UIColor(white: 0, alpha: 0.08)
        progress.backgroundColor = Theme.accent
        play.addTarget(self, action: #selector(playTap), for: .touchUpInside)
        nextBtn.addTarget(self, action: #selector(nextTap), for: .touchUpInside)
        nextBtn.setImage(Icon.next.image(30), for: .normal)
        let texts = UIStackView(arrangedSubviews: [title, sub]); texts.axis = .vertical; texts.spacing = 1
        for v in [art, texts, play, nextBtn, spinner] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; host.addSubview(v) }
        host.addSubview(track); track.addSubview(progress)
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 10), art.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            art.widthAnchor.constraint(equalToConstant: 42), art.heightAnchor.constraint(equalToConstant: 42),
            texts.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 10), texts.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: play.leadingAnchor, constant: -8),
            nextBtn.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -10), nextBtn.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            nextBtn.widthAnchor.constraint(equalToConstant: 44), nextBtn.heightAnchor.constraint(equalToConstant: 44),
            play.trailingAnchor.constraint(equalTo: nextBtn.leadingAnchor), play.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 44), play.heightAnchor.constraint(equalToConstant: 44),
            spinner.centerXAnchor.constraint(equalTo: play.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: play.centerYAnchor)
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        tickObserver = NotificationCenter.default.addObserver(forName: .playerTick, object: nil, queue: .main) { [weak self] _ in self?.updateProgress() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = tickObserver { NotificationCenter.default.removeObserver(o) } }

    override func layoutSubviews() {
        super.layoutSubviews()
        track.frame = CGRect(x: 14, y: bounds.height - 5, width: bounds.width - 28, height: 2)
        track.layer.cornerRadius = 1; progress.layer.cornerRadius = 1
        updateProgress()
    }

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
        progress.frame = CGRect(x: 0, y: 0, width: track.bounds.width * f, height: 2)
    }
    @objc private func tap() { onTap?() }
    @objc private func playTap() { LitePlayer.shared.togglePlay() }
    @objc private func nextTap() { LitePlayer.shared.next() }
}

// MARK: - Now Playing

final class NowPlayingViewController: UIViewController {
    private let backdrop = ArtView()
    private let backdropBlur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    private let backdropDim = UIView()
    private let grabber = UIView()
    private let artHolder = UIView()
    private let art = ArtView()
    private let titleLbl = UILabel()
    private let sub = UILabel()
    private let slider = UISlider()
    private let elapsed = UILabel()
    private let remaining = UILabel()
    private let play = UIButton(type: .custom)
    private let prev = UIButton(type: .custom)
    private let nextBtn = UIButton(type: .custom)
    private let shuffle = UIButton(type: .custom)
    private let rep = UIButton(type: .custom)
    private let heart = UIButton(type: .custom)
    private let queueBtn = UIButton(type: .custom)
    private let close = UIButton(type: .custom)
    private let status = UILabel()
    private var dragging = false
    private var observers: [NSObjectProtocol] = []
    private var shownID: String?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    private static func dot(_ d: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            UIColor.white.setFill(); UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: d, height: d)).fill()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.08, alpha: 1)

        // blurred, darkened cover as the background (like the new Music app)
        backdrop.layer.cornerRadius = 0; backdrop.backgroundColor = UIColor(white: 0.08, alpha: 1)
        backdropDim.backgroundColor = UIColor(white: 0, alpha: 0.28)
        for v in [backdrop, backdropBlur, backdropDim] as [UIView] { v.frame = view.bounds; v.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(v) }

        grabber.backgroundColor = UIColor(white: 1, alpha: 0.45); grabber.layer.cornerRadius = 2.5
        close.setImage(Icon.down.image(30, color: .white), for: .normal)
        close.addTarget(self, action: #selector(dismissMe), for: .touchUpInside)

        artHolder.layer.shadowColor = UIColor.black.cgColor; artHolder.layer.shadowOpacity = 0.45
        artHolder.layer.shadowRadius = 24; artHolder.layer.shadowOffset = CGSize(width: 0, height: 12)
        art.translatesAutoresizingMaskIntoConstraints = false
        artHolder.addSubview(art)

        titleLbl.font = .systemFont(ofSize: 22, weight: .bold); titleLbl.textColor = .white
        sub.font = .systemFont(ofSize: 18); sub.textColor = UIColor(white: 1, alpha: 0.65)
        status.font = .systemFont(ofSize: 13); status.textColor = UIColor(white: 1, alpha: 0.8); status.numberOfLines = 2
        for l in [elapsed, remaining] { l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium); l.textColor = UIColor(white: 1, alpha: 0.6) }
        remaining.textAlignment = .right
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.setThumbImage(Self.dot(14), for: .normal)
        slider.setThumbImage(Self.dot(20), for: .highlighted)
        slider.addTarget(self, action: #selector(dragStart), for: .touchDown)
        slider.addTarget(self, action: #selector(dragEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        slider.addTarget(self, action: #selector(dragMove), for: .valueChanged)
        play.addTarget(self, action: #selector(playTap), for: .touchUpInside)
        prev.setImage(Icon.prev.image(40, color: .white), for: .normal); prev.addTarget(self, action: #selector(prevTap), for: .touchUpInside)
        nextBtn.setImage(Icon.next.image(40, color: .white), for: .normal); nextBtn.addTarget(self, action: #selector(nextTap), for: .touchUpInside)
        shuffle.addTarget(self, action: #selector(shuffleTap), for: .touchUpInside)
        rep.addTarget(self, action: #selector(repTap), for: .touchUpInside)
        heart.addTarget(self, action: #selector(heartTap), for: .touchUpInside)
        queueBtn.setImage(Icon.list.image(26, color: .white), for: .normal); queueBtn.addTarget(self, action: #selector(queueTap), for: .touchUpInside)

        let names = UIStackView(arrangedSubviews: [titleLbl, sub]); names.axis = .vertical; names.spacing = 2
        let titleRow = UIStackView(arrangedSubviews: [names, heart]); titleRow.alignment = .center; titleRow.spacing = 8
        let times = UIStackView(arrangedSubviews: [elapsed, remaining]); times.distribution = .fillEqually
        let transport = UIStackView(arrangedSubviews: [prev, play, nextBtn]); transport.distribution = .equalSpacing
        let extras = UIStackView(arrangedSubviews: [shuffle, queueBtn, rep]); extras.distribution = .equalSpacing
        let col = UIStackView(arrangedSubviews: [titleRow, status, slider, times, transport, extras])
        col.axis = .vertical; col.spacing = 16

        for v in [grabber, close, artHolder, col] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        let side = artHolder.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.82)
        side.priority = UILayoutPriority.defaultHigh
        let colWidth = col.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -56)
        colWidth.priority = UILayoutPriority.defaultHigh
        NSLayoutConstraint.activate([
            grabber.topAnchor.constraint(equalTo: g.topAnchor, constant: 6), grabber.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            grabber.widthAnchor.constraint(equalToConstant: 40), grabber.heightAnchor.constraint(equalToConstant: 5),
            close.topAnchor.constraint(equalTo: grabber.bottomAnchor, constant: 0), close.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            close.widthAnchor.constraint(equalToConstant: 60), close.heightAnchor.constraint(equalToConstant: 36),
            art.leadingAnchor.constraint(equalTo: artHolder.leadingAnchor), art.trailingAnchor.constraint(equalTo: artHolder.trailingAnchor),
            art.topAnchor.constraint(equalTo: artHolder.topAnchor), art.bottomAnchor.constraint(equalTo: artHolder.bottomAnchor),
            artHolder.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 10), artHolder.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            side, artHolder.heightAnchor.constraint(equalTo: artHolder.widthAnchor),
            artHolder.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            artHolder.widthAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.42),
            col.topAnchor.constraint(equalTo: artHolder.bottomAnchor, constant: 26),
            col.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            col.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            col.leadingAnchor.constraint(greaterThanOrEqualTo: g.leadingAnchor, constant: 28),
            col.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -28),
            colWidth,
            play.widthAnchor.constraint(equalToConstant: 68), play.heightAnchor.constraint(equalToConstant: 68),
            prev.widthAnchor.constraint(equalToConstant: 56), nextBtn.widthAnchor.constraint(equalToConstant: 56),
            shuffle.widthAnchor.constraint(equalToConstant: 44), rep.widthAnchor.constraint(equalToConstant: 44),
            heart.widthAnchor.constraint(equalToConstant: 44), heart.heightAnchor.constraint(equalToConstant: 44),
            queueBtn.widthAnchor.constraint(equalToConstant: 44), shuffle.heightAnchor.constraint(equalToConstant: 44)
        ])
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .playerChanged, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        observers.append(nc.addObserver(forName: .playerTick, object: nil, queue: .main) { [weak self] _ in self?.tick() })
        observers.append(nc.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in self?.refreshHeart() })
        refresh()
    }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        art.layer.cornerRadius = 14
        // the cover grows a little while playing, like the new Music app
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let i = Int(s); return String(format: "%d:%02d", i / 60, i % 60)
    }

    private func refresh() {
        let p = LitePlayer.shared
        guard let t = p.current else { dismiss(animated: true); return }
        if shownID != t.id {
            shownID = t.id
            art.show(t, maxPixel: 800)
            backdrop.show(t, maxPixel: 200)
            backdrop.layer.cornerRadius = 0
        }
        titleLbl.text = t.title; sub.text = t.artist
        status.text = p.isLoading ? "Loading\u{2026}" : (p.errorText ?? "")
        status.isHidden = (status.text ?? "").isEmpty
        play.setImage((p.isPlaying ? Icon.pause : Icon.play).image(68, color: .white), for: .normal)
        let dim = UIColor(white: 1, alpha: 0.55)
        shuffle.setImage(Icon.shuffle.image(26, color: p.shuffle ? .white : dim), for: .normal)
        let rIcon: Icon = p.repeatMode == .one ? .repeatOne : .repeatAll
        rep.setImage(rIcon.image(26, color: p.repeatMode == .off ? dim : .white), for: .normal)
        UIView.animate(withDuration: 0.25) { self.artHolder.transform = p.isPlaying ? .identity : CGAffineTransform(scaleX: 0.88, y: 0.88) }
        refreshHeart()
        tick()
    }
    private func refreshHeart() {
        guard let t = LitePlayer.shared.current else { return }
        let fav = Library.shared.isFavorite(t)
        heart.setImage((fav ? Icon.heartFill : Icon.heart).image(26, color: fav ? Theme.accent : .white), for: .normal)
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
