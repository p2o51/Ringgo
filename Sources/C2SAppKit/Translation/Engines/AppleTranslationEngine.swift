import AppKit
import SwiftUI
import Translation

/// Apple 本机翻译(Translation 框架,离线)。
///
/// 快路径(macOS 26+,模型已装):`TranslationSession(installedSource:target:)` 直接建会话,
/// 不经 SwiftUI。其余情况(macOS 15–25,或需要下载模型)走 `AppleTranslationBridge`:
/// 一个挂在划词浮窗里的 1×1 SwiftUI 宿主承载 `.translationTask`,系统下载确认框有锚点。
@available(macOS 15.0, *)
@MainActor
final class AppleTranslationEngine: TranslationEngine {
    nonisolated let kind: TranslationEngineKind = .apple
    private let bridge: AppleTranslationBridge

    init(bridge: AppleTranslationBridge) {
        self.bridge = bridge
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationOutput {
        let (source, target) = Self.languages(for: request)
        let pair = Self.pairKey(source, target)
        // 已确认装好的语言对不再查询可用性(每次省一次系统查询,首字更快)
        let status: LanguageAvailability.Status = Self.installedPairs.contains(pair)
            ? .installed
            : await LanguageAvailability().status(from: source, to: target)
        if status == .installed { Self.installedPairs.insert(pair) }
        switch status {
        case .installed:
            if #available(macOS 26.0, *) {
                let session = TranslationSession(installedSource: source, target: target)
                let response = try await session.translate(request.text)
                return TranslationOutput(text: response.targetText,
                                         detectedSource: source.minimalIdentifier)
            }
            let text = try await bridge.translate(request.text, source: source, target: target)
            return TranslationOutput(text: text, detectedSource: source.minimalIdentifier)
        case .supported:
            throw TranslationEngineError.modelNotInstalled(Self.pairDescription(source, target))
        case .unsupported:
            throw TranslationEngineError.unsupported(Self.pairDescription(source, target))
        @unknown default:
            let text = try await bridge.translate(request.text, source: source, target: target)
            return TranslationOutput(text: text, detectedSource: source.minimalIdentifier)
        }
    }

    /// 「下载模型」按钮:经 SwiftUI 宿主 prepareTranslation(弹系统下载确认),装好后直接翻译。
    func downloadAndTranslate(_ request: TranslationRequest) async throws -> TranslationOutput {
        let (source, target) = Self.languages(for: request)
        let text = try await bridge.translate(request.text, source: source, target: target, prepareFirst: true)
        Self.installedPairs.insert(Self.pairKey(source, target))
        return TranslationOutput(text: text, detectedSource: source.minimalIdentifier)
    }

    private static func languages(for request: TranslationRequest) -> (Locale.Language, Locale.Language) {
        let sourceCode = request.source ?? LanguageGate.detect(request.text).language ?? "en"
        return (Locale.Language(identifier: LanguageCodes.normalized(sourceCode)),
                Locale.Language(identifier: LanguageCodes.normalized(request.target)))
    }

    private static var installedPairs: Set<String> = []

    private static func pairKey(_ source: Locale.Language, _ target: Locale.Language) -> String {
        "\(source.minimalIdentifier)>\(target.minimalIdentifier)"
    }

    static func pairDescription(_ source: Locale.Language, _ target: Locale.Language) -> String {
        "\(LanguageCodes.localizedName(source.minimalIdentifier)) → \(LanguageCodes.localizedName(target.minimalIdentifier))"
    }
}

/// `.translationTask` 只能挂在 SwiftUI 视图上:bridge 存一单待办,改 configuration 触发任务。
@available(macOS 15.0, *)
@MainActor
final class AppleTranslationBridge: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?

    private struct Job {
        let text: String
        let prepareFirst: Bool
        let continuation: CheckedContinuation<String, Error>
    }
    private var job: Job?

    func translate(_ text: String, source: Locale.Language, target: Locale.Language,
                   prepareFirst: Bool = false) async throws -> String {
        // 新单顶掉旧单:旧调用方按取消处理
        job?.continuation.resume(throwing: CancellationError())
        return try await withCheckedThrowingContinuation { continuation in
            job = Job(text: text, prepareFirst: prepareFirst, continuation: continuation)
            if var config = configuration, config.source == source, config.target == target {
                config.invalidate() // 同配置必须 invalidate,否则 translationTask 视为同值不重跑
                configuration = config
            } else {
                configuration = TranslationSession.Configuration(source: source, target: target)
            }
        }
    }

    func run(session: TranslationSession) async {
        guard let job else { return }
        self.job = nil
        do {
            if job.prepareFirst { try await session.prepareTranslation() }
            let response = try await session.translate(job.text)
            job.continuation.resume(returning: response.targetText)
        } catch {
            job.continuation.resume(throwing: error)
        }
    }

    /// 浮窗关闭:未完成的单按取消收尾,防 continuation 泄漏。
    func cancel() {
        job?.continuation.resume(throwing: CancellationError())
        job = nil
        configuration = nil
    }
}

@available(macOS 15.0, *)
struct AppleTranslationHostView: View {
    @ObservedObject var bridge: AppleTranslationBridge

    var body: some View {
        // 1×1 而非 0×0:零尺寸视图上的 task 修饰器可能不被 SwiftUI 安装(同 TranslationHostView)
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .translationTask(bridge.configuration) { session in
                await bridge.run(session: session)
            }
    }
}
