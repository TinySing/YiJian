// AppDelegate.swift — 菜单栏常驻 + 系统菜单 + 通知授权 + 红点
//
// v2.0：菜单栏点开就是系统默认菜单（刷新额度 / 新建待办 / 设置 / 退出），
// 自定义 NSPopover 已移除，不再维护一套和面板重复的摘要界面。
//
// - NSStatusItem：常驻菜单栏图标（300° 开口环 template image）+ 系统菜单。
// - 悬浮窗与菜单栏互不影响（WindowManager 管理，状态机不含菜单）。
//
// 通知：
// - applicationDidFinishLaunching 时请求 UNUserNotificationCenter 授权。
// - AppDelegate 为 notification delegate。
//
// 红点：
// - 有到期未完成待办时，statusItem.button 右上角显示红色小圆点。

import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // MARK: - 窗口/面板

    private var statusItem: NSStatusItem!
    private var badgeDot: NSView?
    private var addTodoWindow: NSWindow?
    var windowManager: WindowManager!

    // MARK: - 数据

    let model: AppModel
    let quotaStore: QuotaStore
    let schedulerStore: SchedulerStore

    // MARK: - Combine

    private var cancellables = Set<AnyCancellable>()
    private var nextDueTimer: Timer?

    // MARK: - 初始化

    override init() {
        // 注册模块（编译期）
        let todoStore = TodoStore()
        let todoModule = TodoModule(store: todoStore)
        let quotaStore = QuotaStore()
        let quotaModule = QuotaModule(store: quotaStore)
        let schedulerStore = SchedulerStore()
        let schedulerModule = SchedulerModule(store: schedulerStore)
        let modules: [MacToolModule] = [
            todoModule,
            quotaModule,
            schedulerModule
            // 新增模块在此加一行
        ]
        self.model = AppModel(modules: modules, todoStore: todoStore)
        self.quotaStore = quotaStore
        self.schedulerStore = schedulerStore
        self.model.attachQuotaStore(quotaStore)
        self.model.attachSchedulerStore(schedulerStore)
        super.init()
    }

    // MARK: - App 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusItem()

        // 启动右上角最高层级强提醒引擎（单一精准 Timer，空闲 0 唤醒，无需系统通知权限）
        ReminderManager.shared.attach(todoStore: model.todoStore)

        // 额度模块：首次拉取 provider 窗口用量（v0.8）
        Task { await quotaStore.refreshQuota() }

        // 窗口管理器（四态悬浮窗 + 设置窗口）
        windowManager = WindowManager(model: model)
        model.attachWindowManager(windowManager)
        windowManager.showFloatPanel()

        // 定时任务：启动调度（App 运行时 Timer；launchd 兜底已移除）
        schedulerStore.reschedule()
        schedulerStore.runLaunchSchedules()

        // ⌘, 快捷键打开设置
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "," {
                self?.windowManager.showSettingsWindow()
                return nil
            }
            return event
        }

        // 订阅待办变化 → 更新红点 + 按需启停到期定时器（无待办时零唤醒）
        model.todoStore.$todos
            .receive(on: DispatchQueue.main)
            .sink { [weak self] todos in
                self?.refreshOverdueBadge(todos: todos)
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.model.todoStore.notifyDayChanged()
                self.windowManager.syncPanelHeight()
                self.schedulerStore.fireDueSchedules()
                self.refreshOverdueBadge(todos: self.model.todoStore.todos)
                ReminderManager.shared.rescheduleTodoTimer()
                if self.windowManager.floatVisible && self.windowManager.floatState == .expanded {
                    Task { await self.model.quotaStore?.refreshIfStale() }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.model.todoStore.notifyDayChanged()
                self.windowManager.syncPanelHeight()
                self.refreshOverdueBadge(todos: self.model.todoStore.todos)
                ReminderManager.shared.rescheduleTodoTimer()
                self.schedulerStore.reschedule(recalculate: false)
                if self.windowManager.floatVisible && self.windowManager.floatState == .expanded {
                    Task { await self.model.quotaStore?.refreshIfStale() }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.model.todoStore.notifyDayChanged()
                self.windowManager.syncPanelHeight()
                self.schedulerStore.reschedule(recalculate: true)
                self.refreshOverdueBadge(todos: self.model.todoStore.todos)
                ReminderManager.shared.rescheduleTodoTimer()
            }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.saveConfig()
    }

    // MARK: - 主菜单（让纯 AppKit LSUIElement 应用内的输入框正常支持 ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z / ⌘W）

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 应用菜单
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出 一见", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // 编辑菜单（macOS TextField/SecureField 的 ⌘V 粘贴依赖此菜单路由到 First Responder）
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // 窗口菜单（支持 ⌘W 关闭设置窗/新建待办窗）
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - 菜单栏图标

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // 菜单栏图标与 App 图标同源：开口额度环 + 中心点（模板图，随菜单栏明暗自动反色）
            button.image = Self.statusBarIcon()
            button.image?.isTemplate = true
            button.toolTip = "一见"
        }
        statusItem.menu = makeStatusMenu()
    }

    // MARK: - 系统菜单

    /// v2.0：菜单栏点开就是系统默认菜单，只留真正常用的入口。
    /// 用 NSMenu 而不是自定义 Popover：不用维护第二套界面，也不会挡住面板。
    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()

        let refresh = NSMenuItem(title: "刷新额度", action: #selector(menuRefreshQuota(_:)), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)

        let addTodo = NSMenuItem(title: "新建待办…", action: #selector(menuAddTodo(_:)), keyEquivalent: "n")
        addTodo.target = self
        menu.addItem(addTodo)

        let settings = NSMenuItem(title: "设置…", action: #selector(menuOpenSettings(_:)), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 一见", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    @objc private func menuRefreshQuota(_ sender: Any?) {
        Task { await quotaStore.refreshQuota(forceRefresh: true) }
    }

    @objc private func menuAddTodo(_ sender: Any?) {
        showAddTodoWindow()
    }

    @objc private func menuOpenSettings(_ sender: Any?) {
        windowManager?.showSettingsWindow()
    }

    /// 菜单栏入口统一走 statusItem.menu，这里不再保留从面板唤起的入口

    /// 菜单栏模板图标（N1 极简环点）：与 B1 App 图标同源，底部对称开口弧 + 实心中心点，18×18
    static func statusBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        return NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: 6.3, startAngle: 215, endAngle: -35, clockwise: true)
            path.lineWidth = 2.0
            path.lineCapStyle = .round
            path.stroke()

            NSColor.black.setFill()
            let r: CGFloat = 2.15
            NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)).fill()
            return true
        }
    }

    // MARK: - 红点（到期未完成待办）

    /// 有到期未完成待办时显示红色小圆点；无则移除。
    private func updateBadge(todos: [Todo], now: Date) {
        let hasOverdue = todos.contains { !$0.completed && $0.dueDate <= now }
        if hasOverdue {
            if badgeDot == nil, let button = statusItem.button {
                let dot = NSView(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
                dot.wantsLayer = true
                dot.layer?.backgroundColor = NSColor.systemRed.cgColor
                dot.layer?.cornerRadius = 4
                dot.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(dot)
                NSLayoutConstraint.activate([
                    dot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
                    dot.topAnchor.constraint(equalTo: button.topAnchor, constant: 2),
                    dot.widthAnchor.constraint(equalToConstant: 8),
                    dot.heightAnchor.constraint(equalToConstant: 8)
                ])
                badgeDot = dot
            }
        } else {
            badgeDot?.removeFromSuperview()
            badgeDot = nil
        }
    }

    // MARK: - 到期时间驱动（按需启停：无未完成未来待办时完全停掉 Timer，零唤醒）

    private func refreshOverdueBadge(todos: [Todo]) {
        nextDueTimer?.invalidate()
        nextDueTimer = nil

        let now = Date()
        updateBadge(todos: todos, now: now)
        let nextDue = todos.lazy.filter { !$0.completed && $0.dueDate > now }.map(\.dueDate).min()
        guard let nextDue else { return }

        let timer = Timer(fire: nextDue, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshOverdueBadge(todos: self.model.todoStore.todos)
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        nextDueTimer = timer
    }

    // MARK: - 新建待办窗口（自定义深色玻璃子窗口）

    func showAddTodoWindow() {
        if let existing = addTodoWindow, existing.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }

        let size = NSSize(width: 472, height: 492)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "新建待办"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.autoresizingMask = [.width, .height]

        let view = AddTodoView(
            store: model.todoStore,
            onDone: { [weak self] in
                self?.addTodoWindow?.close()
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: blur.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
        ])

        window.contentView = blur
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        addTodoWindow = window
    }
}
