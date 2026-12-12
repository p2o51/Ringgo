import AppKit
import SwiftUI

/// 画布右键 = 退出覆盖层(同 Esc;设置「右键退出」,默认开)。
///
/// 只认右键:命中测试对其他事件一律返回 nil,左键拖拽/轻点/悬停照常落到下面的 SwiftUI
/// 手势层。挂在 interactionLayer 上,z 序低于工具条、结果面板、输入框——那些地方的右键
/// 先被它们接走(网页弹网页菜单、搜索框/提问框弹系统文本菜单),只有落在画布(冻结帧、
/// 选区)上的右键才到这里。触控板双指点按同样产生 rightMouseDown。
struct RightClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.action = action
    }

    final class CatcherView: NSView {
        var action: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            switch NSApp.currentEvent?.type {
            case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
                return super.hitTest(point)
            default:
                return nil
            }
        }

        override func rightMouseDown(with event: NSEvent) {
            action?()
        }

        /// 不弹任何菜单(默认实现会沿响应链找 menu)。
        override func menu(for event: NSEvent) -> NSMenu? { nil }
    }
}
