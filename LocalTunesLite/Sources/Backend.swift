import UIKit
import Security

// MARK: - Backend constants (same server as the main app)

enum Backend {
    static let baseURL = "https://bzlbyagjpblzgeiixyud.supabase.co"
    static let anonKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImJ6bGJ5YWdqcGJsemdlaWl4eXVkIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzMzMDEwMTYsImV4cCI6MjA4ODg3NzAxNn0.HJp0_O2jf286nFwaQwecn0M1OIuNu9TDz_S3RBwXDZM"
}

enum BackendError: LocalizedError {
    case offline
    case notSignedIn
    case message(String)
    case server(status: Int, code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .offline: return "You\u{2019}re offline. Try again when you\u{2019}re connected."
        case .notSignedIn: return "Please sign in again."
        case .message(let m): return m
        case .server(_, _, let m): return m
        }
    }
    var isPermanent: Bool {
        if case .server(let status, let code, _) = self {
            return (400...499).contains(status) && (code.hasPrefix("22") || code.hasPrefix("23"))
        }
        return false
    }
}

/// Blocking HTTP (callers run on a background thread; there is no async/await on iOS 12).
enum HTTP {
    static func send(_ req: URLRequest) throws -> (Data, Int) {
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        var resp: URLResponse?
        var err: Error?
        URLSession.shared.dataTask(with: req) { d, r, e in out = d; resp = r; err = e; sem.signal() }.resume()
        sem.wait()
        if let e = err {
            if (e as? URLError)?.code == .cancelled { throw e }
            throw BackendError.offline
        }
        return (out ?? Data(), (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

// MARK: - Secret storage (Keychain, with a fallback for sideloaded builds where the Keychain refuses)

enum SecretStore {
    private static let service = "fm.b747.account"
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    static func save(_ data: Data, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
            UserDefaults.standard.removeObject(forKey: "secret." + account)
        } else {
            UserDefaults.standard.set(data, forKey: "secret." + account)
        }
    }
    static func load(account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data { return d }
        return UserDefaults.standard.data(forKey: "secret." + account)
    }
    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "secret." + account)
    }
}

// MARK: - Account

struct AccountSession: Codable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var userID: String
    var email: String
}

enum SignUpResult { case signedIn, confirmEmail }

/// Sign in with your BlackBerry ID. Every function that talks to the server BLOCKS: call it from `bg { }` (see `Account.run`).
final class AccountStore {
    static let shared = AccountStore()

    private let lock = NSLock()            // protects the fields below (never held while waiting for the network)
    private let refreshLock = NSLock()     // one token refresh at a time
    private var _session: AccountSession?
    private var _displayName: String
    private var _lyricsWriter: Bool

    var session: AccountSession? { lock.lock(); defer { lock.unlock() }; return _session }
    var displayName: String { lock.lock(); defer { lock.unlock() }; return _displayName }
    var isSignedIn: Bool { session != nil }
    var email: String { session?.email ?? "" }
    var userID: String? { session?.userID }

    private init() {
        let d = UserDefaults.standard
        _displayName = d.string(forKey: "acct.name") ?? ""
        _lyricsWriter = d.bool(forKey: "acct.lyricsWriter")
        if let data = SecretStore.load(account: "session"), let s = try? JSONDecoder().decode(AccountSession.self, from: data) {
            _session = s
        } else {
            _lyricsWriter = false
        }
    }

    /// Runs `work` on a background thread and gives its result back on the main thread.
    static func run<T>(_ work: @escaping () throws -> T, done: @escaping (Result<T, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r: Result<T, Error>
            do { r = .success(try work()) } catch { r = .failure(error) }
            DispatchQueue.main.async { done(r) }
        }
    }

    // MARK: HTTP

    private func http(_ path: String, method: String = "POST", body: Any? = nil, token: String? = nil) throws -> (Data, Int) {
        guard let url = URL(string: Backend.baseURL + path) else { throw BackendError.message("Bad address.") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Backend.anonKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer " + (token ?? Backend.anonKey), forHTTPHeaderField: "Authorization")
        if let b = body { req.httpBody = try JSONSerialization.data(withJSONObject: b) }
        return try HTTP.send(req)
    }

    private static func object(_ d: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: d, options: [.allowFragments])) as? [String: Any]
    }
    private static func errorText(_ d: Data) -> String {
        if let o = object(d) {
            for k in ["msg", "error_description", "message", "error"] {
                if let s = o[k] as? String, !s.isEmpty { return friendly(s) }
            }
        }
        return "Something went wrong. Please try again."
    }
    private static func friendly(_ s: String) -> String {
        let l = s.lowercased()
        if l.contains("invalid login") { return "Incorrect email or password." }
        if l.contains("already registered") || l.contains("already been registered") { return "An account with this email already exists." }
        if l.contains("email not confirmed") { return "Please confirm your email first. Check your inbox." }
        if l.contains("password") && l.contains("at least") { return "Your password is too short." }
        if l.contains("rate limit") || l.contains("too many") { return "Too many attempts. Please wait a moment." }
        if l.contains("at least 13") || l.contains("database error saving new user") { return "You must be at least 13 years old to create an account." }
        return s
    }

    private func parseSession(_ o: [String: Any]) -> AccountSession? {
        guard let at = o["access_token"] as? String, let rt = o["refresh_token"] as? String,
              let user = o["user"] as? [String: Any], let id = user["id"] as? String else { return nil }
        let exp: Date
        if let e = (o["expires_at"] as? NSNumber)?.doubleValue { exp = Date(timeIntervalSince1970: e) }
        else if let i = (o["expires_in"] as? NSNumber)?.doubleValue { exp = Date().addingTimeInterval(i) }
        else { exp = Date().addingTimeInterval(3000) }
        return AccountSession(accessToken: at, refreshToken: rt, expiresAt: exp, userID: id, email: (user["email"] as? String) ?? "")
    }

    // MARK: Sign up / in / out

    func signUp(email: String, password: String, name: String, birthDate: Date) throws -> SignUpResult {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let body: [String: Any] = ["email": email, "password": password,
                                   "data": ["display_name": name, "birth_date": f.string(from: birthDate)]]
        let (d, code) = try http("/auth/v1/signup", body: body)
        guard (200...299).contains(code), let o = Self.object(d) else { throw BackendError.message(Self.errorText(d)) }
        if let s = parseSession(o) { adopt(s); return .signedIn }
        return .confirmEmail
    }

    func signIn(email: String, password: String) throws {
        let (d, code) = try http("/auth/v1/token?grant_type=password", body: ["email": email, "password": password])
        guard code == 200, let o = Self.object(d), let s = parseSession(o) else { throw BackendError.message(Self.errorText(d)) }
        adopt(s)
    }

    func signOut() {
        if let s = session { _ = try? http("/auth/v1/logout", token: s.accessToken) }
        clearSession()
    }

    func changePassword(_ new: String) throws {
        let token = try validToken()
        let (d, code) = try http("/auth/v1/user", method: "PUT", body: ["password": new], token: token)
        guard (200...299).contains(code) else { throw BackendError.message(Self.errorText(d)) }
    }

    func deleteAccount() throws {
        let r = try rpc("delete_my_account")
        guard r.bool("ok") == true else { throw BackendError.message("Couldn\u{2019}t delete the account. Please try again.") }
        clearSession()
    }

    private func adopt(_ s: AccountSession) {
        setSession(s)
        refreshProfile()
        SyncEngine.shared.accountDidChange()
        post(.accountChanged)
    }

    private func setSession(_ s: AccountSession) {
        lock.lock(); _session = s; lock.unlock()
        if let d = try? JSONEncoder().encode(s) { SecretStore.save(d, account: "session") }
    }

    private func clearSession() {
        lock.lock(); _session = nil; _displayName = ""; _lyricsWriter = false; lock.unlock()
        SecretStore.delete(account: "session")
        let d = UserDefaults.standard
        d.removeObject(forKey: "acct.name")
        d.set(false, forKey: "acct.lyricsWriter")
        SyncEngine.shared.accountDidChange()
        post(.accountChanged)
    }

    // MARK: Tokens

    func validToken() throws -> String {
        guard let s = session else { throw BackendError.notSignedIn }
        if s.expiresAt.timeIntervalSinceNow < 60 { try refresh(stale: s.accessToken) }
        guard let n = session else { throw BackendError.notSignedIn }
        return n.accessToken
    }

    /// `stale` = the token that needed replacing: if another thread already replaced it, nothing more to do.
    private func refresh(stale: String) throws {
        refreshLock.lock(); defer { refreshLock.unlock() }
        guard let s = session else { throw BackendError.notSignedIn }
        if s.accessToken != stale { return }
        let (d, code) = try http("/auth/v1/token?grant_type=refresh_token", body: ["refresh_token": s.refreshToken])
        if code == 200, let o = Self.object(d), let n = parseSession(o) {
            setSession(n)
        } else if code == 400 || code == 401 || code == 403 {
            clearSession()
            throw BackendError.notSignedIn
        } else {
            throw BackendError.message(Self.errorText(d))
        }
    }

    // MARK: RPC

    func rpc(_ fn: String, _ body: [String: Any] = [:]) throws -> [String: Any] {
        var token = try validToken()
        var (d, code) = try http("/rest/v1/rpc/\(fn)", body: body, token: token)
        if code == 401 {
            try refresh(stale: token)
            token = try validToken()
            (d, code) = try http("/rest/v1/rpc/\(fn)", body: body, token: token)
            if code == 401 { throw BackendError.notSignedIn }
        }
        guard (200...299).contains(code) else {
            let o = Self.object(d)
            throw BackendError.server(status: code, code: (o?["code"] as? String) ?? "",
                                      message: (o?["message"] as? String) ?? "Server error (\(code)).")
        }
        return Self.object(d) ?? [:]
    }

    // MARK: Profile

    func refreshProfile() {
        guard isSignedIn, let o = try? rpc("get_my_profile") else { return }
        applyProfile(o)
    }
    private func applyProfile(_ o: [String: Any]) {
        guard o.bool("ok") == true else { return }
        lock.lock()
        if let n = o.string("display_name") { _displayName = n }
        _lyricsWriter = o.bool("lyrics_writer") ?? false
        let name = _displayName, lw = _lyricsWriter
        lock.unlock()
        let d = UserDefaults.standard
        d.set(name, forKey: "acct.name")
        d.set(lw, forKey: "acct.lyricsWriter")
        post(.accountChanged)
    }
    func updateName(_ name: String) throws {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw BackendError.message("Please enter a name.") }
        let o = try rpc("update_my_profile", ["p_name": n])
        guard o.bool("ok") == true else { throw BackendError.message("Couldn\u{2019}t save your name. Please try again.") }
        applyProfile(o)
    }
}
