import Foundation
import Security
import TingyuCore

/// 令牌类秘密（登录令牌、下载令牌、订单 claim）存钥匙串，不进 UserDefaults 明文。
/// 旧版本存在 UserDefaults 里的，首次读取时搬进钥匙串并删掉明文；
/// 钥匙串里已有时也把明文残留删掉，免得清掉钥匙串后明文又把令牌复活。
enum SecureStore {
    private static let service = "com.luotong.tingyufm"

    static func migrated(_ key: String) -> String {
        if let value = get(key), !value.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            return value
        }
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
    /// 账号代际：登录成功、退出、登录被撤销都加一。异步请求出发时记下代际和邮箱，
    /// 回来先对一遍，旧账号的请求晚返回不能改新账号的下载令牌、订单 claim 或登录态。
    private var accountGeneration = 0
    /// 登录流程代际：发验证码 / 退出时加一，旧的发码、验码结果晚返回直接作废。
    private var authFlowGeneration = 0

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
    private func isCurrentAccount(_ generation: Int, email: String) -> Bool {
        generation == accountGeneration && loggedIn
            && Self.normalizedEmail(email) == Self.normalizedEmail(self.email)
    }
    private func accountSwitchedError() -> NSError {
        NSError(domain: "Tingyu", code: 10,
                userInfo: [NSLocalizedDescriptionKey: "账号已切换，请重新操作"])
    }
    /// 下载令牌按邮箱分开存，换账号各自恢复，不互相覆盖。
    private func downloadTokenKey(_ value: String) -> String {
        "tingyu.downloadToken." + Self.normalizedEmail(value)
    }
    private func downloadExpiryKey(_ value: String) -> String {
        "tingyu.downloadExpiresAt." + Self.normalizedEmail(value)
    }
    /// 旧版单槽令牌属于当前邮箱（或没记主人）时直接清；
    /// 属于别的邮箱时先迁到那个邮箱的分槽再清旧槽——downloadEmail
    /// 是单槽，马上要被当前邮箱覆盖，不迁的话那个邮箱的开通就丢了。
    private func clearLegacyDownloadSlotIfOwned(by current: String) {
        let owner = Self.normalizedEmail(
            UserDefaults.standard.string(forKey: "tingyu.downloadEmail") ?? downloadEmail)
        if !owner.isEmpty, owner != current {
            let legacy = SecureStore.migrated("tingyu.downloadToken")
            if !legacy.isEmpty,
               (SecureStore.get(downloadTokenKey(owner)) ?? "").isEmpty {
                SecureStore.set(legacy, forKey: downloadTokenKey(owner))
                UserDefaults.standard.set(
                    UserDefaults.standard.double(forKey: "tingyu.downloadExpiresAt"),
                    forKey: downloadExpiryKey(owner))
            }
        }
        SecureStore.remove("tingyu.downloadToken")
        UserDefaults.standard.removeObject(forKey: "tingyu.downloadExpiresAt")
    }
    /// 载入当前登录邮箱的下载令牌；旧版单槽令牌属于当前邮箱时搬过来并删旧槽，
    /// 之后清令牌不会再被旧槽复活。
    private func loadDownloadForCurrentEmail() {
        let current = Self.normalizedEmail(email)
        guard loggedIn, !current.isEmpty else {
            downloadToken = ""; recomputeDownloadActive(); return
        }
        var stored = SecureStore.get(downloadTokenKey(current)) ?? ""
        var expiry = UserDefaults.standard.double(forKey: downloadExpiryKey(current))
        if Self.normalizedEmail(downloadEmail) == current {
            if stored.isEmpty {
                let legacy = SecureStore.migrated("tingyu.downloadToken")
                if !legacy.isEmpty {
                    stored = legacy
                    expiry = UserDefaults.standard.double(forKey: "tingyu.downloadExpiresAt")
                    SecureStore.set(stored, forKey: downloadTokenKey(current))
                    UserDefaults.standard.set(expiry, forKey: downloadExpiryKey(current))
                }
            }
            // 已搬到按邮箱分的槽（或分槽里已有更新的）：旧单槽删掉防复活。
            clearLegacyDownloadSlotIfOwned(by: current)
        }
        downloadToken = stored
        downloadEmail = stored.isEmpty ? downloadEmail : current
        downloadExpiresAt = expiry > 0 ? expiry : nil
        recomputeDownloadActive()
    }
    private func saveDownloadToken() {
        let current = Self.normalizedEmail(downloadEmail)
        guard !current.isEmpty else { return }
        // 先看旧单槽的主人再覆盖 downloadEmail，属于当前邮箱的旧槽一并清掉。
        clearLegacyDownloadSlotIfOwned(by: current)
        SecureStore.set(downloadToken, forKey: downloadTokenKey(current))
        UserDefaults.standard.set(downloadEmail, forKey: "tingyu.downloadEmail")
        UserDefaults.standard.set(downloadExpiresAt ?? 0, forKey: downloadExpiryKey(current))
    }
    private func clearDownloadToken() {
        let current = Self.normalizedEmail(email)
        if !current.isEmpty {
            SecureStore.remove(downloadTokenKey(current))
            UserDefaults.standard.removeObject(forKey: downloadExpiryKey(current))
            // 旧单槽一起删：只删分槽的话，下次载入会把旧令牌搬回来复活。
            clearLegacyDownloadSlotIfOwned(by: current)
            if Self.normalizedEmail(downloadEmail) == current {
                downloadEmail = ""
                UserDefaults.standard.removeObject(forKey: "tingyu.downloadEmail")
            }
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
        // 本地已过期的登录令牌直接清掉，不留着等服务器拒绝。
        if !token.isEmpty, expiresAt <= Date().timeIntervalSince1970 * 1000 {
            token = ""
            expiresAt = 0
            SecureStore.remove("tingyu.token")
            UserDefaults.standard.removeObject(forKey: "tingyu.expiresAt")
        }
        loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000
        loadDownloadForCurrentEmail()
    }

    /// 登录令牌被服务器撤销（401/403）：清登录态回登录页。
    /// 只认出发时的代际和令牌，旧账号请求的 401 不能把新账号踢下线。
    /// 下载开通记录和待付订单留给原邮箱，重新登录同邮箱可恢复。
    private func sessionRevoked(generation: Int, token capturedToken: String) {
        guard generation == accountGeneration, token == capturedToken, loggedIn else { return }
        message = "登录已失效，请重新登录"
        logout(keepMessage: true)
    }

    private func call(_ action: String, _ body: [String: String] = [:], base: String? = nil,
                      authenticated: Bool = false) async throws -> [String: Any] {
        let generation = accountGeneration
        let capturedToken = token
        var request = URLRequest(url: URL(string: base ?? self.base)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Tingyu-Access")
        // 只有带登录令牌的请求才发 Authorization：发码/验码带旧令牌
        // 可能被服务器当撤销拒绝，反而挡住重新登录。
        if authenticated, !capturedToken.isEmpty {
            request.setValue("Bearer " + capturedToken, forHTTPHeaderField: "Authorization")
        }
        var payload = body; payload["action"] = action
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let result = json["data"] as? [String: Any] else {
            if authenticated, status == 401 || status == 403 {
                sessionRevoked(generation: generation, token: capturedToken)
            }
            throw NSError(domain: "Tingyu", code: status == 0 ? 1 : status,
                          userInfo: [NSLocalizedDescriptionKey: json["error"] as? String ?? "网络不可用"])
        }
        return result
    }

    func sendCode() async -> Bool {
        authFlowGeneration += 1
        let flow = authFlowGeneration
        let requestedEmail = Self.normalizedEmail(email)
        email = requestedEmail
        message = "发送中…"
        do {
            if let tier = try? await call("tier", ["email": requestedEmail], base: paid),
               let value = tier["tier"] as? String {
                guard flow == authFlowGeneration,
                      Self.normalizedEmail(email) == requestedEmail else { return false }
                channel = value; UserDefaults.standard.set(value, forKey: "tingyu.channel")
            }
            let result = try await call("request", ["email": requestedEmail])
            // 发码期间邮箱被改掉或又发了一次：这次的 challenge 作废，
            // 不能拿旧邮箱的验证码去验新邮箱。
            guard flow == authFlowGeneration,
                  Self.normalizedEmail(email) == requestedEmail else { return false }
            guard let id = result["challenge"] as? String, !id.isEmpty else {
                message = "发送失败，请重试"
                return false
            }
            challenge = id
            UserDefaults.standard.set(requestedEmail, forKey: "tingyu.email")
            message = "验证码已发送到邮箱"
            return true
        } catch {
            guard flow == authFlowGeneration,
                  Self.normalizedEmail(email) == requestedEmail else { return false }
            message = error.localizedDescription
            return false
        }
    }

    func verify(code: String) async {
        let flow = authFlowGeneration
        let requestedEmail = Self.normalizedEmail(email)
        let capturedChallenge = challenge
        do {
            let result = try await call("verify", ["challenge": capturedChallenge, "code": code])
            guard flow == authFlowGeneration,
                  Self.normalizedEmail(email) == requestedEmail,
                  challenge == capturedChallenge else {
                message = "邮箱已变更，请重新发送验证码"
                return
            }
            // 新会话开始：旧账号在途请求全部作废，再写入新令牌。
            accountGeneration += 1
            token = result["token"] as? String ?? ""
            expiresAt = result["expiresAt"] as? Double ?? 0
            SecureStore.set(token, forKey: "tingyu.token")
            UserDefaults.standard.set(expiresAt, forKey: "tingyu.expiresAt")
            loggedIn = !token.isEmpty && expiresAt > Date().timeIntervalSince1970 * 1000
            email = requestedEmail
            UserDefaults.standard.set(email, forKey: "tingyu.email")
            // 待付订单是别人的邮箱下的，换账号后清掉，别把开通领到这台机上。
            if !payOrderEmail.isEmpty,
               Self.normalizedEmail(payOrderEmail) != email { clearPayOrder() }
            downloadToken = ""
            downloadExpiresAt = nil
            downloadActive = false
            loadDownloadForCurrentEmail()
            // 服务器有开通记录就自动恢复，不用再输开通码。
            Task { await restoreDownload() }
            message = loggedIn ? "登录成功" : "登录失败"
        } catch {
            guard flow == authFlowGeneration,
                  Self.normalizedEmail(email) == requestedEmail else { return }
            message = error.localizedDescription
        }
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

    func logout(keepMessage: Bool = false) {
        // 先加代际，在途请求回来时对不上就不会再改状态。
        accountGeneration += 1
        authFlowGeneration += 1
        challenge = ""
        if !keepMessage { message = "" }
        token = ""; expiresAt = 0; loggedIn = false
        // 开通记录留给原账号，下次同邮箱登录恢复；退出/换账号期间不显示不能用。
        downloadActive = false
        downloadToken = ""
        downloadExpiresAt = nil
        SecureStore.remove("tingyu.token")
        UserDefaults.standard.removeObject(forKey: "tingyu.expiresAt")
    }

    func audioURL(for track: Track) async throws -> URL {
        guard loggedIn else { throw NSError(domain: "Tingyu", code: 2, userInfo: [NSLocalizedDescriptionKey: "请先邮箱授权"]) }
        let generation = accountGeneration
        let requestedEmail = email
        let result = try await call("source", ["id": track.id], authenticated: true)
        guard isCurrentAccount(generation, email: requestedEmail) else {
            throw accountSwitchedError()
        }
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
        let generation = accountGeneration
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
        // 开通期间换了账号：令牌是旧邮箱的，不写进新账号状态；
        // 旧邮箱重新登录时 restoreDownload 会从服务器恢复。
        guard isCurrentAccount(generation, email: boundEmail) else {
            throw accountSwitchedError()
        }
        downloadToken = newToken
        downloadEmail = Self.normalizedEmail(json["email"] as? String ?? boundEmail)
        downloadExpiresAt = json["expiresAt"] as? Double
        recomputeDownloadActive()
        saveDownloadToken()
    }

    /// 登录恢复开通：凭登录令牌让服务器核对邮箱，有开通记录就发下载令牌。
    /// 网络失败保留本地状态；服务器明确说没开通才清本地令牌。
    /// 代际/令牌对不上（已换账号或期间已开通）直接作废，不误删新状态。
    func restoreDownload() async {
        guard loggedIn, !token.isEmpty else { return }
        let generation = accountGeneration
        let requestedEmail = email
        let capturedToken = token
        let capturedDownloadToken = downloadToken
        var request = URLRequest(url: URL(string: downloadBase + "/restore")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + capturedToken, forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            sessionRevoked(generation: generation, token: capturedToken)
            return
        }
        guard status == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        guard isCurrentAccount(generation, email: requestedEmail),
              token == capturedToken,
              downloadToken == capturedDownloadToken else { return }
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
    /// 旧账号的状态请求晚返回不能清新账号的令牌。
    func refreshDownloadStatus() async {
        loadDownloadForCurrentEmail()
        guard downloadBoundToLogin, !downloadToken.isEmpty else {
            downloadActive = false
            await restoreDownload()
            return
        }
        let generation = accountGeneration
        let requestedEmail = email
        let capturedDownloadToken = downloadToken
        var request = URLRequest(url: URL(string: downloadBase + "/status")!)
        request.timeoutInterval = 10
        request.setValue("Bearer " + capturedDownloadToken, forHTTPHeaderField: "Authorization")
        let result = try? await URLSession.shared.data(for: request)
        guard isCurrentAccount(generation, email: requestedEmail),
              downloadToken == capturedDownloadToken else { return }
        guard let (data, response) = result else {
            recomputeDownloadActive()
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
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
        let generation = accountGeneration
        let capturedToken = token
        var request = URLRequest(url: URL(string: downloadBase + "/pay/create")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 下单必须登录：带登录令牌，订单邮箱以服务器核对的登录邮箱为准
        request.setValue("Bearer " + capturedToken, forHTTPHeaderField: "Authorization")
        var payload: [String: Any] = ["email": boundEmail]
        if let days { payload["days"] = days }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            sessionRevoked(generation: generation, token: capturedToken)
        }
        guard status == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let orderId = json["orderId"] as? String,
              let claim = json["claim"] as? String,
              let payURL = URL(string: json["payUrl"] as? String ?? ""),
              payURL.scheme == "https" else {
            throw downloadError(data, "支付下单失败，稍后再试")
        }
        // 下单期间换了账号：旧订单的 claim 不写进新账号，免得覆盖新订单。
        guard isCurrentAccount(generation, email: boundEmail) else {
            throw accountSwitchedError()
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
        let generation = accountGeneration
        let capturedToken = token
        var request = URLRequest(url: URL(string: downloadBase + "/paywatch/create")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 下单必须登录：带登录令牌，订单邮箱以服务器核对的登录邮箱为准
        request.setValue("Bearer " + capturedToken, forHTTPHeaderField: "Authorization")
        var payload: [String: Any] = ["email": boundEmail]
        if let days { payload["days"] = days }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            sessionRevoked(generation: generation, token: capturedToken)
        }
        guard status == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let orderId = json["orderId"] as? String,
              let claim = json["claim"] as? String,
              let amountCents = json["amountCents"] as? Int else {
            throw downloadError(data, "下单失败，稍后再试")
        }
        guard isCurrentAccount(generation, email: boundEmail) else {
            throw accountSwitchedError()
        }
        payOrderId = orderId; payClaim = claim; payOrderEmail = boundEmail
        UserDefaults.standard.set(orderId, forKey: "tingyu.payOrderId")
        SecureStore.set(claim, forKey: "tingyu.payClaim")
        UserDefaults.standard.set(boundEmail, forKey: "tingyu.payOrderEmail")
        return amountCents
    }

    /// 轮询订单：回调开通后拿到下载令牌。返回 true 表示已开通。
    /// 出发时记下订单号和 claim，回来时订单已换（换账号下了新单）
    /// 就直接作废，绝不清新订单的 claim。
    @discardableResult
    func pollPayStatus() async -> Bool {
        guard loggedIn, !payOrderId.isEmpty, !payClaim.isEmpty else { return false }
        let generation = accountGeneration
        let requestedEmail = email
        let capturedOrderId = payOrderId
        let capturedClaim = payClaim
        let capturedOrderEmail = payOrderEmail
        if !capturedOrderEmail.isEmpty,
           Self.normalizedEmail(capturedOrderEmail) != Self.normalizedEmail(email) {
            clearPayOrder(); return false
        }
        var request = URLRequest(url: URL(string: downloadBase + "/pay/status")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["orderId": capturedOrderId, "claim": capturedClaim])
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["paid"] as? Bool == true,
              let newToken = json["token"] as? String else { return false }
        guard isCurrentAccount(generation, email: requestedEmail),
              payOrderId == capturedOrderId, payClaim == capturedClaim else { return false }
        let serverEmail = Self.normalizedEmail(json["email"] as? String ?? capturedOrderEmail)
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
        let generation = accountGeneration
        let requestedEmail = email
        let capturedDownloadToken = downloadToken
        // 歌词跟歌曲一起下：并行拉下来存本地，下载完离线播放也有歌词。
        // 歌词拉不到不挡下载（ensure 失败只返回 nil）。
        let lyricsTask = Task { await LyricsStore.ensure(track) }
        let encodedID = track.id.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics) ?? track.id
        var request = URLRequest(url: URL(string: downloadBase + "/file?id=" + encodedID)!)
        request.setValue("Bearer " + capturedDownloadToken, forHTTPHeaderField: "Authorization")
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let data = (try? Data(contentsOf: tempURL)) ?? Data()
            // 只有令牌真失效才清开通；网络/服务器临时错误保留开通状态。
            // 且只清出发时那个账号、那枚令牌，换账号后不误伤新账号。
            if (status == 401 || status == 403),
               isCurrentAccount(generation, email: requestedEmail),
               downloadToken == capturedDownloadToken {
                clearDownloadToken()
                Task { await restoreDownload() }
            }
            throw downloadError(data, "下载失败，下载可能已过期或停用")
        }
        let decodedFile = track.file.removingPercentEncoding ?? track.file
        let rawExt = (decodedFile as NSString).pathExtension
        let ext = rawExt.allSatisfy { $0.isLetter || $0.isNumber } ? rawExt : ""
        let folder = LocalLibrary.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // 文件名带专辑、序号和歌曲 id 哈希：同名同专辑也不覆盖别人的文件。
        // 万一这个名字已登记给别的歌（哈希撞了或手动改名），后面加序号避开。
        var fileName = LocalLibrary.downloadFileName(for: track, ext: ext)
        let baseStem = ext.isEmpty ? fileName : String(fileName.dropLast(ext.count + 1))
        var suffix = 2
        while let owner = LocalLibrary.ownerID(ofFileName: fileName), owner != track.id {
            fileName = ext.isEmpty ? "\(baseStem)-\(suffix)" : "\(baseStem)-\(suffix).\(ext)"
            suffix += 1
        }
        let destination = folder.appendingPathComponent(fileName)
        // 落点必须在下载目录内，防异常标题把删除/移动指向目录外。
        guard destination.deletingLastPathComponent().path == folder.path else {
            throw NSError(domain: "Tingyu", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "下载文件名不合法"])
        }
        // 这首歌以前的确定归属文件（旧名字）记下来，新文件落好后删掉旧的，
        // 本地列表不留两份；归属不明的旧同名文件不动。
        let previousOwned = LocalLibrary.ownedLocalURL(for: track)
        if FileManager.default.fileExists(atPath: destination.path) {
            do {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempURL)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: tempURL, to: destination)
            }
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        }
        // 登记进本地歌曲清单，之后在「本地歌曲」里离线播放。
        LocalLibrary.shared.record(track: track, fileURL: destination)
        if let previousOwned, previousOwned.path != destination.path {
            try? FileManager.default.removeItem(at: previousOwned)
            LocalLibrary.shared.refresh()
        }
        // 等歌词也存好再报下载完成，免得刚下完立刻断网还是没歌词。
        _ = await lyricsTask.value
        return destination
    }
}
