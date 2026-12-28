import SwiftUI

/// 设置窗口的「账号」页：改显示名和图标、加备注、选分组和代表色、移除账号、添加账号。
struct AccountSettingsPane: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var mailStore: MailStore
    @State private var transfer: AccountTransfer?
    @State private var pendingRemoval: Account?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if appState.accounts.isEmpty {
                ContentUnavailableView("暂无账号", systemImage: "person.crop.circle.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(appState.accounts) { account in
                            AccountRow(account: account) { pendingRemoval = account }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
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

/// 单个账号的可编辑行。
private struct AccountRow: View {
    let account: Account
    var onRemove: () -> Void
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var authStatus = AuthStatus.shared
    @State private var editingIcon = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button { editingIcon = true } label: {
                AccountAvatar(account: account, size: 36, reloadToken: appState.avatarReloadToken)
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

            VStack(alignment: .leading, spacing: 6) {
                Text(account.email).font(.callout).foregroundStyle(.secondary)
                if authStatus.needsSignIn(account.email) {
                    HStack(spacing: 8) {
                        Label("登录授权已失效", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button("重新登录") { appState.addAccount(email: account.email) }
                            .controlSize(.small)
                            .disabled(!appState.hasOAuthConfig)
                    }
                }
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
                        Text("点击左栏顶部的 ＋ 新建分组")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top, spacing: 8) {
                    Text("颜色").font(.caption).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    colorSwatches
                }
            }

            VStack(spacing: 8) {
                Button { appState.addAccount(email: account.email) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("重新登录（更新头像/授权）")

                Button(role: .destructive) { onRemove() } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("移除账号")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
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
