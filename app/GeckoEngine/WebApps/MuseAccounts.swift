// MPL-2.0. Muse multi-account shell overlay for FireGecko (iOS 15+).
// Each account maps to a distinct Gecko session contextId, so cookies/storage
// are isolated. Proxy prefs in Gecko are process-global (there is no
// per-contextId proxy API in Reynard/FireGecko), therefore only ONE account
// session is kept alive at a time: switching closes the previous controller
// and rewrites the global proxy prefs BEFORE the new account loads anything.
// This is sequential isolation, not concurrent per-account proxying.
import Foundation
import GeckoView
import Security
import UIKit

enum MuseProxyType: String, Codable, CaseIterable {
    case none, http, https, socks5
    var label: String {
        switch self {
        case .none: return "不使用代理"
        case .http: return "HTTP"
        case .https: return "HTTPS (CONNECT)"
        case .socks5: return "SOCKS5"
        }
    }
}

struct MuseAccount: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var name: String
    var proxyType: MuseProxyType = .none
    var proxyHost: String = ""
    var proxyPort: Int = 0
    var proxyUsername: String = ""
    // Password is kept in Keychain, never in this JSON.
    var webAppId: String { "muse-" + id.replacingOccurrences(of: "-", with: "").prefix(16) }
    var proxySummary: String {
        proxyType == .none ? "直连" : "\(proxyType.label) \(proxyHost):\(proxyPort)"
    }
    var isProxyValid: Bool {
        proxyType == .none || (!proxyHost.trimmingCharacters(in: .whitespaces).isEmpty
            && (1...65535).contains(proxyPort))
    }
}

@MainActor
final class MuseAccountStore {
    static let shared = MuseAccountStore()
    private(set) var accounts: [MuseAccount] = []
    private let fileURL: URL
    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("MuseAccounts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("accounts.json")
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([MuseAccount].self, from: data) { accounts = list }
    }
    func save(_ account: MuseAccount, password: String?) {
        if let i = accounts.firstIndex(where: { $0.id == account.id }) { accounts[i] = account }
        else { accounts.append(account) }
        if let password { Keychain.set(password, account: account.id) }
        persist()
    }
    func remove(_ account: MuseAccount) {
        accounts.removeAll { $0.id == account.id }
        Keychain.set(nil, account: account.id)
        GeckoStorageController.clearData(sessionContextId: "webapp-\(account.webAppId)")
        WebAppStore.shared.remove(account.webAppId)
        persist()
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) { try? data.write(to: fileURL, options: .atomic) }
    }
}

enum Keychain {
    private static let service = "com.muse.accounts.proxy"
    static func set(_ value: String?, account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
    static func get(account: String) -> String? {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Applies the account proxy to Gecko's global prefs. Returns false (and the
/// caller must NOT load the page) when a proxy is configured but invalid:
/// fail-closed instead of silently going direct.
@MainActor
enum MuseProxyApplier {
    static func apply(_ account: MuseAccount) -> Bool {
        guard account.isProxyValid else { return false }
        let password = Keychain.get(account: account.id) ?? ""
        if account.proxyType == .none {
            GeckoRuntime.setDefaultPrefs([
                "network.proxy.type": 0,
                "network.proxy.no_proxies_on": "",
            ])
            return true
        }
        var prefs: [String: Any] = [
            "network.proxy.type": 1,                 // manual, never system/direct fallback
            "network.proxy.no_proxies_on": "",       // no bypass list
            "network.proxy.allow_bypass": false,
            "network.proxy.socks_remote_dns": true,  // DNS through proxy
            "network.dns.disablePrefetch": true,
            "network.prefetch-next": false,
            "network.http.http3.enabled": false,     // avoid UDP/QUIC bypass
            "media.peerconnection.ice.no_host": true,
            "media.peerconnection.ice.proxy_only": true,
            "signon.autologin.proxy": true,
            // Clear every protocol first so a previous account cannot leak.
            "network.proxy.http": "", "network.proxy.http_port": 0,
            "network.proxy.ssl": "", "network.proxy.ssl_port": 0,
            "network.proxy.socks": "", "network.proxy.socks_port": 0,
            "network.proxy.socks_username": "", "network.proxy.socks_password": "",
        ]
        switch account.proxyType {
        case .http, .https:
            // Gecko's ssl fields are the proxy for https:// URLs (CONNECT).
            // A TLS-to-proxy ("https proxy") endpoint is not verified here.
            prefs["network.proxy.http"] = account.proxyHost
            prefs["network.proxy.http_port"] = account.proxyPort
            prefs["network.proxy.ssl"] = account.proxyHost
            prefs["network.proxy.ssl_port"] = account.proxyPort
            // HTTP proxy auth is answered by Gecko's prompt delegate; the
            // username/password are prefilled only via the account editor.
            _ = password
        case .socks5:
            prefs["network.proxy.socks"] = account.proxyHost
            prefs["network.proxy.socks_port"] = account.proxyPort
            prefs["network.proxy.socks_version"] = 5
            prefs["network.proxy.socks_username"] = account.proxyUsername
            prefs["network.proxy.socks_password"] = password
        case .none:
            break
        }
        GeckoRuntime.setDefaultPrefs(prefs)
        return true
    }
}

@MainActor
final class MuseAccountListViewController: UITableViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Muse 账号"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .add, target: self, action: #selector(addAccount))
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "浏览器", style: .plain, target: self, action: #selector(closeList))
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }
    @objc private func closeList() { dismiss(animated: true) }
    @objc private func addAccount() { edit(nil) }
    private func edit(_ account: MuseAccount?) {
        let editor = MuseAccountEditorViewController(account: account) { [weak self] in
            self?.tableView.reloadData()
        }
        navigationController?.pushViewController(editor, animated: true)
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(MuseAccountStore.shared.accounts.count, 1)
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "account")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "account")
        let accounts = MuseAccountStore.shared.accounts
        if accounts.isEmpty {
            cell.textLabel?.text = "还没有账号，点右上角 + 新增"
            cell.detailTextLabel?.text = "每个账号独立登录数据，可单独挂代理"
            cell.accessoryType = .none
        } else {
            let account = accounts[indexPath.row]
            cell.textLabel?.text = account.name
            cell.detailTextLabel?.text = account.proxySummary
            cell.accessoryType = .detailButton
        }
        return cell
    }
    override func tableView(_ tableView: UITableView, accessoryButtonTappedForRowWith indexPath: IndexPath) {
        edit(MuseAccountStore.shared.accounts[indexPath.row])
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let accounts = MuseAccountStore.shared.accounts
        guard !accounts.isEmpty else { edit(nil); return }
        let account = accounts[indexPath.row]
        guard MuseProxyApplier.apply(account) else {
            let alert = UIAlertController(title: "代理没填完整",
                message: "这个账号的代理主机或端口不对，为防止直连泄露真实 IP，已阻止打开。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .default))
            present(alert, animated: true)
            return
        }
        let app = WebApp(id: account.webAppId, name: account.name,
                         startURL: URL(string: "https://muse.ai")!,
                         scope: nil, themeColor: nil, backgroundColor: nil, lastURL: nil)
        WebAppStore.shared.save(app, icon: nil)
        guard let scene = view.window?.windowScene else { return }
        dismiss(animated: false) {
            WebAppPresenter.shared.showAccount(app, in: scene)
        }
    }
    override func tableView(_ tableView: UITableView,
                            commit editingStyle: UITableViewCell.EditingStyle,
                            forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        MuseAccountStore.shared.remove(MuseAccountStore.shared.accounts[indexPath.row])
        tableView.reloadData()
    }
}

@MainActor
final class MuseAccountEditorViewController: UITableViewController {
    private var account: MuseAccount
    private let onSave: () -> Void
    private let nameField = UITextField()
    private let hostField = UITextField()
    private let portField = UITextField()
    private let userField = UITextField()
    private let passField = UITextField()
    private let typeControl = UISegmentedControl(items: MuseProxyType.allCases.map(\.label))

    init(account: MuseAccount?, onSave: @escaping () -> Void) {
        self.account = account ?? MuseAccount(name: "账号 \(MuseAccountStore.shared.accounts.count + 1)")
        self.onSave = onSave
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "账号与代理"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .save, target: self, action: #selector(saveAccount))
        nameField.text = account.name
        hostField.text = account.proxyHost
        hostField.placeholder = "代理主机，如 1.2.3.4"
        hostField.autocapitalizationType = .none
        hostField.autocorrectionType = .no
        portField.text = account.proxyPort == 0 ? "" : String(account.proxyPort)
        portField.placeholder = "端口"
        portField.keyboardType = .numberPad
        userField.text = account.proxyUsername
        userField.placeholder = "代理用户名（没有就空着）"
        userField.autocapitalizationType = .none
        passField.text = Keychain.get(account: account.id)
        passField.placeholder = "代理密码（没有就空着）"
        passField.isSecureTextEntry = true
        typeControl.selectedSegmentIndex = MuseProxyType.allCases.firstIndex(of: account.proxyType) ?? 0
    }
    @objc private func saveAccount() {
        account.name = nameField.text?.trimmingCharacters(in: .whitespaces).isEmpty == false
            ? nameField.text! : account.name
        account.proxyType = MuseProxyType.allCases[typeControl.selectedSegmentIndex]
        account.proxyHost = hostField.text?.trimmingCharacters(in: .whitespaces) ?? ""
        account.proxyPort = Int(portField.text ?? "") ?? 0
        account.proxyUsername = userField.text ?? ""
        guard account.isProxyValid else {
            let alert = UIAlertController(title: "代理没填完整",
                message: "选了代理就要填主机和端口（1-65535）。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .default))
            present(alert, animated: true)
            return
        }
        MuseAccountStore.shared.save(account, password: passField.text)
        onSave()
        navigationController?.popViewController(animated: true)
    }
    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "账号" : "这个账号的代理"
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : 5
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        let field: UIView
        switch (indexPath.section, indexPath.row) {
        case (0, _): field = nameField
        case (_, 0): field = typeControl
        case (_, 1): field = hostField
        case (_, 2): field = portField
        case (_, 3): field = userField
        default: field = passField
        }
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
            field.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 8),
            field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -8),
        ])
        return cell
    }
}
