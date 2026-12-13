import AppKit
import Combine
import SwiftUI
import C2SCore

// MARK: - 托盘项

/// F21 托盘项(运行期状态,重启不恢复;「截图历史」列后续,spec S3)。
/// 内存纪律:只持有「已编码 Data + 降采样缩略图」,绝不拿原始 CGImage。
/// 托盘累计超过常驻预算后，旧 Data 会异步落到专用临时文件并按需映射读取。
@MainActor
public final class TrayShotItem: ObservableObject, Identifiable {
    public let id = UUID()
    /// 降采样缩略图(≤480px,重绘所得,与原帧解耦)。Done 后更新为标注版。
    @Published private(set) var thumbnail: CGImage
    private(set) var pointSize: CGSize
    /// 交付格式的完整编码数据(💾/拖出/编辑器解码都用它,不持原始 CGImage)。
    /// 已溢写的旧项通过 mmap 风格读取，不重新永久驻留在托盘模型中。
    private var residentData: Data?
    private var spillURL: URL?
    private var storageRevision = 0
    private var spillPending = false

    var data: Data {
        if let residentData { return residentData }
        guard let spillURL else { return Data() }
        return (try? Data(contentsOf: spillURL, options: .mappedIfSafe)) ?? Data()
    }

    var residentByteCount: Int { residentData?.count ?? 0 }

    struct SpillRequest {
        let revision: Int
        let data: Data
        let url: URL
    }
    /// "png" / "jpg"(交付时按设置与 forcePNG 定死,spec §6)。
    let ext: String
    /// 已落盘路径(nil = 未落盘;💾 或拖出时现场写)。
    @Published var fileURL: URL?
    /// 拖出用临时文件(未落盘项拖拽开始时现场写入,spec S3)。
    var dragTempURL: URL?
    /// 截取区域的 AppKit 全局原位(F23 钉图「原位」;nil = 不可知)。
    let originGlobal: CGRect?
    /// F22 关窗后保留的编辑状态(spec S4:重开回到同一文档继续编辑)。
    /// 只存纯值文档 + 原始编码 Data——**不存 EditorModel/解码位图**
    /// (5K 位图 ~56MB,关窗必须释放;内存纪律同上)。
    struct EditorState {
        var document: AnnotationDocument
        var committedDocument: AnnotationDocument
        /// 第一次打开编辑器时的原始编码图(Done 会把 item.data 覆盖为压平版,
        /// 续编必须回到未压平的底图)。
        let sourceData: Data
        let sourcePointSize: CGSize
    }
    var editorState: EditorState?

    /// F25 录制产物(视频 / GIF / 实况照片)。nil = 截图。
    /// 录制产物一律是磁盘文件(体积大),不持有内存 Data,也不进标注编辑器、不钉图。
    struct Recording {
        let format: SettingsStore.RecordFormat
        var duration: Double
        /// 实况照片已存进「照片」App。
        let savedToPhotos: Bool
        /// 本次录制的临时工作目录(母带、配对文件、未保存的产物);托盘项移除时整个删掉。
        let workDirectory: URL
        /// 交付物当前位置:已保存 = 截图文件夹,未保存 = 工作目录。
        var mediaURL: URL
        /// false = 只存进了「照片」,没有能另存的单文件(💾 改为打开「照片」)。
        let exportable: Bool
        /// 预览播放用(实况照片 = 配对 MOV;nil = mediaURL)。
        var previewURL: URL?

        init(format: SettingsStore.RecordFormat, duration: Double, savedToPhotos: Bool,
             workDirectory: URL, mediaURL: URL, exportable: Bool, previewURL: URL? = nil) {
            self.format = format
            self.duration = duration
            self.savedToPhotos = savedToPhotos
            self.workDirectory = workDirectory
            self.mediaURL = mediaURL
            self.exportable = exportable
            self.previewURL = previewURL
        }
    }
    @Published var recording: Recording?

    init(thumbnail: CGImage, pointSize: CGSize, data: Data, ext: String, fileURL: URL?,
         originGlobal: CGRect? = nil) {
        self.thumbnail = thumbnail
        self.pointSize = pointSize
        self.residentData = data
        self.ext = ext
        self.fileURL = fileURL
        self.originGlobal = originGlobal
    }

    /// Done 交付后同步(spec S4:托盘缩略图更新为标注后版本;裁剪会改 pointSize)。
    func updateFlattened(data: Data, thumbnail: CGImage, pointSize: CGSize) {
        storageRevision &+= 1
        spillPending = false
        discardSpillFile()
        residentData = data
        self.thumbnail = thumbnail
        self.pointSize = pointSize
        dragTempURL = nil // 旧临时文件内容已过期
    }

    /// 剪辑后刷新录制卡片(缩略图、时长)。
    func updateRecording(thumbnail: CGImage?, duration: Double) {
        if let thumbnail { self.thumbnail = thumbnail }
        recording?.duration = duration
    }

    func beginSpill() -> SpillRequest? {
        guard recording == nil, !spillPending, spillURL == nil, let residentData else { return nil }
        spillPending = true
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RinggoTray", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("image.\(ext)")
        return SpillRequest(revision: storageRevision, data: residentData, url: url)
    }

    func completeSpill(_ request: SpillRequest, succeeded: Bool) {
        spillPending = false
        guard succeeded, request.revision == storageRevision else {
            if succeeded {
                try? FileManager.default.removeItem(at: request.url.deletingLastPathComponent())
            }
            return
        }
        spillURL = request.url
        residentData = nil
    }

    func discardTemporaryStorage() {
        storageRevision &+= 1
        spillPending = false
        discardSpillFile()
        // 录制的工作目录只剩临时文件(已保存的产物早挪到截图文件夹了)
        if let work = recording?.workDirectory {
            try? FileManager.default.removeItem(at: work)
        }
    }

    private func discardSpillFile() {
        guard let spillURL else { return }
        try? FileManager.default.removeItem(at: spillURL.deletingLastPathComponent())
        self.spillURL = nil
    }
}

// MARK: - 托盘控制器

/// F21 Quick Access 托盘(spec S3):快门所在屏左下角、不抢焦点、最新在上堆叠、
/// 悬停出动作、拖出即移除、点「+n」展开纵列。单实例:多屏连拍时整叠迁移。
@MainActor
public final class QuickAccessTray: ObservableObject {

    @Published private(set) var items: [TrayShotItem] = [] // 最新在前
    @Published var expanded = false
    /// 悬停托盘 = 暂停所有自动收起计时(spec S3)+ 堆叠扇开(v2)。
    @Published var panelHovered = false {
        didSet { updateGlobalAutoDismissPause() }
    }
    /// v2(2026-07-17 用户拍板):悬停中的卡片升到最上层——被压住的图也点得到。
    @Published var hoveredCardID: UUID?
    /// 截图工具用:这张卡出现时直接按「悬停中」渲染(真实鼠标不可控)。
    var previewHoverID: UUID?

    static let visibleStackCount = 5
    /// 完整编码图累计常驻上限；超限时保留托盘项与缩略图，只把较旧原图溢写磁盘。
    static let maxResidentDataBytes = 256 * 1_024 * 1_024

    /// F22:点卡片/✏️ = 打开编辑器(coordinator 注入,spec S3)。
    var onOpenItem: ((TrayShotItem) -> Void)?
    /// F23:📌 = 钉图(coordinator 注入)。
    var onPinItem: ((TrayShotItem) -> Void)?
    /// 托盘项被移除(coordinator 用来关掉对应的录制预览窗)。
    var onItemRemoved: ((TrayShotItem) -> Void)?

    private let settings: SettingsStore
    private var panel: NSPanel?
    private var hostingView: NSHostingView<TrayRootView>?
    /// 当前停靠屏(AppKit 全局 frame;新快门迁移,spec S3 单实例)。
    private var screenFrame: CGRect?
    private var hiddenForCapture = false
    private var dismissWorkItems: [UUID: DispatchWorkItem] = [:]
    private struct AutoDismissState {
        var remaining: TimeInterval
        var deadline: Date?
        var generation = UUID()
    }
    private var dismissStates: [UUID: AutoDismissState] = [:]
    /// 编辑器等“单项暂停”不能被鼠标进出托盘的全局恢复覆盖。
    private var individuallyPausedItemIDs: Set<UUID> = []
    /// 右键菜单弹出后鼠标会离开 panel；菜单关闭前仍应暂停计时。
    private var contextMenuPresented = false
    private var autoDismissSettingsCancellable: AnyCancellable?

    init(settings: SettingsStore) {
        self.settings = settings
        autoDismissSettingsCancellable = settings.$shotTrayAutoDismiss
            .combineLatest(settings.$shotTrayAutoDismissSeconds)
            .dropFirst()
            .sink { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.resetAutoDismissTimersForCurrentSettings()
                }
            }
    }

    // MARK: 增删

    func add(_ item: TrayShotItem, on screenFrame: CGRect) {
        items.insert(item, at: 0)
        self.screenFrame = screenFrame // 整叠迁移到快门所在屏
        dismissStates[item.id] = AutoDismissState(remaining: configuredAutoDismissDelay())
        scheduleAutoDismiss(for: item)
        enforceResidentDataBudget()
        layoutPanel()
    }

    func remove(_ item: TrayShotItem) {
        dismissWorkItems.removeValue(forKey: item.id)?.cancel()
        dismissStates.removeValue(forKey: item.id)
        individuallyPausedItemIDs.remove(item.id)
        items.removeAll { $0.id == item.id }
        onItemRemoved?(item)
        item.discardTemporaryStorage()
        if items.count <= Self.visibleStackCount { expanded = false }
        layoutPanel()
    }

    func removeAll() {
        let removedItems = items
        for work in dismissWorkItems.values { work.cancel() }
        dismissWorkItems.removeAll()
        dismissStates.removeAll()
        individuallyPausedItemIDs.removeAll()
        items.removeAll()
        for item in removedItems {
            onItemRemoved?(item)
            item.discardTemporaryStorage()
        }
        expanded = false
        layoutPanel()
    }

    /// 💾:未落盘 = 立即按模板落盘(失败原生报错,不静默吞);已落盘 = 在 Finder 中显示。
    func saveOrReveal(_ item: TrayShotItem) {
        if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        if let recording = item.recording, !recording.exportable {
            // 只存进了「照片」的实况照片:没有单文件可存,直接打开「照片」
            if let photos = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") {
                NSWorkspace.shared.openApplication(at: photos, configuration: .init())
            }
            return
        }
        _ = save(item)
    }

    @discardableResult
    private func save(_ item: TrayShotItem) -> URL? {
        let directory = settings.shotSaveDirectoryURL
        if var recording = item.recording {
            // 录制产物已在磁盘(工作目录):按模板挪进截图文件夹
            guard recording.exportable else { return nil }
            do {
                let destination = try RecordingController.uniqueDestination(
                    ext: item.ext, in: directory, template: settings.shotFilenameTemplate)
                try RecordingExporter.moveReplacing(recording.mediaURL, to: destination)
                recording.mediaURL = destination
                item.recording = recording
                item.fileURL = destination
                return destination
            } catch {
                ShotPipeline.presentSaveError(error, directory: directory)
                return nil
            }
        }
        do {
            item.fileURL = try ShotPipeline.writeData(item.data, ext: item.ext,
                                                      directory: directory,
                                                      template: settings.shotFilenameTemplate)
            return item.fileURL
        } catch {
            ShotPipeline.presentSaveError(error, directory: directory)
            return nil
        }
    }

    /// 剪贴板写文件 URL 列表，因此 Finder/邮件等目标能一次粘贴多张图。
    func copyFiles(_ selectedItems: [TrayShotItem]) {
        let urls = selectedItems.compactMap { fileURLForDrag($0) }
        guard !urls.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    /// Finder 只能可靠显示磁盘文件；未自动保存的项先落到用户设置的截图目录。
    func revealInFinder(_ selectedItems: [TrayShotItem]) {
        let urls = selectedItems.compactMap { item -> URL? in
            if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            return save(item)
        }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func contextMenu(for item: TrayShotItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if item.recording != nil {
            menu.addItem(TrayClosureMenuItem(
                title: L10n.t("tray.preview", "预览"), systemImage: "play.rectangle") {
                    [weak self, weak item] in guard let item else { return }; self?.onOpenItem?(item)
                })
        } else {
            menu.addItem(TrayClosureMenuItem(
                title: L10n.t("tray.annotate", "标注"), systemImage: "pencil.tip.crop.circle") {
                    [weak self, weak item] in guard let item else { return }; self?.onOpenItem?(item)
                })
            menu.addItem(TrayClosureMenuItem(
                title: L10n.t("tray.pin", "钉在屏幕上"), systemImage: "pin") {
                    [weak self, weak item] in guard let item else { return }; self?.onPinItem?(item)
                })
        }
        menu.addItem(.separator())
        menu.addItem(TrayClosureMenuItem(
            title: L10n.t("tray.menu.copy", "复制"), systemImage: "doc.on.doc") {
                [weak self, weak item] in guard let item else { return }; self?.copyFiles([item])
            })
        if items.count > 1 {
            let count = items.count
            menu.addItem(TrayClosureMenuItem(
                title: L10n.f("tray.menu.copy_all", "复制全部 %d 个文件", count),
                systemImage: "square.on.square") { [weak self] in
                    guard let self else { return }; self.copyFiles(self.items)
                })
        }
        menu.addItem(TrayClosureMenuItem(
            title: L10n.t("tray.reveal", "在 Finder 中显示"), systemImage: "folder") {
                [weak self, weak item] in guard let item else { return }; self?.revealInFinder([item])
            })
        if items.count > 1 {
            menu.addItem(TrayClosureMenuItem(
                title: L10n.t("tray.menu.reveal_all", "在 Finder 中显示全部"),
                systemImage: "folder.badge.plus") { [weak self] in
                    guard let self else { return }; self.revealInFinder(self.items)
                })
        }
        menu.addItem(.separator())
        menu.addItem(TrayClosureMenuItem(
            title: L10n.t("tray.menu.close", "关闭"), systemImage: "xmark") {
                [weak self, weak item] in guard let item else { return }; self?.remove(item)
            })
        if items.count > 1 {
            menu.addItem(TrayClosureMenuItem(
                title: L10n.t("tray.menu.close_all", "全部关闭"), systemImage: "xmark.circle") {
                    [weak self] in self?.removeAll()
                })
        }
        return menu
    }

    func setContextMenuPresented(_ presented: Bool) {
        contextMenuPresented = presented
        updateGlobalAutoDismissPause()
    }

    func setExpanded(_ value: Bool) {
        expanded = value
        layoutPanel()
    }

    func item(id: UUID) -> TrayShotItem? {
        items.first { $0.id == id }
    }

    /// 外部(编辑器 Done)改了缩略图/尺寸后重排面板。
    func refreshLayout() {
        enforceResidentDataBudget()
        layoutPanel()
    }

    /// 不驱逐用户仍能看见的托盘项；只把旧项的完整编码 Data 异步溢写到临时目录。
    /// 后续保存、拖出、编辑时由 TrayShotItem 按需映射读取。
    private func enforceResidentDataBudget() {
        var projectedBytes = items.reduce(0) { $0 + $1.residentByteCount }
        guard projectedBytes > Self.maxResidentDataBytes else { return }
        for item in items.reversed() where projectedBytes > Self.maxResidentDataBytes {
            guard let request = item.beginSpill() else { continue }
            projectedBytes -= request.data.count
            // 强持有到写入回主线程收尾：用户若在写入中移除卡片，revision 门会
            // 删除迟到文件，避免临时目录遗留一份无人引用的大图。
            Task.detached(priority: .utility) { [item] in
                var succeeded = false
                do {
                    try FileManager.default.createDirectory(
                        at: request.url.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try request.data.write(to: request.url, options: .atomic)
                    succeeded = true
                } catch {
                    try? FileManager.default.removeItem(
                        at: request.url.deletingLastPathComponent())
                }
                await item.completeSpill(request, succeeded: succeeded)
            }
        }
    }

    // MARK: 拖出(spec S3:拖走就是拿走)

    /// 拖拽开始:保证有可拖的文件 URL(未落盘 → 现场写临时文件,
    /// 比 NSFilePromiseProvider 兼容面广)。失败报错并返回 nil(不启动拖拽)。
    func fileURLForDrag(_ item: TrayShotItem) -> URL? {
        if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) { return url }
        if let recording = item.recording {
            // 录制产物本来就在磁盘上;只存进「照片」的实况照片拖出配对视频
            return FileManager.default.fileExists(atPath: recording.mediaURL.path)
                ? recording.mediaURL : nil
        }
        if let url = item.dragTempURL, FileManager.default.fileExists(atPath: url.path) { return url }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RinggoDrag", isDirectory: true)
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
        do {
            item.dragTempURL = try ShotPipeline.writeData(item.data, ext: item.ext,
                                                          directory: dir,
                                                          template: settings.shotFilenameTemplate)
            return item.dragTempURL
        } catch {
            ShotPipeline.presentSaveError(error, directory: dir)
            return nil
        }
    }

    func dragEnded(_ item: TrayShotItem, completed: Bool) {
        if completed { remove(item) }
    }

    // MARK: 自动收起(spec S3:默认关;开 = N 秒后托盘项消失,悬停暂停)

    private func configuredAutoDismissDelay() -> TimeInterval {
        TimeInterval(max(1, settings.shotTrayAutoDismissSeconds))
    }

    private var globallyPausesAutoDismiss: Bool {
        panelHovered || contextMenuPresented
    }

    private func scheduleAutoDismiss(for item: TrayShotItem) {
        guard settings.shotTrayAutoDismiss,
              !globallyPausesAutoDismiss,
              !individuallyPausedItemIDs.contains(item.id) else { return }
        var state = dismissStates[item.id]
            ?? AutoDismissState(remaining: configuredAutoDismissDelay())
        let delay = max(0.01, state.remaining)
        let generation = UUID()
        state.generation = generation
        state.deadline = Date().addingTimeInterval(delay)
        dismissStates[item.id] = state
        let work = DispatchWorkItem { [weak self, weak item] in
            MainActor.assumeIsolated {
                guard let self, let item else { return }
                guard self.dismissStates[item.id]?.generation == generation else { return }
                self.remove(item)
            }
        }
        dismissWorkItems[item.id]?.cancel()
        dismissWorkItems[item.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pauseAutoDismiss(forIDs ids: Set<UUID>) {
        let now = Date()
        for id in ids {
            dismissWorkItems.removeValue(forKey: id)?.cancel()
            guard var state = dismissStates[id] else { continue }
            if let deadline = state.deadline {
                state.remaining = max(0.01, deadline.timeIntervalSince(now))
            }
            state.deadline = nil
            state.generation = UUID()
            dismissStates[id] = state
        }
    }

    private func updateGlobalAutoDismissPause() {
        if globallyPausesAutoDismiss {
            pauseAutoDismiss(forIDs: Set(items.map(\.id)))
        } else {
            resumeAutoDismiss()
        }
    }

    /// F22:编辑器打开期间暂停该项的自动收起——编辑中托盘项凭空消失会连
    /// 文档一起丢(spec S4「不保存仍可重开继续」的前提是项还在)。
    func pauseAutoDismiss(for id: UUID) {
        individuallyPausedItemIDs.insert(id)
        pauseAutoDismiss(forIDs: [id])
    }

    /// 编辑器关窗后恢复计时(设置开着才会真排)。
    func resumeAutoDismiss(for id: UUID) {
        guard let item = item(id: id) else { return }
        individuallyPausedItemIDs.remove(id)
        scheduleAutoDismiss(for: item)
    }

    private func resumeAutoDismiss() {
        guard settings.shotTrayAutoDismiss else { return }
        for item in items where !individuallyPausedItemIDs.contains(item.id) {
            scheduleAutoDismiss(for: item)
        }
    }

    private func resetAutoDismissTimersForCurrentSettings() {
        pauseAutoDismiss(forIDs: Set(items.map(\.id)))
        let delay = configuredAutoDismissDelay()
        for item in items {
            dismissStates[item.id] = AutoDismissState(remaining: delay)
        }
        resumeAutoDismiss()
    }

    /// 测试钩子：验证全局悬停恢复不会误启动“编辑中”的单项计时。
    var scheduledAutoDismissItemIDs: Set<UUID> { Set(dismissWorkItems.keys) }

    // MARK: 抓屏避让(spec §10:冻结帧不含托盘)

    func hideForCapture() {
        guard !hiddenForCapture else { return }
        hiddenForCapture = true
        panel?.orderOut(nil)
    }

    func restoreAfterCapture() {
        guard hiddenForCapture else { return }
        hiddenForCapture = false
        layoutPanel()
    }

    // MARK: 面板(spec S3 checklist:AppKit 暗坑都在这)

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(contentRect: .zero,
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        p.hidesOnDeactivate = false          // 默认 true:app 失活托盘会凭空消失
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.animationBehavior = .none
        p.isReleasedWhenClosed = false
        // 必须最后设 level 且不碰 isFloatingPanel(它会把 level 重置回 .floating):
        // 托盘要高于覆盖层(.screenSaver)——圈选 📸 后托盘得盖在覆盖层上(spec §10),
        // 同级靠 order 压层不可靠。
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        assert(p.level.rawValue == NSWindow.Level.screenSaver.rawValue + 1)
        panel = p
        return p
    }

    private func layoutPanel() {
        guard !items.isEmpty else {
            panel?.orderOut(nil)
            expanded = false
            return
        }
        let panel = ensurePanel()
        let root = TrayRootView(tray: self, reduceEffects: settings.reduceEffects)
        if let hostingView {
            hostingView.rootView = root
        } else {
            let hv = NSHostingView(rootView: root)
            hostingView = hv
            panel.contentView = hv
        }
        guard let hostingView else { return }
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        // 停靠在可见区(visibleFrame):托盘层级高于 Dock,用整屏 frame 会压住 Dock 角落图标
        let frame = screenFrame ?? NSScreen.main?.frame ?? .zero
        let anchor = NSScreen.screens.first(where: { $0.frame == frame })?.visibleFrame ?? frame
        // margin 量的是「卡片边缘 → 可见区边缘」;窗口四周还有一圈透明的阴影留白
        // (TrayRootView.shadowInsets),窗口原点要把这圈留白让出去,卡片才落在原位。
        let margin: CGFloat = 18
        let insets = TrayRootView.shadowInsets
        let x: CGFloat
        switch settings.shotTrayCorner {
        case .bottomLeft: x = anchor.minX + margin - insets.leading
        case .bottomRight: x = anchor.maxX - margin - size.width + insets.trailing
        }
        panel.setFrame(CGRect(x: x, y: anchor.minY + margin - insets.bottom,
                              width: size.width, height: size.height),
                       display: true)
        if !hiddenForCapture {
            panel.orderFrontRegardless()
        }
    }
}

// MARK: - SwiftUI 内容

/// 托盘根视图:折叠 = 错位堆叠(最新在上)+「+n」徽标;展开 = 可滚动纵列。
/// v2 堆叠交互(2026-07-17 用户拍板):鼠标进托盘 → 扇开(每张露出一条可指的边),
/// 悬停哪张哪张升到最上层 + 微放大——被压住的图也能点/拖/出动作;弹簧动画,
/// 减弱动态一律直切。
struct TrayRootView: View {
    @ObservedObject var tray: QuickAccessTray
    let reduceEffects: Bool

    private static var cardWidth: CGFloat { TrayCardView.size.width }
    private static var cardHeight: CGFloat { TrayCardView.size.height }
    /// 平时紧凑 / 悬停扇开 的错位间距(v2.1 用户反馈:平时也要看得出层数)。
    private static let idleOffset: CGFloat = 18
    private static let fanOffset: CGFloat = 34

    /// 阴影留白(v3,2026-09-29 用户反馈「周边很生硬」):窗口必须比卡片大出投影的
    /// 完整衰减范围。旧版只留 12pt,而弥散影 radius 18 + y 8 要 ~26pt 才淡到 0,
    /// 投影被窗口矩形边界整整齐齐切断 = 卡片周围一圈灰色硬边。
    /// 底部最多(投影向下偏),两侧兼顾悬停放大;透明像素不吃点击。
    static let shadowInsets = EdgeInsets(top: 22, leading: 34, bottom: 42, trailing: 34)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motionReduced: Bool { reduceEffects || reduceMotion }
    private var spring: Animation? {
        motionReduced ? nil : .spring(response: 0.32, dampingFraction: 0.8)
    }

    var body: some View {
        Group {
            if tray.expanded {
                expandedList
            } else {
                collapsedStack
                    .onHover { tray.panelHovered = $0 }
                    .padding(Self.shadowInsets)
            }
        }
    }

    private var collapsedStack: some View {
        let visible = Array(tray.items.prefix(QuickAccessTray.visibleStackCount))
        let hiddenCount = tray.items.count - visible.count
        let fanned = tray.panelHovered
        let spacing = fanned ? Self.fanOffset : Self.idleOffset
        // 高度按扇开状态预留(空白区不吃点击,SwiftUI 命中测试放行):
        // 窗口 frame 不用随悬停伸缩,动画只发生在内容层
        let reservedHeight = Self.cardHeight
            + CGFloat(max(0, QuickAccessTray.visibleStackCount - 1)) * Self.fanOffset
        return ZStack(alignment: .bottom) {
            ForEach(Array(visible.enumerated().reversed()), id: \.element.id) { index, item in
                let hovered = tray.hoveredCardID == item.id
                TrayCardView(item: item, tray: tray, interactive: true,
                             depth: hovered ? 0 : index, fanned: fanned, lifted: hovered,
                             motionReduced: motionReduced)
                    .scaleEffect(hovered ? 1.03
                                 : 1 - CGFloat(index) * (fanned ? 0.015 : 0.035),
                                 anchor: .bottom)
                    .offset(y: -CGFloat(index) * spacing)
                    // 悬停升顶:默认新图在上(index 小 z 大),被指到的直接拔到 100
                    .zIndex(hovered ? 100 : Double(visible.count - index))
                    .transition(motionReduced
                                ? .opacity
                                : .asymmetric(
                                    insertion: .move(edge: .bottom)
                                        .combined(with: .scale(scale: 0.88, anchor: .bottom))
                                        .combined(with: .opacity),
                                    removal: .scale(scale: 0.85).combined(with: .opacity)))
            }
        }
        .frame(width: Self.cardWidth, height: reservedHeight, alignment: .bottom)
        // 「+n」固定在预留区右上角:不随扇开移动——跟着堆叠顶走的话,鼠标一靠近
        // 触发扇开,徽标就从指针底下逃走了
        .overlay(alignment: .topTrailing) {
            if hiddenCount > 0 {
                Button {
                    tray.setExpanded(true)
                } label: {
                    Text(verbatim: "+\(hiddenCount)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .trayChromeGlass(in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(TrayPressStyle())
                .help(L10n.t("tray.expand", "展开全部"))
                .offset(x: 6, y: -6)
                .transition(.opacity)
            }
        }
        .animation(spring, value: fanned)
        .animation(spring, value: tray.hoveredCardID)
        .animation(spring, value: tray.items.map(\.id))
    }

    private var expandedList: some View {
        let listHeight = min(CGFloat(tray.items.count) * (Self.cardHeight + 10) + 16, 540)
        let viewportHeight = listHeight + Self.shadowInsets.bottom - 8
        return VStack(alignment: .trailing, spacing: 2) {
            Button {
                tray.setExpanded(false)
            } label: {
                Label(L10n.t("tray.collapse", "收起"), systemImage: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .trayChromeGlass(in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(TrayPressStyle())
            .padding(.trailing, Self.shadowInsets.trailing)
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(tray.items) { item in
                        TrayCardView(item: item, tray: tray, interactive: true,
                                     motionReduced: motionReduced)
                    }
                }
                // 阴影留白放在滚动内容里:ScrollView 会按自身边界裁剪,
                // 留白在外面等于白留
                .padding(.horizontal, Self.shadowInsets.leading)
                .padding(.top, 8)
                .padding(.bottom, Self.shadowInsets.bottom - 8)
            }
            .frame(width: Self.cardWidth + Self.shadowInsets.leading + Self.shadowInsets.trailing,
                   height: viewportHeight)
            // 上下边缘渐隐(定长,只落在留白里):滚动时卡片与投影柔和地没入,
            // 不在视口边界上一刀切;不滚动时不碰卡片本身
            .mask(
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 8 / viewportHeight),
                    .init(color: .black, location: 1 - 30 / viewportHeight),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            )
            .onHover { tray.panelHovered = $0 }
        }
        .padding(.top, Self.shadowInsets.top)
    }
}

/// 单张托盘卡:缩略图 + 悬停动作(✏️ 💾 📌 / 左上 ×)+ 整卡拖出。
/// 命中链:动作按钮区由 TrayDragNSView.hitTest 主动放行(exclusion),
/// 否则 AppKit 会把点击全喂给拖拽层,SwiftUI 按钮永远点不到。
///
/// v3 外观(2026-09-29):缩略图满铺圆角卡——非 16:10 的图(竖图、长条图)两侧
/// 不再是灰色材质框,而是同图放大模糊铺底,前景完整显示原图;多层软投影
/// (贴地 hairline + 中距 + 大弥散),悬停时整卡抬起、投影加深。
private struct TrayCardView: View {
    @ObservedObject var item: TrayShotItem
    let tray: QuickAccessTray
    let interactive: Bool
    /// 堆叠里被压在后面的层数(0 = 最上层 / 被指到的那张):后层略压暗出纵深。
    var depth: Int = 0
    var fanned: Bool = false
    /// 悬停升顶(投影加深,像被拿起来)。
    var lifted: Bool = false
    var motionReduced: Bool = false

    @State private var hovering = false

    static let size = CGSize(width: 200, height: 126)
    static let cornerRadius: CGFloat = 12
    private static let buttonSize: CGFloat = 28
    private static let closeSize: CGFloat = 22

    /// 放行给 SwiftUI 按钮的矩形(卡片内 SwiftUI 左上原点坐标;拖拽层按它放行点击)。
    /// 底部动作胶囊:三键 28×3 + 间距 2×2 + 内边距 3×2 = 94,留余量取 108×40。
    static let actionsRect = CGRect(x: (size.width - 108) / 2, y: size.height - 8 - 40,
                                    width: 108, height: 40)
    /// 左上角关闭钮(22pt 圆,6pt 内缩),命中区放宽到 32。
    static let closeRect = CGRect(x: 1, y: 1, width: 32, height: 32)

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            thumbnail
            // 悬停压暗:上下两端各一道渐变,保证白色按钮在亮图上也读得清
            LinearGradient(stops: [
                .init(color: .black.opacity(0.30), location: 0),
                .init(color: .black.opacity(0), location: 0.34),
                .init(color: .black.opacity(0), location: 0.52),
                .init(color: .black.opacity(0.46), location: 1),
            ], startPoint: .top, endPoint: .bottom)
            .opacity(interactive && hovering ? 1 : 0)
            .allowsHitTesting(false)
            // 后层压暗(扇开时减弱,好让被压住的图看得清)
            Color.black
                .opacity(Double(depth) * (fanned ? 0.04 : 0.09))
                .allowsHitTesting(false)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(shape)
        .overlay(
            // 内高光描边:上亮下暗,给卡片一个玻璃般的边
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.10)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5)
        )
        .background(cardShadow)
        .overlay {
            if interactive {
                TrayDragSurface(item: item, tray: tray, actionsVisible: hovering)
            }
        }
        .overlay(alignment: .bottomLeading) {
            // 录制角标:时长 / GIF / LIVE。悬停时让位给动作条
            if let recording = item.recording, !(interactive && hovering) {
                HStack(spacing: 4) {
                    Image(systemName: recording.format == .video ? "play.fill" : recording.format.symbol)
                        .font(.system(size: 8.5, weight: .bold))
                    Text(verbatim: RecordingBadge.text(for: recording))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .trayGlass(in: Capsule())
                .padding(7)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .topLeading) {
            if interactive && hovering {
                closeButton
                    .padding(6)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if interactive && hovering {
                actions
                    .padding(.bottom, 8)
                    .transition(motionReduced
                                ? .opacity
                                : .opacity.combined(with: .offset(y: 4)))
            }
        }
        .animation(motionReduced ? nil : .easeOut(duration: 0.16), value: hovering)
        .frame(width: Self.size.width, height: Self.size.height)
        .onAppear { if tray.previewHoverID == item.id { hovering = true } }
        .onHover { isHovering in
            hovering = isHovering
            // 升顶信号(v2):进 = 记我;出 = 只清自己(别把别张刚设的清掉)
            if isHovering {
                tray.hoveredCardID = item.id
            } else if tray.hoveredCardID == item.id {
                tray.hoveredCardID = nil
            }
        }
    }

    /// 底图:同图放大模糊铺满 + 前景等比完整显示。模糊层 opaque 避免边缘发虚透底;
    /// 前景在留边时带一点投影,和模糊底分出层次(16:10 附近的图留边为零,看不出来)。
    private var thumbnail: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            Image(decorative: item.thumbnail, scale: 1)
                .resizable()
                .scaledToFill()
                .frame(width: Self.size.width, height: Self.size.height)
                .blur(radius: 16, opaque: true)
                .saturation(1.15)
                .overlay(Color.black.opacity(0.10))
            Image(decorative: item.thumbnail, scale: 1)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: Self.size.width, height: Self.size.height)
                .shadow(color: .black.opacity(0.22), radius: 5, y: 1)
        }
    }

    /// 三层投影画在与卡片同形的底板上(不是给整个内容加 .shadow,
    /// 否则前景图、渐变各自再投一遍影)。底板颜色取卡片底色,圆角抗锯齿处不漏黑边。
    private var cardShadow: some View {
        shape
            .fill(Color(nsColor: .windowBackgroundColor))
            .shadow(color: .black.opacity(0.16), radius: 0.5, y: 0.5)
            .shadow(color: .black.opacity(lifted ? 0.14 : 0.10), radius: lifted ? 8 : 5,
                    y: lifted ? 4 : 2)
            .shadow(color: .black.opacity(lifted ? 0.26 : 0.18), radius: lifted ? 22 : 16,
                    y: lifted ? 14 : 9)
    }

    private var closeButton: some View {
        // 说实话:没保存的截图关掉就没了;保存过的只是从托盘拿走
        TrayCloseButton(size: Self.closeSize,
                        label: item.fileURL == nil && item.recording == nil
                            ? L10n.t("tray.discard", "丢弃这张截图")
                            : L10n.t("tray.remove_saved", "关闭（文件还在）")) {
            tray.remove(item)
        }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if let recording = item.recording {
                TrayIconButton(systemImage: "play.fill", label: L10n.t("tray.preview", "预览")) {
                    tray.onOpenItem?(item)
                }
                if recording.exportable {
                    saveButton
                } else {
                    TrayIconButton(systemImage: "photo.on.rectangle",
                                   label: L10n.t("tray.open_photos", "在「照片」中查看")) {
                        tray.saveOrReveal(item)
                    }
                }
            } else {
                TrayIconButton(systemImage: "pencil.tip.crop.circle",
                               label: L10n.t("tray.annotate", "标注")) {
                    tray.onOpenItem?(item)
                }
                saveButton
                TrayIconButton(systemImage: "pin", label: L10n.t("tray.pin", "钉在屏幕上")) {
                    tray.onPinItem?(item)
                }
            }
        }
        .padding(3)
        .trayGlass(in: Capsule())
    }

    private var saveButton: some View {
        TrayIconButton(systemImage: item.fileURL == nil ? "square.and.arrow.down" : "folder",
                       label: item.fileURL == nil
                           ? L10n.t("tray.save", "保存")
                           : L10n.t("tray.reveal", "在 Finder 中显示")) {
            tray.saveOrReveal(item)
        }
    }
}

/// 托盘悬停动作的圆形图标钮:悬停出淡白底,按下微缩。
private struct TrayIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Circle().fill(.white.opacity(hovered ? 0.18 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(TrayPressStyle())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// 浮在截图上的圆形 ×(托盘卡、钉图共用):深色玻璃,悬停变亮,按下微缩。
struct TrayCloseButton: View {
    let size: CGFloat
    let label: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .frame(width: size, height: size)
                .background(Circle().fill(.white.opacity(hovered ? 0.18 : 0)))
                .trayGlass(in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(TrayPressStyle())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// 按下微缩 + 轻微压暗(替代 .plain 按钮毫无按压反馈)。
struct TrayPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private extension View {
    /// 托盘外围控件(「+n」「收起」)底:它们压在桌面/别的窗口上,背景深浅不定,
    /// 用系统自适应玻璃 + 主文字色(深色玻璃在浅色网页上会被冲淡,白字看不清)。
    @ViewBuilder
    func trayChromeGlass(in shape: some Shape) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        }
    }
}

extension View {
    /// 叠在截图上的浮层控件底(托盘卡、钉图共用):永远是深色玻璃 + 白字——
    /// 跟随系统浅色时白底白图会糊成一片。macOS 26+ Liquid Glass,旧系统深色薄材质。
    @ViewBuilder
    func trayGlass(in shape: some Shape) -> some View {
        let base = self.foregroundStyle(.white)
        if #available(macOS 26.0, *) {
            base
                .glassEffect(.regular.tint(.black.opacity(0.42)), in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            base
                .background(.ultraThinMaterial, in: shape)
                .background(Color.black.opacity(0.28), in: shape)
                .overlay(shape.stroke(.white.opacity(0.16), lineWidth: 0.5))
                .environment(\.colorScheme, .dark)
        }
    }
}

// MARK: - AppKit 拖出层(纯 SwiftUI .onDrag 在 macOS 上拖不出文件,spec S3)

private struct TrayDragSurface: NSViewRepresentable {
    let item: TrayShotItem
    let tray: QuickAccessTray
    let actionsVisible: Bool

    func makeNSView(context: Context) -> TrayDragNSView {
        let view = TrayDragNSView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: TrayDragNSView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: TrayDragNSView) {
        let item = self.item
        let tray = self.tray
        view.provideFileURL = { tray.fileURLForDrag(item) }
        view.dragPreview = NSImage(cgImage: item.thumbnail,
                                   size: fittedPreviewSize(for: item))
        view.onDragEnded = { completed in tray.dragEnded(item, completed: completed) }
        view.onClick = { tray.onOpenItem?(item) } // 点卡片 = 打开编辑器(spec S3)
        view.provideContextMenu = { tray.contextMenu(for: item) }
        view.onContextMenuPresented = { tray.setContextMenuPresented($0) }
        view.actionsVisible = actionsVisible
        view.passthroughRectsTopLeft = [TrayCardView.actionsRect, TrayCardView.closeRect]
    }

    private func fittedPreviewSize(for item: TrayShotItem) -> CGSize {
        let maxSide: CGFloat = 160
        let w = max(item.pointSize.width, 1)
        let h = max(item.pointSize.height, 1)
        let scale = min(1, maxSide / max(w, h))
        return CGSize(width: w * scale, height: h * scale)
    }
}

final class TrayDragNSView: NSView, NSDraggingSource {
    var provideFileURL: () -> URL? = { nil }
    var dragPreview: NSImage?
    /// 拖起时现算预览(编辑器 Drag Me 用:压平昂贵,拖之前不做)。
    var providePreview: (() -> NSImage?)?
    var onDragEnded: (Bool) -> Void = { _ in }
    /// 单击(未拖动)回调(托盘卡点击 = 打开编辑器,spec S3)。
    var onClick: (() -> Void)?
    var provideContextMenu: (() -> NSMenu?)?
    var onContextMenuPresented: (Bool) -> Void = { _ in }
    /// 悬停中(动作按钮可见)才对按钮区放行点击。
    var actionsVisible = false
    /// 动作按钮区(SwiftUI 左上原点坐标;hitTest 内换算):底部胶囊 + 左上关闭钮。
    var passthroughRectsTopLeft: [CGRect] = []
    /// 编辑器 Drag Me:内容是被动展示,整块都归拖拽层(子 NSHostingView 不抢事件)。
    var interceptsAllHits = false

    private var mouseDownEvent: NSEvent?

    /// 按钮区放行:返回 nil 让事件落回 NSHostingView,由 SwiftUI Button 接住。
    /// 不放行的话 AppKit hitTest 会命中本视图,叠在上方的 SwiftUI 按钮永远点不到。
    override func hitTest(_ point: NSPoint) -> NSView? {
        if interceptsAllHits {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }
        guard let hit = super.hitTest(point), hit === self else { return super.hitTest(point) }
        // 右键即使落在悬浮按钮区域也归拖拽层处理，保证整张卡片都能弹菜单。
        if actionsVisible, NSApp.currentEvent?.type != .rightMouseDown {
            let local = convert(point, from: superview)
            // 非 flipped NSView:y 从底往上;换算 SwiftUI 顶原点矩形
            let flippedY = bounds.height - local.y
            let point = CGPoint(x: local.x, y: flippedY)
            if passthroughRectsTopLeft.contains(where: { $0.contains(point) }) {
                return nil
            }
        }
        return hit
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = provideContextMenu?() else {
            super.rightMouseDown(with: event)
            return
        }
        onContextMenuPresented(true)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        onContextMenuPresented(false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = mouseDownEvent else { return }
        let dx = event.locationInWindow.x - down.locationInWindow.x
        let dy = event.locationInWindow.y - down.locationInWindow.y
        guard hypot(dx, dy) >= 4 else { return }
        mouseDownEvent = nil
        guard let url = provideFileURL() else { return }

        let draggingItem = NSDraggingItem(pasteboardWriter: url as NSURL)
        // 预览兜底链:显式闭包 → 预置图 → 现读刚写的文件(编辑器 Drag Me 走这条)
        let preview = providePreview?() ?? dragPreview ?? NSImage(contentsOf: url)
        let frame = previewFrame(for: preview)
        draggingItem.setDraggingFrame(frame, contents: preview)
        beginDraggingSession(with: [draggingItem], event: down, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if mouseDownEvent != nil { onClick?() } // 单击(未升级为拖拽)
        mouseDownEvent = nil
    }

    private func previewFrame(for image: NSImage?) -> CGRect {
        guard let image, image.size.width > 0, image.size.height > 0 else { return bounds }
        // 统一压到 ≤180pt(文件兜底预览是全尺寸图,不缩会拖出一张巨图)
        let maxSide: CGFloat = 180
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return CGRect(x: bounds.midX - size.width / 2,
                      y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        let completed = operation != []
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.onDragEnded(completed) }
        }
    }
}

private final class TrayClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, systemImage: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: systemImage, accessibilityDescription: title)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}
