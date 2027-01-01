import Foundation
import Security
import TingyuCore

/// 令牌类秘密（登录令牌、下载令牌、订单 claim）存钥匙串，不进 UserDefaults 明文。
/// 旧版本存在 UserDefaults 里的，首次读取时搬进钥匙串并删掉明文。
enum SecureStore {
    private static let service = "com.luotong.tingyufm"

    static func migrated(_ key: String) -> String {
        if let value = get(key), !value.isEmpty { return value }
        let legacy = UserDefaults.standard.string(forKey: key) ?? ""
        if !legacy.isEmpty {
            set(legacy, forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        return legacy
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

    static func set(_ value: String, forKey key: String) {
        remove(key)
        guard !value.isEmpty else { return }
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func remove(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// 邮箱授权：与音乐站同一接口，全部走自有服务器。
@MainActor final class Access: ObservableObject {
    @Published var email = UserDefaults.standard.string(forKey: "tingyu.email") ?? ""
    @Published var loggedIn = false
    @Published var message = ""
    /// 下载开通：微信赞赏（小号收款监听）自动开通；开通码兜底。
    @Published var downloadEmail = UserDefaults.standard.string(forKey: "tingyu.downloadEmail") ?? ""
    @Published var downloadActive = false
    /// 支付配置（服务器下发，不含任何密钥）
    @Published var payEnabled = false
    /// 微信赞赏自动开通（小号收款监听）是否可用
    @Published var paywatchEnabled = false
    @Published var payPriceCents = 0
    @Published var payDays = 365
    /// 开通套餐档位（服务器下发）：买家选天数，价格以服务器为准
    @Published var payPlans: [PayPlan] = []
    private var payOrderId = UserDefaults.standard.string(forKey: "tingyu.payOrderId") ?? ""
    private var payClaim = SecureStore.migrated("tingyu.payClaim")
    private var payOrderEmail = UserDefaults.standard.string(forKey: "tingyu.payOrderEmail") ?? ""

    static func normalizedEmail(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    /// 下载开通绑当前登录邮箱：换账号/退出后，别人的开通不显示、不能用。
    var downloadBoundToLogin: Bool {
        loggedIn && !Self.normalizedEmail(email).isEmpty
            && Self.normalizedEmail(downloadEmail) == Self.normalizedEmail(email)
    }
    private func recomputeDownloadActive() {
        downloadActive = downloadBoundToLogin && !downloadToken.isEmpty
            && (downloadExpiresAt == nil || downloadExpiresAt! > Date().timeIntervalSince1970)
    }
    /// 下载令牌按邮箱分开存，换账号各自恢复，不互相覆盖。
    private func downloadTokenKey(_ value: String) -> String {
        "tingyu.downloadToken." + Self.normalizedEmail(value)
    }
    private func downloadExpiryKey(_ value: String) -> String {
        "tingyu.downloadExpiresAt." + Self.normalizedEmail(value)
    }
    /// 载入当前登录邮箱的下载令牌；旧版单槽令牌属于当前邮箱时搬过来。
    private func loadDownloadForCurrentEmail() {
        let current = Self.normalizedEmail(email)
        guard loggedIn, !current.isEmpty else {
            downloadToken = ""; recomputeDownloadActive(); return
        }
        var stored = SecureStore.get(downloadTokenKey(current)) ?? ""
        var expiry = UserDefaults.standard.double(forKey: downloadExpiryKey(current))
        if stored.isEmpty, Self.normalizedEmail(downloadEmail) == current {
            let legacy = SecureStore.migrated("tingyu.downloadToken")
            if !legacy.isEmpty {
                stored = legacy
                expiry = UserDefaults.standard.double(forKey: "tingyu.downloadExpiresAt")
                SecureStore.set(stored, forKey: downloadTokenKey(current))
                UserDefaults.standard.set(expiry, forKey: downloadExpiryKey(current))
            }
        }
        downloadToken = stored
        downloadEmail = stored.isEmpty ? downloadEmail : current
        downloadExpiresAt = expiry > 0 ? expiry : nil
        recomputeDownloadActive()
    }
    private func saveDownloadToken() {
        let current = Self.normalizedEmail(downloadEmail)
        guard !current.isEmpty else { return }
        SecureStore.set(downloadToken, forKey: downloadTokenKey(current))
        UserDefaults.standard.set(downloadEmail, forKey: "tingyu.downloadEmail")
        UserDefaults.standard.set(downloadExpiresAt ?? 0, forKey: downloadExpiryKey(current))
        UserDefaults.standard.set(downloadExpiresAt ?? 0, forKey: "tingyu.downloadExpiresAt")
    }
    private func clearDownloadToken() {
        let current = Self.normalizedEmail(email)
        if !current.isEmpty {
            SecureStore.remove(downloadTokenKey(current))
            UserDefaults.standard.removeObject(forKey: downloadExpiryKey(current))
        }
        downloadToken = ""
        downloadExpiresAt = nil
        downloadActive = false
    }
    private func requireBoundEmail(_ input: String) throws -> String {
        guard loggedIn else {
            throw NSError(domain: "Tingyu", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "请先登录，下载开通绑登录邮箱"])
        }
        let value = Self.normalizedEmail(input)
        guard value == Self.normalizedEmail(email) else {
            throw NSError(domain: "Tingyu", code: 8,
                          userInfo: [NSLocalizedDescriptionKey: "下载开通只能绑当前登录邮箱 \(email)"])
        }
        return value
    }
    private func clearPayOrder() {
        payOrderId = ""; payClaim = ""; payOrderEmail = ""
        UserDefaults.standard.removeObject(forKey: "tingyu.payOrderId")
        SecureStore.remove("tingyu.payClaim")
        UserDefaults.standard.removeObject(forKey: "tingyu.payOrderEmail")
    }

    @Published var downloadExpiresAt: Double? = {
        let value = UserDefaults.standard.double(forKey: "tingyu.downloadExpiresAt")
        return value > 0 ? value : nil
    }()
    private var downloadToken = SecureStore.migrated("tingyu.downloadToken")
    private let downloadBase = "https://music.xn--1lqq7iexp1vp.com/download-api"
    private var token = SecureStore.migrated("tingyu.token")
    private var expiresAt = UserDefaults.standard.double(forKey: "tingyu.expiresAt")
    private var channel = UserDefaults.standard.string(forKey: "tingyu.channel") ?? "paid"
    private var challenge = ""
    private let paid = "https://music.xn--1lqq7iexp1vp.com/api/server-access"
    private let free = "https://music.xn--1lqq7iexp1vp.com/api-free/server-access"
    private var base: String { channel == "free" ? free : paid }
    /// 个人中心显示的播放通道。
    var channelLabel: String { "自有服务器" }

    init() {
        loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000
        loadDownloadForCurrentEmail()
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

    func sendCode() async -> Bool {
        email = Self.normalizedEmail(email)
        message = "发送中…"
        do {
            if let tier = try? await call("tier", ["email": email], base: paid), let value = tier["tier"] as? String {
                channel = value; UserDefaults.standard.set(value, forKey: "tingyu.channel")
            }
            let result = try await call("request", ["email": email])
            guard let id = result["challenge"] as? String, !id.isEmpty else {
                message = "发送失败，请重试"
                return false
            }
            challenge = id
            UserDefaults.standard.set(email, forKey: "tingyu.email")
            message = "验证码已发送到邮箱"
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func verify(code: String) async {
        do {
            let result = try await call("verify", ["challenge": challenge, "code": code])
            token = result["token"] as? String ?? ""
            expiresAt = result["expiresAt"] as? Double ?? 0
            SecureStore.set(token, forKey: "tingyu.token")
            UserDefaults.standard.set(expiresAt, forKey: "tingyu.expiresAt")
            loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000
            email = Self.normalizedEmail(email)
            UserDefaults.standard.set(email, forKey: "tingyu.email")
            // 待付订单是别人的邮箱下的，换账号后清掉，别把开通领到这台机上。
            if !payOrderEmail.isEmpty,
               Self.normalizedEmail(payOrderEmail) != email { clearPayOrder() }
            loadDownloadForCurrentEmail()
            // 服务器有开通记录就自动恢复，不用再输开通码。
            Task { await restoreDownload() }
            message = loggedIn ? "登录成功" : "登录失败"
        } catch { message = error.localizedDescription }
    }

    func checkExpiry() {
        if loggedIn && expiresAt <= Date().timeIntervalSince1970 * 1000 { logout() }
    }

    func waitForExpiry() async {
        while loggedIn && !Task.isCancelled {
            let seconds = expiresAt / 1000 - Date().timeIntervalSince1970
            if seconds <= 0 { checkExpiry(); return }
            do { try await Task.sleep(for: .seconds(min(seconds, 3600))) }
            catch { return }
        }
    }

    func logout() {
        challenge = ""
        message = ""
        token = ""; expiresAt = 0; loggedIn = false
        // 开通记录留给原账号，下次同邮箱登录恢复；退出/换账号期间不显示不能用。
        downloadActive = false
        SecureStore.remove("tingyu.token")
        UserDefaults.standard.removeObject(forKey: "tingyu.expiresAt")
    }

    func audioURL(for track: Track) async throws -> URL {
        guard loggedIn else { throw NSError(domain: "Tingyu", code: 2, userInfo: [NSLocalizedDescriptionKey: "请先邮箱授权"]) }
        let result = try await call("source", ["id": track.id])
        guard let path = result["path"] as? String else { throw NSError(domain: "Tingyu", code: 3, userInfo: [NSLocalizedDescriptionKey: "取不到歌曲链接"]) }
        let suffix = path.hasPrefix("/api/server-access") ? String(path.dropFirst("/api/server-access".count)) : path
        guard let url = URL(string: base + suffix), url.scheme == "https",
              url.host == URL(string: base)?.host else { throw NSError(domain: "Tingyu", code: 4) }
        return url
    }

    // MARK: - 下载开通

    private func downloadError(_ data: Data, _ fallback: String) -> NSError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return NSError(domain: "Tingyu", code: 5,
                       userInfo: [NSLocalizedDescriptionKey: json?["error"] as? String ?? fallback])
    }

    /// 输入邮箱+开通码开通下载，成功后令牌存本地。
    func redeemDownload(email: String, code: String) async throws {
        let boundEmail = try requireBoundEmail(email)
        var request = URLRequest(url: URL(string: downloadBase + "/redeem")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["email": boundEmail,
                             "code": code.trimmingCharacters(in: .whitespaces)])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let newToken = json["token"] as? String else {
            throw downloadError(data, "开通失败，检查邮箱和开通码")
        }
        downloadToken = newToken
        downloadEmail = Self.normalizedEmail(json["email"] as? String ?? boundEmail)
        downloadExpiresAt = json["expiresAt"] as? Double
        recomputeDownloadActive()
        saveDownloadToken()
    }

    /// 登录恢复开通：凭登录令牌让服务器核对邮箱，有开通记录就发下载令牌。
    /// 网络失败保留本地状态；服务器明确说没开通才清本地令牌。
    func restoreDownload() async {
        guard loggedIn, !token.isEmpty else { return }
        var request = URLRequest(url: URL(string: downloadBase + "/restore")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        let serverEmail = Self.normalizedEmail(json["email"] as? String ?? "")
        guard serverEmail == Self.normalizedEmail(email) else { return }
        if json["active"] as? Bool == true, let newToken = json["token"] as? String {
            downloadToken = newToken
            downloadEmail = serverEmail
            downloadExpiresAt = json["expiresAt"] as? Double
            saveDownloadToken()
            recomputeDownloadActive()
        } else if json["active"] as? Bool == false {
            clearDownloadToken()
        }
    }

    /// 向服务器确认下载还开着（停用/过期后本地立刻失效）。
    /// 网络失败保留本地状态，不误报未开通；令牌失效时走登录恢复重新领。
    func refreshDownloadStatus() async {
        loadDownloadForCurrentEmail()
        guard downloadBoundToLogin, !downloadToken.isEmpty else {
            downloadActive = false
            await restoreDownload()
            return
        }
        var request = URLRequest(url: URL(string: downloadBase + "/status")!)
        request.timeoutInterval = 10
        request.setValue("Bearer " + downloadToken, forHTTPHeaderField: "Authorization")
        let result = try? await URLSession.shared.data(for: request)
        guard let (data, response) = result else {
            recomputeDownloadActive()
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            clearDownloadToken()
            await restoreDownload()
            return
        }
        guard status == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            recomputeDownloadActive()
            return
        }
        let serverEmail = Self.normalizedEmail(json["email"] as? String ?? downloadEmail)
        guard serverEmail == Self.normalizedEmail(email) else { downloadActive = false; return }
        downloadEmail = serverEmail
        downloadExpiresAt = json["expiresAt"] as? Double
        saveDownloadToken()
        recomputeDownloadActive()
    }


    // MARK: - 虎皮椒支付自动开通（密钥只在服务器，App 只拿支付链接）

    func refreshPayConfig() async {
        guard let (data, response) = try? await URLSession.shared.data(
                from: URL(string: downloadBase + "/pay/config")!),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        payEnabled = json["enabled"] as? Bool ?? false
        paywatchEnabled = json["paywatchEnabled"] as? Bool ?? false
        payPriceCents = json["priceCents"] as? Int ?? 0
        payDays = json["days"] as? Int ?? 365
        payPlans = (json["plans"] as? [[String: Any]] ?? []).compactMap { item in
            guard let days = item["days"] as? Int,
                  let price = item["priceCents"] as? Int, price > 0 else { return nil }
            return PayPlan(days: days, priceCents: price)
        }
        if payPlans.isEmpty, payPriceCents > 0 {
            payPlans = [PayPlan(days: payDays, priceCents: payPriceCents)]
        }
    }

    /// 下单，返回虎皮椒支付链接（微信/支付宝）。订单与 claim 存本地，付完轮询开通。
    func createPayOrder(email: String, days: Int? = nil) async throws -> URL {
        let boundEmail = try requireBoundEmail(email)
        var request = URLRequest(url: URL(string: downloadBase + "/pay/create")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 下单必须登录：带登录令牌，订单邮箱以服务器核对的登录邮箱为准
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        var payload: [String: Any] = ["email": boundEmail]
        if let days { payload["days"] = days }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let orderId = json["orderId"] as? String,
              let claim = json["claim"] as? String,
              let payURL = URL(string: json["payUrl"] as? String ?? ""),
              payURL.scheme == "https" else {
            throw downloadError(data, "支付下单失败，稍后再试")
        }
        payOrderId = orderId; payClaim = claim; payOrderEmail = boundEmail
        UserDefaults.standard.set(orderId, forKey: "tingyu.payOrderId")
        SecureStore.set(claim, forKey: "tingyu.payClaim")
        UserDefaults.standard.set(boundEmail, forKey: "tingyu.payOrderEmail")
        return payURL
    }

    /// 微信赞赏下单：服务器固定价下单（不加尾数），扫小号赞赏码付定价、备注填邮箱
    /// 金额，服务器监听到账后自动开通并把开通码发到邮箱。
    /// 返回实际要付的金额（分）。订单与 claim 存本地，付完轮询开通。
    func createPaywatchOrder(email: String, days: Int? = nil) async throws -> Int {
        let boundEmail = try requireBoundEmail(email)
        var request = URLRequest(url: URL(string: downloadBase + "/paywatch/create")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 下单必须登录：带登录令牌，订单邮箱以服务器核对的登录邮箱为准
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        var payload: [String: Any] = ["email": boundEmail]
        if let days { payload["days"] = days }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let orderId = json["orderId"] as? String,
              let claim = json["claim"] as? String,
              let amountCents = json["amountCents"] as? Int else {
            throw downloadError(data, "下单失败，稍后再试")
        }
        payOrderId = orderId; payClaim = claim; payOrderEmail = boundEmail
        UserDefaults.standard.set(orderId, forKey: "tingyu.payOrderId")
        SecureStore.set(claim, forKey: "tingyu.payClaim")
        UserDefaults.standard.set(boundEmail, forKey: "tingyu.payOrderEmail")
        return amountCents
    }

    /// 轮询订单：回调开通后拿到下载令牌。返回 true 表示已开通。
    @discardableResult
    func pollPayStatus() async -> Bool {
        guard loggedIn, !payOrderId.isEmpty, !payClaim.isEmpty else { return false }
        if !payOrderEmail.isEmpty,
           Self.normalizedEmail(payOrderEmail) != Self.normalizedEmail(email) {
            clearPayOrder(); return false
        }
        var request = URLRequest(url: URL(string: downloadBase + "/pay/status")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["orderId": payOrderId, "claim": payClaim])
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["paid"] as? Bool == true,
              let newToken = json["token"] as? String else { return false }
        let serverEmail = Self.normalizedEmail(json["email"] as? String ?? payOrderEmail)
        guard serverEmail == Self.normalizedEmail(email) else { clearPayOrder(); return false }
        downloadToken = newToken
        downloadEmail = serverEmail
        downloadExpiresAt = json["expiresAt"] as? Double
        recomputeDownloadActive()
        clearPayOrder()
        saveDownloadToken()
        return true
    }

    /// 下载服务器原文件到 App 的 Documents/Downloads，返回本地文件地址。
    func downloadTrack(_ track: Track) async throws -> URL {
        guard downloadBoundToLogin, downloadActive, !downloadToken.isEmpty else {
            throw NSError(domain: "Tingyu", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "下载未开通"])
        }
        // 歌词跟歌曲一起下：并行拉下来存本地，下载完离线播放也有歌词。
        // 歌词拉不到不挡下载（ensure 失败只返回 nil）。
        let lyricsTask = Task { await LyricsStore.ensure(track) }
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
        let rawExt = (decodedFile as NSString).pathExtension
        let ext = rawExt.allSatisfy { $0.isLetter || $0.isNumber } ? rawExt : ""
        var safeTitle = track.title.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if safeTitle.isEmpty { safeTitle = "track-\(track.trackNumber)" }
        let folder = LocalLibrary.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var fileName = ext.isEmpty ? safeTitle : safeTitle + "." + ext
        // 同名歌已下载过且属于别的歌时带上专辑名，别把人家的文件覆盖掉。
        if let owner = LocalLibrary.ownerID(ofFileName: fileName), owner != track.id {
            let safeAlbum = track.album.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
                .joined(separator: "-")
            fileName = ext.isEmpty ? "\(safeTitle) - \(safeAlbum)"
                                   : "\(safeTitle) - \(safeAlbum).\(ext)"
        }
        let destination = folder.appendingPathComponent(fileName)
        // 落点必须在下载目录内，防异常标题把删除/移动指向目录外。
        guard destination.deletingLastPathComponent().path == folder.path else {
            throw NSError(domain: "Tingyu", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "下载文件名不合法"])
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        // 登记进本地歌曲清单，之后在「本地歌曲」里离线播放。
        LocalLibrary.shared.record(track: track, fileURL: destination)
        // 等歌词也存好再报下载完成，免得刚下完立刻断网还是没歌词。
        _ = await lyricsTask.value
        return destination
    }
}
