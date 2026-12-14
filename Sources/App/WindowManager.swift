// WindowManager.swift — 四态悬浮窗 + 独立设置窗口
//
// 依据：技术方案 v0.5 差异 2（NSPopover 不纳入状态机）+ 差异 4（展开 280pt）+
//       UI 结构 md §1-§4（吸附/展开/圆球三态 + 独立设置窗口）。
//
// 状态机：docked（吸附窄条）→ expanded（展开面板）→ orb（圆球）
// - docked：贴屏幕右边缘 6pt 窄条，鼠标移入展开
// - expanded：280pt 宽面板，拖出变 orb，拖回右边缘吸附
// - orb：60×60 圆球，拖回右边缘吸附
// Popover（菜单栏）独立，不纳入此状态机（v0.5 差异 2.5）。
//
// 独立设置窗口：单例 NSWindow，不抢焦点，⌘, 与齿轮同入口。

import AppKit
import SwiftUI
import Combine

// MARK: - 窗口状态

enum FloatWindowState: String, Codable {
    case docked    // 吸附窄条（16pt 宽，长度按内容约 62pt，hover 展开）
    case expanded  // 展开面板（280pt 宽）
    case orb       // 圆球（60×60）

    var displayName: String {
        switch self {
        case .docked:   return "吸附"
        case .expanded: return "展开"
        case .orb:      return "圆球"
        }
    }
}

// MARK: - 收起条贴边方向

enum DockEdge: String {
    case left, right, top
}

// MARK: - 悬浮窗（自绘边界，禁止 AppKit 把窗口按屏幕顶边夹回来）
//
// 收起态要把 280×内容高 的窗口大半放到屏外（只留 10pt）。
// NSPanel 默认会调 constrainFrameRect 把窗口顶边夹到屏幕顶边以内，
// 贴顶收起就会变成「整块面板贴着菜单栏」，所以这里原样返回。

final class FloatPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

// MARK: - 玻璃层视图（吸附态用 NSTrackingArea 事件驱动，闲置 0 CPU 唤醒；仅悬停展开期启用短暂监测）

final class HoverTrackingView: NSVisualEffectView {
    weak var windowManager: WindowManager?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        windowManager?.handleDockMouseEntered()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        windowManager?.handleDockMouseExited()
    }
}

@MainActor
final class WindowManager: NSObject, ObservableObject {

    @Published var floatState: FloatWindowState = .expanded {
        didSet {
            // 状态变化时写回 config（持久化）
            model.config.floatWindowState = floatState.rawValue
        }
    }
    @Published var floatPanel: NSPanel?
    @Published var floatVisible: Bool = true
    @Published var floatOpacity: Double = 100
    /// 展开/收起液态变形动效的前景显现进度（0 = 收起隐藏，1 = 完全显现）
    @Published var contentReveal: Double = 1
    /// 设置窗口当前选中页签（支持从面板一键跳转到指定设置页）
    @Published var selectedSettingsTab: SettingsRootView.SidebarItem = .quota

    private var settingsWindow: NSWindow?
    /// 面板的 hover 跟踪视图（拖动时取消自动收起）
    private weak var hoverView: HoverTrackingView?
    /// SwiftUI 宿主视图（固定卡片尺寸，变形动画中不触发文本重排）
    private weak var panelHostingView: NSHostingView<FloatPanelRoot>?
    /// 动画世代号：打断旧动画回调，防止快速移入移出状态错乱
    private var animGeneration: Int = 0

    let model: AppModel
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel) {
        self.model = model
        super.init()
        // 从 config 读回上次保存的悬浮窗形态与透明度
        if let saved = FloatWindowState(rawValue: model.config.floatWindowState) {
            self.floatState = saved
        }
        let savedOpacity = model.config.floatOpacity
        if savedOpacity >= 60 && savedOpacity <= 100 {
            self.floatOpacity = savedOpacity
        }
        // v2.1：待办条数变了，展开面板按内容重算高度（顶边不动）
        model.todoStore.$todos
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncPanelHeight() }
            }
            .store(in: &cancellables)

        // 额度源开关变化 → 展开态重算高度，吸附态重算胶囊长度
        model.quotaStore?.$enabledSources
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.floatState == .expanded {
                        self.syncPanelHeight()
                    } else if self.floatState == .docked {
                        self.applyFloatState()
                    }
                }
            }
            .store(in: &cancellables)

        // DeepSeek 折线图有无状态变化 → 展开态自动同步面板高度
        model.quotaStore?.$windowResults
            .map { !($0[.deepseek]?.balance?.recentDailySpends.isEmpty ?? true) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncPanelHeight() }
            }
            .store(in: &cancellables)
    }

    /// 内容高度变化 → 只在展开态改窗口高度，保持顶边位置
    func syncPanelHeight() {
        guard let panel = floatPanel, floatState == .expanded else { return }
        let delta = panelHeight - panel.frame.height
        guard abs(delta) > 0.5 else { return }
        ignoreMoveUntil = Date().addingTimeInterval(0.3)
        var origin = panel.frame.origin
        origin.y -= delta
        if let vis = (screenFor(panel.frame) ?? mainScreen())?.visibleFrame {
            origin.y = min(max(origin.y, vis.minY), vis.maxY - panelHeight)
        }
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        layoutGlass()
        saveFloatOrigin()
    }

    // MARK: - 悬浮窗

    /// 显示/隐藏悬浮窗
    func toggleFloatVisible() {
        floatVisible.toggle()
        if floatVisible {
            showFloatPanel()
        } else {
            stopHoverWatch()
            floatPanel?.orderOut(nil)
        }
    }

    /// 创建并显示悬浮窗（按当前状态）
    func showFloatPanel() {
        if floatPanel == nil {
            createFloatPanel()
        }
        applyFloatState()
        guard let panel = floatPanel else { return }
        // 首次出现才做进场动效（之后 orderFront 不重复播）
        // 只做位置上浮，不动 alpha —— 动画中途被打断会把面板卡在半透明
        // 收起态 / 圆球态不做上浮，否则会把刚设好的窗口尺寸顶回去
        if !didPlayEntry, floatState == .expanded {
            didPlayEntry = true
            let target = panel.frame
            panel.alphaValue = floatAlpha
            panel.setFrameOrigin(NSPoint(x: target.origin.x, y: target.origin.y - 12))
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(target, display: true)
            }
            return
        }
        panel.alphaValue = floatAlpha
        panel.orderFrontRegardless()
    }

    private var didPlayEntry = false

    private var floatAlpha: CGFloat {
        CGFloat(max(60, min(100, floatOpacity)) / 100.0)
    }

    static let orbSize: CGFloat = 60

    /// 展开态尺寸（动态行高：3 行基准 334pt，留足底部待办呼吸感；每增减 1 个额度源 ±68pt）
    static let panelWidth: CGFloat = 280
    /// 基准高度 = 3 个额度源 + 今日待办为空态时的整块面板高度
    static let panelBaseHeight: CGFloat = 334
    /// 单个额度源行高
    static let panelQuotaRowHeight: CGFloat = 68
    /// 每条待办行高（流光玻璃条 26pt + 行间距 5pt）与空态基准高度
    static let panelTodoRowHeight: CGFloat = 26
    static let panelTodoRowSpacing: CGFloat = 5
    static let panelTodoEmptyLineHeight: CGFloat = 16

    /// 当前启用的额度源行数（至少保留 1 行高度防塌陷）
    var quotaRowCount: Int {
        max(1, model.quotaStore?.activeSources.count ?? UsageSource.quotaSources.count)
    }

    /// 当前是否展示 DeepSeek 官网近 7 天花费折线图（未拿到明细时不占额外高度）
    private var hasDeepSeekSpendChart: Bool {
        guard let store = model.quotaStore,
              store.activeSources.contains(.deepseek),
              let bal = store.windowResults[.deepseek]?.balance else {
            return false
        }
        return !bal.recentDailySpends.isEmpty
    }

    /// 当前展开高度：按已启用额度源数量 + DeepSeek 折线增量 + 待办数量动态决定
    var panelHeight: CGFloat {
        let deltaQuota = CGFloat(quotaRowCount - 3) * Self.panelQuotaRowHeight
        let deepSeekActive = model.quotaStore?.activeSources.contains(.deepseek) ?? false
        let deepSeekExtra: CGFloat = deepSeekActive ? (hasDeepSeekSpendChart ? 16 : -20) : 0
        return Self.panelBaseHeight + deltaQuota + deepSeekExtra + Self.todoBlockExtra(model.todoStore.todayTodos.count)
    }

    private static func todoBlockExtra(_ count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let rows = min(count, 3)
        return CGFloat(rows) * panelTodoRowHeight + CGFloat(max(0, rows - 1)) * panelTodoRowSpacing - panelTodoEmptyLineHeight
    }
    /// 吸附条厚度（贴屏侧 → 朝屏内一侧），10 太窄看不见
    static let dockVisible: CGFloat = 16
    /// 吸附条长度 = 状态点 + 上下留白，随启用源数动态计算
    static let dockDotSize: CGFloat = 5.5
    static let dockPadding: CGFloat = 10

    static func dockDotGap(for count: Int) -> CGFloat {
        if count >= 7 { return 6.5 }
        if count >= 6 { return 7.5 }
        return count > 3 ? 9 : 12
    }

    static func dockLength(for count: Int) -> CGFloat {
        let n = max(1, count)
        let gap = dockDotGap(for: n)
        return dockDotSize * CGFloat(n) + gap * CGFloat(max(0, n - 1)) + dockPadding * 2
    }

    var dockLength: CGFloat {
        Self.dockLength(for: quotaRowCount)
    }
    /// 松手时离屏边 ≤ 18pt 就吸附最近那条边（贴近才吸）
    private static let snapThreshold: CGFloat = 18
    /// 圆球松手时离屏边 ≤ 10pt 就吸附
    private static let orbSnapThreshold: CGFloat = 10
    /// 拖动磁吸：16pt 内按 pull = 4*(1-d/16)² 最多拉 4pt
    private static let magnetRange: CGFloat = 16
    private static let magnetPull: CGFloat = 4

    /// 收起条贴在哪个边（UI 按它决定胶囊朝哪边圆角）+ 收起条中心
    @Published private(set) var dockEdge: DockEdge = .right
    private var dockAnchor: NSPoint = .zero
    /// 收起时所在屏的 visibleFrame（窗口大半在屏外，不能靠中心点反查屏幕）
    private var dockScreenFrame: NSRect = .zero
    /// 拖拽起点（窗口 origin + 鼠标屏幕坐标）
    private var isDraggingPanel = false
    private var dragStartOrigin: NSPoint = .zero
    private var dragStartMouse: NSPoint = .zero
    /// 收起后短暂压制 hover 展开，避免松手吸附后立刻被还停在原地的光标顶开
    fileprivate var hoverSuppressUntil: Date = .distantPast

    // MARK: - hover 状态（轮询判定，替代 NSTrackingArea）

    /// 只有 hover 展开的才自动收回；拖过/主动点开的不自动收
    private var expandedByHover = false
    private var hoverEnteredAt: Date?
    private var hoverOutsideAt: Date?
    private var hoverWatch: Timer?
    /// 进入热区多久后展开（防手滑）
    private static let hoverExpandDelay: TimeInterval = 0.06
    /// 离开「窄条 ∪ 卡片」多久后收回
    private static let hoverCollapseDelay: TimeInterval = 0.22

    private var panelSize: NSSize { NSSize(width: Self.panelWidth, height: panelHeight) }

    // MARK: - hover 按需监测（闲置 0 唤醒；仅移入胶囊或悬停展开期间运行）

    /// 用户拖卡片或主动操作后：不再跟着鼠标自动收起，同时停掉轮询
    func pinExpanded() {
        expandedByHover = false
        hoverEnteredAt = nil
        hoverOutsideAt = nil
        stopHoverWatch()
    }

    func handleDockMouseEntered() {
        guard floatState == .docked, let panel = floatPanel, panel.isVisible else { return }
        ensureHoverWatch()
        tickHover()
    }

    func handleDockMouseExited() {
        guard floatState == .docked else { return }
        hoverEnteredAt = nil
        stopHoverWatch()
    }

    private func ensureHoverWatch() {
        guard hoverWatch == nil else { return }
        let timer = Timer(
            timeInterval: 0.1,
            target: self,
            selector: #selector(hoverTimerFired(_:)),
            userInfo: nil,
            repeats: true
        )
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        hoverWatch = timer
    }

    private func stopHoverWatch() {
        hoverWatch?.invalidate()
        hoverWatch = nil
    }

    @objc private func hoverTimerFired(_ timer: Timer) {
        tickHover()
    }

    /// 仅在鼠标移入胶囊或悬停展开期间运行；离开/收起/固定后自动停止，闲置 0 唤醒
    private func tickHover() {
        guard let panel = floatPanel, panel.isVisible else {
            stopHoverWatch()
            return
        }
        let p = NSEvent.mouseLocation
        let dock = dockFrame().insetBy(dx: -3, dy: -3)

        switch floatState {
        case .docked:
            guard dock.contains(p) else {
                hoverEnteredAt = nil
                stopHoverWatch()
                return
            }
            guard Date() >= hoverSuppressUntil else {
                hoverEnteredAt = nil
                return
            }
            if hoverEnteredAt == nil { hoverEnteredAt = Date() }
            if let t0 = hoverEnteredAt, Date().timeIntervalSince(t0) >= Self.hoverExpandDelay {
                hoverEnteredAt = nil
                hoverOutsideAt = nil
                expand(fromHover: true)
            }

        case .expanded:
            guard expandedByHover else {
                stopHoverWatch()
                return
            }
            if panel.frame.contains(p) || dock.contains(p) {
                hoverOutsideAt = nil
                return
            }
            if hoverOutsideAt == nil {
                hoverOutsideAt = Date()
                return
            }
            if let t0 = hoverOutsideAt, Date().timeIntervalSince(t0) >= Self.hoverCollapseDelay {
                hoverOutsideAt = nil
                expandedByHover = false
                stopHoverWatch()
                dockToNearestEdge()
            }

        case .orb:
            stopHoverWatch()
        }
    }

    private func createFloatPanel() {
        let panel = FloatPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // v1.0 硬规则：面板恒为深色外观，不跟随系统浅色
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = true
        // 拖动由本地鼠标事件接管（handleLocalMouse + updatePanelDrag）：系统拖动会每帧
        // 覆盖磁吸偏移，磁吸就等于没有，所以关掉窗口自身拖动
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(floatPanelDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: panel
        )

        // 容器只负责装玻璃：窗口恒为 280×内容高，玻璃按状态缩到「可见那块」，
        // 否则收起时屏边会露出一条整窗高的暗带，而不是贴着内容的小胶囊
        let container = NSView(frame: NSRect(origin: .zero, size: panelSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        // 磨玻璃材质 + hover 跟踪
        let visualEffect = HoverTrackingView(frame: NSRect(origin: .zero, size: panelSize))
        visualEffect.material = .underWindowBackground
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.appearance = NSAppearance(named: .darkAqua)
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 22
        visualEffect.layer?.masksToBounds = true
        visualEffect.windowManager = self
        self.hoverView = visualEffect

        let hostingView = NSHostingView(rootView: FloatPanelRoot(model: model, windowManager: self))
        // 用显式 frame 控制（不绑 4 边约束），玻璃胶囊变形展开时内容不会发生文字折行/重排
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = []
        hostingView.frame = NSRect(origin: .zero, size: panelSize)
        self.panelHostingView = hostingView

        visualEffect.addSubview(hostingView)

        container.addSubview(visualEffect)
        panel.contentView = container

        floatPanel = panel
        layoutGlass()
        installDragMonitor()

        // 位置：从 config 读回上次 origin，校验是否在可见屏内，否则回落主屏右上角
        let origin = restoredFloatOrigin()
        ignoreMoveUntil = Date().addingTimeInterval(0.8)
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: false)
        applyFloatState()
    }

    /// 拖动用本窗口的鼠标事件驱动（不依赖 SwiftUI 手势被谁截获）：
    /// 按下超过 2pt 才算拖，拖动中走高精度磁吸，松手立刻判定吸附
    private var dragArmed = false

    private func installDragMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            self?.handleLocalMouse(event)
            return event
        }
    }

    private func handleLocalMouse(_ event: NSEvent) {
        guard let panel = floatPanel, event.window === panel else { return }
        switch event.type {
        case .leftMouseDown:
            guard floatState == .expanded || floatState == .orb else { return }
            dragArmed = true
            isDraggingPanel = false
            dragStartOrigin = panel.frame.origin
            dragStartMouse = NSEvent.mouseLocation
        case .leftMouseDragged:
            guard dragArmed, floatState == .expanded || floatState == .orb else { return }
            if !isDraggingPanel {
                let m = NSEvent.mouseLocation
                let dx = m.x - dragStartMouse.x
                let dy = m.y - dragStartMouse.y
                guard (dx * dx + dy * dy) > 9 else { return }
                isDraggingPanel = true
                if floatState == .expanded {
                    pinExpanded()
                }
            }
            updatePanelDrag()
        case .leftMouseUp:
            guard dragArmed else { return }
            dragArmed = false
            if isDraggingPanel {
                endPanelDrag()
            } else if floatState == .orb {
                // 圆球态单击（未拖动）：平滑展开为完整面板
                expandFromOrb()
            }
        default:
            break
        }
    }

    /// 玻璃层只覆盖当前可见的那块：展开 = 整卡，收起 = 屏边窄胶囊
    private func layoutGlass() {
        guard let glass = hoverView else { return }
        let w = Self.panelWidth
        let h = panelHeight
        glass.layer?.masksToBounds = true
        glass.layer?.removeAnimation(forKey: "cornerRadius")

        switch floatState {
        case .docked:
            let len = dockLength
            let rect: NSRect
            switch dockEdge {
            case .right:
                rect = NSRect(x: 0, y: (h - len) / 2, width: Self.dockVisible, height: len)
                glass.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            case .left:
                rect = NSRect(x: w - Self.dockVisible, y: (h - len) / 2, width: Self.dockVisible, height: len)
                glass.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            case .top:
                rect = NSRect(x: (w - len) / 2, y: 0, width: len, height: Self.dockVisible)
                glass.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            }
            glass.frame = rect
            glass.layer?.cornerRadius = Self.dockVisible / 2
            panelHostingView?.frame = NSRect(origin: .zero, size: rect.size)

        case .expanded:
            let full = NSRect(x: 0, y: 0, width: w, height: h)
            glass.frame = full
            glass.layer?.cornerRadius = 22
            glass.layer?.maskedCorners = [
                .layerMinXMinYCorner, .layerMaxXMinYCorner,
                .layerMinXMaxYCorner, .layerMaxXMaxYCorner
            ]
            panelHostingView?.frame = full

        case .orb:
            let orb = NSRect(x: 0, y: 0, width: 60, height: 60)
            glass.frame = orb
            glass.layer?.cornerRadius = 30
            glass.layer?.maskedCorners = [
                .layerMinXMinYCorner, .layerMaxXMinYCorner,
                .layerMinXMaxYCorner, .layerMaxXMaxYCorner
            ]
            panelHostingView?.frame = orb
        }
    }

    /// 吸附胶囊在展开态窗口（280×h）坐标系内的精确位置（与收起态屏幕像素完全重合）
    private func pillRectInExpanded() -> NSRect {
        let w = Self.panelWidth
        let h = panelHeight
        let len = dockLength
        switch dockEdge {
        case .right:
            return NSRect(x: w - Self.dockVisible, y: (h - len) / 2, width: Self.dockVisible, height: len)
        case .left:
            return NSRect(x: 0, y: (h - len) / 2, width: Self.dockVisible, height: len)
        case .top:
            return NSRect(x: (w - len) / 2, y: h - Self.dockVisible, width: len, height: Self.dockVisible)
        }
    }

    /// 胶囊展开/收起期间，固定 280×h 的宿主视图在胶囊坐标系内的锚定 frame（零文字重排）
    private func hostingMorphFrame(for pillRect: NSRect) -> NSRect {
        let w = Self.panelWidth
        let h = panelHeight
        switch dockEdge {
        case .right:
            return NSRect(x: pillRect.width - w, y: (pillRect.height - h) / 2, width: w, height: h)
        case .left:
            return NSRect(x: 0, y: (pillRect.height - h) / 2, width: w, height: h)
        case .top:
            return NSRect(x: (pillRect.width - w) / 2, y: pillRect.height - h, width: w, height: h)
        }
    }

    private func dockCornerMask(for edge: DockEdge) -> CACornerMask {
        switch edge {
        case .right: return [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        case .left:  return [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        case .top:   return [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        }
    }

    // MARK: - 屏幕定位

    /// 主屏（带菜单栏那块，NSScreen.screens.first，不随焦点漂移）
    private func mainScreen() -> NSScreen? {
        NSScreen.screens.first
    }

    /// 还原悬浮窗 origin：读 config，校验与某屏 visibleFrame 相交，否则回落主屏右上角
    private func restoredFloatOrigin() -> NSPoint {
        let cfgX = model.config.floatOriginX
        let cfgY = model.config.floatOriginY

        if cfgX >= 0, cfgY >= 0 {
            let savedRect = NSRect(x: cfgX, y: cfgY, width: Self.panelWidth, height: panelHeight)
            for screen in NSScreen.screens {
                let vis = screen.visibleFrame
                let overlap = vis.intersection(savedRect)
                if !overlap.isNull, overlap.width >= 100, overlap.height >= 100 {
                    let x = min(max(cfgX, vis.minX), vis.maxX - Self.panelWidth)
                    let y = min(max(cfgY, vis.minY), vis.maxY - panelHeight)
                    return NSPoint(x: x, y: y)
                }
            }
            NSLog("[一见] 保存的位置 (%.0f, %.0f) 不在任意屏内，回落主屏右上角", cfgX, cfgY)
        }

        guard let screen = mainScreen() else {
            return NSPoint(x: 100, y: 100)
        }
        let frame = screen.visibleFrame
        return NSPoint(x: frame.maxX - Self.panelWidth - 20, y: frame.maxY - panelHeight - 20)
    }

    /// 当前悬浮窗 origin（只记展开态；收起态的大半在屏外，记下来会还原到屏外）
    func saveFloatOrigin() {
        guard floatState == .expanded, let panel = floatPanel else { return }
        let origin = panel.frame.origin
        model.config.floatOriginX = origin.x
        model.config.floatOriginY = origin.y
    }

    // MARK: - 拖动：绝对位移 + 边缘磁吸

    /// 程序内部改位置后的一小段时间内忽略 didMove，避免误判成用户拖动
    private var ignoreMoveUntil: Date = .distantPast

    @objc private func floatPanelDidMove(_ note: Notification) {
        if Date() < ignoreMoveUntil { return }
        // 用户拖过卡片就保持在展开态，不因鼠标离开而收起
        pinExpanded()
        // 不再用 0.25s 防抖判拖动结束：松手由 DragGesture.onEnded 直接给，避免「粘手」
        guard !isDraggingPanel else { return }
        saveFloatOrigin()
    }

    /// 拖拽中：窗口跟鼠标绝对位移走，靠近屏边时按二次曲线磁吸（同时支持展开态和圆球态）
    private func updatePanelDrag() {
        guard isDraggingPanel, let panel = floatPanel else { return }
        let m = NSEvent.mouseLocation
        ignoreMoveUntil = Date().addingTimeInterval(0.2)
        var origin = NSPoint(
            x: dragStartOrigin.x + (m.x - dragStartMouse.x),
            y: dragStartOrigin.y + (m.y - dragStartMouse.y)
        )

        let activeSize = (floatState == .orb)
            ? NSSize(width: Self.orbSize, height: Self.orbSize)
            : panelSize
        let rect = NSRect(origin: origin, size: activeSize)
        if let screen = screenFor(rect) {
            let vis = screen.visibleFrame
            // 只在窗口还在屏内时算距离：已经贴边/越界时 d=0，不能再往外推
            let dLeft  = max(0, rect.minX - vis.minX)
            let dRight = max(0, vis.maxX - rect.maxX)
            let dTop   = max(0, vis.maxY - rect.maxY)
            let nearest = min(dLeft, min(dRight, dTop))
            if nearest > 0, nearest < Self.magnetRange {
                let t = 1 - nearest / Self.magnetRange
                // 位移不超过剩余距离，避免把窗口吸到屏幕外
                let pull = min(Self.magnetPull * t * t, nearest)
                if dRight <= dLeft, dRight <= dTop {
                    origin.x += pull
                } else if dLeft <= dTop {
                    origin.x -= pull
                } else {
                    origin.y += pull
                }
            }
        }
        panel.setFrameOrigin(origin)
    }

    /// 拖拽结束：≤18pt（圆球 ≤10pt）吸附成窄条，否则停在原地
    private func endPanelDrag() {
        guard isDraggingPanel else { return }
        isDraggingPanel = false
        handleDragEnd()
    }

    private func handleDragEnd() {
        guard (floatState == .expanded || floatState == .orb), let panel = floatPanel else { return }
        guard let screen = screenForFrame(panel.frame) ?? mainScreen() else {
            if floatState == .expanded { saveFloatOrigin() }
            return
        }
        let vis = screen.visibleFrame
        let f = panel.frame
        // 已经压出屏外的边按 0 算：拖过去就吸，不用再往回够
        let dLeft  = max(0, f.minX - vis.minX)
        let dRight = max(0, vis.maxX - f.maxX)
        let dTop   = max(0, vis.maxY - f.maxY)
        let nearest = min(dLeft, min(dRight, dTop))

        let threshold: CGFloat = (floatState == .orb) ? Self.orbSnapThreshold : Self.snapThreshold

        // 松手时离最近那条边够近就吸附收起
        if nearest <= threshold {
            dockAnchor = NSPoint(x: f.midX, y: f.midY)
            dockEdge = (nearest == dTop) ? .top : (dLeft < dRight ? .left : .right)
            if floatState == .expanded {
                collapseAnimated(on: vis)
            } else {
                // 圆球贴边后直接变为吸附胶囊
                dockScreenFrame = vis
                hoverSuppressUntil = Date().addingTimeInterval(0.45)
                floatState = .docked
                applyFloatState()
            }
            NSLog("[一见] drag snap → %@ (nearest=%.1f)", dockEdge.rawValue, nearest)
        } else if floatState == .expanded {
            saveFloatOrigin()
        } else {
            // 圆球松手在屏内：保证不掉出可视区域
            let clampedX = min(max(f.origin.x, vis.minX + 6), vis.maxX - Self.orbSize - 6)
            let clampedY = min(max(f.origin.y, vis.minY + 6), vis.maxY - Self.orbSize - 6)
            if abs(clampedX - f.origin.x) > 0.5 || abs(clampedY - f.origin.y) > 0.5 {
                setFrameNow(NSRect(x: clampedX, y: clampedY, width: Self.orbSize, height: Self.orbSize))
            }
        }
    }

    // MARK: - 状态应用

    /// 应用当前状态（只摆位置与内容，不在这里播动画）
    func applyFloatState() {
        guard let panel = floatPanel else { return }

        switch floatState {
        case .expanded:
            stopHoverWatch()
            panel.hasShadow = true
            panel.alphaValue = floatAlpha
            let oldFrame = panel.frame
            var origin: NSPoint
            if oldFrame.width <= Self.orbSize + 2 {
                // 从圆球切到展开：以圆球中心为锚点向四周展开，再 clamp 到屏幕内
                origin = NSPoint(
                    x: oldFrame.midX - Self.panelWidth / 2,
                    y: oldFrame.midY - panelHeight / 2
                )
            } else {
                origin = oldFrame.origin
            }
            if let screen = screenForFrame(oldFrame) ?? mainScreen() {
                let vis = screen.visibleFrame
                origin.x = min(max(origin.x, vis.minX), vis.maxX - Self.panelWidth)
                origin.y = min(max(origin.y, vis.minY), vis.maxY - panelHeight)
            }
            contentReveal = 1
            layoutGlass()
            setFrameNow(NSRect(origin: origin, size: panelSize))
            saveFloatOrigin()

        case .docked:
            if dockAnchor == .zero {
                let f = panel.frame
                dockAnchor = NSPoint(x: f.midX, y: f.midY)
            }
            let vis: NSRect
            if dockScreenFrame != .zero {
                vis = dockScreenFrame
            } else if let screen = screenForFrame(panel.frame) ?? mainScreen() {
                vis = screen.visibleFrame
                dockScreenFrame = vis
            } else {
                return
            }
            // 收起条很窄，系统投影会变成一圈黑边；收起态关投影
            panel.hasShadow = false
            panel.alphaValue = floatAlpha
            layoutGlass()
            setFrameNow(dockedFrame(on: vis))

        case .orb:
            stopHoverWatch()
            panel.hasShadow = true
            panel.alphaValue = floatAlpha
            let oldFrame = panel.frame
            let screen = screenForFrame(oldFrame) ?? mainScreen()
            let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            // 根据旧位置计算合理圆球位置：
            // 若旧窗口大半在屏外（来自吸附态），落在对应屏边内侧 20pt；若来自展开态，取右上/中心区域，避免掉到屏幕外
            let anchor: NSPoint
            if oldFrame.width <= Self.orbSize + 2, vis.intersects(oldFrame) {
                anchor = NSPoint(x: oldFrame.midX, y: oldFrame.midY)
            } else if !vis.contains(NSPoint(x: oldFrame.midX, y: oldFrame.midY)) {
                let df = dockFrame()
                switch dockEdge {
                case .right:
                    anchor = NSPoint(x: vis.maxX - Self.orbSize / 2 - 20, y: df.midY)
                case .left:
                    anchor = NSPoint(x: vis.minX + Self.orbSize / 2 + 20, y: df.midY)
                case .top:
                    anchor = NSPoint(x: df.midX, y: vis.maxY - Self.orbSize / 2 - 20)
                }
            } else {
                anchor = NSPoint(x: oldFrame.maxX - Self.orbSize / 2 - 12, y: oldFrame.maxY - Self.orbSize / 2 - 12)
            }
            let ox = min(max(anchor.x - Self.orbSize / 2, vis.minX + 12), vis.maxX - Self.orbSize - 12)
            let oy = min(max(anchor.y - Self.orbSize / 2, vis.minY + 12), vis.maxY - Self.orbSize - 12)
            contentReveal = 1
            layoutGlass()
            setFrameNow(NSRect(x: ox, y: oy, width: Self.orbSize, height: Self.orbSize))
        }
    }

    /// 即时改 frame（不带动画），顺手屏蔽 didMove 的回写
    private func setFrameNow(_ frame: NSRect) {
        guard let panel = floatPanel else { return }
        ignoreMoveUntil = max(ignoreMoveUntil, Date().addingTimeInterval(0.15))
        panel.setFrame(frame, display: true)
    }

    /// 收起条真正可见的那一条（hover 联合矩形判定也用它）
    func dockFrame() -> NSRect {
        let vis: NSRect
        if dockScreenFrame != .zero {
            vis = dockScreenFrame
        } else if let screen = screenFor(floatPanel?.frame ?? .zero) ?? mainScreen() {
            vis = screen.visibleFrame
        } else {
            return .zero
        }
        let f = dockedFrame(on: vis)
        let len = dockLength
        switch dockEdge {
        case .right:
            return NSRect(x: vis.maxX - Self.dockVisible, y: f.midY - len / 2,
                          width: Self.dockVisible, height: len)
        case .left:
            return NSRect(x: vis.minX, y: f.midY - len / 2,
                          width: Self.dockVisible, height: len)
        case .top:
            return NSRect(x: f.midX - len / 2, y: vis.maxY - Self.dockVisible,
                          width: len, height: Self.dockVisible)
        }
    }

    /// 收起态窗口 frame：窗口仍是 280×内容高，只留 10pt 在屏内
    private func dockedFrame(on vis: NSRect) -> NSRect {
        let anchor = dockAnchor == .zero
            ? NSPoint(x: vis.midX, y: vis.midY)
            : dockAnchor
        let w = Self.panelWidth
        let h = panelHeight
        switch dockEdge {
        case .right:
            let y = min(max(anchor.y - h / 2, vis.minY), vis.maxY - h)
            return NSRect(x: vis.maxX - Self.dockVisible, y: y, width: w, height: h)
        case .left:
            let y = min(max(anchor.y - h / 2, vis.minY), vis.maxY - h)
            return NSRect(x: vis.minX + Self.dockVisible - w, y: y, width: w, height: h)
        case .top:
            let x = min(max(anchor.x - w / 2, vis.minX), vis.maxX - w)
            return NSRect(x: x, y: vis.maxY - Self.dockVisible, width: w, height: h)
        }
    }

    /// 展开态 frame：与收起态同一条轴，只差一个位移 → 纯平移
    private func expandedFrame(from docked: NSRect, edge: DockEdge, vis: NSRect) -> NSRect {
        switch edge {
        case .right:
            return NSRect(x: vis.maxX - Self.panelWidth, y: docked.origin.y,
                          width: Self.panelWidth, height: panelHeight)
        case .left:
            return NSRect(x: vis.minX, y: docked.origin.y,
                          width: Self.panelWidth, height: panelHeight)
        case .top:
            return NSRect(x: docked.origin.x, y: vis.maxY - panelHeight,
                          width: Self.panelWidth, height: panelHeight)
        }
    }

    private func screenFor(_ frame: NSRect) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? mainScreen()
    }

    /// 按与各屏的相交面积选屏：拖动时窗口可能一半在屏外，中心点判定会落空
    private func screenForFrame(_ frame: NSRect) -> NSScreen? {
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let hit = screen.frame.intersection(frame)
            guard !hit.isNull else { continue }
            let area = hit.width * hit.height
            if area > bestArea {
                bestArea = area
                best = screen
            }
        }
        return best
    }

    // MARK: - 展开 / 收起动效（GPU 液态变形：从屏边胶囊原地舒展成毛玻璃面板）

    private static let morphOutCurve = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
    private static let morphInCurve  = CAMediaTimingFunction(controlPoints: 0.40, 0.0, 0.20, 1.0)
    private static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner,
        .layerMinXMaxYCorner, .layerMaxXMaxYCorner
    ]

    /// 从收起胶囊液态舒展为完整面板（窗口原地定位、毛玻璃层丝滑变形 + 内容弹性浮现）
    func expand(fromHover: Bool = false) {
        expandedByHover = fromHover
        hoverEnteredAt = nil
        hoverOutsideAt = nil
        if fromHover {
            ensureHoverWatch()
        } else {
            stopHoverWatch()
        }
        guard let panel = floatPanel, let glass = hoverView else { return }
        if floatState == .orb {
            expandFromOrb()
            return
        }
        guard floatState == .docked else {
            contentReveal = 1
            floatState = .expanded
            applyFloatState()
            return
        }

        var vis = dockScreenFrame
        if vis == .zero {
            vis = (screenFor(panel.frame) ?? mainScreen())?.visibleFrame ?? .zero
            dockScreenFrame = vis
        }
        guard vis != .zero else {
            contentReveal = 1
            floatState = .expanded
            applyFloatState()
            return
        }

        animGeneration += 1
        let gen = animGeneration

        let target = expandedFrame(from: dockedFrame(on: vis), edge: dockEdge, vis: vis)
        let fullRect = NSRect(origin: .zero, size: panelSize)
        let pillRect = pillRectInExpanded()
        let startHostRect = hostingMorphFrame(for: pillRect)
        let startRadius = Self.dockVisible / 2

        // 1. 无动画把窗口瞬移到展开位，同时把玻璃层精准摆在原胶囊的屏幕坐标（视觉 0 像素跳动）
        ignoreMoveUntil = Date().addingTimeInterval(0.6)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.hasShadow = false
        panel.alphaValue = floatAlpha
        panel.setFrame(target, display: false)
        glass.frame = pillRect
        glass.layer?.masksToBounds = true
        glass.layer?.cornerRadius = startRadius
        glass.layer?.maskedCorners = dockCornerMask(for: dockEdge)
        contentReveal = 0
        floatState = .expanded
        panelHostingView?.frame = startHostRect
        panel.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()

        // 2. GPU 丝滑液态变形：胶囊 → 完整圆角面板 + 内容弹性淡入舒展
        let duration: TimeInterval = 0.30
        if let layer = glass.layer {
            layer.maskedCorners = Self.allCorners
            let rAnim = CABasicAnimation(keyPath: "cornerRadius")
            rAnim.fromValue = startRadius
            rAnim.toValue = 22.0
            rAnim.duration = duration
            rAnim.timingFunction = Self.morphOutCurve
            layer.cornerRadius = 22
            layer.add(rAnim, forKey: "cornerRadius")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Self.morphOutCurve
            ctx.allowsImplicitAnimation = true
            glass.animator().frame = fullRect
            self.panelHostingView?.animator().frame = fullRect
        }, completionHandler: { [weak self, weak panel] in
            guard let self, let panel, gen == self.animGeneration else { return }
            panel.hasShadow = true
            self.layoutGlass()
            self.saveFloatOrigin()
        })

        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
            self.contentReveal = 1
        }

        // 展开时触发 5 分钟防抖刷新（5 分钟内重复展开零请求）
        Task { await model.quotaStore?.refreshIfStale() }
        NSLog("[一见] morph expand from dock(%@) — frame=%@", dockEdge.rawValue, NSStringFromRect(target))
    }

    /// 收起：按当前窗口位置选最近一条屏边，收回为屏边胶囊
    func dockToNearestEdge() {
        guard let panel = floatPanel else { return }
        guard let screen = screenForFrame(panel.frame) ?? mainScreen() else {
            contentReveal = 1
            floatState = .docked
            applyFloatState()
            return
        }
        let vis = screen.visibleFrame
        let f = panel.frame
        let dLeft  = abs(f.minX - vis.minX)
        let dRight = abs(vis.maxX - f.maxX)
        let dTop   = abs(vis.maxY - f.maxY)
        let nearest = min(dLeft, min(dRight, dTop))
        dockAnchor = NSPoint(x: f.midX, y: f.midY)
        dockEdge = (nearest == dTop) ? .top : (dLeft < dRight ? .left : .right)
        if floatState == .expanded {
            collapseAnimated(on: vis)
        } else {
            dockScreenFrame = vis
            hoverSuppressUntil = Date().addingTimeInterval(0.45)
            contentReveal = 1
            floatState = .docked
            applyFloatState()
        }
    }

    /// 液态收回：内容轻淡出 + 毛玻璃卡片原地收缩贴边成胶囊 → 无缝切换为收起态
    private func collapseAnimated(on vis: NSRect) {
        guard let panel = floatPanel, let glass = hoverView else { return }
        stopHoverWatch()
        animGeneration += 1
        let gen = animGeneration

        dockScreenFrame = vis
        hoverSuppressUntil = Date().addingTimeInterval(0.55)
        let dockedTarget = dockedFrame(on: vis)
        let alignedExpanded = expandedFrame(from: dockedTarget, edge: dockEdge, vis: vis)
        let pillRect = pillRectInExpanded()
        let endHostRect = hostingMorphFrame(for: pillRect)
        let endRadius = Self.dockVisible / 2

        ignoreMoveUntil = Date().addingTimeInterval(0.6)
        panel.hasShadow = false
        NSLog("[一见] morph collapse → %@ frame=%@", dockEdge.rawValue, NSStringFromRect(dockedTarget))

        // 内容快速柔和收起
        withAnimation(.easeIn(duration: 0.14)) {
            self.contentReveal = 0
        }

        let duration: TimeInterval = 0.24
        if let layer = glass.layer {
            let rAnim = CABasicAnimation(keyPath: "cornerRadius")
            rAnim.fromValue = layer.presentation()?.cornerRadius ?? layer.cornerRadius
            rAnim.toValue = endRadius
            rAnim.duration = duration
            rAnim.timingFunction = Self.morphInCurve
            layer.cornerRadius = endRadius
            layer.add(rAnim, forKey: "cornerRadius")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Self.morphInCurve
            ctx.allowsImplicitAnimation = true
            // 若面板拖离屏边有一小段距离，同步贴齐屏边并收缩为胶囊
            if abs(panel.frame.origin.x - alignedExpanded.origin.x) > 0.5 ||
               abs(panel.frame.origin.y - alignedExpanded.origin.y) > 0.5 {
                panel.animator().setFrame(alignedExpanded, display: false)
            }
            glass.animator().frame = pillRect
            self.panelHostingView?.animator().frame = endHostRect
        }, completionHandler: { [weak self, weak panel] in
            guard let self, let panel, gen == self.animGeneration else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.hasShadow = false
            self.floatState = .docked
            self.contentReveal = 1
            self.layoutGlass()
            self.setFrameNow(dockedTarget)
            panel.contentView?.layoutSubtreeIfNeeded()
            CATransaction.commit()
        })
    }

    /// 拖出变圆球
    func toOrb() {
        stopHoverWatch()
        floatState = .orb
        applyFloatState()
    }

    /// 圆球态单击展开为完整面板（以圆球位置为中心锚点平滑弹出，并走 5 分钟防抖刷新）
    func expandFromOrb() {
        guard let panel = floatPanel, let glass = hoverView else { return }
        stopHoverWatch()
        animGeneration += 1
        let gen = animGeneration

        let oldFrame = panel.frame
        let screen = screenForFrame(oldFrame) ?? mainScreen()
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetX = min(max(oldFrame.midX - Self.panelWidth / 2, vis.minX + 8), vis.maxX - Self.panelWidth - 8)
        let targetY = min(max(oldFrame.midY - panelHeight / 2, vis.minY + 8), vis.maxY - panelHeight - 8)
        let targetFrame = NSRect(x: targetX, y: targetY, width: Self.panelWidth, height: panelHeight)
        let fullRect = NSRect(origin: .zero, size: panelSize)

        // 圆球在展开态窗口坐标系内的精准位置
        let orbRectInExpanded = NSRect(
            x: oldFrame.origin.x - targetFrame.origin.x,
            y: oldFrame.origin.y - targetFrame.origin.y,
            width: Self.orbSize,
            height: Self.orbSize
        )
        let startHostRect = NSRect(
            x: orbRectInExpanded.midX - Self.panelWidth / 2,
            y: orbRectInExpanded.midY - panelHeight / 2,
            width: Self.panelWidth,
            height: panelHeight
        )

        ignoreMoveUntil = Date().addingTimeInterval(0.6)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.hasShadow = false
        panel.alphaValue = floatAlpha
        panel.setFrame(targetFrame, display: false)
        glass.frame = orbRectInExpanded
        glass.layer?.masksToBounds = true
        glass.layer?.cornerRadius = Self.orbSize / 2
        glass.layer?.maskedCorners = Self.allCorners
        contentReveal = 0
        floatState = .expanded
        panelHostingView?.frame = startHostRect
        panel.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()

        let duration: TimeInterval = 0.28
        if let layer = glass.layer {
            let rAnim = CABasicAnimation(keyPath: "cornerRadius")
            rAnim.fromValue = Self.orbSize / 2
            rAnim.toValue = 22.0
            rAnim.duration = duration
            rAnim.timingFunction = Self.morphOutCurve
            layer.cornerRadius = 22
            layer.add(rAnim, forKey: "cornerRadius")
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Self.morphOutCurve
            ctx.allowsImplicitAnimation = true
            glass.animator().frame = fullRect
            self.panelHostingView?.animator().frame = fullRect
        }, completionHandler: { [weak self, weak panel] in
            guard let self, let panel, gen == self.animGeneration else { return }
            panel.hasShadow = true
            self.layoutGlass()
            self.saveFloatOrigin()
        })

        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
            self.contentReveal = 1
        }

        Task { await model.quotaStore?.refreshIfStale() }
    }

    /// 兼容旧调用：强制贴右边缘
    func dockToRightEdge() {
        guard let panel = floatPanel else { return }
        if floatState == .docked {
            dockEdge = .right
            if dockScreenFrame == .zero,
               let screen = screenFor(panel.frame) ?? mainScreen() {
                dockScreenFrame = screen.visibleFrame
            }
            applyFloatState()
            return
        }
        guard let screen = screenFor(panel.frame) ?? mainScreen() else { return }
        let f = panel.frame
        dockAnchor = NSPoint(x: f.midX, y: f.midY)
        dockEdge = .right
        collapseAnimated(on: screen.visibleFrame)
    }

    /// 切换状态（调试用）
    func cycleState() {
        switch floatState {
        case .docked:
            expand()
        case .expanded:
            dockToNearestEdge()
        case .orb:
            floatState = .docked
            applyFloatState()
        }
    }

    // MARK: - 自定义深色玻璃设置子窗口（与主面板视觉统一）

    func showSettingsWindow(tab: SettingsRootView.SidebarItem? = nil) {
        if let tab {
            selectedSettingsTab = tab
        }
        if settingsWindow == nil {
            createSettingsWindow()
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        settingsWindow?.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func createSettingsWindow() {
        let size = NSSize(width: 760, height: 560)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "一见 · 设置"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.minSize = NSSize(width: 640, height: 460)
        window.setFrameAutosaveName("YiJianSettingsWindow")
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)

        if let screen = NSScreen.screens.first {
            let frame = screen.visibleFrame
            let x = frame.midX - size.width / 2
            let y = frame.midY - size.height / 2
            window.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            window.center()
        }

        // 真实毛玻璃底层，配合 SwiftUI 紫雾玻璃着色，与悬浮面板同源
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: SettingsRootView(model: model, windowManager: self))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: blur.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
        ])

        window.contentView = blur
        settingsWindow = window
    }
}

// MARK: - 悬浮窗根视图（按状态切换内容）

struct FloatPanelRoot: View {
    @ObservedObject var model: AppModel
    @ObservedObject var windowManager: WindowManager

    var body: some View {
        switch windowManager.floatState {
        case .docked:
            DockedFloatContent(model: model, edge: windowManager.dockEdge)
        case .expanded:
            FloatPanelContent(
                model: model,
                reveal: windowManager.contentReveal,
                dockEdge: windowManager.dockEdge,
                shimmerActive: windowManager.floatVisible && windowManager.floatState == .expanded
            )
        case .orb:
            OrbFloatContent(model: model)
        }
    }
}

// MARK: - 面板玻璃底（真实毛玻璃来自窗口 NSVisualEffectView，这里只补色调与防白底）

struct PanelGlassBackground: View {
    var body: some View {
        ZStack {
            // v1.2：保底只垫在内容层之下（深色但不满铺）
            LinearGradient(
                colors: [SoftPalette.baseDark.opacity(0.50), SoftPalette.baseDark.opacity(0.42)],
                startPoint: .top, endPoint: .bottom
            )
            // 内填充：偏紫玻璃
            LinearGradient(
                colors: [SoftPalette.innerFill.opacity(0.50), SoftPalette.innerFill.opacity(0.44)],
                startPoint: .top, endPoint: .bottom
            )
            // 青紫渐变雾：让玻璃有颜色，不发灰
            LinearGradient(
                colors: [SoftPalette.tintTop, Color.clear, SoftPalette.tintBottom],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [SoftPalette.freshGlow, Color.clear],
                center: .topLeading, startRadius: 0, endRadius: 280
            )
            // 右下紫雾：目标稿的紫玻璃来源
            RadialGradient(
                colors: [SoftPalette.violetGlow.opacity(0.22), Color.clear],
                center: .bottomTrailing, startRadius: 0, endRadius: 360
            )
            // 顶部高光
            LinearGradient(
                colors: [Color.white.opacity(0.10), Color.clear],
                startPoint: .top, endPoint: .center
            )
        }
    }
}

// MARK: - 悬浮窗展开态（Soft v0.7 规格 §4.2：两枚 52pt 大环版式）

struct FloatPanelContent: View {
    @ObservedObject var model: AppModel
    var reveal: Double = 1
    var dockEdge: DockEdge = .right
    var shimmerActive: Bool = true

    private var revealAnchor: UnitPoint {
        switch dockEdge {
        case .right: return .trailing
        case .left:  return .leading
        case .top:   return .top
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if let quota = model.quotaStore {
                FloatQuotaSection(store: quota)
                    .frame(maxHeight: .infinity)
            } else {
                Text("额度模块未加载")
                    .font(.system(size: 11))
                    .foregroundStyle(SoftPalette.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
            }

            // PRD v1.4 §3.2.2：面板只留额度 + 今日待办 + 一行只读更新时间
            FloatTodoSection(todoStore: model.todoStore, shimmerActive: shimmerActive)
        }
        .opacity(reveal)
        .scaleEffect(0.92 + 0.08 * reveal, anchor: revealAnchor)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(PanelGlassBackground())
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.14 * reveal), Color.white.opacity(0.02 * reveal)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
    }

    // MARK: - 头部（一见 + ↻ / — / ⚙）

    private var header: some View {
        HStack(spacing: 6) {
            Text("一见")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color.white, Color(hex: 0x9FE9FF), Color(hex: 0xC7B2FF)],
                        startPoint: .leading, endPoint: .trailing
                    )
                )

            Spacer()

            // 右上角三个操作按钮 26×26、清晰亮色图标
            if let quota = model.quotaStore {
                QuotaRefreshButton(store: quota)
            }
            circleButton("minus") {
                model.windowManager?.dockToNearestEdge()
            }
            circleButton("gearshape") {
                model.windowManager?.showSettingsWindow()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func circleButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))
                .frame(width: 26, height: 26)
                .background(Color.white.opacity(0.11))
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 右上角刷新按钮（独立观察 QuotaStore，刷新中换亮色 spinner 并禁用）

struct QuotaRefreshButton: View {
    @ObservedObject var store: QuotaStore

    var body: some View {
        Button {
            Task { await store.refreshQuota(forceRefresh: true) }
        } label: {
            ZStack {
                if store.isFetching {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.68)
                        .brightness(0.4)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                }
            }
            .frame(width: 26, height: 26)
            .background(Color.white.opacity(0.11))
            .clipShape(Circle())
            .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(store.isFetching)
        .opacity(store.isFetching ? 0.92 : 1)
        .help("刷新额度")
    }
}

// MARK: - 悬浮窗额度区（独立观察 QuotaStore，规格 §4.2 大环）

struct FloatQuotaSection: View {
    @ObservedObject var store: QuotaStore

    private var quotaSources: [UsageSource] { store.activeSources }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题行：AI 用量 + 刷新时间（清晰字号与高对比度）
            HStack {
                Text("AI 用量")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SoftPalette.textSecondary)
                    .tracking(0.3)
                Spacer()
                Group {
                    if store.isFetching {
                        Text("刷新中…")
                    } else if let date = store.lastRefreshDate {
                        Text("\(timeText(date)) 更新")
                    } else {
                        Text("—")
                    }
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(SoftPalette.textSecondary)
                .monospacedDigit()
            }
            .padding(.horizontal, 16)
            .padding(.top, 2)
            .padding(.bottom, 4)

            // 每个额度源均分剩余高度，整卡不留一大截空白
            VStack(spacing: 0) {
                if quotaSources.isEmpty {
                    Text("请在设置中启用至少一个额度来源")
                        .font(.system(size: 11))
                        .foregroundStyle(SoftPalette.textTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                } else {
                    ForEach(Array(quotaSources.enumerated()), id: \.element) { index, source in
                        Group {
                            if let result = store.windowResult(for: source), !result.windows.isEmpty {
                                providerBlock(result)
                            } else if let result = store.windowResult(for: source), let spend = result.dailySpend {
                                progressBarProviderBlock(result, spend: spend)
                            } else if let result = store.windowResult(for: source), let balance = result.balance {
                                balanceProviderBlock(result, balance: balance)
                            } else {
                                unknownProviderRow(source)
                            }
                        }
                        .frame(maxHeight: .infinity)

                        if index < quotaSources.count - 1 {
                            SoftDivider()
                                .padding(.horizontal, 14)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.bottom, 6)
    }

    // MARK: - provider 块（logo + 名称 + 副标题 + 状态点 + 环）

    private func providerBlock(_ result: QuotaWindowResult) -> some View {
        let windows = result.windows.sorted { $0.limitWindowSeconds < $1.limitWindowSeconds }
        return HStack(alignment: .center, spacing: 8) {
            // v2.0：icon 20×20 跟「标题行」（行高 20）中心对齐；整块在环直径 56 内垂直居中
            HStack(alignment: .top, spacing: 7) {
                logoBadge(result.source)

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 5) {
                        Text(Self.panelName(result.source))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SoftPalette.textPrimary)
                            .lineLimit(1)
                            .layoutPriority(2)

                        Text(Self.panelSubtitle(result))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.textWeak)
                            .lineLimit(1)
                            .layoutPriority(1)

                        if result.expired {
                            Circle()
                                .fill(SoftPalette.low)
                                .frame(width: 5.5, height: 5.5)
                                .help("上次刷新失败（\(result.errorMessage ?? "网络异常")），当前为缓存值")
                        }
                    }
                    .frame(height: 20)

                    VStack(alignment: .leading, spacing: 1.5) {
                        ForEach(Array(windows.enumerated()), id: \.offset) { _, w in
                            HStack(spacing: 0) {
                                if result.source != .grokbot {
                                    Text(Self.shortWindowLabel(w))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(SoftPalette.windowName)
                                        .frame(width: 36, alignment: .leading)
                                        .lineLimit(1)
                                }
                                Text(result.source == .grokbot ? Self.grokBotResetText(w) : Self.resetSuffix(w))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(SoftPalette.countdownValue)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .frame(height: 14)
                        }

                        if let extra = result.extraQuotaText, !extra.isEmpty {
                            Text(extra)
                                .font(.system(size: 10))
                                .foregroundStyle(SoftPalette.textSecondary)
                                .lineLimit(1)
                                .frame(height: 14)
                        }
                    }
                }
            }
            // 硬上限 = 环直径：超出就截断，不许把行撑高；.leading = 水平靠左、垂直居中
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .leading)

            // v2.0：环距 8 → 12，右缘位置不变（环组 fixedSize 靠右）
            HStack(alignment: .center, spacing: 12) {
                ForEach(Array(windows.enumerated()), id: \.offset) { _, w in
                    RingView(
                        remainingPercent: w.remainingPercent,
                        windowLabel: "",
                        resetText: "",
                        status: w.status,
                        size: 56,
                        compact: true,
                        innerTag: Self.shortWindowLabel(w)
                    )
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    // MARK: - 余额 + 近期花费折线型 provider 块（通栏折线仅在成功拉取官网明细后展示）

    private func balanceProviderBlock(_ result: QuotaWindowResult, balance: BalanceInfo) -> some View {
        let days = balance.recentDailySpends
        let hasChart = !days.isEmpty
        let sym = balance.currencySymbol
        let balanceColor = SoftPalette.balanceAmountColor(for: result.status, isAvailable: balance.isAvailable)

        return VStack(alignment: .leading, spacing: hasChart ? 5 : 0) {
            // 顶行：蓝鲸图标 + DeepSeek API + 右侧余额数字（翡翠绿 / 橙 / 红）
            HStack(spacing: 7) {
                logoBadge(result.source)

                HStack(spacing: 5) {
                    Text(Self.panelName(result.source))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SoftPalette.textPrimary)
                        .lineLimit(1)
                    Text(Self.panelSubtitle(result))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SoftPalette.textWeak)
                        .lineLimit(1)
                    if result.expired {
                        Circle()
                            .fill(SoftPalette.low)
                            .frame(width: 5.5, height: 5.5)
                            .help("上次刷新失败（\(result.errorMessage ?? "网络异常")），当前为缓存值")
                    }
                }

                Spacer(minLength: 4)

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("余")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                    Text("\(sym)\(balance.formattedTotal)")
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(balanceColor)
                        .monospacedDigit()
                }
            }
            .frame(height: 20)

            if hasChart {
                // 中行：通栏近 7 天花费平滑折线图（仅来自官网明细接口）
                SpendSparklineView(
                    points: days,
                    accentColor: SoftPalette.deepSeekLogo,
                    height: 30,
                    showNodes: true
                )

                // 底行：近 N 天总花费 + 今日花费
                HStack {
                    Text(balance.isAvailable ? "近\(days.count)天花费 \(sym)\(Self.formatSpend(balance.recentTotalSpend))" : "余额不足")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(balance.isAvailable ? SoftPalette.windowName : SoftPalette.overdraft)
                        .monospacedDigit()
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("今日 \(sym)\(Self.formatSpend(balance.todaySpend))")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SoftPalette.spendAmountColor(for: .active))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .frame(height: 13)
            }
        }
        .frame(maxWidth: .infinity, minHeight: hasChart ? 72 : 36, maxHeight: hasChart ? 72 : 36, alignment: .center)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private static func formatSpend(_ value: Double) -> String {
        if value >= 100 { return String(format: "%.1f", value) }
        if value >= 10  { return String(format: "%.1f", value) }
        return String(format: "%.2f", value)
    }

    // MARK: - 按日消耗横向进度条 provider 块（公司内部模型：当日消耗 / 每日上限，横向发光百分比条）

    private func progressBarProviderBlock(_ result: QuotaWindowResult, spend: DailySpendInfo) -> some View {
        let statusColor = result.status.softColor
        let pctInt = Int(spend.usedPercent.rounded())
        let pctDetail = String(format: "%.1f%%", spend.usedPercent)

        return VStack(alignment: .leading, spacing: 6) {
            // 顶行：图标 + 名称 + 今日 + 右侧消耗金额 & 百分比徽章
            HStack(spacing: 7) {
                logoBadge(result.source)

                HStack(spacing: 5) {
                    Text(Self.panelName(result.source))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SoftPalette.textPrimary)
                        .lineLimit(1)
                    Text(Self.panelSubtitle(result))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SoftPalette.textWeak)
                        .lineLimit(1)
                    if result.expired {
                        Circle()
                            .fill(SoftPalette.low)
                            .frame(width: 5.5, height: 5.5)
                            .help("上次刷新失败（\(result.errorMessage ?? "网络异常")），当前为缓存值")
                    }
                }

                Spacer(minLength: 4)

                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(spend.currencySymbol)\(spend.formattedCompactSpent)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(SoftPalette.spendAmountColor(for: result.status))
                        .monospacedDigit()
                    Text("/\(spend.formattedLimit)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(SoftPalette.textWeak)
                        .monospacedDigit()
                }

                Text("\(pctInt)%")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(statusColor)
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(statusColor.opacity(0.16))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(statusColor.opacity(0.35), lineWidth: 0.6)
                    )
            }
            .frame(height: 20)

            // 中行：通栏横向百分比进度条
            HorizontalSpendBar(percent: spend.usedPercent, status: result.status, height: 8)

            // 底行：剩余金额 + 已用精确占比（或请求次数）
            HStack {
                Text("今日剩余 \(spend.currencySymbol)\(spend.formattedRemaining)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(SoftPalette.windowName)
                    .monospacedDigit()
                Spacer()
                if let reqs = spend.requests, reqs > 0 {
                    Text("\(reqs) 次 · 已用 \(pctDetail)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .monospacedDigit()
                } else {
                    Text("已用 \(pctDetail)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .monospacedDigit()
                }
            }
            .frame(height: 13)
        }
        .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .center)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    /// v1.5：环下倒计时「1h21m 后」/「—」/「即将重置」，支持自定义说明（如 Muse 额外额度）
    private static func resetSuffix(_ w: UsageWindow) -> String {
        if let custom = w.customSubtitle, !custom.isEmpty { return custom }
        guard let resetAt = w.resetAt else { return "—" }
        let secs = Int(resetAt.timeIntervalSinceNow)
        if secs < 60 { return "即将重置" }
        if secs > 99 * 86400 { return "99 天+" }
        return w.resetCountdownText + " 后"
    }

    static func grokBotResetText(_ window: UsageWindow, now: Date = Date()) -> String {
        guard let resetAt = window.resetAt else { return "重置时间未知" }
        let remaining = resetAt.timeIntervalSince(now)
        if remaining < 60 { return "即将重置" }
        if remaining > 99 * 86400 { return "重置时间超过 99 天" }

        let seconds = Int(remaining)
        if seconds >= 86400 {
            let days = seconds / 86400
            let hours = seconds % 86400 / 3600
            return hours == 0 ? "\(days) 天后重置" : "\(days) 天 \(hours) 小时后重置"
        }
        if seconds >= 3600 {
            let hours = Int(ceil(remaining / 3600))
            return "约 \(hours) 小时后重置"
        }
        return "\(seconds / 60) 分钟后重置"
    }

    /// 取不到额度的来源：与正常行完全对齐（左 padding 14pt + icon 与标题行顶对齐）
    private func unknownProviderRow(_ source: UsageSource) -> some View {
        let msg = store.windowResult(for: source)?.errorMessage
        let color = QuotaStatus.unknown.softColor
        let museNeedsLogin: Bool = {
            guard source == .muse else { return false }
            guard let msg, !msg.isEmpty else { return !store.museConnected }
            return msg.contains("登录") || msg.contains("过期") || msg.contains("Cookie") || msg.contains("钥匙串")
        }()

        return HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                logoBadge(source)

                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.panelName(source))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SoftPalette.textPrimary)
                        .frame(height: 20, alignment: .leading)
                    if let msg, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 10))
                            .foregroundStyle(SoftPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if source == .muse {
                if museNeedsLogin {
                    Button {
                        store.openMuseLogin()
                    } label: {
                        Text("去浏览器登录")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.museLogo)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.museLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        Task { await store.refreshSingle(.muse, forceRefresh: true) }
                    } label: {
                        Text("重试")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.museLogo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.museLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if source == .deepseek {
                if store.deepSeekConfigured {
                    Button {
                        Task { await store.refreshSingle(.deepseek, forceRefresh: true) }
                    } label: {
                        Text("重试")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.deepSeekLogo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.deepSeekLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        (NSApp.delegate as? AppDelegate)?.windowManager?.showSettingsWindow(tab: .quota)
                    } label: {
                        Text("配置 Key")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.deepSeekLogo)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.deepSeekLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if source == .companyModel {
                if store.companyModelConfigured {
                    Button {
                        Task { await store.refreshSingle(.companyModel, forceRefresh: true) }
                    } label: {
                        Text("重试")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.companyModelLogo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.companyModelLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        (NSApp.delegate as? AppDelegate)?.windowManager?.showSettingsWindow(tab: .quota)
                    } label: {
                        Text("配置 cURL")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SoftPalette.companyModelLogo)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(SoftPalette.companyModelLogo.opacity(0.18))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .stroke(color.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                        .frame(width: 11, height: 11)
                    Text("无法统计")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func logoBadge(_ source: UsageSource) -> some View {
        Group {
            if source == .companyModel {
                DeepBankTriBarIcon(size: 20)
            } else if let image = Self.logoImage(source) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(Self.logoColor(source).opacity(0.16))
                    Image(systemName: Self.logoSymbol(source))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Self.logoColor(source))
                }
            }
        }
        .frame(width: 20, height: 20)
        .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
    }

    private static var logoCache: [UsageSource: NSImage] = [:]

    /// 官方图标：从本机 App 的 icns 提取，打包进 Resources（带内存缓存）
    static func logoImage(_ source: UsageSource) -> NSImage? {
        if let cached = logoCache[source] { return cached }
        let name: String
        switch source {
        case .cursor:      name = "ProviderCursor"
        case .grokbot:     name = "ProviderGrokBot"
        case .codex:       name = "ProviderCodex"
        case .antigravity: name = "ProviderGemini"
        case .muse:        name = "ProviderMuse"
        case .deepseek:    name = "ProviderDeepSeek"
        default:           return nil
        }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        logoCache[source] = img
        return img
    }

    private static func shortWindowLabel(_ w: UsageWindow) -> String {
        if let custom = w.customLabel, !custom.isEmpty { return custom }
        let hours = Double(w.limitWindowSeconds) / 3600
        if hours >= 24 {
            let days = w.limitWindowSeconds / 86400
            return days >= 25 ? "本月" : "\(days) 天"
        } else if hours >= 1 {
            return "\(Int(hours.rounded())) 小时"
        } else {
            return "\(w.limitWindowSeconds / 60) 分钟"
        }
    }

    // MARK: - 展示名 / 图标（v1.2：SF Symbols）

    private static func panelName(_ source: UsageSource) -> String {
        switch source {
        case .cursor:       return "Cursor"
        case .codex:        return "Codex"
        case .antigravity:  return "Antigravity"
        case .grokbot:      return "Grok Bot"
        case .muse:         return "Muse"
        case .deepseek:     return "DeepSeek"
        case .companyModel: return "DeepBank"
        case .claude:       return "Claude"
        case .openbot:      return "OpenBot"
        }
    }

    private static func panelSubtitle(_ result: QuotaWindowResult) -> String {
        if let plan = result.planType, !plan.isEmpty {
            let lower = plan.lowercased()
            if result.source == .codex {
                if lower.contains("plus") { return "Plus" }
                if lower.contains("pro")  { return "Pro" }
                if lower.contains("free") { return "Free" }
            }
            return plan.prefix(1).uppercased() + plan.dropFirst()
        }
        switch result.source {
        case .cursor:       return "Pro"
        case .codex:        return "Plus"
        case .antigravity:  return "CLI"
        case .grokbot:      return "Bot"
        case .muse:         return "Web"
        case .deepseek:     return "API"
        case .companyModel: return "今日"
        case .claude:       return "Claude"
        case .openbot:      return "OpenBot"
        }
    }

    static func logoSymbol(_ source: UsageSource) -> String {
        switch source {
        case .cursor:       return "cursorarrow.rays"
        case .codex:        return "chevron.left.forwardslash.chevron.right"
        case .antigravity:  return "sparkles"
        case .grokbot:      return "bolt.circle.fill"
        case .muse:         return "wand.and.stars"
        case .deepseek:     return "yensign.circle.fill"
        case .companyModel: return "chart.bar.fill"
        case .claude:       return "asterisk"
        case .openbot:      return "circle.hexagongrid"
        }
    }

    static func logoColor(_ source: UsageSource) -> Color {
        switch source {
        case .cursor:       return SoftPalette.cursorLogo
        case .codex:        return SoftPalette.codexLogo
        case .antigravity:  return SoftPalette.geminiLogo
        case .grokbot:      return SoftPalette.grokBotLogo
        case .muse:         return SoftPalette.museLogo
        case .deepseek:     return SoftPalette.deepSeekLogo
        case .companyModel: return SoftPalette.companyModelLogo
        case .claude:       return SoftPalette.unknown
        case .openbot:      return SoftPalette.unknown
        }
    }

    private static let hhmmFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private func timeText(_ date: Date) -> String {
        Self.hhmmFormatter.string(from: date)
    }
}

// MARK: - 悬浮窗今日待办（独立观察 TodoStore，未完成待办带 GPU 扫光提示）

struct FloatTodoSection: View {
    @ObservedObject var todoStore: TodoStore
    var shimmerActive: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SoftDivider()
                .padding(.horizontal, 14)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("今日待办")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .tracking(0.3)
                    Spacer()
                    if todoStore.todayTodos.count > 3 {
                        Button {
                            (NSApp.delegate as? AppDelegate)?.model.windowManager?.showSettingsWindow(tab: .todo)
                        } label: {
                            Text("还有 \(todoStore.todayTodos.count - 3) 项")
                                .font(.system(size: 10.5))
                                .foregroundStyle(SoftPalette.textSecondary)
                                .monospacedDigit()
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        (NSApp.delegate as? AppDelegate)?.showAddTodoWindow()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .frame(width: 18, height: 18)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("新建待办")
                }

                if todoStore.todayTodos.isEmpty {
                    // PRD v1.4：不足三项也照常显示，空态一行
                    Text("今天没有待办")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SoftPalette.textTertiary)
                        .frame(height: 16, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: WindowManager.panelTodoRowSpacing) {
                        ForEach(Array(todoStore.todayTodos.prefix(3).enumerated()), id: \.element.id) { index, todo in
                            PanelTodoRow(
                                todo: todo,
                                shimmerActive: shimmerActive,
                                staggerDelay: Double(index) * 0.35,
                                onToggle: { todoStore.toggleComplete(todo.id) },
                                onCancelReminder: { todoStore.dismissReminder(todo.id, dueDate: todo.dueDate) }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 14)
        }
    }
}

/// 面板里的紧凑待办行，支持标记完成和取消提醒。
struct PanelTodoRow: View {
    let todo: Todo
    var shimmerActive: Bool = true
    var staggerDelay: TimeInterval = 0
    let onToggle: () -> Void
    let onCancelReminder: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let fillColor: Color = todo.completed
            ? Color.clear
            : (isUrgent ? Color(hex: 0xFFB340).opacity(0.11) : Color(hex: 0x64D2FF).opacity(0.08))
        let strokeColor: Color = todo.completed
            ? Color.clear
            : (isUrgent ? Color(hex: 0xFFB340).opacity(0.32) : Color(hex: 0x7FD4FF).opacity(0.22))

        HStack(spacing: 6) {
            Button(action: onToggle) {
                Image(systemName: todo.completed ? "checkmark.circle.fill" : (todo.recurrence.isRecurring ? "arrow.triangle.2.circlepath.circle" : "circle"))
                    .font(.system(size: 11))
                    .foregroundStyle(
                        todo.completed
                            ? SoftPalette.active
                            : (isUrgent ? Color(hex: 0xFFB340) : (todo.recurrence.isRecurring ? Color(hex: 0x7FD4FF) : SoftPalette.textSecondary))
                    )
            }
            .buttonStyle(.plain)
            .help(todo.completed ? "标记未完成" : "标记完成")

            Text(todo.title)
                .font(.system(size: 12, weight: todo.completed ? .regular : .medium))
                .strikethrough(todo.completed)
                .foregroundStyle(todo.completed ? SoftPalette.textTertiary : SoftPalette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(timeText)
                .font(.system(size: 10.5, weight: isUrgent ? .semibold : .medium))
                .foregroundStyle(isOverdue ? SoftPalette.overdraft : (isUrgent ? Color(hex: 0xFFB340) : Color(hex: 0x9AD8FF)))
                .monospacedDigit()

            if todo.canCancelReminder {
                Button(action: onCancelReminder) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消提醒")
                .help("取消本次提醒")
            }
        }
        .padding(.horizontal, 7)
        .frame(height: WindowManager.panelTodoRowHeight)
        .background(shape.fill(fillColor))
        .overlay(
            ShimmerSweepView(
                isActive: shimmerActive && !todo.completed,
                isUrgent: isUrgent,
                staggerDelay: staggerDelay
            )
            .clipShape(shape)
            .allowsHitTesting(false)
        )
        .overlay(shape.stroke(strokeColor, lineWidth: 0.65).allowsHitTesting(false))
    }

    private static let hhmmFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private var timeText: String {
        Self.hhmmFormatter.string(from: todo.dueDate)
    }

    private var isOverdue: Bool {
        !todo.completed && todo.dueDate <= Date()
    }

    /// 距到期不足 30 分钟或已过期时切换暖金扫光，进一步增强提醒感
    private var isUrgent: Bool {
        !todo.completed && todo.dueDate.timeIntervalSinceNow <= 30 * 60
    }
}

/// 纯 GPU CoreAnimation 流光扫过层（0 SwiftUI 重绘、0 定时器、隐藏/收起时自动移除动画）
private struct ShimmerSweepView: NSViewRepresentable {
    let isActive: Bool
    let isUrgent: Bool
    let staggerDelay: TimeInterval

    func makeNSView(context: Context) -> ShimmerSweepNSView {
        let view = ShimmerSweepNSView()
        view.configure(isActive: isActive, isUrgent: isUrgent, staggerDelay: staggerDelay)
        return view
    }

    func updateNSView(_ nsView: ShimmerSweepNSView, context: Context) {
        nsView.configure(isActive: isActive, isUrgent: isUrgent, staggerDelay: staggerDelay)
    }
}

private final class ShimmerSweepNSView: NSView {
    private let beamLayer = CAGradientLayer()
    private var isActive = false
    private var isUrgent = false
    private var staggerDelay: TimeInterval = 0
    private var lastAnimatedWidth: CGFloat = 0
    private var lastAnimatedUrgent: Bool?
    private var occlusionObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        beamLayer.startPoint = CGPoint(x: 0.0, y: 0.15)
        beamLayer.endPoint = CGPoint(x: 1.0, y: 0.85)
        beamLayer.locations = [0.0, 0.28, 0.50, 0.72, 1.0]
        beamLayer.isHidden = true
        layer?.addSublayer(beamLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func configure(isActive: Bool, isUrgent: Bool, staggerDelay: TimeInterval) {
        let changed = self.isActive != isActive || self.isUrgent != isUrgent || abs(self.staggerDelay - staggerDelay) > 0.01
        self.isActive = isActive
        self.isUrgent = isUrgent
        self.staggerDelay = staggerDelay
        if changed {
            updateBeamColors()
            syncAnimation(forceRestart: true)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let win = window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.syncAnimation(forceRestart: false)
            }
        }
        syncAnimation(forceRestart: true)
    }

    override func layout() {
        super.layout()
        syncAnimation(forceRestart: false)
    }

    private func updateBeamColors() {
        let tint: NSColor = isUrgent
            ? NSColor(srgbRed: 1.0, green: 0.75, blue: 0.32, alpha: 1.0)
            : NSColor(srgbRed: 0.45, green: 0.85, blue: 1.0, alpha: 1.0)
        let peak: NSColor = isUrgent
            ? NSColor(srgbRed: 1.0, green: 0.96, blue: 0.84, alpha: 0.42)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.34)
        beamLayer.colors = [
            NSColor.clear.cgColor,
            tint.withAlphaComponent(isUrgent ? 0.14 : 0.10).cgColor,
            peak.cgColor,
            tint.withAlphaComponent(isUrgent ? 0.16 : 0.12).cgColor,
            NSColor.clear.cgColor
        ]
    }

    private func syncAnimation(forceRestart: Bool) {
        let windowVisible = window?.occlusionState.contains(.visible) ?? false
        let shouldRun = isActive
            && windowVisible
            && bounds.width > 10
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        guard shouldRun else {
            beamLayer.removeAllAnimations()
            beamLayer.isHidden = true
            lastAnimatedWidth = 0
            lastAnimatedUrgent = nil
            return
        }

        let widthChanged = abs(bounds.width - lastAnimatedWidth) > 0.5
        let urgentChanged = lastAnimatedUrgent != isUrgent
        if !forceRestart && !widthChanged && !urgentChanged && beamLayer.animation(forKey: "shimmerSweep") != nil {
            return
        }

        let beamW = max(76, bounds.width * 0.46)
        let beamH = max(24, bounds.height * 1.4)
        let startX = -beamW * 0.65
        let endX = bounds.width + beamW * 0.65

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        beamLayer.isHidden = false
        beamLayer.frame = CGRect(
            x: startX - beamW / 2,
            y: (bounds.height - beamH) / 2,
            width: beamW,
            height: beamH
        )
        CATransaction.commit()

        let anim = CAKeyframeAnimation(keyPath: "position.x")
        anim.values = [startX, endX, endX]
        anim.keyTimes = [0.0, NSNumber(value: isUrgent ? 0.36 : 0.30), 1.0]
        anim.duration = isUrgent ? 2.8 : 4.0
        anim.timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .linear)
        ]
        anim.beginTime = CACurrentMediaTime() + staggerDelay
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false

        beamLayer.removeAnimation(forKey: "shimmerSweep")
        beamLayer.add(anim, forKey: "shimmerSweep")
        lastAnimatedWidth = bounds.width
        lastAnimatedUrgent = isUrgent
    }
}

// MARK: - 吸附态：贴屏边的深色玻璃胶囊（窗口本身仍是 280×内容高，只露 10pt）

struct DockedFloatContent: View {
    @ObservedObject var model: AppModel
    var edge: DockEdge = .right

    private var isTop: Bool { edge == .top }

    private var shape: UnevenRoundedRectangle {
        // 贴屏幕那一侧不圆角，朝屏内一侧 5pt 圆角
        switch edge {
        case .right:
            return UnevenRoundedRectangle(
                cornerRadii: .init(topLeading: 8, bottomLeading: 8, bottomTrailing: 0, topTrailing: 0),
                style: .continuous
            )
        case .left:
            return UnevenRoundedRectangle(
                cornerRadii: .init(topLeading: 0, bottomLeading: 0, bottomTrailing: 8, topTrailing: 8),
                style: .continuous
            )
        case .top:
            return UnevenRoundedRectangle(
                cornerRadii: .init(topLeading: 0, bottomLeading: 8, bottomTrailing: 8, topTrailing: 0),
                style: .continuous
            )
        }
    }

    private var alignment: Alignment {
        switch edge {
        case .right: return .leading
        case .left:  return .trailing
        case .top:   return .bottom
        }
    }

    var body: some View {
        Group {
            if let store = model.quotaStore {
                DockedCapsuleBody(store: store, shape: shape, isTop: isTop)
            } else {
                let len = WindowManager.dockLength(for: 3)
                ZStack {
                    shape
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(hex: 0x2A2340).opacity(0.92),
                                    Color(hex: 0x171226).opacity(0.92)
                                ],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                    DockStatusDots.placeholder(horizontal: isTop)
                }
                .frame(
                    width: isTop ? len : WindowManager.dockVisible,
                    height: isTop ? WindowManager.dockVisible : len
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.windowManager?.expand()
        }
    }
}

/// 观察 QuotaStore，确保启用源数变化时胶囊长度与状态点数实时同步
private struct DockedCapsuleBody: View {
    @ObservedObject var store: QuotaStore
    let shape: UnevenRoundedRectangle
    let isTop: Bool

    var body: some View {
        let len = WindowManager.dockLength(for: max(1, store.activeSources.count))
        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            Color(hex: 0x2A2340).opacity(0.92),
                            Color(hex: 0x171226).opacity(0.92)
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 0.5))

            DockStatusDots(store: store, horizontal: isTop)
        }
        .frame(
            width: isTop ? len : WindowManager.dockVisible,
            height: isTop ? WindowManager.dockVisible : len
        )
    }
}

/// 收起条里的状态点（独立观察 QuotaStore，按启用源数量动态绘制）
struct DockStatusDots: View {
    @ObservedObject var store: QuotaStore
    var horizontal: Bool = false

    private var sources: [UsageSource] { store.activeSources }
    private var spacing: CGFloat { WindowManager.dockDotGap(for: sources.count) }

    var body: some View {
        Group {
            if horizontal {
                HStack(spacing: spacing) { dots }
            } else {
                VStack(spacing: spacing) { dots }
            }
        }
    }

    private var dots: some View {
        ForEach(Array(sources.enumerated()), id: \.element) { _, source in
            Circle()
                .fill(color(source))
                .frame(width: 5.5, height: 5.5)
        }
    }

    private func color(_ source: UsageSource) -> Color {
        store.windowResult(for: source)?.status.softColor ?? SoftPalette.unknown
    }

    static func placeholder(horizontal: Bool = false) -> some View {
        Group {
            if horizontal {
                HStack(spacing: 12) { placeholderDots }
            } else {
                VStack(spacing: 12) { placeholderDots }
            }
        }
    }

    private static var placeholderDots: some View {
        ForEach(0..<3, id: \.self) { _ in
            Circle()
                .fill(SoftPalette.unknown)
                .frame(width: 5.5, height: 5.5)
        }
    }
}

// MARK: - 圆球态（orb 60×60：全源最紧窗口百分比环 + 支持自由拖拽、单击液态展开、拖到屏边吸附）

struct OrbFloatContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if let store = model.quotaStore {
                OrbQuotaBody(store: store, windowManager: model.windowManager)
            } else {
                orbPlaceholder
            }
        }
        .frame(width: WindowManager.orbSize, height: WindowManager.orbSize)
        .contextMenu {
            Button("展开面板") {
                model.windowManager?.expandFromOrb()
            }
            Button("贴边吸附") {
                model.windowManager?.dockToNearestEdge()
            }
            Divider()
            Button("打开设置…") {
                model.windowManager?.showSettingsWindow()
            }
        }
    }

    private var orbPlaceholder: some View {
        ZStack {
            PanelGlassBackground()
                .clipShape(Circle())
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.24), Color.white.opacity(0.06)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            Text("一见")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.9))
        }
    }
}

private struct OrbQuotaBody: View {
    @ObservedObject var store: QuotaStore
    weak var windowManager: WindowManager?

    /// 从所有已启用额度源里挑剩余百分比最低（最吃紧）的窗口
    private var tightestWindow: (source: UsageSource, window: UsageWindow)? {
        var best: (source: UsageSource, window: UsageWindow)?
        for source in store.activeSources {
            guard let result = store.windowResult(for: source) else { continue }
            for w in result.windows {
                if let current = best {
                    if w.remainingPercent < current.window.remainingPercent {
                        best = (source, w)
                    }
                } else {
                    best = (source, w)
                }
            }
        }
        return best
    }

    private var tooltipText: String {
        if let best = tightestWindow {
            return "\(best.source.displayName) \(best.window.windowLabel) 剩 \(Int(best.window.remainingPercent.rounded()))% · 单击展开 / 拖拽贴边吸附"
        }
        return "一见悬浮球 · 单击展开 / 拖拽贴边吸附"
    }

    var body: some View {
        ZStack {
            PanelGlassBackground()
                .clipShape(Circle())

            if let best = tightestWindow {
                // 内环：展示最吃紧额度源的剩余百分比
                MiniRingView(
                    remainingPercent: best.window.remainingPercent,
                    status: best.window.status,
                    size: 46
                )
                .shadow(color: best.window.status.softColor.opacity(0.32), radius: 5)

                VStack(spacing: -1) {
                    HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                        Text("\(Int(best.window.remainingPercent.rounded()))")
                            .font(.system(size: 14.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .monospacedDigit()
                        Text("%")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                    Text(shortTag(best.source))
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .lineLimit(1)
                }
            } else {
                // 无百分比窗口（如仅开启余额类）时展示聚合状态光环 + 品牌字样
                Circle()
                    .stroke(store.aggregateStatus.softColor.opacity(0.55), lineWidth: 3)
                    .frame(width: 44, height: 44)
                Text("一见")
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.92))
            }

            // 外缘高光玻璃圈
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.26), Color.white.opacity(0.06)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        }
        .contentShape(Circle())
        .help(tooltipText)
    }

    private func shortTag(_ source: UsageSource) -> String {
        switch source {
        case .cursor:      return "Cursor"
        case .grokbot:     return "Grok"
        case .codex:       return "Codex"
        case .antigravity: return "AGY"
        case .muse:        return "Muse"
        case .deepseek:     return "DS"
        case .companyModel: return "Bank"
        case .claude:       return "Claude"
        case .openbot:     return "OB"
        }
    }
}

// MARK: - 自定义深色玻璃设置子窗口根视图（左侧自定义导航 + 右侧详情）

struct SettingsRootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var windowManager: WindowManager

    enum SidebarItem: String, CaseIterable, Identifiable {
        case quota = "AI 用量"
        case general = "通用"
        case todo = "待办"
        case scheduler = "任务"
        case about = "关于"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .quota:     return "chart.pie.fill"
            case .general:   return "slider.horizontal.3"
            case .todo:      return "checklist"
            case .scheduler: return "clock.fill"
            case .about:     return "sparkles"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // 自定义深色玻璃侧栏
            VStack(alignment: .leading, spacing: 6) {
                // 顶部留出 macOS 红黄绿交通灯区域，下方展示品牌标题
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("一见")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.white, Color(hex: 0x9FE9FF), Color(hex: 0xC7B2FF)],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                    Text("设置")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 38)
                .padding(.bottom, 12)

                ForEach(SidebarItem.allCases) { item in
                    sidebarRow(item)
                }

                Spacer()

                // 底部退出快捷按钮
                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .semibold))
                        Text("退出一见")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                    }
                    .foregroundStyle(SoftPalette.overdraft.opacity(0.9))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(SoftPalette.overdraft.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 14)
            }
            .padding(.horizontal, 12)
            .frame(width: 176)
            .frame(maxHeight: .infinity)
            .background(Color.black.opacity(0.20))

            // 垂直细分割线
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 0.75)

            // 右侧详情内容区
            Group {
                switch windowManager.selectedSettingsTab {
                case .general:
                    GeneralSettingsView(model: model, windowManager: windowManager)
                case .quota:
                    if let quota = model.quotaStore {
                        QuotaSettingsView(store: quota)
                    } else {
                        Text("额度模块未加载")
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                case .todo:
                    TodoSettingsView(store: model.todoStore)
                case .scheduler:
                    if let scheduler = model.schedulerStore {
                        SchedulerSettingsView(store: scheduler)
                    } else {
                        Text("任务模块未加载")
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                case .about:
                    AboutSettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PanelGlassBackground().ignoresSafeArea())
        .ignoresSafeArea(.all, edges: .top)
        .preferredColorScheme(.dark)
        .frame(minWidth: 640, minHeight: 460)
    }

    private func sidebarRow(_ item: SidebarItem) -> some View {
        let isSelected = windowManager.selectedSettingsTab == item
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                windowManager.selectedSettingsTab = item
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 16)
                Text(item.rawValue)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                Spacer()
            }
            .foregroundStyle(isSelected ? Color.white : SoftPalette.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Group {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: 0x7A5FFF).opacity(0.42), Color(hex: 0x4DD0FF).opacity(0.22)],
                                    startPoint: .leading, endPoint: .trailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                            )
                    } else {
                        Color.clear
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 通用设置

struct GeneralSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var windowManager: WindowManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("通用")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(SoftPalette.textPrimary)

                SoftGlassContainer(outerRadius: 14, padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("登录时自动启动")
                                .font(.system(size: 13))
                                .foregroundStyle(SoftPalette.textPrimary)
                            Spacer()
                            Toggle("登录时自动启动", isOn: Binding(
                                get: { model.config.launchAtLogin },
                                set: { model.setLaunchAtLogin($0) }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        if model.launchAtLoginNeedsApproval {
                            Button("前往系统设置允许自启") {
                                model.openLoginItemsSettings()
                            }
                            .buttonStyle(GhostPillButtonStyle())
                        }

                        if let error = model.launchAtLoginError {
                            Text(error)
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.overdraft)
                        }
                    }
                }

                // 悬浮窗卡片
                SoftGlassContainer(outerRadius: 14, padding: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("悬浮窗")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SoftPalette.textSecondary)

                        HStack {
                            Text("显示悬浮窗")
                                .font(.system(size: 13))
                                .foregroundStyle(SoftPalette.textPrimary)
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { windowManager.floatVisible },
                                set: { visible in
                                    windowManager.floatVisible = visible
                                    if visible {
                                        windowManager.showFloatPanel()
                                    } else {
                                        windowManager.floatPanel?.orderOut(nil)
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        SoftDivider()

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("当前形态")
                                    .font(.system(size: 13))
                                    .foregroundStyle(SoftPalette.textPrimary)
                                Spacer()
                                HStack(spacing: 4) {
                                    modePill(.docked, title: "吸附", icon: "sidebar.right")
                                    modePill(.expanded, title: "展开", icon: "rectangle.portrait.fill")
                                    modePill(.orb, title: "圆球", icon: "circle.circle.fill")
                                }
                                .padding(3)
                                .background(Color.white.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.white.opacity(0.10), lineWidth: 0.75)
                                )
                            }

                            Text(modeHintText)
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.textTertiary)
                        }

                        SoftDivider()

                        HStack(spacing: 12) {
                            Text("透明度")
                                .font(.system(size: 13))
                                .foregroundStyle(SoftPalette.textPrimary)
                            Slider(value: Binding(
                                get: { windowManager.floatOpacity },
                                set: { v in
                                    windowManager.floatOpacity = v
                                    model.config.floatOpacity = v
                                    windowManager.floatPanel?.alphaValue = CGFloat(v / 100.0)
                                }
                            ), in: 60...100)
                            Text("\(Int(windowManager.floatOpacity))%")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SoftPalette.textSecondary)
                                .monospacedDigit()
                                .frame(width: 38, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 22)
        }
        .onAppear { model.refreshLaunchAtLoginStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLaunchAtLoginStatus()
        }
    }

    private func modePill(_ state: FloatWindowState, title: String, icon: String) -> some View {
        let selected = windowManager.floatState == state
        return Button {
            if !windowManager.floatVisible {
                windowManager.floatVisible = true
                windowManager.showFloatPanel()
            }
            windowManager.floatState = state
            windowManager.applyFloatState()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? Color.white : SoftPalette.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                Group {
                    if selected {
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: 0x7A5FFF).opacity(0.68), Color(hex: 0x4DD0FF).opacity(0.42)],
                                    startPoint: .leading, endPoint: .trailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .stroke(Color.white.opacity(0.24), lineWidth: 0.75)
                            )
                    } else {
                        Color.clear
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var modeHintText: String {
        switch windowManager.floatState {
        case .docked:
            return "吸附胶囊贴在屏幕边缘，鼠标移入液态展开，移开自动收回。"
        case .expanded:
            return "展开卡片常驻桌面，拖动靠近屏幕边缘松手即可吸附收起。"
        case .orb:
            return "60pt 悬浮球展示当前最吃紧的 AI 剩余额度：可自由拖拽、单击液态展开、拖到屏边自动吸附、右键快捷切换。"
        }
    }
}

// MARK: - 关于

struct AboutSettingsView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("关于")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(SoftPalette.textPrimary)

                SoftGlassContainer(outerRadius: 14, padding: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("一见")
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [Color.white, Color(hex: 0x9FE9FF), Color(hex: 0xC7B2FF)],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                )
                            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                            Text("v\(version) (\(build))")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                        Text("macOS 轻量桌面小工具 · AI 额度与余额 · 待办 · 定时提醒")
                            .font(.system(size: 12.5))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                }

                SoftGlassContainer(outerRadius: 14, padding: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("数据目录")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(SoftPalette.textSecondary)
                            Spacer()
                            Button {
                                NSWorkspace.shared.open(DataPaths.root)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "folder")
                                        .font(.system(size: 10.5))
                                    Text("在访达中打开")
                                        .font(.system(size: 11, weight: .medium))
                                }
                            }
                            .buttonStyle(GhostPillButtonStyle())
                        }
                        Text(DataPaths.root.path)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SoftPalette.textPrimary)
                            .textSelection(.enabled)
                    }
                }

                SoftGlassContainer(outerRadius: 14, padding: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("隐私与刷新策略")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SoftPalette.textSecondary)
                        Text("• 额度与余额由各官方接口直读（Cursor / Grok Bot / Codex / Antigravity / Muse / DeepSeek / DeepBank），不推算、不编造百分比。\n• 后台零轮询：仅展开面板时带 5 分钟防抖刷新，或点击手动刷新。\n• 凭证严格只读或存入 macOS 系统钥匙串，不落盘明文、不进日志。")
                            .font(.system(size: 12))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .lineSpacing(4)
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 22)
        }
    }
}
