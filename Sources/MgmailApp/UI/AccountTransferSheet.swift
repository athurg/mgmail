import SwiftUI

enum AccountTransfer: Identifiable {
    case exportAccounts
    case importAccounts(URL)

    var id: String {
        switch self {
        case .exportAccounts: return "批量导出账号"
        case .importAccounts: return "导入账号"
        }
    }
}

struct AccountTransferSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let mode: AccountTransfer
    let accounts: [Account]
    @State private var archive: AccountArchive?
    @State private var selected: Set<String>
    @State private var password = ""
    @State private var confirmation = ""
    @State private var progress = ""
    @State private var failure = ""
    @State private var report = ""

    init(mode: AccountTransfer, accounts: [Account]) {
        self.mode = mode
        self.accounts = accounts
        _selected = State(initialValue: Set(accounts.map(\.email)))
    }

    private var exporting: Bool {
        if case .exportAccounts = mode { return true }
        return false
    }

    private var emails: [String] {
        exporting ? accounts.map(\.email) : archive?.accounts.map(\.email) ?? []
    }

    private func exists(_ email: String) -> Bool {
        !exporting && appState.accounts.contains { $0.email.caseInsensitiveCompare(email) == .orderedSame }
    }

    private var available: Set<String> { Set(emails.filter { !exists($0) }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode.id).font(.headline)
            if !report.isEmpty {
                ScrollView { Text(report).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 180)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            } else if !progress.isEmpty {
                HStack { ProgressView().controlSize(.small); Text(progress) }
            } else {
                if !emails.isEmpty {
                    HStack {
                        Text("已选 \(selected.count) / \(emails.count)")
                        Spacer()
                        Button("全选") { selected = available }
                        Button("清空") { selected.removeAll() }
                    }
                    List(emails, id: \.self) { email in
                        Toggle(exists(email) ? "\(email)（已存在，跳过）" : email, isOn: Binding(
                            get: { selected.contains(email) },
                            set: { if $0 { selected.insert(email) } else { selected.remove(email) } }
                        )).disabled(exists(email))
                    }.frame(height: 156)
                }
                if archive == nil {
                    Text(exporting ? "文件含登录凭据。请设置独立的迁移密码，至少 12 个字符，勿与文件一起传送。"
                         : "仅导入自己导出的文件。解密后可选择账号，导入时需联网验证。")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    SecureField("迁移密码", text: $password)
                    if exporting {
                        SecureField("再次输入迁移密码", text: $confirmation)
                        if !confirmation.isEmpty && confirmation != password {
                            Text("两次密码不一致").foregroundStyle(.red)
                        }
                    }
                }
                if !failure.isEmpty { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(exporting ? "导出…" : archive == nil ? "解密" : "导入") {
                        Task { await perform() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(exporting ? selected.isEmpty || password.count < 12 || password != confirmation
                              : archive == nil ? password.isEmpty : selected.isEmpty)
                }
            }
        }
        .padding(20).frame(width: 420)
        .interactiveDismissDisabled(!progress.isEmpty)
    }

    @MainActor
    private func perform() async {
        guard progress.isEmpty else { return }
        failure = ""
        defer { progress = "" }
        do {
            guard let config = GoogleConfig.load() else { throw AccountArchive.Failure.client }
            let pass = password
            switch mode {
            case .exportAccounts:
                let entries = try accounts.filter { selected.contains($0.email) }.map { account in
                    guard let token = TokenStore.refreshToken(for: account.email) else {
                        throw AccountArchive.Failure.missing(account.email)
                    }
                    return AccountArchive.Entry(email: account.email, refreshToken: token,
                        displayName: account.displayName, note: account.note, colorHex: account.colorHex,
                        iconText: account.iconText)
                }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "Mgmail-accounts.mgmail"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                progress = "正在加密…"
                try await Task.detached {
                    let data = try AccountArchive(clientID: config.clientID, accounts: entries).encrypted(password: pass)
                    try data.write(to: url, options: .atomic)
                }.value
                report = "已导出 \(entries.count) 个账号。\n\(url.path)"
            case .importAccounts(let url):
                if let archive {
                    guard archive.clientID == config.clientID else { throw AccountArchive.Failure.client }
                    let entries = archive.accounts.filter { selected.contains($0.email) }
                    var errors = [String]()
                    for (index, entry) in entries.enumerated() {
                        progress = "正在验证并导入 \(index + 1) / \(entries.count)…"
                        do {
                            try await appState.importAccount(entry, config: config)
                        } catch {
                            errors.append("\(entry.email)  \(error.localizedDescription)")
                        }
                    }
                    let skipped = archive.accounts.count - entries.count
                    report = (["成功 \(entries.count - errors.count) 个，跳过 \(skipped) 个，失败 \(errors.count) 个。"] + errors)
                        .joined(separator: "\n")
                } else {
                    progress = "正在解密…"
                    let decoded = try await Task.detached { try AccountArchive.read(url, password: pass) }.value
                    guard decoded.clientID == config.clientID else { throw AccountArchive.Failure.client }
                    archive = decoded
                    selected = available
                }
            }
            password = ""
            confirmation = ""
        } catch {
            failure = error.localizedDescription
        }
    }
}
