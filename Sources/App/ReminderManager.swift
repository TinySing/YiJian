// ReminderManager.swift — 最高层级右上角深色玻璃提醒弹窗引擎（待办提醒 + 定时提醒共用）
//
// 性能：单一精准单次 Timer 指向所有待办中最早的 nextReminderAt，空闲 0 唤醒。
// 体验：.screenSaver 最高层级置顶（全屏/跨桌面可见），不抢焦点，支持「稍后提醒 / 不再提醒 / 已完成」。

import AppKit
import Combine
import SwiftUI

// MARK: - 提醒条目视图模型

struct ReminderItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case todo(UUID)
        case schedule(UUID)
    }

    let id: String               // "todo:<uuid>" 或 "schedule:<uuid>"
    let kind: Kind
    let title: String
    let note: String?
    let dueDate: Date
    let recurrenceLabel: String?
    let defaultSnoozeMinutes: Int
    let repeatIntervalMinutes: Int
    var isPreview: Bool = false
    var pulseCount: Int = 0
}

// MARK: - 提醒管理器

@MainActor
final class ReminderManager: ObservableObject {

    static let shared = ReminderManager()

    private weak var todoStore: TodoStore?
    private var cancellables = Set<AnyCancellable>()
    private var nextTodoTimer: Timer?

    /// 当前正在屏幕右上角显示的弹窗（按出现顺序从上往下堆叠）
    private var activePanels: [(id: String, item: ReminderItem, panel: NSPanel, hosting: NSHostingView<ReminderPopupCardView>)] = []
    /// 定时提醒的「稍后提醒」单次 Timer
    private var scheduleSnoozeTimers: [String: Timer] = [:]

    private static let cardWidth: CGFloat = 340
    private static let rightMargin: CGFloat = 16
    private static let topMargin: CGFloat = 14
    private static let stackGap: CGFloat = 12

    private init() {}

    // MARK: - 绑定 TodoStore

    func attach(todoStore: TodoStore) {
        self.todoStore = todoStore
        cancellables.removeAll()

        todoStore.$todos
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rescheduleTodoTimer()
            }
            .store(in: &cancellables)

        rescheduleTodoTimer()
    }

    // MARK: - 单一精准 Timer 调度（0 轮询）

    func rescheduleTodoTimer() {
        nextTodoTimer?.invalidate()
        nextTodoTimer = nil

        guard let todoStore else { return }
        let todos = todoStore.todos
        for entry in activePanels {
            guard !entry.item.isPreview, case .todo(let id) = entry.item.kind else { continue }
            if !todos.contains(where: { $0.id == id && $0.dueDate == entry.item.dueDate && $0.canCancelReminder }) {
                closePopup(id: entry.id)
            }
        }
        let now = Date()

        // 找出所有未完成且未点「不再提醒」的待办里最早的 nextReminderAt
        let candidates = todos.compactMap { todo -> (Todo, Date)? in
            guard todo.canCancelReminder, let fireAt = todo.nextReminderAt else {
                return nil
            }
            return (todo, fireAt)
        }

        // 若有已经到点的，立刻弹出
        let dueNow = candidates.filter { $0.1 <= now.addingTimeInterval(0.5) }
        if !dueNow.isEmpty {
            for (todo, _) in dueNow {
                fireTodoReminder(todo)
            }
            // markReminderFired 会触发 $todos 变更从而自动重新安排下一次 Timer
            return
        }

        guard let earliest = candidates.map(\.1).min() else { return }
        let delay = max(0.5, earliest.timeIntervalSince(now))

        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rescheduleTodoTimer()
            }
        }
        timer.tolerance = min(1.0, delay * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        nextTodoTimer = timer
    }

    private func fireTodoReminder(_ todo: Todo) {
        // 先推进/更新状态，避免重复触发循环
        todoStore?.markReminderFired(todo.id)

        let item = ReminderItem(
            id: "todo:\(todo.id.uuidString)",
            kind: .todo(todo.id),
            title: todo.title,
            note: todo.note,
            dueDate: todo.dueDate,
            recurrenceLabel: todo.recurrence.isRecurring ? todo.recurrence.shortLabel : nil,
            defaultSnoozeMinutes: todo.repeatIntervalMinutes > 0 ? todo.repeatIntervalMinutes : 5,
            repeatIntervalMinutes: todo.repeatIntervalMinutes
        )
        presentPopup(item)
    }

    // MARK: - 对外接口：测试待办弹窗 & 定时任务弹窗

    /// 供用户测试预览右上角置顶提醒弹窗（纯预览，点任意按钮都只关窗，绝不修改真实待办日期/状态）
    func previewTodoReminder(_ todo: Todo) {
        let item = ReminderItem(
            id: "preview:\(todo.id.uuidString)",
            kind: .todo(todo.id),
            title: todo.title,
            note: todo.note,
            dueDate: todo.dueDate,
            recurrenceLabel: todo.recurrence.isRecurring ? todo.recurrence.shortLabel : nil,
            defaultSnoozeMinutes: todo.repeatIntervalMinutes > 0 ? todo.repeatIntervalMinutes : 5,
            repeatIntervalMinutes: todo.repeatIntervalMinutes,
            isPreview: true
        )
        presentPopup(item)
    }

    /// 供 SchedulerStore 触发「弹窗提醒」动作时调用
    func presentScheduleReminder(scheduleId: UUID, title: String, body: String) {
        let key = "schedule:\(scheduleId.uuidString)"
        scheduleSnoozeTimers[key]?.invalidate()
        scheduleSnoozeTimers.removeValue(forKey: key)

        let item = ReminderItem(
            id: key,
            kind: .schedule(scheduleId),
            title: title,
            note: body.isEmpty ? nil : body,
            dueDate: Date(),
            recurrenceLabel: "定时提醒",
            defaultSnoozeMinutes: 5,
            repeatIntervalMinutes: 0
        )
        presentPopup(item)
    }

    // MARK: - 弹窗展示与堆叠布局

    private func presentPopup(_ item: ReminderItem) {
        NSSound(named: "Glass")?.play()

        // 若同一条提醒已经在屏幕上：更新内容并轻晃提醒，不叠重复卡片
        if let idx = activePanels.firstIndex(where: { $0.id == item.id }) {
            var updated = item
            updated.pulseCount = activePanels[idx].item.pulseCount + 1
            activePanels[idx].item = updated
            activePanels[idx].hosting.rootView = makeCardView(for: updated)
            activePanels[idx].panel.orderFrontRegardless()
            nudgePanel(activePanels[idx].panel)
            return
        }

        let cardView = makeCardView(for: item)
        let hosting = NSHostingView(rootView: cardView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let fittedHeight = max(168, hosting.fittingSize.height)
        let size = NSSize(width: Self.cardWidth, height: fittedHeight)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 最高层级置顶：覆盖全屏应用、Dock、其他窗口
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        blur.autoresizingMask = [.width, .height]

        blur.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: blur.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
        ])
        panel.contentView = blur

        activePanels.append((id: item.id, item: item, panel: panel, hosting: hosting))

        // 定位到屏幕右上角，带平滑右滑入场动画
        let targetFrame = targetFrameForIndex(activePanels.count - 1, height: size.height)
        let startFrame = NSRect(
            x: targetFrame.origin.x + 28,
            y: targetFrame.origin.y,
            width: targetFrame.width,
            height: targetFrame.height
        )
        panel.alphaValue = 0
        panel.setFrame(startFrame, display: true)
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    private func makeCardView(for item: ReminderItem) -> ReminderPopupCardView {
        ReminderPopupCardView(
            item: item,
            onSnooze: { [weak self] minutes in
                self?.handleSnooze(item: item, minutes: minutes)
            },
            onDismissForever: { [weak self] in
                self?.handleDismissForever(item: item)
            },
            onComplete: { [weak self] in
                self?.handleComplete(item: item)
            }
        )
    }

    // MARK: - 弹窗按钮动作

    private func handleSnooze(item: ReminderItem, minutes: Int) {
        closePopup(id: item.id)
        guard !item.isPreview else { return }
        switch item.kind {
        case .todo(let uuid):
            todoStore?.snoozeReminder(uuid, dueDate: item.dueDate, minutes: minutes)
        case .schedule(let uuid):
            let key = item.id
            scheduleSnoozeTimers[key]?.invalidate()
            let timer = Timer(timeInterval: TimeInterval(max(1, minutes) * 60), repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.presentScheduleReminder(scheduleId: uuid, title: item.title, body: item.note ?? "")
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            scheduleSnoozeTimers[key] = timer
        }
    }

    private func handleDismissForever(item: ReminderItem) {
        closePopup(id: item.id)
        guard !item.isPreview else { return }
        switch item.kind {
        case .todo(let uuid):
            todoStore?.dismissReminder(uuid, dueDate: item.dueDate)
        case .schedule:
            scheduleSnoozeTimers[item.id]?.invalidate()
            scheduleSnoozeTimers.removeValue(forKey: item.id)
        }
    }

    private func handleComplete(item: ReminderItem) {
        closePopup(id: item.id)
        guard !item.isPreview else { return }
        if case .todo(let uuid) = item.kind {
            todoStore?.completeFromReminder(uuid, dueDate: item.dueDate)
        }
    }

    private func closePopup(id: String) {
        guard let idx = activePanels.firstIndex(where: { $0.id == id }) else { return }
        let entry = activePanels.remove(at: idx)
        let panel = entry.panel
        panel.ignoresMouseEvents = true

        let exitFrame = NSRect(
            x: panel.frame.origin.x + 24,
            y: panel.frame.origin.y,
            width: panel.frame.width,
            height: panel.frame.height
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(exitFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
            }
        })

        relayoutActivePanels()
    }

    private func relayoutActivePanels() {
        for idx in activePanels.indices {
            let panel = activePanels[idx].panel
            let target = targetFrameForIndex(idx, height: panel.frame.height)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(target, display: true)
            }
        }
    }

    private func targetFrameForIndex(_ idx: Int, height: CGFloat) -> NSRect {
        let vis = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var y = vis.maxY - Self.topMargin - height
        for i in 0..<idx {
            y -= (activePanels[i].panel.frame.height + Self.stackGap)
        }
        let x = vis.maxX - Self.cardWidth - Self.rightMargin
        return NSRect(x: x, y: max(vis.minY + 12, y), width: Self.cardWidth, height: height)
    }

    /// 重复间隔再次触发时，轻晃已显示卡片引起注意
    private func nudgePanel(_ panel: NSPanel) {
        let origin = panel.frame.origin
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            panel.animator().setFrameOrigin(NSPoint(x: origin.x - 10, y: origin.y))
        }, completionHandler: {
            Task { @MainActor in
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    panel.animator().setFrameOrigin(origin)
                }
            }
        })
    }
}

// MARK: - 右上角深色玻璃提醒卡片视图

struct ReminderPopupCardView: View {
    let item: ReminderItem
    let onSnooze: (Int) -> Void
    let onDismissForever: () -> Void
    let onComplete: () -> Void

    @State private var snoozeMinutes: Int

    private static let snoozeChoices = [5, 10, 15, 30]

    private static let hhmmFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    init(
        item: ReminderItem,
        onSnooze: @escaping (Int) -> Void,
        onDismissForever: @escaping () -> Void,
        onComplete: @escaping () -> Void
    ) {
        self.item = item
        self.onSnooze = onSnooze
        self.onDismissForever = onDismissForever
        self.onComplete = onComplete
        _snoozeMinutes = State(initialValue: max(1, item.defaultSnoozeMinutes))
    }

    private var isTodo: Bool {
        if case .todo = item.kind { return true }
        return false
    }

    private var timingBadgeText: String {
        let due = item.dueDate
        let hhmm = Self.hhmmFormatter.string(from: due)
        let diff = Int(due.timeIntervalSinceNow.rounded())
        if diff > 90 {
            let mins = max(1, (diff + 30) / 60)
            return "\(hhmm) 到期 · 还有 \(mins) 分钟"
        } else if diff < -90 {
            let mins = max(1, (-diff + 30) / 60)
            return "\(hhmm) 已过 \(mins) 分钟"
        }
        return "\(hhmm) 到点提醒"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 顶行：状态图标 + 类型标签 + 循环徽章 + 倒计时
            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: 0x6C63FF), Color(hex: 0x3EC8FF)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.white)
                }
                .frame(width: 22, height: 22)
                .shadow(color: Color(hex: 0x4DD0FF).opacity(0.45), radius: 5)

                Text(item.isPreview ? "测试预览" : (isTodo ? "待办提醒" : "定时提醒"))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(item.isPreview ? SoftPalette.low : SoftPalette.textPrimary)

                if let rec = item.recurrenceLabel {
                    Text(rec)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(hex: 0x9FE9FF))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0x4DD0FF).opacity(0.16))
                        .clipShape(Capsule())
                }

                Spacer()

                Text(timingBadgeText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(SoftPalette.textSecondary)
                    .monospacedDigit()
            }

            // 标题与备注
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)

                if let note = item.note, !note.isEmpty {
                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .lineLimit(2)
                }

                if item.repeatIntervalMinutes > 0 {
                    Text("自动每 \(item.repeatIntervalMinutes) 分钟持续提醒，点「不再提醒」或「已完成」结束")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SoftPalette.textTertiary)
                        .padding(.top, 1)
                }
            }

            // 稍后提醒时长快捷芯片
            HStack(spacing: 6) {
                Text("稍后")
                    .font(.system(size: 11))
                    .foregroundStyle(SoftPalette.textSecondary)

                ForEach(Self.snoozeChoices, id: \.self) { mins in
                    let selected = snoozeMinutes == mins
                    Button {
                        snoozeMinutes = mins
                    } label: {
                        Text("\(mins)分")
                            .font(.system(size: 11, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.white : SoftPalette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(selected ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
                            .clipShape(Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(Color.white.opacity(selected ? 0.30 : 0.10), lineWidth: 0.7)
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }

            // 底部核心操作栏：不再提醒 / 已完成 / 稍后提醒
            HStack(spacing: 8) {
                Button(action: onDismissForever) {
                    Text("不再提醒")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(GhostPillButtonStyle())

                if isTodo {
                    Button(action: onComplete) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                            Text("已完成")
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .buttonStyle(AccentPillButtonStyle(colors: [Color(hex: 0x26C456), Color(hex: 0x1EA68A)]))
                }

                Spacer(minLength: 0)

                Button {
                    onSnooze(snoozeMinutes)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                        Text("稍后 \(snoozeMinutes)分")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(AccentPillButtonStyle())
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(PanelGlassBackground())
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color(hex: 0x9FE9FF).opacity(0.42), Color(hex: 0xA78BFF).opacity(0.18)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .preferredColorScheme(.dark)
    }
}
