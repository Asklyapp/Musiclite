import UIKit
import AVFoundation
import MediaPlayer

enum RepeatMode { case off, all, one }

/// Plays the queue with two AVPlayers so the end of one song can fade into the start of the next (basic crossfade).
/// Everything here runs on the main thread. There is no Automix, no time-stretching and no lock-screen lyrics.
final class LitePlayer: NSObject {
    static let shared = LitePlayer()

    // MARK: State (read by the screens)
    private(set) var queue: [Track] = []
    private(set) var index = 0
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var errorText: String?
    var shuffle = false { didSet { if oldValue != shuffle { reshuffle() } } }
    var repeatMode: RepeatMode = .off { didSet { post(.playerChanged) } }
    /// Seconds of overlap between two songs (0 = no crossfade).
    var crossfade: Double {
        get { (UserDefaults.standard.object(forKey: "crossfade") as? Double) ?? 6 }
        set { UserDefaults.standard.set(newValue, forKey: "crossfade") }
    }
    var current: Track? { index >= 0 && index < queue.count ? queue[index] : nil }

    // MARK: Players
    private let players = [AVPlayer(), AVPlayer()]
    private var active = 0
    private var fadingOut: AVPlayer?
    private var fadeTimer: Timer?
    private var fadeStart = Date()
    private var fadeLength = 0.0
    private var timeObservers: [Any] = []
    private var loadToken = 0
    private var originalOrder: [Track] = []
    private var cachedArt: UIImage?
    private var cachedArtID: String?
    private var lastNowPlayingUpdate = Date.distantPast

    private var player: AVPlayer { players[active] }
    private var other: AVPlayer { players[1 - active] }

    var time: Double { let t = CMTimeGetSeconds(player.currentTime()); return t.isFinite ? max(0, t) : 0 }
    var duration: Double {
        if let d = player.currentItem?.duration, d.isNumeric, CMTimeGetSeconds(d) > 0 { return CMTimeGetSeconds(d) }
        return current?.duration ?? 0
    }

    private override init() {
        super.init()
        for p in players { p.automaticallyWaitsToMinimizeStalling = false }
        for p in players {
            let o = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak p] _ in
                guard let self = self, let p = p, p === self.player else { return }
                self.tick()
            }
            timeObservers.append(o)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(itemEnded(_:)), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(interruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
        setupRemote()
    }

    // MARK: Starting playback

    /// Plays `tracks` (a list on screen) starting at `start`.
    func play(_ tracks: [Track], startAt start: Int = 0, shuffled: Bool = false) {
        guard !tracks.isEmpty, start >= 0, start < tracks.count else { return }
        cancelFade(finish: false)
        originalOrder = tracks
        if shuffled {
            shuffle = true
            var rest = tracks; let first = rest.remove(at: start)
            queue = [first] + rest.shuffled()
            index = 0
        } else {
            let wasShuffle = shuffle
            if wasShuffle {
                var rest = tracks; let first = rest.remove(at: start)
                queue = [first] + rest.shuffled(); index = 0
            } else { queue = tracks; index = start }
        }
        startCurrent(autoplay: true)
    }

    func playNext(_ t: Track) { if queue.isEmpty { play([t]) } else { queue.insert(t, at: index + 1); originalOrder.append(t); post(.playerChanged); prefetchAhead() } }
    func addToQueue(_ t: Track) { if queue.isEmpty { play([t]) } else { queue.append(t); originalOrder.append(t); post(.playerChanged) } }

    func jump(to i: Int) {
        guard i >= 0, i < queue.count else { return }
        cancelFade(finish: false)
        index = i
        startCurrent(autoplay: true)
    }

    private func reshuffle() {
        guard !queue.isEmpty, let cur = current else { post(.playerChanged); return }
        if shuffle {
            var rest = queue; rest.remove(at: index)
            queue = [cur] + rest.shuffled(); index = 0
        } else {
            let src = originalOrder.isEmpty ? queue : originalOrder
            queue = src
            index = src.firstIndex(of: cur) ?? 0
        }
        post(.playerChanged)
        prefetchAhead()
    }

    private func configureSession() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [])
        try? s.setActive(true)
    }

    /// Loads queue[index] into the active player. Online songs are downloaded first (their file is needed to play).
    private func startCurrent(autoplay: Bool) {
        guard let t = current else { return }
        configureSession()
        loadToken += 1
        let token = loadToken
        errorText = nil
        player.pause(); other.pause()
        for p in players { p.volume = 1 }
        OnlineStore.shared.remember(t, played: true)
        if t.isOnline, !OnlineStore.shared.fileReady(t) {
            isLoading = true; isPlaying = false
            player.replaceCurrentItem(with: nil)
            post(.playerChanged); updateNowPlaying(force: true)
            OnlineStore.shared.ensureFile(t, urgent: true) { [weak self] err in
                guard let self = self, token == self.loadToken else { return }
                self.isLoading = false
                if let e = err {
                    self.errorText = "Couldn\u{2019}t load this song. \(e.localizedDescription.prefix(120))"
                    self.isPlaying = false
                    post(.playerChanged)
                } else {
                    self.begin(t, autoplay: autoplay)
                }
            }
            return
        }
        begin(t, autoplay: autoplay)
    }

    private func begin(_ t: Track, autoplay: Bool) {
        isLoading = false
        player.replaceCurrentItem(with: AVPlayerItem(url: t.url))
        if autoplay { player.play(); isPlaying = true } else { isPlaying = false }
        loadArt(for: t)
        post(.playerChanged)
        updateNowPlaying(force: true)
        prefetchAhead()
    }

    private func prefetchAhead() {
        var n = 0
        var i = index + 1
        while n < 2 && i < queue.count { OnlineStore.shared.prefetch(queue[i]); i += 1; n += 1 }
    }

    // MARK: Controls

    func togglePlay() { isPlaying ? pause() : resume() }

    func resume() {
        guard current != nil else { return }
        if player.currentItem == nil { if !isLoading { startCurrent(autoplay: true) }; return }
        configureSession()
        player.play()
        if fadingOut != nil { fadingOut?.play() }
        isPlaying = true
        post(.playerChanged); updateNowPlaying(force: true)
    }

    func pause() {
        for p in players { p.pause() }
        isPlaying = false
        post(.playerChanged); updateNowPlaying(force: true)
    }

    func seek(to s: Double) {
        cancelFade(finish: true)
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            self?.updateNowPlaying(force: true)
        }
    }

    func next() {
        guard !queue.isEmpty else { return }
        if let c = current { OnlineStore.shared.cancelDownload(c) }
        cancelFade(finish: false)
        if let n = nextIndex(auto: false) { index = n; startCurrent(autoplay: true) } else { pause(); seek(to: 0) }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if time > 3 || index == 0 { seek(to: 0); return }
        cancelFade(finish: false)
        index -= 1
        startCurrent(autoplay: true)
    }

    private func nextIndex(auto: Bool) -> Int? {
        if auto && repeatMode == .one { return index }
        if index + 1 < queue.count { return index + 1 }
        if repeatMode == .all { return 0 }
        return nil
    }

    // MARK: Time, end of song, crossfade

    private func tick() {
        post(.playerTick)
        updateNowPlaying(force: false)
        guard isPlaying, fadingOut == nil, crossfade > 0.5, repeatMode != .one, let n = nextIndex(auto: true), n != index else { return }
        let d = duration
        let x = min(crossfade, max(0, d / 3))
        guard d > 8, x > 0.5, d - time <= x + 0.1, d - time > 0.2 else { return }
        let nt = queue[n]
        guard OnlineStore.shared.fileReady(nt) else { return }      // next song is not on the iPad yet: it starts when this one ends
        beginFade(to: n, length: d - time)
    }

    private func beginFade(to n: Int, length: Double) {
        let nt = queue[n]
        let old = player
        active = 1 - active
        index = n
        loadToken += 1
        player.replaceCurrentItem(with: AVPlayerItem(url: nt.url))
        player.volume = 0
        player.play()
        fadingOut = old
        fadeLength = max(0.5, length)
        fadeStart = Date()
        OnlineStore.shared.remember(nt, played: true)
        loadArt(for: nt)
        post(.playerChanged); updateNowPlaying(force: true)
        prefetchAhead()
        fadeTimer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.fadeStep() }
        RunLoop.main.add(t, forMode: .common)
        fadeTimer = t
    }

    private func fadeStep() {
        let p = min(1, Date().timeIntervalSince(fadeStart) / fadeLength)
        // equal-power curve: the loudness stays even in the middle of the blend
        player.volume = Float(sin(p * .pi / 2))
        fadingOut?.volume = Float(cos(p * .pi / 2))
        if p >= 1 { cancelFade(finish: true) }
    }

    /// Ends a blend. finish = the new song stays; otherwise both players are being replaced anyway.
    private func cancelFade(finish: Bool) {
        fadeTimer?.invalidate(); fadeTimer = nil
        if let f = fadingOut { f.pause(); f.replaceCurrentItem(with: nil); f.volume = 1 }
        fadingOut = nil
        if finish { player.volume = 1 }
    }

    @objc private func itemEnded(_ n: Notification) {
        guard let item = n.object as? AVPlayerItem, item === player.currentItem else { return }
        if let nx = nextIndex(auto: true) {
            index = nx
            startCurrent(autoplay: true)
        } else {
            isPlaying = false
            player.seek(to: .zero)
            post(.playerChanged); updateNowPlaying(force: true)
        }
    }

    @objc private func interruption(_ n: Notification) {
        guard let v = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: v) else { return }
        if type == .began { isPlaying = false; post(.playerChanged) }
        else if let o = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt, AVAudioSession.InterruptionOptions(rawValue: o).contains(.shouldResume) { resume() }
    }

    @objc private func routeChanged(_ n: Notification) {
        guard let v = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt, AVAudioSession.RouteChangeReason(rawValue: v) == .oldDeviceUnavailable else { return }
        DispatchQueue.main.async { self.pause() }        // headphones unplugged
    }

    // MARK: Lock screen / Control Center (no lyrics)

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in self?.resume(); return .success }
        c.pauseCommand.addTarget { [weak self] _ in self?.pause(); return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.togglePlay(); return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { self?.seek(to: e.positionTime) }
            return .success
        }
    }

    private func loadArt(for t: Track) {
        cachedArt = t.artwork; cachedArtID = t.id
        guard t.artwork == nil, let u = t.artworkURL else { return }
        Art.load(u, maxPixel: 600) { [weak self] img in
            guard let self = self, self.cachedArtID == t.id else { return }
            self.cachedArt = img
            self.updateNowPlaying(force: true)
        }
    }

    private func updateNowPlaying(force: Bool) {
        if !force && Date().timeIntervalSince(lastNowPlayingUpdate) < 5 { return }
        lastNowPlayingUpdate = Date()
        guard let t = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyAlbumTitle: t.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let a = cachedArt { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: a.size) { _ in a } }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func saveState() {
        guard let t = current else { return }
        UserDefaults.standard.set(t.id, forKey: "last.track")
    }
}
