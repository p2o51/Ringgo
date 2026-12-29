import AppKit
import SwiftUI

/// 圈选与编辑器共用的「一次性结果框」卡片（与划词浮窗的 `LookupTextBody` 统一视觉语言）：
/// 顶部紧凑标题栏（图标 + 标题 + 来源说明 + 一键复制），主体为可选中 15pt 正文或剥离杂音的答案区，
/// 彻底去掉 AI Mode 顶栏、提问气泡与追问输入框。
struct OneShotResultView: View {
    let content: OneShotResultContent
    let loadToken: Int

    @State private var copied = false
    @State private var copyFlashTask: Task<Void, Never>?
    @State private var webCopyTrigger = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            bodyArea
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .onDisappear { copyFlashTask?.cancel() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: content.icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(copied ? L10n.t("lookup.copied", "已复制") : content.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(copied ? Color.accentColor : .primary)
                .lineLimit(1)
            if let subtitle = content.subtitle, !subtitle.isEmpty, !copied {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if case .partial = content.body {
                ProgressView().controlSize(.mini)
            }
            if canCopy {
                Button(action: performCopy) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(copied ? Color.accentColor : .secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.t("lookup.copy_help", "复制结果（⌘C）"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    private var canCopy: Bool {
        switch content.body {
        case .text(let s, _): return !s.isEmpty
        case .isolatedWeb: return true
        case .loading, .partial, .error, .page: return false
        }
    }

    @ViewBuilder
    private var bodyArea: some View {
        switch content.body {
        case .loading(let message):
            // 结果常在 100ms 内到达:先留白,过 0.25s 还没到才出转圈,避免一闪而过
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .modifier(DelayedAppearance(delay: LookupTextBody.loadingIndicatorDelay))
        case .partial(let text):
            resultText(text, note: nil)
        case .text(let text, let note):
            resultText(text, note: note)
        case .page(let view, let actions):
            VStack(alignment: .leading, spacing: 8) {
                HostedPageView(page: view)
                actionButtons(actions)
                    .padding([.horizontal, .bottom], 14)
            }
        case .error(let message, let actions):
            VStack(alignment: .leading, spacing: 10) {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actionButtons(actions)
            }
            .padding(14)
        case .isolatedWeb(let url):
            OneShotIsolatedWebRepresentable(
                url: url,
                token: loadToken,
                loadingText: L10n.f("lookup.running_tool", "正在%@…", content.title),
                copyTrigger: webCopyTrigger,
                onCopied: { flashCopied() }
            )
        }
    }

    private func resultText(_ text: String, note: String?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                if let note {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
    }

    private func actionButtons(_ actions: [OneShotResultContent.Action]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                if index == 0 {
                    Button(action.title, action: action.handler).buttonStyle(.borderedProminent)
                } else {
                    Button(action.title, action: action.handler).buttonStyle(.bordered)
                }
            }
        }
        .controlSize(.small)
    }

    private func performCopy() {
        switch content.body {
        case .text(let text, _):
            guard !text.isEmpty else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            Haptics.confirm()
            flashCopied()
        case .isolatedWeb:
            webCopyTrigger &+= 1
        case .loading, .partial, .error, .page:
            break
        }
    }

    private func flashCopied() {
        copyFlashTask?.cancel()
        copied = true
        copyFlashTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// 把一个现成的 AppKit 视图放进来(验证页的 WebView;归还由翻译引擎负责)。
private struct HostedPageView: NSViewRepresentable {
    let page: NSView

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard page.superview !== container else { return }
        page.frame = container.bounds
        page.autoresizingMask = [.width, .height]
        container.addSubview(page)
    }
}

/// 复用 `LookupWebBody(isolateAnswer: true)` 的 SwiftUI 包装：只呈现剥离 chrome 后的干净回答正文。
private struct OneShotIsolatedWebRepresentable: NSViewRepresentable {
    let url: URL
    let token: Int
    let loadingText: String
    let copyTrigger: Int
    let onCopied: () -> Void

    final class Coordinator {
        var lastKey: String?
        var lastCopyTrigger = 0
        weak var body: LookupWebBody?
        deinit {
            let body = self.body
            Task { @MainActor in body?.tearDown() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LookupWebBody {
        let view = LookupWebBody(isolateAnswer: true, loadingText: loadingText)
        context.coordinator.body = view
        return view
    }

    func updateNSView(_ nsView: LookupWebBody, context: Context) {
        let key = "\(token)|\(url.absoluteString)"
        if context.coordinator.lastKey != key {
            context.coordinator.lastKey = key
            nsView.load(url)
        }
        if context.coordinator.lastCopyTrigger != copyTrigger {
            context.coordinator.lastCopyTrigger = copyTrigger
            nsView.extractAnswerText { text in
                guard let text, !text.isEmpty else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                Haptics.confirm()
                onCopied()
            }
        }
    }

    static func dismantleNSView(_ nsView: LookupWebBody, coordinator: Coordinator) {
        nsView.tearDown()
    }
}

/// 延迟出现(加载提示用):在 `delay` 内内容就被换掉,就一直不显示。
private struct DelayedAppearance: ViewModifier {
    let delay: TimeInterval
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.12)) { visible = true }
            }
    }
}
