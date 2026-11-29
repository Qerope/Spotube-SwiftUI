import Foundation
import Security

/// Google sign-in for Videos, the way SmartTube (and YouTube on TVs) does it: OAuth device flow with the YouTube TV
/// client. You enter a short code at google.com/device on any signed-in device; no password ever passes through Lyd.
/// The refresh token stays in the Keychain on this device.
@MainActor @Observable final class GoogleAuth {
    static let shared = GoogleAuth()

    enum State: Equatable { case signedOut, waiting(code: String, url: String), signedIn }
    private(set) var state: State = .signedOut
    private(set) var name: String?
    private(set) var photo: String?
    var error: String?

    // YouTube's own TV client (shipped in youtube.com/tv's JS; SmartTube and yt-dlp use the same values).
    private static let clientID = "861556708454-d6dlm3lh05idd8npek18k6be8ba3oc68.apps.googleusercontent.com"
    private static let clientSecret = "SboVhoG9s0rNafixCSGGKXAT"
    private static let scope = "http://gdata.youtube.com https://www.googleapis.com/auth/youtube"

    private var access: String?
    private var accessExpiry = Date.distantPast
    private var poll: Task<Void, Never>?

    private init() {
        if Keychain.get("google.refresh") != nil {
            state = .signedIn
            name = UserDefaults.standard.string(forKey: "google.name")
            photo = UserDefaults.standard.string(forKey: "google.photo")
        }
    }

    var signedIn: Bool { state == .signedIn }

    func signIn() {
        poll?.cancel(); error = nil
        poll = Task {
            do {
                let j = try await Self.form("https://oauth2.googleapis.com/device/code",
                                            ["client_id": Self.clientID, "client_secret": Self.clientSecret, "scope": Self.scope])
                guard let device = j["device_code"] as? String, let code = j["user_code"] as? String else { throw Failure("Google didn't give a code") }
                state = .waiting(code: code, url: j["verification_url"] as? String ?? "https://www.google.com/device")
                var interval = Double(j["interval"] as? Int ?? 5)
                let deadline = Date().addingTimeInterval(Double(j["expires_in"] as? Int ?? 1800))
                while !Task.isCancelled, Date() < deadline {
                    try await Task.sleep(for: .seconds(interval))
                    let t = try await Self.form("https://oauth2.googleapis.com/token",
                                                ["client_id": Self.clientID, "client_secret": Self.clientSecret, "code": device,
                                                 "grant_type": "http://oauth.net/grant_type/device/1.0"])
                    switch t["error"] as? String {
                    case "authorization_pending": continue
                    case "slow_down": interval += 5; continue
                    case .some(let e): throw Failure(e == "access_denied" ? "Sign-in was cancelled" : "Google sign-in failed (\(e))")
                    case nil: break
                    }
                    guard let refresh = t["refresh_token"] as? String else { throw Failure("Google sign-in failed") }
                    Keychain.set("google.refresh", refresh)
                    take(t)
                    state = .signedIn
                    await loadAccount()
                    return
                }
                if !Task.isCancelled { throw Failure("The code expired. Try again.") }
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription; state = .signedOut }
        }
    }

    func cancel() { poll?.cancel(); if case .waiting = state { state = .signedOut } }

    func signOut() {
        poll?.cancel()
        if let r = Keychain.get("google.refresh") {
            Task { _ = try? await Self.form("https://oauth2.googleapis.com/revoke", ["token": r]) }
        }
        Keychain.set("google.refresh", nil)
        access = nil; name = nil; photo = nil; state = .signedOut
        UserDefaults.standard.removeObject(forKey: "google.name"); UserDefaults.standard.removeObject(forKey: "google.photo")
    }

    /// A fresh access token, or nil when signed out (or Google revoked the session).
    func token() async -> String? {
        guard let refresh = Keychain.get("google.refresh") else { return nil }
        if let access, accessExpiry > Date().addingTimeInterval(60) { return access }
        guard let t = try? await Self.form("https://oauth2.googleapis.com/token",
                                           ["client_id": Self.clientID, "client_secret": Self.clientSecret,
                                            "refresh_token": refresh, "grant_type": "refresh_token"]) else { return nil }
        if t["error"] as? String == "invalid_grant" { signOut(); error = "Google signed you out. Sign in again."; return nil }
        take(t)
        return access
    }

    private func take(_ t: [String: Any]) {
        access = t["access_token"] as? String
        accessExpiry = Date().addingTimeInterval(Double(t["expires_in"] as? Int ?? 3600))
    }

    private func loadAccount() async {
        guard let tok = await token(), let a = try? await YouTube.account(token: tok) else { return }
        name = a.name; photo = a.photo
        UserDefaults.standard.set(a.name, forKey: "google.name"); UserDefaults.standard.set(a.photo, forKey: "google.photo")
    }

    struct Failure: LocalizedError { var errorDescription: String?; init(_ s: String) { errorDescription = s } }

    private static func form(_ url: String, _ fields: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents(); c.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        r.httpBody = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (d, _) = try await URLSession.shared.data(for: r)
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }
}

/// Generic-password Keychain items for Lyd (this device only).
enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.qerope.Lyd", kSecAttrAccount as String: key]
    }
    static func get(_ key: String) -> String? {
        var q = query(key); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ key: String, _ value: String?) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value else { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
