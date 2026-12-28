import Foundation

@main
struct AuthStatusCheck {
    @MainActor
    static func main() {
        precondition(AuthStatus.isInvalidGrant(
            #"{"error": "invalid_grant", "error_description": "Token has been expired or revoked."}"#))
        // 这些重新登录也解决不了，或过一会儿自己会好，不能误报成授权失效
        for body in [#"{"error": "invalid_client"}"#, #"{"error": "internal_failure"}"#,
                     #"{"error": "x", "error_description": "invalid_grant"}"#,
                     "<html>502 invalid_grant</html>", ""] {
            precondition(!AuthStatus.isInvalidGrant(body))
        }

        let status = AuthStatus()
        status.markExpired("a@example.org")
        precondition(status.needsSignIn("a@example.org"))
        precondition(!status.needsSignIn("b@example.org") && !status.needsSignIn(nil))
        status.clear("a@example.org")
        precondition(status.expiredAccounts.isEmpty)
        print("授权状态检查通过")
    }
}
