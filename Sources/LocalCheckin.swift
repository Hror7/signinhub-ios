import Foundation
import CryptoKit

// MARK: - LocalCheckin(移植自 android/app/src/main/java/com/signhub/app/LocalCheckin.kt, 3.2.3)
//
// 移植范围(与 Kotlin 逐字对齐:URL / 请求头大小写与取值 / 请求体 / 业务码 / 中文文案):
//   · Trae Solo 签到:status/claim、req_source=1→2 的 9074 重试、
//     session GetUserToken 换新 token(GetUserToken)重试链、throttleTraeClaim 全局 3 秒节流;
//   · Qoder 每日积分活动:/me/campaigns?clientType=10 + claim,
//     drt- refreshToken 自动续期(/api/v1/deviceToken/refresh,三处续期都回写);
//   · MiniMax 每日签到(7 天轮):status/claim + app.asar 逆出的签名
//     (yy / x-timestamp / x-signature)、MmFingerprint 设备指纹;
//   · JWT 工具(jwtUid / jwtExpiresAt)、DeviceId 确定性派生(来自 AuthHelpers.kt)、
//     华为码道 cookie 的 CSRF 令牌检查 hwHasCftk。
//
// 未移植(属其它文件/其它代理,依赖 WbAssets / HwAccount 等其它类):
//   workbuddy / huawei 签到主体、heldCredits、qoderNickname / traeProfile / minimaxProbe、
//   traeHeld / qoderHeld / minimaxHeld 只读薄壳(内部等价函数在本文件内私有存在)。
//
// 与 Kotlin 的实现差异(协议行为不变):
//   1. OkHttp → SHHTTP / 独立 URLSession;clientFor(proxy) → connectionProxyDictionary
//      的 HTTP/HTTPS 代理(端口缺省 7890,解析失败回落直连,与 Kotlin 一致)。
//   2. OkHttp CertificatePinner(PINNER 证书固定)未移植 —— URLSession 无内建 pin 等价物。
//   3. OkHttp 抛 IOException → do/catch + LCError;catch 的文案保持 Kotlin 模板
//      「网络错误:…」(细节串来自 URLError,与 OkHttp 的 e.message 措辞不同但语义一致)。
//   4. connect 15s / read 30s / call 35s → 统一 URLRequest timeout 35s(callTimeout 口径)。
//   5. synchronized + Thread.sleep → 专用串行 DispatchQueue + Thread.sleep(行为等价:
//      claim 全局串行、间隔 3 秒;不能在 await 后再改 lastAt,会因并发重入失去串行语义)。
//   6. MD5 / SHA-256 用系统库 CryptoKit(Foundation 本身没有哈希原语,非第三方依赖)。
//   7. java.net.URLEncoder.encode 手工等价实现:空格→+、保留 A-Za-z0-9 . - * _,
//      其余按 UTF-8 百分号大写编码;yy 里的 enc 同样把 + 替换回 %20。
//   8. intOfAny(Kotlin 侧未被调用)未移植;空白判定用与 isBlank 等价的 trim 判空。

// MARK: - Trae 设备号工具(对应 AuthHelpers.kt 的 object DeviceId)

/// Trae 的 x-device-id:由账号凭据确定性派生,一次算好终身不变
/// (9074 = ErrWorkRiskControlBanned,随机换号只会天天 9074)。
enum DeviceId {
    /// 随机 16 位数字(仅在既无凭据可派生、用户也没手填时兜底)。
    static func generate() -> String {
        let t = Int64(Date().timeIntervalSince1970 * 1000)
        let rnd = Int64.random(in: 100000...999999)
        let s = String(t) + String(rnd)
        let digits = s.filter { $0.isASCII && $0.isNumber }
        var padded = digits
        while padded.count < 16 { padded = "0" + padded }
        return String(padded.suffix(16))
    }

    /// 是否是「看起来合法」的设备号:纯数字且不短于 6 位。
    static func isValid(_ v: String) -> Bool {
        let d = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return d.count >= 6 && d.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// 由账号凭据确定性派生 16 位数字设备号(SHA-256 前 8 字节逐字节十进制拼接,截/补到 16 位)。
    /// 同一 seed 永远同一结果,重装/换机都不产生「新设备」。
    static func derive(_ seed: String) -> String {
        let src = seed.trimmingCharacters(in: .whitespacesAndNewlines)
        if src.isEmpty { return generate() }
        let digest = SHA256.hash(data: Data(("signhub-tre-dev:" + src).utf8))
        var num = ""
        for b in digest.prefix(8) {
            num += String(format: "%02d", Int(b) & 0xFF)   // 注意:Kotlin 是 %02d 十进制,不是十六进制
        }
        while num.count < 16 { num = "0" + num }
        return String(num.suffix(16))
    }
}

enum LocalCheckin {

    // ── 常量(与 Kotlin 逐字一致)───────────────────────────────────────

    private static let TRAE_CN = "https://api.trae.cn"
    private static let TRAE_INTL = "https://api.trae.ai"
    private static let TRAE_USAGE_PATH = "/trae/api/v2/pay/ide_user_ent_usage"
    private static let TRAE_TOKEN_PATH = "/cloudide/api/v3/common/GetUserToken"

    /// 今日已签到的业务码。Trae 用 9004 / 9095 两种说法,都不是失败。
    private static let TRAE_ALREADY_CODES: Set<Int> = [9004, 9095]

    /// Trae 的「凭据失效」业务码。1001 必须在这里:token 过期时 status 返回的是
    /// HTTP 200 + body code=1001,不是 401/403。
    private static let TRAE_AUTH_CODES: Set<Int> = [1001, 20405, 20101, 10101, 20403]

    /// 9074 = ErrWorkRiskControlBanned(设备号风控)。
    private static let TRAE_DEVICE_CODE = 9074

    /// Trae 签到接口的请求体。不能发 {}:空请求体会被拒成 9074,桌面端发的是 {"req_source":1}。
    private static let TRAE_STATUS_BODY = "{\"req_source\":1}"
    /// Solo 版的请求体:先发 1,遇 9074 再发 2 重试一次,两种产品形态都能覆盖。
    private static let TRAE_STATUS_BODY_SOLO = "{\"req_source\":2}"

    private static let TRAE_IDE_VERSION = "1.107.1"
    /// 设备头三个取值来自真机客户端日志的 customTeaHeaderParams(os_name / os_version / device_model)。
    private static let TRAE_OS_NAME = "windows"
    private static let TRAE_OS_VERSION = "Windows 10 Pro for Workstations"
    private static let TRAE_DEVICE_MODEL = "82RF"
    /// 桌面端 User-Agent(v2.19 补回;缺 UA 会被 OkHttp/URLSession 默认值暴露成爬虫 → 9074)。
    private static let TRAE_UA = "Trae/1.107.1"

    // MiniMax Code 桌面端签名常量(从 app.asar 逆出)
    private static let MM_APP_VERSION_CODE = "22201"
    private static let MM_DESKTOP_VERSION = "3.1.16"
    private static let MM_SIGNATURE_SALT = "I*7Cf%WZ#S&%1RlZJ&C2"
    private static let MM_YY_SUFFIX = "ooui"
    private static let MM_UA =
        "MiniMaxAgent Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) MiniMax/3.1.16 Chrome/148.0.7778.280 Safari/537.36"

    /// claim 全局节流间隔 3 秒(status 查询不触发 9074,可并行;只有 claim 要排队)。
    private static let TRAE_CLAIM_GAP_MS: Int64 = 3_000
    /// 串行闸门:synchronized(traeClaimLock) 的等价物。await 期间不能持锁,
    /// 所以用专用串行队列排队 + 队列内 sleep,保证全局串行、间隔不小于 3 秒。
    private static let claimGate = DispatchQueue(label: "signhub.trae.claim.gate")
    private static var traeClaimLastAtMs: Int64 = 0

    /// CSRF 令牌 cookie 名的兜底候选(第一个非空的胜出;主名是 devclouddevuibjtcftk,
    /// 少一个 j 的 devclouddevuibtcftk 是 v2.57 及之前的错误写法,老部署可能还在用)。
    private static let HW_CFTK_CANDIDATES = [
        "devclouddevuibjtcftk",
        "devclouddevuibtcftk",
        "cftk",
    ]

    // ── 基础工具 ───────────────────────────────────────────────────────

    /// Kotlin isBlank 等价:去掉首尾空白后为空。
    private static func lcBlank(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func lcTrim(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Kotlin parse(text):解析失败兜底成 {"code":-1,"msg":前 300 字}。
    private static func parse(_ text: String) -> JSONDict {
        JSONKit.parseObj(text) ?? ["code": -1, "msg": String(text.prefix(300))]
    }

    /// OkHttp 调用失败的错误载体(message 为细节,最终文案由调用方拼「网络错误:…」)。
    private struct LCError: Error { let message: String }

    private static func lcErrText(_ e: Error) -> String {
        (e as? LCError)?.message ?? e.localizedDescription
    }

    /// Kotlin 各 catch 分支的统一文案模板:「网络错误:${e.message}」。
    private static func netFail(_ provider: String, _ e: Error) -> CheckinResult {
        CheckinResult(provider: provider, status: "fail", message: "网络错误：\(lcErrText(e))")
    }

    /// 站点被墙时可填代理;空串走系统默认网络(对应 Kotlin clientFor)。
    private static func sessionFor(_ proxy: String) -> URLSession {
        let p = lcTrim(proxy)
        if p.isEmpty { return SHHTTP.session }
        let addr = p.contains("://") ? p : "http://" + p
        guard let u = URL(string: addr), let host = u.host else { return SHHTTP.session }
        let port = (u.port != nil && u.port! > 0) ? u.port! : 7890
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 60
        cfg.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
            "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port,
        ]
        return URLSession(configuration: cfg)
    }

    /// OkHttp post/get 的等价物:返回 (HTTP 码, 响应文本);传输层失败抛 LCError。
    /// 空白头跳过(与 Kotlin isNotBlank 判断一致);带 body 且未显式给 Content-Type 时
    /// 补 application/json; charset=utf-8(OkHttp 由请求体 MediaType 自动补的同一行为)。
    private static func httpSend(_ method: String, _ url: String, _ headers: [String: String],
                                 body: String?, proxy: String) async throws -> (Int, String) {
        var hs: [String: String] = [:]
        for (k, v) in headers where !v.isEmpty { hs[k] = v }
        guard let u = URL(string: url) else {
            throw LCError(message: "非法 URL：\(url)")
        }
        var req = URLRequest(url: u, timeoutInterval: 35)
        req.httpMethod = method
        var hasCT = false
        for (k, _) in hs where k.lowercased() == "content-type" { hasCT = true }
        if body != nil && !hasCT {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in hs { req.setValue(v, forHTTPHeaderField: k) }
        if let b = body { req.httpBody = b.data(using: .utf8) }
        do {
            let (data, resp) = try await sessionFor(proxy).data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return (code, text)
        } catch {
            let msg: String
            if let ue = error as? URLError {
                switch ue.code {
                case .timedOut:
                    msg = "网络超时(35 秒无响应)"
                case .cannotConnectToHost, .notConnectedToInternet,
                     .networkConnectionLost, .dnsLookupFailed:
                    msg = "网络连接失败：\(ue.localizedDescription)"
                default:
                    msg = ue.localizedDescription
                }
            } else {
                msg = error.localizedDescription
            }
            throw LCError(message: msg)
        }
    }

    private static func post(_ url: String, _ headers: [String: String],
                             body: String = "{}", proxy: String = "") async throws -> (Int, String) {
        try await httpSend("POST", url, headers, body: body, proxy: proxy)
    }

    private static func get(_ url: String, _ headers: [String: String],
                            proxy: String = "") async throws -> (Int, String) {
        try await httpSend("GET", url, headers, body: nil, proxy: proxy)
    }

    /// 小写十六进制 MD5(MiniMax 的 x-signature / yy 都用它)。
    private static func lcMd5(_ s: String) -> String {
        let d = Insecure.MD5.hash(data: Data(s.utf8))
        return d.map { String(format: "%02x", $0) }.joined()
    }

    /// java.net.URLEncoder.encode(s, "UTF-8") 的等价实现:
    /// 保留 A-Za-z0-9 与 . - * _,空格变 +,其余按 UTF-8 字节百分号大写编码。
    private static func mmUrlEncode(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "-"),
                 UInt8(ascii: "*"), UInt8(ascii: "_"):
                out.append(Character(UnicodeScalar(b)))
            case UInt8(ascii: " "):
                out.append("+")
            default:
                out.append(String(format: "%%%02X", b))
            }
        }
        return out
    }

    // ── MiniMax 设备指纹(对应 internal object MmFingerprint)────────────
    //
    // uuid / device_id 按账号稳定派生:同一账号每次同一个值,不同账号不会撞;
    // 用户显式填了 uuid / deviceId 时仍然优先用填的。

    private enum MmFingerprint {
        static func seed(_ userId: String, _ token: String) -> String {
            let u = lcTrim(userId)
            if !u.isEmpty { return u }
            let t = String(lcTrim(token).prefix(32))
            if !t.isEmpty { return t }
            return "minimax"
        }

        /// SHA-256 前 16 字节手工拼 v5 风格 UUID(按 RFC 4122 写版本位与变体位)。
        static func uuid(_ userId: String, _ token: String) -> String {
            let s = seed(userId, token)
            let digest = SHA256.hash(data: Data(("signhub-minimax:" + s).utf8))
            var b = Array(digest.prefix(16))
            b[6] = (b[6] & 0x0F) | 0x50          // 版本位 0101 = 5
            b[8] = (b[8] & 0x3F) | 0x80          // 变体位 10
            let h = b.map { String(format: "%02x", $0) }.joined()
            let c = Array(h)
            return String(c[0..<8]) + "-" + String(c[8..<12]) + "-" + String(c[12..<16]) +
                "-" + String(c[16..<20]) + "-" + String(c[20..<32])
        }

        static func deviceId(_ explicit: String, _ userId: String, _ token: String) -> String {
            let d = lcTrim(explicit)
            if !d.isEmpty { return d }
            let s = seed(userId, token)
            let digest = SHA256.hash(data: Data(("signhub-device:" + s).utf8))
            let bytes = Array(digest)
            var n: UInt64 = 0
            for i in 0..<8 { n = (n << 8) | (UInt64(bytes[i]) & 0xFF) }
            var out = String(n % 10_000_000_000_000_000)   // 10^16,与 Kotlin 一致
            while out.count < 16 { out = "0" + out }
            return out
        }
    }

    // ── JWT 工具 ───────────────────────────────────────────────────────

    /// JWT 的 payload 解成 JSONDict;解不开返回 nil(Base64URL 手工补位,照 Kotlin 实现)。
    private static func jwtPayload(_ token: String) -> JSONDict? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count < 2 { return nil }
        var p = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while p.count % 4 != 0 { p += "=" }
        guard let raw = Data(base64Encoded: p) else { return nil }
        return JSONKit.parseObj(raw)
    }

    /// JWT 里的 exp(秒);解析不出来返回 -1。用于判断 token 是否已过期。
    static func jwtExpiresAt(_ token: String) -> Int64 {
        guard let p = jwtPayload(token) else { return -1 }
        let exp = JSONKit.int64(p["exp"], -1)
        return exp > 0 ? exp : -1
    }

    /// JWT 里的上游账号 uid(token / session 都会变,只有 uid 是「同一个人」的稳定判据)。
    /// 取不到返回空串,调用方退回原来的 token/session 比对。
    static func jwtUid(_ token: String) -> String {
        guard let o = jwtPayload(token) else { return "" }
        // Trae 的 Cloud-IDE-JWT 实测 payload 里是 sub(数字字符串),其余字段是兜底。
        for k in ["sub", "uid", "user_id", "userId"] {
            let v = JSONKit.str(o[k])
            if !v.isEmpty && v != "null" { return v }
        }
        return ""
    }

    // ── Trae Solo ──────────────────────────────────────────────────────

    /// 9074 的统一文案(status 与 claim 两处共用,避免两段文案漂移)。
    private static func traeDeviceFailMsg(_ dev: String) -> String {
        "被 Trae 风控拦了（code=9074 = ErrWorkRiskControlBanned，不是「设备没注册」——" +
            "那是 9095）。上游文案「当前参与用户太多」是套话，等几分钟没用。" +
            "当前设备号 \(dev)。" +
            "最常见的原因是使用顺序：账号在官网刚注册、还没正常用过，就先被本软件拿来签到。" +
            "建议：① 先到 trae.cn 官网正常登录用一会儿（写几行代码、开一次会话都算），" +
            "隔几小时（最好隔一天）再回来签；" +
            "② 已经报 9074 的，等 12~24 小时再试；" +
            "③ 期间不要改设备号、也不要反复点测试（每次调用都会被记一次）。"
    }

    /// Trae 请求头(桌面端同款 12 头)。
    ///
    /// desktopUa true = 桌面客户端 UA(Trae/1.107.1),签到/领取接口用这个;
    /// false = 浏览器 UA,**余额查询必须用这个**:ide_user_ent_usage 用客户端 UA
    /// 拿不到完整资源包列表。两条路径的设备头完全一致,只有 UA 不同。
    private static func traeHeaders(_ tok: String, _ dev: String, _ global: Bool,
                                    desktopUa: Bool = true) -> [String: String] {
        if desktopUa {
            return [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Authorization": "Cloud-IDE-JWT \(tok)",
                "X-User-Region": global ? "global" : "cn",
                "User-Agent": TRAE_UA,
                "Origin": "https://work.trae.cn",
                "Referer": "https://work.trae.cn/",
                "x-device-id": dev,
                "x-device-type": TRAE_OS_NAME,
                "x-os-version": TRAE_OS_VERSION,
                "x-app-version": TRAE_IDE_VERSION,
                "x-device-brand": TRAE_DEVICE_MODEL,
            ]
        }
        // 余额查询(ide_user_ent_usage)走网页口径:浏览器 UA 才拿得到完整资源包列表。
        return [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Authorization": "Cloud-IDE-JWT \(tok)",
            "X-User-Region": global ? "global" : "cn",
            "x-device-id": dev,
            "x-device-type": TRAE_OS_NAME,
            "x-os-version": TRAE_OS_VERSION,
            "x-app-version": TRAE_IDE_VERSION,
            "x-device-brand": TRAE_DEVICE_MODEL,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            "Origin": "https://work.trae.cn",
            "Referer": "https://work.trae.cn/",
        ]
    }

    /// Trae 账号当前持有的 Credits 与累计已用(一次请求)。
    ///
    /// 数据源:POST /trae/api/v2/pay/ide_user_ent_usage {"require_usage":true,"req_source":2}
    /// remaining = Σ max(credits_limit - credits_amount, 0);used = Σ credits_amount。
    /// credits_limit <= 0 的是免费包 / 无限量包,两个数都不计入。查不到返回 (-1, -1)。
    static func traeUsageSums(_ token: String, _ deviceId: String,
                              _ global: Bool) async -> (Int, Int) {
        do {
            let base = global ? TRAE_INTL : TRAE_CN
            // 余额查询用浏览器 UA(desktopUa = false)
            let headers = traeHeaders(token, deviceId, global, desktopUa: false)
            let (code, text) = try await post(
                base + TRAE_USAGE_PATH, headers,
                body: "{\"require_usage\":true,\"req_source\":2}")
            if code != 200 { return (-1, -1) }
            let doc = parse(text)
            // 响应体是裸的 {user_entitlement_pack_list:[...]}:code 缺失视为成功,
            // 只有明确给了非 0 的 code(例如 -10002 未登录)才算失败。
            let codeVal: Int
            if doc["code"] != nil {
                codeVal = JSONKit.int(doc["code"], -1)
            } else {
                codeVal = 0
            }
            guard codeVal == 0, let packs = doc["user_entitlement_pack_list"] as? [Any] else {
                return (-1, -1)
            }
            var sum = 0.0
            var usedSum = 0.0
            var seen = 0
            for item in packs {
                guard let p = item as? JSONDict,
                      let b = p["entitlement_base_info"] as? JSONDict,
                      let q = b["quota"] as? JSONDict else { continue }
                let limit = JSONKit.dbl(q["credits_limit"], 0.0)
                if limit <= 0 { continue }   // 免费包 / 无限量包不计入
                let usedV = (p["usage"] as? JSONDict).map { JSONKit.dbl($0["credits_amount"], 0.0) } ?? 0.0
                sum += max(limit - usedV, 0.0)
                usedSum += usedV
                seen += 1
            }
            if seen == 0 { return (-1, -1) }   // 向下取整,与官网一致
            return (Int(sum), Int(usedSum))
        } catch {
            return (-1, -1)
        }
    }

    /// 用 X-Cloudide-Session(Cookie,约 14 天)换一枚新的 Cloud-IDE-Token(JWT,约 8 小时)。
    /// Trae 唯一稳定的续期通道。成功返回新 token,失败返回 nil(调用方保留原 token,不覆盖)。
    static func traeExchangeToken(_ session: String, _ global: Bool) async -> String? {
        if lcBlank(session) { return nil }
        let base = global ? TRAE_INTL : TRAE_CN
        let refHost = global ? "https://www.trae.ai" : "https://www.trae.cn"
        let headers = [
            "Cookie": "X-Cloudide-Session=\(session)",
            "Referer": refHost + "/",
            "Origin": refHost,
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
        ]
        do {
            let (code, text) = try await post(base + TRAE_TOKEN_PATH, headers)
            if !(200...299).contains(code) { return nil }
            let doc = parse(text)
            let result = (doc["Result"] as? JSONDict) ?? (doc["result"] as? JSONDict) ?? doc
            let tok = JSONKit.str(result["Token"], JSONKit.str(result["token"]))
            return tok.count > 40 ? tok : nil
        } catch {
            return nil
        }
    }

    /// 查 Trae 当前持有积分,token 缺失/过期时先用 session 换一枚新的(与签到同一条续期链路)。
    /// 换到的新 token 通过 onRenewed 交给调用方落盘;查不到返回 -1(绝不写 0 误导)。
    static func traeHeldAuto(_ token: String, _ deviceId: String, _ global: Bool, _ session: String,
                             onRenewed: ((String) -> Void)? = nil) async -> Int {
        if lcBlank(deviceId) { return -1 }
        var tok = token
        let exp = lcBlank(tok) ? Int64(-1) : jwtExpiresAt(tok)
        let nowSec = Int64(Date().timeIntervalSince1970)
        if !lcBlank(session) && (lcBlank(tok) || (exp > 0 && exp <= nowSec + 60)) {
            if let fresh = await traeExchangeToken(session, global) {
                tok = fresh
                onRenewed?(fresh)
            }
        }
        if lcBlank(tok) { return -1 }
        var v = await traeUsageSums(tok, deviceId, global).0
        // 走到这里还失败,多半是这枚 token 被服务端提前废弃了,有 session 就再换一次
        if v < 0 && !lcBlank(session) {
            if let fresh = await traeExchangeToken(session, global), fresh != tok {
                onRenewed?(fresh)
                v = await traeUsageSums(fresh, deviceId, global).0
            }
        }
        return v
    }

    /// Trae claim 的全局节流:同一时刻只有一个 claim 在跑,相邻两次间隔不小于 3 秒。
    /// status 查询不触发 9074,可以全部并行;只有 claim 排队。
    static func throttleTraeClaim() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            claimGate.async {
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                let wait = TRAE_CLAIM_GAP_MS - (now - traeClaimLastAtMs)
                if wait > 0 {
                    Thread.sleep(forTimeInterval: Double(wait) / 1000.0)
                }
                traeClaimLastAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                cont.resume()
            }
        }
    }

    /// Trae Solo 签到主流程。
    ///
    /// - session 非空时 token 被拒(HTTP 401/403 或 code=1001 等业务码)会自动换新并重试一次;
    /// - 设备号空/非法时按账号凭据确定性派生,派生结果经 onRenewedDevice 回调给调用方写回;
    /// - 9074 只做「token 失效兜底换新一次」,不再自动换设备号(自动换号会造成 9074 死循环)。
    static func trae(_ token: String, _ deviceId: String, _ global: Bool, _ session: String = "",
                     onRenewed: ((String) -> Void)? = nil,
                     onRenewedDevice: ((String) -> Void)? = nil) async -> CheckinResult {
        // 设备号:合法就原样用;空/非法则按账号凭据确定性派生(v2.6)。
        // 绝不能随机生成 —— 随机号等于每天换一台新设备,服务端永远认不出,只会一直 9074。
        let seed = lcBlank(session) ? token : session
        var dev0 = lcTrim(deviceId)
        if !DeviceId.isValid(dev0) {
            let derived = DeviceId.derive(seed)
            if derived != dev0 {
                dev0 = derived
                onRenewedDevice?(derived)
            }
        }
        if !DeviceId.isValid(dev0) {
            return CheckinResult(provider: "traesolo", status: "fail",
                                 message: "缺少 x-device-id（16 位数字）")
        }

        // 进来先看 token 是否已过期:过期但手上有 session 就直接换,省一次必然失败的请求
        var tok = token
        var tokenFrom = "保存的 token"
        if !lcBlank(session) {
            let exp = jwtExpiresAt(tok)
            let now = Int64(Date().timeIntervalSince1970)
            if lcBlank(tok) || (exp > 0 && exp <= now + 60) {
                if let fresh = await traeExchangeToken(session, global) {
                    tok = fresh
                    tokenFrom = "session 换新"
                    onRenewed?(fresh)
                }
            }
        }
        if lcBlank(tok) {
            return CheckinResult(provider: "traesolo", status: "fail",
                                 message: "缺少 Cloud-IDE-Token：请点「登录 Trae 账号」，或在设置里填 session")
        }

        let base = global ? TRAE_INTL : TRAE_CN
        let dev = dev0
        var headers = traeHeaders(tok, dev, global)

        // 一次签到接口调用:先按 IDE 口径发 req_source=1,若回 9074 再用 SOLO 口径
        // req_source=2 重发一次;两种都 9074 时保留第一次的响应。
        func traeCall(_ path: String) async throws -> (Int, String) {
            let a = try await post(base + path, headers, body: TRAE_STATUS_BODY)
            if JSONKit.int(parse(a.1)["code"], -1) != TRAE_DEVICE_CODE { return a }
            let b = try await post(base + path, headers, body: TRAE_STATUS_BODY_SOLO)
            return JSONKit.int(parse(b.1)["code"], -1) == TRAE_DEVICE_CODE ? a : b
        }

        // 凭据被拒有两种表现:① HTTP 401/403;② HTTP 200 + body code∈TRAE_AUTH_CODES。
        func needsRenew(_ http: Int, _ body: String) -> Bool {
            if http == 401 || http == 403 { return true }
            if !(200...299).contains(http) { return false }
            return TRAE_AUTH_CODES.contains(JSONKit.int(parse(body)["code"], 0))
        }

        do {
            var (stCode, stText) = try await traeCall("/trae/api/v2/ug/checkin_credits/status")

            if needsRenew(stCode, stText) {
                if lcBlank(session) {
                    return CheckinResult(provider: "traesolo", status: "fail",
                        message: "登录已过期（Trae 拒绝了这个 token），请重新登录 Trae 账号；" +
                            "或在设置里填 X-Cloudide-Session 让它自动续期")
                }
                guard let fresh = await traeExchangeToken(session, global) else {
                    return CheckinResult(provider: "traesolo", status: "fail",
                        message: "登录已过期，且 session 也换不到新 token（session 约 14 天，可能已失效），请重新登录 Trae")
                }
                tok = fresh
                tokenFrom = "session 换新"
                onRenewed?(fresh)
                headers["Authorization"] = "Cloud-IDE-JWT \(tok)"
                (stCode, stText) = try await traeCall("/trae/api/v2/ug/checkin_credits/status")
                if needsRenew(stCode, stText) {
                    return CheckinResult(provider: "traesolo", status: "fail",
                                         message: "换新后仍被拒绝，session 可能已过期，请重新登录 Trae")
                }
            }
            if stCode == 401 || stCode == 403 {
                return CheckinResult(provider: "traesolo", status: "fail",
                    message: "凭据被拒绝（HTTP \(stCode)），token 可能过期；" +
                        "在设置里填 X-Cloudide-Session 可自动续期")
            }

            let st = parse(stText)
            var code = JSONKit.int(st["code"], -1)

            // 9074 兜底:token 失效在部分节点会回 9074 而非 1001,有 session 就换新重试一次。
            // 不自动换设备号 —— v2.4/v2.5 的自动换号造成了死循环。
            if code == TRAE_DEVICE_CODE && !lcBlank(session) && tokenFrom != "session 换新" {
                if let fresh = await traeExchangeToken(session, global) {
                    tok = fresh
                    tokenFrom = "session 换新"
                    onRenewed?(fresh)
                    headers["Authorization"] = "Cloud-IDE-JWT \(tok)"
                    (stCode, stText) = try await traeCall("/trae/api/v2/ug/checkin_credits/status")
                    code = JSONKit.int(parse(stText)["code"], -1)
                }
            }

            // 9004 / 9095 是「今日已签到」,不是失败
            if code != 0 && !TRAE_ALREADY_CODES.contains(code) {
                if TRAE_AUTH_CODES.contains(code) {
                    return CheckinResult(provider: "traesolo", status: "fail",
                                         message: "登录已过期（code=\(code)），请重新登录 Trae 账号")
                }
                if code == TRAE_DEVICE_CODE {
                    return CheckinResult(provider: "traesolo", status: "fail",
                                         message: traeDeviceFailMsg(dev))
                }
                let why = String(JSONKit.str(st["message"], JSONKit.str(st["msg"])).prefix(120))
                return CheckinResult(provider: "traesolo", status: "fail",
                                     message: "上游失败 code=\(code) \(why)")
            }
            let data = (st["data"] as? JSONDict) ?? st
            if TRAE_ALREADY_CODES.contains(code) || JSONKit.bool(data["checked_in"], false) {
                // 当前持有积分走 ide_user_ent_usage 余额口径;签到响应里的 credits 只是当日奖励
                let sums = await traeUsageSums(tok, dev, global)
                let held = sums.0
                var msg = "今日已签到"
                if held >= 0 { msg += " · 当前积分 \(held)" }
                if tokenFrom == "session 换新" { msg += " · token 已自动续期" }
                return CheckinResult(provider: "traesolo", status: "already", message: msg,
                                     totalPoints: held, usedPoints: sums.1)
            }
            if !JSONKit.bool(data["enable"], true) {
                return CheckinResult(provider: "traesolo", status: "fail",
                                     message: "该账号签到活动未开启（enable=false）")
            }

            // 只有真正要 claim 的账号才排队(status 查询不触发 9074,并行是安全的)
            await throttleTraeClaim()
            var (cCode, cText) = try await traeCall("/trae/api/v2/ug/checkin_credits/claim")
            if needsRenew(cCode, cText) {
                if !lcBlank(session) {
                    if let fresh = await traeExchangeToken(session, global) {
                        tok = fresh
                        onRenewed?(fresh)
                        headers["Authorization"] = "Cloud-IDE-JWT \(tok)"
                        await throttleTraeClaim()
                        (cCode, cText) = try await traeCall("/trae/api/v2/ug/checkin_credits/claim")
                    }
                }
            }
            if needsRenew(cCode, cText) {
                return CheckinResult(provider: "traesolo", status: "fail",
                                     message: "领取时登录已过期，请重新登录 Trae 账号")
            }

            let cl = parse(cText)
            let cd = (cl["data"] as? JSONDict) ?? cl
            let cCodeV = JSONKit.int(cl["code"], 0)
            // 领取阶段同样可能回「今日已签到」;9074 文案与 status 阶段一致
            if cCodeV != 0 && !TRAE_ALREADY_CODES.contains(cCodeV) {
                if cCodeV == TRAE_DEVICE_CODE {
                    return CheckinResult(provider: "traesolo", status: "fail",
                                         message: traeDeviceFailMsg(dev))
                }
                let why = String(JSONKit.str(cl["message"], JSONKit.str(cl["msg"])).prefix(120))
                return CheckinResult(provider: "traesolo", status: "fail",
                                     message: "领取失败 code=\(cCodeV) \(why)")
            }
            let extra = JSONKit.dbl(cd["extra_credits"], 0.0)
            let credits = JSONKit.dbl(cd["credits"], 0.0)
            let gained = extra > 0 ? extra : credits
            // 领完再查一次真实余额
            let sumsAfter = await traeUsageSums(tok, dev, global)
            let heldAfter = sumsAfter.0
            var msg = "签到成功"
            var pts = ""
            if gained > 0 {
                msg += " · +\(Int(gained)) 积分"
                pts = "+\(Int(gained))"
            }
            if heldAfter >= 0 { msg += " · 当前积分 \(heldAfter)" }
            if tokenFrom == "session 换新" { msg += " · token 已自动续期" }
            return CheckinResult(provider: "traesolo", status: "success", message: msg,
                                 points: pts, totalPoints: heldAfter, usedPoints: sumsAfter.1)
        } catch {
            return netFail("traesolo", error)
        }
    }

    // ── Qoder CN(每日积分活动)─────────────────────────────────────────
    //
    // GET  https://openapi.qoder.com.cn/sash/api/v1/me/campaigns?clientType=10
    // POST https://openapi.qoder.com.cn/sash/api/v1/me/campaigns/{id}/claim
    // 头:Authorization: Bearer <dt- token> + Cosy-ClientType: 10 + Cosy-Version: 0.3.3
    //     + Cosy-MachineOS: windows + Cosy-MachineId: <machineId> + User-Agent: Qoder
    // 判定:actionType == "CLAIM_BENEFIT" 才是积分活动;claimStatus == "CLAIMABLE" 可领,
    //       "CLAIMED" 即今日已领(already)。国际版还要 Cosy-MachineToken/Code/Type,本函数只做国内口径。
    static func qoder(_ region: String, _ token: String, _ uid: String, _ machineId: String,
                      _ proxy: String, _ refresh: String = "",
                      onRenewed: ((String, String) -> Void)? = nil) async -> CheckinResult {
        if lcBlank(token) && lcBlank(refresh) {
            return CheckinResult(provider: "qoder", status: "fail",
                message: "缺少凭据：填 dt- 的 accessToken，或 drt- 的 refreshToken（推荐，有效期一年）")
        }
        let isIntl = lcTrim(region).lowercased() == "intl"
        let base = isIntl ? "https://openapi.qoder.sh" : "https://openapi.qoder.com.cn"

        // 续期:POST /api/v1/deviceToken/refresh {"refresh_token":"drt-..."}
        // 实测同一个 drt- 可反复换(不是一次性),有效期一年,所以只填它就能长期签。
        func renew(_ rt: String) async -> (String, String)? {
            if lcBlank(rt) { return nil }
            do {
                let h = ["Content-Type": "application/json",
                         "Accept": "application/json",
                         "User-Agent": "Qoder"]
                let body = JObject()
                    .put("refresh_token", lcTrim(rt))
                    .toString()
                let (code, text) = try await post(base + "/api/v1/deviceToken/refresh", h,
                                                  body: body, proxy: proxy)
                if !(200...299).contains(code) { return nil }
                let d = parse(text)
                var nt = JSONKit.str(d["device_token"])
                if lcBlank(nt) { nt = JSONKit.str(d["token"]) }
                if lcBlank(nt) { return nil }
                var rf = JSONKit.str(d["refresh_token"])
                if lcBlank(rf) { rf = lcTrim(rt) }
                return (nt, rf)
            } catch {
                return nil
            }
        }

        func headers(_ t: String) -> [String: String] {
            var h = [
                "Accept": "application/json",
                "Authorization": "Bearer " + t,
                "Cosy-ClientType": "10",
                "Cosy-Version": "0.3.3",
                "Cosy-MachineOS": "windows",
                "User-Agent": "Qoder",
            ]
            if !lcBlank(machineId) { h["Cosy-MachineId"] = lcTrim(machineId) }
            return h
        }

        func credits(_ doc: JSONDict) -> [JSONDict] {
            guard let arr = doc["campaigns"] as? [Any] else { return [] }
            return arr.compactMap { $0 as? JSONDict }
                .filter { JSONKit.str($0["actionType"]) == "CLAIM_BENEFIT" }
        }
        func statusOf(_ o: JSONDict) -> String { JSONKit.str(o["claimStatus"]).uppercased() }
        func amountOf(_ o: JSONDict) -> Int {
            (o["benefit"] as? JSONDict).map { JSONKit.int($0["amount"], 0) } ?? 0
        }

        do {
            var tok = lcTrim(token)
            if lcBlank(tok) {
                guard let r = await renew(refresh) else {
                    return CheckinResult(provider: "qoder", status: "fail",
                        message: "refreshToken 续期失败：drt- 可能已失效，请重新登录 Qoder CN 客户端")
                }
                tok = r.0
                // 新 refresh_token 一旦变了就必须回写,否则下一次还在用旧的换 access
                if !lcBlank(r.1) && r.1 != refresh {
                    onRenewed?(r.0, r.1)
                }
            }

            var (code, text) = try await get(
                base + "/sash/api/v1/me/campaigns?clientType=10", headers(tok), proxy: proxy)
            if (code == 401 || code == 403) && !lcBlank(refresh) {
                // token 过期但手里有 drt-:续期后重试一次
                if let r = await renew(refresh) {
                    tok = r.0
                    if !lcBlank(r.1) && r.1 != refresh {
                        onRenewed?(r.0, r.1)
                    }
                    let again = try await get(
                        base + "/sash/api/v1/me/campaigns?clientType=10", headers(tok), proxy: proxy)
                    code = again.0
                    text = again.1
                }
            }
            if code == 401 || code == 403 {
                return CheckinResult(provider: "qoder", status: "fail",
                    message: "凭据被拒绝（HTTP \(code)）：token 已过期且续期不成功，请重填 refreshToken")
            }
            if code != 200 {
                return CheckinResult(provider: "qoder", status: "fail",
                    message: "读取活动失败 HTTP \(code)：\(String(text.prefix(160)))")
            }
            let doc = parse(text)
            let list = credits(doc)
            let claimable = list.filter { statusOf($0) == "CLAIMABLE" }
            if claimable.isEmpty {
                if list.isEmpty {
                    // 「今天没有活动」不是失败:回 fail 会让卡片每天亮红点。
                    return CheckinResult(provider: "qoder", status: "already",
                        message: "当前没有可领取的积分活动（活动未开窗或已结束）")
                }
                let total = list.reduce(0) { $0 + amountOf($1) }
                // 持有额度走 /api/v1/me/usage(与卡片口径一致),活动面额只写进 message
                let sums = await qoderHeldAndUsed(region, tok, uid, machineId, proxy, refresh,
                                                  onRenewed: onRenewed)
                // Qoder 不是「签到」:每日 10:00(UTC+8)刷新一次积分活动
                return CheckinResult(provider: "qoder", status: "already",
                    message: "今日已领取（本期 \(total) Credits）· 每日 10:00（UTC+8）刷新",
                    totalPoints: sums.0, usedPoints: sums.1)
            }
            var gained = 0
            var failed: [String] = []
            for cmp in claimable {
                let cid = JSONKit.str(cmp["campaignId"])
                if lcBlank(cid) { continue }
                let (cc, ct) = try await post(
                    base + "/sash/api/v1/me/campaigns/\(cid)/claim", headers(tok),
                    body: "{}", proxy: proxy)
                // 只看 HTTP 2xx 不够:业务失败也是 200,body 里带非 0 的 code。
                let body = parse(ct)
                let biz = body["code"]
                let codeOk: Bool
                if biz == nil {
                    codeOk = true
                } else if let s = biz as? String {
                    codeOk = s == "0"
                } else if let n = biz as? NSNumber,
                          CFGetTypeID(n as CFTypeRef) != CFBooleanGetTypeID() {
                    codeOk = n.intValue == 0      // org.json 里 Boolean 不等于 0
                } else {
                    codeOk = false
                }
                let bizDesc: String
                if biz == nil {
                    bizDesc = "null"
                } else if let s = biz as? String {
                    bizDesc = s
                } else if let n = biz as? NSNumber {
                    bizDesc = n.stringValue
                } else {
                    bizDesc = String(describing: biz!)
                }
                let bizOk = codeOk && lcBlank(JSONKit.str(body["error"]))
                if (200...299).contains(cc) && bizOk {
                    let amt = (body["benefit"] as? JSONDict).map { JSONKit.int($0["amount"], 0) } ?? 0
                    gained += amt > 0 ? amt : amountOf(cmp)
                } else if (200...299).contains(cc) {
                    failed.append("\(cid):业务失败 code=\(bizDesc)")
                } else {
                    failed.append("\(cid):HTTP \(cc)")
                }
            }
            if gained > 0 {
                let sums = await qoderHeldAndUsed(region, tok, uid, machineId, proxy, refresh,
                                                  onRenewed: onRenewed)
                return CheckinResult(provider: "qoder", status: "success",
                    message: "已领取 +\(gained) Credits · 每日 10:00（UTC+8）刷新",
                    points: "+\(gained)", totalPoints: sums.0, usedPoints: sums.1)
            }
            let joined = failed.joined(separator: "；")
            return CheckinResult(provider: "qoder", status: "fail",
                message: "领取失败：\(joined.isEmpty ? "上游未返回积分" : joined)")
        } catch {
            return netFail("qoder", error)
        }
    }

    /// 一次请求同时拿 Qoder 的 (剩余, 累计已用);读不到返回 (-1, -1)。
    /// remaining = user_quota.remaining + add_on_quota.remaining
    /// used      = user_quota.used      + add_on_quota.used
    /// 余额路径同样走续期,并把新 refresh_token 经 onRenewed 回写。
    static func qoderHeldAndUsed(_ region: String, _ token: String, _ uid: String,
                                         _ machineId: String, _ proxy: String,
                                         _ refreshToken: String = "",
                                         onRenewed: ((String, String) -> Void)? = nil) async -> (Int, Int) {
        if lcBlank(token) && lcBlank(refreshToken) { return (-1, -1) }
        let base = lcTrim(region).lowercased() == "intl"
            ? "https://openapi.qoder.sh"
            : "https://openapi.qoder.com.cn"

        func renew(_ rt: String) async -> (String, String)? {
            if lcBlank(rt) { return nil }
            do {
                let h = ["Content-Type": "application/json",
                         "Accept": "application/json",
                         "User-Agent": "Qoder"]
                let body = JObject().put("refresh_token", lcTrim(rt)).toString()
                let (code, text) = try await post(base + "/api/v1/deviceToken/refresh", h,
                                                  body: body, proxy: proxy)
                if !(200...299).contains(code) { return nil }
                let d = parse(text)
                var nt = JSONKit.str(d["device_token"])
                if lcBlank(nt) { nt = JSONKit.str(d["token"]) }
                if lcBlank(nt) { return nil }
                var rf = JSONKit.str(d["refresh_token"])
                if lcBlank(rf) { rf = lcTrim(rt) }
                return (nt, rf)
            } catch {
                return nil
            }
        }

        func headers(_ t: String) -> [String: String] {
            var h = [
                "Accept": "application/json",
                "Authorization": "Bearer " + t,
                "Cosy-ClientType": "10",
                "Cosy-Version": "0.3.3",
                "Cosy-MachineOS": "windows",
                "User-Agent": "Qoder",
            ]
            if !lcBlank(machineId) { h["Cosy-MachineId"] = lcTrim(machineId) }
            return h
        }

        func sums(_ doc: JSONDict) -> (Int, Int) {
            func rem(_ key: String) -> Int {
                (doc[key] as? JSONDict).map { JSONKit.int($0["remaining"], 0) } ?? 0
            }
            func used(_ key: String) -> Int {
                (doc[key] as? JSONDict).map { JSONKit.int($0["used"], 0) } ?? 0
            }
            return (rem("user_quota") + rem("add_on_quota"),
                    used("user_quota") + used("add_on_quota"))
        }

        do {
            var tok = lcTrim(token)
            if lcBlank(tok) {
                guard let r = await renew(refreshToken) else { return (-1, -1) }
                tok = r.0
                if !lcBlank(r.1) && r.1 != refreshToken {
                    onRenewed?(r.0, r.1)
                }
            }
            var (code, text) = try await get(base + "/api/v1/me/usage", headers(tok), proxy: proxy)
            if (code == 401 || code == 403) && !lcBlank(refreshToken) {
                if let r = await renew(refreshToken) {
                    tok = r.0
                    if !lcBlank(r.1) && r.1 != refreshToken {
                        onRenewed?(r.0, r.1)
                    }
                    let again = try await get(base + "/api/v1/me/usage", headers(tok), proxy: proxy)
                    code = again.0
                    text = again.1
                }
            }
            if !(200...299).contains(code) { return (-1, -1) }
            return sums(parse(text))
        } catch {
            return (-1, -1)
        }
    }

    // ── MiniMax Code(每日签到,7 天一轮)───────────────────────────────
    //
    // GET  https://agent.minimax.cn/minimax-cloud/api/v1/signin/status
    // POST https://agent.minimax.cn/minimax-cloud/api/v1/signin/claim  body {}
    // 信封 {data:{...}, base_resp:{status_code,status_msg}}
    // status: 1=Upcoming 2=Claimable 3=Claimed 4=Disabled;claim_result: 1=Claimed 2=AlreadyClaimed
    // 必须带签名:x-timestamp=秒级 unix;x-signature=md5(str(second)+SALT+body);
    //            yy=md5(encodeURIComponent(path+"?"+query)+"_"+(body?:"{}")+md5(str(nowMs))+"ooui")
    static func minimax(_ token: String, _ userId: String, _ deviceId: String,
                        _ proxy: String) async -> CheckinResult {
        if lcBlank(token) {
            return CheckinResult(provider: "minimax", status: "fail",
                message: "缺少 accessToken：填网页端 localStorage['_token'] 的值，" +
                    "或在本机登录 MiniMax Code 后点「读取本机凭据」")
        }

        func signed(_ path: String, _ body: String = "", isPost: Bool = false) async throws -> (Int, String) {
            let (query, nowMs) = mmParams(userId, token, deviceId)
            let h = mmSignHeaders(token, path, query, nowMs, body)
            let url = "https://agent.minimax.cn\(path)?\(query)"
            return isPost
                ? try await post(url, h, body: lcBlank(body) ? "{}" : body, proxy: proxy)
                : try await get(url, h, proxy: proxy)
        }

        // 先判 HTTP 状态码,再判 JSON:认证失败有的节点直接回 HTML / 空 body,
        // 401 的语义不能被「响应非 JSON」吞掉。
        func unwrap(_ text: String, _ code: Int) -> (JSONDict?, String) {
            guard let doc = JSONKit.parseObj(text) else {
                if code == 401 || code == 403 {
                    return (nil, "token 无效或已过期（HTTP \(code)）：请重新「网页登录 MiniMax」取一份新的 " +
                        "localStorage['_token']，或在客户端里重新登录后点「读取本机凭据」")
                }
                if code >= 400 {
                    return (nil, "HTTP \(code)：\(String(text.prefix(160)))")
                }
                return (nil, "响应非 JSON（HTTP \(code)）：\(String(text.prefix(160)))")
            }
            let br = doc["base_resp"] as? JSONDict
            let sc = br.map { JSONKit.int($0["status_code"], 0) } ?? 0
            if sc != 0 {
                let m = "接口返回错误 \(sc)：\(JSONKit.str(br?["status_msg"]))"
                return (nil, m.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard let data = doc["data"] as? JSONDict else {
                // 认证失败时服务端返回 401 + {"error":"invalid access token"},
                // 既没有 base_resp 也没有 data —— 不能笼统报「响应缺少 data」。
                var errText = JSONKit.str(doc["error"])
                if lcBlank(errText) { errText = JSONKit.str(doc["message"]) }
                errText = errText.trimmingCharacters(in: .whitespacesAndNewlines)
                if code == 401 || code == 403 {
                    let hint = lcBlank(errText) ? "" : "（\(errText)）"
                    return (nil, "token 无效或已过期\(hint)：请重新「网页登录 MiniMax」取一份新的 " +
                        "localStorage['_token']，或在客户端里重新登录后点「读取本机凭据」")
                }
                if code >= 400 {
                    return (nil, "HTTP \(code)：\(lcBlank(errText) ? String(text.prefix(160)) : errText)")
                }
                return (nil, "响应缺少 data" + (lcBlank(errText) ? "" : "（\(errText)）"))
            }
            return (data, "")
        }

        /// 连续签到天数:从 is_today 往前数 status==3 的项。
        func streakOf(_ panel: JSONDict) -> Int {
            guard let arr = panel["days"] as? [Any] else { return 0 }
            var days = arr.compactMap { $0 as? JSONDict }
            days.sort { JSONKit.int($0["day_no"], 0) < JSONKit.int($1["day_no"], 0) }
            guard let idx = days.firstIndex(where: { JSONKit.bool($0["is_today"], false) }) else {
                return 0
            }
            var start = idx
            let cur = JSONKit.int(days[idx]["status"], 0)
            if cur != 3 { start = cur == 2 ? idx - 1 : -1 }
            var n = 0
            while start >= 0 && JSONKit.int(days[start]["status"], 0) == 3 {
                n += 1
                start -= 1
            }
            return n
        }

        func todayOf(_ panel: JSONDict) -> JSONDict? {
            guard let arr = panel["days"] as? [Any] else { return nil }
            for d in arr {
                if let dd = d as? JSONDict, JSONKit.bool(dd["is_today"], false) { return dd }
            }
            return nil
        }

        do {
            let (sc, st) = try await signed("/minimax-cloud/api/v1/signin/status")
            let (data, err) = unwrap(st, sc)
            guard let data = data else {
                return CheckinResult(provider: "minimax", status: "fail", message: err)
            }
            if let today = todayOf(data), JSONKit.int(today["status"], 0) == 3 {
                let n = streakOf(data)
                let (held, used) = await minimaxHeldAndUsed(token, userId, deviceId, proxy)
                var msg = "今日已签到（第 \(JSONKit.int(today["day_no"], 0)) 天，" +
                    "\(JSONKit.int(today["points"], 0)) 分）"
                if n > 0 { msg += " · 连签 \(n) 天" }
                return CheckinResult(provider: "minimax", status: "already", message: msg,
                                     totalPoints: held, streakDays: n, usedPoints: used)
            }

            let (cc, ct) = try await signed("/minimax-cloud/api/v1/signin/claim", "{}", isPost: true)
            let (cd, cerr) = unwrap(ct, cc)
            guard let cd = cd else {
                return CheckinResult(provider: "minimax", status: "fail", message: cerr)
            }
            let result = JSONKit.int(cd["claim_result"], -1)
            let points = JSONKit.int(cd["points"], 0)
            let panel = (cd["panel"] as? JSONDict) ?? [:]
            let n = panel.isEmpty ? 0 : streakOf(panel)
            // 一次请求同时拿「当前可用 / 累计已用」,签到结果里没有这两个数
            let (held, used) = await minimaxHeldAndUsed(token, userId, deviceId, proxy)
            if result == 1 {
                var msg = "签到成功 +\(points) 分（第 \(JSONKit.int(cd["day_no"], 0)) 天）"
                if n > 0 { msg += " · 连签 \(n) 天" }
                return CheckinResult(provider: "minimax", status: "success", message: msg,
                                     points: points > 0 ? "+\(points)" : "",
                                     totalPoints: held, streakDays: n, usedPoints: used)
            }
            if result == 2 {
                var msg = "今日已签到（第 \(JSONKit.int(cd["day_no"], 0)) 天，\(points) 分）"
                if n > 0 { msg += " · 连签 \(n) 天" }
                return CheckinResult(provider: "minimax", status: "already", message: msg,
                                     totalPoints: held, streakDays: n, usedPoints: used)
            }
            return CheckinResult(provider: "minimax", status: "fail",
                                 message: "签到未成功（claim_result=\(result)）")
        } catch {
            return netFail("minimax", error)
        }
    }

    /// 一次请求同时拿 MiniMax 的 (剩余, 累计已用);读不到返回 (-1, -1)。
    /// remaining = Σ remaining_amount,used = Σ consumed_amount(都是字符串金额)。
    static func minimaxHeldAndUsed(_ token: String, _ userId: String,
                                           _ deviceId: String, _ proxy: String) async -> (Int, Int) {
        if lcBlank(token) { return (-1, -1) }
        do {
            let (sb, now) = mmParams(userId, token, deviceId)
            let path = "/minimax-cloud/api/v1/credit/details"
            let h = mmSignHeaders(token, path, sb, now, "")
            let (code, text) = try await get("https://agent.minimax.cn\(path)?\(sb)", h, proxy: proxy)
            if !(200...299).contains(code) { return (-1, -1) }
            let doc = parse(text)
            guard let arr = doc["details"] as? [Any] else { return (-1, -1) }
            var sum = 0.0
            var usedSum = 0.0
            for d in arr {
                guard let dd = d as? JSONDict else { continue }
                sum += Double(JSONKit.str(dd["remaining_amount"])) ?? 0.0
                usedSum += Double(JSONKit.str(dd["consumed_amount"])) ?? 0.0
            }
            return (Int(sum), Int(usedSum))
        } catch {
            return (-1, -1)
        }
    }

    /// MiniMax 签名请求的公共 query(顺序敏感,用数组保序;每个请求都重新算 unix)。
    private static func mmParams(_ userId: String, _ token: String,
                                 _ deviceId: String) -> (String, Int64) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let q: [(String, String)] = [
            ("device_platform", "web"), ("biz_id", "3"), ("app_id", "3001"),
            ("version_code", MM_APP_VERSION_CODE), ("unix", String(now)),
            ("timezone_offset", "28800"), ("is_desktop", "1"),
            ("desktop_version", MM_DESKTOP_VERSION), ("sys_language", "zh"), ("lang", "zh"),
            ("uuid", MmFingerprint.uuid(userId, token)),
            ("device_id", MmFingerprint.deviceId(deviceId, userId, token)),
            ("os_name", "Windows"), ("browser_name", "Chrome"), ("device_memory", "16"),
            ("cpu_core_num", "20"), ("browser_language", "zh-CN"),
            ("browser_platform", "Win32"), ("user_id", lcBlank(userId) ? "0" : userId),
            ("screen_width", "1920"), ("screen_height", "1080"), ("client", "desktop"),
        ]
        let sb = q.map { mmUrlEncode($0.0) + "=" + mmUrlEncode($0.1) }.joined(separator: "&")
        return (sb, now)
    }

    /// MiniMax 签名头:yy + x-timestamp + x-signature + token 双通道。
    ///
    /// 认证头按 token 形态二选一:桌面客户端 token(mmoat_ 开头)→ Authorization: Bearer;
    /// 网页端 localStorage['_token'](裸串)→ 只认裸 token 头(无条件都发会被部分节点按 401 处理)。
    private static func mmSignHeaders(_ token: String, _ path: String, _ query: String,
                                      _ nowMs: Int64, _ body: String) -> [String: String] {
        let second = nowMs / 1000
        let full = "\(path)?\(query)"
        let enc = mmUrlEncode(full).replacingOccurrences(of: "+", with: "%20")
        let yy = lcMd5(enc + "_" + (lcBlank(body) ? "{}" : body) + lcMd5(String(nowMs)) + MM_YY_SUFFIX)
        let trimmed = lcTrim(token)
        var h: [String: String] = [
            "User-Agent": MM_UA,
            "Origin": "https://agent.minimax.cn",
            "Referer": "https://agent.minimax.cn/",
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "yy": yy,
            "x-timestamp": String(second),
            "x-signature": lcMd5(String(second) + MM_SIGNATURE_SALT + body),
            "token": trimmed,
        ]
        if trimmed.hasPrefix("mmoat_") {
            h["Authorization"] = "Bearer " + trimmed
        }
        return h
    }

    // ── 华为码道 Cookie 工具(仅本文件定义的部分;签到主体由 HwCheckin 负责)──

    /// Cookie 里有没有 CSRF 令牌(cftk)。
    /// cookie 名必须逐字对齐首页 HTML 里硬写的 devclouddevuibjtcftk
    /// (前缀 devclouddevuibj,少一个 j 就永远取不到 → csrf validate fail.)。
    static func hwHasCftk(_ cookie: String) -> Bool {
        !lcBlank(hwCftk(cookie))
    }

    /// 从 cookie 串里取 CSRF 令牌(cftk 头的值):按候选名精确比对,值要 URL 解码
    /// (前端写 cookie 时 encodeURIComponent,读回来要 decode,不解码等于发错令牌)。
    private static func hwCftk(_ cookie: String) -> String {
        if lcBlank(cookie) { return "" }
        var pairs: [String: String] = [:]
        for raw in cookie.components(separatedBy: ";") {
            let part = raw.trimmingCharacters(in: .whitespaces)
            guard let r = part.range(of: "=") else { continue }
            let eq = part.distance(from: part.startIndex, to: r.lowerBound)
            if eq <= 0 { continue }
            pairs[String(part[part.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)] =
                String(part[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        for name in HW_CFTK_CANDIDATES {
            guard let raw = pairs[name], !lcBlank(raw) else { continue }
            let out = hwPctDecode(raw)
            if !lcBlank(out) { return out }
        }
        return ""
    }

    /// 只解 %XX,不把 + 当空格 —— 等价于 JS 的 decodeURIComponent。
    /// (不能用 application/x-www-form-urlencoded 解码:会把 + 转成空格,
    /// CSRF 令牌里的 + 是合法字符,一转空格就是错令牌。)
    private static func hwPctDecode(_ s: String) -> String {
        if !s.contains("%") { return s }
        let chars = Array(s)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "%" && i + 2 < chars.count {
                let hex = String(chars[i + 1]) + String(chars[i + 2])
                if let v = UInt8(hex, radix: 16) {
                    bytes.append(v)
                    i += 3
                    continue
                }
            }
            // 多字节 UTF-8 被拆成字节串后按 UTF-8 重组(与 Kotlin 的 ISO-8859-1 往返一致);
            // 令牌通常是 ASCII,一般走不到这条分支。
            let v = c.unicodeScalars.first?.value ?? 63
            bytes.append(v <= 255 ? UInt8(v) : UInt8(63))
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
