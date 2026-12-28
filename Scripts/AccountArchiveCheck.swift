import Foundation

@main
enum AccountArchiveCheck {
    static func main() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let entries = ["one", "two", "three"].map {
            AccountArchive.Entry(email: "\($0)@example.org", refreshToken: "fake-token-\($0)",
                                 displayName: $0, note: "测试", colorHex: nil, iconText: $0 == "one" ? "工作" : nil)
        }
        let archive = AccountArchive(clientID: "demo", accounts: entries)
        let password = "测试迁移密码-123456"
        let data = try archive.encrypted(password: password)
        let second = try archive.encrypted(password: password)
        precondition(data != second && data.range(of: Data("fake-token".utf8)) == nil)
        try data.write(to: url)
        let decoded = try AccountArchive.read(url, password: password)
        precondition(decoded.clientID == archive.clientID)
        precondition(decoded.accounts.map(\.email) == entries.map(\.email))
        precondition(decoded.accounts.map(\.refreshToken) == entries.map(\.refreshToken))
        precondition(decoded.accounts.map(\.note) == entries.map(\.note))
        precondition(decoded.accounts.map(\.iconText) == ["工作", nil, nil])

        func reject(_ input: Data, _ pass: String) throws {
            try input.write(to: url)
            do {
                _ = try AccountArchive.read(url, password: pass)
                fatalError("Unexpectedly accepted invalid archive")
            } catch is AccountArchive.Failure {}
        }
        try reject(data, "wrong")
        var modified = data
        modified[modified.count - 1] ^= 1
        try reject(modified, password)
        try reject(data.prefix(15), password)
        try reject(Data(count: 1_048_577), password)
        let duplicate = AccountArchive(clientID: "demo", accounts: entries + entries)
        try reject(duplicate.encrypted(password: password), password)
        print("AccountArchive checks passed")
    }
}
