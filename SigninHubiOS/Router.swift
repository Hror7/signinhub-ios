import Foundation

enum Router {
    static func handle(method: String, path rawPath: String, body: String) async -> String {
        let parts = rawPath.split(separator: "?", maxSplits: 1).map(String.init)
        let path = parts.first ?? rawPath
        var query: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { query[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
            }
        }
        let bodyObj = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:]

        switch (method.uppercased(), path) {
        case (_, "/api/ping"):
            return json(["ok": true, "local": true, "appVersion": "1.0.0", "versionCode": 1, "platform": "ios"])

        case ("GET", "/api/config"):
            return json(configPayload())

        case ("POST", "/api/config"):
            if let s = bodyObj["settings"] as? [String: Any] {
                var cur = Store.settings()
                for (k, v) in s { cur[k] = v }
                Store.saveSettings(cur)
                Notify.scheduleDailyReminder()
            }
            if let accounts = bodyObj["accounts"] as? [[String: Any]] {
                Store.saveAccounts(accounts.compactMap(accountFromDict))
            }
            return json(["ok": true])

        case ("POST", "/api/accounts"):
            var accounts = Store.accounts()
            if let id = bodyObj["id"] as? String, let i = accounts.firstIndex(where: { $0.id == id }) {
                if let label = bodyObj["label"] as? String { accounts[i].label = label }
                if let en = bodyObj["enabled"] as? Bool { accounts[i].enabled = en }
                if let fields = bodyObj["fields"] as? [String: String] {
                    for (k, v) in fields {
                        // Masked or empty values keep the stored credential.
                        if v.isEmpty || v.contains("***") { continue }
                        accounts[i].fields[k] = v
                    }
                }
            } else if let provider = bodyObj["provider"] as? String {
                accounts.append(Account(
                    id: UUID().uuidString, provider: provider,
                    label: (bodyObj["label"] as? String) ?? "账号",
                    enabled: (bodyObj["enabled"] as? Bool) ?? true,
                    fields: (bodyObj["fields"] as? [String: String]) ?? [:]))
            }
            Store.saveAccounts(accounts)
            return json(["ok": true, "accounts": accounts.map { $0.dict }])

        case ("POST", "/api/accounts/delete"):
            let id = bodyObj["id"] as? String ?? ""
            var accounts = Store.accounts()
            accounts.removeAll { $0.id == id }
            Keychain.set("", for: "acct:\(id)")
            Store.saveAccounts(accounts)
            return json(["ok": true])

        case ("GET", "/api/status"):
            return json(statusPayload())

        case ("GET", "/api/logs"):
            let limit = min(max(Int(query["limit"] ?? "60") ?? 60, 1), 500)
            var logs = Array(Store.history().reversed())
            if let p = query["provider"] { logs = logs.filter { ($0["provider"] as? String) == p } }
            return json(["logs": Array(logs.prefix(limit))])

        case ("GET", "/api/stats"):
            return json(statsPayload())

        case ("GET", "/api/heat"):
            return json(["cells": heatCells()])

        case ("GET", "/api/auto_status"):
            let s = Store.settings()
            return json([
                "enabled": (s["auto_enabled"] as? Bool) ?? true,
                "time": (s["reminder_time"] as? String) ?? "09:00",
                "reminder_enabled": (s["reminder_enabled"] as? Bool) ?? true,
                "note": "iOS 后台刷新由系统调度，不保证准点；建议配合快捷指令自动化打开 App 补签",
                "providers": Providers.all.map { def in
                    ["key": def.id, "label": def.name,
                     "ready": Store.accounts().contains { $0.provider == def.id && $0.enabled }]
                },
            ])

        case ("POST", "/api/auto_run"):
            let s = Store.settings()
            guard (s["auto_enabled"] as? Bool) ?? true else {
                return json(["ok": true, "ran": false])
            }
            let pending = CheckinEngine.pendingAccounts()
            guard !pending.isEmpty else { return json(["ok": true, "ran": false]) }
            let results = await CheckinEngine.run(accounts: pending, trigger: "auto-open", record: true)
            return json(["ok": true, "ran": true, "summary": CheckinEngine.summary(results),
                         "results": results.map { $0.dict }])

        case ("POST", "/api/checkin/all"):
            let results = await CheckinEngine.runAll(trigger: "manual")
            var byProvider: [String: Any] = [:]
            for r in results { byProvider[r.provider] = r.dict }
            return json(["ok": true, "trigger": "local", "results": byProvider,
                         "list": results.map { $0.dict },
                         "summary": CheckinEngine.summary(results)])

        case ("POST", "/api/refresh_totals"):
            let results = await CheckinEngine.runAll(trigger: "refresh", onlyPending: false)
            var totals: [String: Any] = [:]
            for r in results { if let b = r.balance { totals[r.provider] = b } }
            return json(["ok": true, "totals": totals, "status": statusPayload()])

        case ("POST", "/api/test_notify"):
            Notify.requestPermission()
            Notify.post(title: "签到中心", body: "测试通知：提醒功能正常")
            return json(["ok": true, "message": "已发送本地通知（若没弹出请检查通知权限）"])

        case ("POST", "/api/reset_creds"):
            if let key = bodyObj["key"] as? String, !key.isEmpty {
                var accounts = Store.accounts()
                let removed = accounts.filter { $0.provider == key }
                for a in removed { Keychain.set("", for: "acct:\(a.id)") }
                accounts.removeAll { $0.provider == key }
                Store.saveAccounts(accounts)
                return json(["ok": true, "key": key, "deleted": removed.count])
            }
            Store.resetAll()
            return json(["ok": true, "message": "已清空全部凭据与记录"])

        case ("POST", "/api/crypto_reset"):
            return json(["ok": true, "crypto_ok": true, "failures": 0,
                         "message": "iOS 版凭据存钥匙串，无需复位"])

        case ("GET", "/api/wb_accounts"):
            let list = Store.accounts().filter { $0.provider == "workbuddy" }
            return json(["ok": true, "count": list.count,
                         "list": list.map { ["id": $0.id, "name": $0.label, "uid": $0.fields["uid"] ?? ""] }])

        case ("GET", "/api/trae_probe"):
            let a = Store.accounts().first { $0.provider == "traesolo" }
            return json(["ok": true,
                         "session_ok": !(a?.fields["session"] ?? "").isEmpty,
                         "token_ok": !(a?.fields["token"] ?? "").isEmpty,
                         "device_id": a?.fields["deviceId"] ?? ""])

        default:
            if method.uppercased() == "POST", path.hasPrefix("/api/checkin/") {
                let id = String(path.dropFirst("/api/checkin/".count))
                let results = await CheckinEngine.runProvider(id, trigger: "manual", record: true)
                return json(["ok": true, "provider": id, "results": results.map { $0.dict },
                             "message": results.first?.message ?? "未配置账号"])
            }
            if method.uppercased() == "POST", path.hasPrefix("/api/test/") {
                let id = String(path.dropFirst("/api/test/".count))
                let results = await CheckinEngine.runProvider(id, trigger: "test", record: false)
                return json(["ok": true, "provider": id, "results": results.map { $0.dict },
                             "message": results.first?.message ?? "未配置账号"])
            }
            if path.hasPrefix("/api/growth") || path == "/api/wb_assets" {
                return json(["ok": false,
                             "error": "WorkBuddy 成长中心/资产页 iOS 版暂未移植，签到与余额不受影响"])
            }
            if path.hasPrefix("/api/local_creds/") {
                return json(["ok": false, "error": "手机上读不到电脑客户端凭据，请手动粘贴 token"])
            }
            if path.hasPrefix("/api/probe/") {
                let id = String(path.dropFirst("/api/probe/".count))
                let ready = Store.accounts().contains { $0.provider == id && $0.enabled }
                return json(["ok": true, "provider": id, "ready": ready,
                             "issues": ready ? [] : ["未配置账号"]])
            }
            return json(["ok": false, "error": "not found: \(path)"])
        }
    }

    // MARK: payloads

    static func configPayload() -> [String: Any] {
        [
            "providers": Providers.all.map { def in
                [
                    "id": def.id, "name": def.name, "note": def.note,
                    "login_url": def.loginURL ?? "",
                    "fields": def.fields.map {
                        ["key": $0.key, "label": $0.label, "secret": $0.secret, "hint": $0.hint]
                    },
                ] as [String: Any]
            },
            "accounts": Store.accounts().map { $0.dict },
            "settings": Store.settings(),
        ]
    }

    static func statusPayload() -> [String: Any] {
        let today = Store.today()
        let rows = Store.history().filter { ($0["date"] as? String) == today }
        return [
            "ok": true, "day": today, "today": rows,
            "streak": streakDays(),
            "providers": Providers.all.map { def in
                ["key": def.id, "label": def.name,
                 "ready": Store.accounts().contains { $0.provider == def.id && $0.enabled }]
            },
        ]
    }

    static func statsPayload() -> [String: Any] {
        let h = Store.history()
        let success = h.filter { ["success", "already"].contains(($0["status"] as? String) ?? "") }
        let points = success.compactMap { ($0["points"] as? NSNumber)?.doubleValue }.reduce(0, +)
        let month = String(Store.today().prefix(7))
        let monthDays = Set(success.filter { (($0["date"] as? String) ?? "").hasPrefix(month) }
            .compactMap { $0["date"] as? String })
        var byProvider: [String: [String: Int]] = [:]
        for row in h {
            let p = (row["provider"] as? String) ?? "?"
            let s = (row["status"] as? String) ?? "?"
            byProvider[p, default: [:]][s, default: 0] += 1
        }
        return ["ok": true, "streak": streakDays(), "total_success": success.count,
                "total_points": points, "month_done_days": monthDays.count,
                "by_provider": byProvider, "month": month]
    }

    static func heatCells() -> [[String: Any]] {
        let done = Set(Store.history()
            .filter { ["success", "already"].contains(($0["status"] as? String) ?? "") }
            .compactMap { $0["date"] as? String })
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        var cells: [[String: Any]] = []
        for offset in stride(from: 181, through: 0, by: -1) {
            let d = Calendar.current.date(byAdding: .day, value: -offset, to: Date())!
            let s = f.string(from: d)
            cells.append(["date": s, "done": done.contains(s)])
        }
        return cells
    }

    static func streakDays() -> Int {
        let done = Set(Store.history()
            .filter { ["success", "already"].contains(($0["status"] as? String) ?? "") }
            .compactMap { $0["date"] as? String })
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        var streak = 0
        var day = Date()
        if !done.contains(f.string(from: day)) {
            day = Calendar.current.date(byAdding: .day, value: -1, to: day)!
        }
        while done.contains(f.string(from: day)) {
            streak += 1
            day = Calendar.current.date(byAdding: .day, value: -1, to: day)!
        }
        return streak
    }

    private static func accountFromDict(_ r: [String: Any]) -> Account? {
        guard let provider = r["provider"] as? String else { return nil }
        return Account(id: (r["id"] as? String) ?? UUID().uuidString,
                       provider: provider,
                       label: (r["label"] as? String) ?? "",
                       enabled: (r["enabled"] as? Bool) ?? true,
                       fields: (r["fields"] as? [String: String]) ?? [:])
    }

    static func json(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"json encode failed\"}"
        }
        return s
    }
}

// MARK: - Engine

enum CheckinEngine {
    static func pendingAccounts() -> [Account] {
        let today = Store.today()
        let doneIds = Set(Store.history()
            .filter { ($0["date"] as? String) == today &&
                      ["success", "already"].contains(($0["status"] as? String) ?? "") }
            .compactMap { $0["account_id"] as? String })
        return Store.accounts().filter { $0.enabled && !doneIds.contains($0.id) }
    }

    static func runAll(trigger: String, onlyPending: Bool = true) async -> [CheckinResult] {
        let accounts = onlyPending ? pendingAccounts() : Store.accounts().filter { $0.enabled }
        return await run(accounts: accounts, trigger: trigger, record: true)
    }

    static func runProvider(_ id: String, trigger: String, record: Bool) async -> [CheckinResult] {
        let accounts = Store.accounts().filter { $0.provider == id && $0.enabled }
        if accounts.isEmpty {
            return [CheckinResult(provider: id, accountId: "", label: "",
                                  status: "failed", message: "未配置账号：到配置页添加并填写凭据")]
        }
        return await run(accounts: accounts, trigger: trigger, record: record)
    }

    static func run(accounts: [Account], trigger: String, record: Bool) async -> [CheckinResult] {
        var results: [CheckinResult] = []
        for account in accounts {
            let r = await Providers.checkin(account)
            results.append(r)
        }
        if record && !results.isEmpty {
            // Failures never overwrite a same-day success for the account.
            let today = Store.today()
            let doneIds = Set(Store.history()
                .filter { ($0["date"] as? String) == today &&
                          ["success", "already"].contains(($0["status"] as? String) ?? "") }
                .compactMap { $0["account_id"] as? String })
            Store.appendHistory(results.filter { !($0.status == "failed" && doneIds.contains($0.accountId)) })
        }
        return results
    }

    static func summary(_ results: [CheckinResult]) -> String {
        if results.isEmpty { return "今天已经全部签完啦" }
        let ok = results.filter { $0.status == "success" || $0.status == "already" }.count
        return "签到完成：\(ok)/\(results.count) 成功"
    }
}
