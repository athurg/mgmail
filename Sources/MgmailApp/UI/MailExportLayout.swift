import CoreGraphics
import Foundation

/// 长截图导出相关的纯计算逻辑：文件名清理、远程资源检测、PNG 缩放与分段规划。
///
/// 独立成不依赖 SwiftUI/AppKit/WebKit 的文件，便于 `Scripts/check_export.sh`
/// 直接编译验证边界条件。
enum MailExportNaming {
    /// 根据邮件主题生成安全的默认文件名（去掉路径分隔符与控制字符，避免以 `.` 开头）。
    static func filename(for subject: String) -> String {
        let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let cleaned = String(title.components(separatedBy: forbidden).joined(separator: "-").prefix(80))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "邮件长截图" : cleaned
    }
}

enum MailExportHTML {
    /// 判断正文 HTML 是否包含远程资源链接（大小写不敏感）。
    static func hasRemoteResources(_ html: String) -> Bool {
        html.range(of: "http://", options: .caseInsensitive) != nil
            || html.range(of: "https://", options: .caseInsensitive) != nil
    }
}

/// 导出 PNG 时的尺寸与分段规划。
///
/// PNG 既受单边像素上限约束（避免超出常见图片查看器与显卡纹理极限），
/// 也受总像素上限约束（把单张位图内存压在 ~128MB 以内）。
struct MailExportSizing: Equatable, Sendable {
    static let defaultScale: CGFloat = 2
    static let maxSidePixels: CGFloat = 16_384
    static let maxTotalPixels: CGFloat = 32_000_000

    let width: CGFloat
    let height: CGFloat

    /// 按 2x 导出单张 PNG 时，是否超出单边或总像素上限（需要让用户决定缩小还是分图）。
    var needsPNGSizeChoice: Bool {
        let w = ceil(max(width, 1) * Self.defaultScale)
        let h = ceil(max(height, 1) * Self.defaultScale)
        return w > Self.maxSidePixels || h > Self.maxSidePixels || w * h > Self.maxTotalPixels
    }

    /// 整张缩成一张 PNG 时的最大清晰度缩放比。
    ///
    /// 宽和高同时按 `scale` 缩放，总像素是 `width * height * scale²`，
    /// 因此按面积开方算上限，避免超长邮件被过度压糊。
    var fitPNGScale: CGFloat {
        let safeWidth = max(width, 1)
        let safeHeight = max(height, 1)
        let byWidth = Self.maxSidePixels / safeWidth
        let byHeight = Self.maxSidePixels / safeHeight
        let byArea = sqrt(Self.maxTotalPixels / (safeWidth * safeHeight))
        return min(Self.defaultScale, byWidth, byHeight, byArea)
    }

    /// 分段导出每一张 PNG 时使用的缩放比（尽可能保持 2x 清晰度）。
    var sectionPNGScale: CGFloat {
        let safeWidth = max(width, 1)
        return min(Self.defaultScale, Self.maxSidePixels / safeWidth)
    }

    /// 按 `sectionPNGScale` 把整份文档切成若干不超上限的垂直区间（单位：点）。
    var pngSections: [Range<Int>] {
        let totalHeight = max(1, Int(ceil(height)))
        let scale = sectionPNGScale
        let pixelWidth = max(1, ceil(max(width, 1) * scale))
        let maxHeightPixels = min(Self.maxSidePixels, floor(Self.maxTotalPixels / pixelWidth))
        let step = max(1, Int(floor(maxHeightPixels / scale)))
        return stride(from: 0, to: totalHeight, by: step).map { start in
            start..<min(start + step, totalHeight)
        }
    }

    /// 给定渲染区间（`nil` 表示整张图）时应采用的像素缩放比。
    func scale(for section: Range<Int>?) -> CGFloat {
        guard let section else { return fitPNGScale }
        let safeWidth = max(width, 1)
        let safeHeight = CGFloat(max(section.count, 1))
        let byWidth = Self.maxSidePixels / safeWidth
        let byHeight = Self.maxSidePixels / safeHeight
        let byArea = sqrt(Self.maxTotalPixels / (safeWidth * safeHeight))
        return min(Self.defaultScale, byWidth, byHeight, byArea)
    }

    /// 给定渲染区间（`nil` 表示整张图）对应的最终像素尺寸。
    func pixelSize(for section: Range<Int>?) -> (width: Int, height: Int) {
        let totalHeight = max(1, Int(ceil(height)))
        let regionHeight = CGFloat(max(section?.count ?? totalHeight, 1))
        let s = scale(for: section)
        let w = max(1, Int(floor(max(width, 1) * s)))
        let h = max(1, Int(floor(regionHeight * s)))
        return (min(w, Int(Self.maxSidePixels)), min(h, Int(Self.maxSidePixels)))
    }
}
