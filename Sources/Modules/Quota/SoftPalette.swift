// SoftPalette.swift — 知我 · 深色玻璃面板配色（v1.2 目标稿）
//
// 依据：悬浮窗-贴边收起与鲜艳配色规格_v1.2.md 第三节
// 面板恒为深色外观；真实磨玻璃来自窗口层 NSVisualEffectView(.underWindowBackground)，
// 这里只垫一层 25% 保底 + 40% 内填充，保证白文档上仍读得清，同时能透出背景。

import SwiftUI

enum SoftPalette {
    // MARK: - 状态色（取渐变首色，用于点 / 描边 / 文字小面积）

    static let active    = Color(hex: 0x30D158) // 剩余 ≥60 正常
    static let low       = Color(hex: 0xFF9F0A) // 剩余 30–60 注意
    static let overdraft = Color(hex: 0xFF453A) // 剩余 <30 告急
    static let unknown   = Color(hex: 0x8C8C9C) // 灰

    // MARK: - 文字（固定 hex，不随系统外观反转，高对比度清晰易读）

    static let textPrimary   = Color(hex: 0xF7F7FC)
    static let textSecondary = Color(hex: 0xC8C3DA)
    static let textTertiary  = Color(hex: 0xB8B2CC)
    /// 套餐名等次级标签（保持清晰可读）
    static let textWeak      = Color(hex: 0xABA5C0)
    /// 环心数字：纯白，不加辉光
    static let ringNumber    = Color(hex: 0xFFFFFF)
    /// 倒计时时间：高对比亮白
    static let countdownValue = Color(hex: 0xF7F5FF)
    /// 倒计时前的窗口名：清晰淡紫白
    static let windowName     = Color(hex: 0xD6D0E8)

    // MARK: - 面板底

    static let ringTrack  = Color.white.opacity(0.10)
    /// rgba(12,11,16,0.25)：只垫在内容层之下
    static let baseDark   = Color(hex: 0x0C0B10)
    /// rgba(24,22,32,0.40) 的偏紫玻璃填充（目标稿紫玻璃）
    static let innerFill  = Color(hex: 0x1E182C)
    /// 右下紫雾，让玻璃偏紫而不是蓝灰
    static let violetGlow = Color(hex: 0xA78BFF)

    // 面板上的极淡青紫雾：给玻璃一点颜色，不压暗
    static let tintTop    = Color(hex: 0x00E5FF).opacity(0.06)
    static let tintBottom = Color(hex: 0xA78BFF).opacity(0.16)
    static let freshGlow  = Color(hex: 0x7AE7FF).opacity(0.08)

    // MARK: - provider 标记

    static let cursorLogo  = Color(hex: 0xB388FF) // Cursor 紫
    static let geminiLogo  = Color(hex: 0x4DD0FF) // Antigravity 蓝
    static let codexLogo   = Color(hex: 0xF2F2F7) // Codex 白
    static let grokBotLogo  = Color(hex: 0xFF8A4C) // Grok Bot 橙
    static let museLogo     = Color(hex: 0x5CE1E6) // Muse 青
    static let deepSeekLogo     = Color(hex: 0x4D8BFF) // DeepSeek 蓝
    static let companyModelLogo = Color(hex: 0x38BDF8) // 公司模型 科技青蓝

    // MARK: - 金额语义色（与白色标题拉开视觉层次）

    /// 余额金额色：充足翡翠绿 → 偏低暖橙 → 告急珊瑚红
    static func balanceAmountColor(for status: QuotaStatus, isAvailable: Bool) -> Color {
        guard isAvailable else { return Color(hex: 0xFF6B6B) }
        switch status {
        case .active:    return Color(hex: 0x4CE88A)
        case .low:       return Color(hex: 0xFFB340)
        case .overdraft: return Color(hex: 0xFF6B6B)
        case .unknown:   return textPrimary
        }
    }

    /// 花费金额色：正常清透天青 → 接近上限暖橙 → 超限珊瑚红
    static func spendAmountColor(for status: QuotaStatus) -> Color {
        switch status {
        case .active:    return Color(hex: 0x5CC8FF)
        case .low:       return Color(hex: 0xFFB340)
        case .overdraft: return Color(hex: 0xFF6B6B)
        case .unknown:   return Color(hex: 0x5CC8FF)
        }
    }
}

extension Color {
    /// 0xRRGGBB → Color(sRGB)
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}
