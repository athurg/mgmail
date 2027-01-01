import SwiftUI

/// 应用偏好设置的存储 key，集中管理避免字符串散落。
/// 留在 UserDefaults 里的界面状态的键名（记住上次的选择，不是设置窗口里的项）。
/// 配置都在 `settings.json`，见 `AppSettings`。
enum SettingsKey {
    /// 设置窗口上次停留的标签页（用于从菜单/右键直达对应页）。
    static let settingsTab = "settings.selectedTab"
    /// 列表右上角的已读/未读过滤。
    static let readFilter = "threadList.readFilter"
    /// 本地搜索的范围：当前邮箱还是所有邮件。
    static let searchScope = "threadList.searchScope"
}

/// 设置窗口的标签页。
enum SettingsTab: String {
    case accounts, display, sync, notifications, privacy, ai, updates
}

/// 设置窗口（⌘,）：账号、显示、同步、通知、隐私、AI 集成、更新。
struct SettingsView: View {
    @Setting(\.display.loadRemoteContentByDefault) private var loadRemoteByDefault
    @Setting(\.display.remoteContentSenders) private var remoteSenders
    @State private var newSender = ""
    @Setting(\.display.conversationView) private var conversationView
    @AppStorage(SettingsKey.settingsTab) private var selectedTab = SettingsTab.accounts.rawValue

    private var candidateSender: String? {
        guard let address = AppSettings.Display.senderAddress(newSender),
              !remoteSenders.contains(address) else { return nil }
        return address
    }

    private func addSender() {
        guard let address = candidateSender else { return }
        remoteSenders.insert(address)
        newSender = ""
    }

    var body: some View {
        // 旧版本可能记住了已移除的分组页。
        TabView(selection: Binding(
            get: { (SettingsTab(rawValue: selectedTab) ?? .accounts).rawValue },
            set: { selectedTab = $0 }
        )) {
            AccountSettingsPane()
                .tabItem { Label("账号", systemImage: "person.crop.circle") }
                .tag(SettingsTab.accounts.rawValue)

            Form {
                Section {
                    Toggle("按会话显示邮件", isOn: $conversationView)
                    Text("开启后，同一会话的往来邮件合并为一行，打开时按时间顺序展示整串对话。关闭时（默认）列表里每行就是一封独立邮件，打开只显示当前这一封。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("会话")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("显示", systemImage: "list.bullet.rectangle") }
            .tag(SettingsTab.display.rawValue)

            SyncSettingsPane()
                .tabItem { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
                .tag(SettingsTab.sync.rawValue)

            NotificationSettingsPane()
                .tabItem { Label("通知", systemImage: "bell") }
                .tag(SettingsTab.notifications.rawValue)

            Form {
                Section {
                    Toggle("默认加载邮件中的远程内容", isOn: $loadRemoteByDefault)
                    Text("开启后，所有邮件都会加载远程图片和样式，发件人可能借此得知你已读。关闭时，仍会加载白名单发件人和已单独允许的邮件中的远程内容。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("远程内容")
                }
                Section {
                    HStack {
                        TextField("发件人邮箱", text: $newSender)
                            .onSubmit(addSender)
                        Button("添加", action: addSender)
                            .disabled(candidateSender == nil)
                    }
                    ForEach(remoteSenders.sorted(), id: \.self) { address in
                        HStack {
                            Text(verbatim: address).textSelection(.enabled)
                            Spacer()
                            Button("移除") { remoteSenders.remove(address) }
                        }
                    }
                } header: {
                    Text("发件人白名单")
                } footer: {
                    Text("所有收件账号共用。也可在邮件中点击「加载远程内容」旁的箭头添加。")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("隐私", systemImage: "hand.raised") }
            .tag(SettingsTab.privacy.rawValue)

            AISettingsPane()
                .tabItem { Label("AI 集成", systemImage: "terminal") }
                .tag(SettingsTab.ai.rawValue)

            UpdateSettingsPane()
                .tabItem { Label("更新", systemImage: "arrow.down.circle") }
                .tag(SettingsTab.updates.rawValue)
        }
        .frame(width: selectedTab == SettingsTab.accounts.rawValue ? 760 : 500,
               height: selectedTab == SettingsTab.accounts.rawValue ? 590 : 420)
        // 开在主窗口所在的那块屏上，别落到另一台显示器上让人找不着
        .background(FollowMainScreen())
    }
}

/// 同步设置：回溯范围。
///
/// 邮件按账户整批拉进本地，各个邮箱只是对它的过滤视图，所以「拉多少」是一个
/// 账户级的问题，与具体邮箱无关。范围越大越全，代价是首次同步更久、占用更多磁盘。
struct SyncSettingsPane: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var mailStore: MailStore
    @Setting(\.sync.backfillLimit) private var limit
    @Setting(\.sync.backfillDays) private var days

    private static let limits = [200, 500, 1000, 2000, 5000]
    private static let dayChoices = [30, 90, 180, 365, 730]

    var body: some View {
        Form {
            Section {
                Picker("最多回溯邮件数", selection: $limit) {
                    ForEach(Self.limits, id: \.self) { Text("\($0) 封").tag($0) }
                }
                Picker("最多回溯时间", selection: $days) {
                    ForEach(Self.dayChoices, id: \.self) { Text(dayText($0)).tag($0) }
                }
                Text("每个账户按时间从新往旧拉取邮件，两个条件谁先到就停在哪。列表里各个邮箱都是对这批邮件的过滤，因此回溯范围之外的邮件不会出现——已发送、某个冷门标签这类邮箱可能因此是空的。调大后会在下次刷新时继续往前补。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("回溯范围")
            }

            Section {
                ForEach(appState.accounts) { account in
                    LabeledContent(account.displayName) {
                        Text(rangeText(account.id))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("已回溯到")
            }
        }
        .formStyle(.grouped)
    }

    private func dayText(_ days: Int) -> String {
        switch days {
        case ..<365: return "\(days) 天"
        case 365: return "1 年"
        default: return "\(days / 365) 年"
        }
    }

    private func rangeText(_ account: String) -> String {
        guard let oldest = mailStore.oldestDate(account: account) else { return "尚未同步" }
        return DateText.fullDate(oldest)
    }
}
