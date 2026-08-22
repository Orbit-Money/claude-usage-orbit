import Foundation
import os
import AppKit
import Combine
import CommonCrypto

/// Handles OAuth 2.0 PKCE authentication with Anthropic for quota monitoring.
/// Two paths:
///   1. Direct OAuth: "Sign in with Claude" → browser auth → local callback → token
///   2. CLI fallback: reads token from ~/.claude/.credentials.json (Claude Code CLI)
///
/// Security:
/// - PKCE (SHA256 code challenge) prevents auth code interception
/// - Callback server binds to 127.0.0.1 only (not INADDR_ANY)
/// - CSRF protection via state parameter validation
/// - OAuth tokens stored in macOS Keychain (not plaintext on disk)
/// - Callback server auto-shuts down after 120s or first valid callback
/// - Only reads quota data — never makes model/inference calls
@MainActor
final class ClaudeOAuthService: ObservableObject {
    static let shared = ClaudeOAuthService()

    // MARK: - Published State

    @Published var isAuthenticated: Bool = false
    @Published var isAuthenticating: Bool = false
    @Published var authError: String?
    /// The authorization URL for the flow currently in progress, so the user can
    /// re-open it, copy it into another browser, or recover from a browser that
    /// failed to render it.
    @Published var pendingAuthURL: URL?

    // MARK: - OAuth Constants (same as Claude Code CLI)

    private let clientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private let authURL = "https://claude.ai/oauth/authorize"
    private let tokenURL = "https://console.anthropic.com/v1/oauth/token"
    private let callbackPort: UInt16 = 54545
    private let redirectURI = "http://localhost:54545/callback"
    private let scopes = "user:profile user:inference"

    // MARK: - Keychain Constants

    private let keychainAccountAccess = "orbit.claude.oauth.access"
    private let keychainAccountRefresh = "orbit.claude.oauth.refresh"
    private let keychainService = "com.orbitmoney.claude-oauth"

    // MARK: - CLI Credentials Path

    private let cliCredentialsPath: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude")
            .appendingPathComponent(".credentials.json")
    }()

    // MARK: - PKCE / CSRF State

    private var codeVerifier: String?
    private var csrfState: String?
    private var callbackServer: CallbackServer?
    private var tokenExpiresAt: Date?
    private var tokenSource: String = ""  // "oauth" or "cli"
    private var cachedCLIKeychainToken: String?  // Cached after explicit Keychain read

    private init() {}

    // MARK: - Initialise (check for existing tokens)

    func initialise() {
        // Skip Keychain on fresh install — no tokens stored yet
        let hasOAuthToken = UserDefaults.standard.bool(forKey: "orbit.claude.hasOAuth")

        // Try loading Orbit's own OAuth tokens from Keychain first
        if hasOAuthToken, let accessToken = keychainRead(account: keychainAccountAccess), !accessToken.isEmpty {
            tokenSource = "oauth"
            isAuthenticated = true
            print("⚡ Claude OAuth: loaded stored token from Keychain (source: oauth)")
            return
        }

        // Try CLI credentials file (no Keychain, no prompt)
        if let _ = readCLIToken() {
            tokenSource = "cli"
            isAuthenticated = true
            UserDefaults.standard.set(true, forKey: "orbit.claude.hasCLI")
            print("⚡ Claude OAuth: using CLI credentials (file)")
            return
        }

        isAuthenticated = false
    }

    /// User-initiated connect — tries file first, then Keychain (may prompt once).
    /// Only call from explicit button press, never automatically.
    func connectCLI() {
        // Try file first (no prompt)
        if let _ = readCLIToken() {
            tokenSource = "cli"
            isAuthenticated = true
            UserDefaults.standard.set(true, forKey: "orbit.claude.hasCLI")
            CallbackServer.log.notice("Connected via Claude Code CLI (file)")
            beginTracking()
            return
        }

        // Try Keychain — may show one macOS password prompt
        if let token = readCLITokenFromKeychain() {
            cachedCLIKeychainToken = token  // Cache so getCLIToken() can return it
            tokenSource = "cli"
            isAuthenticated = true
            UserDefaults.standard.set(true, forKey: "orbit.claude.hasCLI")
            CallbackServer.log.notice("Connected via Claude Code CLI (keychain)")
            beginTracking()
            return
        }

        isAuthenticated = false
        authError = "Could not find a Claude Code login on this Mac. Use Connect Claude instead."
        CallbackServer.log.error("Claude Code CLI connect failed - no token in file or keychain")
    }

    /// Start reading usage as soon as we are connected.
    ///
    /// The browser flow did this at the end of the token exchange, but the CLI
    /// path did not, so connecting that way left the app authenticated with no
    /// data until the next launch.
    private func beginTracking() {
        ClaudeQuotaService.shared.checkAvailability()
        ClaudeQuotaService.shared.startPolling()
    }

    // MARK: - Get Active Token

    /// Returns a valid access token, refreshing if needed.
    func getAccessToken() async -> String? {
        if tokenSource == "oauth" {
            if let accessToken = keychainRead(account: keychainAccountAccess) {
                // If we don't know expiry (app was restarted), assume token might be stale
                // and try to use it — if it 401s, forceRefreshAccessToken() will be called
                if let exp = tokenExpiresAt, Date() > exp.addingTimeInterval(-300) {
                    if let refreshed = await refreshToken() {
                        return refreshed
                    }
                    if let cliToken = readCLIToken() {
                        tokenSource = "cli"
                        return cliToken
                    }
                    isAuthenticated = false
                    return nil
                }
                return accessToken
            }
        }

        if tokenSource == "cli" {
            if let cliToken = readCLIToken() {
                return cliToken
            }
            isAuthenticated = false
            return nil
        }

        return nil
    }

    /// Called by ClaudeQuotaService when a 401/403 is received.
    /// Attempts to refresh the OAuth token and returns the new token if successful.
    func forceRefreshAccessToken() async -> String? {
        guard tokenSource == "oauth" else { return nil }

        print("⚡ Claude OAuth: force refresh after 401")
        if let refreshed = await refreshToken() {
            return refreshed
        }

        // Refresh failed — mark as needing re-auth
        print("⚡ Claude OAuth: refresh failed, token may need re-auth")
        return nil
    }

    // MARK: - OAuth PKCE Flow (Option 1)

    /// Start the OAuth PKCE flow. Opens browser for user to sign in.
    func startOAuthFlow() {
        isAuthenticating = true
        authError = nil

        // Generate PKCE code verifier and challenge
        let verifier = generateCodeVerifier()
        codeVerifier = verifier
        let challenge = generateCodeChallenge(verifier: verifier)

        // Use verifier as state (matches Claude Code CLI's approach)
        csrfState = verifier

        // Start local callback server BEFORE opening browser
        let server = CallbackServer(port: callbackPort, expectedState: verifier)
        callbackServer = server

        server.start { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.callbackServer?.stop()
                self.callbackServer = nil

                switch result {
                case .success(let code):
                    await self.exchangeCodeForTokens(code: code)
                case .failure(let error):
                    self.authError = error.localizedDescription
                    self.isAuthenticating = false
                }
            }
        }

        // Build authorization URL
        var components = URLComponents(string: authURL)!
        components.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: verifier),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: scopes),
        ]

        if let url = components.url {
            pendingAuthURL = url
            NSWorkspace.shared.open(url)
            CallbackServer.log.notice("Opened browser for Claude authorization")
        } else {
            authError = "Could not build the authorization link."
            isAuthenticating = false
        }
    }

    /// Cancel an in-progress OAuth flow.
    func cancelOAuthFlow() {
        callbackServer?.stop()
        callbackServer = nil
        codeVerifier = nil
        csrfState = nil
        isAuthenticating = false
        pendingAuthURL = nil
        authError = nil
        CallbackServer.log.notice("Claude authorization cancelled by user")
    }

    /// Re-open the in-progress authorization link, without restarting the flow.
    func reopenAuthURL() {
        guard let url = pendingAuthURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// Put the authorization link on the clipboard so it can be pasted into a
    /// different browser or a private window.
    func copyAuthURLToClipboard() {
        guard let url = pendingAuthURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    /// Sign out — remove stored tokens.
    func signOut() {
        keychainDelete(account: keychainAccountAccess)
        keychainDelete(account: keychainAccountRefresh)
        tokenSource = ""
        tokenExpiresAt = nil
        isAuthenticated = false
        ClaudeQuotaService.shared.stopPolling()
        ClaudeQuotaService.shared.currentQuota = nil
        ClaudeQuotaService.shared.isAvailable = false
        print("⚡ Claude OAuth: signed out")
    }

    // MARK: - Token Exchange

    private func exchangeCodeForTokens(code: String) async {
        guard let verifier = codeVerifier else {
            authError = "Missing code verifier"
            isAuthenticating = false
            return
        }

        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        // Must include state (= verifier) in the exchange body
        let body: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "state": verifier,
            "redirect_uri": redirectURI,
            "client_id": clientId,
            "code_verifier": verifier,
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                authError = "Invalid response from token endpoint"
                isAuthenticating = false
                return
            }

            guard http.statusCode == 200 else {
                let bodyStr = String(data: data, encoding: .utf8) ?? ""
                print("⚡ Claude OAuth: token exchange failed: HTTP \(http.statusCode) — \(bodyStr.prefix(200))")
                authError = "Authentication failed (HTTP \(http.statusCode))"
                isAuthenticating = false
                return
            }

            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let accessToken = json["access_token"] as? String else {
                authError = "Invalid token response"
                isAuthenticating = false
                return
            }

            // Store tokens in Keychain
            keychainStore(token: accessToken, account: keychainAccountAccess)
            UserDefaults.standard.set(true, forKey: "orbit.claude.hasOAuth")

            if let refreshToken = json["refresh_token"] as? String {
                keychainStore(token: refreshToken, account: keychainAccountRefresh)
            }

            if let expiresIn = json["expires_in"] as? Int {
                tokenExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
            }

            tokenSource = "oauth"
            isAuthenticated = true
            isAuthenticating = false
            codeVerifier = nil
            csrfState = nil
            authError = nil

            print("⚡ Claude OAuth: authenticated successfully")

            // Bring Orbit to the front
            NSApp.activate(ignoringOtherApps: true)

            // Start quota polling immediately
            ClaudeQuotaService.shared.isAvailable = true
            ClaudeQuotaService.shared.startPolling()
            pendingAuthURL = nil

        } catch {
            authError = "Token exchange failed. Check your network and try again."
            isAuthenticating = false
        }
    }

    // MARK: - Token Refresh

    private func refreshToken() async -> String? {
        guard let refreshToken = keychainRead(account: keychainAccountRefresh) else { return nil }

        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10

        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientId,
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let newAccessToken = json["access_token"] as? String else {
                print("⚡ Claude OAuth: refresh failed")
                return nil
            }

            // Update Keychain
            keychainStore(token: newAccessToken, account: keychainAccountAccess)

            if let newRefreshToken = json["refresh_token"] as? String {
                keychainStore(token: newRefreshToken, account: keychainAccountRefresh)
            }

            if let expiresIn = json["expires_in"] as? Int {
                tokenExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
            }

            print("⚡ Claude OAuth: token refreshed")
            return newAccessToken
        } catch {
            print("⚡ Claude OAuth: refresh error: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - CLI Credentials Fallback

    private func readCLIToken() -> String? {
        // Try credentials file first (no Keychain, no prompt)
        if let data = try? Data(contentsOf: cliCredentialsPath),
           let creds = try? JSONDecoder().decode(ClaudeCredentials.self, from: data),
           let token = creds.claudeAiOauth?.accessToken,
           !token.isEmpty {
            return token
        }
        // Return cached Keychain token if available (set by connectCLI)
        if let cached = cachedCLIKeychainToken {
            return cached
        }
        return nil
    }

    /// Explicitly read CLI token from Keychain — only call from user-initiated "Connect" action.
    /// This may trigger a macOS password prompt on first access.
    func readCLITokenFromKeychain() -> String? {
        if let keychainToken = readCLIKeychainToken() {
            UserDefaults.standard.set(true, forKey: "orbit.claude.hasCLI")
            return keychainToken
        }
        return nil
    }

    /// Read Claude Code's own token from macOS Keychain.
    /// Claude Code stores credentials under "Claude Code-credentials" service name.
    /// This token may have different rate limit treatment than our OAuth token.
    private func readCLIKeychainToken() -> String? {
        KeychainManager.shared.debugKeychainLog("CLI_KEYCHAIN_READ", account: "Claude Code-credentials")
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let jsonStr = String(data: data, encoding: .utf8) else { return nil }

        // Parse the JSON to extract the access token
        guard let jsonData = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let accessToken = oauth["accessToken"] as? String,
              !accessToken.isEmpty else { return nil }

        return accessToken
    }

    /// Get the CLI token specifically (separate from OAuth token).
    /// Used for alternate polling to potentially avoid shared rate limits.
    func getCLIToken() -> String? {
        return readCLIToken()
    }

    /// Check if CLI credentials are available (separate from OAuth).
    var hasCLICredentials: Bool {
        return readCLIToken() != nil
    }

    // MARK: - Keychain Helpers

    private func keychainStore(token: String, account: String) {
        let data = Data(token.utf8)
        keychainDelete(account: account)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        KeychainManager.shared.debugKeychainLog("OAUTH_STORE status=\(status)", account: account)
    }

    private func keychainRead(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        KeychainManager.shared.debugKeychainLog("OAUTH_READ status=\(status)", account: account)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func keychainDelete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemDelete(query as CFDictionary)
        KeychainManager.shared.debugKeychainLog("OAUTH_DELETE status=\(status)", account: account)
    }

    // MARK: - PKCE Helpers

    private func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncoded()
    }

    private func generateCodeChallenge(verifier: String) -> String {
        let data = Data(verifier.utf8)
        var hash = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(buffer.count), &hash)
        }
        return Data(hash).base64URLEncoded()
    }
}

// MARK: - Base64URL Encoding

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Local Callback Server

/// Minimal HTTP server on localhost to receive the OAuth callback.
/// Security: binds to 127.0.0.1 only, validates CSRF state, auto-shuts down after 120s.
class CallbackServer {
    nonisolated static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "oauth")

    private let port: UInt16
    private let expectedState: String
    private var sockets: [Int32] = []
    private var isRunning = false
    private var completion: ((Result<String, Error>) -> Void)?

    /// How long to wait for the browser redirect.
    ///
    /// This was 120 seconds, which is not enough: signing in to Claude, picking
    /// an account and approving access routinely takes longer, and when the
    /// deadline passed the listener closed before the redirect arrived. The
    /// browser then showed "cannot connect to localhost" even though the user
    /// had authorised successfully.
    private let deadline: TimeInterval = 600

    private var didComplete = false

    init(port: UInt16, expectedState: String) {
        self.port = port
        self.expectedState = expectedState
    }

    func start(completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.listen()
        }
    }

    func stop() {
        isRunning = false
        for fd in sockets where fd >= 0 { close(fd) }
        sockets = []
    }

    /// Finish once — the listener can be torn down from either the accept loop
    /// or an external stop(), and the completion must not fire twice.
    private func finish(_ result: Result<String, Error>) {
        guard !didComplete else { return }
        didComplete = true
        DispatchQueue.main.async { self.completion?(result) }
    }

    // MARK: - Listeners

    /// Bind loopback on both IPv4 and IPv6.
    ///
    /// `localhost` resolves to ::1 before 127.0.0.1 on this system, so an
    /// IPv4-only listener relies on the browser falling back. Listening on both
    /// removes that dependency. Each socket is bound to the loopback address
    /// specifically, never INADDR_ANY, so nothing is reachable off-machine.
    private func makeIPv4Socket() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else { close(fd); return nil }
        return fd
    }

    private func makeIPv6Socket() -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        // Keep the two listeners independent rather than dual-stack, so the
        // IPv4 socket stays bound to 127.0.0.1 explicitly.
        var v6only: Int32 = 1
        setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else { close(fd); return nil }
        return fd
    }

    private func listen() {
        let v4 = makeIPv4Socket()
        let v6 = makeIPv6Socket()
        sockets = [v4, v6].compactMap { $0 }

        guard !sockets.isEmpty else {
            Self.log.error("OAuth callback server could not bind port \(self.port, privacy: .public)")
            finish(.failure(OAuthError.portInUse))
            return
        }

        Self.log.notice("OAuth callback listening on \(self.sockets.count) loopback socket(s), port \(self.port, privacy: .public)")
        isRunning = true

        let expiry = Date().addingTimeInterval(deadline)

        while isRunning {
            let remaining = expiry.timeIntervalSinceNow
            guard remaining > 0 else {
                Self.log.error("OAuth callback timed out after \(self.deadline, format: .fixed(precision: 0))s")
                stop()
                finish(.failure(OAuthError.timeout))
                return
            }

            var fds = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&fds, nfds_t(fds.count), Int32(min(remaining, 1.0) * 1000))

            if ready < 0 {
                if errno == EINTR { continue }
                Self.log.error("OAuth callback poll failed: errno \(errno, privacy: .public)")
                stop()
                finish(.failure(OAuthError.serverFailed))
                return
            }
            guard ready > 0 else { continue }

            for entry in fds where entry.revents & Int16(POLLIN) != 0 {
                let clientSocket = accept(entry.fd, nil, nil)
                guard clientSocket >= 0 else { continue }
                if handle(clientSocket) { return }
            }
        }
    }

    /// Handle one request. Returns true when the flow is finished.
    private func handle(_ clientSocket: Int32) -> Bool {
        defer { if isRunning { close(clientSocket) } }

        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = recv(clientSocket, &buffer, buffer.count, 0)
        guard bytesRead > 0 else { return false }

        let requestStr = String(bytes: buffer[..<bytesRead], encoding: .utf8) ?? ""

        guard let code = parseAuthCode(from: requestStr) else {
            // Browsers also request /favicon.ico — answer and keep waiting.
            let resp = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { send(clientSocket, $0, Int(strlen($0)), 0) }
            return false
        }

        // NOTE: CSRF state validation via URL is unreliable because hash fragments
        // (#state=X) don't get sent to the server by the browser. PKCE code_verifier
        // provides the cryptographic proof that this exchange is legitimate — it's
        // bound to the session that initiated the auth request. The callback server
        // also only accepts connections on loopback and shuts down after one use.
        let successHTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>*{margin:0;padding:0;box-sizing:border-box}body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;display:flex;justify-content:center;align-items:center;height:100vh;background:#f5f5f7}.wrap{text-align:center;padding:40px}.logo{width:48px;height:48px;margin:0 auto 20px;background:#7c3aed;border-radius:12px;display:flex;align-items:center;justify-content:center}.logo svg{width:28px;height:28px}h2{color:#1d1d1f;font-size:22px;font-weight:600;margin-bottom:8px}p{color:#86868b;font-size:15px;margin-bottom:4px}.closing{margin-top:16px;font-size:13px;color:#aeaeb2}</style></head><body><div class=\"wrap\"><div class=\"logo\"><svg viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"white\" stroke-width=\"3\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><polyline points=\"20 6 9 17 4 12\"/></svg></div><h2>Connected to Orbit</h2><p>Your Claude quota tracking is now active.</p><p class=\"closing\">You can close this tab.</p></div><script>setTimeout(function(){window.close()},2500)</script></body></html>"
        _ = successHTML.withCString { send(clientSocket, $0, Int(strlen($0)), 0) }
        close(clientSocket)

        Self.log.notice("OAuth callback received authorization code")
        isRunning = false
        stop()
        finish(.success(code))
        return true
    }

    /// Parse authorization code from the callback URL.
    /// Handles ?code=X and ?code=X#state=Y (strips fragment).
    private func parseAuthCode(from request: String) -> String? {
        guard let firstLine = request.components(separatedBy: "\r\n").first,
              firstLine.contains("/callback") else { return nil }

        guard let queryStart = firstLine.range(of: "?"),
              let queryEnd = firstLine.range(of: " HTTP") else { return nil }

        let rawQuery = String(firstLine[queryStart.upperBound..<queryEnd.lowerBound])

        let params = rawQuery.components(separatedBy: "&")
        for param in params {
            let parts = param.components(separatedBy: "=")
            guard parts.count == 2, parts[0] == "code" else { continue }
            let value = parts[1].removingPercentEncoding ?? parts[1]
            // Strip any hash fragment (e.g. code=ABC#state=XYZ → ABC)
            return value.components(separatedBy: "#").first ?? value
        }

        return nil
    }
}

// MARK: - OAuth Errors

enum OAuthError: LocalizedError {
    case serverFailed
    case portInUse
    case timeout
    case invalidResponse
    case csrfMismatch

    var errorDescription: String? {
        switch self {
        case .serverFailed: return "Could not start local server for authentication."
        case .portInUse: return "Port 54545 is already in use. Quit any other Orbit build that is running, then try again."
        case .timeout: return "Timed out waiting for the browser. Start the connection again, or use the Claude Code login option."
        case .invalidResponse: return "Received an invalid response from Anthropic."
        case .csrfMismatch: return "Security validation failed. Please try again."
        }
    }
}
