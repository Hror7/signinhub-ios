import Foundation
import CryptoKit
import Security

// MARK: - 华为码道 / 智谱清言 / 百度千帆(DuMate)
//
// 移植自 Android 侧:
//   HwCheckin / HwVerified / HwTodayMark  <- HwTodayMark.kt + LocalCheckin.kt(huawei 段)
//   HwRenew                               <- HwRenew.kt
//   ZhipuCheckin                          <- ZhipuCheckin.kt
//   DumateCheckin                         <- DumateCheckin.kt
//
// URL / 请求头 / delivery→claim→confirm 三步协议 / 业务码判定 / 中文文案逐字保留。
// 与 Kotlin 的差异点集中在各 enum 头部注释里单独说明。

// ═══════════════════════════════════════════════════════════════════
// 华为码道:静默重登
// ═══════════════════════════════════════════════════════════════════

/// 逐跳收集 Set-Cookie 的最小会话(仅 HwRenew 使用)。
///
/// 三份 Cookie(devcloud / auth / codearts)按响应域各自滚动合并 —— 这是对
/// Android `CookieManager` 逐域 setCookie/getCookie 的等价实现:重定向去哪个域,
/// 就带那个域自己的 Cookie,不跨域串凭据(对应 Kotlin seedCookies 的 P3-3 教训)。
private final class HwRenewCollector: NSObject, URLSessionDataDelegate {
    private(set) var cookie: String
    private(set) var authCookie: String
    private(set) var portalCookie: String
    private var hops = 0
    private var acc = Data()
    private var cont: CheckedContinuation<Bool, Never>?
    private var done = false

    init(cookie: String, authCookie: String, portalCookie: String) {
        self.cookie = cookie
        self.authCookie = authCookie
        self.portalCookie = portalCookie
        super.init()
    }

    func arm(_ c: CheckedContinuation<Bool, Never>) {
        cont = c
    }

    private enum Domain { case dev, auth, portal, other }

    private func domainOf(host: String) -> Domain {
        if host.contains("devcloud") { return .dev }
        if host.contains("auth.huaweicloud.com") { return .auth }
        if host.contains("codearts") { return .portal }
        return .other
    }

    private func value(for d: Domain) -> String {
        switch d {
        case .dev: return cookie
        case .auth: return authCookie
        case .portal: return portalCookie
        case .other: return ""
        }
    }

    private func update(_ d: Domain, _ v: String) {
        switch d {
        case .dev: cookie = v
        case .auth: authCookie = v
        case .portal: portalCookie = v
        case .other: break
        }
    }

    /// 从一个响应里抓 Set-Cookie 并按域合并进对应那份 Cookie。
    private func capture(_ resp: HTTPURLResponse) {
        guard let host = resp.url?.host?.lowercased() else { return }
        let d = domainOf(host: host)
        if case .other = d { return }
        var setCookies: [String] = []
        for (k, v) in resp.allHeaderFields where (k as? String)?.lowercased() == "set-cookie" {
            if let vs = v as? String { setCookies.append(contentsOf: HwRenewCollector.splitSetCookie(vs)) }
        }
        guard !setCookies.isEmpty else { return }
        update(d, HwRenewCollector.mergeCookies(value(for: d), setCookies))
    }

    /// 拆分被网关合并成一条的多个 Set-Cookie:只在「逗号后紧跟 name=」处切,
    /// 免得把 Expires=Wed, 21 Oct... 里的逗号也切开。
    private static func splitSetCookie(_ s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: ",\\s*(?=[A-Za-z_][A-Za-z0-9_.\\-]*\\s*=)") else { return [s] }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        var parts: [String] = []
        var start = 0
        for m in matches {
            if m.range.location > start {
                parts.append(ns.substring(with: NSRange(location: start, length: m.range.location - start)))
            }
            start = m.range.location + m.range.length
        }
        if start < ns.length {
            parts.append(ns.substring(with: NSRange(location: start, length: ns.length - start)))
        }
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 旧 Cookie 有序合并新值:同名覆盖(保序),新名追加。
    private static func mergeCookies(_ old: String, _ updates: [String]) -> String {
        var order: [String] = []
        var map: [String: String] = [:]
        for seg in old.split(separator: ";") {
            let kv = seg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2 {
                let k = String(kv[0]).trimmingCharacters(in: .whitespaces)
                let v = String(kv[1]).trimmingCharacters(in: .whitespaces)
                if k.isEmpty { continue }
                if map[k] == nil { order.append(k) }
                map[k] = v
            }
        }
        for one in updates {
            let head = one.split(separator: ";").first.map(String.init) ?? ""
            let kv = head.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count != 2 { continue }
            let k = String(kv[0]).trimmingCharacters(in: .whitespaces)
            let v = String(kv[1]).trimmingCharacters(in: .whitespaces)
            if k.isEmpty { continue }
            if map[k] == nil { order.append(k) }
            map[k] = v
        }
        return order.compactMap { k in map[k].map { "\(k)=\($0)" } }.joined(separator: "; ")
    }

    // ── URLSessionDataDelegate ──

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        hops += 1
        if hops > 8 {
            completionHandler(nil)
            finish(false)
            return
        }
        capture(response)
        var req = request
        if let host = request.url?.host?.lowercased() {
            let ck = value(for: domainOf(host: host))
            req.setValue(ck.isEmpty ? nil : ck, forHTTPHeaderField: "Cookie")
            req.setValue(HwRenew.UA, forHTTPHeaderField: "User-Agent")
        }
        completionHandler(req)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let h = response as? HTTPURLResponse { capture(h) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        acc.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error == nil)
    }

    private func finish(_ ok: Bool) {
        if done { return }
        done = true
        cont?.resume(returning: ok)
        cont = nil
    }
}

enum HwRenew {

    /// 码道首页。会话有效时直接渲染,失效时 302 到 auth 域。
    private static let HOME = "https://devcloud.cn-north-4.huaweicloud.com/chat/home"

    /// 与登录 WebView 的 UA 保持一致(Android 侧逐字沿用):登录用 A 串、续期用 B 串
    /// 会被服务端当成两台设备 —— 风控最典型的特征。
    static let UA = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) " +
        "Chrome/120.0.0.0 Mobile Safari/537.36"

    /// 整轮静默重登的上限(Android TIMEOUT_MS = 18s)。
    private static let TIMEOUT_SEC: TimeInterval = 18

    struct Renewed {
        var cookie: String
        var authCookie: String
        var portalCookie: String
    }

    /// 尝试用 auth 域的长期凭据换一份新的 devcloud 会话。
    ///
    /// **与 Kotlin(HwRenew.kt)的实现差异**:
    /// Android 起一个不可见 WebView 打开 `chat/home`,让页面自己走 302 往返
    /// (auth 域的 JS/表单跳转在浏览器里自动完成),再从 CookieManager 采集两份 Cookie。
    /// iOS 纯逻辑层起离屏 WKWebView 不现实,这里按任务要求降级为**纯 HTTP GET**:
    /// 带 devcloud 旧 Cookie 请求 HOME,自管重定向(逐跳按域换 Cookie 头、收集每跳的
    /// Set-Cookie), hoping 服务端在 302 链上直接下发新 SESSION_ID。
    /// 纯 HTTP 拿不到 JS/表单式的回跳,大概率救不回来 —— **失败返回 nil**,
    /// 调用方保留原 Cookie,表现为「需要重新登录」,绝不掩盖。
    ///
    /// 校验链与 Kotlin 逐条一致:新 Cookie 必须含会话名、必须与旧值不同、
    /// 必须含 `agencyID=`(会话收全的标志,缺了签到会报头组不完整)。
    static func renew(_ cookie: String, _ authCookie: String, _ portalCookie: String = "") async -> Renewed? {
        if cookie.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        // auth 域一个 cookie 都没有 → 登录页不可能自动回跳,省掉这 18 秒。
        if authCookie.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        guard let url = URL(string: HOME) else { return nil }

        let collector = HwRenewCollector(cookie: cookie, authCookie: authCookie, portalCookie: portalCookie)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = TIMEOUT_SEC
        cfg.timeoutIntervalForResource = TIMEOUT_SEC + 2
        cfg.httpShouldSetCookies = false
        let session = URLSession(configuration: cfg, delegate: collector, delegateQueue: nil)

        var req = URLRequest(url: url, timeoutInterval: TIMEOUT_SEC)
        req.httpMethod = "GET"
        req.setValue(UA, forHTTPHeaderField: "User-Agent")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let task = session.dataTask(with: req)
        let ok: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            collector.arm(cont)
            task.resume()
        }
        session.invalidateAndCancel()
        if !ok { return nil }

        let fresh = collector.cookie
        if fresh.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        if !HwCheckin.hwHasSession(fresh) { return nil }
        // 没有任何变化说明会话压根没刷新(还是那份死的),别拿它去重打上游
        if fresh == cookie { return nil }
        // agencyID 是「会话收全」的标志;缺了它签到会报头组不完整而不是 401。
        if !fresh.contains("agencyID=") { return nil }

        let newAuth = collector.authCookie
        return Renewed(
            cookie: fresh,
            authCookie: newAuth.trimmingCharacters(in: .whitespaces).isEmpty ? authCookie : newAuth,
            portalCookie: collector.portalCookie)
    }
}

// ═══════════════════════════════════════════════════════════════════
// 华为码道:登录结论 / 今日已签标记(分桶键 = HwAccount.keyOf,存 SHKV)
// ═══════════════════════════════════════════════════════════════════

/// 华为「这份 Cookie 到底登录了没有」的持久化结论(BUGS-v2.46 P2 / v2.48 P1)。
///
/// 华为对未登录访客也下发匿名 J_SESSION_ID,「有会话名」≠「已登录」;
/// 采集/验证那一刻的结论存下来,判定只读本地。
/// 存储格式 `"1@<ms>"` / `"0@<ms>"`,兼容旧裸 `"1"` / `"0"`;
/// `false` 带 2 小时 TTL(华为会话 30~60 分钟就过期,陈旧的 false 会把人锁死)。
enum HwVerified {

    private static let PREF = "signhub_hw_verified"

    /// `false`(未登录)结论的有效期:2 小时。只对 `false` 生效。
    private static let FALSE_TTL_MS: Int64 = 2 * 60 * 60 * 1000

    /// 与 HwTodayMark 共用同一个键派生(HwAccount.keyOf),换账号不继承结论。
    private static func key(_ cookie: String) -> String {
        let k = HwAccount.keyOf(cookie)
        return k.isEmpty ? "" : "v_" + k
    }

    /// 读结论:true 已确认登录 / false 确认未登录 / nil 没结论(按可用处理)。
    static func get(_ cookie: String) -> Bool? {
        let k = key(cookie)
        if k.isEmpty { return nil }
        let raw = SHKV.getString(PREF, k, "")
        if raw.isEmpty { return nil }
        let at = raw.firstIndex(of: "@")
        let flag = at.map { String(raw[raw.startIndex..<$0]) } ?? raw
        var ts: Int64 = 0
        if let a = at { ts = Int64(String(raw[raw.index(after: a)...])) ?? 0 }
        switch flag {
        case "1":
            return true
        case "0":
            // 没有时间戳(旧格式)→ 视为刚写入,不立刻作废;下次 set 会补上时间戳。
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            if ts > 0 && now - ts > FALSE_TTL_MS {
                SHKV.remove(PREF, k)
                return nil
            }
            return false
        default:
            return nil
        }
    }

    /// 记结论。nil 表示「判断不了」,此时什么都不写。
    static func set(_ cookie: String, _ verdict: Bool?) {
        guard let verdict = verdict else { return }
        let k = key(cookie)
        if k.isEmpty { return }
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        SHKV.setString(PREF, k, (verdict ? "1" : "0") + "@" + String(ms))
    }

    /// 清掉某个账号的结论,回到「未知」(新 Cookie = 新证据;删号时清)。
    static func clear(_ cookie: String) {
        let k = key(cookie)
        if k.isEmpty { return }
        SHKV.remove(PREF, k)
    }

    /// 这份 Cookie 是否「能用」= 有会话名 且 没被证实是未登录。
    static func usable(_ cookie: String) -> Bool {
        HwCheckin.hwHasSession(cookie) && get(cookie) != false
    }

    static func clearAll() {
        SHKV.clear(PREF)
    }
}

/// 华为码道的「今日已签」本地标记。
///
/// 只记「成功」;标记里连积分一起存(命中标记时不再 ping 华为)。
/// 分桶键 = HwAccount.keyOf(cookie) 加 `hw_` 前缀 —— 与 HwAccount.id、
/// HwVerified.key 同一口径,同一账号重登(agencyID 没变)仍命中同一个桶。
/// 存储格式 `日期\u{1}消息\u{1}积分`。
enum HwTodayMark {

    private static let PREF = "signhub_hw_done"

    private static func bucket(_ cookie: String) -> String {
        let k = HwAccount.keyOf(cookie)
        return k.isEmpty ? "" : "hw_" + k
    }

    /// 今日(Asia/Shanghai)日期串。
    static func today() -> String {
        LocalEnv.today()
    }

    /// 今天是否已经签成功过。是则返回当时记录的消息,否则空串。
    static func get(_ cookie: String) -> String {
        read(cookie)?.message ?? ""
    }

    /// 同上,但连当时记下的积分一起返回;没记积分时是 -1。
    static func getWithPoints(_ cookie: String) -> (message: String, points: Int)? {
        read(cookie)
    }

    private static func read(_ cookie: String) -> (message: String, points: Int)? {
        let k = bucket(cookie)
        if k.isEmpty { return nil }
        let raw = SHKV.getString(PREF, k, "")
        if raw.isEmpty { return nil }
        let parts = raw.components(separatedBy: "\u{1}")
        if parts.count < 2 { return nil }
        if parts[0] != today() {
            // 跨日:顺手清掉,避免长期堆积
            SHKV.remove(PREF, k)
            return nil
        }
        let pts = parts.count > 2 ? (Int(parts[2]) ?? -1) : -1
        return (parts[1], pts)
    }

    /// 记一次「今天签成功了」。message 与当时的积分都存下来给界面复用。
    static func mark(_ cookie: String, _ message: String, _ amount: Int = -1) {
        let k = bucket(cookie)
        if k.isEmpty { return }
        let v = today() + "\u{1}" + message.replacingOccurrences(of: "\u{1}", with: " ")
            + "\u{1}" + String(amount)
        SHKV.setString(PREF, k, v)
    }

    /// 清掉某份 Cookie 的标记(重置凭据 / 换号时用)。
    static func clear(_ cookie: String) {
        let k = bucket(cookie)
        if k.isEmpty { return }
        SHKV.remove(PREF, k)
    }

    /// 清空所有标记。
    static func clearAll() {
        SHKV.clear(PREF)
    }
}

// ═══════════════════════════════════════════════════════════════════
// 华为码道:签到主流程(delivery → claim → confirm 三步)
// ═══════════════════════════════════════════════════════════════════

/// 华为签到的统一入口:先查今日标记再打上游,成功才写标记。
///
/// 协议三步,缺一步都不算签完:
///   GET  {HW_BASE}/v1/ops/delivery?channel=WEB   查活动(campaignId 每次实时取)
///   POST {HW_BASE}/v1/ops/claim                  {"campaignId":cid,"idempotentKey":"claim_<cid>_<ts>","channel":"WEB"}
///   POST {HW_BASE}/v1/ops/confirm                {"campaignId":cid}
///
/// 头组是硬要求:缺任何一个,华为就把请求当普通页面访问、回 SPA 的 HTML 而不是
/// JSON。`cftk` 是 CSRF 令牌,值来自 cookie `devclouddevuibjtcftk`。
enum HwCheckin {

    private static let HW_BASE = "https://devcloud.cn-north-4.huaweicloud.com/chat/PromptCenterService"
    private static let HW_HOME = "https://devcloud.cn-north-4.huaweicloud.com/chat/home"
    private static let HW_DELIVERY = "/v1/ops/delivery?channel=WEB"
    private static let HW_CLAIM = "/v1/ops/claim"
    private static let HW_CONFIRM = "/v1/ops/confirm"

    // 积分余额就在签到同域。metrics[] 来自 statistics/plugin;package/overview
    // 只提供 model_package,只打 overview 永远读不到 usageTotalPackageCredit。
    private static let HW_CHAT_BASE = "https://devcloud.cn-north-4.huaweicloud.com/chat"
    private static let HW_SNAP_STATS = "/snap-manager/v1/statistics/plugin"
    private static let HW_SNAP_OVERVIEW = "/snap-manager/v1/package/overview"
    private static let HW_CREDIT_METRIC = "usageTotalPackageCredit"

    // 旧的门户口径,仅作兜底(需要单独一份 codearts cookie)
    private static let HW_PORTAL_BASE = "https://codearts.huaweicloud.com"
    private static let HW_PORTAL_OVERVIEW = "/portal/snap-manager/v1/package/overview"
    private static let HW_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/153.0.0.0 Safari/537.36 Edg/153.0.0.0"

    // 「今天已经签过了」的两套写法都要认:复数(CONFIRMED)与单数(CONFIRM)。
    private static let HW_DONE_STATES = ["CLAIMED", "CONFIRMED", "CONSUMED", "CONFIRM", "CONSUME"]
    // 活动已结束(卖完 / 窗口关闭)。
    private static let HW_ENDED_STATES = ["SOLD_OUT", "WINDOW_ENDED"]
    // 任务型活动的 taskMode 取值。
    private static let HW_TASK_MODES = ["CONTINUOUS", "NON_CONTINUOUS"]
    // 每日签到活动的 type。USER_LOGIN 就是「每日签到领积分」本身(v2.50 纠正)。
    private static let HW_DAILY_TYPES = [
        "DAILY_CLAIM", "DAILY_CHECKIN", "DAILY_CHECK_IN", "DAILY_SIGN_IN",
        "USER_LOGIN", "USER_LOGIN_DAILY",
    ]
    // 单次最多领几个 benefit(防 claimActions 异常长时打爆上游)
    private static let HW_MAX_BENEFITS = 6
    // 事件上报端点:不发 user.login,USER_LOGIN 类活动可能一直停在「未达成」。
    private static let HW_EVENTS = "/v1/ops/events/trigger"
    private static let HW_LOGIN_EVENT = "user.login"
    // 任务型活动靠「读过」推进 taskStatus,不发 campaign.read 时 claim 是空操作。
    private static let HW_READ_EVENT = "campaign.read"
    private static let HW_TASKS = "/v1/ops/tasks/conversation"
    // confirm 之后回读状态的重试次数与间隔(码道任务状态是异步结算的)。
    private static let HW_READBACK_RETRIES = 3
    private static let HW_READBACK_GAP_MS = 1500
    private static let HW_SESSION_NAMES = ["devclouddevuibjJ_SESSION_ID", "J_SESSION_ID"]
    // CSRF 令牌的 cookie 名 —— 逐字对齐首页 HTML 硬写的那个:
    //   window['cftk_cookie_key_cf2'] = 'devclouddevuibjtcftk';
    // v2.57 及之前少写一个 j,导致 cftk 头恒空、服务端回 csrf validate fail.
    private static let HW_CFTK_COOKIE = "devclouddevuibjtcftk"
    // 兜底候选:按序找,第一个非空的胜出(老部署可能用旧写法或裸 cftk)
    private static let HW_CFTK_CANDIDATES = ["devclouddevuibjtcftk", "devclouddevuibtcftk", "cftk"]

    // 进程内 user.login 去重(对齐前端 localStorage["lastLoginReportDate"]):
    // 一次 App 生命周期内同账号同一天只发一次。
    private static let dayLock = NSLock()
    private static var hwLoginDay = ""

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    // ── 会话 / CSRF 判定 ──

    /// cookie 里是否带了华为会话标识。只代表「华为发过一份会话」,不代表「已经登录」:
    /// 华为对未登录访客也会下发匿名 J_SESSION_ID。
    static func hwHasSession(_ cookie: String) -> Bool {
        if cookie.isEmpty { return false }
        return HW_SESSION_NAMES.contains { cookie.contains("\($0)=") }
    }

    /// 门户 Cookie 里是否有真正的会话(SessionID)。
    /// 不能只看「cookie 非空」:未登录也会下发 HWWAFSESID(HAW 层),门户对未认证
    /// 请求返回 200 + 0 字节,空壳 cookie 会被误判成「会话可用」。
    static func hwHasPortalSession(_ cookie: String) -> Bool {
        if cookie.isEmpty { return false }
        for raw in cookie.split(separator: ";") {
            let name = String(raw).trimmingCharacters(in: .whitespaces)
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? ""
            if name.trimmingCharacters(in: .whitespaces) == "SessionID" { return true }
        }
        return false
    }

    static func hwHasCftk(_ cookie: String) -> Bool {
        !hwCftk(cookie).isEmpty
    }

    /// 从 cookie 串里取 CSRF 令牌(cftk 头的值)。
    /// 1. cookie 名逐字对齐(devclouddevuibjtcftk,前缀少一个 j 就取不到);
    /// 2. 值要 URL 解码(前端写时 encodeURIComponent,令牌里常含 %2B/%2F)。
    private static func hwCftk(_ cookie: String) -> String {
        if cookie.isEmpty { return "" }
        var pairs: [String: String] = [:]
        for raw in cookie.split(separator: ";") {
            let part = String(raw).trimmingCharacters(in: .whitespaces)
            guard let eq = part.firstIndex(of: "="), eq != part.startIndex else { continue }
            let k = String(part[part.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(part[part.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            pairs[k] = v
        }
        for name in HW_CFTK_CANDIDATES {
            let raw = pairs[name] ?? ""
            if raw.isEmpty { continue }
            let out = hwPctDecode(raw)
            if !out.isEmpty { return out }
        }
        return ""
    }

    /// 只解 %XX,不把 + 当空格 —— 等价 JS decodeURIComponent。
    /// URLDecoder 那类表单解码会把 + 转空格,CSRF 令牌(base64 风格)里的 +
    /// 是合法字符,一转就发错令牌。
    private static func hwPctDecode(_ s: String) -> String {
        if !s.contains("%") { return s }
        var latin1: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "%" {
                let h0 = s.index(after: i)
                if let h1 = s.index(h0, offsetBy: 1, limitedBy: s.endIndex) {
                    let hex = String(s[h0..<h1])
                    if let v = UInt8(hex, radix: 16) {
                        latin1.append(v)
                        i = h1
                        continue
                    }
                }
                latin1.append(UInt8(ascii: "%"))
                i = s.index(after: i)
            } else {
                let scalars = Array(String(c).utf8)
                if scalars.count == 1 {
                    latin1.append(scalars[0])   // ASCII / Latin-1 范围
                } else {
                    latin1.append(contentsOf: scalars) // 令牌不会走到这,兜底
                }
                i = s.index(after: i)
            }
        }
        return String(bytes: latin1, encoding: .utf8) ?? s
    }

    // ── 请求层 ──

    /// PromptCenterService(签到)的头组 —— 逐字对齐码道前端的 lo()。
    /// 漏了 x-codearts-doer-scenario-type 或把 Agent-Type 写成小写都会被网关风控打分。
    private static func hwHeaders(_ cookie: String, _ withBody: Bool) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": HW_UA,
            "Agent-Type": "PromptCenter",
            "x-language": "zh-cn",
            "language": "zh-cn",
            "X-Language": "zh-cn",
            "x-requested-with": "XMLHttpRequest",
            "x-codearts-doer-scenario-type": "web",
            "accept": "application/json, text/plain, */*",
            "referer": HW_HOME,
            "Cookie": cookie,
        ]
        let tk = hwCftk(cookie)
        if !tk.isEmpty { h["cftk"] = tk }
        if withBody { h["Content-Type"] = "application/json" }
        return h
    }

    /// 调一次华为接口。返回 (HTTP 码, 响应文本);网络异常返 (0, 错误说明)。
    private static func hwRequest(_ url: String, _ cookie: String,
                                  _ method: String = "GET", _ body: String? = nil) async -> (Int, String) {
        let headers = hwHeaders(cookie, body != nil)
        let r: SHResp
        if method == "POST" {
            r = await SHHTTP.request("POST", url, headers: headers, body: (body ?? "{}").data(using: .utf8))
        } else {
            r = await SHHTTP.get(url, headers: headers)
        }
        if r.status == 0 { return (0, r.errorText) }
        return (r.status, r.text)
    }

    private struct HwApiResult {
        var doc: JSONDict?
        var err: String
        var authFailed: Bool
    }

    /// 调一次华为接口并解析 JSON。
    /// authFailed 表示「这次失败是登录态问题」—— 结构化判据,不匹配中文文案;
    /// 网络错误(code == 0)不算 authFailed,判断不了不等于没登录。
    private static func hwApi(_ path: String, _ cookie: String,
                              _ method: String = "GET", _ body: String? = nil) async -> HwApiResult {
        var url = HW_BASE + path
        if method == "GET" {
            let sep = url.contains("?") ? "&" : "?"
            url = url + sep + "_=" + String(nowMs())
        }
        let (code, text) = await hwRequest(url, cookie, method, body)
        if code == 0 {
            return HwApiResult(doc: nil, err: text, authFailed: false)
        }
        if code == 401 || code == 403 {
            return HwApiResult(doc: nil,
                err: "华为登录态已失效（HTTP \(code)）：会话 Cookie 静置 30~60 分钟就会过期，请重新「登录华为码道」抓一次",
                authFailed: true)
        }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            return HwApiResult(doc: nil,
                err: "华为接口返回空响应（HTTP \(code)）：多半是登录态不完整",
                authFailed: true)
        }
        if !t.hasPrefix("{") && !t.hasPrefix("[") {
            return HwApiResult(doc: nil,
                err: "华为接口返回的不是 JSON（HTTP \(code)）：头组不完整或登录态失效。响应前 80 字符：\(String(t.prefix(80)))",
                authFailed: true)
        }
        guard let doc = JSONKit.parseObj(t) else {
            return HwApiResult(doc: nil,
                err: "华为接口返回的 JSON 解析失败：格式不合法（前 80 字符：\(String(t.prefix(80)))）",
                authFailed: false)
        }
        // CSRF 失败最容易误判:HTTP 200、JSON 合法、只有一句英文。翻译成人话。
        let errText = JSONKit.str(doc["error"]) + " " + JSONKit.str(doc["message"])
        if errText.lowercased().contains("csrf") {
            let tk = hwCftk(cookie)
            let why = tk.isEmpty
                ? "CSRF 令牌没取到（csrf validate fail.）：采集到的 Cookie 里没有 \(HW_CFTK_COOKIE)。华为把 CSRF 令牌放在这个 cookie 里，缺它任何写操作都会被拒。请重新「登录华为码道」采集一次；若反复出现请把这条发给我"
                : "CSRF 校验失败（csrf validate fail.）：Cookie 里的 \(HW_CFTK_COOKIE) 已失效或与会话不匹配。华为的 CSRF 令牌跟会话一起过期，请重新「登录华为码道」采集一次"
            return HwApiResult(doc: nil, err: why, authFailed: false)
        }
        return HwApiResult(doc: doc, err: "", authFailed: false)
    }

    /// 用真实业务接口确认这份 cookie 是否已登录(true/false/nil 网络异常)。
    /// 判据不是「code == 0」:code != 0 也可能是「已登录但活动下线/换轮次」。
    static func hwProbe(_ cookie: String) async -> Bool? {
        if !hwHasSession(cookie) { return false }
        if cookie.contains("agencyID=") { return true }
        let (code, text) = await hwRequest(HW_BASE + HW_DELIVERY + "&_=" + String(nowMs()), cookie)
        if code == 0 { return nil }
        if code == 401 || code == 403 { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return false }
        if !t.hasPrefix("{") { return false }
        guard let doc = JSONKit.parseObj(t) else { return false }
        return doc["code"] != nil || doc["data"] != nil || doc["message"] != nil
    }

    // ── 响应判定(逐字对齐码道前端 $s() / GPt())──

    /// 这个响应算不算成功:code 显式 0/200,或 data 非空;success 显式 false 判失败。
    /// 不能用「缺 code 就当 0」—— 码道业务失败常返回没有 code 的形状。
    private static func hwRespOk(_ doc: JSONDict?) -> Bool {
        guard let doc = doc else { return false }
        if doc["success"] != nil && !JSONKit.bool(doc["success"], true) { return false }
        if doc["code"] == nil {
            if let dv = doc["data"], !(dv is NSNull) { return true }
            return false
        }
        let code = JSONKit.int(doc["code"], -1)
        return code == 0 || code == 200
    }

    private static func hwValStr(_ v: Any?) -> String {
        guard let v = v, !(v is NSNull) else { return "null" }
        return JSONKit.str(v)
    }

    /// 把失败响应压成一句给人看的原因。
    private static func hwRespErr(_ doc: JSONDict?) -> String {
        guard let doc = doc else { return "响应为空" }
        let code: String? = doc["code"] != nil ? hwValStr(doc["code"]) : nil
        var msg = JSONKit.str(doc["message"])
        if msg.isEmpty { msg = JSONKit.str(doc["msg"]) }
        if msg.isEmpty {
            if let err = doc["error"] {
                if let eo = err as? JSONDict {
                    let m1 = JSONKit.str(eo["message"])
                    msg = m1.isEmpty ? JSONKit.str(eo["code"]) : m1
                } else if let es = err as? String {
                    msg = es
                }
            }
        }
        let msgShort = String(msg.prefix(140))
        if code == nil {
            return msgShort.isEmpty ? "业务失败（响应没有 code 字段）" : msgShort
        }
        if msgShort.isEmpty { return "code=\(code ?? "?")" }
        return "code=\(code ?? "?") \(msgShort)"
    }

    /// 这个活动还能不能领(= 已领完 / 不可再领)。对齐前端 GPt():
    /// ① 有 claimActions —— 子项还有 ELIGIBLE 就没领完,父活动 status 不可信;
    /// ② 任务型 —— taskStatus == COMPLETED 且 claimable === false;
    /// ③ 其余才回落到 status(status 会一直停在 ELIGIBLE,不能只看它)。
    private static func hwClaimed(_ camp: JSONDict?) -> Bool {
        guard let camp = camp else { return false }
        if let acts = JSONKit.arr(camp["claimActions"]), !acts.isEmpty {
            for a in acts {
                guard let ao = a as? JSONDict else { continue }
                if JSONKit.str(ao["status"]).uppercased() == "ELIGIBLE" { return false }
            }
            return true
        }
        let mode = JSONKit.str(camp["taskMode"]).uppercased()
        if HW_TASK_MODES.contains(mode) {
            return JSONKit.str(camp["taskStatus"]).uppercased() == "COMPLETED"
                && camp["claimable"] != nil && !JSONKit.bool(camp["claimable"], true)
        }
        let state = JSONKit.str(camp["status"]).uppercased()
        if state.isEmpty { return false }
        return state != "ELIGIBLE"
    }

    /// 能不能领 —— hwClaimed 的否定,外加「活动已结束」也排除。
    private static func hwClaimable(_ camp: JSONDict?) -> Bool {
        guard let camp = camp else { return false }
        if hwClaimed(camp) { return false }
        return !HW_ENDED_STATES.contains(JSONKit.str(camp["status"]).uppercased())
    }

    /// 从活动列表里挑出每日签到活动:① type 属于 HW_DAILY_TYPES 优先;
    /// ② 同优先级内优先还能领的;③ 全表唯一还能领的那个;④ campaignId == 1 老轮次。
    private static func hwFindDaily(_ items: [JSONDict]) -> JSONDict? {
        func pick(_ pool: [JSONDict]) -> JSONDict? {
            return pool.first(where: { hwClaimable($0) }) ?? pool.first
        }
        if let hit = pick(items.filter({ HW_DAILY_TYPES.contains(JSONKit.str($0["type"]).uppercased()) })) {
            return hit
        }
        let alive = items.filter { hwClaimable($0) }
        if alive.count == 1 { return alive[0] }
        if let legacy = items.first(where: { JSONKit.int($0["campaignId"], -1) == 1 }) { return legacy }
        return nil
    }

    /// 按 campaignId 取回同一个活动。回读必须按 id 定位:签完原活动变 CLAIMED,
    /// 列表里另一个同类活动仍是 ELIGIBLE,重新 hwFindDaily 会挑到别人身上。
    private static func hwFindById(_ items: [JSONDict], _ cid: Int) -> JSONDict? {
        return items.first(where: { JSONKit.int($0["campaignId"], -1) == cid })
    }

    private struct HwDelivery {
        var camp: JSONDict?
        var all: [JSONDict]
        var err: String
        var authFailed: Bool = false
    }

    /// 查活动列表(含任务进度合并)。
    private static func hwDeliveryAll(_ cookie: String) async -> HwDelivery {
        if !hwHasSession(cookie) {
            return HwDelivery(camp: nil, all: [],
                err: "未配置华为会话 Cookie（含 devclouddevuibjJ_SESSION_ID）", authFailed: true)
        }
        let r = await hwApi(HW_DELIVERY, cookie)
        guard let doc = r.doc else {
            return HwDelivery(camp: nil, all: [], err: r.err, authFailed: r.authFailed)
        }
        if !hwRespOk(doc) {
            // 业务码非 0:可能是活动下线,也可能是登录态被判无效。不当作登录态问题,
            // 免得把「活动换轮次」误记成「未登录」。
            return HwDelivery(camp: nil, all: [], err: "华为活动查询失败 \(hwRespErr(doc))", authFailed: false)
        }
        var list: [JSONDict] = []
        if let items = JSONKit.arr(JSONKit.obj(doc["data"])?["items"]) {
            for it in items {
                if let o = it as? JSONDict { list.append(o) }
            }
        }
        let tasks = await hwFetchTasks(cookie)
        hwMergeTasks(&list, tasks)
        guard let camp = hwFindDaily(list) else {
            return HwDelivery(camp: nil, all: list,
                err: "未找到每日签到活动（活动可能已下线或换轮次）", authFailed: false)
        }
        return HwDelivery(camp: camp, all: list, err: "", authFailed: false)
    }

    /// 取回任务进度(GET /v1/ops/tasks/conversation?channel=WEB),按 campaignId 建索引。
    /// 失败一律返空 —— 任务进度只是补充证据,拿不到不该阻断签到。
    private static func hwFetchTasks(_ cookie: String) async -> [String: JSONDict] {
        if !hwHasSession(cookie) { return [:] }
        let r = await hwApi(HW_TASKS + "?channel=WEB", cookie)
        guard let doc = r.doc else { return [:] }
        var data = JSONKit.arr(doc["data"]) ?? []
        if data.isEmpty, let inner = JSONKit.arr(JSONKit.obj(doc["data"])?["items"]) {
            data = inner
        }
        var out: [String: JSONDict] = [:]
        for t in data {
            guard let to = t as? JSONDict, let cid = to["campaignId"], !(cid is NSNull) else { continue }
            out[hwValStr(cid)] = to
        }
        return out
    }

    /// 把任务进度合并进活动对象(对齐前端 p_ 的字段映射)。
    /// 最后一个字段源名是 taskStatus(不是 status)—— v2.53 写错过,症状与没合并一样。
    private static func hwMergeTasks(_ items: inout [JSONDict], _ tasks: [String: JSONDict]) {
        if tasks.isEmpty { return }
        let pairs: [(String, String)] = [
            ("current", "taskCurrent"), ("threshold", "taskThreshold"),
            ("mode", "taskMode"), ("benefitStatus", "taskBenefitStatus"),
            ("needRemindToday", "taskNeedRemindToday"), ("taskStatus", "taskStatus"),
        ]
        for i in items.indices {
            guard let t = tasks[String(JSONKit.int(items[i]["campaignId"], -1))] else { continue }
            for (src, dst) in pairs where t[src] != nil {
                items[i][dst] = t[src]
            }
        }
    }

    /// 查活动列表。返回 (活动, 错误)。
    private static func hwDelivery(_ cookie: String) async -> (JSONDict?, String) {
        let d = await hwDeliveryAll(cookie)
        return (d.camp, d.err)
    }

    // ── 事件上报 ──

    /// 上报一次 user.login(码道前端每次进站都发)。不发的话 USER_LOGIN 类活动
    /// 在服务端可能一直停在「未达成」。事件失败不阻断签到。
    private static func hwTriggerLogin(_ cookie: String) async -> Bool {
        if !hwHasSession(cookie) { return false }
        let dc = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let ymd = String(format: "%04d%02d%02d", dc.year ?? 0, dc.month ?? 0, dc.day ?? 0)
        let alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
        let rand = String((0..<6).map { _ in alphabet.randomElement() ?? "a" })
        let body = JObject()
            .put("triggerEvent", HW_LOGIN_EVENT)
            .put("channel", "WEB")
            .put("idempotentKey", "login-\(ymd)-\(rand)")
            .toString()
        let r = await hwApi(HW_EVENTS, cookie, "POST", body)
        guard let doc = r.doc else { return false }
        let ok = hwRespOk(doc)
        if ok { markLoginReported(cookie) }
        return ok
    }

    /// 上报 campaign.read。idempotentKey 只由 cids 决定(排序后 join),重复发是幂等的。
    private static func hwTriggerRead(_ cookie: String, _ cids: [Int]) async -> Bool {
        if !hwHasSession(cookie) { return false }
        let ids = Array(Set(cids.filter { $0 >= 0 })).sorted()
        if ids.isEmpty { return false }
        let body = JObject()
            .put("triggerEvent", HW_READ_EVENT)
            .put("readCampaignIds", ids)
            .put("idempotentKey", "read_" + ids.map { String($0) }.joined(separator: "_"))
            .put("channel", "WEB")
            .toString()
        let r = await hwApi(HW_EVENTS, cookie, "POST", body)
        return hwRespOk(r.doc)
    }

    private static func loginReportedToday(_ cookie: String) -> Bool {
        dayLock.lock(); defer { dayLock.unlock() }
        return hwLoginDay == LocalEnv.today() + "|" + HwAccount.keyOf(cookie)
    }

    private static func markLoginReported(_ cookie: String) {
        dayLock.lock(); defer { dayLock.unlock() }
        hwLoginDay = LocalEnv.today() + "|" + HwAccount.keyOf(cookie)
    }

    // ── 积分余额 ──

    /// 从 metrics[] 里挑出积分那一项(name == usageTotalPackageCredit)并解包。
    /// 其余 metrics 是 token 包,混用会把 token 数当成积分显示。
    private static func hwCreditFromMetrics(_ metrics: [Any]?) -> Int {
        guard let metrics = metrics else { return -1 }
        for m in metrics {
            guard let o = m as? JSONDict else { continue }
            if JSONKit.str(o["name"]).trimmingCharacters(in: .whitespaces) != HW_CREDIT_METRIC { continue }
            guard o["package_credit_remain"] != nil else { return -1 }
            let v = JSONKit.dbl(o["package_credit_remain"], Double.nan)
            if v.isNaN || v.isInfinite { return -1 }
            return Int(Swift.max(Swift.min(v, 1_000_000_000.0), -1_000_000_000.0))
        }
        return -1
    }

    /// 读码道积分余额。主路径在签到同域 statistics/plugin(不能只打 package/overview,
    /// 那个响应里没有 metrics 字段);拿不到再降级到 codearts 门户(另一份 cookie)。
    /// 读不到返 -1(前端显示「—」),绝不返 0 —— 0 是「真的用完了」。
    static func held(_ cookie: String, _ portalCookie: String = "") async -> Int {
        if !hwHasSession(cookie) { return -1 }
        let cftk = hwCftk(cookie)
        for path in [HW_SNAP_STATS, HW_SNAP_OVERVIEW] {
            // 头组用 /snap-manager/* 那套,不能带 agent-type: PromptCenter(签到接口专用)。
            var h: [String: String] = [
                "User-Agent": HW_UA,
                "language": "zh-cn",
                "x-language": "zh-cn",
                "X-Language": "zh-cn",
                "x-requested-with": "XMLHttpRequest",
                "x-codearts-doer-scenario-type": "web",
                "accept": "application/json, text/plain, */*",
                "referer": HW_HOME,
                "Cookie": cookie,
            ]
            if !cftk.isEmpty { h["cftk"] = cftk }
            let url = HW_CHAT_BASE + path + "?_=" + String(nowMs())
            let r = await SHHTTP.get(url, headers: h, timeout: 30)
            if r.isOK {
                let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasPrefix("{"), let doc = JSONKit.parseObj(t) {
                    let v = hwCreditFromMetrics(JSONKit.arr(doc["metrics"]))
                    if v >= 0 { return v }
                }
            }
        }
        // 兜底:codearts 门户(另一份 cookie)
        if hwHasPortalSession(portalCookie) {
            if let pkg = await hwCreditPortal(portalCookie) {
                if pkg["package_credit_remain"] != nil {
                    let v = JSONKit.dbl(pkg["package_credit_remain"], -1.0)
                    if !v.isNaN && v >= 0 { return Int(v) }
                }
            }
        }
        return -1
    }

    /// 旧的门户口径(codearts 域,需要单独的 SessionID cookie)。仅作兜底。
    private static func hwCreditPortal(_ portalCookie: String) async -> JSONDict? {
        let url = HW_PORTAL_BASE + HW_PORTAL_OVERVIEW + "?_=" + String(nowMs())
        let h: [String: String] = [
            "User-Agent": HW_UA,
            "x-requested-with": "XMLHttpRequest",
            "accept": "application/json, text/plain, */*",
            "referer": HW_PORTAL_BASE + "/portal/settings/personal-usage?locale=zh-cn",
            "Cookie": portalCookie,
        ]
        let r = await SHHTTP.get(url, headers: h, timeout: 30)
        if !r.isOK { return nil }
        let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.hasPrefix("{") { return nil }
        return JSONKit.obj(JSONKit.parseObj(t)?["all_credit_package"])
    }

    // ── 单次签到(LocalCheckin.huawei)+ 统一入口(HwCheckin.run)──

    /// 华为码道签到主体(delivery → 事件上报 → claim → confirm → 回读)。
    static func huawei(_ cookie: String, _ portalCookie: String = "") async -> CheckinResult {
        if !hwHasSession(cookie) {
            return CheckinResult("huawei", "fail",
                "缺少华为会话 Cookie：点「登录华为码道」在站内登录一次即可自动采集（Cookie 含 devclouddevuibjJ_SESSION_ID）",
                "")
        }
        let d0 = await hwDeliveryAll(cookie)
        guard var camp = d0.camp else {
            // authFailed 透传:空响应 / 非 JSON / 401 都属于登录态问题,
            // 上层据此把账号记成「未登录」,不靠匹配中文文案。
            return CheckinResult(provider: "huawei", status: "fail",
                message: d0.err, authFailed: d0.authFailed)
        }
        // ── 进站第一件事:无条件上报 user.login(对齐前端 a7t())──
        // 前端只靠 localStorage 日期去重,不看活动状态。事件刚上报活动状态可能刚变,
        // (尤其 USER_LOGIN 类)要重查一次。
        var loginOk = false
        if !loginReportedToday(cookie) {
            loginOk = await hwTriggerLogin(cookie)
            if loginOk {
                let (c2, _) = await hwDelivery(cookie)
                if let c2 = c2 { camp = c2 }
            }
        }
        // 紧接着补 campaign.read(对齐前端 RedDot 的 markRead)。
        let rcid = JSONKit.int(camp["campaignId"], -1)
        if rcid >= 0 {
            _ = await hwTriggerRead(cookie, [rcid])
        }
        let cid = JSONKit.int(camp["campaignId"], -1)
        if cid < 0 {
            return CheckinResult("huawei", "fail", "每日签到活动缺少 campaignId，无法领取", "")
        }
        let amount = JSONKit.dbl(camp["benefitAmount"], 0.0)
        let unit = JSONKit.str(camp["benefitUnit"], "CREDIT")
        let unitCn = unit == "CREDIT" ? "积分" : unit
        let state = JSONKit.str(camp["status"]).uppercased()

        // 「今天还能不能领」只信 hwClaimed()(对齐前端 GPt()),不看裸 status。
        if hwClaimed(camp) {
            let heldNow = await held(cookie, portalCookie)
            let amtTxt = amount > 0 ? String(Int(amount)) : "?"
            return CheckinResult("huawei", "already", "今日已签到（\(amtTxt) \(unitCn)）", "", heldNow)
        }
        if !hwClaimable(camp) {
            // 任务型活动且任务没达成时,claim 是空操作(服务端 200 但什么都不改)。
            let mode = JSONKit.str(camp["taskMode"]).uppercased()
            let tstat = JSONKit.str(camp["taskStatus"]).uppercased()
            if HW_TASK_MODES.contains(mode) && tstat != "COMPLETED" {
                return CheckinResult("huawei", "fail",
                    "码道的任务还没达成（taskStatus=\(tstat.isEmpty ? "-" : tstat)，taskMode=\(mode)，"
                        + "进度 \(hwValStr(camp["taskCurrent"]))/\(hwValStr(camp["taskThreshold"]))）。"
                        + "这一项要先在码道客户端或网页里完成任务动作才能领；"
                        + "软件已经把能做的（登录事件上报）都发了，"
                        + "若你在客户端里已经做过任务，隔几分钟再试一次", "")
            }
            return CheckinResult("huawei", "fail",
                "签到活动当前不可领取（status=\(state.isEmpty ? "?" : state) "
                    + "taskStatus=\(JSONKit.str(camp["taskStatus"], "-")) "
                    + "claimable=\(hwValStr(camp["claimable"]))）", "")
        }

        let ts = nowMs()

        // 领取目标:有 claimActions 的活动必须逐个 benefit 领(前端 b(O,V) 同款,
        // idempotentKey 形如 claim-<cid>-<bid>-<ts>);没有就整活动领一次。
        var targets: [Int] = []
        if let acts = JSONKit.arr(camp["claimActions"]) {
            for a in acts {
                guard let ao = a as? JSONDict, ao["benefitId"] != nil else { continue }
                let bid = JSONKit.int(ao["benefitId"], -1)
                if bid < 0 { continue }
                let st = JSONKit.str(ao["status"]).uppercased()
                if !st.isEmpty && st != "ELIGIBLE" { continue }
                targets.append(bid)
                if targets.count >= HW_MAX_BENEFITS { break }
            }
        }

        if !targets.isEmpty {
            for bid in targets {
                let body = JObject()
                    .put("campaignId", cid)
                    .put("idempotentKey", "claim_\(cid)_\(bid)_\(ts)")
                    .put("channel", "WEB")
                    .put("benefitId", bid)
                    .toString()
                let r = await hwApi(HW_CLAIM, cookie, "POST", body)
                guard let d = r.doc else {
                    return CheckinResult(provider: "huawei", status: "fail",
                        message: "领取失败（benefitId=\(bid)）：\(r.err)", authFailed: r.authFailed)
                }
                if !hwRespOk(d) {
                    return CheckinResult("huawei", "fail",
                        "领取失败 \(hwRespErr(d))（benefitId=\(bid)）", "")
                }
            }
        } else {
            let claimBody = JObject()
                .put("campaignId", cid)
                .put("idempotentKey", "claim_\(cid)_\(ts)")
                .put("channel", "WEB")
                .toString()
            let r = await hwApi(HW_CLAIM, cookie, "POST", claimBody)
            guard let cDoc = r.doc else {
                return CheckinResult(provider: "huawei", status: "fail",
                    message: "领取失败：\(r.err)", authFailed: r.authFailed)
            }
            if !hwRespOk(cDoc) {
                return CheckinResult("huawei", "fail", "领取失败 \(hwRespErr(cDoc))", "")
            }
        }

        let fr = await hwApi(HW_CONFIRM, cookie, "POST",
            JObject().put("campaignId", cid).toString())
        guard let fDoc = fr.doc else {
            // claim 成功但 confirm 失败:按协议「少 confirm 不算签完」→ 报 fail,
            // 下次自动补确认。
            return CheckinResult(provider: "huawei", status: "fail",
                message: "已领取但确认失败（下次会自动补确认）：\(fr.err)", authFailed: fr.authFailed)
        }
        if !hwRespOk(fDoc) {
            return CheckinResult("huawei", "fail", "签到确认失败 \(hwRespErr(fDoc))", "")
        }

        // 只信回读:confirm 之后重新查一次,状态真的翻转了才算成功。
        // 状态没翻就报 fail、不写今日标记 —— 否则会出现「软件显示已签到、
        // 码道客户端里还能领」的假成功。回读带重试(任务状态异步结算),
        // 第一次重试之间再补一次 user.login(幂等)。
        var d2 = await hwDeliveryAll(cookie)
        var same = hwFindById(d2.all, cid)
        var state2 = ""
        if let s = same {
            state2 = JSONKit.str(s["status"])
        } else if let c = d2.camp {
            state2 = JSONKit.str(c["status"])
        }
        state2 = state2.uppercased()
        var attempt = 0
        while attempt < HW_READBACK_RETRIES {
            if same != nil && hwClaimed(same) { break }
            if same == nil && HW_DONE_STATES.contains(state2) { break }
            if attempt >= HW_READBACK_RETRIES - 1 { break }
            try? await Task.sleep(nanoseconds: UInt64(HW_READBACK_GAP_MS) * 1_000_000)
            if attempt == 0 && !loginOk {
                _ = await hwTriggerLogin(cookie)
            }
            d2 = await hwDeliveryAll(cookie)
            same = hwFindById(d2.all, cid)
            state2 = ""
            if let s = same {
                state2 = JSONKit.str(s["status"])
            } else if let c = d2.camp {
                state2 = JSONKit.str(c["status"])
            }
            state2 = state2.uppercased()
            attempt += 1
        }
        let heldNow = await held(cookie, portalCookie)
        let gained = amount > 0 ? "+\(Int(amount))" : ""
        // 成功判据同 hwClaimed():不能只看 status。
        if let s = same, hwClaimed(s) {
            return CheckinResult("huawei", "success", "签到成功 \(gained)\(unitCn)", gained, heldNow)
        }
        if same == nil && HW_DONE_STATES.contains(state2) {
            return CheckinResult("huawei", "success", "签到成功 \(gained)\(unitCn)", gained, heldNow)
        }
        if !d2.err.isEmpty {
            return CheckinResult(provider: "huawei", status: "fail",
                message: "领取与确认都返回成功，但回读失败无法证实：\(String(d2.err.prefix(80)))",
                authFailed: d2.authFailed)
        }
        var pending = 0
        if let s = same, let acts2 = JSONKit.arr(s["claimActions"]) {
            for a in acts2 {
                if let ao = a as? JSONDict, JSONKit.str(ao["status"]).uppercased() == "ELIGIBLE" {
                    pending += 1
                }
            }
        }
        let sameTaskStatus = same != nil ? JSONKit.str(same!["taskStatus"], "-") : "-"
        return CheckinResult("huawei", "fail",
            "领取接口返回成功，但活动仍未翻状态（status=\(state2.isEmpty ? "未知" : state2)，"
                + "还有 \(pending) 个可领子项，taskStatus=\(sameTaskStatus) "
                + "claimable=\(hwValStr(same?["claimable"]))）。"
                + "活动 type=\(JSONKit.str(camp["type"], "?"))、campaignId=\(cid)。"
                + "若反复出现请把这条发给我", "")
    }

    /// 单次签到尝试(不含静默重登)。原 run 的主体,抽出来供重登前后各调一次。
    private static func once(_ cookie: String, _ portalCookie: String) async -> CheckinResult {
        if !hwHasSession(cookie) {
            return CheckinResult("huawei", "fail",
                "缺少华为会话 Cookie：点「登录华为码道」在站内登录一次即可自动采集（Cookie 含 devclouddevuibjJ_SESSION_ID）",
                "")
        }
        // 今日已签成功过 → 直接返回 already,不再 ping 华为(会话静置 30~60 分钟就失效,
        // 重复 ping 只会把「已签到」误报成「登录态过期」)。积分用标记里存的那份。
        if let marked = HwTodayMark.getWithPoints(cookie), !marked.message.isEmpty {
            var pts = marked.points
            if pts < 0 {
                pts = await held(cookie, portalCookie)
            }
            return CheckinResult("huawei", "already", marked.message, "", pts)
        }
        let r = await huawei(cookie, portalCookie)
        if r.status == "success" || r.status == "already" {
            HwTodayMark.mark(cookie, r.message, r.totalPoints)
            // 能签成功就是「这份 Cookie 确实登录了」的最强证据,顺手固化就绪结论。
            HwVerified.set(cookie, true)
        } else if r.authFailed {
            // 明确的登录态错误 → 记成「未就绪」。结构化判据(CheckinResult.authFailed),
            // 不依赖文案措辞;网络错误不算,判断不了不等于没登录。
            HwVerified.set(cookie, false)
        }
        return r
    }

    /// 签一次华为码道(统一入口):先查今日标记再打上游;明确判定为登录态问题
    /// (authFailed 或压根没有会话名)时走 HwRenew 静默重登,救回来再签一次。
    ///
    /// 不在这里判断「cookie 快过期」:SESSION_ID 没有 Expires(Session 级),无从得知。
    /// 网络错误(authFailed == false 且 status 是 fail)不触发重登。
    static func run(_ cookie: String, _ portalCookie: String = "", _ authCookie: String = "",
                    onRenewed: ((HwRenew.Renewed) -> Void)? = nil) async -> CheckinResult {
        let first = await once(cookie, portalCookie)
        // 已经签成了、或者只是网络错误 → 不重登
        if first.status == "success" || first.status == "already" { return first }
        let needRenew = first.authFailed || !hwHasSession(cookie)
        if !needRenew { return first }
        guard let fresh = await HwRenew.renew(cookie, authCookie, portalCookie) else { return first }
        // 先落盘再重签:即使这一轮签到仍失败,新 Cookie 也是有效资产。
        onRenewed?(fresh)
        // 新会话刚建立,旧的就绪结论必须清掉(按 identityOf 分桶,agencyID 未变 → 同一个桶)。
        // HwTodayMark 不清,这是有意的:它只在 success/already 时写,标记存在就代表
        // 「今天真的签成功过」,once(fresh.cookie) 命中它返回 already 正是正确语义。
        HwVerified.clear(fresh.cookie)
        let portal = fresh.portalCookie.trimmingCharacters(in: .whitespaces).isEmpty
            ? portalCookie : fresh.portalCookie
        var second = await once(fresh.cookie, portal)
        // 新 Cookie 是「确实登录了」的强证据,无论签到结果如何都记 true。
        HwVerified.set(fresh.cookie, true)
        if second.status == "success" || second.status == "already" {
            second.message += "（已自动续期登录态）"
        } else {
            // 续期成功但签到仍失败:把真实原因带出去,别用「登录已失效」误导用户。
            second.message += "（登录态已自动续期，但签到仍失败）"
        }
        return second
    }
}

// ═══════════════════════════════════════════════════════════════════
// 智谱清言(chatglm.cn)
// ═══════════════════════════════════════════════════════════════════

/// 智谱清言每日签到 —— 纯 HTTP,不需要 WebView。
///
/// 签名可以本地算:`X-Sign = md5("<ts>-<nonce>-<APP_SECRET>")`,nonce 是 16 字节
/// 随机数的 hex(32 字符)。**时间戳必须先做校验位替换**:13 位串的倒数第二位换成
/// `(各位数字之和 − 倒数第二位) % 10`,再拿改写后的串参与 md5;直接发原样毫秒串
/// 签名永远不对(服务端回 401 40102,极具误导性)。
///
/// 登录判据必须看 JWT 里的 `is_guest`:游客态也会拿到一整套完整 token。
/// hasSession = refresh token 存在 且 不是游客。
///
/// 错误码语义(实测,别混):
///   · `400 + 40003` = 缺 Authorization 头;
///   · `401 + 40102` = Bearer token 无效 / 过期;
///   · `401 + 40103` = token 有效但是游客;
///   · `400 + 40001` = 缺签名头。
enum ZhipuCheckin {

    private static let BASE = "https://chatglm.cn"

    private static let P_CHECKIN = "/chatglm/member-api/member/daily_login_score"
    private static let P_MEMBER = "/chatglm/member-api/member/member_info"
    private static let P_REFRESH = "/chatglm/user-api/user/refresh"

    /// 桌面端 JS 里的明文常量。上游换版本时这里要跟着换(换了签名会全 401)。
    private static let APP_SECRET = "8a1317a7468aa3ad86e997d08f3f31cb"

    private static let APP_VERSION = "2.0.7"

    /// 签到结果码:今日已领(幂等,可以盲调,不会重复发分)。
    private static let ST_ALREADY = 10001

    /// 网络层失败(Kotlin 侧异常冒泡成「网络错误」;这里显式抛出再在上层接住)。
    private struct NetErr: Error { let text: String }

    // ── Cookie / token 解析 ──

    /// `a=1; b=2` → map。名字大小写敏感,值原样。
    static func parseCookie(_ cookie: String) -> [String: String] {
        var out: [String: String] = [:]
        for seg in cookie.split(separator: ";") {
            let s = String(seg)
            guard let i = s.firstIndex(of: "="), i != s.startIndex else { continue }
            let k = String(s[s.startIndex..<i]).trimmingCharacters(in: .whitespaces)
            let v = String(s[s.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !v.isEmpty { out[k] = v }
        }
        return out
    }

    static func accessToken(_ cookie: String) -> String {
        parseCookie(cookie)["chatglm_token"] ?? ""
    }

    static func refreshToken(_ cookie: String) -> String {
        parseCookie(cookie)["chatglm_refresh_token"] ?? ""
    }

    /// 把 Cookie 里的 chatglm_refresh_token 换成 newRt,其余键值原样保留。
    /// 找不到该键就追加一条 —— 上游改行为时宁可多一个键,也不能让新 refresh 丢失。
    static func withRefreshToken(_ cookie: String, _ newRt: String) -> String {
        if newRt.trimmingCharacters(in: .whitespaces).isEmpty { return cookie }
        var parts = cookie.split(separator: ";")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var hit = false
        for i in parts.indices {
            let seg = parts[i]
            guard let eq = seg.firstIndex(of: "="), eq != seg.startIndex else { continue }
            if String(seg[seg.startIndex..<eq]).trimmingCharacters(in: .whitespaces) == "chatglm_refresh_token" {
                parts[i] = "chatglm_refresh_token=\(newRt)"
                hit = true
                break
            }
        }
        if !hit { parts.append("chatglm_refresh_token=\(newRt)") }
        return parts.joined(separator: "; ")
    }

    /// JWT 的 payload;解不开返回 nil。
    static func jwtPayload(_ token: String) -> JSONDict? {
        let parts = token.split(separator: ".")
        if parts.count < 2 { return nil }
        var p = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while p.count % 4 != 0 { p += "=" }
        guard let raw = Data(base64Encoded: p) else { return nil }
        guard let s = String(data: raw, encoding: .utf8) else { return nil }
        return JSONKit.parseObj(s)
    }

    /// 这份 Cookie 是否代表「真的登录了」:refresh token 存在 且 JWT 里 is_guest != true。
    /// 游客态也有完整 token,只判存在会把游客认成已登录。
    static func hasSession(_ cookie: String) -> Bool {
        let rt = refreshToken(cookie)
        if rt.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        guard let o = jwtPayload(rt) else { return false }
        if JSONKit.bool(o["is_guest"], false) { return false }
        // 有的版本把 is_guest 写成 0/1 而不是布尔
        if JSONKit.int(o["is_guest"], 0) == 1 { return false }
        return true
    }

    /// JWT 里的 uid(uid 优先,兜底 sub / user_id / userId);取不到返回空串。
    static func uidOf(_ cookie: String) -> String {
        for tok in [accessToken(cookie), refreshToken(cookie)] {
            if tok.isEmpty { continue }
            guard let o = jwtPayload(tok) else { continue }
            for k in ["uid", "sub", "user_id", "userId"] {
                let v = JSONKit.str(o[k])
                if !v.isEmpty && v != "null" { return v }
            }
        }
        return ""
    }

    /// 设备号:JWT 里的 device_id → 用户显式填的 → 按 uid 派生的稳定 32 位 hex。
    /// 服务端只校验 token 里那个 device_id,自己编一个反而和 token 对不上。
    static func deviceIdOf(_ cookie: String, _ fallback: String = "") -> String {
        for tok in [accessToken(cookie), refreshToken(cookie)] {
            if tok.isEmpty { continue }
            let v = jwtPayload(tok).map { JSONKit.str($0["device_id"]) } ?? ""
            if !v.isEmpty && v != "null" { return v }
        }
        if !fallback.trimmingCharacters(in: .whitespaces).isEmpty { return fallback }
        let uid = uidOf(cookie)
        if !uid.isEmpty { return md5("chatglm-device-\(uid)") }
        return md5("chatglm-device-" + String(cookie.prefix(64)))
    }

    // ── 签名 ──

    /// 13 位毫秒串 → 把倒数第二位换成校验位 (各位数字之和 − 倒数第二位) % 10。
    /// 复刻上游桌面端 j()。不这么改写,X-Sign 一定对不上。
    private static func signedTimestamp(_ nowMsValue: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        let raw = String(nowMsValue)
        if raw.count < 3 { return raw }
        let digits = raw.compactMap { $0.wholeNumberValue }
        if digits.count != raw.count { return raw } // 时间戳全为数字,防御性兜底
        let sum = digits.reduce(0, +) - digits[digits.count - 2]
        let check = sum % 10
        return String(raw.prefix(raw.count - 2)) + String(check) + String(raw.suffix(1))
    }

    private static func nonce() -> String {
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &b)
        return b.map { String(format: "%02x", $0) }.joined()
    }

    private static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 一组签名头(不含 Authorization,由调用方按用途追加 access / refresh token)。
    private static func signHeaders(_ deviceId: String) -> [String: String] {
        let ts = signedTimestamp()
        let nc = nonce()
        return [
            "Content-Type": "application/json",
            "App-Name": "chatglm",
            "X-App-Platform": "pc",
            "X-App-Version": APP_VERSION,
            "X-Device-Id": deviceId,
            "X-Timestamp": ts,
            "X-Nonce": nc,
            "X-Sign": md5("\(ts)-\(nc)-\(APP_SECRET)"),
        ]
    }

    private static func post(_ url: String, _ headers: [String: String], _ body: String) async -> (Int, String) {
        let r = await SHHTTP.request("POST", url, headers: headers, body: body.data(using: .utf8), timeout: 40)
        return (r.status, r.text)
    }

    private static func get(_ url: String, _ headers: [String: String]) async -> (Int, String) {
        let r = await SHHTTP.get(url, headers: headers, timeout: 40)
        return (r.status, r.text)
    }

    private static func parse(_ text: String) -> JSONDict {
        JSONKit.parseObj(text) ?? ["status": -1, "message": String(text.prefix(300))]
    }

    /// 用 refresh token 换一枚新的 access token。
    /// 实测 refresh 不轮换(同一个 refresh token 反复刷都 200,旧值可复用)。
    /// 成功返回 (access, refresh, isGuest);网络层失败抛 NetErr(对齐 Kotlin 异常冒泡)。
    private static func refresh(_ refreshTok: String, _ deviceId: String) async throws -> (access: String, newRt: String, isGuest: Bool)? {
        var h = signHeaders(deviceId)
        h["Authorization"] = "Bearer \(refreshTok)"
        let (code, text) = await post(BASE + P_REFRESH, h, "{}")
        if code == 0 { throw NetErr(text: text) }
        if code != 200 { return nil }
        let doc = parse(text)
        if JSONKit.int(doc["status"], -1) != 0 { return nil }
        guard let res = doc["result"] as? JSONDict else { return nil }
        let access = JSONKit.str(res["access_token"])
        if access.isEmpty { return nil }
        let rt2 = JSONKit.str(res["refresh_token"])
        return (access, rt2.isEmpty ? refreshTok : rt2, JSONKit.bool(res["is_guest"], false))
    }

    /// 读余额(left_score 是 1/100 精度)。读不到返回 -1(界面显示「—」,绝不返 0)。
    private static func memberScore(_ access: String, _ deviceId: String) async -> Int {
        var h = signHeaders(deviceId)
        h["Authorization"] = "Bearer \(access)"
        let (code, text) = await get(BASE + P_MEMBER, h)
        if code != 200 { return -1 }
        let doc = parse(text)
        if JSONKit.int(doc["status"], -1) != 0 { return -1 }
        let res = (doc["result"] as? JSONDict) ?? doc
        let raw: Double
        if let v = res["left_score"] {
            if let n = v as? NSNumber {
                raw = n.doubleValue
            } else if let s = v as? String {
                raw = Double(s) ?? -1.0
            } else {
                raw = -1.0
            }
        } else {
            raw = -1.0
        }
        if raw < 0 { return -1 }
        return Int((raw / 100.0).rounded())
    }

    /// 签到响应里能读到的「本次得分」,读不到返回 0(不当成错误)。
    private static func earnedOf(_ doc: JSONDict) -> Int {
        guard let res = doc["result"] as? JSONDict else { return 0 }
        for k in ["score", "reward", "add_score", "gain", "points"] {
            guard let v = res[k] else { continue }
            if let n = v as? NSNumber {
                if n.intValue > 0 { return n.intValue }
            } else if let s = v as? String {
                if let i = Int(s), i > 0 { return i }
            }
        }
        return 0
    }

    /// 签到。顺序:refresh 换新 access → 打 daily_login_score → 再读一次余额。
    /// access token 只有约 24 小时,所以每次签到前都无条件 refresh 一次;
    /// 每次只发 1 个写请求(签到幂等,重复调用返回 10001 不会重复发分)。
    /// onRenewedRT:refresh 若真的下发了新的 refresh_token,回调通知调用方回写
    /// zpCookie(上游目前不轮换,这条路径平时不触发;一旦轮换,不回写就是静默退化)。
    static func run(_ cookie: String, _ deviceId: String,
                    onRenewedRT: ((String) -> Void)? = nil) async -> CheckinResult {
        let rt = refreshToken(cookie)
        if rt.trimmingCharacters(in: .whitespaces).isEmpty {
            return CheckinResult("zhipu", "fail",
                "缺少凭据：请点「登录智谱清言」，在站内登录一次即可自动采集 Cookie")
        }
        if !hasSession(cookie) {
            return CheckinResult(provider: "zhipu", status: "fail",
                message: "这份 Cookie 是游客态（JWT 里 is_guest=true）：请重新登录一次，"
                    + "游客也能拿到完整 token，光看「有 token」判断不了",
                authFailed: true)
        }
        let deid = deviceIdOf(cookie, deviceId)
        do {
            guard let fresh = try await refresh(rt, deid) else {
                return CheckinResult(provider: "zhipu", status: "fail",
                    message: "refresh token 已失效或过期：请重新登录智谱清言采集一份新的 Cookie",
                    authFailed: true)
            }
            let (access, newRt, isGuest) = fresh
            // 新 refresh 一旦真的变了就必须回写,否则下一次还在用旧的换 access。
            if !newRt.isEmpty && newRt != rt {
                onRenewedRT?(newRt)
            }
            if isGuest {
                return CheckinResult(provider: "zhipu", status: "fail",
                    message: "登录态已失效（refresh 后仍是游客）：请重新登录一次",
                    authFailed: true)
            }

            var h = signHeaders(deid)
            h["Authorization"] = "Bearer \(access)"
            let (code, text) = await post(BASE + P_CHECKIN, h, "{}")
            let doc = parse(text)
            let st = JSONKit.int(doc["status"], -1)

            // 余额只在「这次真签成」之后才读,失败路径不打 member_info(限流敏感)。
            if code != 200 {
                let hint: String
                switch st {
                case 40003: hint = "缺 Authorization 头（内部错误，请反馈）"
                case 40102: hint = "access token 无效：请重新登录"
                case 40103: hint = "token 有效但是游客态：请重新登录"
                case 40001: hint = "签名头缺失（内部错误，请反馈）"
                default:
                    if let m = doc["message"], !(m is NSNull) {
                        hint = JSONKit.str(m)
                    } else {
                        hint = String(text.prefix(120))
                    }
                }
                return CheckinResult(provider: "zhipu", status: "fail",
                    message: "签到失败：\(hint)",
                    authFailed: st == 40102 || st == 40103)
            }

            switch st {
            case ST_ALREADY:
                let score = await memberScore(access, deid)
                return CheckinResult("zhipu", "already", "今日已签到（之前领过了）", "", score)
            case 0, 10000:
                let gained = earnedOf(doc)
                let score = await memberScore(access, deid)
                return CheckinResult("zhipu", "success",
                    gained > 0 ? "签到成功 +\(gained) 积分" : "签到成功",
                    gained > 0 ? "+\(gained)" : "",
                    score)
            default:
                let m = JSONKit.str(doc["message"])
                let msg = "签到未成功（status=\(st) \(m)）".trimmingCharacters(in: .whitespacesAndNewlines)
                return CheckinResult("zhipu", "fail", msg)
            }
        } catch let e as NetErr {
            return CheckinResult("zhipu", "fail", e.text)
        } catch {
            return CheckinResult("zhipu", "fail", "网络错误：\(error.localizedDescription)")
        }
    }

    /// 只读探测(refreshTotals 用):登录态是否可用 + 当前积分(memberScore/100)。
    /// 返回 {"ok":bool, "total":Int?, "message":String};不发写请求。
    static func probe(_ cookie: String, _ explicitDevice: String = "") async -> JSONDict? {
        let out = JObject()
        out.put("key", "zhipu")
        if cookie.trimmingCharacters(in: .whitespaces).isEmpty {
            out.put("ok", false).put("message", "未填写 Cookie")
            return out.asDict
        }
        if !hasSession(cookie) {
            out.put("ok", false).put("message", "游客态 Cookie（is_guest=true），请重新登录")
            return out.asDict
        }
        let deid = deviceIdOf(cookie, explicitDevice)
        do {
            guard let fresh = try await refresh(refreshToken(cookie), deid) else {
                out.put("ok", false).put("message", "refresh token 已失效，请重新登录")
                return out.asDict
            }
            if fresh.isGuest {
                out.put("ok", false).put("message", "refresh 后仍是游客，请重新登录")
                return out.asDict
            }
            let score = await memberScore(fresh.access, deid)
            out.put("ok", true).put("total", score)
            out.put("message", score >= 0 ? "累计 \(score) 积分" : "已登录（积分读取失败）")
            return out.asDict
        } catch {
            out.put("ok", false).put("message", "网络错误：\(error.localizedDescription)")
            return out.asDict
        }
    }
}

// ═══════════════════════════════════════════════════════════════════
// 百度千帆 / 百度搭子(DuMate)
// ═══════════════════════════════════════════════════════════════════

/// 百度千帆 / 百度搭子(DuMate)每日登录奖励 —— 纯 HTTP + 采集到的整串 Cookie。
///
/// 接口(两个,都是 /api/dumate/points/):
///   GET  /api/dumate/points/loginBonusInfo  查状态(result.hasIssued / totalPoints / signInDays)
///   POST /api/dumate/points/loginBonus      领取
///
/// 鉴权:Cookie + CSRF 头,缺一不可。csrftoken 头 = bce-user-info 的值去掉外层引号;
/// Origin / Referer 必须是 https://console.bce.baidu.com。
///
/// 未认证时的表现很有欺骗性:HTTP 200,但 body 是登录页 HTML,或
/// {"success":false,"message":{"redirect":"https://login.bce.baidu.com?..."}}。
/// 判据必须是「body 能解析成 JSON 且 success 为真」,不能只看状态码。
///
/// `result` 可能是布尔 true(已发奖、无数额)—— 必须防,不然「成功领取 1 积分」。
enum DumateCheckin {

    static let ENABLED = true

    private static let HOST = "https://console.bce.baidu.com"

    private static let P_INFO = "/api/dumate/points/loginBonusInfo"
    private static let P_CLAIM = "/api/dumate/points/loginBonus"

    private static let CSRF_COOKIE = "bce-user-info"

    // ── Cookie 解析 ──

    static func parseCookie(_ cookie: String) -> [String: String] {
        var out: [String: String] = [:]
        for seg in cookie.split(separator: ";") {
            let s = String(seg)
            guard let i = s.firstIndex(of: "="), i != s.startIndex else { continue }
            let k = String(s[s.startIndex..<i]).trimmingCharacters(in: .whitespaces)
            let v = String(s[s.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !v.isEmpty { out[k] = v }
        }
        return out
    }

    /// CSRF 令牌:bce-user-info 的值,去掉外层成对引号(WebView 里常带 ")。
    static func csrfOf(_ cookie: String) -> String {
        guard let v = parseCookie(cookie)[CSRF_COOKIE] else { return "" }
        let t = v.trimmingCharacters(in: .whitespaces)
        if t.count >= 2 && t.hasPrefix("\"") && t.hasSuffix("\"") {
            return String(t.dropFirst().dropLast())
        }
        return t
    }

    /// 这份 Cookie 是否真的登录了:BDUSS 存在 且 bce-user-info 存在。
    /// 游客态两个都没有(实测),不会把游客认成已登录。
    static func hasSession(_ cookie: String) -> Bool {
        let m = parseCookie(cookie)
        return !(m["BDUSS"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            && !(m[CSRF_COOKIE] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 账号身份:优先 bce-user-info,兜底取 BDUSS 前缀。
    static func identityOf(_ cookie: String) -> String {
        let csrf = csrfOf(cookie)
        if !csrf.isEmpty { return csrf }
        let bd = parseCookie(cookie)["BDUSS"] ?? ""
        return String(bd.prefix(24))
    }

    // ── 请求 ──

    private static func headers(_ cookie: String) -> [String: String] {
        [
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": HOST,
            "Referer": HOST + "/",
            "Cookie": cookie,
            "csrftoken": csrfOf(cookie),
        ]
    }

    private static func get(_ url: String, _ h: [String: String]) async -> (Int, String) {
        let r = await SHHTTP.get(url, headers: h, timeout: 40)
        return (r.status, r.text)
    }

    private static func post(_ url: String, _ h: [String: String], _ body: String) async -> (Int, String) {
        let r = await SHHTTP.request("POST", url, headers: h, body: body.data(using: .utf8), timeout: 40)
        return (r.status, r.text)
    }

    private struct AuthParsed {
        var doc: JSONDict?
        var err: String
        var authFailed: Bool
    }

    /// 把响应解成 JSON。未认证时上游回 200 + 登录页 HTML,统一翻译成「登录态已失效」;
    /// 第三个字段是 authFailed(结构化判据,不再让调用方 contains 中文)。
    private static func parseAuth(_ code: Int, _ text: String) -> AuthParsed {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("<") {
            return AuthParsed(doc: nil,
                err: code == 200
                    ? "登录态已失效（上游返回登录页）：请重新登录百度智能云"
                    : "HTTP \(code)：上游返回网页",
                authFailed: code == 200)
        }
        guard let doc = JSONKit.parseObj(t) else {
            // 200 却不是 JSON 也不是 HTML:多半被重定向到了别的页,按失效处理;
            // 非 2xx 是网关/服务端错误,不算登录问题。
            return AuthParsed(doc: nil,
                err: "HTTP \(code)：响应非 JSON（\(String(t.prefix(120)))）",
                authFailed: code == 200)
        }
        if let msg = doc["message"] as? JSONDict, !JSONKit.str(msg["redirect"]).isEmpty {
            return AuthParsed(doc: nil, err: "登录态已失效：请重新登录百度智能云", authFailed: true)
        }
        if let msg = doc["message"] as? String {
            let low = msg.lowercased()
            if low.contains("login") && low.contains("bce") {
                return AuthParsed(doc: nil, err: "登录态已失效：请重新登录百度智能云", authFailed: true)
            }
        }
        return AuthParsed(doc: doc, err: "", authFailed: false)
    }

    /// JSONSerialization 的布尔以 objCType "c" 落地,数值是 "q"/"d" —— 以此区分,
    /// 保证 true/false 一律不当数字(Kotlin 侧 is Boolean 同一个坑)。
    private static func isJSONBool(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return String(cString: n.objCType) == "c"
    }

    /// result 里的数值字段;true/false 一律不当数字。
    private static func intOf(_ o: JSONDict?, _ keys: String...) -> Int {
        guard let o = o else { return -1 }
        for k in keys {
            guard let v = o[k] else { continue }
            if isJSONBool(v) || v is NSNull { continue }
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String, let i = Int(s) { return i }
        }
        return -1
    }

    /// 签到。顺序:先查 loginBonusInfo,hasIssued 为真直接返回 already(不发写请求,
    /// 少一次可能触发风控的调用);否则 POST loginBonus 领取,再读一次余额。
    static func run(_ cookie: String) async -> CheckinResult {
        if cookie.trimmingCharacters(in: .whitespaces).isEmpty {
            return CheckinResult("qianfan", "fail",
                "缺少凭据：请点「登录百度智能云」，在站内登录一次即可自动采集 Cookie")
        }
        if !hasSession(cookie) {
            return CheckinResult(provider: "qianfan", status: "fail",
                message: "Cookie 里没有 BDUSS / bce-user-info：这是游客态，请重新登录一次",
                authFailed: true)
        }
        let h = headers(cookie)

        let (ic, it) = await get(HOST + P_INFO, h)
        if ic == 0 { return CheckinResult("qianfan", "fail", it) } // 网络层失败(对齐 Kotlin 异常冒泡)
        let i = parseAuth(ic, it)
        guard let info = i.doc else {
            return CheckinResult(provider: "qianfan", status: "fail",
                message: i.err, authFailed: i.authFailed)
        }
        let res = (info["result"] as? JSONDict) ?? (info["data"] as? JSONDict)
        let issued = res != nil ? JSONKit.bool(res!["hasIssued"], false) : false
        let total0 = intOf(res, "totalPoints", "total", "points")

        if issued {
            let days = res.flatMap { JSONKit.arr($0["signInDays"]) }?.count ?? -1
            let msg = days > 0 ? "今日已签到 · 已签 \(days) 天" : "今日已签到"
            return CheckinResult("qianfan", "already", msg, "", total0)
        }

        let (cc, ct) = await post(HOST + P_CLAIM, h, "{}")
        if cc == 0 { return CheckinResult("qianfan", "fail", ct) }
        let c = parseAuth(cc, ct)
        guard let claim = c.doc else {
            return CheckinResult(provider: "qianfan", status: "fail",
                message: c.err, authFailed: c.authFailed)
        }
        if !JSONKit.bool(claim["success"], false) {
            let m = claim["message"]
            let txt: String
            if let ms = m as? String {
                txt = ms
            } else if let mo = m as? JSONDict {
                let mm = JSONKit.str(mo["msg"])
                txt = mm.isEmpty ? JSONKit.stringify(mo) : mm
            } else {
                txt = String(JSONKit.stringify(claim).prefix(120))
            }
            return CheckinResult("qianfan", "fail", "领取失败：\(txt)")
        }

        // result 可能是布尔 true(已发奖、无数额),也可能是数字
        let got = claim["result"]
        let gained: Int
        if let v = got, isJSONBool(v) {
            gained = -1          // -1 = 已发放但上游没给数额
        } else if let n = got as? NSNumber {
            gained = n.intValue
        } else if let s = got as? String {
            gained = Int(s) ?? -1
        } else if let go = got as? JSONDict {
            gained = intOf(go, "points", "score", "amount", "totalPoints")
        } else {
            gained = -1
        }

        // 领完再读一次余额(claim 响应里的 totalPoints 不一定是最新的);
        // 这一步失败不影响结果(Kotlin runCatching 同语义)。
        var total = -1
        let (i2c, i2t) = await get(HOST + P_INFO, h)
        if i2c != 0, let i2doc = parseAuth(i2c, i2t).doc {
            let i2res = (i2doc["result"] as? JSONDict) ?? (i2doc["data"] as? JSONDict)
            total = intOf(i2res, "totalPoints", "total")
        }
        if total < 0 { total = total0 }

        return CheckinResult("qianfan", "success",
            gained > 0 ? "签到成功 +\(gained) 积分" : "签到成功",
            gained > 0 ? "+\(gained)" : "",
            total)
    }

    /// 只读探测(refreshTotals 用):登录态是否可用 + 当前累计积分。不发写请求。
    static func probe(_ cookie: String) async -> JSONDict? {
        let out = JObject()
        out.put("key", "qianfan")
        if cookie.trimmingCharacters(in: .whitespaces).isEmpty {
            out.put("ok", false).put("message", "未填写 Cookie")
            return out.asDict
        }
        if !hasSession(cookie) {
            out.put("ok", false).put("message", "游客态 Cookie（缺 BDUSS / bce-user-info），请重新登录")
            return out.asDict
        }
        do {
            let (code, text) = await get(HOST + P_INFO, headers(cookie))
            let parsed = parseAuth(code, text)
            guard let doc = parsed.doc else {
                out.put("ok", false).put("message", parsed.err)
                return out.asDict
            }
            let res = (doc["result"] as? JSONDict) ?? (doc["data"] as? JSONDict)
            let total = intOf(res, "totalPoints", "total", "points")
            out.put("ok", true).put("total", total)
            out.put("issued", res != nil ? JSONKit.bool(res!["hasIssued"], false) : false)
            out.put("message", total >= 0 ? "累计 \(total) 积分" : "已登录（积分读取失败）")
            return out.asDict
        } catch {
            out.put("ok", false).put("message", "网络错误：\(error.localizedDescription)")
            return out.asDict
        }
    }
}
