import AppKit
import Combine

/// 「划词与翻译」设置(⌥S 取词浮窗)。独立于 SettingsStore,键前缀 "c2s.lookup."。
/// API key 不在这里:一律走钥匙串(KeychainSecretStore),这里只给读写入口。
@MainActor
public final class SelectionTranslateSettings: ObservableObject {

    public static let shared = SelectionTranslateSettings()

    /// 划词浮窗是否附带常规 Google 搜索卡（不含 AI Mode）。
    public enum SearchCardKind: String, CaseIterable, Identifiable {
        case none, googleSearch
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .none: return L10n.t("lookup.search_kind.none", "不附带搜索")
            case .googleSearch: return L10n.t("lookup.search_kind.search", "附带 Google 搜索")
            }
        }
    }

    /// 卡片默认顺序（仅在开启「附带 Google 搜索」时生效）。
    public enum CardOrder: String, CaseIterable, Identifiable {
        case translationFirst, searchFirst
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .translationFirst: return L10n.t("lookup.order.translation_first", "结果在上，搜索在下")
            case .searchFirst: return L10n.t("lookup.order.search_first", "搜索在上，结果在下")
            }
        }
    }

    enum Keys {
        static let hotkeyEnabled = "c2s.lookup.hotkeyEnabled"
        static let hotkeyKeyCode = "c2s.lookup.hotkeyKeyCode"
        static let hotkeyModifiers = "c2s.lookup.hotkeyModifiers"
        static let copyFallback = "c2s.lookup.copyFallback"
        static let languagesToTranslate = "c2s.lookup.translateLanguages"
        static let defaultTargetLanguage = "c2s.lookup.defaultTargetLanguage"
        static let legacyTargetLanguage = "c2s.lookup.targetLanguage"
        static let engine = "c2s.lookup.engine"
        static let searchCard = "c2s.lookup.searchCard"
        static let cardOrder = "c2s.lookup.cardOrder"
        static let llmBaseURL = "c2s.lookup.llmBaseURL"
        static let llmModel = "c2s.lookup.llmModel"
        static let llmPrompt = "c2s.lookup.llmPrompt"
        static let axExplained = "c2s.lookup.axExplained"
        static let panelOrigin = "c2s.lookup.panelOrigin"
        static let panelSize = "c2s.lookup.panelSize"
    }

    /// 默认 ⌥S(kVK_ANSI_S = 1,Carbon optionKey = 2048)。
    public static let defaultKeyCode: UInt32 = 1
    public static let defaultModifiers: UInt32 = 2048

    @Published public var hotkeyEnabled = true { didSet { persist(hotkeyEnabled, Keys.hotkeyEnabled) } }
    @Published public var hotkeyKeyCode: UInt32 = defaultKeyCode { didSet { persist(hotkeyKeyCode, Keys.hotkeyKeyCode) } }
    @Published public var hotkeyModifiers: UInt32 = defaultModifiers { didSet { persist(hotkeyModifiers, Keys.hotkeyModifiers) } }
    /// AX 读不到时模拟 ⌘C 兜底(读完原样还原剪贴板)。
    @Published public var copyFallbackEnabled = true { didSet { persist(copyFallbackEnabled, Keys.copyFallback) } }
    /// 「需要翻译的语言」（白名单，BCP-47；命中这些语言且与目标语言不同时自动翻译）。
    @Published public var languagesToTranslate: [String] = LanguageGate.defaultLanguagesToTranslate() {
        didSet { persist(languagesToTranslate, Keys.languagesToTranslate) }
    }
    /// 「默认的目标语言」（BCP-47，默认系统第一首选语言）。
    @Published public var defaultTargetLanguage: String = LanguageGate.defaultTargetLanguage() {
        didSet { persist(defaultTargetLanguage, Keys.defaultTargetLanguage) }
    }
    @Published public var engine: TranslationEngineKind = SelectionTranslateSettings.defaultEngine {
        didSet { persist(engine.rawValue, Keys.engine) }
    }
    @Published public var searchCard: SearchCardKind = .none { didSet { persist(searchCard.rawValue, Keys.searchCard) } }
    @Published public var cardOrder: CardOrder = .translationFirst { didSet { persist(cardOrder.rawValue, Keys.cardOrder) } }
    @Published public var llmBaseURL = LLMTranslationEngine.defaultBaseURL { didSet { persist(llmBaseURL, Keys.llmBaseURL) } }
    @Published public var llmModel = LLMTranslationEngine.defaultModel { didSet { persist(llmModel, Keys.llmModel) } }
    @Published public var llmPrompt = LLMTranslationEngine.defaultPrompt { didSet { persist(llmPrompt, Keys.llmPrompt) } }

    /// 首次使用时是否已经解释过辅助功能权限(只解释一次,之后静默回退圈选)。
    var accessibilityExplained: Bool {
        get { defaults.bool(forKey: Keys.axExplained) }
        set { defaults.set(newValue, forKey: Keys.axExplained) }
    }

    /// 用户拖过的浮窗位置(左上角,全局坐标;nil = 跟随鼠标)。
    var panelTopLeft: CGPoint? {
        get {
            guard let array = defaults.array(forKey: Keys.panelOrigin) as? [Double], array.count == 2 else { return nil }
            return CGPoint(x: array[0], y: array[1])
        }
        set {
            if let p = newValue { defaults.set([Double(p.x), Double(p.y)], forKey: Keys.panelOrigin) }
            else { defaults.removeObject(forKey: Keys.panelOrigin) }
        }
    }

    /// 用户缩放过的浮窗尺寸。
    var panelSize: CGSize? {
        get {
            guard let array = defaults.array(forKey: Keys.panelSize) as? [Double], array.count == 2 else { return nil }
            return CGSize(width: array[0], height: array[1])
        }
        set {
            if let s = newValue { defaults.set([Double(s.width), Double(s.height)], forKey: Keys.panelSize) }
            else { defaults.removeObject(forKey: Keys.panelSize) }
        }
    }

    let secrets: SecretStore
    private let defaults: UserDefaults
    private var isLoading = false

    /// 没选过、或存着的是认不出的引擎时用它。
    static let defaultEngine: TranslationEngineKind = .googleAIMode

    init(defaults: UserDefaults = .standard, secrets: SecretStore = KeychainSecretStore.shared) {
        self.defaults = defaults
        self.secrets = secrets
        load()
    }

    private func load() {
        isLoading = true
        defer { isLoading = false }
        if defaults.object(forKey: Keys.hotkeyEnabled) != nil { hotkeyEnabled = defaults.bool(forKey: Keys.hotkeyEnabled) }
        if let v = defaults.object(forKey: Keys.hotkeyKeyCode) as? Int { hotkeyKeyCode = UInt32(v) }
        if let v = defaults.object(forKey: Keys.hotkeyModifiers) as? Int, v != 0 { hotkeyModifiers = UInt32(v) }
        if defaults.object(forKey: Keys.copyFallback) != nil { copyFallbackEnabled = defaults.bool(forKey: Keys.copyFallback) }
        if let v = defaults.string(forKey: Keys.defaultTargetLanguage), !v.isEmpty {
            defaultTargetLanguage = LanguageCodes.normalized(v)
        } else if let legacy = defaults.string(forKey: Keys.legacyTargetLanguage), !legacy.isEmpty {
            defaultTargetLanguage = LanguageCodes.normalized(legacy)
        }
        if let v = defaults.stringArray(forKey: Keys.languagesToTranslate) {
            languagesToTranslate = v
        } else {
            languagesToTranslate = LanguageGate.defaultLanguagesToTranslate(target: defaultTargetLanguage)
        }
        engine = defaults.string(forKey: Keys.engine).flatMap(TranslationEngineKind.init(rawValue:)) ?? Self.defaultEngine
        if let v = defaults.string(forKey: Keys.searchCard), let kind = SearchCardKind(rawValue: v) {
            searchCard = kind
        }
        if let v = defaults.string(forKey: Keys.cardOrder), let order = CardOrder(rawValue: v) { cardOrder = order }
        if let v = defaults.string(forKey: Keys.llmBaseURL) { llmBaseURL = v }
        if let v = defaults.string(forKey: Keys.llmModel) { llmModel = v }
        if let v = defaults.string(forKey: Keys.llmPrompt) { llmPrompt = v }
    }

    private func persist(_ value: Any, _ key: String) {
        guard !isLoading else { return }
        defaults.set(value, forKey: key)
    }

    // MARK: - 派生

    var targetLanguage: String {
        LanguageGate.resolvedTarget(defaultTargetLanguage)
    }

    /// 是否已配置可直接执行一次性 Prompt 的 OpenAI 兼容大模型（填了 API Key，或指向本地 Ollama / LM Studio）。
    var hasConfiguredLLM: Bool {
        let model = llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, let url = LLMTranslationEngine.chatCompletionsURL(base: llmBaseURL) else { return false }
        let key = apiKey(for: .llm).trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { return true }
        let host = (url.host ?? "").lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local")
    }

    /// 测试注入:替换网络引擎的 HTTP 传输(截图 / 计时工具用罐装响应,不走网络)。nil = 真实网络。
    var transportOverride: HTTPTransport?

    func makeLLMEngine() -> LLMTranslationEngine? {
        guard hasConfiguredLLM else { return nil }
        var engine = LLMTranslationEngine(baseURL: llmBaseURL, apiKey: apiKey(for: .llm),
                                          model: llmModel, promptTemplate: llmPrompt)
        if let transportOverride { engine.transport = transportOverride }
        return engine
    }

    /// 钥匙串里的 key(空 = 未设置)。
    func apiKey(for kind: TranslationEngineKind) -> String {
        guard let account = kind.keychainAccount else { return "" }
        return secrets.secret(for: account) ?? ""
    }

    @discardableResult
    func setAPIKey(_ value: String, for kind: TranslationEngineKind) -> Bool {
        guard let account = kind.keychainAccount else { return false }
        return secrets.setSecret(value, for: account)
    }

    /// 按当前设置组装文本引擎(AI 模式要有窗口落脚,由调用方自己建 `AIModeTranslationEngine`)。
    @available(macOS 15.0, *)
    func makeTextEngine(appleBridge: AppleTranslationBridge) -> TranslationEngine? {
        makeTextEngine(kind: engine, appleBridge: appleBridge)
    }

    @available(macOS 15.0, *)
    func makeTextEngine(kind: TranslationEngineKind, appleBridge: AppleTranslationBridge) -> TranslationEngine? {
        switch kind {
        case .apple: return AppleTranslationEngine(bridge: appleBridge)
        default: return makeNetworkEngine(kind: kind)
        }
    }

    /// 网络引擎(macOS 14 也可用)。
    func makeNetworkEngine(kind: TranslationEngineKind) -> TranslationEngine? {
        switch kind {
        case .google:
            var engine = GoogleTranslateEngine(apiKey: apiKey(for: .google))
            if let transportOverride { engine.transport = transportOverride }
            return engine
        case .deepl:
            var engine = DeepLEngine(apiKey: apiKey(for: .deepl))
            if let transportOverride { engine.transport = transportOverride }
            return engine
        case .llm:
            var engine = LLMTranslationEngine(baseURL: llmBaseURL, apiKey: apiKey(for: .llm),
                                              model: llmModel, promptTemplate: llmPrompt)
            if let transportOverride { engine.transport = transportOverride }
            return engine
        case .apple, .googleAIMode:
            return nil
        }
    }

    /// 只在热键相关设置变化时发一次(AppCoordinator 据此重注册,避免改 prompt 时每个按键都重注册)。
    var hotkeyChanges: AnyPublisher<Void, Never> {
        Publishers.CombineLatest3($hotkeyEnabled, $hotkeyKeyCode, $hotkeyModifiers)
            .map { "\($0)-\($1)-\($2)" }
            .removeDuplicates()
            .dropFirst()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// 热键配置写进 TriggerConfig(AppCoordinator 合并到 SettingsStore.triggerConfig 之上)。
    func apply(to config: inout TriggerConfig) {
        config.selectionEnabled = hotkeyEnabled
        config.selectionKeyCode = hotkeyKeyCode
        config.selectionCarbonModifiers = hotkeyModifiers
    }
}
