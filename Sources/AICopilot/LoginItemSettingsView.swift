import AppKit
import Combine
import ServiceManagement
import SwiftUI

struct LoginItemSettingsView: View {
    @State private var status: SMAppService.Status = .notRegistered
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { isRegistered }, set: changeRegistration)) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("开机自启动", systemImage: "power")
                        .font(.system(size: 11, weight: .medium))
                    Text(statusDescription)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(status == .notFound)
            .accessibilityValue(statusDescription)

            if status == .requiresApproval {
                SmallActionButton(title: "打开登录项设置", symbol: "gear") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }

            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.danger)
            }
        }
        .onAppear(perform: refreshStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
    }

    private var isRegistered: Bool {
        status == .enabled || status == .requiresApproval
    }

    private var statusDescription: String {
        switch status {
        case .enabled:
            return "已开启，下次登录 macOS 时启动 QuotaHelm。"
        case .notRegistered:
            return "开启后，登录 macOS 时启动 QuotaHelm。"
        case .requiresApproval:
            return "已登记。请在系统设置中允许 QuotaHelm 登录启动。"
        case .notFound:
            return "当前应用位置无法使用系统登录项。"
        @unknown default:
            return "暂时无法确认系统登录项状态。"
        }
    }

    private func refreshStatus() {
        let current = SMAppService.mainApp.status
        if status != current {
            error = nil
            status = current
        }
    }

    private func changeRegistration(_ enabled: Bool) {
        let service = SMAppService.mainApp
        refreshStatus()
        guard enabled != isRegistered else { return }

        error = nil
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            // Use the system's current state; an approval can remain pending
            // even if register() returned an error.
        }

        status = service.status
        if enabled != isRegistered {
            error = enabled ? "未能开启开机自启动。" : "未能关闭开机自启动。"
        }
    }
}
