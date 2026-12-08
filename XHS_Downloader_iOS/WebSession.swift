import Foundation
import WebKit
import Security
import Network
import Combine

/// Manual cookies are an advanced escape hatch for a self-signed build whose
/// web session cannot be established. They are stored per host in the Keychain,
/// never in preferences, and are cleared when the account is signed out.
enum SessionVault {
    static let hosts = ["www.xiaohongshu.com", "www.rednote.com"]
    private static let serviceName = (Bundle.main.bundleIdentifier ?? "io.github.miohalationm.xhsdownloader") + ".cookies"
    private static func query(_ host: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
         kSecAttrAccount as String: host]
    }
    static func cookie(_ host: String) -> String {
        var q = query(host)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func hasCookie(_ host: String) -> Bool {
        !cookie(host).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A pasted cookie header can contain several `name=value` pairs. Invalid
    /// pairs are dropped instead of failing the whole entry, and the value is
    /// rejected outright when nothing usable remains.
    static func sanitize(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: #"(?i)\bcookie\s*:"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: ";")
            .replacingOccurrences(of: "\n", with: ";")
        let pairs = stripped
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { pair in
                guard !pair.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      let equals = pair.firstIndex(of: "=") else { return false }
                let name = pair[..<equals].trimmingCharacters(in: .whitespaces)
                return !name.isEmpty && !name.contains(where: \.isWhitespace)
                    && equals < pair.index(before: pair.endIndex)
            }
        return pairs.joined(separator: "; ")
    }

    static func set(_ value: String, host: String) throws {
        let q = query(host)
        let data = Data(value.utf8)
        if value.isEmpty {
            let status = SecItemDelete(q as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            return
        }
        let result = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if result == errSecItemNotFound {
            var insert = q
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(insert as CFDictionary, nil)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        } else if result != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
    }
}

enum ProxyConfigurationError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case let .invalid(message): return message
        }
    }
}

enum NetworkPolicy {
    static func proxy(_ value: String) throws -> ProxyConfiguration? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let c = URLComponents(string: trimmed), let host = c.host, !host.isEmpty,
              let port = c.port, (1...65535).contains(port),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty, let scheme = c.scheme?.lowercased(), ["http", "socks5"].contains(scheme) else {
            throw ProxyConfigurationError.invalid(L10n.text("network.proxy.invalid"))
        }
        let endpoint = NWEndpoint.hostPort(host: .init(host), port: .init(rawValue: UInt16(port))!)
        return scheme == "socks5" ? ProxyConfiguration(socksv5Proxy: endpoint) :
            ProxyConfiguration(httpCONNECTProxy: endpoint)
    }
    static func configuration(_ policy: DownloadPolicy, media: Bool = false) throws -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = min(180, max(5, policy.timeout))
        config.timeoutIntervalForResource = media ? 24 * 3600 : 180
        config.waitsForConnectivity = true
        if !media || policy.proxyMedia, let proxy = try proxy(policy.proxy) { config.proxyConfigurations = [proxy] }
        return config
    }
}

struct SignedInAccount: Codable, Equatable {
    var name: String
    var uid: String?
    var redID: String?
    var avatar: URL?
    var verifiedAt: Date
}

@MainActor
final class WebSession: ObservableObject {
    static let shared = WebSession()
    @Published private(set) var account: SignedInAccount?
    let dataStore = WKWebsiteDataStore.default()
    private var hasSynchronized = false
    private var syncTask: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: "session.account") {
            account = try? JSONDecoder().decode(SignedInAccount.self, from: data)
        }
    }

    /// Ensures WebKit cookies have been copied to `HTTPCookieStorage.shared` at
    /// least once. Concurrent callers share the in-flight sync task so startup
    /// bursts do not duplicate cookie enumeration.
    func ensureSynchronized() async {
        if hasSynchronized { return }
        if let syncTask {
            await syncTask.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performSynchronize()
        }
        syncTask = task
        await task.value
        if syncTask == task { syncTask = nil }
    }

    func synchronize() async {
        if let syncTask {
            await syncTask.value
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performSynchronize()
        }
        syncTask = task
        await task.value
        if syncTask == task { syncTask = nil }
    }

    private func performSynchronize() async {
        let cookies = await dataStore.httpCookieStore.allCookies()
        let trustedCookies = cookies.filter { Self.trusted($0.domain) }
        struct CookieKey: Hashable { let domain: String; let path: String; let name: String }
        let liveKeys = Set(trustedCookies.map { CookieKey(domain: $0.domain.lowercased(), path: $0.path, name: $0.name) })
        for existing in HTTPCookieStorage.shared.cookies ?? [] where Self.trusted(existing.domain) {
            let key = CookieKey(domain: existing.domain.lowercased(), path: existing.path, name: existing.name)
            if !liveKeys.contains(key) {
                HTTPCookieStorage.shared.deleteCookie(existing)
            }
        }
        for cookie in trustedCookies {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
        hasSynchronized = true
    }
    nonisolated static func trusted(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return ["xiaohongshu.com", "rednote.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
    func captureAccount(from webView: WKWebView) async {
        // Cookie writes can finish before the SPA updates its account object.
        // Keep the download session current even when account extraction fails.
        await synchronize()
        guard let host = webView.url?.host, Self.trusted(host) else { return }
        let script = """
        (() => {
          const s=window.__INITIAL_STATE__; if(!s || !s.user) return null;
          const un=v=>v?._rawValue??v?.value??v;
          const loggedIn=un(s.user?.loggedIn);
          const u=un(s.user?.userInfo);
          if(loggedIn===false || u?.guest===true) return JSON.stringify({loggedOut:true});
          if(loggedIn!==true || !u) return null;
          const uid=u.userId||u.user_id||u.id;
          if(!uid) return null;
          return JSON.stringify({name:u.nickname||u.nickName||u.name||"",
            uid:String(uid),redID:u.redId||u.red_id,
            avatar:u.imageb||u.images||u.image||u.avatar});
        })()
        """
        guard let result = try? await webView.evaluateJavaScript(script) as? String,
              let data = result.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if dict["loggedOut"] as? Bool == true {
            if account != nil {
                account = nil
                UserDefaults.standard.removeObject(forKey: "session.account")
            }
            return
        }
        guard let name = dict["name"] as? String, !name.isEmpty else { return }
        let avatar = (dict["avatar"] as? String).flatMap { URL(string: $0.hasPrefix("//") ? "https:" + $0 : $0) }
        let uid = dict["uid"] as? String
        let redID = dict["redID"] as? String
        let unchanged = account?.name == name && account?.uid == uid
            && account?.redID == redID && account?.avatar == avatar
        if !unchanged {
            account = SignedInAccount(name: name, uid: uid, redID: redID, avatar: avatar, verifiedAt: Date())
            if let encoded = try? JSONEncoder().encode(account) {
                UserDefaults.standard.set(encoded, forKey: "session.account")
            }
        }
        if let avatar {
            Task { _ = await AuthorAvatarStore.shared.imageData(for: avatar) }
        }
    }
    func logout() async {
        await syncTask?.value
        let cookies = await dataStore.httpCookieStore.allCookies()
        for cookie in cookies where Self.trusted(cookie.domain) {
            await dataStore.httpCookieStore.deleteCookie(cookie)
        }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where Self.trusted(cookie.domain) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let records = await dataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        let own = records.filter { Self.trusted($0.displayName) }
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: own)
        for host in SessionVault.hosts { try? SessionVault.set("", host: host) }
        account = nil
        hasSynchronized = false
        UserDefaults.standard.removeObject(forKey: "session.account")
    }
}

/// Serialises page requests so a batch of links cannot hammer the site. One
/// pacer belongs to one downloader: unrelated tasks (and test fixtures) must not
/// queue behind each other's reservations. An interval of zero means "no
/// pacing", and must not reserve a slot either.
///
/// Waiters acquire turns in FIFO order and `lastAllowed` only advances once a
/// caller completes its wait uncancelled, so cancelled tasks never leak future
/// pacing slots.
actor RequestPacer {
    static let shared = RequestPacer()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var lastAllowed = Date.distantPast
    private var isActive = false
    private var waiters: [Waiter] = []

    func wait(interval: Double) async throws {
        try Task.checkCancellation()
        let clamped = max(0, min(30, interval))
        guard clamped > 0 else { return }

        try await acquireTurn()
        do {
            try Task.checkCancellation()
            let now = Date()
            let earliest = lastAllowed.addingTimeInterval(clamped)
            if earliest > now {
                try await Task.sleep(for: .seconds(earliest.timeIntervalSince(now)))
            }
            try Task.checkCancellation()
            lastAllowed = Date()
            releaseTurn()
        } catch {
            releaseTurn()
            throw error
        }
    }

    private func acquireTurn() async throws {
        if !isActive {
            try Task.checkCancellation()
            isActive = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.enqueueWaiter(id: id, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func enqueueWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if !isActive {
            isActive = true
            continuation.resume()
            return
        }
        waiters.append(Waiter(id: id, continuation: continuation))
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseTurn() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isActive = false
        }
    }
}
