import SwiftUI

struct QuotaPanelView: View {
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var visibility: BrandPanelVisibility

    @State private var selectedAccountID: String?
    @State private var unlockingAccount = false
    @State private var unlockFailed = false

    var body: some View {
        let settings = model.settingsStore.settings
        let snapshot = QuotaPanelMapping.make(quota: quota, settings: settings)

        QuotaPanelContent(
            snapshot: snapshot,
            selectedAccountID: $selectedAccountID,
            isVisible: visibility.isVisible,
            onSetFocus: setFocus,
            onClearFocus: clearFocus,
            onRefreshAll: { quota.manualRefresh() },
            onRefreshAccount: { id in quota.refresh(targetID: id) },
            onRetryAccount: recoverAccount,
            onOpenSettings: { model.openSettings?() }
        )
        .alert("无法解锁 OpenCode Go", isPresented: $unlockFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认已允许读取登录钥匙串，或在设置里检查该账号绑定的 Key。")
        }
    }

    private func recoverAccount(_ id: String) {
        guard let target = quota.targets.first(where: { $0.id == id }) else { return }
        switch quota.state(for: target).openCodeRecovery {
        case .unlock:
            guard !unlockingAccount, let accountID = target.accountID else { return }
            unlockingAccount = true
            Task {
                defer { unlockingAccount = false }
                do {
                    try await model.unlockOpenCodeKey(accountID: accountID)
                } catch {
                    unlockFailed = true
                }
            }
        case .settings:
            model.openSettings?()
        case nil:
            quota.refresh(targetID: id)
        }
    }

    private func setFocus(_ selection: QuotaFocusSelection) {
        let current = model.settingsStore.settings.quotaFocus
        guard !selection.matches(current) else { return }
        model.settingsStore.settings.quotaFocus = selection.quotaFocus
    }

    private func clearFocus() {
        guard model.settingsStore.settings.quotaFocus != nil else { return }
        model.settingsStore.settings.quotaFocus = nil
    }
}
