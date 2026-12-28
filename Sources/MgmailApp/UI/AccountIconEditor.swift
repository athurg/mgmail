import SwiftUI

/// 编辑账号图标：输入文字，实时预览，保存后替换头像。
struct AccountIconEditor: View {
    let account: Account
    var reloadToken: Int
    /// 传 nil 表示恢复默认图标。
    var onSave: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    /// 预览用的账号：只换图标文字，画法与真正显示时完全一致。
    private var preview: Account {
        var copy = account
        copy.iconText = TextIcon.normalized(draft)
        return copy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑图标").font(.headline)
            HStack(spacing: 14) {
                ForEach([56, 28, 16] as [CGFloat], id: \.self) { size in
                    AccountAvatar(account: preview, size: size, reloadToken: reloadToken)
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)

            // 不在输入途中截断：拼音还没选字时改动文本会打断输入法，超长的部分保存时再去掉
            TextField("图标文字，如：工作、A1、🚀", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Text("最多 \(TextIcon.maxLength) 个字，1–2 个字最清晰。底色使用账号的代表色，留空则显示默认图标。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("恢复默认") {
                    onSave(nil)
                    dismiss()
                }
                .disabled(account.iconText == nil)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 290)
        .onAppear { draft = account.iconText ?? "" }
    }

    private func save() {
        onSave(TextIcon.normalized(draft))
        dismiss()
    }
}
