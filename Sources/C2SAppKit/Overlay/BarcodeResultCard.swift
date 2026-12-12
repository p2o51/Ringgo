import AppKit
import LinkPresentation
import SwiftUI
import C2SCore

/// F9 二维码结果卡片(ui-style §4.5):挂在选区迷你工具条按钮行**下方**。
/// 支持网址（书签预览 + 默认浏览器打开）、邮件（打开邮件 App）、电话（拨号/呼叫）、
/// Wi-Fi（一键复制密码）、名片（显示姓名 + 复制）与纯文本。
struct BarcodeResultCard: View {
    let result: BarcodeResult
    let reduceEffects: Bool
    /// 外部打开动作完成后调用(退出覆盖层)。
    var onOpened: () -> Void = {}

    /// 固定宽 ≤ 图片工具条宽(约 330pt):组合摆位时不撑宽、不左移右对齐基准。
    static let cardWidth: CGFloat = 300
    static let urlHeight: CGFloat = 62
    static let textHeight: CGFloat = 46

    /// 当前卡片高度(供 OverlayRootView 组合摆位估算)。
    static func height(for result: BarcodeResult) -> CGFloat {
        switch result.content {
        case .url: return urlHeight
        case .email, .phone, .wifi, .contact, .text: return textHeight
        }
    }

    var body: some View {
        switch result.content {
        case .url(let url):
            URLCard(url: url, reduceEffects: reduceEffects, onOpened: onOpened)
        case .email(let address, let url):
            ActionIntentCard(
                icon: "envelope.fill",
                title: address,
                actionLabel: L10n.t("barcode.send_email", "发邮件"),
                url: url,
                onOpened: onOpened
            )
        case .phone(let number, let url):
            ActionIntentCard(
                icon: "phone.fill",
                title: number,
                actionLabel: L10n.t("barcode.call", "呼叫"),
                url: url,
                onOpened: onOpened
            )
        case .wifi(let ssid, let password, _):
            CopyIntentCard(
                icon: "wifi",
                title: ssid,
                subtitle: password != nil
                    ? L10n.t("barcode.wifi_password_ready", "Wi-Fi 密码")
                    : L10n.t("barcode.wifi_open", "开放网络"),
                copyValue: password ?? ssid,
                copyTitle: password != nil
                    ? L10n.t("barcode.copy_password", "复制密码")
                    : L10n.t("barcode.copy", "复制")
            )
        case .contact(let name, let raw):
            CopyIntentCard(
                icon: "person.crop.rectangle",
                title: name ?? L10n.t("barcode.contact_card", "联系人名片"),
                subtitle: nil,
                copyValue: raw,
                copyTitle: L10n.t("barcode.copy", "复制")
            )
        case .text(let text):
            TextCard(payload: text)
        }
    }
}

// MARK: - 系统意图直达卡（邮件 / 电话）

private struct ActionIntentCard: View {
    let icon: String
    let title: String
    let actionLabel: String
    let url: URL
    var onOpened: () -> Void

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
            Haptics.confirm()
            onOpened()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Text(actionLabel)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Color.accentColor)
                .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(width: BarcodeResultCard.cardWidth, height: BarcodeResultCard.textHeight)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .cardChrome()
        .accessibilityLabel(L10n.f("barcode.card_a11y", "二维码:%@", title))
    }
}

// MARK: - 结构化复制卡（Wi-Fi / 联系人名片）

private struct CopyIntentCard: View {
    let icon: String
    let title: String
    let subtitle: String?
    let copyValue: String
    let copyTitle: String

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: copy) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(copied ? L10n.t("barcode.copied", "已复制") : copyTitle)
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(copied ? AnyShapeStyle(Color.green) : AnyShapeStyle(Color.accentColor))
                .fixedSize()
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(width: BarcodeResultCard.cardWidth, height: BarcodeResultCard.textHeight)
        .cardChrome()
        .onDisappear { resetTask?.cancel() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.f("barcode.card_a11y", "二维码:%@", title))
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(copyValue, forType: .string)
        Haptics.confirm()
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

// MARK: - URL 书签卡

private struct URLCard: View {
    let url: URL
    let reduceEffects: Bool
    var onOpened: () -> Void

    @StateObject private var preview = LinkPreviewLoader()

    private var host: String { url.host ?? url.absoluteString }
    /// 标题优先用抓到的 og:title,取不到退化到 host —— 卡片无需联网就完整可用。
    private var title: String { preview.title ?? host }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                thumbnail
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(host)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(width: BarcodeResultCard.cardWidth, height: BarcodeResultCard.urlHeight)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .cardChrome()
        .onAppear { preview.load(url) }
        .onDisappear { preview.cancel() }
        .accessibilityLabel(L10n.f("barcode.card_a11y", "二维码:%@", host))
        .accessibilityHint(L10n.t("common.open_in_browser", "在默认浏览器中打开"))
    }

    /// 预览图:加载中骨架 → 有图显示图 → 无图退化到链接图标。
    @ViewBuilder private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            if let image = preview.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if !preview.isLoading {
                Image(systemName: "link")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 38, height: 38)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.15), value: preview.image != nil)
    }

    private func open() {
        NSWorkspace.shared.open(url)
        Haptics.confirm()
        onOpened()
    }
}

// MARK: - 文本卡

private struct TextCard: View {
    let payload: String

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "qrcode")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            Text(payload)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            copyButton
        }
        .padding(.horizontal, 12)
        .frame(width: BarcodeResultCard.cardWidth, height: BarcodeResultCard.textHeight)
        .cardChrome()
        .onDisappear { resetTask?.cancel() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.f("barcode.card_a11y", "二维码:%@", payload))
    }

    private var copyButton: some View {
        Button(action: copy) {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                Text(copied ? L10n.t("barcode.copied", "已复制") : L10n.t("barcode.copy", "复制"))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(copied ? AnyShapeStyle(Color.green) : AnyShapeStyle(Color.accentColor))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? L10n.t("barcode.copied", "已复制") : L10n.t("barcode.copy", "复制"))
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string) // 复制全文(非截断)
        Haptics.confirm()
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

// MARK: - 卡片外观(玻璃底 + hairline 描边 + 轻投影,呼应工具条族)

private extension View {
    func cardChrome() -> some View {
        self
            .toolbarGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
    }
}

// MARK: - 链接预览抓取(LinkPresentation)

@MainActor
final class LinkPreviewLoader: ObservableObject {
    @Published var title: String?
    @Published var image: NSImage?
    @Published var isLoading = true

    private var provider: LPMetadataProvider?

    func load(_ url: URL) {
        guard provider == nil else { return }
        let provider = LPMetadataProvider()
        provider.timeout = 8
        self.provider = provider
        provider.startFetchingMetadata(for: url) { [weak self] metadata, error in
            guard let metadata, error == nil else {
                Task { @MainActor [weak self] in self?.isLoading = false }
                return
            }
            let title = metadata.title
            let imageProvider = metadata.imageProvider ?? metadata.iconProvider
            Task { @MainActor [weak self] in self?.title = title }
            guard let imageProvider, imageProvider.canLoadObject(ofClass: NSImage.self) else {
                Task { @MainActor [weak self] in self?.isLoading = false }
                return
            }
            imageProvider.loadObject(ofClass: NSImage.self) { [weak self] object, _ in
                let image = object as? NSImage
                Task { @MainActor [weak self] in
                    self?.image = image
                    self?.isLoading = false
                }
            }
        }
    }

    func cancel() {
        provider?.cancel()
        provider = nil
    }
}
