import SwiftUI

/// 用文字画出来的圆形图标：代表色打底，白字居中。
///
/// 只存文字、现画现用，不生成图片文件：各处尺寸从 16pt 到几十 pt 都清晰，换代表色也立即跟上。
struct TextIcon: View {
    let text: String
    let color: Color
    let size: CGFloat

    /// 最多几个字。再多，侧栏和邮件列表里那种小尺寸就认不出来了。
    static let maxLength = 4

    var body: some View {
        let lines = Self.lines(text)
        Circle()
            .fill(color)
            .overlay {
                VStack(spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        Text(lines[index]).lineLimit(1).minimumScaleFactor(0.4)
                    }
                }
                .font(.system(size: size * Self.fontScale(lines), weight: .bold))
                .foregroundStyle(.white)
                // 宽字母和表情超出时整行缩小，不让圆边裁掉
                .frame(width: size * 0.84)
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
    }

    /// 去掉空白、截到上限；什么都不剩就是 nil（用回默认图标）。
    static func normalized(_ input: String) -> String? {
        let text = String(input.filter { !$0.isWhitespace }.prefix(maxLength))
        return text.isEmpty ? nil : text
    }

    /// 三四个汉字（或表情）排一行会小得看不清，折成两行；字母数字窄，一行放得下。
    static func lines(_ text: String) -> [String] {
        guard text.count > 2, text.contains(where: { !$0.isASCII }) else { return [text] }
        return [String(text.prefix(2)), String(text.dropFirst(2))]
    }

    /// 字号占直径的比例。
    private static func fontScale(_ lines: [String]) -> CGFloat {
        if lines.count > 1 { return 0.33 }
        let text = lines[0]
        // 汉字和表情约占一个字号宽，字母数字按常见宽度估，特别宽的靠缩放兜底
        let wide = text.contains { !$0.isASCII }
        switch text.count {
        case 1: return 0.55
        case 2: return wide ? 0.4 : 0.44
        case 3: return 0.34
        default: return 0.27
        }
    }
}
