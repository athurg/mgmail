import CoreGraphics
import Foundation

/// 长截图导出规划逻辑的自检。
///
/// 由 `Scripts/check_export.sh` 把 `MailExportLayout.swift` 单独编出来跑。
/// 盯的是文件名清理、远程资源检测，以及超长/超宽邮件导出 PNG 时的缩放和分段边界——
/// 这些地方算错了不会当场报错，而是截出来的图被过度压糊、底部丢边或单段超限。
@main
struct MailExportCheck {
    static var passed = 0
    static var failures: [String] = []

    static func expect(_ condition: Bool, _ what: String, line: UInt = #line) {
        if condition {
            passed += 1
        } else {
            failures.append("第 \(line) 行：\(what)")
        }
    }

    static func main() {
        naming()
        remoteDetection()
        normalSizing()
        tallAndWideSizing()
        fractionalHeightSections()

        if failures.isEmpty {
            print("✓ \(passed) 项检查全部通过")
        } else {
            print("✗ \(failures.count) 项未通过（共 \(passed + failures.count) 项）：")
            for f in failures { print("  - \(f)") }
            exit(1)
        }
    }

    static func naming() {
        expect(MailExportNaming.filename(for: "  项目周报  ") == "项目周报", "去掉首尾空白")
        expect(MailExportNaming.filename(for: "2026/11/28: 汇总") == "2026-11-28- 汇总", "斜杠与冒号替换为连字符")
        expect(MailExportNaming.filename(for: "") == "邮件长截图", "空主题回落默认名")
        expect(MailExportNaming.filename(for: "   \n\t ") == "邮件长截图", "纯空白回落默认名")
        expect(MailExportNaming.filename(for: ".hidden") == "邮件长截图", "点开头避免生成隐藏文件")
        let long = String(repeating: "测", count: 100)
        expect(MailExportNaming.filename(for: long).count == 80, "超长主题截断到 80 字符")
    }

    static func remoteDetection() {
        expect(MailExportHTML.hasRemoteResources("<img src=\"https://example.com/a.png\">"), "识别 https 链接")
        expect(MailExportHTML.hasRemoteResources("<img src=\"HTTP://example.com/a.png\">"), "大小写不敏感识别 HTTP")
        expect(!MailExportHTML.hasRemoteResources("<img src=\"data:image/png;base64,AAA\">"), "纯内联 data URI 不算远程资源")
    }

    static func normalSizing() {
        let s = MailExportSizing(width: 672, height: 1800)
        expect(!s.needsPNGSizeChoice, "普通长度邮件无需弹尺寸选择")
        expect(abs(s.fitPNGScale - 2) < 0.0001, "普通邮件按 2x 导出")
        expect(s.pngSections == [0..<1800], "普通邮件仅有一段")
        let pixels = s.pixelSize(for: nil)
        expect(pixels.width == 1344 && pixels.height == 3600, "2x 像素尺寸精确")
    }

    static func tallAndWideSizing() {
        // 宽 1000pt、高 40000pt：按面积开方缩小，不应像线性按 2x 宽度那样被压到 0.4
        let tall = MailExportSizing(width: 1000, height: 40_000)
        expect(tall.needsPNGSizeChoice, "超长邮件触发 PNG 尺寸选择")
        expect(tall.fitPNGScale > 0.40 && tall.fitPNGScale <= 16_384.0 / 40_000.0 + 0.0001,
               "受 16,384 单边高度上限约束")

        // 宽 1000pt、高 12000pt：2x 为 2000x24000=48M（超 32M 和 16384），
        // 但按面积开方 sqrt(32M / 12M) = 1.633，受单边约束 16384/12000 = 1.365
        let longWide = MailExportSizing(width: 1000, height: 12_000)
        expect(longWide.needsPNGSizeChoice, "宽且长邮件触发选择")
        expect(abs(longWide.fitPNGScale - (16_384.0 / 12_000.0)) < 0.001, "单边和面积双上限取更紧者")

        // 宽 2000pt、高 7000pt：2x 为 4000x14000=56M（未超单边，但超 32M 面积），
        // 按面积开方 sqrt(32M / 14M) ≈ 1.5118，比旧线性公式 (32M/4000)/7000=1.1428 清晰得多
        let wideArea = MailExportSizing(width: 2000, height: 7000)
        expect(wideArea.needsPNGSizeChoice, "面积超 3200 万像素时触发选择")
        expect(wideArea.fitPNGScale > 1.50 && wideArea.fitPNGScale < 1.52,
               "面积受限时按开方缩放，避免过度压糊")
        let fitPixels = wideArea.pixelSize(for: nil)
        expect(fitPixels.width * fitPixels.height <= Int(MailExportSizing.maxTotalPixels),
               "缩放后的整图总像素不超过上限")

        // 分段检查：每段都不超过单边和总像素上限，且连续覆盖全长
        let sections = tall.pngSections
        expect(sections.count > 1, "超长邮件切为多段")
        expect(sections.first?.lowerBound == 0, "首段从 0 开始")
        expect(sections.last?.upperBound == 40_000, "末段覆盖到总高")
        for i in sections.indices {
            if i > 0 {
                expect(sections[i].lowerBound == sections[i - 1].upperBound, "相邻分段严丝合缝")
            }
            let p = tall.pixelSize(for: sections[i])
            expect(p.width <= Int(MailExportSizing.maxSidePixels), "分段宽度不超单边上限")
            expect(p.height <= Int(MailExportSizing.maxSidePixels), "分段高度不超单边上限")
            expect(p.width * p.height <= Int(MailExportSizing.maxTotalPixels), "分段总像素不超上限")
        }
    }

    static func fractionalHeightSections() {
        let s = MailExportSizing(width: 600, height: 1000.4)
        expect(s.pngSections == [0..<1001], "带小数高度向上取整，不丢底边")
    }
}
