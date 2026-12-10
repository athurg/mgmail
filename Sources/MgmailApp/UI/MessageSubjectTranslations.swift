import SwiftUI

/// 正文卡片只在显示译文时上报主题，供阅读区更新标题。
struct MessageSubjectTranslations: PreferenceKey {
    struct Message: Hashable {
        let account: String
        let id: String
        let subject: String
    }

    static let defaultValue: [Message: String] = [:]

    static func reduce(value: inout [Message: String], nextValue: () -> [Message: String]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }

    @MainActor
    static func displayedSubject(for model: MessageDetailModel, translations: [Message: String]) -> String {
        let account = model.account ?? ""
        for message in model.messages.reversed() where message.subject == model.subject {
            if let translated = translations[Message(account: account, id: message.id, subject: message.subject)] {
                return translated
            }
        }
        return model.subject
    }
}
