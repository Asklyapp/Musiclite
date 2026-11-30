import UIKit
import AVFoundation
import MediaPlayer

enum RepeatMode { case off, all, one }

/// Plays the queue with two AVPlayers so the end of one song can fade into the start of the next (basic crossfade).
/// Everything here runs on the main thread. Transitions: off, crossfade, or Automix (the C++ planner + Rubber Band pre-render a short
/// transition file while the song plays; see the "Automix" section at the bottom of this file).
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
    /// "off", "crossfade" or "automix"
    var mixMode: String {
        get { UserDefaults.standard.string(forKey: "mixMode") ?? "crossfade" }
        set {
            UserDefaults.standard.set(newValue, forKey: "mixMode")
            if newValue != "automix" { if filePhase { abortFilePhase() }; clearPendingAutomix() }
        }
    }
    private var fadeSeconds: Double {
        switch mixMode {
        case "off": return 0
        case "automix": return max(crossfade, 4)      // the plain crossfade Automix falls back to
        default: return crossfade
        }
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

    // Automix state
    private enum V2State { case idle, rendering, ready, failed }
    private var v2State: V2State = .idle
    private var v2Pair: String?
    private var v2Plan: AMPlan?
    private var v2Result: RenderedTransition?
    private var v2Gen = 0
    private var v2Replans = 0
    private var v2Lead = 24.0
    private var lastWarm = Date.distantPast
    private let renderQueue = DispatchQueue(label: "automix.render", qos: .userInitiated)
    private var fileLoaded = false                    // the rendered file sits in `other`, ready to start
    private var filePhase = false                     // a transition file is scheduled / playing
    private var fileRunning = false                   // ... and has actually started (then `player` is the file player)
    private var fileInfo: RenderedTransition?
    private var fileNext: Track?
    private var fileSwitched = false                  // "now playing" has become the incoming song
    private var fileOldCleared = false
    private var fileBackLoading = false
    private var fileBackReady = false
    private var fileBackStarted = false
    private var fileDuration = 0.0
    private var fileStartHost = CMTime.invalid
    private var fileDeadline = Date()
    private var phaseTimer: Timer?

    private var player: AVPlayer { players[active] }
    private var other: AVPlayer { players[1 - active] }

    private var rawTime: Double { let t = CMTimeGetSeconds(player.currentTime()); return t.isFinite ? max(0, t) : 0 }
    /// Song position. While a transition file plays this is song time (before the cue: outgoing song, after: incoming song).
    var time: Double {
        let raw = rawTime
        if filePhase, fileRunning, let r = fileInfo { return fileSwitched ? r.songTime(atFile: raw) : r.fileStart + raw }
        return raw
    }
    var duration: Double {
        if filePhase, fileRunning, fileDuration > 0 { return fileDuration }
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
        resetAutomix()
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
        lastWarm = .distantPast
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
        if filePhase { abortFilePhase(); return }        // back to the plain song at the same position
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
        if filePhase { abortFilePhase() }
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
        if automixTick() { return }            // Automix is planning / rendering / playing this song change
        guard isPlaying, fadingOut == nil, fadeSeconds > 0.5, repeatMode != .one, let n = nextIndex(auto: true), n != index else { return }
        let d = duration
        let x = min(fadeSeconds, max(0, d / 3))
        guard d > 8, x > 0.5, d - time <= x + 0.1, d - time > 0.2 else { return }
        let nt = queue[n]
        guard OnlineStore.shared.fileReady(nt) else { return }      // next song is not on the iPad yet: it starts when this one ends
        beginFade(to: n, length: d - time)
    }

    private func beginFade(to n: Int, length: Double) {
        let nt = queue[n]
        fileLoaded = false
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
        guard !filePhase, let item = n.object as? AVPlayerItem, item === player.currentItem else { return }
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

// MARK: - Automix (pre-rendered transitions)
//
// While a song plays, the next transition is planned and rendered into a short audio file (the end of this song blended with the
// start of the next, every beat pinned together by Rubber Band). At the planned moment playback switches from the song to the file
// (same audio, so nothing is heard), and later from the file to the plain next song. Two AVPlayers do all of it: while the file plays on
// one, the other holds the old song and then the incoming song. Starts are scheduled on the shared host clock for tight timing.

extension LitePlayer {

    private func peekNext() -> Track? {
        guard let n = nextIndex(auto: true), n != index, n < queue.count else { return nil }
        return queue[n]
    }

    private func warmAnalysis() {
        if let c = current { AutomixStore.shared.request(c) }
        if let n = peekNext(), OnlineStore.shared.fileReady(n) { AutomixStore.shared.request(n) }
    }

    private func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// Called every 0.25 s. Returns true while Automix owns the coming song change (so no plain crossfade is started).
    fileprivate func automixTick() -> Bool {
        guard mixMode == "automix", let cur = current else { return false }
        if filePhase { return true }
        guard isPlaying, fadingOut == nil, repeatMode != .one else { return false }
        let now = time, dur = duration
        guard dur > 30 else { return false }
        if Date().timeIntervalSince(lastWarm) > 3 { lastWarm = Date(); warmAnalysis() }
        guard let nxt = peekNext(), OnlineStore.shared.fileReady(nxt) else { resetV2(); return false }
        let pair = cur.id + ">" + nxt.id
        if v2Pair != pair { resetV2(); v2Pair = pair; v2Replans = 0; v2Lead = min(45, max(24, (dur - now) * 0.35)) }
        switch v2State {
        case .failed:
            return false
        case .idle:
            guard let a = AutomixStore.shared.get(cur), let b = AutomixStore.shared.get(nxt) else { return false }
            guard let p = TransitionRenderer.plan(a: a, aDuration: dur, b: b, bDuration: nxt.duration, notBefore: now + v2Lead) else {
                v2State = .failed
                AutomixLog.shared.log("NO PLAN       \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)) (playing at \(AutomixLog.clock(now))): \(TransitionRenderer.whyNoPlan(a: a, b: b)). A plain crossfade will be used at the end of the song.")
                return false
            }
            v2Plan = p
            v2State = .rendering
            AutomixLog.shared.log(String(format: "PLAN          %@ -> %@: STYLE %@. leave at %@ (to %@, %ld beats), enter next song at %@, cost %.2f, planned while at %@, song length %@",
                                         AutomixLog.name(cur), AutomixLog.name(nxt), String(cString: am_style_name(p.style)).uppercased(),
                                         AutomixLog.clock(p.aStart), AutomixLog.clock(p.aEnd), Int(p.L), AutomixLog.clock(p.bCue), p.cost,
                                         AutomixLog.clock(now), AutomixLog.clock(dur)))
            v2Gen += 1
            let gen = v2Gen, key = pair
            let aDur = dur, bDur = nxt.duration, notBefore = now + v2Lead
            renderQueue.async { [weak self] in
                // If a render fails, plan the next-best style and render that (up to 4 styles) instead of a plain crossfade.
                var plan = p
                var excluded: UInt32 = 0
                var r: RenderedTransition? = nil
                for _ in 0..<4 {
                    r = TransitionRenderer.render(plan: plan, cur: cur, next: nxt, key: key)
                    if r != nil { break }
                    excluded |= (UInt32(1) << UInt32(plan.style))
                    guard let np = TransitionRenderer.plan(a: a, aDuration: aDur, b: b, bDuration: bDur, notBefore: notBefore, exclude: excluded) else { break }
                    AutomixLog.shared.log("RETRY         \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)): trying \(String(cString: am_style_name(np.style))) instead")
                    plan = np
                }
                DispatchQueue.main.async {
                    guard let self = self, gen == self.v2Gen else { if let r = r { try? FileManager.default.removeItem(at: r.url) }; return }
                    guard let r = r else {
                        self.v2State = .failed
                        AutomixLog.shared.log("RENDER GAVE UP \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)): plain crossfade will be used instead")
                        return
                    }
                    self.v2Result = r
                    self.v2State = .ready
                    if !self.filePhase {                     // load the file now so it is ready to start on time
                        let o = self.other
                        o.pause()
                        o.replaceCurrentItem(with: AVPlayerItem(url: r.url))
                        o.volume = 0
                        self.fileLoaded = true
                    }
                }
            }
            return true
        case .rendering:
            if let p = v2Plan, now > p.fileStart - 0.5 {          // too slow (or the listener skipped ahead)
                v2Gen += 1
                if v2Replans < 3, dur - now > 100 {
                    v2Replans += 1
                    v2Lead = 60
                    v2State = .idle
                    AutomixLog.shared.log("REPLAN        \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)): the render was not finished by \(AutomixLog.clock(p.fileStart)), planning a later transition (attempt \(v2Replans))")
                    return false
                }
                v2State = .failed
                AutomixLog.shared.log("TOO SLOW      \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)): the render was not finished by \(AutomixLog.clock(p.fileStart)); plain crossfade will be used")
                return false
            }
            return true
        case .ready:
            guard let r = v2Result else { v2State = .failed; return false }
            let lead = r.fileStart - now
            if lead < 0 {
                AutomixLog.shared.log("MISSED        \(AutomixLog.name(cur)) -> \(AutomixLog.name(nxt)): playback jumped past the planned moment (\(AutomixLog.clock(r.fileStart))); plain crossfade will be used")
                clearPendingAutomix()
                v2State = .failed
                return false
            }
            if lead <= 0.9 { startFilePhase(r, nxt) }
            return true
        }
    }

    private func startFilePhase(_ r: RenderedTransition, _ nxt: Track) {
        guard peekNext()?.id == nxt.id, fileLoaded, let item = other.currentItem else {
            v2State = .failed
            AutomixLog.shared.log("ABORT         transition not started: the queue changed or the file is not loaded")
            clearPendingAutomix()
            return
        }
        if item.status == .failed {
            v2State = .failed
            AutomixLog.shared.log("ABORT         transition not started: could not load the rendered file")
            clearPendingAutomix()
            return
        }
        guard item.status == .readyToPlay else {                  // still loading: the next tick tries again
            if r.fileStart - time < 0.15 { v2State = .failed; AutomixLog.shared.log("ABORT         the transition file was not ready in time"); clearPendingAutomix() }
            return
        }
        let wait = r.fileStart - rawTime
        guard wait >= 0.05 else {
            v2State = .failed
            AutomixLog.shared.log("ABORT         transition not started: the start moment was already gone")
            clearPendingAutomix()
            return
        }
        let start = CMTimeAdd(hostNow(), CMTime(seconds: wait, preferredTimescale: 1000))
        other.volume = 0
        other.setRate(1.0, time: .zero, atHostTime: start)
        AutomixLog.shared.log("TRANSITION START  \(current.map { AutomixLog.name($0) } ?? "?") -> \(AutomixLog.name(nxt)): blend begins at \(AutomixLog.clock(r.fileStart)) of the playing song")
        fileStartHost = start
        fileDeadline = Date().addingTimeInterval(wait + 2)
        fileInfo = r
        fileNext = nxt
        fileDuration = duration
        fileRunning = false; fileSwitched = false; fileOldCleared = false
        fileBackLoading = false; fileBackReady = false; fileBackStarted = false
        filePhase = true
        v2Result = nil
        v2State = .failed                                         // never start a second one for this pair
        phaseTimer?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.filePhaseTick() }
        RunLoop.main.add(t, forMode: .common)
        phaseTimer = t
    }

    /// Every 50 ms while a transition file is scheduled or playing.
    private func filePhaseTick() {
        guard filePhase, let r = fileInfo, let nxt = fileNext else { return }
        if !fileRunning {
            if CMTimeCompare(hostNow(), fileStartHost) < 0 { return }              // not started yet
            if other.rate == 0 {
                if Date() > fileDeadline { AutomixLog.shared.log("ABORT         the transition file never started playing"); abortFilePhase() }
                return
            }
            fileRunning = true
            active = 1 - active                                    // the file player is now "the" player
        }
        let fileP = player, oldP = other
        let ft = CMTimeGetSeconds(fileP.currentTime())
        guard ft.isFinite else { return }
        let t = max(0, ft)

        // 1) hand the sound from the song to the file (identical audio, short linear crossfade)
        let xf = 0.3
        if t < xf {
            let f = Float(min(1, max(0, t / xf)))
            fileP.volume = f; oldP.volume = 1 - f
        } else if !fileOldCleared {
            fileOldCleared = true
            fileP.volume = 1
            oldP.pause(); oldP.replaceCurrentItem(with: nil); oldP.volume = 0
        }

        // 2) at the cue, "now playing" becomes the incoming song
        if !fileSwitched && t >= r.cueTime {
            if let n = nextIndex(auto: true), n != index, queue[n].id == nxt.id {
                fileSwitched = true
                index = n
                if nxt.duration > 0 { fileDuration = nxt.duration }
                AutomixLog.shared.log("TRANSITION CUE    now playing \(AutomixLog.name(nxt)) (continues from \(AutomixLog.clock(r.songTime(atFile: t))))")
                OnlineStore.shared.remember(nxt, played: true)
                loadArt(for: nxt)
                post(.playerChanged); updateNowPlaying(force: true)
                prefetchAhead()
            } else {
                AutomixLog.shared.log("ABORT         at the cue: the queue changed, going back to plain playback")
                abortFilePhase()
                return
            }
        }

        // 3) get the plain incoming song ready on the other player, then hand over to it exactly at the splice point
        if fileSwitched && fileOldCleared && !fileBackLoading && t >= r.spliceTime - 2.5 {
            fileBackLoading = true
            oldP.replaceCurrentItem(with: AVPlayerItem(url: nxt.url))
            oldP.volume = 0
            let url = r.url
            oldP.seek(to: CMTime(seconds: r.spliceSong, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self = self, self.filePhase, self.fileInfo?.url == url else { return }
                    if ok { self.fileBackReady = true }
                    else { AutomixLog.shared.log("ABORT         could not load the next song for the hand-over"); self.abortFilePhase() }
                }
            }
        }
        if fileBackReady && !fileBackStarted {
            let until = r.spliceTime - t
            if until <= 0.3 {
                let wait = max(0.02, until)
                let start = CMTimeAdd(hostNow(), CMTime(seconds: wait, preferredTimescale: 1000))
                oldP.setRate(1.0, time: CMTime(seconds: r.spliceSong, preferredTimescale: 600), atHostTime: start)
                fileBackStarted = true
            }
        }
        if fileBackStarted && t >= r.spliceTime {
            let sx = 0.3
            let f = Float(min(1, max(0, (t - r.spliceTime) / sx)))
            oldP.volume = f; fileP.volume = 1 - f
            if f >= 1 { finishFilePhase(); return }
        }

        // safety: the file is about to end without a hand-over
        if t >= r.duration - 0.08 {
            AutomixLog.shared.log("ABORT         the transition file ended without a hand-over")
            abortFilePhase()
        }
    }

    /// The plain incoming song is now playing alone on the other player; drop the transition file.
    private func finishFilePhase() {
        let r = fileInfo
        let fileP = player
        phaseTimer?.invalidate(); phaseTimer = nil
        fileP.pause(); fileP.replaceCurrentItem(with: nil); fileP.volume = 1
        active = 1 - active                                        // the incoming song's player becomes the playing one
        player.volume = 1
        AutomixLog.shared.log("TRANSITION DONE   plain playback of \(current.map { AutomixLog.name($0) } ?? "?") continues at \(AutomixLog.clock(r?.spliceSong ?? 0))")
        clearFileState()
        isPlaying = true
        post(.playerChanged); updateNowPlaying(force: true)
    }

    /// Leaves the transition file immediately and carries on with the plain song at the same musical position.
    fileprivate func abortFilePhase() {
        guard filePhase else { return }
        let wasRunning = fileRunning
        let st = time
        let cur = current
        phaseTimer?.invalidate(); phaseTimer = nil
        if !wasRunning {                                           // never started: the old song is still playing alone
            other.pause(); other.replaceCurrentItem(with: nil); other.volume = 1
            player.volume = 1
            clearFileState()
            return
        }
        for p in players { p.pause(); p.replaceCurrentItem(with: nil); p.volume = 1 }
        clearFileState()
        guard let t = cur else { return }
        let p = player
        p.replaceCurrentItem(with: AVPlayerItem(url: t.url))
        p.seek(to: CMTime(seconds: st, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak p] _ in
            DispatchQueue.main.async {
                guard let self = self, let p = p, p === self.player, self.isPlaying else { return }
                p.play()
            }
        }
        isPlaying = true
        post(.playerChanged); updateNowPlaying(force: true)
    }

    private func clearFileState() {
        if let r = fileInfo { try? FileManager.default.removeItem(at: r.url) }
        filePhase = false; fileRunning = false; fileInfo = nil; fileNext = nil
        fileSwitched = false; fileOldCleared = false
        fileBackLoading = false; fileBackReady = false; fileBackStarted = false
        fileLoaded = false
    }

    /// A new song was started by the user (or the queue moved on): forget everything Automix had prepared.
    fileprivate func resetAutomix() {
        if filePhase {
            phaseTimer?.invalidate(); phaseTimer = nil
            for p in players { p.pause(); p.replaceCurrentItem(with: nil); p.volume = 1 }
            clearFileState()
        }
        clearPendingAutomix()
    }

    /// Drops a planned / rendered (not yet started) transition.
    fileprivate func clearPendingAutomix() {
        if fileLoaded, !filePhase { other.replaceCurrentItem(with: nil); other.volume = 1; fileLoaded = false }
        resetV2()
    }

    private func resetV2() {
        v2Gen += 1
        v2State = .idle
        v2Pair = nil
        v2Plan = nil
        if let r = v2Result { try? FileManager.default.removeItem(at: r.url) }
        v2Result = nil
        if fileLoaded, !filePhase { other.replaceCurrentItem(with: nil); other.volume = 1; fileLoaded = false }
    }
}
