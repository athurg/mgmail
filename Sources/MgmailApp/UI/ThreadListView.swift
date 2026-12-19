import SwiftUI

/// 中栏：会话列表。
struct ThreadListView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var labelStore: LabelStore
    @EnvironmentObject private var mailStore: MailStore
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model = ThreadListModel()
    /// 全局设置：是否按会话显示邮件。默认关闭（每行一封独立邮件）。
    @Setting(\.display.conversationView) private var conversationView
    /// 已读/未读过滤（右上角过滤器，记住上次选择）。
    @AppStorage(SettingsKey.readFilter) private var readFilterRaw = ReadFilter.all.rawValue
    /// 搜索范围（记住上次选择：一直想搜全部的人不必每次都改一遍）。
    @AppStorage(SettingsKey.searchScope) private var searchScopeRaw = SearchScope.mailbox.rawValue
    /// 搜索框里的内容。刻意不持久化——搜索是一次性的动作，
    /// 下次打开应用还带着上次那个词，只会让人以为邮件丢了。
    @State private var searchText = ""
    /// 面板头里那个搜索框的焦点（⌘F 把光标送进去）。
    @FocusState private var searchFocused: Bool
    /// 真正交给列表的搜索词。跟着输入延后一点点，见 `searchDebounce`。
    @State private var debouncedSearch = ""
    /// 行的动作中枢（长期存活，保证行视图的字段稳定可比较，详见 ThreadRowCoordinator）。
    @ObservedObject private var rows = ThreadRowCoordinator.shared
    /// 拖拽状态：只有列表和侧栏订阅它，拖动时不会连累详情栏重绘。
    @ObservedObject private var drag = DragMonitor.shared
    /// 冷启动的第一次刷新还没跑完（此时列表空白该显示转圈而不是「没有邮件」）。
    @State private var isFirstLoad = true
    /// 冷启动那次全账号刷新已经跑过了，后面切分组不该再来一遍。
    @State private var didColdStart = false
    @State private var scrollTarget: SelectedThread?
    /// 离开某个邮箱时它的选中项。切回来时接着看原来那封，而不是从头再找。
    @State private var rememberedSelections: [MailboxSelection: Set<SelectedThread>] = [:]

    private var readFilter: ReadFilter { ReadFilter(rawValue: readFilterRaw) ?? .all }
    /// 当前范围。存的账号若已经不在（账号被移除、或换了分组），回落到「当前邮箱」——
    /// 让范围条停在一个已经不存在的账号上，搜出来永远是空的。
    private var searchScope: SearchScope {
        let scope = SearchScope(rawValue: searchScopeRaw) ?? .mailbox
        if case .account(let id) = scope,
           !appState.accounts.contains(where: { $0.id == id }) {
            return .mailbox
        }
        return scope
    }

    private var searchScopeBinding: Binding<SearchScope> {
        Binding(get: { searchScope }, set: { searchScopeRaw = $0.rawValue })
    }

    /// 范围条上列哪几个账号：当前分组里的这些，和侧栏对得上。
    /// 分组之外的账号走「所有账号」那一档。
    private var scopeAccounts: [Account] { appState.activeAccounts }

    /// 每敲一个字就把整个池子分组、排序一遍太贵，隔一小会儿再算。
    /// 这点延迟在输入过程中察觉不到，停手之后结果是立刻出来的。
    private static let searchDebounce: Duration = .milliseconds(160)

    /// 当前选择涉及的账号（聚合视图为当前分组内账号）。
    private var selectionAccounts: [String] {
        guard let sel = appState.selection else { return [] }
        if let acc = sel.accountID { return [acc] }
        return appState.activeAccounts.map(\.id)
    }

    /// 这一次列表计算涉及哪些账号。
    ///
    /// 不搜的时候就是当前选择涉及的那些；搜索时按范围放宽——这是三档范围里
    /// 后两档的全部含义（归属判断那半边在 `ThreadListModel.activeQuery`）。
    private var searchAccounts: [String] {
        guard !debouncedSearch.isEmpty else { return selectionAccounts }
        switch searchScope {
        case .mailbox: return selectionAccounts
        case .account(let id): return [id]
        case .all: return appState.accounts.map(\.id)
        }
    }

    /// 用户标签映射（"账号\t labelId" → 标签），跨账号，供行内 chip 使用。
    private var labelMap: [String: GmailLabel] {
        var map: [String: GmailLabel] = [:]
        for account in searchAccounts {
            for label in labelStore.userLabels(for: account) {
                map["\(account)\t\(label.id)"] = label
            }
        }
        return map
    }

    var body: some View {
        VStack(spacing: 0) {
            // 面板头（参考 Telegram 的聊天列表）：邮箱名 + 这一栏的操作按钮，下面一条搜索框。
            // 窗口的标题栏和工具栏都藏了，这些原本在工具栏上的东西搬到这儿，
            // 每一栏的按钮跟着它管的内容走。
            panelHeader
            content
                // 主体始终撑满面板头下面的空间：列表本身是贪婪的，但空状态（搜不到、
                // 没邮件）不是，不撑开的话整张玻璃面板会缩成内容那么高、漂到中间去。
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 整栏一张玻璃面板，和侧栏的卡片、右栏的正文是同一套皮
        .glassPanel()
        // 选择/显示方式/过滤器变化：纯本地重算，不联网
        .onChange(of: viewKey, initial: true) { old, new in
            let switchedMailbox = old.selection != new.selection
            // 离开时把这个邮箱的选中项记下来，切回来还能接着看
            if switchedMailbox, let leaving = old.selection {
                rememberedSelections[leaving] = appState.selectedThreads
            }
            // 协调器的引用在这里就绪，不依赖列表有没有内容（空邮箱时 list 不会被求值）
            rows.model = model
            rows.appState = appState
            model.bind(to: mailStore)
            model.configure(accounts: searchAccounts, labelID: appState.selection?.labelID ?? "",
                            conversation: conversationView, filter: readFilter,
                            search: debouncedSearch, searchScope: searchScope)
            // 垃圾邮件/废纸篓不在账户级拉取的返回范围内，第一次点进去才去要
            if let selection = appState.selection {
                Task { await ensureSpecialMailbox(selection) }
            }
            // 换了地方看，右栏里还开着的那封若不在新列表里，就一起收掉：
            // 列表里找不到它、右栏却还显示着，会让人以为它就在这个邮箱里。
            // 同时在两个邮箱里的（比如既在收件箱又加了星标）照旧留着；
            // 一封都留不住时，才换成上次离开这个邮箱时看的那封（若它还在）。
            let visible = Set(model.summaries.map(\.key))
            var kept = appState.selectedThreads.filter { visible.contains($0) }
            if kept.isEmpty, switchedMailbox, let arriving = new.selection,
               let remembered = rememberedSelections[arriving] {
                kept = remembered.filter { visible.contains($0) }
            }
            if kept != appState.selectedThreads {
                appState.selectedThreads = kept
            }
        }
        .task(id: appState.activeAccounts.map(\.id)) {
            let ids = appState.activeAccounts.map(\.id)
            // 先恢复磁盘上的池子，不联网
            await mailStore.restore(accounts: ids)
            if didColdStart {
                // 切分组带进来的新账号：它还没有自己的「冷启动」，补一次
                for id in ids where mailStore.isEmpty(account: id) {
                    await MailRefresh.account(id, labels: labelStore, mail: mailStore)
                }
            } else {
                didColdStart = true
                await MailRefresh.accounts(ids, labels: labelStore, mail: mailStore)
            }
            isFirstLoad = false
        }
        // 输入防抖：真正参与重算的是 debouncedSearch
        .task(id: searchText) {
            if searchText.isEmpty {
                debouncedSearch = ""
                return
            }
            try? await Task.sleep(for: Self.searchDebounce)
            guard !Task.isCancelled else { return }
            debouncedSearch = searchText
        }
        // 「编辑 → 搜索邮件」（⌘F）
        .onChange(of: appState.searchFocusRequest) { _, _ in
            searchFocused = true
        }
        // 「所有账号」要搜到分组之外的账号，它们的池子未必恢复过（列表那条 task
        // 只管当前分组）。恢复是纯读盘，且对已经在内存里的账号是空操作。
        .task(id: searchScopeRaw) {
            guard case .all = searchScope else { return }
            await mailStore.restore(accounts: appState.accounts.map(\.id))
        }
        // 换邮箱就把搜索词丢掉：搜索是一次性的动作，而点侧栏是「换个地方看」。
        // 留着上一次的词，新邮箱看起来会是空的，而空的原因藏在上面那个小框里。
        .onChange(of: appState.selection) { _, _ in
            if appState.selection?.labelID != "INBOX" { appState.notificationTarget = nil }
            guard !searchText.isEmpty else { return }
            clearSearch()
        }
        .onChange(of: conversationView) { _, _ in
            // 两种模式的行 id 语义不同（threadId ↔ messageId），旧选择必须清空
            appState.selectedThreads = []
            appState.selectedInfos = []
        }
        // 详情栏点「删除」：由列表执行，顺带自动选中下一封
        .onChange(of: appState.trashRequest) { _, request in
            guard let request else { return }
            rows.performTrash([SelectedThread(accountID: request.account, threadID: request.id)])
        }
        // 双击某一行：开一扇独立窗口。同一封邮件再双击时，SwiftUI 认窗口值，
        // 会把已经开着的那扇拿到前台，而不是叠一扇新的。
        .onChange(of: appState.detachRequest) { _, request in
            guard let request else { return }
            openWindow(id: MessageWindow.id,
                       value: SelectedThread(accountID: request.account, threadID: request.id))
        }
        // 右键「查看原始邮件」：和上面开独立窗口一个路数，openWindow 只有视图里够得着
        .onChange(of: appState.rawSourceRequest) { _, request in
            guard let request else { return }
            openWindow(id: RawSourceWindow.id,
                       value: RawSourceTarget(accountID: request.account, messageID: request.id))
        }
        .onChange(of: appState.notificationTarget, initial: true) { _, target in
            guard target != nil else { return }
            searchText = ""
            debouncedSearch = ""
            readFilterRaw = ReadFilter.all.rawValue
            revealNotification()
        }
        .onChange(of: model.summariesVersion) { _, _ in
            revealNotification()
            // 同步、过滤或单独归档可能改变组内成员。不能让旧工具栏继续操作已离组的邮件。
            let obsolete = appState.selectedThreads.filter { key in
                key.copies != nil && !model.summaries.contains { $0.key == key }
            }
            if !obsolete.isEmpty { appState.selectedThreads.subtract(obsolete) }
        }
        .onChange(of: appState.selectedThreads) { _, sel in
            // 摘要只有多选的叠加卡片用得上。只选一封时不去算、也不往 appState 里写：
            // 写一次就是全窗口所有订阅它的视图再重跑一遍，而单选正是点得最勤的时候。
            guard sel.count > 1 else {
                if !appState.selectedInfos.isEmpty {
                    Task { @MainActor in appState.selectedInfos = [] }
                }
                return
            }
            // 同步选中项摘要（供右栏多选叠加卡片），保持列表顺序。
            // 必须推迟一拍再写回：这里仍处在 NSTableView 的选择回调里，
            // 同步改 appState 会让 List 在 delegate 内部重建（AppKit 会报 reentrant 警告），
            // 表现为点一下邮件整个界面闪一下。
            let infos = model.summaries
                .filter { sel.contains($0.key) }
                .map { SelectedThreadInfo(accountID: $0.accountID, threadID: $0.id,
                                          from: $0.from, subject: $0.subject, date: $0.date) }
            Task { @MainActor in appState.selectedInfos = infos }
        }
    }

    private func revealNotification() {
        guard let target = appState.notificationTarget, readFilter == .all,
              model.filter == .all, !model.isSearching, model.labelID == "INBOX" else { return }
        guard model.reveal(target) else { return }
        appState.notificationTarget = nil
        appState.selectedThreads = [target]
        scrollTarget = target
    }

    /// 新写一封信，发件人按 `AppState.composeAccount` 的规则挑（与菜单栏 ⌘N 同一套）。
    private func newMail() {
        guard let account = appState.composeAccount else { return }
        openWindow(id: ComposeWindow.id, value: ComposeStore.shared.newMail(from: account))
    }

    // MARK: - 面板头

    private var panelHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(appState.selection?.labelName ?? "收件箱")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                searchCount
                scopeMenu
                filterMenu
                // 这里不放刷新按钮：自动刷新有定时器，手动刷新在侧栏「智能邮箱」卡头和各账号头像上，
                // 而「正在联网」由窗口底部的活动栏统一交代。
                Button { newMail() } label: {
                    Image(systemName: "square.and.pencil")
                }
                .help("新邮件（⌘N）")
                .disabled(appState.composeAccount == nil)
            }
            .buttonStyle(.borderless)
            .padding(.top, 4)
            // 边栏收起时这一栏顶到窗口最左，三个圆点会压在面板头上，标题往右让开它们
            .padding(.leading, appState.sidebarHidden ? 62 : 0)
            searchField
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// 搜索框（纯本地，不发任何请求）。
    ///
    /// 自己画一个 TextField，不再用 `.searchable`：那个只能落在工具栏里，而工具栏已经藏了。
    /// 放在普通视图里也没有当年工具栏里塞 NSView 那个 endEditing 死循环的问题。
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索邮件", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onExitCommand { clearSearch(); searchFocused = false }
            if !searchText.isEmpty {
                Button { clearSearch() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary.opacity(0.7))
        )
        .disabled(appState.selection == nil)
    }

    // MARK: - 主体

    @ViewBuilder
    private var content: some View {
        if appState.selection == nil {
            ContentUnavailableView("未选择邮箱", systemImage: "tray")
        } else if model.summaries.isEmpty && isFirstLoad {
            ProgressView("加载中…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.summaries.isEmpty && !debouncedSearch.isEmpty {
            ContentUnavailableView {
                Label("没有找到匹配的邮件", systemImage: "magnifyingglass")
            } description: {
                Text(searchEmptyHint)
            }
        } else if model.summaries.isEmpty {
            ContentUnavailableView {
                Label(emptyTitle, systemImage: readFilter == .all ? "tray" : "line.3.horizontal.decrease.circle")
            } description: {
                Text(emptyHint)
            }
        } else {
            ScrollViewReader { proxy in
                list.onChange(of: scrollTarget, initial: true) { _, target in
                    guard let target, let row = rows.rowItems().first(where: { $0.summary.key == target }) else { return }
                    proxy.scrollTo(row.id, anchor: .center)
                    scrollTarget = nil
                }
            }
        }
    }

    // MARK: - 搜索框（窗口右上角，纯本地，不发任何请求）

    /// 搜索范围。做成下拉而不是摊开的范围条：账号一多，摊开就把中栏顶出去了。
    ///
    /// 只在搜着的时候出现——不搜的时候它没有意义，白占工具栏。
    @ViewBuilder
    private var scopeMenu: some View {
        if !debouncedSearch.isEmpty {
            Menu {
                Picker("搜索范围", selection: searchScopeBinding) {
                    Text("当前邮箱").tag(SearchScope.mailbox)
                    Divider()
                    ForEach(scopeAccounts) { account in
                        Text(account.displayName).tag(SearchScope.account(account.id))
                    }
                    // 只有一个账号时，「所有账号」和它自己是同一件事，不必多摆一档
                    if appState.accounts.count > 1 {
                        Divider()
                        Text("所有账号").tag(SearchScope.all)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(scopeTitle)
                    .lineLimit(1)
                    // 账号那档是邮箱地址，掐中间：两头都是认人的地方
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 150)
            .help("搜索范围：\(scopeTitle)")
        }
    }

    /// 当前范围叫什么（下拉按钮上显示的那行字）。
    private var scopeTitle: String {
        switch searchScope {
        case .mailbox: return "当前邮箱"
        case .account(let id): return appState.accounts.first { $0.id == id }?.displayName ?? id
        case .all: return "所有账号"
        }
    }

    /// 搜到几条。摆在搜索框左边，只在搜着的时候出现。
    @ViewBuilder
    private var searchCount: some View {
        if !debouncedSearch.isEmpty {
            Text(model.summaries.isEmpty ? "没有结果" : "\(model.summaries.count) 个结果")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func clearSearch() {
        searchText = ""
        debouncedSearch = ""
    }

    /// 搜不到时把话说清楚：搜索范围本来就只有本地那一段。
    private var searchEmptyHint: String {
        var lines = ["搜的是本地已同步的邮件，只看发件人、主题和摘要——正文不参与。",
                     "可以用 from: subject: is:unread is:starred has:attachment 限定，"
                     + "多个条件是「且」，带空格的短语加引号。"]
        switch searchScope {
        case .mailbox:
            lines.append("把范围换成某个账号，可以搜遍它的全部邮件，不再受当前邮箱限制。")
        case .account(let id):
            let name = appState.accounts.first { $0.id == id }?.displayName ?? id
            if appState.accounts.count > 1 {
                lines.append("这一档只搜「\(name)」，换成「所有账号」可以搜得更宽。")
            }
        case .all:
            break
        }
        if let oldest = oldestBackfillDate {
            lines.append("本地有 \(DateText.fullDate(oldest)) 至今的邮件，更早的要在「设置 → 同步」里调大回溯范围。")
        }
        return lines.joined(separator: "\n")
    }

    private var list: some View {
        // 每次布局刷新协调器持有的引用（都是长期存活的对象，不会引起额外刷新）
        rows.model = model
        rows.appState = appState
        rows.updateLabelMap(labelMap)
        rows.noteLayout(summaries: model.summaries, selection: appState.selectedThreads)

        let selection = Binding<Set<SelectedThread>>(
            get: { appState.selectedThreads },
            set: { new in
                guard new != appState.selectedThreads else { return }
                if !new.isEmpty { appState.notificationTarget = nil }
                appState.selectedThreads = new
            }
        )
        return List(selection: selection) {
            ForEach(rows.rowItems()) { item in
                row(item.summary)
            }
            backfillFooter
        }
        .listStyle(.inset)
        // 列表自己的底色让掉，透出面板的玻璃
        .scrollContentBackground(.hidden)
        // 双击某行 → 独立窗口。装在列表上而不是行上，用的是表格自己的双击动作，
        // 单击选中因此毫发无伤，详见 ThreadListDoubleClick。
        .background(ThreadListDoubleClick(model: model))
        // 浮动批量条：用 overlay 不占布局空间，避免出现/消失时列表位移
        .overlay(alignment: .bottom) { batchBar }
        // 按删除键：删除所有选中的会话
        .onDeleteCommand {
            if !appState.selectedThreads.isEmpty {
                rows.performTrash(Array(appState.selectedThreads))
            }
        }
        // 按 ESC：取消选中
        .onExitCommand {
            if !appState.selectedThreads.isEmpty { appState.selectedThreads = [] }
        }
    }

    // MARK: - 单行（可拖入标签）

    private func row(_ summary: ThreadSummary) -> some View {
        // 传给行的必须全是可比较的值加一个稳定的引用；一旦混进闭包，
        // SwiftUI 每次改选中都会重建整行并重新注册拖放，触发 NSTableView 重入。
        ThreadListRow(
            summary: summary,
            labelMap: rows.labelMap,
            accountBadge: badge(for: summary),
            avatarReloadToken: appState.avatarReloadToken,
            affinity: rows.labelDropAffinity(summary),
            isDropTarget: rows.dropTargetKey == summary.key,
            placement: rows.placement(summary)
        )
        // 登记这一行的位置：多选叠加卡片要从这儿起飞、飞回这儿来
        .background(ThreadRowFrameReporter(key: summary.key))
        .tag(summary.key)
        .listRowBackground(dropRowBackground(summary))
        .listRowSeparator(.hidden)
        .overlay(alignment: .bottom) {
            if summary.endsListGroup {
                Divider().padding(.leading, 16).allowsHitTesting(false)
            }
        }
    }

    /// 可放置的行给浅色底，鼠标悬停其上时加深；非拖拽态返回 nil 以保留系统的选中高亮。
    private func dropRowBackground(_ summary: ThreadSummary) -> Color? {
        guard rows.labelDropAffinity(summary) == .enabled else { return nil }
        return rows.dropTargetKey == summary.key
            ? Color.accentColor.opacity(0.32)
            : Color.accentColor.opacity(0.15)
    }

    // MARK: - 过滤器（主按钮切换未读/全部，右侧箭头展开三档）

    private var filterMenu: some View {
        Menu {
            Picker("过滤", selection: $readFilterRaw) {
                ForEach(ReadFilter.allCases) { f in
                    Label(f.title, systemImage: f.systemImage).tag(f.rawValue)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: readFilter == .all
                  ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
        } primaryAction: {
            // 点主按钮：在「仅未读」和「全部」之间来回切
            readFilterRaw = (readFilter == .unread ? ReadFilter.all : .unread).rawValue
        }
        .menuIndicator(.visible)
        .help(readFilter == .all ? "只看未读" : "过滤：\(readFilter.title)")
        .disabled(appState.selection == nil)
    }

    private var emptyTitle: String {
        switch readFilter {
        case .all: return conversationView ? "没有会话" : "没有邮件"
        case .unread: return "没有未读邮件"
        case .read: return "没有已读邮件"
        }
    }

    /// 空列表时说明原因：回溯范围之外的邮件本来就不在本地。
    private var emptyHint: String {
        guard readFilter == .all else { return "换个过滤条件看看" }
        guard let oldest = oldestBackfillDate else { return "这个邮箱在已同步的邮件里一封都没有" }
        return "已同步 \(DateText.fullDate(oldest)) 至今的邮件，这个邮箱在这个范围里没有内容。要看更早的，在「设置 → 同步」里调大回溯范围。"
    }

    /// 列表底部标出回溯到哪儿了——到底就是到底，不再往下自动加载。
    @ViewBuilder
    private var backfillFooter: some View {
        if !model.summaries.isEmpty, let oldest = oldestBackfillDate {
            HStack {
                Spacer()
                Text("已回溯至 \(DateText.fullDate(oldest))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.vertical, 6)
            .listRowSeparator(.hidden)
            .selectionDisabled()
        }
    }

    /// 当前视图涉及的账号里，回溯得最浅的那个（多账号聚合时，短板决定了能看到多早）。
    private var oldestBackfillDate: Date? {
        searchAccounts.compactMap { mailStore.oldestDate(account: $0) }.max()
    }

    /// 垃圾邮件 / 废纸篓：Gmail 的列表接口默认不返回，第一次点进去时单独拉一次。
    private func ensureSpecialMailbox(_ selection: MailboxSelection) async {
        guard MailboxQuery.needsExplicitFetch(labelID: selection.labelID) else { return }
        for account in selectionAccounts {
            await mailStore.ensureMailbox(account: account, labelID: selection.labelID)
        }
    }

    // MARK: - 批量操作条（贴列表顶部）

    @ViewBuilder
    private var batchBar: some View {
        if appState.selectedThreads.count >= 2 {
            let sel = appState.selectedThreads.concreteThreads
            let placements = selectionPlacements
            HStack(spacing: 14) {
                Text("已选 \(sel.count) 封").font(.callout).foregroundStyle(.secondary)
                if placements.contains(where: \.canTrash) {
                    Button { rows.performTrash(sel) } label: { Image(systemName: "trash") }
                        .help("删除所选（⌘⌫）").keyboardShortcut(.delete, modifiers: .command)
                }
                if placements.contains(where: \.canArchive) {
                    Button { rows.performArchive(sel) } label: { Image(systemName: "archivebox") }.help("归档所选")
                }
                if placements.contains(where: \.canMoveToInbox) {
                    Button { rows.performMoveToInbox(sel) } label: {
                        Image(systemName: "tray.and.arrow.down")
                    }.help("把所选移回收件箱")
                }
                Button { rows.markRead(sel) } label: {
                    Image(systemName: "envelope.open")
                }.help("标记所选为已读")
                Button { rows.star(sel) } label: {
                    Image(systemName: "flag")
                }.help("给所选加旗标")
                Divider().frame(height: 14)
                Button("取消") { appState.selectedThreads = [] }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - 行操作

    /// 当前选中的这几封分别处在哪一态。
    ///
    /// 多选可以横跨三态（尤其在「所有邮件」里），所以批量条按并集摆按钮：
    /// 有一封还能删就摆删除，有一封还能归档就摆归档——按下去只作用于对得上的那部分，
    /// 筛选在 `ThreadRowCoordinator` 里做。
    private var selectionPlacements: Set<MailPlacement> {
        Set(appState.selectedThreads.concreteThreads.map { model.placement(of: $0) })
    }

    private func badge(for summary: ThreadSummary) -> Account? {
        guard summary.copies == nil else { return nil }
        return appState.accounts.first { $0.id == summary.accountID }
    }

    /// 重算列表的依据：邮箱选择 + 参与的账号 + 显示方式 + 过滤 + 搜索。全是本地计算。
    private struct ViewKey: Hashable {
        let selection: MailboxSelection?
        let accounts: [String]
        let conversation: Bool
        let filter: String
        let search: String
        let scope: String
    }

    private var viewKey: ViewKey {
        ViewKey(selection: appState.selection, accounts: searchAccounts,
                conversation: conversationView, filter: readFilterRaw,
                search: debouncedSearch, scope: searchScopeRaw)
    }
}

/// 列表行的外壳。
///
/// 字段刻意全部是可比较的值 + 一个长期存活的协调器引用，没有任何闭包：
/// 这样点击换选中时，SwiftUI 比较下来发现行没变就整行跳过，不会重建行内容、
/// 重新注册拖放 —— 那件事若发生在 NSTableView 的选择回调里，AppKit 会报 reentrant 警告，
/// 用户看到的就是「点一封邮件整个界面刷新一下」。
private struct ThreadListRow: View {
    let summary: ThreadSummary
    let labelMap: [String: GmailLabel]
    let accountBadge: Account?
    let avatarReloadToken: Int
    let affinity: DropAffinity
    let isDropTarget: Bool
    /// 这一行在收件箱、归档，还是废纸篓——滑动和右键里摆哪几个动作全看它。
    let placement: MailPlacement

    /// 静态访问，不作为字段存起来：字段里一旦有引用，行上的 modifier 就无法被判定为「没变」。
    private var rows: ThreadRowCoordinator { .shared }

    /// body 的顶层必须恒为「一个视图」，分支只能藏在容器里面。
    ///
    /// List 每次更新都要先数清楚一共多少行、各是什么 id。行的类型里只要顶层带着
    /// `if/else`，SwiftUI 就没法从类型上看出「一条数据恰好一行」，只能把**每一行**
    /// 都实例化出来数——不是屏幕上那二十来行，是整张列表，连同每行的右键菜单。
    /// 一千多行的邮箱里，标一封已读、切一次邮箱，都要为此把一千多个 body 跑一遍。
    /// 套进 ZStack 之后顶层是个确定的单视图，看不见的行就不再被碰。
    ///
    /// 滑动动作是写给 List 的行属性，得留在容器外面，挂在里面 List 看不到。
    var body: some View {
        ZStack {
            let base = ThreadRow(summary: summary, labelMap: labelMap,
                                 accountBadge: accountBadge, avatarReloadToken: avatarReloadToken)
                .opacity(affinity.dimmed ? 0.35 : 1)
                .animation(.easeOut(duration: 0.15), value: affinity.dimmed)

            // 放置区只在真的拖着标签时才挂。onDrop 的闭包无法被 SwiftUI 判定为「没变」，
            // 常挂着会让每次改选中都重新注册一次放置区 —— 那正是 NSTableView 重入的来源。
            // 平时不挂既省掉重入，也让不可放置的行直接显示禁止光标。
            if affinity == .enabled {
                base.onDrop(of: [.mgmailLabel], isTargeted: Binding(
                    get: { isDropTarget },
                    set: { ThreadRowCoordinator.shared.setDropTarget($0, key: summary.key) }
                )) { ThreadRowCoordinator.shared.acceptLabelDrop($0, on: summary) }
            } else {
                base
            }
        }
        .contextMenu { menu }
        // 右滑：标记已读/未读、旗标；左滑：归档、删除（纯图标）
        .swipeActions(edge: .leading, allowsFullSwipe: true) { leadingSwipe }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) { trailingSwipe }
    }

    @ViewBuilder
    private var leadingSwipe: some View {
        Button { rows.toggleUnread(summary) } label: {
            Image(systemName: summary.isUnread ? "envelope.open" : "envelope")
        }.tint(.blue)
        Button { rows.toggleStar(summary) } label: {
            Image(systemName: summary.isStarred ? "flag.slash" : "flag")
        }.tint(.orange)
    }

    private var placements: Set<MailPlacement> {
        guard let copies = summary.copies else { return [placement] }
        return Set(copies.map { rows.model.placement(of: $0) })
    }

    private var commonMove: MailPlacement? {
        let states = placements
        if states.allSatisfy(\.canArchive) { return .inbox }
        if states.allSatisfy(\.canMoveToInbox) { return .archived }
        return nil
    }

    @ViewBuilder
    private var trailingSwipe: some View {
        if placements.allSatisfy(\.canTrash) {
            Button(role: .destructive) { rows.trash(summary) } label: {
                Image(systemName: "trash")
            }
        }
        if let move = commonMove {
            Button {
                if move.canArchive { rows.archive(summary) } else { rows.moveToInbox(summary) }
            } label: {
                Image(systemName: move.moveIcon)
            }.tint(.blue)
        }
    }

    @ViewBuilder
    private var menu: some View {
        let n = rows.targets(summary).count
        let suffix = n > 1 ? "（\(n) 封）" : ""
        // 双击是这个功能的主入口，但双击本身看不见，菜单里得留个能被发现的说法
        if summary.copies != nil {
            Button(summary.isExpanded ? "收起邮件" : "展开邮件") { rows.toggleGroup(summary.key) }
        } else {
            Button("在新窗口中打开") { rows.openInWindow(summary.key) }
            Button("查看原始邮件") { rows.showRawSource(summary) }
        }
        Divider()
        Button((summary.isUnread ? "标记为已读" : "标记为未读") + suffix) { rows.toggleUnread(summary) }
        Button((summary.isStarred ? "取消旗标" : "旗标") + suffix) { rows.toggleStar(summary) }
        if let move = commonMove {
            Button(move.moveTitle + suffix) {
                if move.canArchive { rows.archive(summary) } else { rows.moveToInbox(summary) }
            }
        }
        if summary.copies == nil && rows.targets(summary).allSatisfy({ $0.accountID == summary.accountID }) {
            labelSubmenu(suffix)
        }
        if placements.allSatisfy(\.canTrash) {
            Divider()
            Button("删除" + suffix, role: .destructive) { rows.trash(summary) }
        }
    }

    /// 右键里的标签子菜单：勾选即加、取消即去，一次一个请求。
    @ViewBuilder
    private func labelSubmenu(_ suffix: String) -> some View {
        // 按账号分好、排好序的现成拿来用：菜单内容是跟着行一起构造的，
        // 每行现筛现排一遍，一屏行就是几十次本地化排序
        let mine = rows.sortedLabels(account: summary.accountID)
        if !mine.isEmpty {
            Divider()
            Menu("标签" + suffix) {
                ForEach(mine) { label in
                    let on = summary.labelIds.contains(label.id)
                    Button {
                        rows.toggleLabel(label.id, on: summary, currentlyOn: on)
                    } label: {
                        Label(label.name, systemImage: on ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
        }
    }
}

private extension ThreadSummary {
    // 展开后仅在最后一份邮件下方画分隔线。
    var endsListGroup: Bool {
        if isChild, let position = similarPosition { return position.index == position.count }
        return !isExpanded
    }
}

/// 会话列表的单行（仿 Mail：发件人加粗、主题、摘要、时间、未读点）。
struct ThreadRow: View {
    let summary: ThreadSummary
    var labelMap: [String: GmailLabel] = [:]
    /// 单封与展开的子行使用各自的账号头像，汇总行使用叠放头像。
    var accountBadge: Account?
    var avatarReloadToken: Int = 0

    /// 该会话对应的用户标签（按名称排序，最多显示若干个）。
    private var labels: [GmailLabel] {
        summary.labelIds.compactMap { labelMap["\(summary.accountID)\t\($0)"] }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        if summary.isChild {
            HStack(spacing: 7) {
                if let accountBadge {
                    AccountAvatar(account: accountBadge, size: 18, reloadToken: avatarReloadToken)
                }
                Text(verbatim: summary.accountID)
                    .fontWeight(summary.isUnread ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                if summary.isUnread { Circle().fill(Color.accentColor).frame(width: 6, height: 6) }
                if summary.isStarred { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                if let position = summary.similarPosition {
                    Text("#\(position.index)").monospacedDigit().foregroundStyle(.secondary)
                }
                Text(DateText.listRow(summary.date)).foregroundStyle(.secondary)
            }
            .font(.caption)
            .padding(.leading, 32)
            .padding(.vertical, 5)
            .help(summary.accountID)
        } else {
            mailRow
        }
    }

    private var mailRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(summary.isUnread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(summary.from)
                        .fontWeight(summary.isUnread ? .bold : .regular)
                        .lineLimit(1)
                    if summary.messageCount > 1 {
                        Text("\(summary.messageCount)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Spacer()
                    Text(DateText.listRow(summary.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if summary.isStarred {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                    Text(summary.subject)
                        .fontWeight(summary.isUnread ? .semibold : .regular)
                        .lineLimit(1)
                    if summary.hasAttachment {
                        Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Group {
                    if let copies = summary.copies {
                        CopyDisclosure(summary: summary, copies: copies, reloadToken: avatarReloadToken)
                    } else {
                        HStack(spacing: 6) {
                            if let accountBadge {
                                AccountAvatar(account: accountBadge, size: 16, reloadToken: avatarReloadToken)
                            }
                            Text(verbatim: summary.accountID)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .foregroundStyle(.secondary)
                        .help(summary.accountID)
                    }
                }
                .font(.caption)
                .padding(.vertical, 2)
                if !summary.snippet.isEmpty {
                    Text(summary.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if !labels.isEmpty {
                    labelChips
                }
            }
        }
        .padding(.vertical, 8)
    }

    /// 标签 chip 行：最多显示 3 个，超出用 +N。
    private var labelChips: some View {
        let maxShown = 3
        let shown = labels.prefix(maxShown)
        let extra = labels.count - shown.count
        return HStack(spacing: 4) {
            ForEach(Array(shown)) { label in
                Text(label.name.split(separator: "/").last.map(String.init) ?? label.name)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill((label.uiColor ?? .secondary).opacity(0.9)))
                    .foregroundStyle(label.uiTextColor ?? .white)
            }
            if extra > 0 {
                Text("+\(extra)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 1)
    }

}

private struct CopyDisclosure: View {
    let summary: ThreadSummary
    let copies: [SelectedThread]
    let reloadToken: Int
    @EnvironmentObject private var appState: AppState
    @State private var hovered = false

    var body: some View {
        let ids = copies.map(\.accountID).reduce(into: [String]()) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }
        let accounts = ids.compactMap { id in appState.accounts.first { $0.id == id } }
        Button {
            ThreadRowCoordinator.shared.toggleGroup(summary.key)
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: -4) {
                    ForEach(accounts.prefix(3)) { account in
                        AccountAvatar(account: account, size: 16, reloadToken: reloadToken)
                            .overlay(Circle().stroke(.background, lineWidth: 1))
                    }
                }
                Text("\(ids.count) 个账号 · \(copies.count) 份")
                    .monospacedDigit().lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(summary.isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.15), value: summary.isExpanded)
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovered ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(ids.joined(separator: "\n"))
        .accessibilityLabel(summary.isExpanded ? "收起相似邮件" : "展开相似邮件")
        .accessibilityValue(ids.joined(separator: "、"))
    }
}
