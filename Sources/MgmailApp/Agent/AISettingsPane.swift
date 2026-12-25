import SwiftUI

struct AISettingsPane: View {
    private let integration = AIIntegration(flavor: .current, home: FileManager.default.homeDirectoryForCurrentUser,
                                            resources: Bundle.main.resourceURL ?? Bundle.main.bundleURL)
    private let root = GoogleConfig.supportDirectory
    @State private var states: [AIIntegration.Item: AIIntegration.Status] = [:]
    @State private var access: Set<AIAccess> = []
    @State private var failure: String?

    private func reload() {
        for item in AIIntegration.Item.allCases { states[item] = integration.status(item) }
        access = AIAccess.load(root: root, flavor: integration.flavor)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { failure = error.localizedDescription }
        reload()
    }

    var body: some View {
        Form {
            Section {
                ForEach(AIIntegration.Item.allCases, id: \.self) { item in
                    row(item)
                }
            } header: {
                Text(integration.flavor == .dev ? "开发版 · mgmail-dev" : "正式版 · mgmail")
            } footer: {
                Text("CLI 已内置。Skill 直接调用本版本的命令，无需配置终端。同路径升级后自动更新。")
            }

            Section {
                ForEach(AIAccess.allCases, id: \.self) { permission in
                    Toggle(permission.title, isOn: Binding(
                        get: { access.contains(permission) && access.contains(.read) },
                        set: { enabled in
                            var next = access
                            if enabled { next.insert(permission) } else { next.remove(permission) }
                            if permission == .read && !enabled { next.removeAll() }
                            perform { try AIAccess.save(next, root: root) }
                        }))
                    .disabled(permission != .read && !access.contains(.read))
                }
            } header: {
                Text("本版本的 CLI 和 MCP 权限")
            } footer: {
                Text("关闭读取会同时关闭其他权限。修改会直接作用于真实 Gmail 邮箱，开发版也一样。附件未缓存时会联网下载。")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .alert("AI 集成操作失败", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private func row(_ item: AIIntegration.Item) -> some View {
        let status = states[item] ?? .missing
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.rawValue)
                Text("~/\(item.directory)/\(integration.command)")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Text(status.rawValue).font(.caption).foregroundStyle(.secondary)
            if status == .missing || status == .moved {
                Button(status == .missing ? "安装" : "修复") { perform { try integration.install(item) } }
            }
            if status == .installed || status == .moved {
                Button("卸载") { perform { try integration.uninstallLink(item) } }
            }
            if status == .conflict {
                Button("查看") { NSWorkspace.shared.activateFileViewerSelecting([integration.destination(item)]) }
            }
        }
        .buttonStyle(.bordered)
    }
}
