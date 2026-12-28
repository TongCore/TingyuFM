import Foundation
import TingyuCore

// 邮箱授权：与音乐站同一接口。名单内走自有服务器，其余走免费通道。
@MainActor final class Access: ObservableObject {
    @Published var email = UserDefaults.standard.string(forKey: "tingyu.email") ?? ""
    @Published var loggedIn = false
    @Published var message = ""
    /// 下载开通：赞赏后站长在后台按邮箱开通、发开通码，App 输码换下载令牌。
    @Published var downloadEmail = UserDefaults.standard.string(forKey: "tingyu.downloadEmail") ?? ""
    @Published var downloadActive = false
    @Published var downloadExpiresAt: Double? = {
        let value = UserDefaults.standard.double(forKey: "tingyu.downloadExpiresAt")
        return value > 0 ? value : nil
    }()
    private var downloadToken = UserDefaults.standard.string(forKey: "tingyu.downloadToken") ?? ""
    private let downloadBase = "https://music.xn--1lqq7iexp1vp.com/download-api"
    private var token = UserDefaults.standard.string(forKey: "tingyu.token") ?? ""
    private var expiresAt = UserDefaults.standard.double(forKey: "tingyu.expiresAt")
    private var channel = UserDefaults.standard.string(forKey: "tingyu.channel") ?? "paid"
    private var challenge = ""
    private let paid = "https://music.xn--1lqq7iexp1vp.com/api/server-access"
    private let free = "https://music.xn--1lqq7iexp1vp.com/api-free/server-access"
    private var base: String { channel == "free" ? free : paid }

    init() {
        loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000
        downloadActive = !downloadToken.isEmpty
            && (downloadExpiresAt == nil || downloadExpiresAt! > Date().timeIntervalSince1970)
    }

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

    // MARK: - 下载开通（后台：music 站 /download-admin，独立端口 3022）

    private func downloadError(_ data: Data, _ fallback: String) -> NSError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return NSError(domain: "Tingyu", code: 5,
                       userInfo: [NSLocalizedDescriptionKey: json?["error"] as? String ?? fallback])
    }

    /// 输入邮箱+开通码开通下载，成功后令牌存本地。
    func redeemDownload(email: String, code: String) async throws {
        var request = URLRequest(url: URL(string: downloadBase + "/redeem")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["email": email.trimmingCharacters(in: .whitespaces).lowercased(),
                             "code": code.trimmingCharacters(in: .whitespaces)])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let newToken = json["token"] as? String else {
            throw downloadError(data, "开通失败，检查邮箱和开通码")
        }
        downloadToken = newToken
        downloadEmail = json["email"] as? String ?? email
        downloadExpiresAt = json["expiresAt"] as? Double
        downloadActive = true
        UserDefaults.standard.set(downloadToken, forKey: "tingyu.downloadToken")
        UserDefaults.standard.set(downloadEmail, forKey: "tingyu.downloadEmail")
        UserDefaults.standard.set(downloadExpiresAt ?? 0, forKey: "tingyu.downloadExpiresAt")
    }

    /// 向服务器确认下载还开着（停用/过期后本地立刻失效）。
    func refreshDownloadStatus() async {
        guard !downloadToken.isEmpty else { downloadActive = false; return }
        var request = URLRequest(url: URL(string: downloadBase + "/status")!)
        request.setValue("Bearer " + downloadToken, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            downloadActive = false
            return
        }
        downloadActive = true
        downloadEmail = json["email"] as? String ?? downloadEmail
        downloadExpiresAt = json["expiresAt"] as? Double
        UserDefaults.standard.set(downloadExpiresAt ?? 0, forKey: "tingyu.downloadExpiresAt")
    }

    /// 下载服务器原文件到 App 的 Documents/Downloads，返回本地文件地址。
    func downloadTrack(_ track: Track) async throws -> URL {
        guard downloadActive, !downloadToken.isEmpty else {
            throw NSError(domain: "Tingyu", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "下载未开通"])
        }
        let encodedID = track.id.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics) ?? track.id
        var request = URLRequest(url: URL(string: downloadBase + "/file?id=" + encodedID)!)
        request.setValue("Bearer " + downloadToken, forHTTPHeaderField: "Authorization")
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let data = (try? Data(contentsOf: tempURL)) ?? Data()
            downloadActive = false
            throw downloadError(data, "下载失败，下载可能已过期或停用")
        }
        let decodedFile = track.file.removingPercentEncoding ?? track.file
        let ext = (decodedFile as NSString).pathExtension
        let safeTitle = track.title.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(
            ext.isEmpty ? safeTitle : safeTitle + "." + ext)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }
}
