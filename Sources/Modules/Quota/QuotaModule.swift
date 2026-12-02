// QuotaModule.swift — 额度模块注册

import SwiftUI

@MainActor
final class QuotaModule: MacToolModule {
    let id = "quota"
    let displayName = "AI 用量"
    let declarations = ModuleDeclarations(
        panelSummary: true,
        panelCard: true,
        menuItem: true,
        settingsPage: true
    )

    private let store: QuotaStore

    init(store: QuotaStore) {
        self.store = store
    }

    @MainActor func panelCardView() -> AnyView {
        AnyView(QuotaPanelCard(store: store))
    }

    @MainActor func menuItems() -> [ModuleMenuItem] {
        []
    }

    @MainActor func settingsView() -> AnyView {
        AnyView(QuotaSettingsView(store: store))
    }
}
