import SwiftUI

/// Settings content for the official GitHub update check.
///
/// Embed directly inside an existing `SettingsSection`:
/// `AppUpdateSettingsView(checker: updateChecker)`. The view owns no window or
/// card chrome, so it composes with the other settings rows.
struct AppUpdateSettingsView: View {
    @ObservedObject var checker: AppUpdateChecker

    init(checker: AppUpdateChecker) {
        self.checker = checker
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.accent)
                Text("应用更新")
                    .font(.system(size: 11, weight: .medium))
            }

            Text("通过 GitHub 官方 Releases 匿名检查是否有新版本。只打开官方发布页，不自动下载或安装。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            status

            if let release = checker.availableRelease {
                Divider().opacity(0.5)
                newVersionBanner(release)
            }

            Divider().opacity(0.5)
            controls
        }
    }

    // MARK: - Status

    private var status: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("当前版本")
                    .font(.system(size: 11))
                Spacer()
                Text(checker.currentVersion)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: stateSymbol)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(stateTint)
                Text(stateText)
                    .font(.system(size: 10))
                    .foregroundStyle(stateTint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if checker.isChecking {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                        .frame(width: 14, height: 14)
                }
            }

            if let latest = checker.latestRelease {
                HStack(spacing: 8) {
                    Text("官方最新")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(latest.versionLabel)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let checkedAt = checker.lastCheckedAt {
                HStack(spacing: 8) {
                    Text("上次检查")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(Self.dateFormatter.string(from: checkedAt))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var stateText: String {
        if checker.isChecking { return "正在检查…" }
        if let error = checker.lastError { return error }
        if let release = checker.availableRelease {
            return "发现新版本 \(release.versionLabel)"
        }
        if checker.latestRelease != nil { return "已是最新版本" }
        if checker.lastCheckedAt != nil { return "官方仓库暂无可用的 macOS arm64 版本" }
        return "尚未检查"
    }

    private var stateSymbol: String {
        if checker.isChecking { return "arrow.triangle.2.circlepath" }
        if checker.lastError != nil { return "exclamationmark.triangle" }
        if checker.availableRelease != nil { return "arrow.down.circle.fill" }
        if checker.latestRelease != nil { return "checkmark.circle" }
        return "clock"
    }

    private var stateTint: Color {
        if checker.lastError != nil { return Theme.danger }
        if checker.availableRelease != nil { return Theme.success }
        if checker.isChecking { return Theme.accent }
        return .secondary
    }

    // MARK: - New version

    private func newVersionBanner(_ release: AvailableRelease) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("新版本 \(release.versionLabel)")
                    .font(.system(size: 11, weight: .medium))
                Text("请前往官方发布页查看说明并手动下载。")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Link(destination: release.pageURL) {
                Text("查看更新")
                    .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.success.opacity(0.10))
        )
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $checker.isEnabled) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("自动检查更新")
                        .font(.system(size: 11))
                    Text("约 24 小时一次；关闭后仍可手动检查。")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack(spacing: 10) {
                Button {
                    checker.checkNow()
                } label: {
                    Label(checker.isChecking ? "检查中…" : "立即检查", systemImage: "arrow.clockwise")
                        .font(.system(size: 10))
                }
                .disabled(checker.isChecking)

                Spacer()

                Link(destination: releasePageURL) {
                    Label("查看官方发布", systemImage: "arrow.up.right.square")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private var releasePageURL: URL {
        checker.availableRelease?.pageURL
            ?? checker.latestRelease?.pageURL
            ?? AppUpdateChecker.releasesPageURL
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()
}
