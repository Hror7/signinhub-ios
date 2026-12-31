import Foundation
import CryptoKit

// MARK: - WorkBuddy(腾讯 CodeBuddy / workbuddy.ai)全家桶 —— iOS 移植(单文件)
//
// 对应 Android 源(SigninHub-3.2.3,逐行移植;URL / 请求头 / 业务码 / 中文文案逐字保留):
//   WbMulti.kt    -> WbApi(UA、EP_CN/EP_AI、OAuth plugin 流 auth/state + auth/token + login/account、
//                           /v2/plugin/auth/token/refresh 续期、checkin-activity-status + daily-checkin
//                           签到、get-user-resource 逐包 min() 余额口径 fetchTotal、fetchStatus)
//   AuthHelpers.kt(object WbAuth) + LocalCheckin.kt(workbuddy / heldCredits / noActivityText)
//                 -> WbAuth(refreshToken 续期 + 401/403 自动重试的单账号签到,成功后续期结果回写 SettingsStore)
//   WbAssets.kt   -> WbAssets(余额明细 balance / 赠送包过期预警 expiring / 官方汇总 summary /
//                           合并卡片 card / saveCache + loadCache,键 json_/ts_/ttl_ 与 Kotlin 一致)
//   WbGrowth.kt   -> WbGrowth(成长中心:任务列表/资料/一键任务 runTasks/领奖 claimAll/桌面与 web
//                           行为上报/对话 chatCompletion/每日任务 dailyCard + runDaily/热力图 heatCells)
//   LocalApi.kt   里成长中心的缓存口径(growth_<uid>/daily_<uid> 120s、heat_<uid> 600s、
//                 runTasks 后写 {"stale":true} 失效标记)一并并入 overview/dailyCard/heatCells/runTasks
//                 —— iOS 侧没有独立 LocalApi 层,缓存逻辑放进本文件才能保证口径一致。
//
// 差异要点:
//   1. OkHttp -> SHHTTP;协程 -> async/await;JSONObject/JSONArray -> JSONDict/JObject/JArray;
//      kotlin delay(ms) -> WbKit.sleep。
//   2. 超时对齐各 client 的 callTimeout:WbApi/WbAuth 30s、WbAssets 25s、WbGrowth 35s、
//      单账号签到(LocalCheckin)35s。
//   3. WbApi.checkin 结束时顺带 WbAccountStore.update 回写(Android 侧由调用方
//      CheckinRunner/LocalApi 回写;iOS 把回写并入本函数,调用方拿到的返回值同样可再落库)。
//   4. OkHttp addHeader 允许同名头重复(claim/reportWeb 的 UA、Accept 会被 extra 覆盖成两条),
//      [String:String] 头模型只保留一条,取 extra 里的最终值。
//   5. LocalCheckin 的 certificatePinner 证书固定不复刻(URLSession 无等价 API,走系统信任链);
//      WbApi 的 OkHttp 显式 connect/read 超时拆分也无对应 API,统一用单值 timeout。
//   6. balance/summary/expiring 失败抛 WbApiError(RuntimeException 对应),由 card() 兜底;
//      余额口径逐包 min(CapacityRemainPrecise, CycleCapacityRemainPrecise) 与 -1 兜底保持一致。

/// Kotlin RuntimeException 的对应物(message 与 Kotlin 抛出的文案逐字一致)。
struct WbApiError: Error { let message: String }

/// 移植共用小工具(System.currentTimeMillis / delay / e.message)。
enum WbKit {
    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func sleep(_ ms: Int) async {
        if ms > 0 { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
    }

    /// Kotlin `e.message ?: 兜底`:WbApiError 直接取 message,其余取 localizedDescription。
    static func errText(_ e: Error) -> String {
        if let w = e as? WbApiError, !w.message.isEmpty { return w.message }
        let m = e.localizedDescription
        return m.isEmpty ? "未知错误" : m
    }
}

// MARK: - WbApi(源:WbMulti.kt)

enum WbApi {
    static let UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"
    static let EP_CN = "https://www.codebuddy.cn"
    static let EP_AI = "https://www.workbuddy.ai"
    private static let PLUGIN = "/v2/plugin"

    static func isAi(_ v: String) -> Bool { v == "ai" }
    static func endpoint(_ v: String) -> String { isAi(v) ? EP_AI : EP_CN }
    static func platform(_ v: String) -> String { isAi(v) ? "workbuddy-ai" : "workbuddy" }

    // ---- HTTP(req;callTimeout 30s,网络异常 -> {code:-1,message},非 JSON -> {code:http码,message}) ----
    private static func req(_ url: String, _ method: String, _ body: String?, _ headers: [String: String]) async -> JSONDict {
        var hs: [String: String] = ["User-Agent": UA, "Content-Type": "application/json"]
        for (k, v) in headers where !v.isEmpty { hs[k] = v }
        let r: SHResp
        if method == "POST" {
            r = await SHHTTP.postJSON(url, body ?? "{}", headers: hs, timeout: 30)
        } else {
            r = await SHHTTP.get(url, headers: hs, timeout: 30)
        }
        if r.status == 0 {
            // Kotlin catch 分支:JSONObject().put("code", -1).put("message", e.message ?: "网络错误")
            return JObject().put("code", -1).put("message", r.errorText.isEmpty ? "网络错误" : r.errorText).asDict
        }
        if let o = JSONKit.parseObj(r.text) { return o }
        return JObject().put("code", r.status).put("message", String(r.text.prefix(300))).asDict
    }

    private static func ok(_ o: JSONDict) -> Bool {
        let c = JSONKit.int64(o["code"], -1)
        return c == 0 || c == 200
    }

    // ---- OAuth plugin 流 ----
    struct WbOAuthStart { let state: String; let authUrl: String }
    struct WbTokenBundle { let accessToken: String; let domain: String; let refreshToken: String; let expiresAt: Int64 }

    static func oauthStart(_ variant: String) async -> WbOAuthStart? {
        let o = await req(endpoint(variant) + PLUGIN + "/auth/state?platform=" + platform(variant), "POST", "{}", [:])
        guard let d = o["data"] as? JSONDict else { return nil }
        let state = JSONKit.str(d["state"], "")
        if state.isEmpty { return nil }
        var url = JSONKit.str(d["authUrl"], JSONKit.str(d["auth_url"], JSONKit.str(d["url"], "")))
        if url.isEmpty { url = endpoint(variant) + "/login?state=" + state }
        return WbOAuthStart(state: state, authUrl: url)
    }

    /// 返回 (accessToken, domain, refreshToken, expiresAt) 或 nil(未授权)
    static func oauthPoll(_ variant: String, _ state: String) async -> WbTokenBundle? {
        let o = await req(endpoint(variant) + PLUGIN + "/auth/token?state=" + state, "GET", nil, [:])
        if !ok(o) { return nil }
        guard let d = o["data"] as? JSONDict else { return nil }
        let at = JSONKit.str(d["accessToken"], JSONKit.str(d["access_token"], ""))
        if at.isEmpty { return nil }
        let rt = JSONKit.str(d["refreshToken"], JSONKit.str(d["refresh_token"], ""))
        var exp = JSONKit.int64(d["expiresAt"], 0)
        if exp >= 1 && exp <= 9_999_999_999 { exp *= 1000 }
        return WbTokenBundle(accessToken: at, domain: JSONKit.str(d["domain"], ""), refreshToken: rt, expiresAt: exp)
    }

    static func fetchProfile(_ variant: String, _ state: String, _ accessToken: String, _ domain: String) async -> JSONDict? {
        var h: [String: String] = ["Authorization": "Bearer " + accessToken]
        if !domain.isEmpty { h["X-Domain"] = domain }
        let o = await req(endpoint(variant) + PLUGIN + "/login/account?state=" + state, "GET", nil, h)
        return o["data"] as? JSONDict
    }

    // ---- auth headers for checkin ----
    private static func authHeaders(_ acc: WbAccount) -> [String: String] {
        var h: [String: String] = [
            "Authorization": "Bearer " + acc.accessToken,
            "Accept": "application/json, text/plain, */*",
        ]
        if !acc.uid.isEmpty { h["X-User-Id"] = acc.uid }
        if !acc.enterpriseId.isEmpty {
            h["X-Enterprise-Id"] = acc.enterpriseId
            h["X-Tenant-Id"] = acc.enterpriseId
        }
        if !acc.domain.isEmpty { h["X-Domain"] = acc.domain }
        return h
    }

    private static func base(_ acc: WbAccount) -> String {
        if isAi(acc.variant) { return EP_AI }
        let d = acc.domain.lowercased()
        if d == "workbuddy.cn" || d == "www.workbuddy.cn" { return "https://www.workbuddy.cn" }
        return EP_CN
    }

    // ---- refresh(/v2/plugin/auth/token/refresh;头 X-Auth-Refresh-Source: plugin) ----
    static func refresh(_ acc: WbAccount) async -> WbAccount? {
        if acc.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        var h = authHeaders(acc)
        h["X-Refresh-Token"] = acc.refreshToken
        h["X-Auth-Refresh-Source"] = "plugin"
        let o = await req(endpoint(acc.variant) + PLUGIN + "/auth/token/refresh", "POST", "{}", h)
        if !ok(o) { return nil }
        guard let d = o["data"] as? JSONDict else { return nil }
        let at = JSONKit.str(d["accessToken"], JSONKit.str(d["access_token"], ""))
        if at.isEmpty { return nil }
        let rt = JSONKit.str(d["refreshToken"], JSONKit.str(d["refresh_token"], acc.refreshToken))
        var exp = JSONKit.int64(d["expiresAt"], 0)
        if exp >= 1 && exp <= 9_999_999_999 { exp *= 1000 }
        var out = acc
        out.accessToken = at
        out.refreshToken = rt.isEmpty ? acc.refreshToken : rt
        out.expiresAt = exp
        return out
    }

    // ---- checkin ----
    /// 「该账号没有可领的签到活动」的统一文案(国际版没有签到活动,只能读余额)。
    private static func noActivityText(_ acc: WbAccount) -> String {
        isAi(acc.variant) ? "国际版账号没有签到活动（只能读余额）" : "该账号当前没有可领取的签到活动"
    }

    /// 打上游 + 顺带刷新 token;写回 lastStatus/lastMessage/totalPoints/streakDays 并回写存储。
    static func checkin(_ acc: WbAccount) async -> WbAccount {
        var a = acc
        // 先刷新(有 refreshToken 且可续期时顺带换新)
        if let r = await refresh(a) { a = r }
        var st = await req(base(a) + "/v2/billing/meter/checkin-activity-status", "POST", "{}", authHeaders(a))
        if !ok(st) && !a.refreshToken.isEmpty {
            if let r = await refresh(a) {
                a = r
                st = await req(base(a) + "/v2/billing/meter/checkin-activity-status", "POST", "{}", authHeaders(a))
            }
        }
        let data = st["data"] as? JSONDict
        // 只有 code == -1(req 网络异常/非 JSON 兜底)才是真失败;
        // code != 0 或没有 data 按官方客户端语义当作「没有活动」。
        if JSONKit.int64(st["code"], -1) == -1 {
            var out = a
            out.lastStatus = "fail"
            out.lastMessage = "查询失败：" + JSONKit.str(st["message"], JSONKit.str(st["msg"], "网络错误"))
            out.lastCheckAt = WbKit.nowMs()
            WbAccountStore.update(out)
            return out
        }
        if !ok(st) || data == nil {
            let m60 = String(JSONKit.str(st["msg"], "").prefix(60))
            var out = a
            out.lastStatus = "already"
            out.lastMessage = noActivityText(a) + (m60.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : " · " + m60)
            out.lastCheckAt = WbKit.nowMs()
            out.totalPoints = await heldTotal(a)
            WbAccountStore.update(out)
            return out
        }
        let d = data!
        // active=false 同样等于「本期没有活动」
        if !JSONKit.bool(d["active"], true) {
            var out = a
            out.lastStatus = "already"
            out.lastMessage = noActivityText(a) + " · 活动未开启或已结束"
            out.lastCheckAt = WbKit.nowMs()
            out.totalPoints = await heldTotal(a)
            WbAccountStore.update(out)
            return out
        }
        // 持有积分一律走余额口径;total_credits 是活动累计,不能当余额
        let streakPts = JSONKit.int(d["streak_days"], -1)
        if JSONKit.bool(d["today_checked_in"], false) {
            let streak = JSONKit.int(d["streak_days"], 0)
            let credit = JSONKit.int(d["today_credit"], JSONKit.int(d["daily_credit"], 0))
            var out = a
            out.lastStatus = "already"
            out.lastMessage = "今日已签到" + (streak > 0 ? " · 连续\(streak) 天" : "") + (credit > 0 ? " · 今日\(credit) 积分" : "")
            out.lastCheckAt = WbKit.nowMs()
            out.totalPoints = await heldTotal(a)
            out.streakDays = streakPts
            WbAccountStore.update(out)
            return out
        }
        var cl = await req(base(a) + "/v2/billing/meter/daily-checkin", "POST", "{}", authHeaders(a))
        if !ok(cl) && !a.refreshToken.isEmpty {
            if let r = await refresh(a) {
                a = r
                cl = await req(base(a) + "/v2/billing/meter/daily-checkin", "POST", "{}", authHeaders(a))
            }
        }
        if !ok(cl) {
            // 10001 = 风控/网关层拒绝(桌面端额外带 X-Device-Token,手机端拿不到),如实说没有可领的活动。
            let m60 = String(JSONKit.str(cl["msg"], "").prefix(60))
            var out = a
            out.lastStatus = "already"
            out.lastMessage = noActivityText(a) + (m60.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : " · " + m60)
            out.lastCheckAt = WbKit.nowMs()
            out.totalPoints = await heldTotal(a)
            out.streakDays = streakPts
            WbAccountStore.update(out)
            return out
        }
        let cd = (cl["data"] as? JSONDict) ?? [:]
        let g = JSONKit.int(cd["credit"], JSONKit.int(cd["today_credit"], 0))
        let streakAfter = JSONKit.int(cd["streak_days"], streakPts)
        var out = a
        out.lastStatus = "success"
        out.lastMessage = "签到成功" + (g > 0 ? " · +\(g) 积分" : "") + (streakAfter > 0 ? " · 连续\(streakAfter) 天" : "")
        out.lastCheckAt = WbKit.nowMs()
        out.totalPoints = await heldTotal(a)
        out.streakDays = streakAfter
        WbAccountStore.update(out)
        return out
    }

    /// 账号当前持有积分(余额口径),失败返回 -1。
    static func fetchTotal(_ acc: WbAccount) async -> Int {
        await heldTotal(acc)
    }

    /// 只查签到状态,不签到。返回 {ok, active, checked_in, streak_days, today_credit}。
    static func fetchStatus(_ acc: WbAccount) async -> JSONDict {
        var a = acc
        var st = await req(base(a) + "/v2/billing/meter/checkin-activity-status", "POST", "{}", authHeaders(a))
        if !ok(st) && !a.refreshToken.isEmpty {
            if let r = await refresh(a) {
                a = r
                st = await req(base(a) + "/v2/billing/meter/checkin-activity-status", "POST", "{}", authHeaders(a))
            }
        }
        if !ok(st) { return JObject().put("ok", false).asDict }
        let d = (st["data"] as? JSONDict) ?? [:]
        return JObject()
            .put("ok", true)
            .put("active", JSONKit.bool(d["active"], true))
            .put("checked_in", JSONKit.bool(d["today_checked_in"], false))
            .put("streak_days", JSONKit.int(d["streak_days"], -1))
            .put("today_credit", JSONKit.int(d["today_credit"], JSONKit.int(d["daily_credit"], 0)))
            .asDict
    }

    /// 余额口径求和:逐包取 min(CapacityRemainPrecise, CycleCapacityRemainPrecise)。
    /// 不用 checkin-activity-status 的 total_credits(那是「活动累计发放」,当余额会严重虚高)。
    private static func heldTotal(_ acc: WbAccount) async -> Int {
        let r = await SHHTTP.postJSON(base(acc) + "/v2/billing/meter/get-user-resource", "{}",
                                      headers: authHeaders(acc), timeout: 30)
        if r.status != 200 { return -1 }
        guard let o = JSONKit.parseObj(r.text) else { return -1 }
        guard let accounts = ((((o["data"] as? JSONDict)?["Response"] as? JSONDict)?["Data"] as? JSONDict)?["Accounts"] as? [Any]) else {
            return -1
        }
        var sum = 0.0
        for item in accounts {
            guard let a = item as? JSONDict else { continue }
            let rem = JSONKit.dbl(a["CapacityRemainPrecise"], 0.0)
            let cycSize = JSONKit.dbl(a["CycleCapacitySizePrecise"], 0.0)
            var cyc: Double? = nil
            if let n = a["CycleCapacityRemainPrecise"] as? NSNumber { cyc = n.doubleValue }
            else if let s = a["CycleCapacityRemainPrecise"] as? String { cyc = Double(s) }
            sum += (cyc != nil && cycSize > 0) ? min(rem, cyc!) : rem
        }
        return Int(sum.isFinite ? sum : 0)
    }
}

// MARK: - WbAuth(源:AuthHelpers.kt object WbAuth + LocalCheckin.kt workbuddy/heldCredits)

enum WbAuth {
    private static let CN_CHAT = "https://copilot.tencent.com"
    private static let CN_BILLING = "https://www.codebuddy.cn"
    private static let GLOBAL = "https://www.workbuddy.ai"
    private static let UA = "CLI/2.63.2 CodeBuddy/2.63.2"
    private static let WB_UA = "CLI/2.63.2 CodeBuddy/2.63.2"

    /// 用 refreshToken 换新 accessToken;成功返回 (accessToken, refreshToken)。
    /// 兼容两种信封:{code:0,data:{...}} 或直接 {...}。头 X-Auth-Refresh-Source: workbuddy。
    static func refresh(_ refreshToken: String, _ global: Bool) async -> (String, String)? {
        if refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        let base = global ? GLOBAL : CN_CHAT
        let ref = global ? GLOBAL : CN_BILLING
        let headers: [String: String] = [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": ref,
            "Referer": ref + "/",
            "User-Agent": UA,
            "X-Refresh-Token": refreshToken,
            "X-Auth-Refresh-Source": "workbuddy",
        ]
        let r = await SHHTTP.postJSON("\(base)/v2/plugin/auth/token/refresh", "{}", headers: headers, timeout: 30)
        guard let env = JSONKit.parseObj(r.text) else { return nil }
        let d = (env["data"] as? JSONDict) ?? env
        let code = JSONKit.int(env["code"], 0)
        if env["code"] != nil && code != 0 { return nil }
        let at = JSONKit.str(d["accessToken"], JSONKit.str(d["access_token"], ""))
        if at.isEmpty { return nil }
        let rt = JSONKit.str(d["refreshToken"], JSONKit.str(d["refresh_token"], refreshToken))
        return (at, rt.isEmpty ? refreshToken : rt)
    }

    /// 带续期的 WorkBuddy 签到:凭据被拒且可续期时自动刷新并重试一次,成功后把新 token 写回设置。
    static func runCheckin(_ s: AppSettings) async -> CheckinResult {
        var res = await workbuddyCheckin(s.wbToken, s.wbUid, s.wbEnterpriseId, s.wbDomain, s.wbGlobal)
        let rejected = res.status == "fail" &&
            (res.message.contains("凭据被拒绝") || res.message.contains("401") || res.message.contains("403"))
        if rejected && !s.wbRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let fresh = await refresh(s.wbRefreshToken, s.wbGlobal) {
                var s2 = s
                s2.wbToken = fresh.0
                s2.wbRefreshToken = fresh.1
                SettingsStore.save(s2)
                res = await workbuddyCheckin(fresh.0, s.wbUid, s.wbEnterpriseId, s.wbDomain, s.wbGlobal)
            }
        }
        return res
    }

    // ---- LocalCheckin.workbuddy 的移植 ----

    private static func noActivityText(_ global: Bool) -> String {
        global ? "国际版账号没有签到活动（只能读余额）" : "该账号当前没有可领取的签到活动"
    }

    /// LocalCheckin.post(callTimeout 35s)。第三个元素是传输层错误文案(对应 Kotlin 的 e.message)。
    private static func post(_ url: String, _ headers: [String: String], _ body: String = "{}") async -> (Int, String, String) {
        let r = await SHHTTP.postJSON(url, body, headers: headers, timeout: 35)
        return (r.status, r.text, r.errorText)
    }

    /// LocalCheckin.parse:非 JSON -> {code:-1, msg: text.take(300)}。
    private static func parse(_ text: String) -> JSONDict {
        JSONKit.parseObj(text) ?? JObject().put("code", -1).put("msg", String(text.prefix(300))).asDict
    }

    /// 账号当前持有的可用积分(与官网「积分明细」口径一致),失败返回 -1。
    private static func heldCredits(_ token: String, _ uid: String, _ enterpriseId: String,
                                    _ domain: String, _ global: Bool) async -> Int {
        let acc = WbAccount(id: "default", uid: uid, enterpriseId: enterpriseId,
                            accessToken: token, domain: domain, variant: global ? "ai" : "cn")
        guard let j = try? await WbAssets.balance(acc) else { return -1 }
        let v = JSONKit.dbl(j["remaining"], -1.0)
        return v >= 0 ? Int(v) : -1
    }

    private static func workbuddyCheckin(_ token: String, _ uid: String, _ enterpriseId: String,
                                         _ domain: String, _ global: Bool) async -> CheckinResult {
        if token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CheckinResult(provider: "workbuddy", status: "fail", message: "缺少 accessToken：请在设置里填写")
        }
        let base = global ? GLOBAL : CN_BILLING
        let ref = global ? GLOBAL : CN_BILLING
        var headers: [String: String] = [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": ref,
            "Referer": ref + "/",
            "User-Agent": WB_UA,
            "Authorization": "Bearer " + token,
        ]
        if !uid.isEmpty { headers["X-User-Id"] = uid }
        if !enterpriseId.isEmpty {
            headers["X-Enterprise-Id"] = enterpriseId
            headers["X-Tenant-Id"] = enterpriseId
        }
        if !domain.isEmpty { headers["X-Domain"] = domain }

        let (stCode, stText, stErr) = await post("\(base)/v2/billing/meter/checkin-activity-status", headers)
        if stCode == 0 {
            return CheckinResult(provider: "workbuddy", status: "fail",
                                 message: "网络错误：" + (stErr.isEmpty ? "网络异常" : stErr))
        }
        if stCode == 401 || stCode == 403 {
            return CheckinResult(provider: "workbuddy", status: "fail", message: "凭据被拒绝（HTTP \(stCode)），token 可能过期")
        }
        let st = parse(stText)
        let code = JSONKit.int(st["code"], -1)
        let dataOrNull = st["data"] as? JSONDict
        // 官方客户端对「code != 0 或没有 data」的处理是当作没有活动,不是报错。
        if code != 0 || dataOrNull == nil {
            let heldNo = await heldCredits(token, uid, enterpriseId, domain, global)
            var why = String(JSONKit.str(st["msg"], "").prefix(80))
            if why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { why = "上游未返回签到活动" }
            return CheckinResult(
                provider: "workbuddy", status: "already",
                message: noActivityText(global) + " · " + why + (heldNo >= 0 ? " · 当前积分 \(heldNo)" : ""),
                points: "", totalPoints: heldNo, streakDays: -1)
        }
        let data = dataOrNull!
        // active=false 同样等于「本期没有活动」
        if !JSONKit.bool(data["active"], true) {
            let heldNo = await heldCredits(token, uid, enterpriseId, domain, global)
            return CheckinResult(
                provider: "workbuddy", status: "already",
                message: noActivityText(global) + " · 活动未开启或已结束" + (heldNo >= 0 ? " · 当前积分 \(heldNo)" : ""),
                points: "", totalPoints: heldNo, streakDays: -1)
        }
        let checked = JSONKit.bool(data["today_checked_in"], false)
        let streak = JSONKit.int(data["streak_days"], 0)
        let credit = JSONKit.int(data["today_credit"], JSONKit.int(data["daily_credit"], 0))
        var held = await heldCredits(token, uid, enterpriseId, domain, global)
        if checked {
            return CheckinResult(
                provider: "workbuddy", status: "already",
                message: "今日已签到" + (streak > 0 ? " · 连续 \(streak) 天" : "") + (credit > 0 ? " · 今日 \(credit) 积分" : ""),
                points: credit > 0 ? "+\(credit)" : "", totalPoints: held, streakDays: streak)
        }
        let (cCode, cText, cErr) = await post("\(base)/v2/billing/meter/daily-checkin", headers)
        if cCode == 0 {
            return CheckinResult(provider: "workbuddy", status: "fail",
                                 message: "网络错误：" + (cErr.isEmpty ? "网络异常" : cErr))
        }
        if cCode == 401 || cCode == 403 {
            return CheckinResult(provider: "workbuddy", status: "fail", message: "领取时凭据被拒绝（HTTP \(cCode)）")
        }
        let cl = parse(cText)
        let c2 = JSONKit.int(cl["code"], -1)
        if c2 != 0 {
            let heldNo = await heldCredits(token, uid, enterpriseId, domain, global)
            var why = String(JSONKit.str(cl["msg"], "").prefix(80))
            if why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { why = "上游拒绝（code=\(c2)）" }
            return CheckinResult(
                provider: "workbuddy", status: "already",
                message: noActivityText(global) + " · " + why + (heldNo >= 0 ? " · 当前积分 \(heldNo)" : ""),
                points: "", totalPoints: heldNo, streakDays: streak)
        }
        let cd = (cl["data"] as? JSONDict) ?? [:]
        let gained = JSONKit.int(cd["today_credit"], JSONKit.int(cd["daily_credit"], credit))
        let streakAfter = JSONKit.int(cd["streak_days"], streak)
        // 领完再查一次真实余额;查不到就沿用领之前的值(绝不拿 total_credits 顶)
        let heldAfter = await heldCredits(token, uid, enterpriseId, domain, global)
        if heldAfter >= 0 { held = heldAfter }
        return CheckinResult(
            provider: "workbuddy", status: "success",
            message: "签到成功" + (gained > 0 ? " · +\(gained) 积分" : "") + (streakAfter > 0 ? " · 连续 \(streakAfter) 天" : ""),
            points: gained > 0 ? "+\(gained)" : "", totalPoints: held, streakDays: streakAfter)
    }
}

// MARK: - WbAssets(源:WbAssets.kt)

enum WbAssets {
    private static let PREF = "signhub_assets"
    private static let TZ = TimeZone(identifier: "Asia/Shanghai")!

    // 上一次 balance 返回的 PackageCodes,让 expiring 能提前并行(只存内存,不落盘)。
    private static let codesLock = NSLock()
    private static var cachedCodes: [String: [String]] = [:]

    private static func cachedCodesFor(_ uid: String) -> [String]? {
        codesLock.lock(); defer { codesLock.unlock() }
        return cachedCodes[uid]
    }

    private static func setCachedCodes(_ uid: String, _ codes: [String]) {
        codesLock.lock(); defer { codesLock.unlock() }
        cachedCodes[uid] = codes
    }

    private static func base(_ acc: WbAccount) -> String {
        if WbApi.isAi(acc.variant) { return WbApi.EP_AI }
        let d = acc.domain.lowercased()
        if d == "workbuddy.cn" || d == "www.workbuddy.cn" { return "https://www.workbuddy.cn" }
        return WbApi.EP_CN
    }

    /// callTimeout 25s;网络异常 -> (-1, {"err":...})。
    private static func call(_ url: String, _ acc: WbAccount, _ body: String) async -> (Int, String) {
        var hs: [String: String] = [
            "User-Agent": WbApi.UA,
            "Content-Type": "application/json",
            "Accept": "application/json, text/plain, */*",
            "Authorization": "Bearer " + acc.accessToken,
        ]
        if !acc.uid.isEmpty { hs["X-User-Id"] = acc.uid }
        if !acc.enterpriseId.isEmpty {
            hs["X-Enterprise-Id"] = acc.enterpriseId
            hs["X-Tenant-Id"] = acc.enterpriseId
        }
        if !acc.domain.isEmpty { hs["X-Domain"] = acc.domain }
        let r = await SHHTTP.postJSON(url, body, headers: hs, timeout: 25)
        if r.status == 0 {
            return (-1, "{\"err\":" + JSONKit.quote(r.errorText.isEmpty ? "network" : r.errorText) + "}")
        }
        return (r.status, r.text)
    }

    private static func obj(_ text: String) -> JSONDict {
        JSONKit.parseObj(text) ?? JObject().put("code", -1).put("msg", String(text.prefix(300))).asDict
    }

    private static func round2(_ v: Double) -> Double { (v * 100.0).rounded() / 100.0 }

    /// 余额 + 包明细。失败抛异常,由调用方决定怎么退化。
    static func balance(_ acc: WbAccount) async throws -> JSONDict {
        let (code, text) = await call(base(acc) + "/v2/billing/meter/get-user-resource", acc, "{}")
        if code != 200 { throw WbApiError(message: "查询余额 HTTP \(code)") }
        let o = obj(text)
        if o["code"] != nil && JSONKit.int(o["code"], 0) != 0 {
            let c = JSONKit.int(o["code"], -1)
            throw WbApiError(message: "查询余额失败：\(JSONKit.str(o["msg"], "code=\(c)"))")
        }
        let accounts = ((((o["data"] as? JSONDict)?["Response"] as? JSONDict)?["Data"] as? JSONDict)?["Accounts"] as? [Any]) ?? []

        var total = 0.0
        var usedSum = 0.0
        var capSum = 0.0
        var codes: [String] = []
        let pkgs = JArray()
        for item in accounts {
            guard let a = item as? JSONDict else { continue }
            let rem = JSONKit.dbl(a["CapacityRemainPrecise"], 0.0)
            let cycSize = JSONKit.dbl(a["CycleCapacitySizePrecise"], 0.0)
            var cyc: Double? = nil
            if let n = a["CycleCapacityRemainPrecise"] as? NSNumber { cyc = n.doubleValue }
            else if let s = a["CycleCapacityRemainPrecise"] as? String { cyc = Double(s) }
            let avail = (cyc != nil && cycSize > 0) ? min(rem, cyc!) : rem
            total += avail
            usedSum += JSONKit.dbl(a["CapacityUsedPrecise"], 0.0)
            capSum += JSONKit.dbl(a["CapacitySizePrecise"], 0.0)
            let pc = JSONKit.str(a["PackageCode"], "")
            if !pc.isEmpty { codes.append(pc) }
            pkgs.putObj { p in
                p.put("name", JSONKit.str(a["PackageName"], ""))
                p.put("code", pc)
                p.put("remain", round2(avail))
                if let cycV = cyc { p.put("cycle_remain", round2(cycV)) } else { p.putNull("cycle_remain") }
                p.put("total_remain", round2(rem))
                p.put("used", round2(JSONKit.dbl(a["CapacityUsedPrecise"], 0.0)))
                p.put("capacity", round2(JSONKit.dbl(a["CapacitySizePrecise"], 0.0)))
            }
        }
        return JObject()
            .put("remaining", round2(total))
            .put("used_total", round2(usedSum))
            .put("capacity_total", round2(capSum))
            .put("packages", pkgs.items)
            .put("codes", codes)
            .asDict
    }

    /// 按到期日汇总赠送包剩余积分。
    /// 返回 {"next":{"amount","date"},"d7","d30","buckets":[...]};无数据返回 nil。
    static func expiring(_ acc: WbAccount, _ codes: [String]) async throws -> JSONDict? {
        let list = Array(Set(codes.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })).sorted()
        if list.isEmpty { return nil }
        let accounts = JArray()
        var page = 1
        // 实测:赠送包接口只认不带 /v2 的 /billing/meter(带 /v2 会 404),失败再退回带 /v2。
        let urls = [
            base(acc) + "/billing/meter/get-user-resource-free-packages",
            base(acc) + "/v2/billing/meter/get-user-resource-free-packages",
        ]
        var good: String? = nil
        while page <= 10 {
            let body = JObject()
                .putArr("PackageCodes") { a in list.forEach { a.put($0) } }
                .put("PageNumber", page)
                .put("PageSize", 200)
                .toString()
            var resp: (Int, String)? = nil
            let candidates = good.map { [$0] } ?? urls
            for u in candidates {
                let r = await call(u, acc, body)
                if r.0 == 200 { good = u; resp = r; break }
                resp = r
            }
            guard let (code, text) = resp else { throw WbApiError(message: "查询赠送包 HTTP -1") }
            if code != 200 { throw WbApiError(message: "查询赠送包 HTTP \(code)") }
            let o = obj(text)
            if o["code"] != nil && JSONKit.int(o["code"], -1) != 0 {
                throw WbApiError(message: "查询赠送包失败：\(JSONKit.str(o["msg"], "未知错误"))")
            }
            let data = (o["data"] as? JSONDict) ?? [:]
            let rows = (data["Accounts"] as? [Any]) ?? []
            for item in rows { if let row = item as? JSONDict { accounts.put(row) } }
            let total = JSONKit.int(data["TotalCount"], 0)
            if rows.isEmpty || (total > 0 && accounts.length >= total) { break }
            page += 1
        }

        let now = Date()
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.timeZone = TZ
        fmt.locale = Locale(identifier: "en_US_POSIX")
        var buckets: [String: Double] = [:]
        for item in accounts.items {
            guard let a = item as? JSONDict else { continue }
            var remRaw: Any? = a["CycleCapacityRemainPrecise"]
            if remRaw == nil || remRaw is NSNull { remRaw = a["CapacityRemainPrecise"] }
            var rem: Double? = nil
            if let n = remRaw as? NSNumber { rem = n.doubleValue }
            else if let s = remRaw as? String { rem = Double(s) }
            guard let remV = rem, remV > 0 else { continue }
            let ts = JSONKit.str(a["CycleEndTime"], "").trimmingCharacters(in: .whitespacesAndNewlines)
            if ts.isEmpty { continue }
            guard let end = fmt.date(from: ts) else { continue }
            if end < now { continue }
            let d = LocalEnv.dateStr(end)
            buckets[d] = (buckets[d] ?? 0.0) + remV
        }
        if buckets.isEmpty { return nil }

        let today = LocalEnv.dateStr(now)
        let first = buckets.keys.min() ?? ""
        func within(_ maxDays: Int) -> Double {
            var s = 0.0
            guard let td = LocalEnv.parseDay(today) else { return s }
            for (k, v) in buckets {
                guard let kd = LocalEnv.parseDay(k),
                      let diff = LocalEnv.cnCalendar.dateComponents([.day], from: td, to: kd).day else { continue }
                if diff <= maxDays { s += v }
            }
            return s
        }
        let arr = JArray()
        for (k, v) in buckets.sorted(by: { $0.key < $1.key }) {
            arr.putObj { row in row.put("date", k).put("amount", round2(v)) }
        }
        return JObject()
            .putObj("next") { n in
                n.put("amount", round2(buckets[first] ?? 0.0))
                n.put("date", String(first.suffix(5)))
            }
            .put("d7", round2(within(7)))
            .put("d30", round2(within(30)))
            .put("buckets", arr.items)
            .asDict
    }

    // ── 本地缓存(供 /api/status 直接读,避免每次刷新都打接口) ─────────

    static func saveCache(_ key: String, _ o: JSONDict, _ ttlMs: Int64) {
        SHKV.setString(PREF, "json_" + key, JSONKit.stringify(o))
        SHKV.setLong(PREF, "ts_" + key, WbKit.nowMs())
        SHKV.setLong(PREF, "ttl_" + key, ttlMs)
    }

    static func loadCache(_ key: String) -> JSONDict? {
        let raw = SHKV.getString(PREF, "json_" + key, "")
        if raw.isEmpty { return nil }
        let ts = SHKV.getLong(PREF, "ts_" + key, 0)
        let ttl = SHKV.getLong(PREF, "ttl_" + key, 300_000)
        if WbKit.nowMs() - ts > ttl { return nil }
        return JSONKit.parseObj(raw)
    }

    /// 官方汇总口径(get-user-resource-summary):TotalCredits 是官方承认的「当前可用」。
    /// 地址坑:只认不带 /v2 的 /billing/meter/...,带 /v2 会 404。
    static func summary(_ acc: WbAccount) async throws -> JSONDict {
        var code = 0
        var text = ""
        for u in [
            base(acc) + "/billing/meter/get-user-resource-summary",
            base(acc) + "/v2/billing/meter/get-user-resource-summary",
        ] {
            let r = await call(u, acc, "{}")
            code = r.0
            text = r.1
            if code == 200 { break }
        }
        if code != 200 { throw WbApiError(message: "查询积分汇总 HTTP \(code)") }
        let o = obj(text)
        if o["code"] != nil && JSONKit.int(o["code"], 0) != 0 {
            throw WbApiError(message: "查询积分汇总失败：\(JSONKit.str(o["msg"], "code=\(JSONKit.int(o["code"], -1))"))")
        }
        let d = (o["data"] as? JSONDict) ?? [:]
        let groups = JArray()
        if let garr = d["CreditGroups"] as? [Any] {
            for item in garr {
                guard let g = item as? JSONDict else { continue }
                groups.putObj { row in
                    row.put("kind", JSONKit.str(g["Kind"], ""))
                    row.put("name", JSONKit.str(g["Name"], ""))
                    row.put("remain", round2(JSONKit.dbl(g["CycleRemainCapacity"], 0.0)))
                    row.put("used", round2(JSONKit.dbl(g["CycleUsedCapacity"], 0.0)))
                    row.put("capacity", round2(JSONKit.dbl(g["CycleTotalCapacity"], 0.0)))
                    row.put("count", JSONKit.int(g["TotalCount"], 0))
                }
            }
        }
        let pkgs = JArray()
        if let parr = d["Packages"] as? [Any] {
            for item in parr {
                guard let p = item as? JSONDict else { continue }
                pkgs.putObj { row in
                    row.put("code", JSONKit.str(p["PackageCode"], ""))
                    row.put("remain", round2(JSONKit.dbl(p["CycleRemainCapacity"], 0.0)))
                    row.put("used", round2(JSONKit.dbl(p["CycleUsedCapacity"], 0.0)))
                    row.put("capacity", round2(JSONKit.dbl(p["CycleTotalCapacity"], 0.0)))
                    row.put("count", JSONKit.int(p["TotalCount"], 0))
                }
            }
        }
        return JObject()
            .put("total_credits", round2(JSONKit.dbl(d["TotalCredits"], 0.0)))
            .put("plan_name", JSONKit.str(d["SubscriptionPackageName"], ""))
            .put("is_paid", JSONKit.bool(d["IsPaidUser"], false))
            .put("groups", groups.items)
            .put("packages", pkgs.items)
            .asDict
    }

    /// 给卡片用的合并视图:余额 + 过期预警。任一失败都只在对应字段说明,不影响另一个。
    /// balance / summary / expiring 三次互不依赖的上游请求并行发出,总耗时 ≈ 最慢那一次。
    static func card(_ acc: WbAccount, useCache: Bool = true) async -> JSONDict {
        if useCache, let c = loadCache("card_\(acc.uid)") { return c }
        let out = JObject()
        let known = cachedCodesFor(acc.uid)

        func balanceSafe() async -> JSONDict? { (try? await balance(acc)) ?? nil }
        func summarySafe() async -> JSONDict? { (try? await summary(acc)) ?? nil }
        func expiringSafe(_ codes: [String]) async -> JSONDict? { (try? await expiring(acc, codes)) ?? nil }

        async let balF = balanceSafe()
        async let sumF = summarySafe()
        // knownCodes 为空时 expiring 直接返回 nil(不打上游),等价 Kotlin 的条件 async。
        async let expF = expiringSafe(known ?? [])

        let bal = await balF
        if let bal = bal {
            out.put("remaining", JSONKit.dbl(bal["remaining"], 0.0))
            out.put("used_total", JSONKit.dbl(bal["used_total"], 0.0))
            out.put("capacity_total", JSONKit.dbl(bal["capacity_total"], 0.0))
            out.put("packages", (bal["packages"] as? [Any]) ?? [])
            var codes: [String] = []
            if let arr = bal["codes"] as? [Any] {
                for it in arr { codes.append(JSONKit.str(it)) }
            }
            if !codes.isEmpty { setCachedCodes(acc.uid, codes) }
        } else {
            out.put("error", "余额查询失败")
            out.put("packages", [Any]())
        }

        // 官方汇总:TotalCredits 更权威,还带四项分组。拿不到就不写,绝不编数字。
        let sm = await sumF
        if let sm = sm {
            out.put("official_total", JSONKit.dbl(sm["total_credits"], 0.0))
            out.put("plan_name", JSONKit.str(sm["plan_name"], ""))
            out.put("is_paid", JSONKit.bool(sm["is_paid"], false))
            out.put("groups", (sm["groups"] as? [Any]) ?? [])
            out.put("remaining", JSONKit.dbl(sm["total_credits"], JSONKit.dbl(out.opt("remaining"), 0.0)))
            out.dict.removeValue(forKey: "error")
        }

        // 过期预警:优先用并行那一次的结果;没有(首次、无缓存 codes)就现算
        var ex: JSONDict? = await expF
        if ex == nil {
            let codes: [String] = (bal?["codes"] as? [Any])?.map { JSONKit.str($0) } ?? []
            ex = (try? await expiring(acc, codes)) ?? nil
        }
        if let ex = ex { out.put("expiring", ex) }

        out.put("ok", !out.has("error"))
        out.put("updated_at", WbKit.nowMs())
        if bal != nil { saveCache("card_\(acc.uid)", out.asDict, 300_000) }
        return out.asDict
    }
}

// MARK: - WbGrowth(源:WbGrowth.kt)

enum WbGrowth {

    private static let CHAT = "https://copilot.tencent.com"
    private static let WEB = "https://www.workbuddy.cn"
    private static let DESKTOP_UA = "WorkBuddy/5.5.6 WorkBuddy/5.5.6 CLI/2.137.1"
    private static let WEB_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36"

    private static let GROWTH = "/v2/activity/growth"
    private static let METER = "/v2/billing/meter"

    /// 需真实动作,不做自动上报
    private static let NOT_AUTO: Set<String> = ["wb_wechat_oa_subscribe_task", "Expert_Philanthropy"]

    /// 每个任务的动作说明(服务端只认真实交互,合成事件不推进进度)
    private static let TASK_HINT: [String: String] = [
        "wb_wechat_oa_subscribe_task": "需在微信里真实关注「腾讯 WorkBuddy」官方公众号",
        "Expert_Philanthropy": "需真实参与公益捐赠（账户级动作）",
        "black_cat": "夜间限定，仅 23:00–08:00 可完成",
        "expert_5": "需在客户端真实召唤并对话 5 次专家",
        "Expert_team_use_3": "需在客户端真实使用 3 次专家团",
        "Expert_lighthouse": "需在客户端真实召唤「腾讯轻量云」专家",
        "Buddy_App": "需在客户端打开「发现应用」并体验",
        "Buddy_App_QQ": "需在客户端打开「企鹅教师助手」应用",
        "template_5": "需在客户端真实使用 5 个模板",
        "Model_chat_GLM5.2": "需真实调用 GLM-5.2 模型对话",
        "create_canvas": "需在设计创意模式里真实创建画布",
        "Library_read": "需在网页端真实访问资料库文档",
        "Hp_Appearance": "需在设置里真实应用主题",
        "RichMeow_Chat": "需与 RichMeow 真实对话",
        "chat_5": "需与 AI 真实聊天 5 次",
        "first_buddy": "需真实领取一只 Buddy",
        "skill_1": "需真实使用热门技能",
        "automation_1": "需真实创建自动化任务",
        "playbook_prompt": "需真实使用 Playbook 提示词",
    ]
    private static let GEN_HINT = "需在 WorkBuddy 客户端真实使用该功能后才会记功"

    private static let STATUS_CN: [String: String] = [
        "claimed": "已领取",
        "completed": "待领取",
        "in_progress": "进行中",
        "accepted": "待完成",
        "not_accepted": "未开始",
    ]

    private static let TIERS: [(name: String, need: Int, credit: Int)] = [
        ("7d", 7, 0),
        ("14d", 14, 50),
        ("28d", 28, 150),
    ]
    private static let MAKEUP_MAX_PER_RUN = 1

    // ── HTTP ──────────────────────────────────────────────────────────

    /// callTimeout 35s;网络异常 -> (-1, {"err":...})。
    private static func call(_ url: String, _ method: String, _ acc: WbAccount,
                             _ body: String? = nil, _ extra: [String: String] = [:]) async -> (Int, String) {
        var hs: [String: String] = [
            "Authorization": "Bearer " + acc.accessToken,
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
        ]
        if !acc.uid.isEmpty { hs["X-User-Id"] = acc.uid }
        if !acc.domain.isEmpty { hs["X-Domain"] = acc.domain }
        hs["User-Agent"] = DESKTOP_UA
        for (k, v) in extra where !v.isEmpty { hs[k] = v }
        let r: SHResp
        if method == "POST" {
            r = await SHHTTP.postJSON(url, body ?? "{}", headers: hs, timeout: 35)
        } else {
            r = await SHHTTP.get(url, headers: hs, timeout: 35)
        }
        if r.status == 0 {
            return (-1, "{\"err\":" + JSONKit.quote(r.errorText.isEmpty ? "network" : r.errorText) + "}")
        }
        return (r.status, r.text)
    }

    private static func obj(_ text: String) -> JSONDict {
        JSONKit.parseObj(text) ?? JObject().put("code", -1).put("msg", String(text.prefix(300))).asDict
    }

    private static func sha36(_ uid: String, _ salt: String) -> String {
        let d = SHA256.hash(data: Data("\(salt):\(uid)".utf8))
        let hex = d.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(36))
    }

    private static func uuidToken(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.lowercased())"
    }

    private static func brief(_ o: JSONDict, _ n: Int = 160) -> String {
        if let d = o["data"] as? JSONDict { return String(JSONKit.stringify(d).prefix(n)) }
        return String(JSONKit.str(o["msg"], JSONKit.str(o["message"], JSONKit.stringify(o))).prefix(n))
    }

    // ── 只读 ──────────────────────────────────────────────────────────

    private static func get(_ acc: WbAccount, _ path: String) async throws -> JSONDict {
        let (code, text) = await call(CHAT + path, "GET", acc)
        let o = obj(text)
        if code != 200 { throw WbApiError(message: "\(path) http=\(code) \(brief(o))") }
        return (o["data"] as? JSONDict) ?? [:]
    }

    private static func post(_ acc: WbAccount, _ path: String, _ body: String = "{}") async -> (Int, JSONDict) {
        let (code, text) = await call(CHAT + path, "POST", acc, body)
        return (code, obj(text))
    }

    static func listTasks(_ acc: WbAccount) async throws -> [Any] {
        let (code, text) = await call(CHAT + GROWTH + "/tasks", "GET", acc)
        let o = obj(text)
        if code != 200 { throw WbApiError(message: "tasks http=\(code) \(brief(o))") }
        return ((o["data"] as? JSONDict)?["tasks"] as? [Any]) ?? []
    }

    static func profile(_ acc: WbAccount) async throws -> JSONDict {
        try await get(acc, GROWTH + "/profile")
    }

    // ── 写操作 ────────────────────────────────────────────────────────

    private static func accept(_ acc: WbAccount, _ codes: [String]) async {
        if codes.isEmpty { return }
        let body = JObject().putArr("task_codes") { a in codes.forEach { a.put($0) } }.toString()
        _ = await post(acc, GROWTH + "/tasks/accept", body)
    }

    private struct ClaimRet {
        let ok: Bool
        let already: Bool
        let credit: Int
        let energy: Int
        let raw: String
    }

    private static func claim(_ acc: WbAccount, _ code: String) async -> ClaimRet {
        let hdr: [String: String] = [
            "x-client-platform": "web",
            "Origin": WEB,
            "Referer": WEB + "/profile/growth-center",
            "User-Agent": WEB_UA,
        ]
        let (st, text) = await call("\(WEB)/activity/growth/tasks/\(code)/claim", "POST", acc, nil, hdr)
        let o = obj(text)
        let d = (o["data"] as? JSONDict) ?? [:]
        return ClaimRet(
            ok: st == 200,
            already: JSONKit.bool(d["already_claimed"], false),
            credit: JSONKit.int(d["credit"], 0),
            energy: JSONKit.int(d["energy"], 0),
            raw: JSONKit.str(o["msg"], JSONKit.str(o["message"], String(text.prefix(120)))))
    }

    // ── 行为上报 ──────────────────────────────────────────────────────

    private static func deskFp(_ acc: WbAccount) -> JSONDict {
        JObject()
            .put("extName", "workbuddy-desktop")
            .put("ideName", "WorkBuddy")
            .put("appVersion", "5.5.6")
            .put("os", "Win32").put("arch", "x64").put("osVersion", "10.0")
            .put("userAgent", DESKTOP_UA)
            .put("machineId", sha36(acc.uid, "machine"))
            .put("userId", acc.uid)
            .put("locale", "zh-CN")
            .put("timestamp", WbKit.nowMs())
            .put("reportDelay", 0)
            .asDict
    }

    private static func reportDesktop(_ acc: WbAccount, _ events: [JSONDict]) async -> (Int, String) {
        let fp = deskFp(acc)
        let arr = JArray()
        for ev in events {
            var m = fp
            for (k, v) in ev { m[k] = v }
            arr.put(m)
        }
        return await call(
            CHAT + "/v2/report", "POST", acc, arr.toString(),
            [
                "User-Agent": DESKTOP_UA,
                "X-Product": "SaaS",
                "X-Request-ID": sha36(acc.uid, "req") + String((WbKit.nowMs() * 1000) % 1000000),
            ]
        )
    }

    private static func reportWeb(_ acc: WbAccount, _ eventCode: String, _ pageUrl: String,
                                  _ elementId: String, _ elementName: String) async -> (Int, String) {
        let ev = JObject()
            .put("eventCode", eventCode)
            .put("timestamp", WbKit.nowMs())
            .put("reportDelay", 0)
            .put("pageURL", pageUrl)
            .put("elementId", elementId)
            .put("elementName", elementName)
            .put("os", "Win32").put("arch", "").put("osVersion", "10.0")
            .put("userAgent", WEB_UA)
            .put("machineId", sha36(acc.uid, "webmachine"))
            .put("userId", acc.uid)
        let arr = JArray()
        arr.put(ev.asDict)
        return await call(
            WEB + "/v2/report", "POST", acc, arr.toString(),
            [
                "x-client-platform": "web",
                "Origin": WEB,
                "Referer": pageUrl,
                "User-Agent": WEB_UA,
                "Accept": "application/json",
            ]
        )
    }

    private static func chatEvent(_ acc: WbAccount, _ convId: String,
                                  _ modelId: String = "deepseek-v4-flash",
                                  _ modelName: String = "DeepSeek V4 Flash") -> JSONDict {
        let now = WbKit.nowMs()
        return JObject()
            .put("eventCode", "chat_request_send")
            .put("timestamp", now).put("reportDelay", 0)
            .put("mode", "craft").put("conversationId", convId).put("requestId", convId)
            .put("inputLength", 12)
            .put("requestModelId", modelId).put("requestModelName", modelName)
            .put("isPlan", false).put("isAutoExecuteTerminal", false)
            .put("isAutoModify", false).put("codebaseEnable", false)
            .put("maxToken", 0).put("maxSteps", 0).put("temperature", 0).put("maxRetries", 0)
            .putArr("mentionContexts") { _ in }
            .putArr("knowledgeId") { _ in }
            .putArr("knowledgeName") { _ in }
            .put("codebaseId", "").put("mentionContextCount", 0).put("command", "")
            .put("expertId", "").put("recommendId", "").put("skillId", "").put("skillCount", 0)
            .put("totalCount", 0).put("fileUri", "").put("presentAt", now).put("traceId", "")
            .put("rootRequestId", convId).put("parentConversationID", convId)
            .put("agentName", "default").put("agentType", "conversation")
            .put("userId", acc.uid)
            .asDict
    }

    /// 真实对话一次(成长任务「GLM-5.2 对话」与签到前置对话共用)。
    static func chatCompletion(_ acc: WbAccount, _ modelId: String = "glm-5.2", _ prompt: String = "你好") async -> Bool {
        let body = JObject()
            .put("model", modelId)
            .putArr("messages") { m in m.putObj { o in o.put("role", "user").put("content", prompt) } }
            .put("stream", true)
            .put("max_tokens", 32)
            .toString()
        let (code, _) = await call(
            CHAT + "/v2/chat/completions", "POST", acc, body,
            ["Accept": "text/event-stream", "User-Agent": DESKTOP_UA]
        )
        return code == 200
    }

    // ── 单任务驱动 ────────────────────────────────────────────────────

    private static func runTask(_ acc: WbAccount, _ code: String) async -> (Bool, String) {
        if NOT_AUTO.contains(code) {
            return (false, "需真实动作（\(TASK_HINT[code] ?? code)），无法自动化")
        }
        do {
            await accept(acc, [code])
            let cid = "signhub-\(WbKit.nowMs())"
            switch code {
            case "chat_5":
                for i in 0..<5 {
                    _ = await reportDesktop(acc, [chatEvent(acc, "\(cid)-\(i)")])
                    await WbKit.sleep(1000)
                }
            case "first_buddy":
                _ = await reportDesktop(acc, [chatEvent(acc, cid)])
                await WbKit.sleep(2000)
                _ = await post(acc, "/activity/growth/buddy/agreement", "{\"agree\":true}")
                _ = await post(acc, "/activity/growth/buddy/first")
            case "template_5":
                let tps: [(String, String)] = [
                    ("1", "深度研究"), ("2", "周报生成"), ("3", "竞品分析"),
                    ("4", "活动策划"), ("5", "代码评审"),
                ]
                for (tid, tname) in tps {
                    let rid = cid + tid
                    _ = await reportDesktop(acc, [
                        JObject().put("eventCode", "agent_task_created_with_template")
                            .put("templateId", tid).put("templateName", tname)
                            .put("conversationId", cid).put("requestId", rid).put("userId", acc.uid).asDict,
                        JObject().put("eventCode", "template_used")
                            .put("templateId", tid).put("templateName", tname)
                            .put("conversationId", cid).put("requestId", rid).put("userId", acc.uid).asDict,
                    ])
                    await WbKit.sleep(800)
                }
            case "create_canvas":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "wbx_design_canvas_task_create/open")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                ])
            case "playbook_prompt":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "playbook_cta_click")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                    JObject().put("eventCode", "playbook_prompt_send")
                        .put("promptId", "pm-gtm-launch-plan")
                        .put("promptName", "新产品上市 GTM 发布计划一页纸")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                ])
            case "RichMeow_Chat":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "agent_task_created")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid)
                        .put("extName", "workbuddy-desktop").asDict,
                    JObject().put("eventCode", "chat_message_response")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid)
                        .put("isSuccessful", true).asDict,
                ])
            case "Library_read":
                _ = await reportWeb(acc, "web_element_click",
                                    "\(WEB)/space/d/o0KWYeynteVv06UnAZqIFm",
                                    "library_doc_intro_click", "WorkBuddy资料库介绍")
            case "Hp_Appearance":
                let themeKey = "theme-tkmw7j"
                _ = await post(acc, "/v2/user-asset/appearance/set", JObject().put("themeKey", themeKey).toString())
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "appearance_skin_apply")
                        .put("action", "apply").put("source", "settings_close")
                        .put("id", themeKey).put("vipLevel", 0).put("series", "")
                        .put("type", "unknown").put("conversationId", cid)
                        .put("requestId", cid).put("userId", acc.uid).asDict,
                ])
            case "Buddy_App", "Buddy_App_QQ":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "buddy_app_event")
                        .put("stage", "discover").put("appId", "cb_y5Dy46tPQGGWtueMxXbe")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                ])
            case "automation_1":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "automated_task_create_suc")
                        .put("taskName", "signhub 自动化")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                ])
            case "Model_chat_GLM5.2":
                _ = await chatCompletion(acc, "glm-5.2", "hi")
                _ = await reportDesktop(acc, [chatEvent(acc, cid, "glm-5.2", "GLM-5.2")])
            case "skill_1":
                _ = await reportDesktop(acc, [
                    JObject().put("eventCode", "chat_message_response")
                        .put("finishReason", "tool_calls")
                        .put("conversationId", cid).put("requestId", cid).put("userId", acc.uid).asDict,
                    JObject().put("eventCode", "skill_info")
                        .put("id", "润泽小馆·日报撰写")
                        .put("skillId", "skill_2097350077599879168")
                        .put("skillVersion", "1.0.0").put("toolStatus", "success")
                        .put("fileCount", 56).put("source", "workbuddy-desktop")
                        .put("conversationId", cid).put("requestId", cid).put("messageId", cid)
                        .put("requestModelId", "fast-model").put("requestModelName", "fast-model")
                        .put("traceId", cid).put("userId", acc.uid).asDict,
                ])
            case "expert_5":
                await runExpert(acc, cid, "agent", 5)
            case "Expert_team_use_3":
                await runExpert(acc, cid, "team", 3)
            case "Expert_lighthouse":
                await runExpert(acc, cid, "lh", 1, "ex_2cvvUZQhDyeJ")
            case "black_cat":
                let h = Calendar.current.component(.hour, from: Date())
                if !(h >= 23 || h < 8) {
                    return (false, "black_cat 仅在 23:00–08:00 夜间窗口可完成")
                }
                _ = await reportDesktop(acc, [chatEvent(acc, cid)])
            default:
                return (false, "任务 \(code) 未实现驱动：需在客户端真实使用该功能")
            }
            await WbKit.sleep(2000)
            let r = await claim(acc, code)
            if r.ok && r.already { return (true, "已领过（幂等）") }
            if r.ok && (r.credit > 0 || r.energy > 0) { return (true, "已领 +\(r.credit) 分 / +\(r.energy) 能量") }
            if r.ok { return (true, "已领取") }
            if r.raw.contains("not completed") { return (false, "进度未满：需先在客户端真实使用该功能") }
            return (false, "领奖失败 \(String(r.raw.prefix(80)))")
        } catch {
            return (false, "异常：\(WbKit.errText(error))")
        }
    }

    private static func runExpert(_ acc: WbAccount, _ cid: String, _ kind: String, _ n: Int,
                                  _ expertId: String? = nil) async {
        for i in 0..<n {
            let rid = "\(cid)-\(i)"
            _ = await reportDesktop(acc, [
                JObject().put("eventCode", "summon_click").put("kind", kind)
                    .put("conversationId", rid).put("requestId", rid).put("userId", acc.uid).asDict,
                JObject().put("eventCode", "summoned").put("kind", kind)
                    .put("conversationId", rid).put("requestId", rid).put("userId", acc.uid).asDict,
                JObject().put("eventCode", "agent_task_created").put("has_expert", true)
                    .put("expert_id", expertId ?? "signhub-exp").put("expert_name", "轻量云专家")
                    .put("conversationId", rid).put("requestId", rid).put("userId", acc.uid).asDict,
                JObject().put("eventCode", "chat_message_response")
                    .put("conversationId", rid).put("requestId", rid).put("userId", acc.uid).asDict,
                JObject().put("eventCode", "expert_actual_use").put("type", kind)
                    .put("conversationId", rid).put("requestId", rid).put("userId", acc.uid).asDict,
            ])
            await WbKit.sleep(1000)
        }
    }

    // ── 一次性任务批量 ────────────────────────────────────────────────

    private static func errRow(_ code: String, _ msg: String) -> JSONDict {
        JObject().put("code", code).put("ok", false).put("msg", msg).put("skipped", false).asDict
    }

    /// 只领已达标奖励,不上报任何事件。
    static func claimAll(_ acc: WbAccount) async -> [Any] {
        let out = JArray()
        let tasks: [Any]
        do {
            tasks = try await listTasks(acc)
        } catch {
            return [errRow("list", WbKit.errText(error))]
        }
        for item in tasks {
            guard let t = item as? JSONDict else { continue }
            let code = JSONKit.str(t["task_code"], "")
            if code.isEmpty { continue }
            let p = (t["progress"] as? JSONDict) ?? [:]
            let cur = JSONKit.int(p["current"], 0)
            let tgt = JSONKit.int(p["target"], 0)
            let ast = JSONKit.str(t["accept_status"], "")
            let done = tgt > 0 && cur >= tgt
            if ast == "claimed" { continue }
            if !done && ast != "completed" { continue }
            let r = await claim(acc, code)
            out.putObj { row in
                row.put("code", code)
                row.put("ok", r.ok)
                row.put("msg", r.ok && r.already ? "已领过"
                    : r.ok && r.credit > 0 ? "领取 +\(r.credit) 分"
                    : r.ok ? "已领取" : String(r.raw.prefix(80)))
                row.put("skipped", false)
            }
            await WbKit.sleep(300)
        }
        return out.items
    }

    /// 一键:accept 全部 → 逐个驱动 → 领奖。
    static func runTasks(_ acc: WbAccount) async -> [Any] {
        let out = JArray()
        let tasks: [Any]
        do {
            tasks = try await listTasks(acc)
        } catch {
            return [errRow("list", WbKit.errText(error))]
        }
        var codes: [String] = []
        for item in tasks {
            if let t = item as? JSONDict {
                let c = JSONKit.str(t["task_code"], "")
                if !c.isEmpty { codes.append(c) }
            }
        }
        await accept(acc, codes)

        for item in tasks {
            guard let t = item as? JSONDict else { continue }
            let code = JSONKit.str(t["task_code"], "")
            if code.isEmpty { continue }
            let p = (t["progress"] as? JSONDict) ?? [:]
            let cur = JSONKit.int(p["current"], 0)
            let tgt = JSONKit.int(p["target"], 0)
            let ast = JSONKit.str(t["accept_status"], "")
            if ast == "claimed" && tgt > 0 && cur >= tgt {
                out.putObj { row in row.put("code", code).put("ok", true).put("msg", "已完成已领").put("skipped", true) }
                continue
            }
            if NOT_AUTO.contains(code) {
                out.putObj { row in
                    row.put("code", code).put("ok", false)
                        .put("msg", TASK_HINT[code] ?? "需真实动作").put("skipped", true)
                }
                continue
            }
            let (okv, msg) = await runTask(acc, code)
            out.putObj { row in row.put("code", code).put("ok", okv).put("msg", msg).put("skipped", false) }
            await WbKit.sleep(500)
        }
        // LocalApi.growthRunTasks 的失效标记:任务变动后让 growth_ 缓存作废
        WbAssets.saveCache("growth_\(acc.uid)", JObject().put("stale", true).asDict, 0)
        return out.items
    }

    // ── 每日任务 ──────────────────────────────────────────────────────

    private static func streak(_ acc: WbAccount) async throws -> JSONDict { try await get(acc, GROWTH + "/streak") }
    private static func heatmap(_ acc: WbAccount) async throws -> JSONDict { try await get(acc, GROWTH + "/heatmap") }
    private static func energy(_ acc: WbAccount) async throws -> JSONDict { try await get(acc, GROWTH + "/energy") }
    private static func lottery(_ acc: WbAccount) async throws -> JSONDict { try await get(acc, GROWTH + "/lottery/summary") }
    private static func buddyQuota(_ acc: WbAccount) async throws -> JSONDict { try await get(acc, GROWTH + "/buddy/quota") }

    private static func travelState(_ acc: WbAccount) async throws -> String {
        let d = try await get(acc, GROWTH + "/buddy/travel/status")
        return JSONKit.str(d["state"], "")
    }

    private static func makeupBalance(_ st: JSONDict) -> Int {
        let o = st["makeup_cards"]
        var v: Any? = o
        if let d = o as? JSONDict { v = d["balance"] }
        return JSONKit.int(v, 0)
    }

    /// 当月真正断登、且尚未补登的日期。
    /// /streak 的 makeup_dates 是已补登记录,断点必须从 /heatmap 的 score==0 反推。
    private static func makeupCandidates(_ st: JSONDict, _ hm: JSONDict) -> [String] {
        func compute() throws -> [String] {
            let todayStr = JSONKit.str((hm["today"] as? JSONDict)?["date"] ?? "", "")
            guard let today = LocalEnv.parseDay(todayStr) else { throw WbApiError(message: "bad today") }
            guard let launch = LocalEnv.parseDay(JSONKit.str(st["launch_date"], "")) else {
                throw WbApiError(message: "bad launch_date")
            }
            var madeUp: Set<String> = []
            if let md = (st["streak"] as? JSONDict)?["makeup_dates"] as? [Any] {
                for it in md {
                    let s = JSONKit.str(it)
                    if LocalEnv.parseDay(s) != nil { madeUp.insert(s) }
                }
            }
            var comps = LocalEnv.cnCalendar.dateComponents([.year, .month], from: today)
            comps.day = 1
            var start = LocalEnv.cnCalendar.date(from: comps) ?? today
            if launch > start { start = launch }
            if let floor = LocalEnv.cnCalendar.date(from: DateComponents(year: 2026, month: 6, day: 17)),
               floor > start { start = floor }

            var scores: [String: Double] = [:]
            guard let cells = hm["cells"] as? [Any] else { return [] }
            for c in cells {
                guard let o = c as? JSONDict else { return [] }
                let ds = JSONKit.str(o["date"], "")
                guard LocalEnv.parseDay(ds) != nil else { throw WbApiError(message: "bad cell date") }
                let sc = JSONKit.dbl(o["score"], -1.0)
                if sc < 0 { return [] }
                if let prev = scores[ds], prev != sc { return [] }
                scores[ds] = sc
            }
            return scores.keys
                .filter { k in
                    guard let kd = LocalEnv.parseDay(k) else { return false }
                    let v = scores[k] ?? -1.0
                    return !(kd < start) && kd < today && v == 0.0 && !madeUp.contains(k)
                }
                .sorted(by: >)
        }
        return (try? compute()) ?? []
    }

    /// 每日任务卡片:当天可做/可领的刷新项。缓存 daily_<uid> 120s(与 LocalApi.growthDaily 一致)。
    static func dailyCard(_ acc: WbAccount) async -> JSONDict {
        if let c = WbAssets.loadCache("daily_\(acc.uid)") { return c }
        do {
            let st = try await streak(acc)
            let str = (st["streak"] as? JSONDict) ?? [:]
            let rs = (st["redemption_status"] as? JSONDict) ?? [:]
            let en = try await energy(acc)
            let lo = try await lottery(acc)
            let bq = try await buddyQuota(acc)
            let days = JSONKit.int(str["days"], 0)
            let rows = JArray()
            var todo = 0

            // 签到由 /api/status 与签到卡片负责,这里只读连登天数
            // 连登兑换
            for tier in TIERS {
                let status = JSONKit.str(rs["tier_\(tier.name)_status"], "")
                let can = days >= tier.need && status != "claimed"
                if can { todo += 1 }
                rows.putObj { row in
                    row.put("code", "redeem_\(tier.name)")
                    row.put("title", "连登兑换 · \(tier.name)（\(tier.need) 天）")
                    row.put("reward", "+\(tier.credit) 积分")
                    row.put("status", status == "claimed" ? "done" : (can ? "todo" : "locked"))
                    row.put("note", status == "claimed" ? "本月已兑" : (can ? "可兑换" : "连登差 \(tier.need - days) 天"))
                }
            }

            // 补登卡
            let cards = makeupBalance(st)
            var gaps: [String] = []
            var gapErr: String? = nil
            do { gaps = makeupCandidates(st, try await heatmap(acc)) } catch { gapErr = WbKit.errText(error) }
            if gapErr != nil {
                rows.putObj { row in
                    row.put("code", "makeup").put("title", "补登卡补断登")
                        .put("reward", "保住连登天数").put("status", "done")
                        .put("note", "活跃日历读取失败，本轮跳过")
                }
            } else if !gaps.isEmpty && cards > 0 {
                todo += 1
                let head = gaps.prefix(3).map { String($0.suffix(5)) }.joined(separator: "、")
                rows.putObj { row in
                    row.put("code", "makeup").put("title", "补登卡补断登")
                        .put("reward", "保住连登天数").put("status", "todo")
                        .put("note", "待补 \(gaps.count) 天：\(head)")
                }
            } else if !gaps.isEmpty {
                rows.putObj { row in
                    row.put("code", "makeup").put("title", "补登卡补断登")
                        .put("reward", "保住连登天数").put("status", "done")
                        .put("note", "有 \(gaps.count) 天断登，但补登卡不足（持有 \(cards)）")
                }
            } else {
                rows.putObj { row in
                    row.put("code", "makeup").put("title", "补登卡补断登")
                        .put("reward", "保住连登天数").put("status", "done").put("note", "本月无断登")
                }
            }

            // 抽奖
            let chances = JSONKit.int(lo["chances"], 0)
            if chances > 0 { todo += 1 }
            rows.putObj { row in
                row.put("code", "lottery").put("title", "每日任务轮盘（抽奖）")
                    .put("reward", "10~100 积分 / 周边")
                    .put("status", chances > 0 ? "todo" : "done")
                    .put("note", chances > 0 ? "剩 \(chances) 次" : "暂无次数")
            }

            // Buddy 盲盒
            let aff = JSONKit.int(bq["affordable"], 0)
            if aff > 0 { todo += 1 }
            rows.putObj { row in
                row.put("code", "buddy").put("title", "Buddy 盲盒")
                    .put("reward", "随机 Buddy")
                    .put("status", aff > 0 ? "todo" : "done")
                    .put("note", aff > 0 ? "可开 \(aff) 次" : "能量不足")
            }

            let result = JObject()
                .put("ok", true)
                .put("streak_days", days)
                .put("makeup_cards", cards)
                .put("energy", JSONKit.int(en["balance"], 0))
                .put("todo", todo)
                .put("rows", rows.items)
                .asDict
            if JSONKit.bool(result["ok"], false) {
                WbAssets.saveCache("daily_\(acc.uid)", result, 120_000)
            }
            return result
        } catch {
            return JObject().put("ok", false).put("error", WbKit.errText(error)).put("rows", [Any]()).asDict
        }
    }

    /// 一键做完当天所有动作:签到 → 连登兑换 → 补登 → 抽奖 → 开盒。
    static func runDaily(_ acc: WbAccount) async -> [Any] {
        let out = JArray()
        func add(_ code: String, _ okv: Bool, _ msg: String, _ skipped: Bool = false) {
            out.putObj { row in row.put("code", code).put("ok", okv).put("msg", msg).put("skipped", skipped) }
        }

        // 1) 连登兑换
        do {
            let st = try await streak(acc)
            let str = (st["streak"] as? JSONDict) ?? [:]
            let rs = (st["redemption_status"] as? JSONDict) ?? [:]
            let days = JSONKit.int(str["days"], 0)
            for tier in TIERS {
                let status = JSONKit.str(rs["tier_\(tier.name)_status"], "")
                if status == "claimed" { add("redeem_\(tier.name)", true, "本月已兑换过", true); continue }
                if days < tier.need { add("redeem_\(tier.name)", false, "连登 \(days) 天 < \(tier.need) 天，未达标", true); continue }
                let body = JObject()
                    .put("tier", tier.name)
                    .put("client_token", uuidToken("redeem-\(tier.name)"))
                    .toString()
                let (code, o) = await post(acc, GROWTH + "/redeem", body)
                add("redeem_\(tier.name)", code == 200, code == 200 ? "兑换成功" : "兑换失败 \(brief(o))")
                await WbKit.sleep(400)
            }
        } catch {
            add("redeem", false, "异常：\(WbKit.errText(error))")
        }

        // 2) 补登
        do {
            let st2 = try await streak(acc)
            let cards = makeupBalance(st2)
            var gaps: [String] = []
            do {
                gaps = makeupCandidates(st2, try await heatmap(acc))
            } catch {
                add("makeup", false, "活跃日历读取失败，跳过：\(WbKit.errText(error))")
                gaps = []
            }
            if gaps.isEmpty {
                add("makeup", true, "本月无断登，无需补", true)
            } else if cards <= 0 {
                add("makeup", true, "有 \(gaps.count) 天断登，但补登卡不足", true)
            } else {
                var made = 0
                for d in gaps.prefix(MAKEUP_MAX_PER_RUN) {
                    let (code, o) = await post(acc, GROWTH + "/makeup-cards/use", JObject().put("target_date", d).toString())
                    let msg = JSONKit.str(o["msg"], "")
                    if code == 200 {
                        made += 1
                        add("makeup_\(d)", true, "补登 \(d) 成功")
                    } else if code == 400 && msg.lowercased().contains("no makeup needed") {
                        made += 1
                        add("makeup_\(d)", true, "\(d) 已活跃/已补登", true)
                    } else {
                        add("makeup_\(d)", false, "补登 \(d) 失败 \(String(msg.prefix(100)))")
                        break
                    }
                    await WbKit.sleep(400)
                }
                if gaps.count > made { add("makeup_pending", true, "另有 \(gaps.count - made) 天可补，下次继续", true) }
            }
        } catch {
            add("makeup", false, "异常：\(WbKit.errText(error))")
        }

        // 3) 抽奖(上限 10 次防失控)
        do {
            var drew = 0
            for _ in 0..<10 {
                let lo = try await lottery(acc)
                if JSONKit.int(lo["chances"], 0) <= 0 {
                    if drew == 0 { add("lottery", true, "暂无抽奖次数（可靠连登兑换获得）", true) }
                    break
                }
                let (code, o) = await post(acc, GROWTH + "/lottery/draw", JObject().put("client_token", uuidToken("draw")).toString())
                let prize = JSONKit.str((o["data"] as? JSONDict)?["prize_name"] ?? "", "")
                add("lottery", code == 200,
                    code == 200 && !prize.isEmpty ? "抽中 \(prize)"
                    : code == 200 ? "抽奖成功" : "抽奖失败 \(brief(o))")
                if code != 200 { break }
                drew += 1
                await WbKit.sleep(400)
            }
        } catch {
            add("lottery", false, "异常：\(WbKit.errText(error))")
        }

        // 4) 开盒(先确认旅行 idle,否则会覆盖待领礼物)
        do {
            let st = (try? await travelState(acc)) ?? ""
            if st != "idle" {
                let shown = st.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "unknown" : st
                add("buddy", true, "Buddy 旅行中/礼物待领（state=\(shown)），跳过开盒", true)
            } else {
                let bq = try await buddyQuota(acc)
                let n = min(JSONKit.int(bq["affordable"], 0), 5)
                if n <= 0 {
                    add("buddy", true,
                        "能量不足（需 \(JSONKit.int(bq["cost_per_open"], 10))，现有 \(JSONKit.int(bq["balance"], 0))）", true)
                } else {
                    let (code, o) = await post(acc, GROWTH + "/buddy/open", JObject().put("count", n).toString())
                    add("buddy", code == 200, code == 200 ? "开盒 \(n) 次成功" : "开盒失败 \(brief(o))")
                }
            }
        } catch {
            add("buddy", false, "异常：\(WbKit.errText(error))")
        }

        return out.items
    }

    // ── 成长中心总览 ──────────────────────────────────────────────────

    /// 成长中心总览。缓存 growth_<uid> 120s(与 LocalApi.growth 一致)。
    static func overview(_ acc: WbAccount) async -> JSONDict {
        if let c = WbAssets.loadCache("growth_\(acc.uid)") { return c }
        do {
            let prof = try await profile(acc)
            let tasks = try await listTasks(acc)
            let rows = JArray()
            var claimable = 0
            var doneCount = 0
            for item in tasks {
                guard let t = item as? JSONDict else { continue }
                let code = JSONKit.str(t["task_code"], "")
                let p = (t["progress"] as? JSONDict) ?? [:]
                let cur = JSONKit.int(p["current"], 0)
                let tgt = JSONKit.int(p["target"], 0)
                let ast = JSONKit.str(t["accept_status"], "")
                let progDone = tgt > 0 && cur >= tgt
                let status: String
                if ast == "claimed" { status = "claimed" }
                else if ast == "completed" || progDone { status = "completed" }
                else if ast == "in_progress" { status = "in_progress" }
                else if ast == "accepted" { status = "accepted" }
                else { status = "not_accepted" }
                if status == "completed" { claimable += 1 }
                if status == "claimed" { doneCount += 1 }
                rows.putObj { row in
                    row.put("code", code)
                    row.put("title", JSONKit.str(t["title"], code))
                    row.put("reward", JSONKit.int(t["reward_credit"], 0))
                    row.put("energy", JSONKit.int(t["reward_energy"], 0))
                    row.put("status", status)
                    row.put("status_cn", STATUS_CN[status] ?? status)
                    row.put("current", cur).put("target", tgt)
                    row.put("can_claim", status == "completed")
                    row.put("not_auto", NOT_AUTO.contains(code))
                    row.put("hint", (status == "claimed" || status == "completed")
                        ? "" : (TASK_HINT[code] ?? GEN_HINT))
                }
            }
            let result = JObject()
                .put("ok", true)
                .put("level", JSONKit.int(prof["level"], 0))
                .put("completed", JSONKit.int(prof["completed"], doneCount))
                .put("total", JSONKit.int(prof["total"], tasks.count))
                .put("claimable", claimable)
                .put("tasks", rows.items)
                .asDict
            if JSONKit.bool(result["ok"], false) {
                WbAssets.saveCache("growth_\(acc.uid)", result, 120_000)
            }
            return result
        } catch {
            return JObject().put("ok", false).put("error", WbKit.errText(error)).put("tasks", [Any]()).asDict
        }
    }

    /// 官网连登热力图(近一年)。统计页拿它来画格子,
    /// 因为本地库只存本机签到过的日子,重装/换机后必然是空的。
    /// 返回 {ok, cells:[{date,score}], today:{date,score}}。缓存 heat_<uid> 600s(与 LocalApi.heat 一致)。
    static func heatCells(_ acc: WbAccount) async -> JSONDict {
        if let c = WbAssets.loadCache("heat_\(acc.uid)") { return c }
        do {
            let d = try await heatmap(acc)
            let cells = (d["cells"] as? [Any]) ?? []
            let out = JArray()
            for c in cells {
                guard let o = c as? JSONDict else { continue }
                let date = JSONKit.str(o["date"], "")
                if date.isEmpty { continue }
                out.putObj { row in
                    row.put("date", date)
                    row.put("score", JSONKit.int(o["score"], 0))
                }
            }
            let result = JObject()
                .put("ok", true)
                .put("cells", out.items)
                .put("today", (d["today"] as? JSONDict) ?? [:])
                .asDict
            if JSONKit.bool(result["ok"], false) {
                WbAssets.saveCache("heat_\(acc.uid)", result, 600_000)
            }
            return result
        } catch {
            return JObject().put("ok", false).put("error", WbKit.errText(error)).asDict
        }
    }
}
