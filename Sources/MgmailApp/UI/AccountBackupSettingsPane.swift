import SwiftUI

struct AccountBackupSettingsPane: View {
    @EnvironmentObject private var appState: AppState
    @State private var files: [ICloudAccountBackupFile] = []
    @State private var selectedID: String?
    @State private var password = ""
    @State private var confirmation = ""
    @State private var busy = false
    @State private var message: String?
    @State private var pendingBackup: AccountBackup?
    @State private var summary = ""

    var body: some View {
        Form {
            Section("iCloud 私有账号备份") {
                Text("备份账号、备注、颜色、分组、通知静音项、OAuth 客户端及 refresh token。不包含邮件和缓存。备份保存在应用私有容器，不公开到 iCloud Drive。")
                    .font(.caption).foregroundStyle(.secondary)
                SecureField("备份密码（至少 12 个字符）", text: $password)
                SecureField("导出时再次输入密码", text: $confirmation)
                Text("密码不保存且无法找回。请妥善保管；拥有备份及密码的人可访问你的 Gmail。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("加密导出到 iCloud") { export() }
                    .disabled(busy || appState.isSigningIn || appState.accounts.isEmpty ||
                              password.count < 12 || password != confirmation)
            }
            Section("导入并智能合并") {
                Picker("云端备份", selection: $selectedID) {
                    Text("请选择备份").tag(String?.none)
                    ForEach(files) { file in
                        Text(file.date.formatted(date: .abbreviated, time: .standard))
                            .tag(Optional(file.id))
                    }
                }
                HStack {
                    Button("刷新备份列表") { refresh() }
                    Button("预览合并") { preview() }
                        .disabled(selectedID == nil || password.isEmpty || appState.isSigningIn)
                }
                .disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                if let message {
                    Text(message).font(.caption).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .task { refresh() }
        .alert("确认合并账号", isPresented: Binding(
            get: { pendingBackup != nil }, set: { if !$0 { pendingBackup = nil } }
        )) {
            Button("取消", role: .cancel) { pendingBackup = nil }
            Button("导入并合并") {
                guard let backup = pendingBackup else { return }
                pendingBackup = nil
                do { message = try AccountBackupImport.apply(backup, appState: appState) }
                catch { message = error.localizedDescription }
            }
        } message: {
            Text(summary)
        }
        .onDisappear {
            password = ""
            confirmation = ""
            pendingBackup = nil
        }
    }

    private func refresh() {
        guard !busy else { return }
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                files = try await ICloudAccountBackupStore.shared.list()
                if !files.contains(where: { $0.id == selectedID }) { selectedID = files.first?.id }
                if files.isEmpty { message = "尚无云端备份。其它设备导出后，iCloud 同步可能需要一些时间。" }
            } catch { message = error.localizedDescription }
        }
    }

    private func export() {
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false; password = ""; confirmation = "" }
            do {
                let backup = try AccountBackupImport.snapshot()
                try await ICloudAccountBackupStore.shared.export(backup, password: password)
                message = "已备份 \(backup.accounts.count) 个账号、\(backup.refreshTokens.count) 份登录凭据至私有容器，上传由系统完成。请在其它设备确认可用后再移除本机数据。"
                files = try await ICloudAccountBackupStore.shared.list()
                selectedID = files.first?.id
            } catch { message = error.localizedDescription }
        }
    }

    private func preview() {
        guard let file = files.first(where: { $0.id == selectedID }) else { return }
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false; password = ""; confirmation = "" }
            do {
                let backup = try await ICloudAccountBackupStore.shared.read(file, password: password)
                summary = try AccountBackupImport.preview(backup).summary
                pendingBackup = backup
            } catch { message = error.localizedDescription }
        }
    }
}
