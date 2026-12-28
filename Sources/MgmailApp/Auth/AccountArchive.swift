import Foundation
import CryptoKit
import CommonCrypto

/// v1 文件布局为版本标识、16 字节随机盐、AES-GCM combined 数据。
struct AccountArchive: Codable {
    let clientID: String
    let accounts: [Entry]

    struct Entry: Codable {
        let email: String
        let refreshToken: String
        let displayName: String
        let note: String
        let colorHex: String?
        /// 后加的字段：旧文件里没有，读出来是 nil。
        var iconText: String?
    }

    enum Failure: LocalizedError {
        case unreadable, encryption, tooLarge, client, duplicate, verification, missing(String)
        var errorDescription: String? {
            switch self {
            case .unreadable: return "迁移密码错误、文件损坏或版本不受支持。"
            case .encryption: return "无法加密账号凭据。"
            case .tooLarge: return "账号文件超过 1 MB。"
            case .client: return "请先配置与导出设备相同的 Google OAuth 客户端。"
            case .duplicate: return "此账号已存在，未覆盖本机凭据。"
            case .verification: return "无法验证账号。请检查网络和授权是否有效，或重新登录。"
            case .missing(let email): return "未找到 \(email) 的凭据，请取消勾选该账号或重新登录后再导出。"
            }
        }
    }

    private static let header = Data("Mgmail-v1".utf8)
    private static let limit = 1_048_576

    private static func key(_ password: String, salt: Data) throws -> SymmetricKey {
        let bytes = Array(password.precomposedStringWithCanonicalMapping.utf8CString)
        var output = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes, bytes.count - 1,
                                         Array(salt), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                         600_000, &output, 32)
        guard status == kCCSuccess else { throw Failure.encryption }
        return SymmetricKey(data: output)
    }

    func encrypted(password: String) throws -> Data {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try Self.key(password, salt: salt)
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: key)
        guard let combined = box.combined else { throw Failure.encryption }
        let data = Self.header + salt + combined
        guard data.count <= Self.limit else { throw Failure.tooLarge }
        return data
    }

    static func read(_ url: URL, password: String) throws -> Self {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.tooLarge }
        guard data.starts(with: header), data.count >= header.count + 16 + 28 else {
            throw Failure.unreadable
        }
        let body = data.dropFirst(header.count)
        do {
            let key = try key(password, salt: body.prefix(16))
            let box = try AES.GCM.SealedBox(combined: body.dropFirst(16))
            let clear = try AES.GCM.open(box, using: key)
            let archive = try JSONDecoder().decode(Self.self, from: clear)
            guard !archive.accounts.isEmpty,
                  archive.accounts.allSatisfy({ !$0.refreshToken.isEmpty && !$0.email.isEmpty }),
                  Set(archive.accounts.map { $0.email.lowercased() }).count == archive.accounts.count
            else { throw Failure.unreadable }
            return archive
        } catch {
            throw Failure.unreadable
        }
    }
}
