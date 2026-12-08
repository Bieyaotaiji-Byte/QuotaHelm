import SwiftUI

struct QuotaPanelView: View {
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var model: AppModel

    @State private var selectedAccountID: String?

    var body: some View {
        QuotaPanelContent(
            snapshot: QuotaPanelMapping.make(quota: quota),
            selectedAccountID: $selectedAccountID,
            onRefreshAccount: { id in
                quota.refresh(targetID: id)
            },
            onRetryAccount: { id in
                quota.refresh(targetID: id)
            },
            onOpenSettings: {
                model.openSettings?()
            }
        )
    }
}
