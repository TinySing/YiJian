// Storage.swift — JSON 存储引擎
// 读写 ~/Library/Application Support/YiJian/*.json，负责数据目录创建与原子写入。
// 不存任何密钥、token 明文（密钥走 Keychain，不在此处）。

import Foundation

/// 本机数据根目录：~/Library/Application Support/YiJian/
enum DataPaths {
    static let root: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("YiJian", isDirectory: true)
    }()

    /// JSON 数据目录（直接落在 YiJian 目录下集中管理）
    static let data: URL = root

    /// 确保数据目录存在。App 启动时调用一次。
    static func ensureDirectories() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }
}

/// JSON 存储引擎：泛型读写 + 原子写入（先写临时文件再替换，避免半写损坏）。
final class JSONFile<Value: Codable> {
    private let url: URL
    private var needsBackup = false

    init(_ filename: String) {
        url = DataPaths.data.appendingPathComponent(filename)
    }

    /// 首次启动时创建默认文件。已有文件无法读取时，保留原件并在内存中使用默认值。
    func load(default fallback: Value, isSupported: (Value) -> Bool = { _ in true }) -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let value = try decoder.decode(Value.self, from: Data(contentsOf: url))
            guard isSupported(value) else {
                needsBackup = true
                NSLog("[一见] 数据版本不受支持，已保留 %@", url.lastPathComponent)
                return fallback
            }
            return value
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            save(fallback)
        } catch {
            needsBackup = true
            NSLog("[一见] 无法读取数据，已保留 %@", url.lastPathComponent)
        }
        return fallback
    }

    /// 只有备份成功后才允许替换启动时无法加载的文件。
    @discardableResult
    func save(_ value: Value) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            if needsBackup {
                let backup = url.appendingPathExtension("backup-\(UUID().uuidString)")
                do {
                    try FileManager.default.copyItem(at: url, to: backup)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    // 原件已被用户移走，可以写入新文件。
                }
                needsBackup = false
            }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("[一见] 保存数据失败：%@", url.lastPathComponent)
            return false
        }
    }
}

// MARK: - 应用级配置

struct AppConfig: Codable, Equatable {
    var schemaVersion: Int = 1
    var launchAtLogin: Bool = false
    /// 悬浮窗形态
    var floatWindowState: String = "docked"     // docked | expanded | orb（默认贴边收起，悬停展开）
    /// 悬浮窗上次位置（展开态 origin），用于重启还原
    var floatOriginX: Double = -1   // -1 = 未设置，回落到主屏右上角
    var floatOriginY: Double = -1
    /// 主 CLI 置顶（模块 id），空则取第一个
    var primaryCliId: String = ""
    /// 悬浮窗透明度 60–100
    var floatOpacity: Double = 100
    /// 通知样式
    var notificationStyle: String = "system"  // system | none
    /// Codex 是否开启金额估算
    var codexCostEstimate: Bool = false

    static var `default`: AppConfig { AppConfig() }
}
