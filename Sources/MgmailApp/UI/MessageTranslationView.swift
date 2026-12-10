import NaturalLanguage
import SwiftUI
import Translation

@available(macOS 15, *)
struct MessageTranslationView<Original: View>: View {
    let subject: String
    var hasBody = true
    @ViewBuilder let content: (MessageWebView.TextReader, MailTranslationDOM.Translation?, String?) -> Original

    private struct Request {
        let id = UUID()
        let target: Locale.Language?
    }

    private struct Result {
        let translation: MailTranslationDOM.Translation?
        let subject: String?
        let language: Locale.Language
        let requestedTarget: Locale.Language?
    }

    @StateObject private var reader = MessageWebView.TextReader()
    @State private var languages: [Locale.Language] = []
    @State private var configuration: TranslationSession.Configuration?
    @State private var request: Request?
    @State private var sourceText: [String] = []
    @State private var result: Result?
    @State private var showsTranslation = false
    @State private var isTranslating = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    Button("翻译为系统首选语言") { start(target: nil) }
                    if !languages.isEmpty {
                        Divider()
                        ForEach(languages, id: \.self) { language in
                            Button(languageName(language)) { start(target: language) }
                        }
                    }
                } label: {
                    Label(actionTitle, systemImage: showsTranslation ? "doc.text" : "translate")
                } primaryAction: {
                    if result != nil {
                        showsTranslation.toggle()
                        errorMessage = nil
                    } else {
                        start(target: request?.target)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(isTranslating)

                if isTranslating {
                    ProgressView().controlSize(.small)
                    Text("正在翻译…")
                } else if showsTranslation, let result {
                    Text(languageName(result.language))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            content(reader, showsTranslation ? result?.translation : nil,
                    showsTranslation ? result?.subject : nil)
        }
        .task {
            languages = await MessageTranslationLanguages.supported.value.sorted {
                languageName($0).localizedStandardCompare(languageName($1)) == .orderedAscending
            }
        }
        .task(id: request?.id) {
            if isTranslating, let request {
                await prepare(request)
            }
        }
        .translationTask(configuration) { session in
            await translate(using: session)
        }
        .onChange(of: reader.rejectedTranslation) { _, rejected in
            guard showsTranslation, let rejected, result?.translation == rejected else { return }
            showsTranslation = false
            result = nil
            errorMessage = "邮件正文已变化，请重新翻译。"
        }
    }

    private var actionTitle: String {
        if showsTranslation { return "显示原文" }
        return result == nil ? "翻译邮件" : "显示译文"
    }

    private var translatableSubject: String? {
        let text = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return text != "（无主题）" && text.contains(where: \.isLetter) ? text : nil
    }

    private func languageName(_ language: Locale.Language) -> String {
        let identifier = language.minimalIdentifier
        return Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    private func start(target: Locale.Language?) {
        guard !isTranslating else { return }
        errorMessage = nil
        if let result, result.requestedTarget == target {
            showsTranslation = true
            return
        }
        isTranslating = true
        reader.rejectedTranslation = nil
        request = Request(target: target)
    }

    private func prepare(_ request: Request) async {
        do {
            let text = hasBody ? try await reader.read() : []
            try Task.checkCancellation()
            guard !text.isEmpty || translatableSubject != nil else {
                errorMessage = "这封邮件没有可翻译的主题或正文。"
                isTranslating = false
                return
            }
            sourceText = text
            // 优先用正文的上下文识别语种。只有主题的邮件用主题识别。
            let recognizer = NLLanguageRecognizer()
            let sample = text.isEmpty ? (translatableSubject ?? "") : text.joined(separator: "\n")
            recognizer.processString(String(sample.prefix(8_000)))
            let source = recognizer.languageHypotheses(withMaximum: 1).first
                .flatMap { language, confidence in
                    confidence >= 0.6 ? Locale.Language(identifier: language.rawValue) : nil
                }
            if let configuration, configuration.source == source, configuration.target == request.target {
                self.configuration?.invalidate()
                return
            }
            #if compiler(>=6.3)
            if #available(macOS 26.4, *) {
                configuration = .init(source: source, target: request.target, preferredStrategy: .highFidelity)
                return
            }
            #endif
            configuration = .init(source: source, target: request.target)
        } catch where Task.isCancelled {
            isTranslating = false
        } catch {
            isTranslating = false
            errorMessage = error.localizedDescription
        }
    }

    private func translate(using session: TranslationSession) async {
        guard isTranslating, let request else { return }
        defer { isTranslating = false }
        do {
            let source = sourceText
            let subject = translatableSubject
            var seen = Set<String>()
            var unique = source.filter { seen.insert($0).inserted }
            // 标题单独作为一个请求，和正文共用目标语言。
            if let subject, seen.insert(subject).inserted {
                unique.append(subject)
            }
            let requests = unique.map { TranslationSession.Request(sourceText: $0) }
            try Task.checkCancellation()
            let responses = try await session.translations(from: requests)
            try Task.checkCancellation()
            guard responses.count == unique.count, let language = responses.first?.targetLanguage else {
                errorMessage = "Apple 翻译返回的内容不完整，请重试。"
                return
            }
            let translations = Dictionary(uniqueKeysWithValues: zip(unique, responses.map(\.targetText)))
            let target = source.map { text in
                guard let translated = translations[text], !translated.isEmpty else { return text }
                return translated
            }
            let translatedSubject = subject.flatMap { translations[$0] }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bodyTranslation = source.isEmpty ? nil : MailTranslationDOM.Translation(source: source, target: target)
            result = Result(translation: bodyTranslation,
                            subject: translatedSubject == "" ? nil : translatedSubject,
                            language: language, requestedTarget: request.target)
            errorMessage = nil
            showsTranslation = true
        } catch where Task.isCancelled || error is CancellationError {
            return
        } catch let error as CocoaError where error.code == .userCancelled {
            return
        } catch TranslationError.unsupportedLanguagePairing {
            errorMessage = "Apple 翻译不支持这组语言，请试试其他目标语言。"
        } catch {
            errorMessage = "翻译失败：\(error.localizedDescription)"
        }
    }
}

@available(macOS 15, *)
@MainActor
private enum MessageTranslationLanguages {
    static let supported = Task {
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            return await LanguageAvailability(preferredStrategy: .highFidelity).supportedLanguages
        }
        #endif
        return await LanguageAvailability().supportedLanguages
    }
}
