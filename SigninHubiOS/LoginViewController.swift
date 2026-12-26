import UIKit
import WebKit
import CryptoKit

/// Web login: user signs in on the provider site, then taps 保存凭据.
/// We snapshot cookies for the provider domains into the account fields
/// (cookie header string + individual well-known token cookies).
@MainActor
final class LoginViewController: UIViewController, WKNavigationDelegate {
    private let provider: ProviderDef
    private let url: URL
    private var webView: WKWebView!
    var onCaptured: (([String: String]) -> Void)?

    init(provider: ProviderDef, url: URL) {
        self.provider = provider
        self.url = url
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "\(provider.name) 登录"
        navigationController?.setNavigationBarHidden(false, animated: false)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "保存凭据", style: .done, target: self, action: #selector(save))

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Mobile/15E148 Safari/604.1"
        view.addSubview(webView)
        if !startDeviceFlowIfNeeded() {
            webView.load(URLRequest(url: url))
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent {
            navigationController?.setNavigationBarHidden(true, animated: animated)
        }
    }

    @objc private func save() {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { [weak self] cookies in
            guard let self else { return }
            let host = self.url.host ?? ""
            let relevant = cookies.filter { c in
                let domain = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                return host == domain || host.hasSuffix("." + domain) || domain.hasSuffix(host)
            }
            let use = relevant.isEmpty ? cookies : relevant
            var fields: [String: String] = [:]
            fields["cookie"] = use.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            for c in use {
                fields[c.name] = c.value
            }
            // localStorage tokens (some providers keep JWT there)
            self.webView.evaluateJavaScript(
                "JSON.stringify(Object.assign({}, localStorage))") { result, _ in
                if let s = result as? String,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    for (k, v) in obj {
                        if let v = v as? String { fields["ls_\(k)"] = v }
                    }
                }
                self.onCaptured?(fields)
                self.navigationController?.popViewController(animated: true)
            }
        }
    }
}

// MARK: - Device-flow logins (Qoder / WorkBuddy)
//
// These two providers do not expose credentials to the web page.
// The original app uses a device authorization flow: open the auth
// page in the WebView and poll a token endpoint natively.

extension LoginViewController {
    func startDeviceFlowIfNeeded() -> Bool {
        switch provider.id {
        case "qoder":
            startQoderFlow()
            return true
        case "workbuddy":
            startWorkBuddyFlow()
            return true
        default:
            return false
        }
    }

    private func randomString(_ count: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<count).map { _ in chars.randomElement()! })
    }

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func startQoderFlow() {
        let verifier = randomString(64)
        let nonce = randomString(64)
        let machineId = UUID().uuidString.lowercased()
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let urlString = "https://qoder.cn/device/selectAccounts?challenge=\(challenge)"
            + "&challenge_method=S256&nonce=\(nonce)&machine_id=\(machineId)"
            + "&client_id=732aef47-9cf2-46a2-95fe-4cebb5d0d1fa&sourceType=Qoder"
        if let u = URL(string: urlString) { webView.load(URLRequest(url: u)) }
        Task { [weak self] in
            for _ in 0..<300 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let poll = "https://openapi.qoder.com.cn/api/v1/deviceToken/poll"
                    + "?nonce=\(nonce)&verifier=\(verifier)&challenge_method=S256"
                guard let r = try? await HTTP.request("GET", poll,
                                                      headers: ["Accept": "application/json",
                                                                "User-Agent": "Qoder"]),
                      r.status == 200 else { continue }
                let token = digString(r.json, "token") ?? digString(r.json, "device_token")
                    ?? digString(r.json, "data.token") ?? digString(r.json, "data.device_token") ?? ""
                if token.count >= 10 {
                    let refresh = digString(r.json, "refresh_token")
                        ?? digString(r.json, "data.refresh_token") ?? ""
                    await MainActor.run {
                        self?.onCaptured?(["token": token, "refreshToken": refresh,
                                           "machineId": machineId])
                        self?.navigationController?.popViewController(animated: true)
                    }
                    return
                }
            }
        }
    }

    private func startWorkBuddyFlow() {
        Task { [weak self] in
            let ep = "https://www.codebuddy.cn"
            guard let stateResp = try? await HTTP.request(
                "POST", ep + "/v2/plugin/auth/state?platform=workbuddy",
                headers: ["Content-Type": "application/json", "Accept": "application/json",
                          "User-Agent": "CLI/2.63.2 CodeBuddy/2.63.2"],
                body: Data("{}".utf8)) else { return }
            let state = digString(stateResp.json, "data.state") ?? digString(stateResp.json, "state") ?? ""
            let authUrl = digString(stateResp.json, "data.authUrl")
                ?? digString(stateResp.json, "data.auth_url")
                ?? (ep + "/login?platform=workbuddy&state=" + state)
            await MainActor.run {
                if let u = URL(string: authUrl) { self?.webView.load(URLRequest(url: u)) }
            }
            if state.isEmpty { return }
            for _ in 0..<300 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let r = try? await HTTP.request(
                    "GET", ep + "/v2/plugin/auth/token?state=" + state,
                    headers: ["Accept": "application/json",
                              "User-Agent": "CLI/2.63.2 CodeBuddy/2.63.2"]),
                      r.status == 200 else { continue }
                let token = digString(r.json, "data.accessToken")
                    ?? digString(r.json, "data.access_token")
                    ?? digString(r.json, "accessToken") ?? ""
                if token.count < 20 { continue }
                var fields: [String: String] = [
                    "accessToken": token,
                    "refreshToken": digString(r.json, "data.refreshToken")
                        ?? digString(r.json, "data.refresh_token") ?? "",
                    "domain": digString(r.json, "data.domain") ?? "",
                ]
                if let acc = try? await HTTP.request(
                    "GET", ep + "/v2/plugin/login/account?state=" + state,
                    headers: ["Accept": "application/json",
                              "Authorization": "Bearer " + token,
                              "User-Agent": "CLI/2.63.2 CodeBuddy/2.63.2"]),
                   acc.status == 200 {
                    fields["uid"] = digString(acc.json, "data.uid")
                        ?? digString(acc.json, "data.userId") ?? ""
                    fields["enterpriseId"] = digString(acc.json, "data.enterpriseId")
                        ?? digString(acc.json, "data.enterprise_id") ?? ""
                }
                await MainActor.run {
                    self?.onCaptured?(fields)
                    self?.navigationController?.popViewController(animated: true)
                }
                return
            }
        }
    }
}
