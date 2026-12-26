import Foundation
import CryptoKit

enum Providers {
    static let all: [ProviderDef] = [
        ProviderDef(id: "workbuddy", name: "WorkBuddy", fields: [
            ProviderField("accessToken", "accessToken"),
            ProviderField("refreshToken", "refreshToken（可选）"),
            ProviderField("uid", "uid", secret: false),
            ProviderField("enterpriseId", "enterpriseId", secret: false),
            ProviderField("domain", "domain", secret: false),
            ProviderField("region", "region: cn / global", secret: false, hint: "默认 cn"),
        ], loginURL: "https://www.codebuddy.cn/login?platform=workbuddy",
           note: "国际版账号无签到活动，只能读状态"),
        ProviderDef(id: "traesolo", name: "Trae Solo", fields: [
            ProviderField("token", "Cloud-IDE-Token"),
            ProviderField("session", "X-Cloudide-Session（自动续期）"),
            ProviderField("deviceId", "x-device-id（16 位数字，空则派生）", secret: false),
            ProviderField("region", "region: cn / global", secret: false, hint: "默认 cn"),
        ], loginURL: "https://www.trae.cn/login",
           note: "设备号必须长期稳定，不要频繁更换"),
        ProviderDef(id: "qoder", name: "Qoder", fields: [
            ProviderField("token", "accessToken（dt- 开头）"),
            ProviderField("refreshToken", "refreshToken（drt- 开头，推荐）"),
            ProviderField("uid", "uid", secret: false),
            ProviderField("machineId", "machineId（可选）", secret: false),
            ProviderField("region", "region: cn / intl", secret: false, hint: "默认 cn"),
        ], loginURL: "https://qoder.cn",
           note: "每日 10:00（UTC+8）刷新活动"),
        ProviderDef(id: "minimax", name: "MiniMax Code", fields: [
            ProviderField("accessToken", "accessToken（mmoat_ 或网页 _token）"),
            ProviderField("userId", "userId（可选）", secret: false),
            ProviderField("deviceId", "deviceId（可选）", secret: false),
        ], loginURL: "https://agent.minimax.cn",
           note: "网页登录后保存凭据会自动抓 localStorage"),
        ProviderDef(id: "huawei", name: "华为码道", fields: [
            ProviderField("cookie", "会话 Cookie（含 devclouddevuibjJ_SESSION_ID）"),
            ProviderField("authCookie", "auth Cookie（可选）"),
            ProviderField("portalCookie", "门户 Cookie（可选）"),
        ], loginURL: "https://devcloud.cn-north-4.huaweicloud.com/chat/home",
           note: "华为会话 30~60 分钟过期，过期需重新网页登录采集"),
        ProviderDef(id: "zhipu", name: "智谱清言", fields: [
            ProviderField("cookie", "Cookie（含 chatglm_token / chatglm_refresh_token）"),
            ProviderField("deviceId", "deviceId（可选）", secret: false),
            ProviderField("appSecret", "APP_SECRET（原仓库 ZhipuCheckin.kt 里的常量）"),
        ], loginURL: "https://chatglm.cn/main/alltoolsdetail",
           note: "签名需要原项目源码里的 APP_SECRET 常量，填一次即可"),
        ProviderDef(id: "qianfan", name: "百度搭子 DuMate", fields: [
            ProviderField("cookie", "Cookie（含 BDUSS 与 bce-user-info）"),
        ], loginURL: "https://console.bce.baidu.com/ai/#/ai/qianfan/overview",
           note: "百度智能云控制台登录态"),
        ProviderDef(id: "doubao", name: "豆包", fields: [
            ProviderField("cookie", "Cookie"),
        ], loginURL: "https://www.doubao.com/chat/",
           note: "原项目已搁置豆包签到（WebView 签名风控），iOS 版暂未实现"),
        ProviderDef(id: "teleagent", name: "TeleAgent", fields: [
            ProviderField("cookie", "Cookie / x-token"),
        ], loginURL: nil,
           note: "当前源码快照无此平台实现，暂未移植"),
        ProviderDef(id: "xiaohuanxiong", name: "小浣熊", fields: [
            ProviderField("token", "raccoon_token"),
        ], loginURL: nil,
           note: "当前源码快照无此平台实现，暂未移植"),
        ProviderDef(id: "loomy", name: "讯飞 Loomy", fields: [
            ProviderField("cookie", "loomy_session / Cookie"),
        ], loginURL: nil,
           note: "当前源码快照无此平台实现，暂未移植"),
        ProviderDef(id: "astudio", name: "讯飞 AStudio", fields: [
            ProviderField("cookie", "Cookie"),
        ], loginURL: nil,
           note: "当前源码快照无此平台实现，暂未移植"),
    ]

    static func def(_ id: String) -> ProviderDef? { all.first { $0.id == id } }

    static func checkin(_ account: Account) async -> CheckinResult {
        do {
            switch account.provider {
            case "workbuddy": return try await workbuddy(account)
            case "traesolo": return try await trae(account)
            case "qoder": return try await qoder(account)
            case "minimax": return try await minimax(account)
            case "huawei": return try await huawei(account)
            case "zhipu": return try await zhipu(account)
            case "qianfan": return try await qianfan(account)
            default:
                return result(account, "failed",
                              "\(def(account.provider)?.name ?? account.provider) iOS 版暂未实现：当前开源源码快照没有该平台的签到协议，不会伪造成功")
            }
        } catch {
            return result(account, "failed", "网络错误：\(error.localizedDescription)")
        }
    }

    // MARK: helpers

    static func result(_ a: Account, _ status: String, _ message: String,
                       points: Double? = nil, balance: String? = nil) -> CheckinResult {
        CheckinResult(provider: a.provider, accountId: a.id, label: a.label,
                      status: status, message: message, points: points, balance: balance)
    }

    static func field(_ a: Account, _ keys: [String]) -> String {
        for k in keys {
            if let v = a.fields[k], !v.trimmingCharacters(in: .whitespaces).isEmpty {
                return v.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    static func persist(_ account: Account, _ updates: [String: String]) {
        var accounts = Store.accounts()
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        for (k, v) in updates where !v.isEmpty { accounts[i].fields[k] = v }
        Store.saveAccounts(accounts)
    }

    static func parseCookie(_ cookie: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var p = String(parts[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while p.count % 4 != 0 { p += "=" }
        guard let data = Data(base64Encoded: p) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: WorkBuddy

    static func workbuddy(_ a: Account) async throws -> CheckinResult {
        let token = field(a, ["accessToken", "token"])
        if token.isEmpty { return result(a, "failed", "缺少 accessToken：请在配置里填写或网页登录") }
        let global = field(a, ["region"]) == "global"
        let base = global ? "https://www.workbuddy.ai" : "https://www.codebuddy.cn"
        var headers = [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": base, "Referer": base + "/",
            "User-Agent": "CLI/2.63.2 CodeBuddy/2.63.2",
            "Authorization": "Bearer \(token)",
        ]
        let uid = field(a, ["uid"])
        if !uid.isEmpty { headers["X-User-Id"] = uid }
        let ent = field(a, ["enterpriseId"])
        if !ent.isEmpty { headers["X-Enterprise-Id"] = ent; headers["X-Tenant-Id"] = ent }
        let domain = field(a, ["domain"])
        if !domain.isEmpty { headers["X-Domain"] = domain }

        let st = try await HTTP.request("POST", base + "/v2/billing/meter/checkin-activity-status",
                                        headers: headers, body: Data("{}".utf8))
        if st.status == 401 || st.status == 403 {
            return result(a, "failed", "凭据被拒绝（HTTP \(st.status)），token 可能过期")
        }
        let code = (digDouble(st.json, "code")).map(Int.init) ?? -1
        guard code == 0, let data = dig(st.json, "data") as? [String: Any] else {
            let why = digString(st.json, "msg") ?? "上游未返回签到活动"
            return result(a, "already",
                          (global ? "国际版账号没有签到活动（只能读余额）" : "该账号当前没有可领取的签到活动") + " · " + why)
        }
        if (data["active"] as? Bool) == false {
            return result(a, "already", "签到活动未开启或已结束")
        }
        let streak = (data["streak_days"] as? NSNumber)?.intValue ?? 0
        let credit = (data["today_credit"] as? NSNumber)?.doubleValue
            ?? (data["daily_credit"] as? NSNumber)?.doubleValue ?? 0
        if (data["today_checked_in"] as? Bool) == true {
            return result(a, "already",
                          "今日已签到" + (streak > 0 ? " · 连续 \(streak) 天" : ""),
                          points: credit > 0 ? credit : nil)
        }
        let cl = try await HTTP.request("POST", base + "/v2/billing/meter/daily-checkin",
                                        headers: headers, body: Data("{}".utf8))
        if cl.status == 401 || cl.status == 403 {
            return result(a, "failed", "领取时凭据被拒绝（HTTP \(cl.status)）")
        }
        let c2 = (digDouble(cl.json, "code")).map(Int.init) ?? -1
        if c2 != 0 {
            let why = digString(cl.json, "msg") ?? "上游拒绝（code=\(c2)）"
            return result(a, "already",
                          (global ? "国际版账号没有签到活动（只能读余额）" : "该账号当前没有可领取的签到活动") + " · " + why)
        }
        let gained = digDouble(cl.json, "data.credit") ?? digDouble(cl.json, "data.today_credit")
            ?? digDouble(cl.json, "data.daily_credit") ?? credit
        let streakAfter = (digDouble(cl.json, "data.streak_days")).map(Int.init) ?? streak
        return result(a, "success",
                      "签到成功" + (gained > 0 ? " · +\(Int(gained)) 积分" : "")
                        + (streakAfter > 0 ? " · 连续 \(streakAfter) 天" : ""),
                      points: gained > 0 ? gained : nil)
    }

    // MARK: Trae Solo

    static func traeDeviceId(seed: String) -> String {
        let digest = SHA256.hash(data: Data(("signhub-tre-dev:" + seed).utf8))
        let num = digest.prefix(8).map { String(format: "%02d", Int($0)) }.joined()
        return String((String(repeating: "0", count: 16) + num).suffix(16))
    }

    static func traeHeaders(token: String, device: String, global: Bool) -> [String: String] {
        [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Authorization": "Cloud-IDE-JWT \(token)",
            "X-User-Region": global ? "global" : "cn",
            "User-Agent": "Trae/1.107.1",
            "Origin": "https://work.trae.cn",
            "Referer": "https://work.trae.cn/",
            "x-device-id": device,
            "x-device-type": "windows",
            "x-os-version": "Windows 10 Pro for Workstations",
            "x-app-version": "1.107.1",
            "x-device-brand": "82RF",
        ]
    }

    static func traeExchange(session: String, global: Bool) async -> String? {
        let base = global ? "https://api.trae.ai" : "https://api.trae.cn"
        let ref = global ? "https://www.trae.ai" : "https://www.trae.cn"
        let headers = [
            "Cookie": "X-Cloudide-Session=\(session)",
            "Referer": ref + "/", "Origin": ref,
            "Content-Type": "application/json", "Accept": "application/json",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
        ]
        guard let r = try? await HTTP.request("POST", base + "/cloudide/api/v3/common/GetUserToken",
                                              headers: headers, body: Data("{}".utf8)),
              (200...299).contains(r.status) else { return nil }
        let tok = digString(r.json, "Result.Token") ?? digString(r.json, "result.token")
            ?? digString(r.json, "Token") ?? digString(r.json, "token") ?? ""
        return tok.count > 40 ? tok : nil
    }

    static func trae(_ a: Account) async throws -> CheckinResult {
        let global = field(a, ["region"]) == "global"
        let base = global ? "https://api.trae.ai" : "https://api.trae.cn"
        let session = field(a, ["session", "X-Cloudide-Session"])
        var token = field(a, ["token"])
        var device = field(a, ["deviceId"])
        if !(device.count >= 6 && device.allSatisfy({ $0.isNumber })) {
            device = traeDeviceId(seed: session.isEmpty ? token : session)
            persist(a, ["deviceId": device])
        }
        func tokenExpired(_ t: String) -> Bool {
            guard let exp = jwtPayload(t)?["exp"] as? NSNumber else { return t.isEmpty }
            return exp.doubleValue <= Date().timeIntervalSince1970 + 60
        }
        if !session.isEmpty && tokenExpired(token) {
            if let fresh = await traeExchange(session: session, global: global) {
                token = fresh
                persist(a, ["token": fresh])
            }
        }
        if token.isEmpty {
            return result(a, "failed", "缺少 Cloud-IDE-Token：请网页登录 Trae，或在配置里填 session")
        }
        let authCodes: Set<Int> = [1001, 20405, 20101, 10101, 20403]
        func call(_ path: String, _ tok: String) async throws -> HTTPResponse {
            let h = traeHeaders(token: tok, device: device, global: global)
            let first = try await HTTP.request("POST", base + path, headers: h,
                                               body: Data("{\"req_source\":1}".utf8))
            if (digDouble(first.json, "code")).map(Int.init) != 9074 { return first }
            let second = try await HTTP.request("POST", base + path, headers: h,
                                                body: Data("{\"req_source\":2}".utf8))
            return (digDouble(second.json, "code")).map(Int.init) == 9074 ? first : second
        }
        var st = try await call("/trae/api/v2/ug/checkin_credits/status", token)
        var code = (digDouble(st.json, "code")).map(Int.init) ?? -1
        if (st.status == 401 || st.status == 403 || authCodes.contains(code)) && !session.isEmpty {
            guard let fresh = await traeExchange(session: session, global: global) else {
                return result(a, "failed", "登录已过期，且 session 也换不到新 token，请重新登录 Trae")
            }
            token = fresh
            persist(a, ["token": fresh])
            st = try await call("/trae/api/v2/ug/checkin_credits/status", token)
            code = (digDouble(st.json, "code")).map(Int.init) ?? -1
        }
        if code == 9074 {
            return result(a, "failed",
                          "被 Trae 风控拦了（code=9074）。新注册账号先到 trae.cn 正常用一会儿，隔几小时再签；期间不要改设备号、不要反复测试。当前设备号 \(device)")
        }
        if authCodes.contains(code) || st.status == 401 || st.status == 403 {
            return result(a, "failed", "登录已过期，请重新登录 Trae 账号")
        }
        if code == 9004 || code == 9095 || (dig(st.json, "checked_in") as? Bool) == true
            || (dig(st.json, "data.checked_in") as? Bool) == true {
            return result(a, "already", "今日已签到")
        }
        if code != 0 {
            let msg = digString(st.json, "message") ?? digString(st.json, "msg") ?? ""
            return result(a, "failed", "上游失败 code=\(code) \(msg)")
        }
        if (dig(st.json, "enable") as? Bool) == false || (dig(st.json, "data.enable") as? Bool) == false {
            return result(a, "failed", "该账号签到活动未开启（enable=false）")
        }
        let cl = try await call("/trae/api/v2/ug/checkin_credits/claim", token)
        let cc = (digDouble(cl.json, "code")).map(Int.init) ?? -1
        if cc == 9004 || cc == 9095 { return result(a, "already", "今日已签到") }
        if cc == 9074 {
            return result(a, "failed", "被 Trae 风控拦了（code=9074），等 12~24 小时再试，不要反复点测试")
        }
        if cc != 0 {
            let msg = digString(cl.json, "message") ?? digString(cl.json, "msg") ?? ""
            return result(a, "failed", "领取失败 code=\(cc) \(msg)")
        }
        let extra = digDouble(cl.json, "extra_credits") ?? digDouble(cl.json, "data.extra_credits") ?? 0
        let gained = extra > 0 ? extra
            : (digDouble(cl.json, "credits") ?? digDouble(cl.json, "data.credits"))
        return result(a, "success", "签到成功" + (gained.map { " · +\($0)" } ?? ""), points: gained)
    }

    // MARK: Qoder

    static func qoderHeaders(token: String, machineId: String) -> [String: String] {
        var h = [
            "Accept": "application/json",
            "Authorization": "Bearer \(token)",
            "Cosy-ClientType": "10",
            "Cosy-Version": "0.3.3",
            "Cosy-MachineOS": "windows",
            "User-Agent": "Qoder",
        ]
        if !machineId.isEmpty { h["Cosy-MachineId"] = machineId }
        return h
    }

    static func qoderRenew(base: String, refresh: String) async -> (String, String)? {
        guard let r = try? await HTTP.request(
            "POST", base + "/api/v1/deviceToken/refresh",
            headers: ["Content-Type": "application/json", "Accept": "application/json"],
            body: HTTP.jsonBody(["refresh_token": refresh])),
            (200...299).contains(r.status) else { return nil }
        let nt = digString(r.json, "device_token") ?? digString(r.json, "data.device_token")
            ?? digString(r.json, "token") ?? digString(r.json, "data.token") ?? ""
        if nt.isEmpty { return nil }
        let nr = digString(r.json, "refresh_token") ?? digString(r.json, "data.refresh_token") ?? refresh
        return (nt, nr)
    }

    static func qoder(_ a: Account) async throws -> CheckinResult {
        let intl = field(a, ["region"]) == "intl"
        let base = intl ? "https://openapi.qoder.sh" : "https://openapi.qoder.com.cn"
        var token = field(a, ["token", "accessToken"])
        var refresh = field(a, ["refreshToken"])
        if token.isEmpty && refresh.isEmpty {
            return result(a, "failed", "缺少凭据：填 dt- 的 accessToken，或 drt- 的 refreshToken（推荐）")
        }
        if token.isEmpty {
            guard let r = await qoderRenew(base: base, refresh: refresh) else {
                return result(a, "failed", "refreshToken 续期失败：drt- 可能已失效，请重新登录 Qoder 客户端")
            }
            token = r.0; refresh = r.1
            persist(a, ["token": token, "refreshToken": refresh])
        }
        let machineId = field(a, ["machineId"])
        var resp = try await HTTP.request("GET", base + "/sash/api/v1/me/campaigns?clientType=10",
                                          headers: qoderHeaders(token: token, machineId: machineId))
        if (resp.status == 401 || resp.status == 403) && !refresh.isEmpty {
            if let r = await qoderRenew(base: base, refresh: refresh) {
                token = r.0; refresh = r.1
                persist(a, ["token": token, "refreshToken": refresh])
                resp = try await HTTP.request("GET", base + "/sash/api/v1/me/campaigns?clientType=10",
                                              headers: qoderHeaders(token: token, machineId: machineId))
            }
        }
        if resp.status == 401 || resp.status == 403 {
            return result(a, "failed", "凭据被拒绝（HTTP \(resp.status)）：token 已过期且续期不成功，请重填 refreshToken")
        }
        if resp.status != 200 {
            return result(a, "failed", "读取活动失败 HTTP \(resp.status)：\(String(resp.text.prefix(160)))")
        }
        let campaigns = (dig(resp.json, "campaigns") as? [[String: Any]])
            ?? (dig(resp.json, "data.campaigns") as? [[String: Any]]) ?? []
        let credits = campaigns.filter { ($0["actionType"] as? String) == "CLAIM_BENEFIT" }
        let claimable = credits.filter {
            (($0["claimStatus"] as? String) ?? "").uppercased() == "CLAIMABLE"
        }
        if claimable.isEmpty {
            let claimed = credits.contains {
                (($0["claimStatus"] as? String) ?? "").uppercased() == "CLAIMED"
            }
            return result(a, "already",
                          claimed ? "今日已领取 · 每日 10:00（UTC+8）刷新"
                                  : "当前没有可领取的积分活动（活动未开窗或已结束）")
        }
        var gained = 0.0
        var failures: [String] = []
        for cmp in claimable {
            guard let cid = (cmp["campaignId"] as? NSNumber)?.stringValue
                    ?? (cmp["campaignId"] as? String)
                    ?? (cmp["id"] as? NSNumber)?.stringValue
                    ?? (cmp["id"] as? String) else { continue }
            let amount = digDouble(cmp, "benefit.amount")
                ?? (cmp["amount"] as? NSNumber)?.doubleValue
                ?? (cmp["credits"] as? NSNumber)?.doubleValue ?? 0
            let r = try await HTTP.request("POST", base + "/sash/api/v1/me/campaigns/\(cid)/claim",
                                           headers: qoderHeaders(token: token, machineId: machineId),
                                           body: Data("{}".utf8))
            let biz = dig(r.json, "code")
            let bizOk = biz == nil || (biz as? NSNumber)?.intValue == 0 || (biz as? String) == "0"
            if (200...299).contains(r.status) && bizOk {
                gained += amount
            } else {
                failures.append("\(cid): HTTP \(r.status)")
            }
        }
        if failures.isEmpty {
            return result(a, "success",
                          "已领取" + (gained > 0 ? " +\(Int(gained)) Credits" : "") + " · 每日 10:00（UTC+8）刷新",
                          points: gained > 0 ? gained : nil)
        }
        return result(a, "failed", "领取失败：\(failures.joined(separator: "；"))")
    }

    // MARK: MiniMax

    static func mmFingerprint(userId: String, token: String) -> (uuid: String, device: String) {
        let seed = userId.isEmpty ? String(token.prefix(32)) : userId
        let s = seed.isEmpty ? "minimax" : seed
        var bytes = Array(SHA256.hash(data: Data(("signhub-minimax:" + s).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", Int($0)) }.joined()
        let uuid = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
        var n: UInt64 = 0
        for b in SHA256.hash(data: Data(("signhub-device:" + s).utf8)).prefix(8) {
            n = (n << 8) | UInt64(b)
        }
        let device = String(format: "%016llu", n % 10_000_000_000_000_000)
        return (uuid, device)
    }

    static func minimax(_ a: Account) async throws -> CheckinResult {
        let token = field(a, ["accessToken", "token", "ls__token", "_token"])
        if token.isEmpty {
            return result(a, "failed", "缺少 accessToken：填网页端 localStorage['_token']，或网页登录后保存凭据")
        }
        let userId = field(a, ["userId"])
        let explicitDevice = field(a, ["deviceId"])
        func signed(_ path: String, body: String = "", isPost: Bool = false) async throws -> HTTPResponse {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let fp = mmFingerprint(userId: userId, token: token)
            let queryPairs: [(String, String)] = [
                ("device_platform", "web"), ("biz_id", "3"), ("app_id", "3001"),
                ("version_code", "22201"), ("unix", "\(nowMs)"),
                ("timezone_offset", "28800"), ("is_desktop", "1"),
                ("desktop_version", "3.1.16"), ("sys_language", "zh"), ("lang", "zh"),
                ("uuid", fp.uuid),
                ("device_id", explicitDevice.isEmpty ? fp.device : explicitDevice),
                ("os_name", "Windows"), ("browser_name", "Chrome"), ("device_memory", "16"),
                ("cpu_core_num", "20"), ("browser_language", "zh-CN"),
                ("browser_platform", "Win32"), ("user_id", userId.isEmpty ? "0" : userId),
                ("screen_width", "1920"), ("screen_height", "1080"), ("client", "desktop"),
            ]
            let query = queryPairs.map { "\(HTTP.pct($0.0))=\(HTTP.pct($0.1))" }.joined(separator: "&")
            let second = nowMs / 1000
            let full = "\(path)?\(query)"
            let enc = HTTP.pct(full)
            let yy = Hash.md5(enc + "_" + (body.isEmpty ? "{}" : body) + Hash.md5("\(nowMs)") + "ooui")
            var headers = [
                "User-Agent": "MiniMaxAgent Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) MiniMax/3.1.16 Chrome/148.0.7778.280 Safari/537.36",
                "Origin": "https://agent.minimax.cn",
                "Referer": "https://agent.minimax.cn/",
                "Accept": "application/json, text/plain, */*",
                "Content-Type": "application/json",
                "yy": yy,
                "x-timestamp": "\(second)",
                "x-signature": Hash.md5("\(second)" + "I*7Cf%WZ#S&%1RlZJ&C2" + body),
                "token": token,
            ]
            if token.hasPrefix("mmoat_") { headers["Authorization"] = "Bearer \(token)" }
            return try await HTTP.request(isPost ? "POST" : "GET",
                                          "https://agent.minimax.cn\(path)?\(query)",
                                          headers: headers,
                                          body: isPost ? Data((body.isEmpty ? "{}" : body).utf8) : nil)
        }
        func unwrap(_ r: HTTPResponse) -> ([String: Any]?, String) {
            if r.status == 401 || r.status == 403 {
                return (nil, "token 无效或已过期（HTTP \(r.status)）：请重新网页登录 MiniMax 取新的 _token")
            }
            guard let doc = r.json as? [String: Any] else {
                return (nil, "响应非 JSON（HTTP \(r.status)）：\(String(r.text.prefix(160)))")
            }
            let sc = (digDouble(doc, "base_resp.status_code")).map(Int.init) ?? 0
            if sc != 0 {
                return (nil, "接口返回错误 \(sc)：\(digString(doc, "base_resp.status_msg") ?? "")")
            }
            return (doc["data"] as? [String: Any] ?? doc, "")
        }
        let (data, err) = unwrap(try await signed("/minimax-cloud/api/v1/signin/status"))
        guard let data else { return result(a, "failed", err) }
        let days = (data["days"] as? [[String: Any]]) ?? []
        let today = days.first { ($0["is_today"] as? Bool) == true }
        if (today?["status"] as? NSNumber)?.intValue == 3 {
            return result(a, "already", "今日已签到")
        }
        let (claim, cerr) = unwrap(try await signed("/minimax-cloud/api/v1/signin/claim", body: "{}", isPost: true))
        guard let claim else { return result(a, "failed", cerr) }
        let claimResult = (claim["claim_result"] as? NSNumber)?.intValue ?? -1
        let gained = (claim["points"] as? NSNumber)?.doubleValue
            ?? (today?["points"] as? NSNumber)?.doubleValue
        switch claimResult {
        case 1:
            return result(a, "success", "签到成功" + (gained.map { " · +\($0) 积分" } ?? ""), points: gained)
        case 2:
            return result(a, "already", "今日已签到")
        default:
            return result(a, "failed", "签到未成功（claim_result=\(claimResult)）")
        }
    }

    // MARK: Huawei

    static func huawei(_ a: Account) async throws -> CheckinResult {
        let cookie = field(a, ["cookie"])
        if cookie.isEmpty {
            return result(a, "failed", "缺少华为会话 Cookie：点「网页登录」登录一次自动采集")
        }
        let base = "https://devcloud.cn-north-4.huaweicloud.com/chat/PromptCenterService"
        let cookies = parseCookie(cookie)
        let cftk = cookies["devclouddevuibjtcftk"] ?? cookies["devclouddevuibtcftk"] ?? cookies["cftk"] ?? ""
        func headers(withBody: Bool) -> [String: String] {
            var h = [
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/153.0.0.0 Safari/537.36 Edg/153.0.0.0",
                "Agent-Type": "PromptCenter",
                "x-language": "zh-cn", "language": "zh-cn", "X-Language": "zh-cn",
                "x-requested-with": "XMLHttpRequest",
                "x-codearts-doer-scenario-type": "web",
                "accept": "application/json, text/plain, */*",
                "referer": "https://devcloud.cn-north-4.huaweicloud.com/chat/home",
                "Cookie": cookie,
            ]
            if !cftk.isEmpty { h["cftk"] = cftk }
            if withBody { h["Content-Type"] = "application/json" }
            return h
        }
        func api(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> ([String: Any]?, String) {
            var url = base + path
            if method == "GET" {
                url += (url.contains("?") ? "&" : "?") + "_=\(Int64(Date().timeIntervalSince1970 * 1000))"
            }
            let r = try await HTTP.request(method, url, headers: headers(withBody: body != nil),
                                           body: body.flatMap { HTTP.jsonBody($0) })
            if r.status == 401 || r.status == 403 {
                return (nil, "华为登录态已失效（HTTP \(r.status)）：会话静置 30~60 分钟过期，请重新网页登录采集")
            }
            guard let doc = r.json as? [String: Any] else {
                return (nil, "华为接口返回非 JSON（HTTP \(r.status)）：\(String(r.text.prefix(80)))")
            }
            let errText = ((doc["error"] as? String) ?? "") + " " + ((doc["message"] as? String) ?? "")
            if errText.lowercased().contains("csrf") {
                return (nil, "CSRF 校验失败：Cookie 里的 cftk 缺失或已失效，请重新网页登录采集")
            }
            return (doc, "")
        }
        func delivery() async throws -> ([[String: Any]], String) {
            let (doc, err) = try await api("/v1/ops/delivery?channel=WEB")
            guard let doc else { return ([], err) }
            let items = (dig(doc, "data.items") as? [[String: Any]])
                ?? (dig(doc, "data") as? [[String: Any]]) ?? []
            return (items, "")
        }
        let dailyTypes: Set<String> = ["DAILY_CLAIM", "DAILY_CHECKIN", "DAILY_CHECK_IN",
                                       "DAILY_SIGN_IN", "USER_LOGIN", "USER_LOGIN_DAILY"]
        let doneStates: Set<String> = ["CLAIMED", "CONFIRMED", "CONSUMED", "CONFIRM", "CONSUME"]
        func findDaily(_ items: [[String: Any]]) -> [String: Any]? {
            let typed = items.filter { dailyTypes.contains((($0["type"] as? String) ?? "").uppercased()) }
            if let c = typed.first(where: { !doneStates.contains((($0["status"] as? String) ?? "").uppercased()) }) {
                return c
            }
            if let c = typed.first { return c }
            let alive = items.filter {
                !["SOLD_OUT", "WINDOW_ENDED"].contains((($0["status"] as? String) ?? "").uppercased())
            }
            if alive.count == 1 { return alive[0] }
            return items.first { ($0["campaignId"] as? NSNumber)?.intValue == 1 }
        }
        func claimed(_ camp: [String: Any]) -> Bool {
            if let acts = camp["claimActions"] as? [[String: Any]], !acts.isEmpty {
                return !acts.contains { (($0["status"] as? String) ?? "").uppercased() == "ELIGIBLE" }
            }
            return doneStates.contains(((camp["status"] as? String) ?? "").uppercased())
        }

        // 上报登录事件，推进 USER_LOGIN 任务
        let ymd = Store.today().replacingOccurrences(of: "-", with: "")
        _ = try? await api("/v1/ops/events/trigger", method: "POST", body: [
            "triggerEvent": "user.login", "channel": "WEB",
            "idempotentKey": "login-\(ymd)-\(Int.random(in: 100000...999999))",
        ])

        var (items, err) = try await delivery()
        if items.isEmpty && !err.isEmpty { return result(a, "failed", err) }
        guard let camp = findDaily(items) else {
            return result(a, "failed", "没找到每日签到活动（活动列表 \(items.count) 项）")
        }
        guard let cid = (camp["campaignId"] as? NSNumber)?.intValue else {
            return result(a, "failed", "每日签到活动缺少 campaignId，无法领取")
        }
        _ = try? await api("/v1/ops/events/trigger", method: "POST", body: [
            "triggerEvent": "campaign.read", "readCampaignIds": [cid],
            "idempotentKey": "read_\(cid)", "channel": "WEB",
        ])
        (items, err) = try await delivery()
        let current = items.first { ($0["campaignId"] as? NSNumber)?.intValue == cid } ?? camp
        if claimed(current) { return result(a, "already", "今日已签到") }

        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let acts = (current["claimActions"] as? [[String: Any]]) ?? []
        let targets = acts.filter { (($0["status"] as? String) ?? "").uppercased() == "ELIGIBLE" }
            .compactMap { ($0["benefitId"] as? NSNumber)?.intValue ?? ($0["id"] as? NSNumber)?.intValue }
        if targets.isEmpty {
            let (doc, e) = try await api("/v1/ops/claim", method: "POST", body: [
                "campaignId": cid, "idempotentKey": "claim_\(cid)_\(ts)", "channel": "WEB",
            ])
            if doc == nil { return result(a, "failed", "领取失败：\(e)") }
            if (doc?["success"] as? Bool) == false {
                return result(a, "failed", "领取失败：\(digString(doc, "message") ?? digString(doc, "error") ?? "上游拒绝")")
            }
        } else {
            for bid in targets.prefix(6) {
                let (doc, e) = try await api("/v1/ops/claim", method: "POST", body: [
                    "campaignId": cid, "idempotentKey": "claim_\(cid)_\(bid)_\(ts)",
                    "channel": "WEB", "benefitId": bid,
                ])
                if doc == nil { return result(a, "failed", "领取失败（benefitId=\(bid)）：\(e)") }
            }
        }
        let (confirm, cerr) = try await api("/v1/ops/confirm", method: "POST", body: ["campaignId": cid])
        if confirm == nil {
            return result(a, "failed", "已领取但确认失败（下次会自动补确认）：\(cerr)")
        }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            let (again, _) = try await delivery()
            if let same = again.first(where: { ($0["campaignId"] as? NSNumber)?.intValue == cid }),
               claimed(same) {
                return result(a, "success", "签到成功")
            }
        }
        return result(a, "failed", "已领取并确认，但回读状态未翻转，可能异步结算中，稍后再看")
    }

    // MARK: Zhipu

    static func zhipu(_ a: Account) async throws -> CheckinResult {
        let cookie = field(a, ["cookie"])
        if cookie.isEmpty {
            return result(a, "failed", "缺少凭据：点「网页登录」登录智谱清言采集 Cookie")
        }
        let secret = field(a, ["appSecret"])
        if secret.isEmpty {
            return result(a, "failed", "缺少 APP_SECRET：到原仓库 ZhipuCheckin.kt 里复制该常量填入配置（只填一次）")
        }
        let cookies = parseCookie(cookie)
        var access = cookies["chatglm_token"] ?? ""
        let refreshTok = cookies["chatglm_refresh_token"] ?? ""
        if access.isEmpty && refreshTok.isEmpty {
            return result(a, "failed", "Cookie 里没有 chatglm_token / chatglm_refresh_token，请重新登录采集")
        }
        var deviceId = field(a, ["deviceId"])
        if deviceId.isEmpty {
            if let payload = jwtPayload(access), let d = payload["device_id"] as? String, !d.isEmpty {
                deviceId = d
            } else {
                let uid = (jwtPayload(access)?["user_id"] as? String)
                    ?? (jwtPayload(access)?["sub"] as? String) ?? ""
                deviceId = Hash.md5(uid.isEmpty ? "chatglm-device-" + String(cookie.prefix(64))
                                                  : "chatglm-device-" + uid)
            }
        }
        func signHeaders() -> [String: String] {
            let raw = "\(Int64(Date().timeIntervalSince1970 * 1000))"
            let digits = raw.compactMap { $0.wholeNumberValue }
            var ts = raw
            if digits.count >= 3 {
                let check = (digits.reduce(0, +) - digits[digits.count - 2]) % 10
                ts = String(raw.dropLast(2)) + "\(check)" + String(raw.suffix(1))
            }
            let nonce = (0..<16).map { _ in String(format: "%02x", Int(UInt8.random(in: 0...255))) }.joined()
            return [
                "Content-Type": "application/json",
                "App-Name": "chatglm",
                "X-App-Platform": "pc",
                "X-App-Version": "2.0.7",
                "X-Device-Id": deviceId,
                "X-Timestamp": ts,
                "X-Nonce": nonce,
                "X-Sign": Hash.md5("\(ts)-\(nonce)-\(secret)"),
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            ]
        }
        let base = "https://chatglm.cn"
        if !refreshTok.isEmpty {
            var h = signHeaders()
            h["Authorization"] = "Bearer \(refreshTok)"
            if let r = try? await HTTP.request("POST", base + "/chatglm/user-api/user/refresh",
                                               headers: h, body: Data("{}".utf8)),
               r.status == 200, (digDouble(r.json, "status")).map(Int.init) == 0,
               let newAccess = digString(r.json, "result.access_token"), !newAccess.isEmpty {
                if (dig(r.json, "result.is_guest") as? Bool) == true {
                    return result(a, "failed", "登录态已失效（游客态）：请重新登录一次")
                }
                access = newAccess
                if let newRefresh = digString(r.json, "result.refresh_token"),
                   !newRefresh.isEmpty, newRefresh != refreshTok {
                    var updated = cookies
                    updated["chatglm_refresh_token"] = newRefresh
                    updated["chatglm_token"] = newAccess
                    persist(a, ["cookie": updated.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")])
                }
            } else if access.isEmpty {
                return result(a, "failed", "refresh token 已失效或过期：请重新登录智谱清言采集 Cookie")
            }
        }
        var h = signHeaders()
        h["Authorization"] = "Bearer \(access)"
        let r = try await HTTP.request("POST", base + "/chatglm/member-api/member/daily_login_score",
                                       headers: h, body: Data("{}".utf8))
        let st = (digDouble(r.json, "status")).map(Int.init) ?? -1
        if r.status != 200 {
            let hint: String
            switch st {
            case 40102: hint = "access token 无效：请重新登录"
            case 40103: hint = "token 有效但是游客态：请重新登录"
            case 40001: hint = "签名头缺失或 APP_SECRET 不对"
            default: hint = digString(r.json, "message") ?? String(r.text.prefix(120))
            }
            return result(a, "failed", "签到失败：\(hint)")
        }
        switch st {
        case 10001:
            return result(a, "already", "今日已签到（之前领过了）")
        case 0, 10000:
            var gained: Double? = nil
            for k in ["score", "reward", "add_score", "gain", "points"] {
                if let v = digDouble(r.json, "result.\(k)"), v > 0 { gained = v; break }
            }
            return result(a, "success",
                          "签到成功" + (gained.map { " +\(Int($0)) 积分" } ?? ""), points: gained)
        default:
            return result(a, "failed", "签到未成功（status=\(st) \(digString(r.json, "message") ?? "")）")
        }
    }

    // MARK: Qianfan / DuMate

    static func qianfan(_ a: Account) async throws -> CheckinResult {
        let cookie = field(a, ["cookie"])
        if cookie.isEmpty {
            return result(a, "failed", "缺少凭据：点「网页登录」登录百度智能云采集 Cookie")
        }
        let cookies = parseCookie(cookie)
        guard cookies["BDUSS"] != nil, let csrfRaw = cookies["bce-user-info"] else {
            return result(a, "failed", "Cookie 里没有 BDUSS / bce-user-info：游客态，请重新登录")
        }
        let csrf = csrfRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            .removingPercentEncoding ?? csrfRaw
        let host = "https://console.bce.baidu.com"
        let headers = [
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": host, "Referer": host + "/",
            "Cookie": cookie, "csrftoken": csrf,
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
        ]
        func info() async throws -> ([String: Any]?, String) {
            let r = try await HTTP.request("GET", host + "/api/dumate/points/loginBonusInfo", headers: headers)
            guard let doc = r.json as? [String: Any] else {
                return (nil, "响应非 JSON（HTTP \(r.status)），登录态可能已失效")
            }
            if (doc["success"] as? Bool) != true {
                return (nil, "登录态已失效或被网关拦截，请重新网页登录采集 Cookie")
            }
            return ((doc["result"] as? [String: Any]) ?? (doc["data"] as? [String: Any]) ?? doc, "")
        }
        let (res, err) = try await info()
        guard let res else { return result(a, "failed", err) }
        let total0 = (res["totalPoints"] as? NSNumber)?.doubleValue
            ?? (res["total"] as? NSNumber)?.doubleValue
        if (res["hasIssued"] as? Bool) == true {
            return result(a, "already", "今日已签到", balance: total0.map { "\(Int($0))" })
        }
        let claim = try await HTTP.request("POST", host + "/api/dumate/points/loginBonus",
                                           headers: headers, body: Data("{}".utf8))
        guard let doc = claim.json as? [String: Any], (doc["success"] as? Bool) == true else {
            let msg = digString(claim.json, "message.msg") ?? digString(claim.json, "message")
                ?? String(claim.text.prefix(120))
            return result(a, "failed", "领取失败：\(msg)")
        }
        var gained: Double? = nil
        if let n = doc["result"] as? NSNumber { gained = n.doubleValue }
        let (res2, _) = try await info()
        let total = (res2?["totalPoints"] as? NSNumber)?.doubleValue ?? total0
        return result(a, "success",
                      "签到成功" + (gained.map { " +\(Int($0)) 积分" } ?? ""),
                      points: gained, balance: total.map { "\(Int($0))" })
    }
}
