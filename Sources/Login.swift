import SwiftUI
import WebKit

// MARK: - Login/LoginWeb.swift
// MARK: - 登录页(对齐 LoginWebActivity.kt 的 Cookie 采集职能)
//
// Kotlin 版是全自动 OAuth/轮询;iOS v1 采用「App 内网页登录 + 到点采集」:
//   - 打开平台登录页,登录成功后(自动检测到关键 Cookie 或用户点「完成」)
//     从 WKHTTPCookieStore 收集该域的 Cookie / 从 localStorage 读 token,
//     写回 AppSettings 主账号或多账号列表;
//   - WorkBuddy / Qoder 的官方 device-flow 授权登录暂不支持自动回填
//     (见 README 的 iOS 差异说明),配置页手动粘贴 token 完全可用。

struct LoginProviderConfig {
    var key: String
    var title: String
    var startURL: String
    /// 采集这些域的 Cookie(登录完成时)
    var cookieDomains: [String]
    /// 关键 Cookie 名(出现即视为登录成功;空 = 只靠手动点「完成」)
    var markerCookies: [String]
    /// 登录后从 localStorage 读 token 的键(MiniMax 用)
    var localStorageKey: String = ""
}

enum LoginConfigs {
    static func of(_ provider: String) -> LoginProviderConfig {
        switch provider {
        case "trae":
            return LoginProviderConfig(
                key: "trae", title: "登录 Trae 账号",
                startURL: "https://www.trae.cn/",
                cookieDomains: ["trae.cn"],
                markerCookies: ["X-Cloudide-Session", "x-cloudide-session"])
        case "minimax":
            return LoginProviderConfig(
                key: "minimax", title: "登录 MiniMax",
                startURL: "https://agent.minimax.cn/",
                cookieDomains: ["minimax.cn"],
                markerCookies: [],
                localStorageKey: "_token")
        case "huawei":
            return LoginProviderConfig(
                key: "huawei", title: "登录华为码道",
                startURL: "https://devcloud.huaweicloud.com/chat/home",
                cookieDomains: ["huaweicloud.com"],
                markerCookies: ["agencyID"])
        case "zhipu":
            return LoginProviderConfig(
                key: "zhipu", title: "登录智谱清言",
                startURL: "https://chatglm.cn/",
                cookieDomains: ["chatglm.cn"],
                markerCookies: ["chatglm_token"])
        case "qianfan":
            return LoginProviderConfig(
                key: "qianfan", title: "登录百度智能云",
                startURL: "https://console.bce.baidu.com/",
                cookieDomains: ["bce.baidu.com", "baidu.com"],
                markerCookies: ["BDUSS"])
        case "qoder":
            return LoginProviderConfig(
                key: "qoder", title: "登录 Qoder",
                startURL: "https://www.qoder.com/login",
                cookieDomains: ["qoder.com"],
                markerCookies: [])
        default: // workbuddy
            // 裸打开 codebuddy.cn/login 会进企业版(暂无企业账号);个人版必须走
            // 官方 OAuth:POST /v2/plugin/auth/state?platform=workbuddy 拿
            // authUrl(codebuddy.cn/login?platform=workbuddy&state=…)再打开,
            // 登录后轮询 auth/token 换 accessToken。startURL 仅作兜底。
            return LoginProviderConfig(
                key: "workbuddy", title: "登录 WorkBuddy",
                startURL: "https://www.workbuddy.cn/login",
                cookieDomains: ["codebuddy.cn", "workbuddy.cn", "workbuddy.ai", "tencent.com"],
                markerCookies: [])
        }
    }
}

// MARK: - 登录 WebView

struct LoginWebView: View {
    let provider: String
    var addToMulti: Bool = false   // true = 写入多账号列表而非主账号
    var onDone: () -> Void

    @StateObject private var model: LoginWebModel

    init(provider: String, addToMulti: Bool = false, onDone: @escaping () -> Void) {
        self.provider = provider
        self.addToMulti = addToMulti
        self.onDone = onDone
        _model = StateObject(wrappedValue: LoginWebModel(config: LoginConfigs.of(provider), addToMulti: addToMulti))
    }

    var body: some View {
        NavigationView {
            LoginWebRepresentable(model: model)
                .ignoresSafeArea()
                .navigationTitle(model.config.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { onDone() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成登录") {
                            Task { await model.captureAndSave(addToMulti: addToMulti); onDone() }
                        }
                    }
                }
        }
        .onReceive(model.$detected) { det in
            // 自动检测到关键 Cookie:再等 1.5 秒让跳转写完,然后自动收尾
            if det {
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await model.captureAndSave(addToMulti: addToMulti)
                    onDone()
                }
            }
        }
    }
}

@MainActor
final class LoginWebModel: NSObject, ObservableObject, WKNavigationDelegate {
    let config: LoginProviderConfig
    let addToMulti: Bool
    weak var webView: WKWebView?
    @Published var detected = false
    private var pollTask: Task<Void, Never>?
    private var wbState = ""
    private var wbSaved = false

    init(config: LoginProviderConfig, addToMulti: Bool = false) {
        self.config = config
        self.addToMulti = addToMulti
    }

    func attach(_ web: WKWebView) {
        webView = web
        web.navigationDelegate = self
        if config.key == "workbuddy" {
            startWorkBuddyOAuth(web)
        } else {
            startPolling()
        }
    }

    /// WorkBuddy 官方 OAuth plugin 流(与安卓版一致):
    /// auth/state 拿 authUrl 打开个人版登录页,轮询 auth/token,
    /// 拿到 accessToken 后拉 profile 并写回存储,detected 触发自动收尾。
    private func startWorkBuddyOAuth(_ web: WKWebView) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            if let start = await WbApi.oauthStart("cn") {
                self.wbState = start.state
                if let u = URL(string: start.authUrl) {
                    web.load(URLRequest(url: u))
                }
            } else if let u = URL(string: self.config.startURL) {
                web.load(URLRequest(url: u))
            }
            for _ in 0..<150 {
                if Task.isCancelled || self.wbSaved { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if await self.pollWorkBuddyOnce() { return }
            }
        }
    }

    /// 轮询一次 token;成功保存并返回 true。
    @discardableResult
    private func pollWorkBuddyOnce() async -> Bool {
        if wbSaved { return true }
        guard !wbState.isEmpty,
              let bundle = await WbApi.oauthPoll("cn", wbState) else { return false }
        let profile = await WbApi.fetchProfile("cn", wbState, bundle.accessToken, bundle.domain)
        saveWorkBuddy(bundle: bundle, profile: profile)
        wbSaved = true
        detected = true
        return true
    }

    private func saveWorkBuddy(bundle: WbApi.WbTokenBundle, profile: JSONDict?) {
        func pick(_ keys: [String]) -> String {
            for k in keys {
                let v = JSONKit.str(profile?[k], "")
                if !v.isEmpty { return v }
            }
            return ""
        }
        let uid = pick(["uid", "userId", "user_id", "id"])
        let enterpriseId = pick(["enterpriseId", "enterprise_id", "tenantId", "tenant_id"])
        let domain = bundle.domain.isEmpty ? pick(["domain"]) : bundle.domain
        if addToMulti {
            var acc = WbAccount(id: AccountIds.stable(uid, bundle.accessToken))
            acc.uid = uid
            acc.nickname = pick(["nickname", "name", "nickName"])
            acc.email = pick(["email"])
            acc.phone = pick(["phone", "mobile"])
            acc.enterpriseId = enterpriseId
            acc.accessToken = bundle.accessToken
            acc.refreshToken = bundle.refreshToken
            acc.domain = domain
            acc.variant = "cn"
            acc.expiresAt = bundle.expiresAt
            WbAccountStore.upsert(acc)
        } else {
            var s = SettingsStore.load()
            s.wbToken = bundle.accessToken
            if !bundle.refreshToken.isEmpty { s.wbRefreshToken = bundle.refreshToken }
            if !uid.isEmpty { s.wbUid = uid }
            s.wbEnterpriseId = enterpriseId
            s.wbDomain = domain
            s.wbGlobal = false
            SettingsStore.save(s)
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let web = self.webView else { continue }
                let found = await self.hasMarkerCookies(web)
                if found { self.detected = true; return }
            }
        }
    }

    private func hasMarkerCookies(_ web: WKWebView) async -> Bool {
        guard !config.markerCookies.isEmpty else { return false }
        let cookies = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
        let names = Set(cookies.map { $0.name })
        return !config.markerCookies.filter { names.contains($0) }.isEmpty
    }

    /// 采集 Cookie / localStorage 并写回存储。
    func captureAndSave(addToMulti: Bool) async {
        guard let web = webView else { return }
        let store = web.configuration.websiteDataStore.httpCookieStore
        let cookies = await store.allCookies()
        // 只收配置域的 Cookie;auth 域(华为静默重登)一并收集
        var devcloud: [String] = []
        var authDomain: [String] = []
        for c in cookies {
            let domain = c.domain.lowercased()
            let hit = config.cookieDomains.contains { domain.hasSuffix($0.lowercased()) }
            guard hit else { continue }
            let kv = "\(c.name)=\(c.value)"
            if domain.contains("auth.huaweicloud.com") {
                authDomain.append(kv)
            } else {
                devcloud.append(kv)
            }
        }
        let cookieStr = devcloud.joined(separator: "; ")
        let authStr = authDomain.joined(separator: "; ")

        // MiniMax:localStorage 读 _token
        var lsToken = ""
        if !config.localStorageKey.isEmpty {
            let js = "localStorage.getItem('\(config.localStorageKey)') || ''"
            let r = try? await web.evaluateJavaScript(js)
            if let s = r as? String { lsToken = s }
        }

        var s = SettingsStore.load()
        switch config.key {
        case "trae":
            let session = Self.cookieValue(cookies, "X-Cloudide-Session") ?? cookieStr
            if addToMulti {
                TraeAccountStore.upsert(TraeAccount(id: AccountIds.stable(session), session: session))
            } else {
                s.traeSession = session
                SettingsStore.save(s)
            }
        case "minimax":
            if !lsToken.isEmpty {
                if addToMulti {
                    MmAccountStore.upsert(MmAccount(id: AccountIds.stable(lsToken), token: lsToken))
                } else {
                    s.mmToken = lsToken
                    SettingsStore.save(s)
                }
            }
        case "huawei":
            if !cookieStr.isEmpty {
                if addToMulti {
                    HwAccountStore.upsert(HwAccount(id: AccountIds.stable(HwAccount.identityOf(cookieStr)),
                                                    cookie: cookieStr, authCookie: authStr))
                } else {
                    s.hwCookie = cookieStr
                    if !authStr.isEmpty { s.hwAuthCookie = authStr }
                    SettingsStore.save(s)
                }
            }
        case "zhipu":
            if !cookieStr.isEmpty {
                if addToMulti {
                    // 智谱只有主账号
                    s.zpCookie = cookieStr
                } else {
                    s.zpCookie = cookieStr
                }
                SettingsStore.save(s)
            }
        case "qianfan":
            if !cookieStr.isEmpty {
                s.qfCookie = cookieStr
                SettingsStore.save(s)
            }
        case "qoder":
            // device-flow 授权登录暂未移植;保留 Cookie 作为网页 Cookie 模式的凭据
            if !cookieStr.isEmpty {
                if addToMulti {
                    QoderAccountStore.upsert(QoderAccount(id: AccountIds.stable(cookieStr), token: ""))
                } else {
                    // 主账号:提示手动粘贴 token
                }
            }
        default: // workbuddy
            // OAuth 轮询保存;用户手动点「完成登录」时再补轮询一次
            if !wbSaved { await pollWorkBuddyOnce() }
        }
    }

    private static func cookieValue(_ cookies: [HTTPCookie], _ name: String) -> String? {
        cookies.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

struct LoginWebRepresentable: UIViewRepresentable {
    @ObservedObject var model: LoginWebModel

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero)
        model.attach(web)
        // WorkBuddy 由 OAuth 流拿到 authUrl 后再加载,避免先跳企业版登录页
        if model.config.key != "workbuddy", let u = URL(string: model.config.startURL) {
            web.load(URLRequest(url: u))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 多账号管理(对齐 MultiAccountsActivity / WbAccountsActivity)

struct MultiAccountsView: View {
    let provider: String
    var onDone: () -> Void

    @State private var adding = false
    @State private var toast: String?

    var body: some View {
        NavigationView {
            List { rows }
                .navigationTitle("\(title) · 多账号")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { onDone() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加账号") { adding = true }
                    }
                }
                .sheet(isPresented: $adding) {
                    LoginWebView(provider: bridgeProvider, addToMulti: true) { adding = false }
                        .ignoresSafeArea()
                }
        }
    }

    private var title: String {
        switch provider {
        case "workbuddy": return "WorkBuddy"
        case "traesolo": return "Trae Solo"
        case "qoder": return "Qoder"
        case "minimax": return "MiniMax"
        case "huawei": return "华为码道"
        default: return provider
        }
    }

    /// 登录页用的 provider 键
    private var bridgeProvider: String {
        switch provider {
        case "traesolo": return "trae"
        default: return provider
        }
    }

    @ViewBuilder
    private var rows: some View {
        switch provider {
        case "workbuddy":
            let accs = WbAccountStore.all()
            ForEach(accs, id: \.id) { a in
                row(a.displayName, a.lastMessage.isEmpty ? "未签到" : "\(a.lastStatus)：\(a.lastMessage)") {
                    WbAccountStore.remove(a.id)
                }
            }
            if accs.isEmpty { Text("暂无多账号。点「添加账号」网页登录后自动保存。").font(.footnote).foregroundColor(.secondary) }
        case "traesolo":
            let accs = TraeAccountStore.all()
            ForEach(accs, id: \.id) { a in
                row(a.displayName, a.metaLine) { TraeAccountStore.remove(a.id) }
            }
            if accs.isEmpty { Text("暂无多账号。点「添加账号」网页登录后自动保存。").font(.footnote).foregroundColor(.secondary) }
        case "qoder":
            let accs = QoderAccountStore.all()
            ForEach(accs, id: \.id) { a in
                row(a.displayName, a.metaLine) { QoderAccountStore.remove(a.id) }
            }
            if accs.isEmpty { Text("暂无多账号。Qoder 推荐在设置页粘贴 drt- refreshToken。").font(.footnote).foregroundColor(.secondary) }
        case "minimax":
            let accs = MmAccountStore.all()
            ForEach(accs, id: \.id) { a in
                row(a.displayName, a.metaLine) { MmAccountStore.remove(a.id) }
            }
            if accs.isEmpty { Text("暂无多账号。点「添加账号」网页登录后自动保存。").font(.footnote).foregroundColor(.secondary) }
        case "huawei":
            let accs = HwAccountStore.all()
            ForEach(accs, id: \.id) { a in
                row(a.displayName, a.metaLine) { HwAccountStore.remove(a.id) }
            }
            if accs.isEmpty { Text("暂无多账号。点「添加账号」网页登录后自动保存。").font(.footnote).foregroundColor(.secondary) }
        default:
            Text("该平台暂不支持多账号").font(.footnote).foregroundColor(.secondary)
        }
    }

    private func row(_ name: String, _ sub: String, onDelete: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body)
                Text(sub).font(.caption).foregroundColor(.secondary).lineLimit(2)
            }
            Spacer()
            Button(role: .destructive) {
                onDelete()
                toast = "已删除"
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
    }
}
