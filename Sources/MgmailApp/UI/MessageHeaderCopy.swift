import SwiftUI

extension RenderedMessage {
    /// 供粘贴到聊天或文档的可读信头。密送只允许单独复制。
    @MainActor var copyableHeader: String {
        let sender = hasDistinctSenderAddress ? "\(fromName) <\(fromEmail)>" : fromName
        var lines = ["主题：\(subject)", "发件人：\(sender)"]
        lines += recipientFields.filter { !$0.isBlind }.map { "\($0.label)：\($0.value)" }
        if !dateText.isEmpty { lines.append("时间：\(dateText)") }
        return lines.joined(separator: "\n")
    }
}

@MainActor
private func copyMailText(_ text: String) -> Bool {
    let board = NSPasteboard.general
    board.clearContents()
    return board.setString(text, forType: .string)
}

struct CopyableSubject: View {
    let subject: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: subject)
                .textSelection(.enabled)
            if !subject.isEmpty {
                MailCopyButton(value: subject, label: "复制完整主题")
                    .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MailCopyButton: View {
    let value: String
    let label: String
    @State private var copiedAt: Date?

    var body: some View {
        Button {
            if copyMailText(value) { copiedAt = Date() }
        } label: {
            Image(systemName: copiedAt == nil ? "doc.on.doc" : "checkmark")
                .frame(width: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
        .task(id: copiedAt) {
            guard copiedAt != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copiedAt = nil
        }
        .onChange(of: value) { copiedAt = nil }
    }
}

extension View {
    func headerCopy(_ value: String, label: String) -> some View {
        modifier(HeaderCopyModifier(value: value, label: label))
    }
}

private struct HeaderCopyModifier: ViewModifier {
    let value: String
    let label: String
    @State private var hovering = false

    func body(content: Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            content
            if !value.isEmpty {
                // 保留按钮位置，避免鼠标移入时文字换行、按钮跑到光标外。
                MailCopyButton(value: value, label: label)
                    .font(.caption)
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

extension RecipientField {
    var addresses: [EmailAddress] {
        MimeBuilder.splitAddresses(value).map { EmailAddress(header: $0) }
    }
}

struct RecipientAddresses: View {
    let field: RecipientField
    @State private var showAll = false

    var body: some View {
        let addresses = field.addresses
        let limit = 3
        WrappingRow(spacing: 6, lineSpacing: 3) {
            ForEach(addresses.indices.prefix(showAll ? addresses.count : limit), id: \.self) { index in
                let address = addresses[index]
                let display = address.name == address.email ? address.email : "\(address.name) <\(address.email)>"
                Text(verbatim: display)
                    .lineLimit(1).truncationMode(.middle)
                    .headerCopy(address.email, label: "复制 \(address.email)")
                    .help(display)
            }
            if addresses.count > limit {
                Button(showAll ? "收起名单" : "另有 \(addresses.count - limit) 人") {
                    showAll.toggle()
                }
                .buttonStyle(.link)
            }
        }
    }
}

struct MessageHeaderCopyActions: View {
    let message: RenderedMessage

    var body: some View {
        let hasBlind = message.recipientFields.contains(where: \.isBlind)
        Button(hasBlind ? "复制邮件头（不含密送）" : "复制邮件头") {
            _ = copyMailText(message.copyableHeader)
        }
        Button("复制原始主题") { _ = copyMailText(message.subject) }
        if !message.fromEmail.isEmpty {
            Button("复制发件人邮箱") { _ = copyMailText(message.fromEmail) }
        }
        if message.hasDistinctSenderAddress {
            Button("复制发件人姓名") { _ = copyMailText(message.fromName) }
        }
        ForEach(message.recipientFields) { field in
            let addresses = field.addresses
            if addresses.count == 1, let address = addresses.first {
                Button("复制\(field.label)邮箱") { _ = copyMailText(address.email) }
            } else if !addresses.isEmpty {
                Menu("复制\(field.label)邮箱") {
                    ForEach(addresses.indices, id: \.self) { index in
                        Button(addresses[index].email) { _ = copyMailText(addresses[index].email) }
                    }
                }
            }
        }
        if !message.dateText.isEmpty {
            Button("复制时间") { _ = copyMailText(message.dateText) }
        }
    }
}
