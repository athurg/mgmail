import SwiftUI

/// 设置窗口的「账号」页：改显示名和图标、加备注、选分组和代表色、移除账号、添加账号。
struct AccountSettingsPane: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var mailStore: MailStore
    @State private var transfer: AccountTransfer?
    @State private var pendingRemoval: Account?

    @State private var selection: String?
    @ObservedObject private var authStatus = AuthStatus.shared

    private var sections: [AccountSection] {
        let grouped = Dictionary(grouping: appState.accounts) { appState.profileID(ofAccount: $0.email) }
        return (appState.profiles.map { Optional($0) } + [nil]).compactMap { profile in
            guard let members = grouped[profile?.id] else { return nil }
            return AccountSection(id: profile?.id, title: profile?.name ?? "未分组", members: members)
        }
    }

    private var accountBrowser: some View {
        let groups = sections
        let ids = groups.flatMap { $0.members.map(\.id) }
        return HStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.members) { account in
                            let name = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let note = account.note.trimmingCharacters(in: .whitespacesAndNewlines)
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(name.isEmpty ? account.email : name)
                                        .font(.callout.weight(.medium))
                                        .truncationMode(name.isEmpty ? .middle : .tail)
                                    if !note.isEmpty {
                                        Text(note)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .lineLimit(1)
                                Spacer(minLength: 0)
                                if authStatus.needsSignIn(account.email) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .help("登录授权已失效")
                                }
                            }
                            .contentShape(Rectangle())
                            .help(account.email)
                            .tag(account.id)
                        }
                        .onMove { offsets, destination in
                            appState.moveAccounts(in: group.id, from: offsets, to: destination)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .environment(\.defaultMinListRowHeight, 24)
            .frame(width: 262)
            .help("在同一分组内拖动账号可调整顺序")
            Divider()
            ScrollView {
                if let account = appState.accounts.first(where: { $0.id == selection }) {
                    AccountEditor(account: account) { pendingRemoval = account }
                        .id(account.id)
                        .padding(20)
                } else {
                    Text("选择左侧账号以编辑").foregroundStyle(.secondary).padding()
                }
            }
            .frame(maxWidth: .infinity)
        }
        .onChange(of: ids, initial: true) { _, updated in
            if !updated.contains(where: { $0 == selection }) { selection = updated.first }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if appState.accounts.isEmpty {
                ContentUnavailableView("暂无账号", systemImage: "person.crop.circle.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                accountBrowser
            }

            Divider()

            HStack {
                Button {
                    appState.addAccount(email: appState.signInEmail)
                } label: {
                    Label(appState.isSigningIn ? "重新登录" : "添加账号", systemImage: "plus")
                }
                .disabled(!appState.hasOAuthConfig)
                Button(appState.loginLinkCopied ? "生成新链接并复制" : "复制登录链接") {
                    appState.addAccount(email: appState.signInEmail, copyLink: true)
                }
                .disabled(!appState.hasOAuthConfig)
                if !appState.isSigningIn {
                    Button("批量导出…") { transfer = .exportAccounts }
                        .disabled(appState.accounts.isEmpty || !appState.hasOAuthConfig)
                    Button("导入账号…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        if panel.runModal() == .OK, let url = panel.url {
                            transfer = .importAccounts(url)
                        }
                    }
                    .disabled(!appState.hasOAuthConfig)
                }
                Spacer()
                if appState.isSigningIn {
                    ProgressView().controlSize(.small)
                    Button("取消登录") { appState.cancelSignIn() }
                }
            }
            if appState.loginLinkCopied {
                Text("链接已复制。请在 5 分钟内粘贴到本机 Safari 地址栏。按 ⇧⌘N 新建无痕窗口可隔离 Cookie，加载失败时按 ⌘R 刷新。")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("登录页打不开？复制登录链接，在 Safari 中打开，网络恢复后按 ⌘R 刷新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .sheet(item: $transfer) { mode in
            AccountTransferSheet(mode: mode, accounts: appState.accounts)
                .environmentObject(appState)
        }
        .alert("移除账号", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        )) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("移除", role: .destructive) {
                if let account = pendingRemoval {
                    // 内存里的池子也要一并撤掉，否则账号没了邮件还留在聚合视图里
                    mailStore.drop(account: account.id)
                    appState.removeAccount(account)
                }
                pendingRemoval = nil
            }
        } message: {
            Text("将从 Mgmail 移除「\(pendingRemoval?.email ?? "")」并删除其本地登录凭据与缓存。此操作不影响你的 Gmail 账户本身。")
        }
    }
}

private struct AccountSection: Identifiable {
    let id: String?
    let title: String
    let members: [Account]
}

private struct AccountEditor: View {
    let account: Account
    var onRemove: () -> Void
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var authStatus = AuthStatus.shared
    @State private var editingIcon = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Button { editingIcon = true } label: {
                    AccountAvatar(account: account, size: 44, reloadToken: appState.avatarReloadToken)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "pencil.circle.fill")
                                .font(.system(size: 14))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                                .offset(x: 3, y: 3)
                        }
                }
                .buttonStyle(.plain)
                .help("编辑图标")
                .accessibilityLabel("编辑图标")
                .popover(isPresented: $editingIcon, arrowEdge: .bottom) {
                    AccountIconEditor(account: account, reloadToken: appState.avatarReloadToken) {
                        appState.setIconText($0, for: account.id)
                    }
                }

                Text(account.email).font(.headline).textSelection(.enabled)
            }
            if authStatus.needsSignIn(account.email) {
                Label("登录授权已失效，请重新登录", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("显示名").font(.caption).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    TextField("显示名", text: Binding(
                        get: { account.displayName },
                        set: { appState.setDisplayName($0, for: account.id) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 8) {
                    Text("备注").font(.caption).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    TextField("如：工作 / 个人 / 客服…", text: Binding(
                        get: { account.note },
                        set: { appState.setNote($0, for: account.id) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 8) {
                    Text("分组").font(.caption).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    Picker("所属分组", selection: Binding(
                        get: { appState.profileID(ofAccount: account.email) ?? "" },
                        set: { appState.assignAccount(account.email, toProfile: $0.isEmpty ? nil : $0) }
                    )) {
                        Text("未分组").tag("")
                        ForEach(appState.profiles) { profile in
                            Text(profile.name).tag(profile.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(appState.profiles.isEmpty)
                    if appState.profiles.isEmpty {
                        Text("在主窗口左栏顶部点击 ＋ 新建分组")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    Text("颜色").font(.caption).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    colorSwatches
                }
            }

            Divider()
            HStack {
                Button("重新登录") { appState.addAccount(email: account.email) }
                    .disabled(!appState.hasOAuthConfig)
                Spacer()
                Button("移除账号…", role: .destructive, action: onRemove)
            }
        }
    }

    /// 代表色：第一格是「自动」（按邮箱推导的色，带 A 字），后面是一排系统色。
    private var colorSwatches: some View {
        HStack(spacing: 6) {
            swatch(hex: nil, fill: account.derivedColor)
            ForEach(Account.colorPalette, id: \.self) { hex in
                swatch(hex: hex, fill: Color(hexString: hex) ?? .secondary)
            }
        }
        .padding(.top, 2)
    }

    private func swatch(hex: String?, fill: Color) -> some View {
        let selected = account.colorHex == hex
        return Circle()
            .fill(fill)
            .frame(width: 18, height: 18)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.15)))
            .overlay {
                if hex == nil {
                    Text("A")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .overlay {
                if selected {
                    Circle().strokeBorder(Color.accentColor, lineWidth: 2).padding(-3)
                }
            }
            .contentShape(Circle().inset(by: -3))
            .onTapGesture { appState.setColor(hex, for: account.id) }
            .help(hex == nil ? "自动（按邮箱推导）" : "代表色 \(hex ?? "")")
    }
}
