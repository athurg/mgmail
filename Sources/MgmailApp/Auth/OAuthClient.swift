import Foundation
import AppKit
import AuthenticationServices

enum OAuthError: LocalizedError {
    case missingConfig
    case loopbackFailed(String)
    case sessionUnavailable
    case copyFailed
    case timeout
    case userDenied(String)
    case stateMismatch
    case noCode
    case tokenExchangeFailed(String)
    /// refresh token 已过期或被撤销，只有重新登录才能恢复。
    case authorizationExpired
    /// 重新登录时选了另一个账号。
    case accountMismatch(expected: String, actual: String)
    case noRefreshToken
    case profileFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig:
            return "未找到 OAuth 配置文件。请把从 Google Cloud 下载的 oauth_client.json 放到 \(GoogleConfig.clientFileURL.path)"
        case .loopbackFailed(let m): return "本地回环服务器启动失败：\(m)"
        case .sessionUnavailable: return "无法打开独立登录窗口，请重试。"
        case .copyFailed: return "无法复制登录链接，请重试。"
        case .timeout: return "授权超时，请重试。"
        case .userDenied(let m): return "授权被拒绝：\(m)"
        case .stateMismatch: return "安全校验失败（state 不匹配），请重试。"
        case .noCode: return "未收到授权码，请重试。"
        case .tokenExchangeFailed(let m): return "换取令牌失败：\(m)"
        case .authorizationExpired: return "登录授权已失效，请重新登录该账号。"
        case .accountMismatch(let expected, let actual):
            return "你登录的是 \(actual)，不是要重新登录的 \(expected)。请重试并选择正确的账号。"
        case .noRefreshToken: return "未获得 refresh token。请在授权时确认勾选了全部权限。"
        case .profileFailed(let m): return "获取账户信息失败：\(m)"
        }
    }
}

/// 一次登录的结果。
struct SignInResult {
    let email: String
    let refreshToken: String
    let accessToken: String
    let expiresAt: Date
    var name: String?
    var pictureURL: String?
}

/// 令牌刷新的结果。
struct RefreshedToken {
    let accessToken: String
    let expiresAt: Date
}

/// 负责 OAuth 授权码（PKCE）流程与令牌刷新。
struct OAuthClient {
    let config: GoogleConfig

    /// 完整登录流程：起回环服务器 → 打开浏览器 → 收 code → 换 token → 取邮箱。
    /// `loginHint` 是重新登录时的目标邮箱，Google 会据此预选账号；登录成别的账号则报错。
    func signIn(loginHint: String? = nil,
                copyLink: (@MainActor (URL) throws -> Void)? = nil) async throws -> SignInResult {
        let server = LoopbackServer()
        defer { server.stop() }

        let port = try server.start()
        let redirectURI = "http://127.0.0.1:\(port)"
        let pkce = PKCE()
        let state = PKCE.randomURLSafe(byteCount: 16)

        // 构造授权 URL
        var comps = URLComponents(string: config.authURI)!
        comps.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: GoogleConfig.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: pkce.method),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
        ]
        if let loginHint {
            comps.queryItems?.append(.init(name: "login_hint", value: loginHint))
        }
        guard let authURL = comps.url else {
            throw OAuthError.loopbackFailed("无法构造授权 URL")
        }

        let params: [String: String]
        if let copyLink {
            // 用户在 Safari 中自行打开链接，刷新期间保留同一端口、state 和 PKCE。
            try await copyLink(authURL)
            params = try await server.waitForCallback()
        } else {
            params = try await LoginWindow.authorize(authURL, server: server)
        }
        try Task.checkCancellation()
        if let err = params["error"] {
            throw OAuthError.userDenied(err)
        }
        guard params["state"] == state else { throw OAuthError.stateMismatch }
        guard let code = params["code"] else { throw OAuthError.noCode }

        // 用 code 换 token
        let token = try await exchangeCode(code, redirectURI: redirectURI, verifier: pkce.verifier)
        guard let refresh = token.refreshToken else { throw OAuthError.noRefreshToken }

        // 取账户邮箱
        let email = try await fetchEmail(accessToken: token.accessToken)
        if let loginHint, email.caseInsensitiveCompare(loginHint) != .orderedSame {
            throw OAuthError.accountMismatch(expected: loginHint, actual: email)
        }
        // 取头像与名称（需 profile scope；失败不影响登录）
        let userInfo = try? await fetchUserInfo(accessToken: token.accessToken)

        return SignInResult(
            email: email,
            refreshToken: refresh,
            accessToken: token.accessToken,
            expiresAt: token.expiresAt,
            name: userInfo?.name,
            pictureURL: userInfo?.picture
        )
    }

    /// 通过 OpenID userinfo 接口获取名称与头像 URL（需 profile scope）。
    func fetchUserInfo(accessToken: String) async throws -> (name: String?, picture: String?) {
        var request = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await logged(request, account: nil,
                                            activity: .init(kind: .profile, title: "读取账户资料"))
        guard let http, (200..<300).contains(http.statusCode) else {
            throw OAuthError.profileFailed(String(data: data, encoding: .utf8) ?? "")
        }
        struct UserInfo: Decodable { let name: String?; let picture: String? }
        let info = try JSONDecoder().decode(UserInfo.self, from: data)
        return (info.name, info.picture)
    }

    /// 用 refresh token 换取新的 access token。
    /// `account` 只用于活动日志的归属（登录流程里还不知道邮箱时可以不给）。
    func refresh(refreshToken: String, account: String? = nil) async throws -> RefreshedToken {
        var request = URLRequest(url: URL(string: config.tokenURI)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody([
            "client_id": config.clientID,
            "client_secret": config.clientSecret,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ])
        let token: TokenResponse
        do {
            token = try await performTokenRequest(request, account: account, title: "刷新访问令牌")
        } catch OAuthError.tokenExchangeFailed(let body) where AuthStatus.isInvalidGrant(body) {
            throw OAuthError.authorizationExpired
        }
        return RefreshedToken(accessToken: token.accessToken, expiresAt: token.expiresAt)
    }

    // MARK: - 私有

    private func exchangeCode(_ code: String, redirectURI: String, verifier: String) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: config.tokenURI)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody([
            "client_id": config.clientID,
            "client_secret": config.clientSecret,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ])
        return try await performTokenRequest(request, account: nil, title: "换取访问令牌")
    }

    private func performTokenRequest(_ request: URLRequest, account: String?,
                                     title: String) async throws -> TokenResponse {
        let (data, http) = try await logged(request, account: account,
                                            activity: .init(kind: .auth, title: title))
        guard let http, (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OAuthError.tokenExchangeFailed(body)
        }
        let decoded = try JSONDecoder().decode(TokenResponseRaw.self, from: data)
        return TokenResponse(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token,
            expiresAt: Date().addingTimeInterval(TimeInterval(decoded.expires_in ?? 3600))
        )
    }

    func fetchEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/profile")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await logged(request, account: nil,
                                            activity: .init(kind: .auth, title: "读取登录账号"))
        guard let http, (200..<300).contains(http.statusCode) else {
            throw OAuthError.profileFailed(String(data: data, encoding: .utf8) ?? "")
        }
        struct Profile: Decodable { let emailAddress: String }
        return try JSONDecoder().decode(Profile.self, from: data).emailAddress
    }

    /// 发一次请求并登记到活动日志。
    ///
    /// OAuth 的请求不经过 `GmailAPI`，得自己登记；只记 URL 与结果，
    /// 请求体里有 client secret 和 refresh token，一个字都不往日志里写。
    private func logged(_ request: URLRequest, account: String?,
                        activity: ActivityDescriptor) async throws -> (Data, HTTPURLResponse?) {
        let url = request.url ?? URL(string: "about:blank")!
        let token = await ActivityLog.shared.begin(activity, account: account,
                                                   method: request.httpMethod ?? "GET", url: url)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            let ok = http.map { (200..<300).contains($0.statusCode) } ?? false
            await ActivityLog.shared.finish(
                token, statusCode: http?.statusCode, bytes: data.count,
                error: ok ? nil : (String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? "请求失败")
            )
            return (data, http)
        } catch {
            await ActivityLog.shared.finish(token, statusCode: nil,
                                            error: ActivityLog.message(for: error))
            throw error
        }
    }

    private func formBody(_ params: [String: String]) -> Data {
        var comps = URLComponents()
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((comps.percentEncodedQuery ?? "").utf8)
    }
}

private struct TokenResponse {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date
}

private struct TokenResponseRaw: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int?
}

@MainActor
private final class LoginWindow: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: NSWindow

    private init(window: NSWindow) {
        self.window = window
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window
    }

    static func authorize(_ url: URL, server: LoopbackServer) async throws -> [String: String] {
        try Task.checkCancellation()
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
            throw OAuthError.sessionUnavailable
        }
        let provider = LoginWindow(window: window)
        let callback = Task { try await server.waitForCallback() }
        // Google 桌面客户端通过本地 HTTP 回调，系统会话只负责展示和报告窗口关闭。
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, _ in
            callback.cancel()
        }
        session.presentationContextProvider = provider
        session.prefersEphemeralWebBrowserSession = true
        defer {
            callback.cancel()
            session.cancel()
            withExtendedLifetime(provider) {}
        }
        guard session.start() else { throw OAuthError.sessionUnavailable }
        return try await withTaskCancellationHandler {
            try await callback.value
        } onCancel: {
            callback.cancel()
        }
    }
}
