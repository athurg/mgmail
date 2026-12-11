# Mgmail

多账户 Gmail 原生 macOS 客户端。UI 参考 Apple Mail 三栏布局，**通过 OAuth 2.0 + Gmail API** 操作邮件（不走 IMAP）。

- 技术栈：Swift 6 + SwiftUI + AppKit/WebKit，纯系统框架，零第三方依赖。
- 构建：Swift Package Manager（无需完整 Xcode）。
- 邮件翻译：在 macOS 15 及以上展开邮件后，点「翻译邮件」，即可使用 Apple Translation 在设备上翻译主题和正文。译文显示在原邮件版式中，可选择目标语言并随时切回原文。macOS 26.4 及以上优先使用高质量翻译策略，系统会根据设备和语言支持情况选择模型。首次使用某种语言时，系统可能提示下载语言模型。

## 构建与运行

```bash
Scripts/build_app.sh          # release 编译并打包成开发包 dist/Mgmail\ Dev.app
Scripts/build_app.sh run      # 打包后启动
Scripts/build_app.sh debug run # debug 编译并启动
```

也可直接 `swift build` / `swift run`；日后装了 Xcode 可 `open Package.swift`。

### 开发包与正式包

本机 `build_app.sh` 出的是**开发包**，CI / `Scripts/package_dist.sh` 出的是**正式包**。
两种包是两个不同的应用，可以同时跑、一眼分得清：

|            | 正式包                    | 开发包                        |
|------------|---------------------------|-------------------------------|
| 名字       | Mgmail                    | Mgmail Dev                    |
| bundle id  | `com.mgmail.app`          | `com.mgmail.app.dev`          |
| 图标       | 原图                      | 右下角橙色 DEV 角标           |
| 数据目录   | `…/Application Support/Mgmail` | `…/Application Support/Mgmail Dev` |
| 自动更新   | 有                        | 无                            |

分开的理由：bundle id 相同时 LaunchServices 把两个 .app 当成同一个应用，`open dist/Mgmail.app`
只会把 /Applications 里正在跑的那份切到前台，新二进制根本不加载；而两个进程共用一份
UserDefaults 和一个数据目录，同步位点互相踩，谁也说不清池子里是什么。

开发包**首次启动会从正式包克隆一份数据快照**（`App/DevSeed.swift`）：账号、令牌、邮件池、
同步位点、各项设置全带上，打开就能测，不必重新添加账号、重新回溯同步。APFS 上用 `clonefile`
整棵树克隆，瞬间完成、不额外占盘。之后两边各走各的，互不影响；重新打包也不动这份数据。

想换一份新快照、或者要个干净环境：

```bash
Scripts/dev_reset.sh          # 清掉开发包数据，下次启动重新从正式包克隆
Scripts/dev_reset.sh --empty  # 清掉，下次启动是空环境（只留 oauth_client.json）
```

应用靠 Info.plist 里的 `MgmailFlavor` 认自己是哪种包（`App/AppFlavor.swift`）；
`swift run` 直接跑的裸可执行文件没有 bundle，也按开发包算。

## 首次配置 Gmail 访问

GitHub Release 出的包内置了 OAuth 客户端，装好直接「添加账户」即可——前提是你的 Gmail
地址已被加进那个 Cloud 项目的 **Test users**（同意屏幕还在「测试」状态，没加的会被 Google 拒掉）。

内置的客户端来自 CI 的仓库变量（Actions Variables）`MGMAIL_OAUTH_CLIENT`（`oauth_client.json` 原文），**不进仓库**；
本机打包则读 `Resources/oauth_client.json`（已被 `.gitignore` 挡住），或用环境变量
`MGMAIL_OAUTH_CLIENT` / `MGMAIL_OAUTH_CLIENT_FILE` 指定。两样都没有就不内置。

想换成自己的客户端，或者手里的包没有内置，就照下面建一个，放进用户目录——那里的文件优先于内置的：

1. https://console.cloud.google.com/ → 新建项目。
2. 「API 和服务」→ 启用 **Gmail API**。
3. 「OAuth 同意屏幕」：User Type 选 **External**；scope 添加 `https://www.googleapis.com/auth/gmail.modify`；把你的 Gmail 地址加入 **Test users**。
4. 「凭据」→ 创建 OAuth 客户端 ID → 应用类型 **桌面应用** → 下载 JSON。
5. 把 JSON 重命名为 `oauth_client.json`，放到：
   `~/Library/Application Support/Mgmail/oauth_client.json`
6. 启动应用 → 「我已放好文件，重新检测」→「添加账户」→ 在浏览器完成授权。

> 注意：同意屏幕处于「测试」状态时，Google 的 refresh token 约 7 天过期，届时需重新登录。

## 功能（v1）

- 多账户 OAuth 登录（PKCE + 回环重定向，refresh token 存权限 0600 的本地文件）
- iCloud 私有账号备份：加密导出配置与 refresh token，导入预览与非破坏性合并（需 Apple iCloud 签名构建，见下文）
- 读取收件邮件：会话列表、正文（WKWebView，默认拦截远程内容）、附件下载；信头按需显示收件人 / 抄送 / 密送（有才显示，右栏点一下摊开长名单）
- 标签管理：加/去标签、已读未读、加星标、归档、新建/改名/删除标签
- 写邮件：撰写（⌘N）、回复 / 全部回复 / 转发（⌘R、⇧⌘R、⇧⌘F）、抄送密送、附件、存草稿
- 本地搜索（⌘F）：在已同步的邮件里按发件人 / 主题 / 摘要搜，支持 `from:` `is:unread` 这类限定词
- 查看原始邮件：右键任意一封 → 拆好的头字段 + 一字不改的报文原文，可拷贝、存成 `.eml`
- 长截图与导出：单封邮件预览、可选主题 / 邮件头 / 窗口轮廓及本次截图的远程图片开关，支持复制图片、导出 PNG（超长自动支持缩放或分图）与矢量 PDF
- 新邮件通知：系统横幅 + Dock 未读角标，可按账号和邮件类别筛
- 自动更新：从 GitHub Release 比对版本，一键下载、替换、重启；正式版 / 开发版两个渠道

## iCloud 私有账号备份

入口：**设置 → 备份**。两台 Mac 必须登录同一个 Apple ID、开启 iCloud Drive，
并运行被授权访问同一个 iCloud 容器的 Mgmail 构建。

- 导出：输入并确认至少 12 字符的备份密码，点「加密导出到 iCloud」。每次创建独立快照，
  不覆盖其它设备的备份；本地写入成功不代表系统已上传完成。
- 导入：刷新备份列表、选择快照、输入它的密码，点「预览合并」，确认后应用。
  未下载的快照会触发系统下载，稍后再次预览即可。
- 范围：账号显示名、备注、颜色、头像 URL、分组、账号通知静音项、有效 OAuth 客户端配置
  （包括应用内置的那份）与 refresh token。**不包含**邮件、头像图片缓存、同步位点和设备级偏好。
- 合并：邮箱忽略大小写去重；保留本机非空字段与已有令牌，只补缺失项；分组按 ID 或同名匹配，
  保留本机已有归属，避免账号同时进入多个分组。重复导入不会重复添加，不会删除本机账号。
  本机已有账号时，OAuth client ID 必须与备份一致，否则拒绝导入。
- 备份使用 PBKDF2-SHA256（600,000 次、随机盐）与 AES-256-GCM 加密；密码不保存、无法找回，
  也不会上传。令牌已被 Google 撤销或过期时，导入不能恢复授权，仍需重新登录。
  删除本机账号不会删除旧云端备份；需要彻底撤销访问时，请在 Google 账户中撤销授权。

### 启用真正的 iCloud 容器

默认 CI 的 ad-hoc 签名、普通自签名和 `swift run` **不能使用私有容器**，备份页会明确报错，
不会回退到公开 iCloud Drive 目录。必须先在 Apple Developer 后台为应用标识启用 iCloud /
iCloud Documents、关联容器，并生成匹配的 macOS 描述文件和代码签名证书。

1. 参考 `Resources/iCloud.entitlements.example`，创建本机 `Resources/iCloud.entitlements`，
   将 Team ID、应用标识、容器名和环境改成描述文件实际授权的值。
2. 正式包的应用标识是 `com.mgmail.app`，开发包是 `com.mgmail.app.dev`，各自需要匹配的
   描述文件和 entitlement。若要互相迁移，需授权同一个容器和兼容的环境；通常建议开发包用独立容器。
3. 配置后打包：

```bash
export MGMAIL_ICLOUD_CONTAINER="iCloud.com.mgmail.app"
export MGMAIL_SIGN_IDENTITY="Developer ID Application: Your Name (YOUR_TEAM_ID)"
export MGMAIL_ICLOUD_ENTITLEMENTS="$PWD/Resources/iCloud.entitlements"
export MGMAIL_PROVISION_PROFILE="/absolute/path/to/Mgmail.provisionprofile"
bash Scripts/package_dist.sh
# 开发包则用 bash Scripts/build_app.sh，签名配置必须匹配 .dev 身份
```

脚本会嵌入描述文件、写入容器标识并携带 entitlement 签名；缺少配置时直接失败。
备份位于 ubiquity 容器根目录的 `AccountBackups/`，不在 `Documents/`，也不声明公开文档容器。
这是应用专属的同步位置，不是用来抵御本机用户或同一用户恶意进程的安全边界，敏感内容仍靠备份密码加密。

> 当前公开更新渠道仍分发 ad-hoc 包。iCloud 签名构建请关闭自动检查更新，不要用公开更新包替换，
> 否则会失去容器访问权限（备份不会因此被删除）。签名与公证仍需按你的分发方式配置。

本地自检：`bash Scripts/check_account_backup.sh`（仅用合成数据，不访问真实令牌或 iCloud）。
发布前还需用实际签名包在两台 Mac 上验证：导出、等待上传、发现远端快照、下载、
错误密码、合并确认、重复导入，以及退出 iCloud / 断网时的错误提示。

## 写邮件

每封信一个独立窗口，可以同时开几封。发件人默认取当前在看的那个账号，多账户时能改。
回复带引用原文，并接进原会话（`In-Reply-To` / `References` 加 Gmail 的 `threadId`）；
转发不接——那本来就是另起一串。

- **正文是纯文本编辑**，但发出去的是 `text/plain` + `text/html` 两份：纯文本保底，
  HTML 让换行和引用块在主流客户端里显示得体。富文本编辑留待以后。
- **附件上限 3.5MB**（原始字节）。Gmail 的 JSON 简单上传限整封报文 5MB，base64 会
  撑大三分之一，所以留出余量；超了在附件栏直接标出来。大附件要走 resumable upload。
- **权限**：`gmail.modify` 已含发送权限，不必额外申请 scope。

## 自检

六套自检，都独立编译即可运行：

```bash
Scripts/check_mime.sh       # 报文拼装
Scripts/check_mailbox.sh    # 邮箱归属判断
Scripts/check_search.sh     # 本地搜索的解析与匹配
Scripts/check_rawsource.sh  # 邮件原文的拆解
Scripts/check_settings.sh   # settings.json 的读取与从 UserDefaults 搬家
Scripts/check_export.sh     # 长截图的文件名清理、PNG 缩放与分段规划
bash Scripts/check_account_backup.sh # 账号备份加密、校验与智能合并
```

盯的都是那些**本地看着没错、事后才发现不对**的地方。

`check_mime.sh`（`Compose/MimeBuilder.swift`）——中文主题的 RFC 2047 编码、
长主题切成多个 encoded-word 且不切断汉字、`"Doe, John" <j@d.com>` 里的逗号不被拆成
两个收件人、`text/html` 必须排在 `text/plain` 之后、`References` 链不重复追加、
中文附件名的 RFC 2231、行尾一律 CRLF 没有裸 LF。拼错了不会当场报错，
是对方收到乱码时才发现。

`check_mailbox.sh`（`Gmail/Mailbox.swift`）——各个邮箱收哪些信。要害在于删除和
标记垃圾在 Gmail 里只是加个标签，`SENT`、`STARRED`、用户标签一个都不会掉：
不把它们排除掉，删过的已发送邮件就会一直赖在「已发送」里，和 Gmail 网页版对不上。

`check_search.sh`（`Gmail/MailSearch.swift`）——搜索词怎么解析、怎么匹配。盯的是那些
「搜不到但不报错」的地方：`from:` 才打了一半就把列表清空、中文输入法的全角冒号不认、
带冒号的网址被当成限定词、显示名挡住了发件人地址、全角字母搜不到半角原文。
搜索出了错没有任何提示，只会让人以为邮件丢了。

`check_rawsource.sh`（`Gmail/RawSource.swift`）——报文原文怎么拆。盯的是「屏幕上看着
像那么回事、其实读错了」的地方：CRLF 在 Swift 里是**一个**字符，按 `"\n"` 切的话整个
头部会连成一条；折行不展开就少半条 `Received`；encoded-word 不解开中文主题就是一串
base64，相邻两个词之间的空白不吞掉则每隔几个字多个空格；非 UTF-8 的报文解不开不能
整封空白。看原文的场合（查退信、查发件人是不是伪造的）恰恰最经不起看错。

`check_settings.sh`（`App/SettingsStore.swift`）——`settings.json` 怎么读、老配置怎么搬。
盯的是「升级之后设置悄悄被重置」的那几条路：老文件缺了新版本加的键、手改时某一层只写了
一个键、多了个认不得的键就整份解不开；从 UserDefaults 搬过来时把「没设过」和「特意关掉」
混为一谈、顺手删了不归它管的界面状态。这些都不报错，只会让人以为设置丢了。

> 它们不是 `swift test`。本项目按设计不依赖完整 Xcode，因而没有 XCTest 也没有
> swift-testing 可用；这几个脚本用 `swiftc` 把检查文件连同被检查的几个源文件编出来跑，
> 是真跑断言，只是没有测试框架的报告格式。日后装了 Xcode 可以改回 XCTest。

## 数据与刷新

邮件数据按**账户**组织成一个本地池（`MailStore`），侧栏里各个邮箱、标签、分类都只是
对这个池子的本地过滤——切换邮箱不发任何网络请求。

这么组织是因为取数的源头本来就是账户级的：`users.history.list` 返回整个账户的变化，
`users.labels.list` 返回整个账户的标签，而「在哪个邮箱、读没读、有没有星标」在 Gmail
里全都是每封邮件 `labelIds` 上的值，不是独立的属性。

读取邮件时的联网只发生在四个时刻：**冷启动**、**定时（60 秒）**、**睡眠唤醒之后**、
**手动点刷新**（侧栏账号行上的按钮）。每次都是同样两步——先 `labels.list` 拉标签定义，
再 `history.list` 同步邮件变化。history 已经带回了变动的标签，本地按增删应用即可，
不必逐封回头去问。

定时那一档覆盖**全部账号**，不只当前分组——分组是看的方式，不是收信的范围，
分组外的账号来了信同样要能发现（否则新邮件通知就有洞）。定时器因此挂在应用上而不是
列表视图上：macOS 关掉最后一个窗口进程仍在，定时器不该跟着窗口一起没。

此外**发信或存草稿之后**也会立刻催一次该账号的同步：那封信是 Gmail 服务端生成的，
不主动问一次，本地池子要等到下一次定时刷新才知道「已发送」里多了东西。

- **回溯范围**：每个账户从新往旧拉，到「最多邮件数」或「最多时间」为止（设置 → 同步）。
  范围之外的邮件不在本地，所以已发送、冷门标签这类邮箱可能是空的——这是预期行为。
- **垃圾邮件 / 废纸篓**：Gmail 的列表接口默认不返回，只在第一次点进去时单独拉。
- **正文**：不可变，所以一封邮件（或一串会话）只拉一次，之后永远走磁盘缓存。
- **本地操作**：先改池子让界面立刻响应，再发请求，失败了才回头拿服务器状态纠正。
- **收件箱对账**：每 6 小时拿服务器的收件箱跟本地核一遍，对不上的重取信头。
  上面每条线都不回头（回溯翻过的页不重来，增量只认位点之后的变化），漏掉一封
  本来就是永久的；对账是唯一那条认账的路，代价是一次只回 id 的 list。

另外，取信头时个别失败的、以及增量报告了变动但池子里还没有的邮件，都会记进账户的
「欠账」清单，每轮同步补取一批——这两种邮件同样没有别的机会再被拉到。

## 搜索

搜索是**纯本地**的：邮件都在账户池里，搜索不过是对同一份数据的又一层过滤，
和切换邮箱一样，一个网络请求都不发。搜索框在窗口右上角（⌘F 直接把光标送进去，
ESC 清掉）。

搜的范围是**已经同步到本地的那些邮件**，字段只有**发件人（名字和地址）、主题、摘要**。

> 正文刻意不参与。正文是「打开过或预取过才在磁盘上」的（见「数据与刷新」），
> 拿它当搜索范围，结果会随「碰巧读过哪几封」变化——一个时灵时不灵的搜索比没有更坏。

- **范围**：搜索时工具栏上多一个范围下拉——**当前邮箱**（默认）、**各个账号**
  （当前分组里的，按名字列出）、**所有账号**。选账号那档不再受选中的邮箱限制，
  搜的是那个账号的全部邮件，垃圾邮件与废纸篓除外，和「所有邮件」邮箱一个规矩。
  中间那档指名道姓而不是含糊的「当前账号」：搜起来之后列表里什么账号的信都有，
  「当前」是谁就没人说得清了，而那正是选范围时最该确定的事。做成下拉也是同理——
  账号一多，摊开的范围条就把中栏顶出去了。
  「所有账号」不看分组：分组是看的方式，而要找一封不知道在哪的信时，它不该是墙。
  跨账号的结果每行标出来源账号，否则看到的人会以为都是当前账号的。
  搜不到时空白页会提示怎么放宽、写清能用哪些限定词，以及本地回溯到了哪一天。
- **限定词**：`from:` `subject:` `is:unread` `is:read` `is:starred` `has:attachment`，
  多个条件之间是「且」，可以和裸词混用。带空格的短语加引号（`subject:"周会 纪要"`）。
  中文输入法下的全角冒号和全角引号同样认，`发件人：` `主题：` 也认。
- **认不出的限定词按字面量搜**：`https://a.cn` 里的冒号不会被当成限定词——
  否则搜个网址会一封都搜不到，而且看不出为什么。
- 大小写、变音符号、全半角都不计较：搜 `jose` 找得到 `José`，搜 `Ｑ３` 找得到 `Q3`。
- 会话模式下按整串算：串里有一封命中，整串就是一条结果。
- 换邮箱会清掉搜索词——搜索是一次性的动作，留着它只会让新邮箱看起来是空的。

## 新邮件通知

新邮件从哪来是确定的：`history.list` 里的 `messagesAdded`。回溯拉取走的是另一条线，
所以首次同步几百封邮件不会变成几百条通知——这不是额外加的判断，是两条路径本来就分开。

**没有走 Gmail 的推送（`users.watch` + Pub/Sub）**，还是 60 秒轮询。推送要求一个公网
HTTPS 端点或 Pub/Sub pull 订阅，桌面应用两样都没有，用户得自己在 GCP 里建 topic、建
订阅、授权推送服务账号，还要每 7 天续订一次 `watch`——配置门槛会从现在的六步涨到十几步。
而空的 `history.list` 只有几百字节、2 个配额单位，每天 1440 次连限额的零头都算不上。
这笔账不划算。

哪些邮件会弹：**躺在收件箱里的未读来信**。自己发出的信、刚存的草稿、被判为垃圾的、
已进废纸篓的都不算——它们在 `messagesAdded` 里同样是「新增的邮件」，得靠标签筛掉，
而标签要等信头取回来才有，所以判断做在取完 metadata 之后。

- **攒一小会儿再报**：最后一封新邮件到达后再等 0.6 秒，期间来的并成一批。三封以内逐条
  报，超过就报个总数（「27 封新邮件」）——关了一夜再打开正是这个场面，逐条弹是灾难。
- **只通知主要邮件**（默认开）：推广、社交、论坛不弹。「更新」不在其列——订单确认、
  验证码、服务告警都落在那一类。
- **Dock 角标**：所有账号收件箱的未读总数，不随分组变化。它不依赖通知权限，
  所以拒绝了通知授权时这一半仍然能用。
- **点通知**跳到那封邮件；账号在当前分组之外时先回到「全部」，否则跳过去也看不见。
  主窗口已经关掉的话会重新开一个。
- **按账号**可以单独关（设置 → 通知）。关掉的账号既不弹通知，也不计入角标。

> **通知要求 app 已签名**。`Scripts/build_app.sh` 找不到签名证书时会警告——未签名的
> bundle 拿不到稳定的通知身份。直接 `swift run` 跑的裸可执行文件更是没有 bundle，
> 通知在那种跑法下整个关闭（不会崩，设置页会说明原因）。

## 查看原始邮件

右键任意一封邮件（中栏列表、右栏卡片头、独立窗口的信头）→「查看原始邮件」，
开一扇窗看这封信投递进来时的那份 RFC 5322 报文。取的是 Gmail 的 `format=raw`，
**没有经过 Gmail 加工**：头字段一条不少、顺序不动、非 ASCII 还是编码态。

分两页看，因为两种用法本来就不同：

- **邮件头**：拆好的头字段表。折行展开成一条，encoded-word（`=?UTF-8?B?…?=`）解成中文，
  编码过的那几条把原样也摆在下面一行——解码是我们代劳的，出了岔子得能看见没解之前
  长什么样。同名头字段（一封信经过几跳就有几条 `Received`）一条都不合并、不去重，
  否则「这封信打哪儿来」就永远查不出来。
- **完整原文**：一字不改的整封报文，工具栏那个放大镜开系统查找栏（⌘F 被「搜索邮件」
  占着，到不了这扇窗）。

拷贝按当前这页给（在头那页给的就是那几条头），「存为 .eml」写的是**原始字节**而不是
屏幕上那份解码后的文本，存出来的文件别的邮件客户端能原样打开。

原文不进缓存：正文缓存那套是给天天要看的东西准备的，原文是偶尔查一次的，
每次现取反而省事，也保证看到的一定是服务器上现在那份。

## 网络活动日志

每一次网络往返都会记一条：**哪个账号**、**在做什么**（「检查新邮件」「获取邮件列表（收件箱）」
「下载附件」…）、方法与 URL、HTTP 状态码、耗时、响应字节数、重试次数、失败原因。

覆盖的是所有联网出口——Gmail 请求、批量请求、OAuth 令牌、头像下载，登记都在各自的
唯一出口里做，新加接口会自动出现在日志中。请求体一个字都不记（里面有 client secret
和 refresh token）。

- **底部活动栏**：有活动时窗口底部浮出一栏，说明此刻在替哪个账号做什么；闲下来自动收起。
  失败会在那儿停留几秒。
- **活动窗口**（窗口 → 活动，⌘0）：按账号、类别、关键词查，可只看失败；选中一行看完整请求。
- **磁盘日志**：`~/Library/Application Support/Mgmail/Logs/activity-YYYY-MM-DD.jsonl`，
  一行一条 JSON，保留 7 天。内存里只留最近 1000 条，更早的翻文件。

## 发布与自动更新

发布走 GitHub Actions（`.github/workflows/release.yml`），两条线：

- **推 `v*` tag** → 正式版。Release 名字就是 tag，说明是上一个 tag 到这一个之间的提交。
- **合并进 main** → 开发版。滚动覆盖的预发布 `main-latest`，每次合并整个删掉重建。

两条线跑的都是 `Scripts/package_dist.sh`：通用二进制（arm64 + x86_64）、ad-hoc 签名、
`Mgmail.zip`，外加一份 `manifest.json`（版本号、构建号、提交、SHA-256、下载地址、说明）。
版本号取最近的 tag，构建号是提交数——main 上每合并一个 PR 就加一，所以没打 tag 的
开发版之间也分得出先后。

> 构建必须在 macOS 上（`swift build` 出 Mach-O、`lipo`、`codesign`），所以用的是 GitHub
> 托管的 macOS 机，公开仓库免费；不是别的仓库惯用的自托管 Linux runner。

应用那边（`Update/`）读的是 manifest，不是 Releases API：固定地址一个 GET 就够，
不受匿名调用每小时 60 次的限额，校验和也顺带回来了。

- **什么时候查**：定时同步每一轮顺带问一次，按小时节流；菜单「Mgmail → 检查更新…」和
  设置页的按钮不节流，查完直接说结果。
- **渠道**（设置 → 更新）：**正式版**只跟 tag（`releases/latest/download/manifest.json`，
  GitHub 会跳过预发布）；**开发版**跟 `main-latest`，同时也看正式版那份，两份里版本高的算数。
  打了 tag 的提交本身也在 main 上，开发版理应是正式版的超集；而且 `main-latest` 是合并那一刻
  构建的，tag 还没打，写进去的版本号是上一个 tag 的——之后在同一提交上打的 tag 不会让它重建，
  只看它就会拿着 1.13.3（构建 49）查不到同一构建的正式版 1.13.4。
- **发现新版**：弹窗给出版本与说明，「下载并安装」「稍后」「跳过此版本」。稍后的这次启动
  不再提；跳过的记在磁盘上，定时检查以后不再提这个构建号，手动检查照样看得到。
- **下载与安装**：边下边算 SHA-256，对不上 manifest 就作废；`ditto` 解包、去隔离属性、
  核对包里的构建号；然后把正在运行的这份挪开、新包挪进来、旧包删掉，让一个 shell
  等本进程退出后 `open` 新包。下载完先问一次再重启——撰写窗口会跟着关，先存草稿。
- `swift run` 直接跑的裸可执行文件没有 bundle，无从替换，这整套功能在那种跑法下关闭。
  本机打包的开发包（`Mgmail Dev.app`）同样关闭：换成正式包就不是它自己了。
- 调试整条链路不必真发 Release：环境变量 `MGMAIL_UPDATE_MANIFEST_URL` 指到本地起的
  HTTP 服务上即可（`python3 -m http.server` 放一份 `manifest.json` 和 `Mgmail.zip`，
  manifest 里的 `url` 改成本地地址）。带着这个变量启动时开发包也会开启检查更新。
- 弹窗（有新版 / 已是最新 / 下载好了）挂在当前窗口上当 sheet，窗口在哪块屏它就在哪块屏；
  一个窗口都没开时才独立弹出，放到鼠标所在的屏幕上。这套出场规则在 `UI/ModalPresentation.swift`
  里（`ModalHost`），附件下载 / 存 .eml / 撰写添加附件的系统面板也走它——独立 `runModal()`
  的面板会落到带菜单栏的那块屏上，主窗口在副屏时看起来就是「点了没反应」。
- 设置窗口（⌘,）是独立窗口挂不成 sheet，而 SwiftUI 会记住它上次关在哪块屏。它每次出来时
  看一眼落在哪：不在正在用的那扇窗所在的屏上就挪过去、居中盖在那扇窗上，之后手动拖走不再管
  （`UI/FollowMainScreen.swift`）。

## 目录结构

```
Sources/MgmailApp/
  App/      应用入口与根状态
  Auth/     OAuth（PKCE / 回环服务器 / 令牌刷新 / 令牌存储）
  Gmail/    REST 客户端 / 账户邮件池 / 增量同步 / 数据模型 / MIME 解析 / 原文拆解 / 本地搜索
  Cache/    磁盘缓存、存储键、一次性布局迁移与回收
  Compose/  写邮件（报文拼装 / 撰写状态 / 引用原文）
  Accounts/ 账户模型与持久化
  Activity/ 网络活动日志（记录中枢 / 描述推断 / 磁盘日志）
  Notify/   新邮件通知（该不该弹 / 合并投递 / 授权状态 / 点击落点 / 设置页）
  Update/   自动更新（版本比较 / manifest / 检查与弹窗 / 下载校验替换重启 / 设置页）
  UI/       三栏界面、会话列表、正文渲染、撰写窗口、原文窗口、标签编辑、活动栏与活动窗口
Scripts/
  app_bundle.sh     两个打包脚本共用的：包身份（正式 / 开发）、版本号、Info.plist、图标
  build_app.sh      编译并打包开发包 dist/Mgmail Dev.app（本机开发用，Mgmail Dev 证书签名）
  package_dist.sh   打正式包：通用二进制 + ad-hoc 签名 + Mgmail.zip + manifest.json（CI 跑的就是它）
  make_icon.sh      从 SVG 生成 .icns；`dev` 出带角标的那份，`all` 两份都出
  dev_reset.sh      清掉开发包的数据，下次启动重新从正式包克隆（`--empty` 则是空环境）
  check_mime.sh     报文拼装自检（见「自检」）
  check_mailbox.sh  邮箱归属自检（见「自检」）
  check_search.sh   本地搜索自检（见「自检」）
  check_rawsource.sh 邮件原文拆解自检（见「自检」）
```

## 本地数据

都在 `~/Library/Application Support/Mgmail/` 下（开发包是 `Mgmail Dev/`，两边互不相干）：

```
settings.json              账号列表、分组、设置窗口里的各项（人能读能改，改之前先退出应用）
oauth_client.json          Google OAuth 客户端配置（可选，自己放的，优先于 .app 内置的）
tokens/<账号>.token        refresh token，权限 0600
avatars/<账号>.png         账号头像
Cache/<账号>/
  pool/     该账户的邮件池（列表数据的唯一来源）
  labels/   标签定义
  sync/     增量同步位点
  thread/   会话正文（不可变，拉一次就一直留着）
  message/  单封正文
  inline/   正文里的内联图片
Logs/                      网络活动日志，保留 7 天
updates/                   下载中的更新包，装完或下次启动就清掉
```

换机器时把整个目录拷过去就是全部配置和数据。不在这里的只有界面状态——栏宽、标签树展开到哪、
过滤器选了什么——它们留在 UserDefaults（`com.mgmail.app`），丢了也就是重新拖一下。
老版本的配置都存在 UserDefaults 里，升级后第一次启动时搬进 `settings.json`，搬完删掉老键
（`App/SettingsStore.swift`）。`settings.json` 解析不了时会挪成 `settings.broken-<时间>.json`、
按默认设置启动，改好了换回原名就回来了。

账号目录名是「邮箱去掉符号 + 地址摘要」，缀摘要是为了让 `a.b@x.com` 和
`a_b@x.com` 不会落到同一个路径上。旧布局在启动时由 `Cache/StorageMigration.swift`
一次性搬过去，那是模块化的一次性代码，不在日常读写路径上。

`thread/`、`message/`、`inline/` 会按「最后一次打开」回收（超过 200MB 或 120 天没碰过）。
`pool/`、`labels/`、`sync/` 不参与回收——那是同步位点和列表本身，丢了要重新全量拉。

> `tokens/` 里是**长期有效**的 refresh token，明文存放，靠文件权限保护。
> 这是相对钥匙串的一次明确降级（换来的是不再反复弹授权框），细节见 `Auth/TokenStore.swift`
> 的注释。拿到这个文件就等于拿到你的 Gmail 读写权限，不要直接上传或发送明文令牌。
> 跨设备迁移请使用「设置 → 备份」的密码加密备份，并妥善保管密码。
