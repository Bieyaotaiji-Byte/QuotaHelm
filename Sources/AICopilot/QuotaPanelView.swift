import SwiftUI

struct QuotaPanelView: View {
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var model: AppModel

    @State private var selectedAccountID: String?

    var body: some View {
        let settings = model.settingsStore.settings
        let snapshot = QuotaPanelMapping.make(quota: quota, settings: settings)

        QuotaPanelContent(
            snapshot: snapshot,
            selectedAccountID: $selectedAccountID,
            onSetFocus: setFocus,
            onClearFocus: clearFocus,
            onRefreshAll: { quota.manualRefresh() },
            onRefreshAccount: { id in quota.refresh(targetID: id) },
            onRetryAccount: { id in quota.refresh(targetID: id) },
            onOpenSettings: { model.openSettings?() }
        )
    }

    /// The panel is the only writer here. It stores the non-secret target
    /// identity, never a profile path, credential, or raw provider payload.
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
