import AppKit
import QuotaCore
import SwiftUI
import UsageCore

struct SettingsView: View {
    let updates: AppUpdateChecker
    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine
    @EnvironmentObject private var usage: UsageEngine

    @State private var keyLabel = ""
    @State private var keyDraft = ""
    @State private var keyMessage: String?
    @State private var databaseCandidates: [LocalAccountCandidate] = []
    @State private var databaseSourceName = ""
    @State private var showDatabasePicker = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                applicationSection
                DiscoverySection(discovery: model.discovery)
                codexSection
                antigravitySection
                openCodeGoSection
                usageSection
                refreshSection
                privacySection
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.pageBackground)
        .sheet(isPresented: $showDatabasePicker) {
            OpenCodeCandidateSheet(
                title: "选择「\(databaseSourceName)」中的账号",
                candidates: databaseCandidates,
                onCancel: { showDatabasePicker = false },
                onPick: { candidate in
                    showDatabasePicker = false
                    bind(candidate)
                }
            )
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("设置")
                .font(.system(size: 18, weight: .semibold))
            Text("QuotaHelm · 本机菜单栏工具 · 多账号")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private var applicationSection: some View {
        SettingsSection(title: "启动与更新", subtitle: nil) {
            LoginItemSettingsView()
            Divider().opacity(0.5)
            AppUpdateSettingsView(checker: updates)
        }
    }

    // MARK: - Codex

    private var codexSection: some View {
        SettingsSection(
            title: "Codex",
            subtitle: "每个配置档对应一个独立 CODEX_HOME（当前用户所有，权限 0700）。应用不读取 auth.json，也不复制现有配置；可从上方发现结果直接绑定，或手动填写/选取路径。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if store.settings.codexProfiles.isEmpty {
                    Text("尚未添加配置档。每个官方登录上下文单独一条。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                ForEach(Array(store.settings.codexProfiles.enumerated()), id: \.element.id) { index, profile in
                    CodexProfileRow(profile: profile, duplicateOwner: duplicates[profile.id])
                    if index < store.settings.codexProfiles.count - 1 {
                        Divider().opacity(0.5)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        model.addCodexProfile(name: "配置档 \(store.settings.codexProfiles.count + 1)")
                    } label: {
                        Label("添加配置档", systemImage: "plus")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.borderless)

                    Button {
                        if let directory = LocalFilePicker.directory(
                            title: "选择独立的 CODEX_HOME 登录目录",
                            message: "请选择已在该目录完成 codex login 的专用目录（当前用户所有、权限 0700）。"
                        ) {
                            model.addCodexProfile(
                                name: directory.lastPathComponent,
                                homePath: directory.path
                            )
                        }
                    } label: {
                        Label("选择目录添加", systemImage: "folder")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    Text("目录比较会标准化并解析符号链接")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }

                isolationNote
            }
        }
    }

    private var isolationNote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("从零目录登录（不要复制 ~/.codex）")
                .font(.system(size: 10, weight: .medium))
            Text("(umask 077; mkdir -p \"$HOME/.aicopilot/codex-work\")")
                .font(.system(size: 9, design: .monospaced))
            Text("CODEX_HOME=\"$HOME/.aicopilot/codex-work\" codex login")
                .font(.system(size: 9, design: .monospaced))
            Text("chmod 700 \"$HOME/.aicopilot/codex-work\"   # 仅确认目录归属后")
                .font(.system(size: 9, design: .monospaced))
            Text("查询要求目录属于当前用户且权限为 0700。应用只做只读验证：不会创建目录、不会 chmod、不会复制凭据。请先由你确认并在终端创建登录目录，再填入设置。core 在启动前只做安全检查，不会执行其中的插件、MCP 或钩子。官方 CLI 在隔离目录内会读取并正常续期它自己持有的凭据；本应用不接触这些文件。详见 README「Codex 隔离登录」。")
                .font(.system(size: 9))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .foregroundStyle(.secondary)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .textSelection(.enabled)
    }

    private var duplicates: [UUID: CodexProfile] {
        CodexProfileIdentity.duplicates(in: store.settings.codexProfiles)
    }

    // MARK: - Antigravity

    private var antigravitySection: some View {
        SettingsSection(
            title: "Antigravity",
            subtitle: "Antigravity 共享本机登录，同一台机器只保留一个官方 agy 实时账号；其他账号以离线快照保存。实时查询走 agy usage --json（v1.5.22+），不刷新时不会消耗它约 6.5 秒的启动时间。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if let cli = store.settings.antigravityCLI {
                    AntigravityCLIRow(account: cli)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text("尚未绑定当前 CLI。点击上方「发现本机账号」，或手动选择 agy 可执行文件。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        SmallActionButton(title: "选择 agy", symbol: "terminal") {
                            chooseAgy()
                        }
                    }
                }

                Divider().opacity(0.5)

                snapshotCaptureRow

                if !store.settings.antigravitySnapshots.isEmpty {
                    Divider().opacity(0.5)
                    Text("离线快照（\(store.settings.antigravitySnapshots.count)）")
                        .font(.system(size: 10, weight: .medium))
                    VStack(spacing: 10) {
                        ForEach(Array(store.settings.antigravitySnapshots.enumerated()), id: \.element.id) { index, snapshot in
                            AntigravitySnapshotRow(snapshot: snapshot)
                            if index < store.settings.antigravitySnapshots.count - 1 {
                                Divider().opacity(0.35)
                            }
                        }
                    }
                }
            }
        }
    }

    private var snapshotCaptureRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                TextField("快照名称（可留空）", text: $snapshotLabel)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10))
                    .frame(maxWidth: 190)

                Button {
                    captureSnapshot()
                } label: {
                    Label("保存当前卡片为快照", systemImage: "square.and.arrow.down")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.borderless)
                .disabled(model.antigravityLiveState()?.windows.isEmpty != false)

                Button {
                    importSnapshot()
                } label: {
                    Label("从 agy usage --json 导入", systemImage: "doc.badge.plus")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.borderless)
            }

            Text("保存快照必须由你手动点击；采集时间取卡片上一次真实获取时间。文件 mtime 只标记为「文件更新」，不代表账号更新时间。快照不联网、不滚动刷新。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let snapshotMessage {
                Text(snapshotMessage)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @State private var snapshotLabel = ""
    @State private var snapshotMessage: String?

    private func chooseAgy() {
        guard let executable = LocalFilePicker.file(
            title: "选择官方 agy 可执行文件",
            message: "只绑定官方 CLI；应用不会触碰它的登录凭据，也不会切换账号。"
        ) else { return }
        do {
            try model.bindAntigravityCLI(label: "", executablePath: executable.path)
            snapshotMessage = nil
        } catch {
            snapshotMessage = message(for: error)
        }
    }

    private func captureSnapshot() {
        do {
            try model.captureAntigravitySnapshot(label: snapshotLabel)
            snapshotLabel = ""
            snapshotMessage = "已保存为离线快照"
        } catch {
            snapshotMessage = message(for: error)
        }
    }

    private func importSnapshot() {
        guard let file = LocalFilePicker.file(
            title: "选择 agy usage --json 的导出文件",
            message: "只读取该 JSON 中的额度窗口，不读取账号凭据。"
        ) else { return }
        do {
            try model.importAntigravitySnapshot(fileURL: file, label: "")
            snapshotMessage = "已导入快照"
        } catch {
            snapshotMessage = message(for: error)
        }
    }

    // MARK: - OpenCode Go

    private var openCodeGoSection: some View {
        SettingsSection(
            title: "OpenCode Go",
            subtitle: "每个账号独立 UUID、独立缓存键与独立在途请求。V2 数据库中的每个 Go 记录是独立账号；绑定后只读取该记录，记录被更新或删除时会失败关闭，绝不改读当前活动 Key。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if store.settings.openCodeGoAccounts.isEmpty {
                    Text("尚未添加账号。可以从上方绑定已有的 OpenCode auth 文件，或在下方录入 Key。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                ForEach(Array(store.settings.openCodeGoAccounts.enumerated()), id: \.element.id) { index, account in
                    OpenCodeAccountRow(account: account)
                    if index < store.settings.openCodeGoAccounts.count - 1 {
                        Divider().opacity(0.5)
                    }
                }

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 6) {
                    Text("新增账号")
                        .font(.system(size: 10, weight: .medium))
                    HStack(spacing: 8) {
                        TextField("账号名称，例如：工作", text: $keyLabel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10))
                            .frame(maxWidth: 180)
                        SecureField("粘贴 API Key", text: $keyDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                        Button("保存到钥匙串") {
                            addKeychainAccount()
                        }
                        .font(.system(size: 10))
                        .disabled(keyDraft.trimmedWhitespace.isEmpty)
                    }

                    HStack(spacing: 8) {
                        Button {
                            addAuthFileAccount(multiple: false)
                        } label: {
                            Label("绑定一个已有 auth 文件", systemImage: "doc")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.borderless)

                        Button {
                            addAuthFileAccount(multiple: true)
                        } label: {
                            Label("批量绑定 auth 文件", systemImage: "doc.on.doc")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.borderless)

                        Button {
                            chooseDatabaseAccount()
                        } label: {
                            Label("从数据库选择具体账号", systemImage: "cylinder.split.1x2")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.borderless)

                        Spacer()
                    }

                    if let keyMessage {
                        Text(keyMessage)
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("绑定数据库时请选择具体账号行；文件或记录在绑定时读取一次校验，之后只在请求额度时读取。不会复制、哈希或写入日志，也不会按数据库的 active 标记自动切换。")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("自动发现只接受明确属于 opencode-go 的 API Key 记录；Console 登录产生的通用 opencode OAuth/Zen 凭据不会被当作 Go Key。若本机只有 Console 登录，请添加符合 Go 要求的个人/服务帐户 Key 后重新扫描。")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func addKeychainAccount() {
        do {
            try model.addOpenCodeAccount(label: keyLabel, key: keyDraft)
            keyLabel = ""
            keyDraft = ""
            keyMessage = "已保存到钥匙串"
        } catch {
            keyMessage = message(for: error)
        }
    }

    private func addAuthFileAccount(multiple: Bool) {
        let files = LocalFilePicker.files(
            title: multiple ? "选择一个或多个 OpenCode auth 文件" : "选择 OpenCode auth 文件",
            message: "这些文件是你明确授权读取的本地 OpenCode 凭据文件。",
            allowsMultiple: multiple
        )
        guard !files.isEmpty else { return }
        var added = 0
        var lastError: Error?
        for file in files {
            do {
                try model.addOpenCodeAccount(
                    fileURL: file,
                    label: files.count > 1 ? file.deletingPathExtension().lastPathComponent : ""
                )
                added += 1
            } catch {
                lastError = error
            }
        }
        if added > 0 {
            keyMessage = "已绑定 \(added) 个 auth 文件"
        } else if let lastError {
            keyMessage = message(for: lastError)
        }
    }

    /// A V2 database can contain several Go accounts. The user picks the file,
    /// then picks one concrete row; nothing is chosen by the database's
    /// `active` flag. The automatic discovery list remains the primary path.
    private func chooseDatabaseAccount() {
        guard let file = LocalFilePicker.file(
            title: "选择 OpenCode 数据库",
            message: "只读取账号行标识与名称；选中具体账号后才会读取该行 Key。"
        ) else { return }
        keyMessage = nil
        Task { @MainActor in
            let candidates = await model.discoveredOpenCodeCandidates(for: file)
            if candidates.count > 1 {
                databaseSourceName = file.lastPathComponent
                databaseCandidates = candidates
                showDatabasePicker = true
            } else if let candidate = candidates.first {
                bind(candidate)
            } else if AccountCredentials.isCredentialDatabase(atPath: file.path) {
                keyMessage = "未能在该数据库中找到 OpenCode Go 账号行；请先选择官方数据目录中的 opencode.db，或在上方扫描后发现具体账号。"
            } else {
                do {
                    try model.addOpenCodeAccount(fileURL: file, label: "")
                    keyMessage = "已绑定 auth 文件"
                } catch {
                    keyMessage = message(for: error)
                }
            }
        }
    }

    private func bind(_ candidate: LocalAccountCandidate) {
        switch model.bind(candidate) {
        case let .bound(reference):
            if case let .openCodeGo(id) = reference,
               let account = store.settings.openCodeAccount(id: id) {
                keyMessage = "已绑定「\(account.displayLabel)」（\(account.sourceDescription)）"
            } else {
                keyMessage = "已绑定账号"
            }
        case let .alreadyConfigured(detail):
            keyMessage = detail
        case let .rejected(reason):
            keyMessage = reason
        }
    }

    // MARK: - Usage / refresh / privacy

    private var usageSection: some View {
        SettingsSection(
            title: "用量来源",
            subtitle: "总览汇总启用的本机会话来源。共享同一目录的 DSH 和 DSH Next 只导入一次。"
        ) {
            VStack(spacing: 12) {
                ForEach(Array(usageSources.enumerated()), id: \.element.rawValue) { index, source in
                    UsageSourceEditor(source: source, note: usage.availabilityNotes[source])
                    if index < usageSources.count - 1 {
                        Divider().opacity(0.5)
                    }
                }
            }
        }
    }

    private var usageSources: [UsageSource] {
        // The engine's dashboard set already drops CC Switch. Keeping the same
        // set here means a newer source stays configurable even though it is
        // not part of the overview aggregate.
        UsageSource.configurableUsageSources
    }

    private var refreshSection: some View {
        SettingsSection(
            title: "刷新策略",
            subtitle: "应用运行时按设定间隔在后台查询额度。请求串行，失败时逐步延长重试间隔。服务器要求的等待时间也适用于手动刷新。"
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("额度缓存有效期")
                        .font(.system(size: 11))
                    Spacer()
                    Picker(
                        "",
                        selection: Binding(
                            get: { store.settings.refreshIntervalMinutes },
                            set: { store.settings.refreshIntervalMinutes = $0 }
                        )
                    ) {
                        ForEach(AppSettings.refreshChoices, id: \.self) { minutes in
                            Text("\(minutes) 分钟").tag(minutes)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 110)
                }

                Divider().opacity(0.5)

                HStack {
                    Text("清空本地额度缓存和历史")
                        .font(.system(size: 11))
                    Spacer()
                    Button("清空") {
                        model.clearAllQuotaCache()
                    }
                    .font(.system(size: 10))
                }
            }
        }
    }

    private var privacySection: some View {
        SettingsSection(title: "数据与边界", subtitle: nil) {
            VStack(alignment: .leading, spacing: 5) {
                bullet("启动后先显示额度缓存，再按设置间隔在后台刷新。钥匙串需要授权时可在账号设置中手动解锁。")
                bullet("额度历史保存在本机，包含配置身份、窗口标识、剩余百分比、采样和重置时间。")
                Text(AppPaths.supportDirectory.path)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                bullet("Codex 由官方 CLI 在各自的 CODEX_HOME 中维护登录；CLI 可能正常续期它持有的凭据，本应用不接触凭据文件。")
                bullet("OpenCode Go 的 Key 只在请求时读取；V2 多账号数据库按「规范路径 + 记录 ID」区分，记录变更时失败关闭，不跟随 active Key。多账号之间缓存与在途请求完全隔离。")
                bullet("Antigravity 只绑定当前官方 CLI 的共享登录；其他账号是你确认来源的离线 JSON/快照，不联网、不改 statusLine、不模拟第二个登录。")
                bullet("用量总览按本机会话记录去重；账单和工作区报表可单独查看。无可靠时长的记录不计算速度。")
            }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Circle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 3, height: 3)
                .padding(.top, 4)
            Text(text)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func message(for error: Error) -> String {
        if let accountError = error as? AccountActionError {
            return accountError.message
        }
        if let snapshotError = error as? AntigravitySnapshotError {
            return snapshotError.message
        }
        return KeychainStore.message(for: error)
    }
}

// MARK: - Discovery

private struct DiscoverySection: View {
    @ObservedObject var discovery: AccountDiscoveryController

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel
    @State private var feedback: String?

    var body: some View {
        SettingsSection(
            title: "本机账号",
            subtitle: "一次扫描本机已有的 Codex 登录目录、OpenCode 账号来源与 Antigravity 资源；只读取文件路径、名称与 V2 记录标识，不读取 Key。"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        feedback = nil
                        model.scanLocalAccounts()
                    } label: {
                        Label("发现本机账号", systemImage: "sparkle.magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(discovery.isScanning)

                    if discovery.isScanning {
                        ProgressView()
                            .controlSize(.small)
                        Text("扫描中…")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    } else if case let .finished(count) = discovery.phase {
                        Text(count == 0 ? "未发现可用账号" : "发现 \(count) 个候选")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !discovery.candidates.isEmpty {
                        Button("重新扫描") {
                            model.scanLocalAccounts()
                        }
                        .font(.system(size: 9))
                        .buttonStyle(.borderless)
                    }
                }

                Text("发现不会读取 Codex 凭据；OpenCode V2 数据库只读账号元数据（id/label/type），绑定具体记录时才读该行 Key；旧 auth.json 发现阶段只做 stat。Antigravity 只会绑定当前官方 CLI，快照来自你选择的导出文件。")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !discovery.candidates.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(discovery.candidates, id: \.id) { candidate in
                            DiscoveryRow(candidate: candidate) { message in
                                feedback = message
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                if case let .failed(message) = discovery.phase {
                    Text(message)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.warning)
                }

                if let feedback {
                    Text(feedback)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct DiscoveryRow: View {
    let candidate: LocalAccountCandidate
    var onFeedback: (String) -> Void

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            ProviderBadge(provider: candidate.provider)

            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.label.isEmpty ? candidate.sourceURL.lastPathComponent : candidate.label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(detailHelp)
                if case let .unavailable(reason) = status {
                    Text(reason)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 6)

            switch status {
            case .available:
                SmallActionButton(title: "绑定", symbol: "link") {
                    let result = model.bind(candidate)
                    switch result {
                    case let .bound(reference):
                        onFeedback("已绑定 \(describe(reference))")
                    case let .alreadyConfigured(detail):
                        onFeedback(detail)
                    case let .rejected(reason):
                        onFeedback(reason)
                    }
                }
            case let .configured(detail):
                StatusPill(text: "已配置", tint: Theme.success)
                    .help(detail)
            case .unavailable:
                StatusPill(text: "不可用", tint: .secondary)
            }
        }
        .padding(.vertical, 3)
    }

    private var status: AccountCandidateStatus {
        model.candidateStatus(for: candidate)
    }

    private var detail: String {
        var parts = [candidate.sourceURL.lastPathComponent]
        if let credentialID = candidate.credentialID, !credentialID.isEmpty {
            parts.append("记录 \(AccountLabels.shortIdentifier(credentialID))")
        }
        if let executable = candidate.executableURL {
            parts.append(executable.lastPathComponent)
        }
        return parts.joined(separator: "  ·  ")
    }

    private var detailHelp: String {
        var parts = [AccountLabels.abbreviatedPath(candidate.sourceURL.path, limit: 120)]
        if let executable = candidate.executableURL {
            parts.append(AccountLabels.abbreviatedPath(executable.path, limit: 90))
        }
        return parts.joined(separator: "  ·  ")
    }

    private func describe(_ reference: AccountReference) -> String {
        switch reference {
        case let .codex(id):
            return store.settings.codexProfiles.first { $0.id == id }.map { "「\(CodexProfileIdentity.displayName(for: $0))」" } ?? ""
        case let .openCodeGo(id):
            return store.settings.openCodeAccount(id: id).map { "「\($0.displayLabel)」" } ?? ""
        case let .antigravityCLI(id):
            return store.settings.antigravityCLI?.id == id ? "「\(store.settings.antigravityCLI?.displayLabel ?? "")」" : ""
        case let .antigravitySnapshot(id):
            return store.settings.snapshot(id: id).map { "「\($0.displayLabel)」" } ?? ""
        }
    }
}

private struct ProviderBadge: View {
    let provider: LocalAccountProvider

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Theme.accent.opacity(0.10))
            Image(systemName: provider.settingsSymbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.accent)
        }
        .frame(width: 22, height: 22)
        .help(provider.settingsTitle)
    }
}

extension LocalAccountProvider {
    var settingsTitle: String {
        switch self {
        case .codex:
            return "Codex"
        case .openCodeGo:
            return "OpenCode Go"
        case .antigravity:
            return "Antigravity"
        }
    }

    var settingsSymbol: String {
        switch self {
        case .codex:
            return "terminal"
        case .openCodeGo:
            return "key"
        case .antigravity:
            return "atom"
        }
    }
}

// MARK: - Codex home

/// Committed `CODEX_HOME` editor.
///
/// A local draft keeps a half-typed path from looking like an identity change.
/// Only the commit paths (Return, focus loss, or the folder picker) call
/// `setHomePath`, so the recorded subscription day follows the same rule for
/// text edits and for the file picker.
private struct CodexHomeRow: View {
    let profile: CodexProfile

    @EnvironmentObject private var store: SettingsStore
    @State private var draft: String
    @FocusState private var focused: Bool

    init(profile: CodexProfile) {
        self.profile = profile
        _draft = State(initialValue: profile.homePath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("CODEX_HOME")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("/Users/you/.aicopilot/codex-work", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($focused)
                    .onSubmit(commit)
                Button(action: chooseDirectory) {
                    Image(systemName: "folder")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("选择 CODEX_HOME")
            }
        }
        .onChange(of: focused) { isFocused in
            if !isFocused { commit() }
        }
        .onChange(of: profile.homePath) { newValue in
            if !focused, newValue != draft { draft = newValue }
        }
        .onDisappear(perform: commit)
    }

    private func commit() {
        guard let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        store.settings.codexProfiles[index].setHomePath(draft)
    }

    private func chooseDirectory() {
        guard let directory = LocalFilePicker.directory(
            title: "选择独立的 CODEX_HOME 登录目录",
            message: "目录需要属于当前用户且权限为 0700。"
        ) else { return }
        draft = directory.path
        commit()
    }
}

// MARK: - Codex subscription end

/// Manual subscription end day for one Codex profile.
///
/// The official `PlanType` carries no billing date, so this is a local,
/// user-owned annotation. It is edited through a draft picker and saved only
/// on confirmation, keeping day precision.
private struct SubscriptionEndEditor: View {
    let profile: CodexProfile

    @EnvironmentObject private var store: SettingsStore
    @State private var showingEditor = false
    @State private var draft = Date()
    @State private var draftedHome = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("订阅到期日")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if let endsAt = profile.subscriptionEndsAt {
                    Text(CodexSubscriptionDate.text(for: endsAt))
                        .font(.system(size: 10.5, design: .monospaced))
                        .help("仅按天显示，不推断具体到期时刻")
                    Button {
                        open(endsAt)
                    } label: {
                        Image(systemName: "calendar")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("编辑订阅到期日")
                    Button("清除") {
                        record(nil)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .help("清除手动记录的订阅到期日")
                } else {
                    SmallActionButton(title: "记录日期", symbol: "calendar.badge.plus") {
                        open(nil)
                    }
                }

                Text("手动记录")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 4)

                billingLink
            }
        }
        .popover(isPresented: $showingEditor) {
            editor
        }
    }

    private var billingLink: some View {
        Button {
            NSWorkspace.shared.open(CodexSubscriptionDate.officialBillingURL)
        } label: {
            HStack(spacing: 3) {
                Text("官方账单")
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7, weight: .semibold))
            }
            .font(.system(size: 8.5))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在默认浏览器打开 ChatGPT 官方账单设置（OpenAI 帮助 9039756）；应用不读取账单，也不发起账号请求")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("订阅到期日")
                .font(.system(size: 11, weight: .semibold))
            DatePicker("", selection: $draft, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            Text("手动记录，仅保存日期；官方日期请以「官方账单」页为准。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") {
                    showingEditor = false
                }
                .keyboardShortcut(.cancelAction)
                Button("保存") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private func open(_ date: Date?) {
        draftedHome = profile.homePath
        draft = date ?? CodexSubscriptionDate.dayAnchor(for: Date())
        showingEditor = true
    }

    /// Saves only while the editor still belongs to the same canonical
    /// `CODEX_HOME` it was opened from. If the path changed underneath the
    /// popover, the old account's date must not attach to the new one.
    private func save() {
        showingEditor = false
        guard let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        let current = CodexProfileIdentity.canonicalHome(store.settings.codexProfiles[index].homePath)
        guard current == CodexProfileIdentity.canonicalHome(draftedHome) else {
            return
        }
        store.settings.codexProfiles[index].setSubscriptionEndDate(draft)
    }

    private func record(_ date: Date?) {
        guard let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        store.settings.codexProfiles[index].setSubscriptionEndDate(date)
    }
}

// MARK: - Codex row

private struct CodexProfileRow: View {
    let profile: CodexProfile
    let duplicateOwner: CodexProfile?

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("名称")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .leading)
                TextField("例如：工作账号", text: binding(\.name))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))

                Toggle("", isOn: binding(\.enabled))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help("停用后不显示额度、不发起请求")

                refreshButton

                Button {
                    model.removeCodexProfile(id: profile.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除配置档")
            }

            CodexHomeRow(profile: profile)

            pathRow(
                title: "codex 可执行",
                keyPath: \.executablePath,
                placeholder: "/opt/homebrew/bin/codex",
                symbol: "terminal"
            ) {
                if let file = LocalFilePicker.file(
                    title: "选择 codex 可执行文件",
                    message: "通常由 command -v codex 输出。"
                ), let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) {
                    store.settings.codexProfiles[index].executablePath = file.path
                }
            }

            SubscriptionEndEditor(profile: profile)

            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                warning(issue)
            }
        }
    }

    private var index: Int {
        store.settings.codexProfiles.firstIndex { $0.id == profile.id } ?? 0
    }

    @ViewBuilder
    private var refreshButton: some View {
        let targetID = QuotaEngine.codexTargetID(profile.id)
        Button {
            quota.refresh(targetID: targetID)
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(quota.isRefreshing || !profile.enabled)
        .help("刷新该配置档")
    }

    private var issues: [String] {
        var result: [String] = []
        let home = profile.homePath.trimmedWhitespace
        let executable = profile.executablePath.trimmedWhitespace

        if let duplicateOwner {
            result.append("与「\(CodexProfileIdentity.displayName(for: duplicateOwner))」使用同一 CODEX_HOME，已跳过查询")
        }
        if !home.isEmpty, CodexProfileIdentity.isReservedHome(home) {
            result.append("默认或活动 Codex 目录不可用于查询，请按 README 创建空目录")
        } else if !home.isEmpty, PathChecks.isAbsolute(home), !PathChecks.isDirectory(home) {
            result.append("目录不存在；请先在该目录完成官方 codex login")
        } else if !home.isEmpty, let issue = PathChecks.privateDirectoryIssue(home) {
            result.append(issue)
        }
        if !executable.isEmpty, !PathChecks.isExecutable(executable) {
            result.append("codex 可执行文件不可用")
        }
        return result
    }

    private func pathRow(
        title: String,
        keyPath: WritableKeyPath<CodexProfile, String>,
        placeholder: String,
        symbol: String,
        choose: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(placeholder, text: binding(keyPath))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Button(action: choose) {
                    Image(systemName: symbol)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("选择\(title)")
            }
        }
    }

    private func binding(_ keyPath: WritableKeyPath<CodexProfile, String>) -> Binding<String> {
        Binding(
            get: {
                store.settings.codexProfiles.first(where: { $0.id == profile.id })?[keyPath: keyPath] ?? ""
            },
            set: { value in
                guard let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) else {
                    return
                }
                store.settings.codexProfiles[index][keyPath: keyPath] = value
            }
        )
    }

    private func binding(_ keyPath: WritableKeyPath<CodexProfile, Bool>) -> Binding<Bool> {
        Binding(
            get: {
                store.settings.codexProfiles.first(where: { $0.id == profile.id })?[keyPath: keyPath] ?? true
            },
            set: { value in
                guard let index = store.settings.codexProfiles.firstIndex(where: { $0.id == profile.id }) else {
                    return
                }
                store.settings.codexProfiles[index][keyPath: keyPath] = value
            }
        )
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8))
                .foregroundStyle(Theme.warning)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 9))
                .foregroundStyle(Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Antigravity rows

private struct AntigravityCLIRow: View {
    let account: AntigravityCLIAccount

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("实时账号")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                TextField("账号昵称（仅本地显示，不代表已验证的登录邮箱）", text: labelBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))

                Toggle("", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()

                Button {
                    quota.refresh(targetID: "antigravity")
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(quota.isRefreshing || !account.enabled)
                .help("刷新当前 CLI 额度")

                Button {
                    model.unbindAntigravityCLI()
                } label: {
                    Text("解除")
                        .font(.system(size: 9))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("解除当前 CLI 绑定；不会登出或修改 agy 配置")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("agy 可执行文件（绝对路径）")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("/opt/homebrew/bin/agy", text: pathBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    Button {
                        if let file = LocalFilePicker.file(
                            title: "选择官方 agy 可执行文件",
                            message: "只绑定官方 CLI。"
                        ) {
                            store.settings.antigravityCLI?.executablePath = file.path
                        }
                    } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("共享本机登录：agy usage --json 不包含登录身份字段，因此昵称只是本地标签。应用不修改 statusLine、不模拟第二个登录、不接触 agy 凭据。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !account.trimmedExecutable.isEmpty, !PathChecks.isAbsolute(account.trimmedExecutable) {
                Text("agy 路径必须是绝对路径")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
            } else if !account.trimmedExecutable.isEmpty, !PathChecks.isExecutable(account.trimmedExecutable) {
                Text("agy 不可执行")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
            }
        }
    }

    private var labelBinding: Binding<String> {
        Binding(
            get: { store.settings.antigravityCLI?.label ?? "" },
            set: { store.settings.antigravityCLI?.label = $0 }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { store.settings.antigravityCLI?.enabled ?? true },
            set: { store.settings.antigravityCLI?.enabled = $0 }
        )
    }

    private var pathBinding: Binding<String> {
        Binding(
            get: { store.settings.antigravityCLI?.executablePath ?? "" },
            set: { store.settings.antigravityCLI?.executablePath = $0 }
        )
    }
}

private struct AntigravitySnapshotRow: View {
    let snapshot: AntigravitySnapshot

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusPill(text: "离线", tint: .secondary)
                TextField("快照名称", text: labelBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Toggle("", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                Button {
                    model.removeAntigravitySnapshot(id: snapshot.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除快照记录")
            }

            Text(timingLine)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(snapshot.filePath ?? snapshot.sourceDescription)

            HStack(spacing: 10) {
                ForEach(Array(snapshot.windows.prefix(3).enumerated()), id: \.offset) { _, window in
                    HStack(spacing: 3) {
                        Text(window.label)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(window.remainingPercent.map(Display.percent) ?? window.remainingText ?? "—")
                            .font(.system(size: 9, weight: .medium, design: .rounded))
                            .monospacedDigit()
                    }
                }
                if snapshot.windows.count > 3 {
                    Text("另 \(snapshot.windows.count - 3) 项")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
        }
        .padding(.vertical, 2)
    }

    private var timingLine: String {
        var parts = ["采集 \(Display.dateTime(snapshot.capturedAt))"]
        if let fileUpdatedAt = snapshot.fileUpdatedAt {
            parts.append("文件更新 \(Display.dateTime(fileUpdatedAt))")
        }
        parts.append(snapshot.sourceDescription)
        return parts.joined(separator: "  ·  ")
    }

    private var labelBinding: Binding<String> {
        Binding(
            get: {
                store.settings.antigravitySnapshots.first(where: { $0.id == snapshot.id })?.label ?? ""
            },
            set: { value in
                guard let index = store.settings.antigravitySnapshots.firstIndex(where: { $0.id == snapshot.id }) else {
                    return
                }
                store.settings.antigravitySnapshots[index].label = value
            }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: {
                store.settings.antigravitySnapshots.first(where: { $0.id == snapshot.id })?.enabled ?? true
            },
            set: { value in
                guard let index = store.settings.antigravitySnapshots.firstIndex(where: { $0.id == snapshot.id }) else {
                    return
                }
                store.settings.antigravitySnapshots[index].enabled = value
            }
        )
    }
}

// MARK: - OpenCode row

private struct OpenCodeAccountRow: View {
    let account: OpenCodeGoAccount

    @EnvironmentObject private var store: SettingsStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var quota: QuotaEngine

    @State private var keyDraft = ""
    @State private var message: String?
    @State private var isUnlocking = false
    @State private var replacementCandidates: [LocalAccountCandidate] = []
    @State private var replacementSourceName = ""
    @State private var showReplacementPicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("账号名称", text: labelBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))

                Toggle("", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help("停用后不显示额度、不发起请求")

                Button {
                    quota.refresh(targetID: QuotaEngine.openCodeTargetID(account.id))
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(quota.isRefreshing || !account.enabled)
                .help("刷新该账号")

                Button {
                    removeAccount()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除账号及其自己的钥匙串项")
            }

            HStack(spacing: 5) {
                Circle()
                    .fill(statusTint)
                    .frame(width: 6, height: 6)
                Text(statusText)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                Text("· \(account.keySource.kindTitle)")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Spacer()
            }

            switch account.keySource {
            case let .keychain(reference):
                HStack(spacing: 6) {
                    SecureField("更新该账号的 API Key", text: $keyDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10, design: .monospaced))
                    Button("保存") {
                        saveKey()
                    }
                    .font(.system(size: 10))
                    .disabled(keyDraft.trimmedWhitespace.isEmpty)
                    if model.keyStatus(for: account).isSaved {
                        Button("清除") {
                            clearKey()
                        }
                        .font(.system(size: 10))
                    }
                }
                if model.keyStatus(for: account) != .notSaved,
                   model.keyAccess(for: account) != .cached {
                    HStack(spacing: 6) {
                        Button {
                            unlockKey()
                        } label: {
                            Label(unlockButtonTitle, systemImage: "lock.open")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.borderless)
                        .disabled(isUnlocking)
                        if isUnlocking {
                            ProgressView().controlSize(.mini)
                            Text("等待系统授权…")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Text("自动刷新不会弹窗。系统要求授权时，可在这里解锁；本次运行内会复用授权结果。")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if reference == KeychainStore.legacyReference {
                    Text("这是 v1 遗留的固定钥匙串项；迁移只把它记录为一个账号，未读取、未复制、未删除它。")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            case let .file(path):
                HStack(spacing: 6) {
                    Text(account.sourceDescription)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(AccountLabels.abbreviatedPath(path, limit: 96))
                    Spacer()
                    Button(account.credentialID == nil ? "更换文件" : "更换记录") {
                        chooseFile()
                    }
                    .font(.system(size: 10))
                }
            }

            if let message {
                Text(message)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $showReplacementPicker) {
            OpenCodeCandidateSheet(
                title: "选择「\(replacementSourceName)」中的账号",
                candidates: replacementCandidates,
                onCancel: { showReplacementPicker = false },
                onPick: { candidate in
                    showReplacementPicker = false
                    replaceSource(with: candidate)
                }
            )
        }
    }

    private var statusText: String {
        switch account.keySource {
        case .keychain:
            switch model.keyStatus(for: account) {
            case .notChecked:
                return "尚未读取钥匙串"
            case .saved:
                switch model.keyAccess(for: account) {
                case .cached:
                    return "钥匙串已保存 · 已授权"
                case .unlockRequired:
                    return "钥匙串已保存 · 待解锁"
                case .notCached, .notKeychain:
                    return "钥匙串已保存"
                }
            case .notSaved:
                return "尚未保存 Key"
            case let .accessDenied(status):
                return "钥匙串访问被拒绝或已取消（\(status)）"
            case let .unreadable(status):
                return "无法读取钥匙串（错误码 \(status)）"
            }
        case .file:
            switch model.keyStatus(for: account) {
            case .saved:
                return account.credentialID == nil ? "auth 文件已绑定" : "数据库记录已绑定"
            case .notChecked:
                return "尚未校验绑定来源"
            case .notSaved:
                return "绑定来源不可用"
            case .accessDenied, .unreadable:
                return "需要重新选择具体记录（不会改读活动 Key）"
            }
        }
    }

    private var statusTint: Color {
        switch account.keySource {
        case .keychain:
            switch model.keyStatus(for: account) {
            case .saved:
                return Theme.success
            case .accessDenied, .unreadable:
                return Theme.warning
            case .notChecked, .notSaved:
                return Color.secondary.opacity(0.5)
            }
        case .file:
            switch model.keyStatus(for: account) {
            case .saved:
                return Theme.success
            case .accessDenied, .unreadable:
                return Theme.warning
            case .notChecked, .notSaved:
                return Color.secondary.opacity(0.5)
            }
        }
    }

    private var labelBinding: Binding<String> {
        Binding(
            get: { store.settings.openCodeGoAccounts.first(where: { $0.id == account.id })?.label ?? "" },
            set: { value in
                guard let index = store.settings.openCodeGoAccounts.firstIndex(where: { $0.id == account.id }) else {
                    return
                }
                store.settings.openCodeGoAccounts[index].label = value
            }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { store.settings.openCodeGoAccounts.first(where: { $0.id == account.id })?.enabled ?? true },
            set: { value in
                guard let index = store.settings.openCodeGoAccounts.firstIndex(where: { $0.id == account.id }) else {
                    return
                }
                store.settings.openCodeGoAccounts[index].enabled = value
            }
        )
    }

    private var unlockButtonTitle: String {
        if case .unlockRequired = model.keyAccess(for: account) {
            return "解锁读取"
        }
        return "读取并缓存"
    }

    private func unlockKey() {
        guard !isUnlocking else { return }
        isUnlocking = true
        message = nil
        Task { @MainActor in
            defer { isUnlocking = false }
            do {
                try await model.unlockOpenCodeKey(accountID: account.id)
                message = "已读取该账号的 Key；本次运行内刷新不再询问"
            } catch {
                message = KeychainStore.message(for: error)
            }
        }
    }

    private func saveKey() {
        do {
            try model.saveOpenCodeKey(accountID: account.id, key: keyDraft)
            keyDraft = ""
            message = "已写入钥匙串"
        } catch {
            message = KeychainStore.message(for: error)
        }
    }

    private func clearKey() {
        do {
            try model.clearOpenCodeKey(accountID: account.id)
            keyDraft = ""
            message = "已清除"
        } catch {
            message = KeychainStore.message(for: error)
        }
    }

    private func removeAccount() {
        do {
            try model.removeOpenCodeAccount(id: account.id)
        } catch {
            message = KeychainStore.message(for: error)
        }
    }

    private func chooseFile() {
        guard let file = LocalFilePicker.file(
            title: account.credentialID == nil ? "选择该账号的 OpenCode auth 文件" : "选择 OpenCode 数据库",
            message: "新来源会替换当前绑定；只有校验成功后才会改动，失败时保留原绑定。"
        ) else { return }
        message = nil
        Task { @MainActor in
            if AccountCredentials.isCredentialDatabase(atPath: file.path) {
                let candidates = await model.discoveredOpenCodeCandidates(for: file)
                if candidates.count > 1 {
                    replacementSourceName = file.lastPathComponent
                    replacementCandidates = candidates
                    showReplacementPicker = true
                } else if let candidate = candidates.first {
                    replaceSource(with: candidate)
                } else {
                    message = "未能在该数据库中找到具体账号；请先在上方扫描，或选择官方数据目录中的 opencode.db。"
                }
            } else {
                do {
                    try model.updateOpenCodeAccountSource(
                        accountID: account.id,
                        fileURL: file,
                        credentialID: nil
                    )
                    message = "已更换 auth 文件"
                } catch {
                    message = message(for: error)
                }
            }
        }
    }

    private func replaceSource(with candidate: LocalAccountCandidate) {
        do {
            try model.updateOpenCodeAccountSource(
                accountID: account.id,
                fileURL: candidate.sourceURL,
                credentialID: candidate.credentialID
            )
            message = "已更换为「\(candidate.label)」"
        } catch {
            message = message(for: error)
        }
    }

    private func message(for error: Error) -> String {
        if let accountError = error as? AccountActionError {
            return accountError.message
        }
        return "更换来源失败；原绑定已保留"
    }
}

// MARK: - OpenCode candidate picker

private struct OpenCodeCandidateSheet: View {
    let title: String
    let candidates: [LocalAccountCandidate]
    let onCancel: () -> Void
    let onPick: (LocalAccountCandidate) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text("只列出账号行标识与名称；在你选中一行并点击绑定前，不会读取任何 Key。")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                ForEach(candidates) { candidate in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.label)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            Text(detail(for: candidate))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("绑定") {
                            onPick(candidate)
                        }
                        .font(.system(size: 10))
                    }
                    .padding(.vertical, 7)
                    if candidate.id != candidates.last?.id {
                        Divider().opacity(0.4)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 430)
    }

    private func detail(for candidate: LocalAccountCandidate) -> String {
        if let credentialID = candidate.credentialID, !credentialID.isEmpty {
            return "记录 \(AccountLabels.shortIdentifier(credentialID, limit: 18))"
        }
        return candidate.sourceURL.lastPathComponent
    }
}

// MARK: - Usage source editor

private struct UsageSourceEditor: View {
    let source: UsageSource
    let note: String?

    @EnvironmentObject private var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: enabledBinding) {
                Text(source.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .toggleStyle(.switch)

            TextField(
                source.suggestedPath.isEmpty ? "绝对路径" : source.suggestedPath,
                text: pathBinding
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 10, design: .monospaced))

            Text(source.hint)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)

            if let note {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(Theme.warning)
                    Text(note)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.warning)
                }
            }
        }
    }

    private var setting: UsageSourceSetting {
        store.settings.usageSetting(for: source)
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { setting.enabled },
            set: { value in
                var updated = setting
                updated.enabled = value
                store.settings.setUsageSetting(updated, for: source)
            }
        )
    }

    private var pathBinding: Binding<String> {
        Binding(
            get: { setting.path },
            set: { value in
                var updated = setting
                updated.path = value
                store.settings.setUsageSetting(updated, for: source)
            }
        )
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let subtitle: String?
    private let content: Content

    init(title: String, subtitle: String?, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Card {
                content
            }
        }
    }
}

// MARK: - File picker

private enum LocalFilePicker {
    static func directory(title: String, message: String) -> URL? {
        let panel = basePanel(title: title, message: message)
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func file(title: String, message: String) -> URL? {
        let panel = basePanel(title: title, message: message)
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func files(title: String, message: String, allowsMultiple: Bool) -> [URL] {
        let panel = basePanel(title: title, message: message)
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = allowsMultiple
        return panel.runModal() == .OK ? panel.urls : []
    }

    private static func basePanel(title: String, message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "选择"
        panel.showsHiddenFiles = false
        panel.treatsFilePackagesAsDirectories = false
        return panel
    }
}
