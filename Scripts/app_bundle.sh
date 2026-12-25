#!/bin/bash
# 组装 .app 时两个打包脚本共用的那几步：身份是哪一种、版本号怎么算、Info.plist 长什么样、图标从哪来。
# 用法：在脚本里 `source Scripts/app_bundle.sh`，先 `set_flavor release|dev`，再调下面的函数。
#
# 抽出来是因为 Info.plist 曾经在两个脚本里各写一份，分发用的那份少了
# UTExportedTypeDeclarations（标签拖拽用的私有 UTI）和图标——同一份 plist 只有一处
# 才不会再漏。

EXECUTABLE="MgmailApp"

# 两种「身份」：正式包（分发、CI 出的）和开发包（本机 build_app.sh 出的）。
# 名字、bundle id、图标、数据目录全都分开，否则两个包同时跑起来既认不出谁是谁，
# 又共用同一份 UserDefaults、同一个 Application Support 目录，同步位点互相踩。
# bundle id 不同还有一层意思：LaunchServices 把两个 id 相同的 .app 当成同一个应用，
# `open dist/Mgmail.app` 会只把正在跑的 /Applications 那份切到前台，新二进制根本不加载。
#
# set_flavor release|dev
set_flavor() {
  FLAVOR="$1"
  case "$FLAVOR" in
    release)
      APP_NAME="Mgmail"
      BUNDLE_ID="com.mgmail.app"
      ICON_BASENAME="AppIcon"
      ;;
    dev)
      APP_NAME="Mgmail Dev"
      BUNDLE_ID="com.mgmail.app.dev"
      ICON_BASENAME="AppIconDev"
      ;;
    *) echo "未知 flavor: $FLAVOR（只认 release / dev）" >&2; exit 2 ;;
  esac
}

# 版本号取自最近的 git tag（形如 v1.2.3），没有 tag 就退回 0.0.0。
# 写死在脚本里的话，每次发版都得记得来改一次——而那件事一定会被忘掉。
app_version() {
  local raw
  raw="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || echo "")"
  raw="${raw#v}"
  echo "${raw:-0.0.0}"
}

# 构建号用提交数，保证同一版本的两次构建也能区分先后。
# 应用内检查更新也拿它比较：main 上每合并一个 PR 就加一，不必打 tag 也分得出新旧。
app_build() {
  git rev-list --count HEAD 2>/dev/null || echo "1"
}

# write_info_plist <app 目录> <版本> <构建号>
write_info_plist() {
  local app_dir="$1" version="$2" build="$3"
  cat > "$app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- 声明系统菜单支持的语言，供 AppKit 和 SwiftUI 匹配用户语言偏好。 -->
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
        <string>en</string>
    </array>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>$ICON_BASENAME</string>
    <key>CFBundleIconName</key>
    <string>$ICON_BASENAME</string>
    <!-- 应用靠这个键决定自己是正式包还是开发包（数据目录、能否自更新）；见 App/AppFlavor.swift -->
    <key>MgmailFlavor</key>
    <string>$FLAVOR</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <!-- 邮件正文里的图片常是明文 http（例如银行账单的版式图）。ATS 默认把这类
         子资源挡在 WKWebView 外面，用户点了「加载远程内容」也照样是空框。
         只对 web 内容开例外：网络层（Gmail API、OAuth）仍强制 https。 -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoadsInWebContent</key>
        <true/>
    </dict>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <!-- 应用内拖拽（标签 → 邮件行）用的私有 UTI -->
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>com.mgmail.label</string>
            <key>UTTypeDescription</key>
            <string>Mgmail Label</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.data</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST
}

# copy_app_icon <app 目录>
# 按 flavor 选图标（开发包是右下角打了 DEV 角标的那版）；缺失则从 SVG 现生成，再拷入 .app 的 Resources。
copy_app_icon() {
  local app_dir="$1" icon_src="Resources/${ICON_BASENAME}.icns"
  if [[ ! -f "$icon_src" && -x "Scripts/make_icon.sh" ]]; then
    echo "==> 未找到 ${icon_src}，尝试从 SVG 生成"
    Scripts/make_icon.sh "$FLAVOR" || true
  fi
  if [[ -f "$icon_src" ]]; then
    cp "$icon_src" "$app_dir/Contents/Resources/${ICON_BASENAME}.icns"
    echo "==> 已嵌入图标 ${ICON_BASENAME}.icns"
  else
    echo "==> 跳过图标：$icon_src 不存在"
  fi
}

# copy_oauth_client <app 目录>
# 把 Google OAuth 客户端内置进 Resources/oauth_client.json，装好的应用不用再自己去 Cloud Console 建一个
# （用户目录里放了自己的那份，应用会优先用那份，见 Auth/GoogleConfig.swift）。来源按顺序：
#   1. 环境变量 MGMAIL_OAUTH_CLIENT：JSON 原文。CI 从仓库变量注入，见 .github/workflows/release.yml
#   2. 文件 ${MGMAIL_OAUTH_CLIENT_FILE:-Resources/oauth_client.json}：本机打包用，.gitignore 已挡住不入库
# 都没有就不内置，应用退回首次运行时的配置引导，照样能用。
copy_oauth_client() {
  local app_dir="$1" dest="$1/Contents/Resources/oauth_client.json"
  local file="${MGMAIL_OAUTH_CLIENT_FILE:-Resources/oauth_client.json}"
  if [[ -n "${MGMAIL_OAUTH_CLIENT:-}" ]]; then
    printf '%s' "$MGMAIL_OAUTH_CLIENT" > "$dest"
  elif [[ -f "$file" ]]; then
    cp "$file" "$dest"
  else
    echo "==> 跳过内置 OAuth 客户端：没有 MGMAIL_OAUTH_CLIENT，也没有 $file"
    return 0
  fi
  # 格式不对宁可打包失败：内置一份坏的，用户只会看到「添加账户」莫名其妙地不出来
  if ! python3 - "$dest" <<'PYEOF'
import json, sys
root = json.load(open(sys.argv[1], encoding="utf-8"))
node = root.get("installed") or root.get("web") or {}
sys.exit(0 if node.get("client_id") else 1)
PYEOF
  then
    rm -f "$dest"
    echo "内置的 OAuth 客户端不是有效的 oauth_client.json（缺 installed/web.client_id）" >&2
    exit 1
  fi
  echo "==> 已内置 OAuth 客户端"
}

# 由两个打包入口在签名前调用。安装时只链接资源，同路径升级后自动使用新版本。
copy_ai_resources() {
  local dir="$1/Contents/Resources/MgmailAI" command="mgmail"
  if [[ "$FLAVOR" == dev ]]; then command="mgmail-dev"; fi
  local skill="$dir/skills/$command"
  mkdir -p "$skill/scripts" "$dir/bin"
  cat > "$dir/bin/$command" <<'SH'
#!/bin/bash
set -euo pipefail
contents="$(cd -P "$(/usr/bin/dirname "$0")/../../.." && pwd)"
unset MGMAIL_DATA_DIR MGMAIL_BIN
SH
  printf 'exec "$contents/MacOS/%s" cli "$@"\n' "$APP_NAME" >> "$dir/bin/$command"
  chmod 755 "$dir/bin/$command"
  # Skill 目录是符号链接，按物理路径回到同一个包里的 MgmailAI/bin。
  cat > "$skill/scripts/$command" <<'SH'
#!/bin/bash
set -euo pipefail
base="$(cd -P "$(/usr/bin/dirname "$0")/../../.." && pwd)"
exec "$base/bin/${0##*/}" "$@"
SH
  chmod 755 "$skill/scripts/$command"
  if [[ "$FLAVOR" == dev ]]; then
    sed -e 's/^name: mgmail$/name: mgmail-dev/' \
        -e 's|scripts/mgmail|scripts/mgmail-dev|g' \
        -e 's/^description: /disable-model-invocation: true\
description: Development edition only. /' \
        -e 's/Mgmail →/Mgmail Dev →/' Skills/mgmail/SKILL.md > "$skill/SKILL.md"
    mkdir -p "$skill/agents"
    printf 'policy:\n  allow_implicit_invocation: false\n' > "$skill/agents/openai.yaml"
  else
    cp Skills/mgmail/SKILL.md "$skill/SKILL.md"
  fi
}
