import Foundation

struct OnlineError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// One dedicated thread with a big stack runs every Python call, one at a time (CPython + yt-dlp recurse deeply).
/// Songs the user chose jump the queue; background downloads wait, and stop when a chosen song needs the thread.
private final class PyWorker {
    private struct Job { let urgent: Bool; let key: String?; let run: () -> Void }
    private let cond = NSCondition()
    private var jobs: [Job] = []
    private var urgentCount = 0
    static let urgentFlag = NSTemporaryDirectory() + "py_urgent_flag"

    init() {
        try? FileManager.default.removeItem(atPath: Self.urgentFlag)
        let t = Thread { [self] in loop() }
        t.stackSize = 16 << 20
        t.qualityOfService = .userInitiated
        t.name = "python"
        t.start()
    }
    func run(urgent: Bool = false, key: String? = nil, _ job: @escaping () -> Void) {
        cond.lock()
        if urgent {
            let at = jobs.firstIndex(where: { !$0.urgent }) ?? jobs.count
            jobs.insert(Job(urgent: true, key: key, run: job), at: at)
            urgentCount += 1
            FileManager.default.createFile(atPath: Self.urgentFlag, contents: nil)
        } else {
            jobs.append(Job(urgent: false, key: key, run: job))
        }
        cond.signal(); cond.unlock()
    }
    func promote(key: String) {
        cond.lock(); defer { cond.unlock() }
        guard let i = jobs.firstIndex(where: { $0.key == key && !$0.urgent }) else { return }
        let j = jobs.remove(at: i)
        let at = jobs.firstIndex(where: { !$0.urgent }) ?? jobs.count
        jobs.insert(Job(urgent: true, key: key, run: j.run), at: at)
        urgentCount += 1
    }
    private func loop() {
        while true {
            cond.lock()
            while jobs.isEmpty { cond.wait() }
            let j = jobs.removeFirst()
            if j.urgent {
                urgentCount = max(0, urgentCount - 1)
                if urgentCount == 0 { try? FileManager.default.removeItem(atPath: Self.urgentFlag) }
            }
            cond.unlock()
            j.run()
        }
    }
}

/// Finds a song on YouTube and downloads its audio with yt-dlp inside the embedded Python (see PythonApp/resolver.py).
final class PythonResolver {
    static let shared = PythonResolver()
    private let worker = PyWorker()

    static let cacheDir: String = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("yt-dlp", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.path
    }()

    /// Loads yt-dlp in the background so the first song does not wait for it.
    func warmUp() {
        let args: [String: Any] = ["cache_dir": Self.cacheDir, "prime": true, "cookies": ""]
        let json = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        worker.run { _ = PyBridgeCall("warmup", json) }
    }
    func promote(key: String) { worker.promote(key: key) }

    private var abortFiles: [String: String] = [:]
    private let abortLock = NSLock()

    /// The user skipped this song: its search / download inside Python stops at the next step.
    func abort(key: String) {
        abortLock.lock(); defer { abortLock.unlock() }
        if let p = abortFiles[key] { FileManager.default.createFile(atPath: p, contents: nil) }
    }

    /// Finds the song and downloads its audio to `dest`. `done` runs on the main thread with the YouTube video id.
    func fetch(artist: String, title: String, album: String, duration: Double, videoID: String?, dest: URL,
               urgent: Bool, key: String, done: @escaping (Result<String, Error>) -> Void) {
        let abortPath = NSTemporaryDirectory() + "py_abort_" + UUID().uuidString
        abortLock.lock(); abortFiles[key] = abortPath; abortLock.unlock()
        let args: [String: Any] = ["artist": artist, "title": title, "album": album, "duration": duration,
                                   "video_id": videoID ?? "", "dest": dest.path,
                                   "low": !urgent, "abort_flag": PyWorker.urgentFlag, "abort_file": abortPath,
                                   "cookies": "", "cache_dir": Self.cacheDir]
        let json = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        worker.run(urgent: urgent, key: key) { [weak self] in
            let out = PyBridgeCall("fetch", json)
            if let s = self {
                s.abortLock.lock(); if s.abortFiles[key] == abortPath { s.abortFiles[key] = nil }; s.abortLock.unlock()
            }
            try? FileManager.default.removeItem(atPath: abortPath)
            let r: Result<String, Error>
            if let d = out.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                if o["ok"] as? Bool == true { r = .success(o["video_id"] as? String ?? "") }
                else { r = .failure(OnlineError(o["error"] as? String ?? "Python failed")) }
            } else {
                r = .failure(OnlineError("Python gave an unreadable answer"))
            }
            DispatchQueue.main.async { done(r) }
        }
    }
}
