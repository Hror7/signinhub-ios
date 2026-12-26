import Foundation
import Security

// MARK: - Keychain (credentials only)

enum Keychain {
    private static let service = "com.kai.signinhub.ios"

    static func set(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        if value.isEmpty { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - JSON file store

final class JSONStore {
    static let shared = JSONStore()
    private let lock = NSLock()

    private func url(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(name)
    }

    func read(_ name: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    func write(_ name: String, _ object: Any) {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url(name), options: [.atomic])
    }

    func delete(_ name: String) {
        try? FileManager.default.removeItem(at: url(name))
    }
}

// MARK: - Models

struct ProviderField {
    let key: String
    let label: String
    let secret: Bool
    let hint: String
    init(_ key: String, _ label: String, secret: Bool = true, hint: String = "") {
        self.key = key; self.label = label; self.secret = secret; self.hint = hint
    }
}

struct ProviderDef {
    let id: String
    let name: String
    let fields: [ProviderField]
    let loginURL: String?
    let note: String
}

struct Account {
    var id: String
    var provider: String
    var label: String
    var enabled: Bool
    var fields: [String: String]

    var dict: [String: Any] {
        ["id": id, "provider": provider, "label": label, "enabled": enabled, "fields": fields]
    }
}

struct CheckinResult {
    var provider: String
    var accountId: String
    var label: String
    var status: String   // success | already | failed | skipped
    var message: String
    var points: Double?
    var balance: String?
    var ts: Double = Date().timeIntervalSince1970

    var dict: [String: Any] {
        var d: [String: Any] = [
            "provider": provider, "account_id": accountId, "label": label,
            "status": status, "message": message, "ts": ts,
            "date": Store.today(),
        ]
        if let p = points { d["points"] = p }
        if let b = balance { d["balance"] = b }
        return d
    }
}

// MARK: - App state

enum Store {
    static func today() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f.string(from: Date())
    }

    // Settings (non-secret): reminder time, auto toggle, theme
    static func settings() -> [String: Any] {
        (JSONStore.shared.read("settings.json") as? [String: Any]) ?? [
            "reminder_enabled": true, "reminder_time": "09:00",
            "auto_enabled": true, "theme": "dark",
        ]
    }

    static func saveSettings(_ s: [String: Any]) {
        JSONStore.shared.write("settings.json", s)
    }

    // Accounts: metadata in file, field values in Keychain
    static func accounts() -> [Account] {
        let raw = (JSONStore.shared.read("accounts.json") as? [[String: Any]]) ?? []
        return raw.compactMap { r in
            guard let id = r["id"] as? String, let provider = r["provider"] as? String else { return nil }
            var fields: [String: String] = [:]
            if let blob = Keychain.get("acct:\(id)"),
               let data = blob.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                fields = obj
            }
            return Account(id: id, provider: provider,
                           label: (r["label"] as? String) ?? "",
                           enabled: (r["enabled"] as? Bool) ?? true,
                           fields: fields)
        }
    }

    static func saveAccounts(_ accounts: [Account]) {
        let meta: [[String: Any]] = accounts.map {
            ["id": $0.id, "provider": $0.provider, "label": $0.label, "enabled": $0.enabled]
        }
        JSONStore.shared.write("accounts.json", meta)
        for a in accounts {
            if let data = try? JSONSerialization.data(withJSONObject: a.fields),
               let s = String(data: data, encoding: .utf8) {
                Keychain.set(s, for: "acct:\(a.id)")
            }
        }
    }

    static func history() -> [[String: Any]] {
        (JSONStore.shared.read("history.json") as? [[String: Any]]) ?? []
    }

    static func appendHistory(_ results: [CheckinResult]) {
        var h = history()
        h.append(contentsOf: results.map { $0.dict })
        if h.count > 5000 { h = Array(h.suffix(5000)) }
        JSONStore.shared.write("history.json", h)
    }

    static func resetAll() {
        Keychain.deleteAll()
        JSONStore.shared.delete("accounts.json")
        JSONStore.shared.delete("history.json")
        JSONStore.shared.delete("settings.json")
    }
}
