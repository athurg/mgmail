import SwiftUI

struct FilterWindow: View {
    static let id = "gmail-filters"

    @EnvironmentObject private var appState: AppState
    @State private var selected = ""

    var body: some View {
        if let account = appState.accounts.first(where: { $0.id == selected }) ?? appState.accounts.first {
            VStack {
                Picker("账号", selection: Binding(get: { account.id }, set: { selected = $0 })) {
                    ForEach(appState.accounts) { Text($0.email).tag($0.id) }
                }
                FilterList(api: GmailAPI(account: account.id)).id(account.id)
            }.padding()
        } else {
            ContentUnavailableView("请先添加 Gmail 账号", systemImage: "person.crop.circle")
        }
    }
}

private func filterError(_ error: Error) -> String {
    if case GmailError.http(403, let body) = error,
       body.contains("insufficientPermissions") || body.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT") {
        return "缺少过滤器权限。请在「设置 → 账号」重新登录该账号并允许管理过滤器。"
    }
    return error.localizedDescription
}

private struct FilterList: View {
    let api: GmailAPI
    @State private var rules: [GmailFilter] = []
    @State private var labels: [GmailLabel] = []
    @State private var busy = false
    @State private var error = ""
    @State private var editing: GmailFilter?
    @State private var deleting: GmailFilter?

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0.name) })
        VStack(alignment: .leading) {
            HStack {
                Button("新建过滤器") { editing = GmailFilter() }
                    .disabled(!error.isEmpty)
                Button("刷新") { Task { await load() } }
                if busy { ProgressView().controlSize(.small) }
            }
            if !error.isEmpty {
                ScrollView { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            } else {
                List(rules, id: \.id) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rule.criteria.summary)
                            Text(rule.action.summary(names)).foregroundStyle(.secondary)
                        }.textSelection(.enabled)
                        Spacer()
                        Button("编辑") { editing = rule }
                        Button("删除", role: .destructive) { deleting = rule }
                    }.buttonStyle(.borderless).padding(.vertical, 4)
                }
                .overlay {
                    if rules.isEmpty && !busy { Text("暂无过滤器").foregroundStyle(.secondary) }
                }
            }
            Text("规则由 Gmail 自动应用于新邮件。首次修改前，请在「账号」重新登录并授权。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(busy)
        .task { await load() }
        .sheet(isPresented: .init(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing {
                FilterEditor(api: api, labels: labels, original: editing, rule: editing) {
                    self.editing = nil
                    Task { await load() }
                }
            }
        }
        .alert("删除 Gmail 过滤器？", isPresented: .init(get: { deleting != nil },
               set: { if !$0 { deleting = nil } }), presenting: deleting) { rule in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard let id = rule.id else { return }
                Task {
                    busy = true
                    do {
                        try await api.deleteFilter(id: id)
                        await load()
                    } catch {
                        self.error = filterError(error)
                        busy = false
                    }
                }
            }
        } message: { rule in
            Text("\(api.account)\n\(rule.criteria.summary)\n\(rule.action.summary(names))\n已处理的邮件不会改变。")
        }
    }

    private func load() async {
        busy = true
        defer { busy = false }
        do {
            labels = try await api.listLabels()
            rules = try await api.listFilters()
            error = ""
        } catch {
            self.error = filterError(error)
        }
    }
}

private struct FilterEditor: View {
    let api: GmailAPI
    let labels: [GmailLabel]
    let original: GmailFilter
    @State var rule: GmailFilter
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var error = ""
    @State private var reloadRequired = false
    @State private var bytes = ""

    private func field(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: {
            value.wrappedValue = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        })
    }

    private func flag(_ value: Binding<Bool?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue == true }, set: { value.wrappedValue = $0 ? true : nil })
    }

    private func labelFlag(_ key: WritableKeyPath<GmailFilter.Action, [String]?>, _ id: String) -> Binding<Bool> {
        Binding(get: { rule.action[keyPath: key]?.contains(id) == true },
                set: { rule.action.set(key, id, enabled: $0) })
    }

    private var userLabels: [GmailLabel] {
        labels.filter { !$0.isSystem }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var userLabel: Binding<String> {
        Binding(get: {
            userLabels.first { rule.action.addLabelIds?.contains($0.id) == true }?.id ?? ""
        }, set: { id in
            for label in userLabels where rule.action.addLabelIds?.contains(label.id) == true {
                rule.action.set(\.addLabelIds, label.id, enabled: false)
            }
            if !id.isEmpty { rule.action.set(\.addLabelIds, id, enabled: true) }
        })
    }

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0.name) })
        let actions = rule.action.summary(names)
        VStack(alignment: .leading) {
            Text(api.account).font(.headline)
            Form {
                Section("同时满足以下条件") {
                    TextField("发件人", text: field($rule.criteria.from))
                    TextField("收件人", text: field($rule.criteria.to))
                    TextField("主题包含", text: field($rule.criteria.subject))
                    TextField("包含（Gmail 搜索语法）", text: field($rule.criteria.query))
                    TextField("排除（Gmail 搜索语法）", text: field($rule.criteria.negatedQuery))
                    Toggle("有附件", isOn: flag($rule.criteria.hasAttachment))
                    Toggle("排除聊天", isOn: flag($rule.criteria.excludeChats))
                    Picker("邮件大小", selection: field($rule.criteria.sizeComparison)) {
                        Text("不限").tag("")
                        Text("大于").tag("larger")
                        Text("小于").tag("smaller")
                    }.onChange(of: rule.criteria.sizeComparison) {
                        rule.criteria.size = rule.criteria.sizeComparison == nil ? nil : Int32(bytes)
                    }
                    if rule.criteria.sizeComparison != nil {
                        TextField("字节（正整数）", text: $bytes)
                            .onChange(of: bytes) { rule.criteria.size = Int32(bytes) }
                    }
                }
                Section("执行操作") {
                    ForEach(GmailFilter.Action.removals.keys.sorted(), id: \.self) { id in
                        Toggle(GmailFilter.Action.removals[id]!, isOn: labelFlag(\.removeLabelIds, id))
                    }
                    ForEach(GmailFilter.Action.additions.keys.sorted(), id: \.self) { id in
                        Toggle(GmailFilter.Action.additions[id]!, isOn: labelFlag(\.addLabelIds, id))
                    }
                    Picker("添加标签", selection: userLabel) {
                        Text("无").tag("")
                        ForEach(userLabels) { Text($0.name).tag($0.id) }
                    }
                    TextField("转发至（已验证地址）", text: field($rule.action.forward))
                }
            }.formStyle(.grouped).disabled(saving || reloadRequired)
            Text(actions.isEmpty ? "请至少选择一个操作" : actions).font(.callout)
            if original.id != nil {
                Text("保存时会先创建新规则，再删除旧规则。两条规则可能短暂同时生效。").font(.caption)
            }
            if !error.isEmpty {
                ScrollView { Text(error).foregroundStyle(.red).textSelection(.enabled) }.frame(maxHeight: 80)
            }
            HStack {
                Spacer()
                if reloadRequired {
                    Button("关闭并刷新", action: finish)
                } else {
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(saving ? "保存中…" : "保存") { Task { await save() } }
                        .disabled(rule == original || rule.criteria.summary.isEmpty || actions.isEmpty ||
                                  (rule.criteria.sizeComparison != nil && (rule.criteria.size ?? 0) <= 0))
                }
            }.disabled(saving)
        }
        .padding().frame(width: 480, height: 580)
        .interactiveDismissDisabled(saving || reloadRequired)
        .onAppear { bytes = rule.criteria.size.map(String.init) ?? "" }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await rule.save(create: api.createFilter, delete: api.deleteFilter)
            finish()
        } catch {
            self.error = filterError(error)
            if case GmailError.http(let status, _) = error, (400..<500).contains(status) { return }
            reloadRequired = true
        }
    }
}
