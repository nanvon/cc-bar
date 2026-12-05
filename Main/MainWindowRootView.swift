import SwiftUI

enum MainTab: Hashable {
    case stats
    case settings
}

enum MainWindowLayout {
    static let sidebarWidth: CGFloat = 200
}

struct MainWindowRootView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var bindable = appState
        TabView(selection: $bindable.mainTab) {
            StatsView()
                .tabItem { Label(tr("Statistics", "用量统计"), systemImage: "chart.bar") }
                .tag(MainTab.stats)

            SettingsRootView()
                .tabItem { Label(tr("Settings", "设置"), systemImage: "gearshape") }
                .tag(MainTab.settings)
        }
        // `maxWidth: .infinity` 不只是放宽上限：TabView 首帧会先用内容的理想宽度排布，
        // 若只给 minWidth，内容会按更宽的理想尺寸居中、溢出窗口两侧（表现为侧栏
        // 左边文字被裁掉一截，改变窗口大小后才恢复）。显式把内容钉在窗口宽度上，
        // 首帧就按可用宽度布局。
        .frame(
            minWidth: 1040,
            maxWidth: .infinity,
            minHeight: 520,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .clipped()
        // 显式隐藏窗口工具栏背景，让两个页面的侧栏材质铺进标题栏。
        // 不写时由 SwiftUI 按内容推断，首次打开窗口推断不生效，标题栏会画成整条不透明白底。
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(InitialFirstResponderClearer())
        .background(WindowContentWidthPinner())
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

/// 窗口首次出现时把 SwiftUI 内容的宽度重新钉到窗口可用宽度。
///
/// 背景：`TabView` 的首帧会以子视图的理想宽度布局，再居中显示，导致内容比窗口宽几十 pt，
/// 左右各溢出一点。侧栏在最左边，所以表现为 `AGENT` / `VIEW` 这类标签左边缺一截。
/// 一旦窗口尺寸变化就会重算并恢复。这里在 `viewDidMoveToWindow` 后主动改一次
/// `frame`（再改回去），触发 SwiftUI 重新按当前可用宽度布局。
private struct WindowContentWidthPinner: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PinnerView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class PinnerView: NSView {
        private var hasPinned = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !hasPinned, let window else { return }
            hasPinned = true
            // 下一个 runloop 再动尺寸：此时 SwiftUI 已完成首帧布局，
            // 改动会触发一次真正的重新布局，避免和首帧计算打架。
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                var frame = window.frame
                frame.size.width += 1
                window.setFrame(frame, display: false)
                frame.size.width -= 1
                window.setFrame(frame, display: true)
            }
        }
    }
}

/// 主窗口打开时，系统会把第一个可聚焦控件（顶部 TabView 的 tab 条）设为第一响应者，
/// 开启「键盘导航」时 tab 外会多一圈蓝色焦点环。窗口首次成为 key 后清掉这个初始焦点；
/// 之后按 Tab 键导航、点击输入框时焦点环照常出现。
private struct InitialFirstResponderClearer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ClearerView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ClearerView: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObserver()
            guard let window else { return }
            if window.isKeyWindow {
                clear(window)
            } else {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        self?.removeObserver()
                        if let window { self?.clear(window) }
                    }
                }
            }
        }

        /// 推迟一拍，等 AppKit / SwiftUI 设完初始焦点再清。
        private func clear(_ window: NSWindow) {
            DispatchQueue.main.async { [weak window] in
                window?.makeFirstResponder(nil)
            }
        }

        private func removeObserver() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
    }
}
