import UIKit

/// A simple stack of fields + buttons on a scroll view (used by the account screens).
class FormViewController: UIViewController {
    let scroll = UIScrollView()
    let stack = UIStackView()
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.97, alpha: 1)
        stack.axis = .vertical; stack.spacing = 12
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        view.addSubview(scroll); scroll.addSubview(stack)
        let w = stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -40); w.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 20), stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -40),
            stack.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), w,
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 460)
        ])
    }
    func field(_ placeholder: String, secure: Bool = false, keyboard: UIKeyboardType = .default) -> UITextField {
        let f = UITextField()
        f.placeholder = placeholder; f.isSecureTextEntry = secure; f.keyboardType = keyboard
        f.autocapitalizationType = .none; f.autocorrectionType = .no
        f.borderStyle = .roundedRect; f.backgroundColor = .white
        f.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return f
    }
    func button(_ title: String, primary: Bool = true, destructive: Bool = false, action: Selector) -> UIButton {
        let b = UIButton(type: .custom)
        b.setTitle(title, for: .normal)
        b.titleLabel?.font = .boldSystemFont(ofSize: 17)
        b.layer.cornerRadius = 10
        b.heightAnchor.constraint(equalToConstant: 48).isActive = true
        if primary { b.backgroundColor = Theme.accent; b.setTitleColor(.white, for: .normal) }
        else { b.backgroundColor = .white; b.setTitleColor(destructive ? .red : Theme.accent, for: .normal) }
        b.addTarget(self, action: action, for: .touchUpInside)
        return b
    }
    func note(_ text: String) -> UILabel {
        let l = UILabel(); l.text = text; l.numberOfLines = 0; l.font = .systemFont(ofSize: 14); l.textColor = Theme.secondary
        return l
    }
    /// Runs blocking work in the background, shows a spinner on the button meanwhile.
    func perform<T>(_ b: UIButton?, _ work: @escaping () throws -> T, done: @escaping (T) -> Void) {
        view.endEditing(true)
        b?.isEnabled = false; b?.alpha = 0.5
        AccountStore.run(work) { [weak self] r in
            b?.isEnabled = true; b?.alpha = 1
            switch r {
            case .success(let v): done(v)
            case .failure(let e): self?.showAlert("Something went wrong", e.localizedDescription)
            }
        }
    }
}

// MARK: - Settings

final class SettingsViewController: UITableViewController {
    private var obs: [NSObjectProtocol] = []
    private let xfadeLabel = UILabel()
    private let xfadeSlider = UISlider()
    private let modeControl = UISegmentedControl(items: ["Off", "Crossfade", "Automix"])

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Settings"
        let nc = NotificationCenter.default
        for n in [Notification.Name.accountChanged, .syncChanged] {
            obs.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.tableView.reloadData() })
        }
        xfadeSlider.minimumValue = 0; xfadeSlider.maximumValue = 12
        xfadeSlider.addTarget(self, action: #selector(xfadeChanged), for: .valueChanged)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
    }
    deinit { obs.forEach { NotificationCenter.default.removeObserver($0) } }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }

    private static let modes = ["off", "crossfade", "automix"]
    @objc private func modeChanged() {
        LitePlayer.shared.mixMode = Self.modes[max(0, min(2, modeControl.selectedSegmentIndex))]
        tableView.reloadSections(IndexSet(integer: 1), with: .none)
    }

    @objc private func xfadeChanged() {
        let v = (Double(xfadeSlider.value)).rounded()
        LitePlayer.shared.crossfade = v
        xfadeLabel.text = LitePlayer.shared.mixMode == "automix" ? "Fallback crossfade: \(Int(v)) seconds" : (v == 0 ? "Crossfade: off" : "Crossfade: \(Int(v)) seconds")
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { ["BlackBerry ID", "Playback", "Storage"][section] }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "Automix plans a beat-matched transition for each pair of songs while the current one plays. It analyses songs in the background, so it can take a minute on an older iPad; if a transition is not ready in time, a plain crossfade is used. The log is in Files > BB Music Lite > automix-log.txt." : nil
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 0 ? 2 : (section == 1 ? 2 : 2) }

    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let c = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        c.accessoryType = .disclosureIndicator
        switch (ip.section, ip.row) {
        case (0, 0):
            let a = AccountStore.shared
            c.textLabel?.text = a.isSignedIn ? (a.displayName.isEmpty ? "Account" : a.displayName) : "Sign In"
            c.detailTextLabel?.text = a.isSignedIn ? a.email : "Sign in with your BlackBerry ID to sync playlists"
        case (0, 1):
            let st = SyncEngine.shared.status()
            c.textLabel?.text = "Sync Playlists"
            c.detailTextLabel?.text = !AccountStore.shared.isSignedIn ? "Sign in first" : (SyncEngine.shared.wantsSync ? (st.busy ? "Syncing\u{2026}" : "On") : "Off")
        case (1, 0):
            c.selectionStyle = .none; c.accessoryType = .none
            modeControl.selectedSegmentIndex = Self.modes.firstIndex(of: LitePlayer.shared.mixMode) ?? 1
            modeControl.removeFromSuperview(); modeControl.translatesAutoresizingMaskIntoConstraints = false
            c.contentView.addSubview(modeControl)
            NSLayoutConstraint.activate([
                modeControl.topAnchor.constraint(equalTo: c.contentView.topAnchor, constant: 10),
                modeControl.bottomAnchor.constraint(equalTo: c.contentView.bottomAnchor, constant: -10),
                modeControl.leadingAnchor.constraint(equalTo: c.contentView.layoutMarginsGuide.leadingAnchor),
                modeControl.trailingAnchor.constraint(equalTo: c.contentView.layoutMarginsGuide.trailingAnchor)
            ])
        case (1, _):
            c.selectionStyle = .none; c.accessoryType = .none
            let v = LitePlayer.shared.crossfade
            xfadeSlider.value = Float(v)
            xfadeLabel.text = LitePlayer.shared.mixMode == "automix" ? "Fallback crossfade: \(Int(v)) seconds" : (v == 0 ? "Crossfade: off" : "Crossfade: \(Int(v)) seconds")
            xfadeLabel.font = .systemFont(ofSize: 16)
            for sub in [xfadeLabel, xfadeSlider] as [UIView] { sub.removeFromSuperview(); sub.translatesAutoresizingMaskIntoConstraints = false; c.contentView.addSubview(sub) }
            NSLayoutConstraint.activate([
                xfadeLabel.topAnchor.constraint(equalTo: c.contentView.topAnchor, constant: 10),
                xfadeLabel.leadingAnchor.constraint(equalTo: c.contentView.layoutMarginsGuide.leadingAnchor),
                xfadeSlider.topAnchor.constraint(equalTo: xfadeLabel.bottomAnchor, constant: 8),
                xfadeSlider.leadingAnchor.constraint(equalTo: c.contentView.layoutMarginsGuide.leadingAnchor),
                xfadeSlider.trailingAnchor.constraint(equalTo: c.contentView.layoutMarginsGuide.trailingAnchor),
                xfadeSlider.bottomAnchor.constraint(equalTo: c.contentView.bottomAnchor, constant: -10)
            ])
        case (2, 0):
            c.textLabel?.text = "Downloaded Songs"
            c.detailTextLabel?.text = ByteCountFormatter.string(fromByteCount: Int64(OnlineStore.cacheBytes), countStyle: .file)
            c.accessoryType = .none
        default:
            c.textLabel?.text = "Clear Downloaded Songs"; c.textLabel?.textColor = .red; c.accessoryType = .none
        }
        return c
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        switch (ip.section, ip.row) {
        case (0, 0): navigationController?.pushViewController(AccountViewController(), animated: true)
        case (0, 1): navigationController?.pushViewController(SyncViewController(), animated: true)
        case (2, 1):
            let a = UIAlertController(title: "Clear all downloaded songs?", message: "Songs you downloaded on purpose will be removed too.", preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            a.addAction(UIAlertAction(title: "Clear", style: .destructive) { _ in OnlineStore.shared.clearCache(); tableView.reloadData() })
            present(a, animated: true)
        default: break
        }
    }
}

// MARK: - Account

final class AccountViewController: FormViewController {
    private var obs: NSObjectProtocol?
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "BlackBerry ID"
        obs = NotificationCenter.default.addObserver(forName: .accountChanged, object: nil, queue: .main) { [weak self] _ in self?.build() }
        build()
    }
    deinit { if let o = obs { NotificationCenter.default.removeObserver(o) } }

    private func build() {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        let a = AccountStore.shared
        if a.isSignedIn {
            let name = UILabel(); name.font = .boldSystemFont(ofSize: 24); name.text = a.displayName.isEmpty ? "Signed in" : a.displayName
            let mail = note(a.email)
            stack.addArrangedSubview(name); stack.addArrangedSubview(mail)
            stack.addArrangedSubview(button("Change Display Name", primary: false, action: #selector(rename)))
            stack.addArrangedSubview(button("Change Password", primary: false, action: #selector(changePassword)))
            stack.addArrangedSubview(button("Sign Out", primary: false, action: #selector(signOut)))
            stack.addArrangedSubview(button("Delete Account", primary: false, destructive: true, action: #selector(deleteAccount)))
        } else {
            stack.addArrangedSubview(note("Sign in with your BlackBerry ID to keep your playlists in sync with your other devices."))
            stack.addArrangedSubview(button("Sign In", action: #selector(signIn)))
            stack.addArrangedSubview(button("Create Account", primary: false, action: #selector(create)))
        }
    }
    @objc private func signIn() { navigationController?.pushViewController(SignInViewController(), animated: true) }
    @objc private func create() { navigationController?.pushViewController(CreateAccountViewController(), animated: true) }
    @objc private func rename() {
        SongActions.promptName(title: "Display Name", initial: AccountStore.shared.displayName, from: self) { [weak self] name in
            self?.perform(nil, { try AccountStore.shared.updateName(name) }) { _ in }
        }
    }
    @objc private func changePassword() { navigationController?.pushViewController(ChangePasswordViewController(), animated: true) }
    @objc private func signOut() {
        perform(nil, { AccountStore.shared.signOut() }) { [weak self] _ in self?.navigationController?.popViewController(animated: true) }
    }
    @objc private func deleteAccount() {
        let a = UIAlertController(title: "Delete your account?", message: "Your account and its synced playlists are deleted from the server. This cannot be undone.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        a.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.perform(nil, { try AccountStore.shared.deleteAccount() }) { _ in }
        })
        present(a, animated: true)
    }
}

final class SignInViewController: FormViewController {
    private let email = UITextField(), password = UITextField()
    private var go: UIButton!
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Sign In"
        let e = field("Email", keyboard: .emailAddress), p = field("Password", secure: true)
        e.textContentType = .username; p.textContentType = .password
        go = button("Sign In", action: #selector(submit))
        for v in [e, p, go!] as [UIView] { stack.addArrangedSubview(v) }
        emailField = e; passField = p
    }
    private var emailField: UITextField!, passField: UITextField!
    @objc private func submit() {
        let e = (emailField.text ?? "").trimmingCharacters(in: .whitespaces), p = passField.text ?? ""
        guard !e.isEmpty, !p.isEmpty else { showAlert("Enter your email and password."); return }
        perform(go, { try AccountStore.shared.signIn(email: e, password: p) }) { [weak self] _ in
            self?.navigationController?.popToRootViewController(animated: true)
        }
    }
}

final class CreateAccountViewController: FormViewController {
    private var nameF: UITextField!, emailF: UITextField!, passF: UITextField!
    private let birth = UIDatePicker()
    private var go: UIButton!
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Create Account"
        nameF = field("Display name"); nameF.autocapitalizationType = .words
        emailF = field("Email", keyboard: .emailAddress)
        passF = field("Password (at least 8 characters)", secure: true)
        birth.datePickerMode = .date
        birth.maximumDate = Date()
        birth.date = Calendar.current.date(byAdding: .year, value: -20, to: Date()) ?? Date()
        let bl = note("Date of birth (you must be at least 13)")
        go = button("Create Account", action: #selector(submit))
        for v in [nameF, emailF, passF, bl, birth, go!] as [UIView] { stack.addArrangedSubview(v) }
    }
    @objc private func submit() {
        let n = (nameF.text ?? "").trimmingCharacters(in: .whitespaces), e = (emailF.text ?? "").trimmingCharacters(in: .whitespaces), p = passF.text ?? ""
        guard !n.isEmpty, !e.isEmpty, p.count >= 8 else { showAlert("Please fill everything in.", "The password needs at least 8 characters."); return }
        let date = birth.date
        perform(go, { try AccountStore.shared.signUp(email: e, password: p, name: n, birthDate: date) }) { [weak self] r in
            switch r {
            case .signedIn: self?.navigationController?.popToRootViewController(animated: true)
            case .confirmEmail:
                let a = UIAlertController(title: "Check your email", message: "We sent you a link. Confirm your email, then sign in.", preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "OK", style: .default) { _ in self?.navigationController?.popViewController(animated: true) })
                self?.present(a, animated: true)
            }
        }
    }
}

final class ChangePasswordViewController: FormViewController {
    private var passF: UITextField!
    private var go: UIButton!
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Change Password"
        passF = field("New password (at least 8 characters)", secure: true)
        go = button("Save", action: #selector(submit))
        stack.addArrangedSubview(passF); stack.addArrangedSubview(go)
    }
    @objc private func submit() {
        let p = passF.text ?? ""
        guard p.count >= 8 else { showAlert("The password needs at least 8 characters."); return }
        perform(go, { try AccountStore.shared.changePassword(p) }) { [weak self] _ in
            let a = UIAlertController(title: "Password changed", message: nil, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in self?.navigationController?.popViewController(animated: true) })
            self?.present(a, animated: true)
        }
    }
}

// MARK: - Sync

final class SyncViewController: FormViewController {
    private let toggle = UISwitch()
    private let info = UILabel()
    private var syncBtn: UIButton!
    private var obs: NSObjectProtocol?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Sync Playlists"
        let row = UIStackView()
        let l = UILabel(); l.text = "Share across devices"; l.font = .systemFont(ofSize: 17)
        row.addArrangedSubview(l); row.addArrangedSubview(toggle)
        toggle.addTarget(self, action: #selector(flip), for: .valueChanged)
        info.numberOfLines = 0; info.font = .systemFont(ofSize: 15); info.textColor = Theme.secondary
        syncBtn = button("Sync Now", primary: false, action: #selector(syncNow))
        for v in [row, info, syncBtn!] as [UIView] { stack.addArrangedSubview(v) }
        obs = NotificationCenter.default.addObserver(forName: .syncChanged, object: nil, queue: .main) { [weak self] _ in self?.update() }
        update()
    }
    deinit { if let o = obs { NotificationCenter.default.removeObserver(o) } }

    private func update() {
        toggle.isOn = SyncEngine.shared.wantsSync
        let st = SyncEngine.shared.status()
        var lines: [String] = []
        if !AccountStore.shared.isSignedIn { lines.append("Sign in with your BlackBerry ID (Settings) to use sync.") }
        else {
            lines.append("\(st.used) of \(st.maxSongs) songs synced \u{00B7} \(st.playlistCount) playlists")
            if let d = st.lastSync { lines.append("Last synced " + RelativeDateTimeText.string(d)) }
            if st.pending > 0 { lines.append("\(st.pending) changes waiting to upload") }
            if st.busy { lines.append("Syncing\u{2026}") }
            if st.waitingForRoom > 0 { lines.append("\(st.waitingForRoom) songs are waiting for room in your library.") }
            if let e = st.lastError { lines.append(e) }
        }
        info.text = lines.joined(separator: "\n")
        syncBtn.isEnabled = AccountStore.shared.isSignedIn
    }
    @objc private func flip() {
        if toggle.isOn && !AccountStore.shared.isSignedIn { toggle.setOn(false, animated: true); showAlert("Sign in first", "Open Settings \u{2192} BlackBerry ID."); return }
        SyncEngine.shared.setEnabled(toggle.isOn)
    }
    @objc private func syncNow() { SyncEngine.shared.syncNowAsync() }
}

enum RelativeDateTimeText {
    static func string(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86400 { return "\(s / 3600) h ago" }
        return "\(s / 86400) d ago"
    }
}
