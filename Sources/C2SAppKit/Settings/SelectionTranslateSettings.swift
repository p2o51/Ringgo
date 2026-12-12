import AppKit
import Combine

/// 「划词与翻译」设置(⌥S 取词浮窗)。独立于 SettingsStore,键前缀 "c2s.lookup."。
/// API key 不在这里:一律走钥匙串(KeychainSecretStore),这里只给读写入口。
@MainActor
public final class SelectionTranslateSettings: ObservableObject {

    public static let shared = SelectionTranslateSettings()

    /// 搜索卡用哪种 Google 页面。
    public enum SearchCardKind: String, CaseIterable, Identifiable {
        case aiMode, googleSearch
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .aiMode: return L10n.t("lookup.search_kind.ai_mode", "Google AI 模式")
            case .googleSearch: return L10n.t("lookup.search_kind.search", "Google 搜索")
            }
        }
    }

    /// 卡片默认顺序。
    public enum CardOrder: String, CaseIterable, Identifiable {
        case translationFirst, searchFirst
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .translationFirst: return L10n.t("lookup.order.translation_first", "翻译在上,搜索在下")
            case .searchFirst: return L10n.t("lookup.order.search_first", "搜索在上,翻译在下")
            }
        }
    }

    enum Keys {
        static let hotkeyEnabled = "c2s.lookup.hotkeyEnabled"
        static let hotkeyKeyCode = "c2s.lookup.hotkeyKeyCode"
        static let hotkeyModifiers = "c2s.lookup.hotkeyModifiers"
        static let copyFallback = "c2s.lookup.copyFallback"
        static let readLanguages = "c2s.lookup.readLanguages"
        static let targetLanguage = "c2s.lookup.targetLanguage"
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
    /// 「我能读的语言」(BCP-47,顺序 = 优先级;第一项是默认目标语言)。
    @Published public var readLanguages: [String] = LanguageGate.defaultReadLanguages() {
        didSet { persist(readLanguages, Keys.readLanguages) }
    }
    /// 目标语言覆盖(空 = 「我能读的语言」第一项)。
    @Published public var targetLanguageOverride = "" { didSet { persist(targetLanguageOverride, Keys.targetLanguage) } }
    @Published public var engine: TranslationEngineKind = SelectionTranslateSettings.defaultEngine {
        didSet { persist(engine.rawValue, Keys.engine) }
    }
    @Published public var searchCard: SearchCardKind = .aiMode { didSet { persist(searchCard.rawValue, Keys.searchCard) } }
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

    static var defaultEngine: TranslationEngineKind {
        if #available(macOS 15.0, *) { return .apple }
        return .google
    }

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
        if let v = defaults.stringArray(forKey: Keys.readLanguages), !v.isEmpty { readLanguages = v }
        if let v = defaults.string(forKey: Keys.targetLanguage) { targetLanguageOverride = v }
        if let v = defaults.string(forKey: Keys.engine), let kind = TranslationEngineKind(rawValue: v) { engine = kind }
        if let v = defaults.string(forKey: Keys.searchCard), let kind = SearchCardKind(rawValue: v) { searchCard = kind }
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
        LanguageGate.resolvedTarget(readLanguages: readLanguages, targetOverride: targetLanguageOverride)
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

    /// 按当前设置组装文本引擎(AI 模式不出文本 → nil)。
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
            return GoogleTranslateEngine(apiKey: apiKey(for: .google))
        case .deepl:
            return DeepLEngine(apiKey: apiKey(for: .deepl))
        case .llm:
            return LLMTranslationEngine(baseURL: llmBaseURL, apiKey: apiKey(for: .llm),
                                        model: llmModel, promptTemplate: llmPrompt)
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
