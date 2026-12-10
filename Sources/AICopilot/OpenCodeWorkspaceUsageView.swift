import QuotaCore
import SwiftUI

struct OpenCodeWorkspaceUsageView: View {
    @ObservedObject var model: AppModel

    @State private var accountID: UUID?
    @State private var range: OpenCodeUsageExportRange = .thirtyDays
    @State private var result: OpenCodeUsageExportSummary?
    @State private var error: String?
    @State private var refreshID = UUID()
    @State private var isLoading = false
    @State private var shouldLoad = false

    private struct Request: Equatable {
        let account: OpenCodeGoAccount?
        let range: OpenCodeUsageExportRange
        let revision: UUID
    }

    private var accounts: [OpenCodeGoAccount] {
        model.settingsStore.settings.openCodeGoAccounts.filter(\.enabled)
    }

    private var request: Request {
        let account = accounts.first { $0.id == accountID } ?? accounts.first
        return Request(account: account, range: range, revision: refreshID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("官方报表按 UTC 汇总，可能包含同一批本机会话，因此单独展示。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)

            if accounts.isEmpty {
                Button("设置 OpenCode 账号") { model.openSettings?() }
            } else {
                HStack {
                    Menu(request.account?.displayLabel ?? "选择 OpenCode 账号") {
                        ForEach(accounts) { account in
                            Button(account.displayLabel) { accountID = account.id }
                        }
                    }
                    Menu("\(range.dayCount) 天") {
                        ForEach(OpenCodeUsageExportRange.allCases, id: \.rawValue) { item in
                            Button("\(item.dayCount) 天") { range = item }
                        }
                    }
                    Button(shouldLoad ? "刷新" : "查看") {
                        shouldLoad = true
                        refreshID = UUID()
                    }
                    .disabled(isLoading)
                }
                .controlSize(.small)
                if isLoading {
                    ProgressView("读取工作区用量…").controlSize(.small)
                } else if let error {
                    Text(error)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                } else if let result {
                    if result.rowCount == 0 {
                        Text("这个时间范围内没有工作区记录。")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            metric("请求", result.requests)
                            metric("输入", result.inputTokens)
                            metric("输出", result.outputTokens)
                            metric("缓存", result.cachedInputTokens)
                        }
                    }
                }
            }
        }
        .padding(10)
        .task(id: request) {
            guard shouldLoad else { return }
            await load(request)
        }
    }

    private func metric(_ title: String, _ value: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 9)).foregroundStyle(.secondary)
            Text(Display.compactCount(value))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(Display.count(value))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) \(Display.count(value))")
    }

    @MainActor
    private func load(_ requested: Request) async {
        guard let account = requested.account, !Task.isCancelled else { return }
        result = nil
        error = nil
        let lookup = model.lookupOpenCodeKey(for: account)
        guard case let .found(key) = lookup else {
            isLoading = false
            if case .accessDenied = lookup, account.keySource.keychainReference != nil {
                error = "请在设置中为这个 OpenCode Go 账号授权钥匙串访问。"
            } else {
                error = "无法读取这个账号的 API Key。"
            }
            return
        }
        isLoading = true
        defer { if request == requested, !Task.isCancelled { isLoading = false } }
        do {
            let snapshot = try await QuotaReader.openCodeUsageExport(key: key, range: requested.range)
            guard !Task.isCancelled, request == requested else { return }
            result = snapshot
        } catch {
            guard !Task.isCancelled, request == requested else { return }
            switch error {
            case QuotaFailure.unsupported:
                self.error = "这个账号的 Key 没有工作区用量读取权限。"
            case QuotaFailure.unauthorized:
                self.error = "OpenCode 拒绝了这个账号的 Key。"
            case QuotaFailure.rateLimited:
                self.error = "请求过于频繁，请稍后再试。"
            default:
                self.error = "暂时无法读取 OpenCode 工作区用量。"
            }
        }
    }
}
