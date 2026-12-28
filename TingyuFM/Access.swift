import Foundation
import TingyuCore

// 邮箱授权：与音乐站同一接口。名单内走自有服务器，其余走免费通道。
@MainActor final class Access: ObservableObject {
    @Published var email = UserDefaults.standard.string(forKey: "tingyu.email") ?? ""
    @Published var loggedIn = false
    @Published var message = ""
    private var token = UserDefaults.standard.string(forKey: "tingyu.token") ?? ""
    private var expiresAt = UserDefaults.standard.double(forKey: "tingyu.expiresAt")
    private var channel = UserDefaults.standard.string(forKey: "tingyu.channel") ?? "paid"
    private var challenge = ""
    private let paid = "https://music.xn--1lqq7iexp1vp.com/api/server-access"
    private let free = "https://music.xn--1lqq7iexp1vp.com/api-free/server-access"
    private var base: String { channel == "free" ? free : paid }

    init() { loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000 }

    private func call(_ action: String, _ body: [String: String] = [:], base: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: base ?? self.base)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Tingyu-Access")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        var payload = body; payload["action"] = action
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200, let result = json["data"] as? [String: Any] else {
            throw NSError(domain: "Tingyu", code: 1, userInfo: [NSLocalizedDescriptionKey: json["error"] as? String ?? "网络不可用"])
        }
        return result
    }

    func sendCode() async {
        message = "发送中…"
        do {
            if let tier = try? await call("tier", ["email": email], base: paid), let value = tier["tier"] as? String {
                channel = value; UserDefaults.standard.set(value, forKey: "tingyu.channel")
            }
            let result = try await call("request", ["email": email])
            challenge = result["challenge"] as? String ?? ""
            UserDefaults.standard.set(email, forKey: "tingyu.email")
            message = "授权码已发送到邮箱"
        } catch { message = error.localizedDescription }
    }

    func verify(code: String) async {
        do {
            let result = try await call("verify", ["challenge": challenge, "code": code])
            token = result["token"] as? String ?? ""
            expiresAt = result["expiresAt"] as? Double ?? 0
            UserDefaults.standard.set(token, forKey: "tingyu.token")
            UserDefaults.standard.set(expiresAt, forKey: "tingyu.expiresAt")
            loggedIn = !token.isEmpty
            message = loggedIn ? "登录成功" : "登录失败"
        } catch { message = error.localizedDescription }
    }

    func logout() {
        token = ""; expiresAt = 0; loggedIn = false
        UserDefaults.standard.removeObject(forKey: "tingyu.token")
    }

    func audioURL(for track: Track) async throws -> URL {
        guard loggedIn else { throw NSError(domain: "Tingyu", code: 2, userInfo: [NSLocalizedDescriptionKey: "请先邮箱授权"]) }
        let result = try await call("source", ["id": track.id])
        guard let path = result["path"] as? String else { throw NSError(domain: "Tingyu", code: 3, userInfo: [NSLocalizedDescriptionKey: "取不到歌曲链接"]) }
        let suffix = path.hasPrefix("/api/server-access") ? String(path.dropFirst("/api/server-access".count)) : path
        guard let url = URL(string: base + suffix) else { throw NSError(domain: "Tingyu", code: 4) }
        return url
    }
}
