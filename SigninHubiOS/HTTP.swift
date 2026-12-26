import Foundation
import CryptoKit

struct HTTPResponse {
    let status: Int
    let data: Data
    let headers: [AnyHashable: Any]
    var text: String { String(data: data, encoding: .utf8) ?? "" }
    var json: Any? { try? JSONSerialization.jsonObject(with: data) }
    var jsonDict: [String: Any] { (json as? [String: Any]) ?? [:] }
}

enum HTTP {
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }()

    static func request(_ method: String, _ urlString: String,
                        headers: [String: String] = [:],
                        body: Data? = nil) async throws -> HTTPResponse {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "HTTP", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效 URL: \(urlString)"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        return HTTPResponse(status: http?.statusCode ?? 0, data: data, headers: http?.allHeaderFields ?? [:])
    }

    static func jsonBody(_ obj: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: obj)
    }

    static func formBody(_ pairs: [(String, String)]) -> Data {
        let s = pairs.map { "\(pct($0.0))=\(pct($0.1))" }.joined(separator: "&")
        return Data(s.utf8)
    }

    static func pct(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - Hashing helpers

enum Hash {
    static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", Int($0)) }.joined()
    }
    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", Int($0)) }.joined()
    }
    static func hmacSHA256(key: String, message: String) -> String {
        let k = SymmetricKey(data: Data(key.utf8))
        return HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: k)
            .map { String(format: "%02x", Int($0)) }.joined()
    }
}

// MARK: - JSON value digging

func dig(_ obj: Any?, _ path: String) -> Any? {
    var cur = obj
    for part in path.split(separator: ".") {
        if let d = cur as? [String: Any] {
            cur = d[String(part)]
        } else if let a = cur as? [Any], let i = Int(part), i < a.count {
            cur = a[i]
        } else {
            return nil
        }
    }
    return cur
}

func digString(_ obj: Any?, _ path: String) -> String? {
    if let s = dig(obj, path) as? String { return s }
    if let n = dig(obj, path) as? NSNumber { return n.stringValue }
    return nil
}

func digDouble(_ obj: Any?, _ path: String) -> Double? {
    if let n = dig(obj, path) as? NSNumber { return n.doubleValue }
    if let s = dig(obj, path) as? String { return Double(s) }
    return nil
}

func containsAny(_ text: String, _ needles: [String]) -> Bool {
    needles.contains { text.contains($0) }
}
