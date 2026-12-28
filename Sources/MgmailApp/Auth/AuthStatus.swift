import Foundation

/// 哪些账号的登录授权已经失效、必须由用户重新登录。
///
/// 只收「重试也没用」的情形：Google 明确回了 `invalid_grant`，或本地根本没有 refresh token。
/// 断网、限流、服务端抖动不算，那些过一会儿自己会好，不该催用户去登录。
/// 不落盘：重启后第一次同步自然会再确认一遍。
@MainActor
final class AuthStatus: ObservableObject {
    static let shared = AuthStatus()

    @Published private(set) var expiredAccounts: Set<String> = []

    func needsSignIn(_ email: String?) -> Bool {
        email.map(expiredAccounts.contains) ?? false
    }

    func markExpired(_ email: String) {
        guard !expiredAccounts.contains(email) else { return }
        expiredAccounts.insert(email)
    }

    func clear(_ email: String) {
        guard expiredAccounts.contains(email) else { return }
        expiredAccounts.remove(email)
    }

    /// 令牌接口的错误响应是不是在说「这份授权作废了」。
    nonisolated static func isInvalidGrant(_ body: String) -> Bool {
        struct Failure: Decodable { let error: String }
        return (try? JSONDecoder().decode(Failure.self, from: Data(body.utf8)))?.error == "invalid_grant"
    }
}
