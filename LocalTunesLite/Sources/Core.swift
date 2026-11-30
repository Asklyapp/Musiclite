import UIKit
import AVFoundation

// MARK: - Notifications (iOS 12 has no Combine: screens listen to these instead of @Published)

extension Notification.Name {
    static let libraryChanged = Notification.Name("lite.libraryChanged")      // playlists / local songs changed
    static let onlineChanged  = Notification.Name("lite.onlineChanged")       // saved online songs changed
    static let syncChanged    = Notification.Name("lite.syncChanged")         // sync status changed
    static let accountChanged = Notification.Name("lite.accountChanged")      // signed in / out / profile
    static let playerChanged  = Notification.Name("lite.playerChanged")       // song, play / pause, queue
    static let playerTick     = Notification.Name("lite.playerTick")          // time moved
    static let fileReady      = Notification.Name("lite.fileReady")           // a downloaded song is on disk
}

func onMain(_ f: @escaping () -> Void) {
    if Thread.isMainThread { f() } else { DispatchQueue.main.async(execute: f) }
}
func post(_ n: Notification.Name, _ info: [AnyHashable: Any]? = nil) {
    onMain { NotificationCenter.default.post(name: n, object: nil, userInfo: info) }
}

/// One lock for the playlists, the sync state and everything they share (see SyncEngine for why).
let dataLock = NSRecursiveLock()

// MARK: - Dictionary helpers (JSON)

extension Dictionary where Key == String, Value == Any {
    func int64(_ k: String) -> Int64? { (self[k] as? NSNumber)?.int64Value }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func double(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func string(_ k: String) -> String? { self[k] as? String }
    func bool(_ k: String) -> Bool? { (self[k] as? NSNumber)?.boolValue }
    func dict(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
    func array(_ k: String) -> [[String: Any]] { (self[k] as? [[String: Any]]) ?? [] }
}

// MARK: - Disk

/// Writes files off the main thread; several saves of one file in a short time become one write.
final class DiskWriter {
    static let shared = DiskWriter()
    private let queue = DispatchQueue(label: "disk.writer", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: (url: URL, make: () -> Data?)] = [:]

    func schedule(_ url: URL, delay: TimeInterval = 0.35, _ make: @escaping () -> Data?) {
        lock.lock()
        let first = pending[url.path] == nil
        pending[url.path] = (url, make)
        lock.unlock()
        if first { queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.run(url.path) } }
    }
    private func run(_ path: String) {
        lock.lock(); let job = pending.removeValue(forKey: path); lock.unlock()
        guard let j = job, let d = j.make() else { return }
        try? d.write(to: j.url, options: .atomic)
    }
    func flush() {
        queue.sync {
            lock.lock(); let keys = Array(pending.keys); lock.unlock()
            for k in keys { run(k) }
        }
    }
}

func appSupportDir() -> URL {
    let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

// MARK: - Images

extension UIImage {
    static func downsample(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else { return nil }
        let t: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                  kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceShouldCacheImmediately: true,
                                  kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, t as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Covers: memory cache + disk cache, loaded off the main thread. `completion` runs on the main thread.
enum Art {
    private static let mem: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 150; return c }()
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Art", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static func name(_ url: URL) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in url.absoluteString.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16) + ".jpg"
    }
    static func cached(_ url: URL, _ px: CGFloat) -> UIImage? { mem.object(forKey: "\(url.absoluteString)#\(Int(px))" as NSString) }

    static func load(_ url: URL?, maxPixel: CGFloat = 300, completion: @escaping (UIImage?) -> Void) {
        guard let url = url else { completion(nil); return }
        let key = "\(url.absoluteString)#\(Int(maxPixel))" as NSString
        if let c = mem.object(forKey: key) { completion(c); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let file = dir.appendingPathComponent(name(url))
            var img: UIImage?
            if let d = try? Data(contentsOf: file) { img = UIImage.downsample(d, maxPixel: maxPixel) }
            if img == nil {
                let sem = DispatchSemaphore(value: 0)
                var got: Data?
                var req = URLRequest(url: url); req.timeoutInterval = 15
                URLSession.shared.dataTask(with: req) { d, r, _ in
                    if let h = r as? HTTPURLResponse, (200...299).contains(h.statusCode) { got = d }
                    sem.signal()
                }.resume()
                sem.wait()
                if let d = got, let i = UIImage.downsample(d, maxPixel: maxPixel) { img = i; try? d.write(to: file, options: .atomic) }
            }
            if let i = img { mem.setObject(i, forKey: key) }
            DispatchQueue.main.async { completion(img) }
        }
    }
}

// MARK: - Icons (iOS 12 has no SF Symbols: icons are drawn)

enum Icon {
    case play, pause, next, prev, shuffle, repeatAll, repeatOne, heart, heartFill, more, plus, down, list, check, note

    func image(_ size: CGFloat = 24, color: UIColor = .black) -> UIImage {
        let r = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = r.image { ctx in
            let c = ctx.cgContext
            color.setFill(); color.setStroke()
            let s = size
            func tri(_ x: CGFloat, _ w: CGFloat) {
                let p = UIBezierPath(); p.move(to: CGPoint(x: x, y: s * 0.18)); p.addLine(to: CGPoint(x: x + w, y: s / 2))
                p.addLine(to: CGPoint(x: x, y: s * 0.82)); p.close(); p.fill()
            }
            switch self {
            case .play: tri(s * 0.25, s * 0.55)
            case .pause:
                UIBezierPath(roundedRect: CGRect(x: s * 0.22, y: s * 0.16, width: s * 0.19, height: s * 0.68), cornerRadius: 2).fill()
                UIBezierPath(roundedRect: CGRect(x: s * 0.59, y: s * 0.16, width: s * 0.19, height: s * 0.68), cornerRadius: 2).fill()
            case .next:
                tri(s * 0.12, s * 0.45); tri(s * 0.45, s * 0.4)
                UIBezierPath(rect: CGRect(x: s * 0.8, y: s * 0.18, width: s * 0.1, height: s * 0.64)).fill()
            case .prev:
                c.translateBy(x: s, y: 0); c.scaleBy(x: -1, y: 1)
                tri(s * 0.12, s * 0.45); tri(s * 0.45, s * 0.4)
                UIBezierPath(rect: CGRect(x: s * 0.8, y: s * 0.18, width: s * 0.1, height: s * 0.64)).fill()
            case .shuffle:
                let p = UIBezierPath(); p.lineWidth = s * 0.08; p.lineCapStyle = .round
                p.move(to: CGPoint(x: s * 0.12, y: s * 0.3)); p.addCurve(to: CGPoint(x: s * 0.7, y: s * 0.7), controlPoint1: CGPoint(x: s * 0.4, y: s * 0.3), controlPoint2: CGPoint(x: s * 0.45, y: s * 0.7))
                p.move(to: CGPoint(x: s * 0.12, y: s * 0.7)); p.addCurve(to: CGPoint(x: s * 0.7, y: s * 0.3), controlPoint1: CGPoint(x: s * 0.4, y: s * 0.7), controlPoint2: CGPoint(x: s * 0.45, y: s * 0.3))
                p.stroke()
                for y in [s * 0.3, s * 0.7] {
                    let a = UIBezierPath(); a.move(to: CGPoint(x: s * 0.68, y: y - s * 0.12)); a.addLine(to: CGPoint(x: s * 0.9, y: y)); a.addLine(to: CGPoint(x: s * 0.68, y: y + s * 0.12)); a.close(); a.fill()
                }
            case .repeatAll, .repeatOne:
                let p = UIBezierPath(roundedRect: CGRect(x: s * 0.12, y: s * 0.28, width: s * 0.76, height: s * 0.44), cornerRadius: s * 0.18)
                p.lineWidth = s * 0.08; p.stroke()
                let a = UIBezierPath(); a.move(to: CGPoint(x: s * 0.5, y: s * 0.14)); a.addLine(to: CGPoint(x: s * 0.66, y: s * 0.28)); a.addLine(to: CGPoint(x: s * 0.5, y: s * 0.42)); a.close(); a.fill()
                if case .repeatOne = self {
                    let t = NSAttributedString(string: "1", attributes: [.font: UIFont.boldSystemFont(ofSize: s * 0.34), .foregroundColor: color])
                    t.draw(at: CGPoint(x: s * 0.44, y: s * 0.38))
                }
            case .heart, .heartFill:
                let p = UIBezierPath()
                p.move(to: CGPoint(x: s * 0.5, y: s * 0.86))
                p.addCurve(to: CGPoint(x: s * 0.1, y: s * 0.34), controlPoint1: CGPoint(x: s * 0.2, y: s * 0.65), controlPoint2: CGPoint(x: s * 0.1, y: s * 0.5))
                p.addArc(withCenter: CGPoint(x: s * 0.3, y: s * 0.32), radius: s * 0.2, startAngle: .pi, endAngle: 0, clockwise: true)
                p.addArc(withCenter: CGPoint(x: s * 0.7, y: s * 0.32), radius: s * 0.2, startAngle: .pi, endAngle: 0, clockwise: true)
                p.addCurve(to: CGPoint(x: s * 0.5, y: s * 0.86), controlPoint1: CGPoint(x: s * 0.9, y: s * 0.5), controlPoint2: CGPoint(x: s * 0.8, y: s * 0.65))
                p.close()
                if case .heartFill = self { p.fill() } else { p.lineWidth = s * 0.07; p.stroke() }
            case .more:
                for i in 0..<3 { UIBezierPath(ovalIn: CGRect(x: s * 0.1 + CGFloat(i) * s * 0.3, y: s * 0.43, width: s * 0.14, height: s * 0.14)).fill() }
            case .plus:
                UIBezierPath(rect: CGRect(x: s * 0.45, y: s * 0.18, width: s * 0.1, height: s * 0.64)).fill()
                UIBezierPath(rect: CGRect(x: s * 0.18, y: s * 0.45, width: s * 0.64, height: s * 0.1)).fill()
            case .down:
                let p = UIBezierPath(); p.lineWidth = s * 0.1; p.lineCapStyle = .round; p.lineJoinStyle = .round
                p.move(to: CGPoint(x: s * 0.2, y: s * 0.38)); p.addLine(to: CGPoint(x: s * 0.5, y: s * 0.66)); p.addLine(to: CGPoint(x: s * 0.8, y: s * 0.38)); p.stroke()
            case .list:
                for i in 0..<3 {
                    UIBezierPath(roundedRect: CGRect(x: s * 0.15, y: s * (0.24 + 0.22 * CGFloat(i)), width: s * 0.7, height: s * 0.09), cornerRadius: 2).fill()
                }
            case .check:
                let p = UIBezierPath(); p.lineWidth = s * 0.1; p.lineCapStyle = .round; p.lineJoinStyle = .round
                p.move(to: CGPoint(x: s * 0.2, y: s * 0.52)); p.addLine(to: CGPoint(x: s * 0.42, y: s * 0.74)); p.addLine(to: CGPoint(x: s * 0.8, y: s * 0.28)); p.stroke()
            case .note:
                UIBezierPath(ovalIn: CGRect(x: s * 0.2, y: s * 0.6, width: s * 0.28, height: s * 0.22)).fill()
                UIBezierPath(rect: CGRect(x: s * 0.42, y: s * 0.18, width: s * 0.07, height: s * 0.55)).fill()
                UIBezierPath(rect: CGRect(x: s * 0.42, y: s * 0.18, width: s * 0.3, height: s * 0.1)).fill()
            }
        }
        return img.withRenderingMode(.alwaysOriginal)
    }
}

enum Theme {
    static let accent = UIColor(red: 1.0, green: 0.176, blue: 0.333, alpha: 1)     // pink-red
    static let secondary = UIColor(white: 0.45, alpha: 1)
    static let placeholder = UIColor(white: 0.92, alpha: 1)
    static let groupedBackground = UIColor(white: 0.965, alpha: 1)
    static let accentSoft = UIColor(red: 1.0, green: 0.176, blue: 0.333, alpha: 0.10)
}

extension UIViewController {
    func showAlert(_ title: String, _ message: String? = nil) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        present(a, animated: true)
    }
}
