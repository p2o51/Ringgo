import CoreGraphics

/// 划词浮窗里的卡片。
enum LookupCardID: String, Hashable, Sendable {
    /// 翻译卡(文本引擎 = 短卡;AI 模式翻译 = 固定半高网页卡)。
    case translation
    /// 搜索卡(Google 搜索 / AI 模式网页,长卡占满剩余高度)。
    case search
}

/// 「一张半」卡片布局状态机(纯值类型,可单测;AppKit 视图只按它算出的高度摆放)。
///
/// - 上方短卡高度贴合内容(与长卡同窗时上限半高;独占窗口时上限为基准高度,超出在卡内滚动);
/// - AI 模式翻译卡固定约半高(两张网页卡各自滚动,不抢触控板);
/// - 最下方长卡吃掉剩余高度;
/// - 单击标题栏 = 折叠成一行预览 / 展开;双击 = 这张填满、其余折叠;
/// - 没有展开的长卡时窗口收缩到内容高度(顶边不动),再展开长卡恢复原高度。
struct LookupCardLayout: Equatable {

    enum Sizing: Equatable {
        /// 贴合内容(短卡)。
        case fitContent
        /// 固定占可用高度的比例(AI 模式翻译卡)。
        case fixedFraction(CGFloat)
        /// 吃剩余高度(长卡)。
        case fill
    }

    struct Card: Equatable {
        let id: LookupCardID
        var sizing: Sizing
        /// 卡片正文的自然高度(不含标题栏)。
        var contentHeight: CGFloat = 0
        var isCollapsed = false
    }

    struct Metrics: Equatable {
        var titleHeight: CGFloat = 34
        var gap: CGFloat = 6
        var padding: CGFloat = 6
        /// 短卡最多占基准高度的比例。
        var maxFitFraction: CGFloat = 0.5
        /// 长卡正文最小高度。
        var minFillBody: CGFloat = 120
    }

    var cards: [Card]
    /// 用户偏好的窗口高度(拖拽缩放后记住)。
    var baseHeight: CGFloat
    var metrics = Metrics()
    /// 双击「填满」的卡(nil = 普通布局)。
    private(set) var filledID: LookupCardID?

    init(cards: [Card], baseHeight: CGFloat, metrics: Metrics = Metrics()) {
        self.cards = cards
        self.baseHeight = baseHeight
        self.metrics = metrics
    }

    func card(_ id: LookupCardID) -> Card? { cards.first { $0.id == id } }

    // MARK: 交互

    /// 单击标题栏:折叠 ↔ 展开。退出「填满」模式(其余卡保持当前折叠状态)。
    mutating func toggleCollapse(_ id: LookupCardID) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        filledID = nil
        cards[index].isCollapsed.toggle()
    }

    /// 双击标题栏:这张展开并填满窗口,其余折叠;再双击同一张 = 还原(全部展开)。
    mutating func toggleFill(_ id: LookupCardID) {
        guard cards.contains(where: { $0.id == id }) else { return }
        if filledID == id {
            filledID = nil
            for i in cards.indices { cards[i].isCollapsed = false }
            return
        }
        filledID = id
        for i in cards.indices { cards[i].isCollapsed = cards[i].id != id }
    }

    mutating func setContentHeight(_ height: CGFloat, for id: LookupCardID) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].contentHeight = max(0, height)
    }

    // MARK: 尺寸

    private var chrome: CGFloat {
        metrics.padding * 2 + metrics.gap * CGFloat(max(0, cards.count - 1))
    }

    /// 基准高度下卡片可分配的总高度。
    private var baseAvailable: CGFloat { max(0, baseHeight - chrome) }

    /// 不吃剩余高度的卡的固定高度(折叠 = 标题栏)。fill 卡返回 nil。
    private func intrinsicHeight(of card: Card) -> CGFloat? {
        if card.isCollapsed { return metrics.titleHeight }
        switch card.sizing {
        case .fitContent:
            // 与别的展开卡同窗时封顶半高;独占窗口(其余卡都折叠 / 只有它)时可以长到基准高度,
            // 长译文不必在半个窗口里滚动
            let sharesWindow = cards.contains { $0.id != card.id && !$0.isCollapsed }
            let othersHeight = CGFloat(cards.filter { $0.id != card.id }.count) * metrics.titleHeight
            let cap = sharesWindow
                ? max(metrics.titleHeight, (baseHeight * metrics.maxFitFraction).rounded())
                : max(metrics.titleHeight, baseAvailable - othersHeight)
            return min(metrics.titleHeight + card.contentHeight.rounded(.up), cap)
        case .fixedFraction(let fraction):
            return max(metrics.titleHeight * 2, (baseAvailable * fraction).rounded())
        case .fill:
            return nil
        }
    }

    /// 有展开的长卡或处于填满模式 → 用基准高度;否则收缩到内容高度。
    var windowHeight: CGFloat {
        if filledID != nil { return baseHeight }
        if cards.contains(where: { $0.intrinsicIsFill && !$0.isCollapsed }) { return baseHeight }
        let sum = cards.reduce(CGFloat(0)) { $0 + (intrinsicHeight(of: $1) ?? metrics.titleHeight) }
        return min(baseHeight, chrome + sum)
    }

    /// 各卡高度(与 cards 同序),总和 = windowHeight − 边距与间隙。
    var heights: [CGFloat] {
        let available = max(0, windowHeight - chrome)
        if let filledID {
            let others = CGFloat(cards.count - 1) * metrics.titleHeight
            return cards.map { $0.id == filledID ? max(metrics.titleHeight, available - others) : metrics.titleHeight }
        }
        var result = cards.map { intrinsicHeight(of: $0) }
        let fixed = result.compactMap { $0 }.reduce(0, +)
        let fillCount = result.filter { $0 == nil }.count
        if fillCount > 0 {
            let share = max(metrics.titleHeight + metrics.minFillBody, (available - fixed) / CGFloat(fillCount))
            result = result.map { $0 ?? share.rounded(.down) }
        }
        return result.map { $0 ?? metrics.titleHeight }
    }

    /// 自上而下的卡片 y 区间(左上原点,flipped 坐标):(minY, height)。
    var slots: [(id: LookupCardID, minY: CGFloat, height: CGFloat)] {
        var y = metrics.padding
        var result: [(LookupCardID, CGFloat, CGFloat)] = []
        for (card, height) in zip(cards, heights) {
            result.append((card.id, y, height))
            y += height + metrics.gap
        }
        return result
    }
}

private extension LookupCardLayout.Card {
    var intrinsicIsFill: Bool { sizing == .fill }
}
