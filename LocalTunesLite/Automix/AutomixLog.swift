import Foundation

/// Plain-text log of everything Automix plans and does (Documents/automix-log.txt).
final class AutomixLog {
    static let shared = AutomixLog()

    let url: URL
    private let queue = DispatchQueue(label: "automix.log", qos: .utility)
    private let maxBytes = 400_000
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        url = d.appendingPathComponent("automix-log.txt")
        write("==== app started (Lite: Automix C++ planner + Rubber Band) ====")
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "?:??" }
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    static func name(_ t: Track) -> String { "\"\(t.title)\" - \(t.artist)" }

    func log(_ message: String) { write(message) }

    func clear() {
        queue.async { [url] in try? Data().write(to: url) }
        write("---- log cleared ----")
    }

    private func write(_ message: String) {
        let line = stamp.string(from: Date()) + "  " + message + "\n"
        queue.async { [url, maxBytes] in
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            if let attr = try? fm.attributesOfItem(atPath: url.path), let size = attr[.size] as? Int, size > maxBytes,
               let data = try? Data(contentsOf: url) {
                try? data.suffix(maxBytes / 2).write(to: url)
            }
            guard let h = FileHandle(forWritingAtPath: url.path) else { return }
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            h.closeFile()
        }
    }
}
