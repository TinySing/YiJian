// SchedulerStore.swift — 定时任务 CRUD + 精准单次 Timer 调度 + 右上角置顶弹窗提醒 + 执行日志

import Foundation
import Combine

@MainActor
final class SchedulerStore: ObservableObject {

    @Published private(set) var schedules: [Schedule] = []
    @Published private(set) var recentResults: [ScheduleRunResult] = []

    private let schedulesFile = JSONFile<SchedulesData>("schedules.json")
    private let resultsFile = JSONFile<RunResultsData>("run_results.json")
    private var dispatchTimer: Timer?
    private var nextFireDates: [UUID: Date] = [:]
    private var runningCommands: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var didRunLaunchSchedules = false
    private let maxResults = 50

    init() {
        schedules = schedulesFile.load(default: SchedulesData(schemaVersion: 2, schedules: [])) {
            $0.schemaVersion == 2
        }.schedules
        recentResults = resultsFile.load(default: RunResultsData(schemaVersion: 2, results: [])).results
    }

    // MARK: - 保存

    private func save() {
        schedulesFile.save(SchedulesData(schemaVersion: 2, schedules: schedules))
    }

    private func saveResults() {
        resultsFile.save(RunResultsData(schemaVersion: 2, results: recentResults))
    }

    // MARK: - CRUD

    @discardableResult
    func add(name: String, trigger: ScheduleTrigger, action: ScheduleAction) -> Schedule {
        let schedule = Schedule(
            id: UUID(),
            name: name,
            trigger: trigger,
            action: action,
            enabled: true,
            createdAt: Date(),
            updatedAt: Date(),
            lastRun: nil
        )
        schedules.append(schedule)
        save()
        reschedule()
        return schedule
    }

    func update(_ id: UUID, name: String, trigger: ScheduleTrigger, action: ScheduleAction, enabled: Bool) {
        guard let idx = schedules.firstIndex(where: { $0.id == id }) else { return }
        if schedules[idx].trigger != trigger || !enabled {
            nextFireDates.removeValue(forKey: id)
        }
        schedules[idx].name = name
        schedules[idx].trigger = trigger
        schedules[idx].action = action
        schedules[idx].enabled = enabled
        schedules[idx].updatedAt = Date()
        save()
        reschedule()
    }

    func delete(_ id: UUID) {
        schedules.removeAll { $0.id == id }
        save()
        reschedule()
    }

    func toggleEnabled(_ id: UUID) {
        guard let idx = schedules.firstIndex(where: { $0.id == id }) else { return }
        schedules[idx].enabled.toggle()
        schedules[idx].updatedAt = Date()
        save()
        reschedule()
    }

    func clearLogs() {
        recentResults = []
        saveResults()
    }

    /// 立即执行一次（测试用，不改写定时调度周期）
    func runNow(_ id: UUID) {
        guard runningCommands[id] == nil, let schedule = schedules.first(where: { $0.id == id }) else { return }
        execute(schedule)
    }

    // MARK: - 单一精准 Timer 调度（空闲 0 轮询）

    func runLaunchSchedules(now: Date = Date()) {
        guard !didRunLaunchSchedules else { return }
        didRunLaunchSchedules = true

        var due: [Schedule] = []
        var updated = schedules
        for index in updated.indices where updated[index].enabled && updated[index].trigger == .appLaunch {
            updated[index].lastRun = now
            due.append(updated[index])
        }
        if !due.isEmpty {
            schedules = updated
            save()
        }
        for schedule in due {
            execute(schedule)
        }
    }

    func reschedule(recalculate: Bool = false, now: Date = Date()) {
        dispatchTimer?.invalidate()
        dispatchTimer = nil

        let existingDates = recalculate ? [:] : nextFireDates
        nextFireDates = [:]
        for schedule in schedules where schedule.enabled {
            nextFireDates[schedule.id] = existingDates[schedule.id]
                ?? schedule.trigger.nextFireDate(after: now, baseline: schedule.lastRun ?? schedule.createdAt)
        }

        guard let nextDate = nextFireDates.values.min() else { return }
        let interval = max(0.05, nextDate.timeIntervalSince(now))

        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fireDueSchedules()
            }
        }
        timer.tolerance = min(1.0, interval * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        dispatchTimer = timer
    }

    /// 唤醒或 Timer 延迟时，每个已到期的任务补执行一次，从当前时刻安排后续触发。
    func fireDueSchedules(now: Date = Date()) {
        var due: [Schedule] = []
        var updated = schedules
        for index in updated.indices where updated[index].enabled {
            let id = updated[index].id
            guard let next = nextFireDates[id], next <= now else { continue }
            nextFireDates.removeValue(forKey: id)
            updated[index].lastRun = now
            due.append(updated[index])
        }
        if !due.isEmpty {
            schedules = updated
            save()
        }
        reschedule(now: now)
        for schedule in due {
            execute(schedule)
        }
    }

    // MARK: - 执行

    private func execute(_ schedule: Schedule) {
        switch schedule.action {
        case .runCommand(let command):
            let runID = UUID()
            let previous = runningCommands[schedule.id]?.task
            let task = Task { @MainActor [weak self] in
                await previous?.value
                let result = await ShellCommand.run(command, timeout: 30)
                self?.record(result, for: schedule)
                if self?.runningCommands[schedule.id]?.id == runID {
                    self?.runningCommands.removeValue(forKey: schedule.id)
                }
            }
            runningCommands[schedule.id] = (runID, task)

        case .remind(let text):
            // 弹出最高层级右上角深色玻璃提醒卡片
            ReminderManager.shared.presentScheduleReminder(
                scheduleId: schedule.id,
                title: schedule.name,
                body: text
            )
            record(ShellCommand.Result(success: true, output: text, exitCode: nil), for: schedule)
        }
    }

    private func record(_ outcome: ShellCommand.Result, for schedule: Schedule) {
        let result = ScheduleRunResult(
            id: UUID(),
            scheduleId: schedule.id,
            timestamp: Date(),
            success: outcome.success,
            output: outcome.output,
            exitCode: outcome.exitCode
        )
        recentResults.insert(result, at: 0)
        if recentResults.count > maxResults {
            recentResults = Array(recentResults.prefix(maxResults))
        }
        saveResults()

        if !result.success {
            ReminderManager.shared.presentScheduleReminder(
                scheduleId: schedule.id,
                title: "任务执行失败：\(schedule.name)",
                body: result.output.isEmpty ? "退出码 \(result.exitCode ?? -1)" : result.output
            )
        }
    }

}
