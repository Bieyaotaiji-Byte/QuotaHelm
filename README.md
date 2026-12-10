# QuotaHelm

macOS 菜单栏小工具：一个原生 `NSStatusItem`，一个懒加载的 SwiftUI popover，两个视图——**额度**与**用量**。中文界面、跟随系统深浅色，可滚动，点击面板外或按 Esc 关闭，设置窗口和退出入口都在。

- 无外部依赖，SwiftPM 5.9 manifest，macOS 13+，Swift 5 语言模式。
- 本机保存配置与用量统计；额度通过对应服务的接口查询。
- 打包产物固定为 `dist/QuotaHelm.app`，ad-hoc 签名，不安装到 `/Applications`，不改系统设置。

```
Sources/
  QuotaCore/   Codex、Antigravity 和 OpenCode Go 的额度读取
  UsageCore/   本地用量导入与 SQLite 汇总
  AICopilot/   菜单栏 App、视图、设置、Keychain、缓存
scripts/
  build-app.sh 生成 dist/QuotaHelm.app
```

## 构建与运行

macOS 安装包可从 [GitHub Releases](https://github.com/Bieyaotaiji-Byte/QuotaHelm/releases) 下载。解压后退出旧版，将新 `QuotaHelm.app` 放回原来的安装位置再启动。

要求：macOS 13+、Command Line Tools（`swiftc`、`codesign`、`plutil`）。

```bash
./scripts/build-app.sh
open "dist/QuotaHelm.app"
```

脚本会优先执行 `swift build -c release`。某些 Command Line Tools 安装的 SwiftPM manifest 库损坏（本机即如此：`libPackageDescription.dylib` 缺少导出的 `Package` 类），此时脚本会改用同一份源码直接跑 `swiftc -O`，产物等价。也可强制直接构建：

```bash
AICOPILOT_BUILD_DIRECT=1 ./scripts/build-app.sh
```

发行时可为 `AICOPILOT_SIGNING_IDENTITY` 指定本机已有的 Developer ID Application 签名标识。用同一签名团队和 bundle ID 构建，有助于系统在升级时识别同一个应用及其钥匙串授权。

脚本做这些事：

1. 编译两个 core 模块与 `AICopilot`；
2. 组装 `QuotaHelm.app/Contents/{MacOS,Resources}` 与 `Info.plist`，`LSUIElement=true`；
3. `plutil -lint`；
4. ad-hoc `codesign`，并执行 `codesign --verify --strict --deep`；
5. 若项目位于 iCloud/File Provider 目录，给构建产物打上 `com.apple.fileprovider.ignore#P`，避免系统反复写入 `FinderInfo` 导致严格验签失败；
6. 只覆盖 `dist/QuotaHelm.app`，不安装到全局。

开发期也可以 `swift build`（工具链正常时），但正式验收以脚本产物为准。运行日志可看：

```bash
"dist/QuotaHelm.app/Contents/MacOS/AICopilot"
```

## 测试

账户层测试在 `Tests/AICopilotTests`，`Package.swift` 已注册 `AICopilotTests` target，并给 app executable 与测试 target 链接系统 `sqlite3`（app 的本地账号发现直接使用 SQLite3）。工具链正常时运行：

```bash
swift test --filter AICopilotTests
```

测试只使用 `/private/tmp` 合成文件、内存 `UserDefaults` 和注入的凭据读取器：不读取真实账号、Keychain、日志或网络。当前这台机器仍需用隔离的 `swiftc` 临时构建验证（见「已知环境问题」），不会在项目里留下测试桩。

## 菜单栏交互

- 左键图标：打开/关闭面板。
- 右键图标：打开面板、设置、检查更新、退出。固定额度窗口后，可在这里切回最低剩余额度。
- 面板内：右上角刷新和设置，底部退出。额度按服务分组，每个账号一行，点按账号查看全部窗口及详情。
- 点击面板外或按 Esc 关闭。按 ⌘R 刷新当前页，按 ⌘, 打开设置。
- 菜单栏默认显示有效额度窗口中的最低剩余百分比。可在账号详情固定指定窗口；读数过期或窗口不可用时，菜单栏会显示「—」。应用启动后会在后台自动刷新额度。
- 额度曲线由成功刷新产生。已观测数据、均匀预算参考和耗尽估算各有标识；样本不足时仅显示已有读数。可在「刷新策略」清除本地额度缓存和历史。

## 启动与更新

- 「设置 → 启动与更新 → 开机自启动」通过 macOS 登录项管理，在你登录 macOS 后启动 QuotaHelm。系统要求批准时，可从设置页进入「登录项」；关闭此开关会注销该登录项。
- 自动检查更新默认开启，应用运行时约每 24 小时匿名查询一次本项目的 GitHub Releases。可在同一设置区关闭自动检查，或随时手动检查。检测到新版时，面板底部会显示下载入口，由你在发布页下载并替换应用。
- 检查比较应用版本和公开发布的版本号，也包含带 Apple Silicon 安装包的 GitHub 预览版。

## 额度来源

### Codex：独立 `CODEX_HOME`

本应用**不直接读取 auth.json，不复制 config.toml，不切换、不复制任何凭据**。每次查询只启动官方 `codex` CLI 的 `app-server`，并把 `CODEX_HOME` 指向配置档目录；凭据的读取和续期由官方 CLI 在它自己的目录内完成。core 在启动前只做目录安全检查（是否为默认/活动目录、是否属于当前用户且为 0700、是否包含用户配置），不会执行其中的插件、MCP 或钩子。

为避免查询动作顺带启动用户已有的插件、MCP server 或钩子，QuotaCore 会在启动 CLI 前拒绝：

- 默认 `~/.codex`；
- 当前环境的活动 `CODEX_HOME`（包括解析符号链接后的同一目录）；
- 不属于当前用户、或权限不是 `0700` 的目录；
- 含用户配置（如插件、MCP、钩子）的目录。

因此请从**空目录**开始登录，不要复制 `~/.codex`。目录必须由你本人创建并归当前用户所有；查询只接受权限为 **0700** 的专用目录：

```bash
(umask 077; mkdir -p "$HOME/.aicopilot/codex-work")
# 只在你确认该目录属于自己后，必要时手动修正已有目录：
chmod 700 "$HOME/.aicopilot/codex-work"
CODEX_HOME="$HOME/.aicopilot/codex-work" codex login
```

应用对登录目录**只做只读验证**：不会创建目录、不会 chmod、不会修复或复制凭据。首次查询也不会替用户创建或改权限；目录不存在、不属于当前用户或权限不是 0700 时，界面会提示先手动创建/修正。不要把这个操作做成自动流程。

然后在「设置 → Codex 登录配置」填写：

- 名称：任意，例如「工作账号」；
- `CODEX_HOME`：`/Users/you/.aicopilot/codex-work`；
- `codex` 可执行文件：`command -v codex` 输出的绝对路径，例如 `/opt/homebrew/bin/codex`。

多个账号就重复以上步骤，每个账号一个独立目录和一张配置档卡片。应用会先做 `standardizedFileURL` + `resolvingSymlinksInPath` 比较，再按符号链接解析后的路径拒绝重复目录；重复卡片会被跳过，不会出现两个卡片轮流显示同一账号。配置档之间不会自动切换。

官方 CLI 在它自己的隔离目录里会读取并可能正常续期它持有的登录凭据；这是 CLI 的行为，本应用不接触这些文件，也不把凭据写入缓存。

版本更新、登出、目录被移动或权限改变后，额度卡会显示「登录已失效」「目录不符合隔离要求」等状态；按上面的说明重新登录/修正目录即可。

在额度面板点开 Codex 账号，可以查看官方接口返回的可用重置次数和每次机会的过期时间。普通额度窗口的刷新时间单独显示。接口只返回次数时，详情会标明未提供过期明细。本应用只读取这些信息。

Codex 账号列表和详情显示官方 app-server 返回的 ChatGPT 订阅档位。详情同时显示在设置里逐账号记录的订阅到期日，并提供官方账单入口。到期日由用户从账单核对后录入，额度窗口和重置机会仍显示各自的重置及失效时间。

### Antigravity

- 安装并使用官方 Antigravity CLI，版本 **1.5.22+**。
- 先在终端完成该 CLI 的登录；应用查询的是**当前 CLI 已登录会话**，不管理登录。
- 官方文档确认 Antigravity 的多账号共享同一份本机登录，因此实时卡片**只保留一个** `agy` 可执行文件。发现扫描只检查已知安装位置的可执行文件元数据，不读取登录凭据，也不执行 CLI。
- 在设置中填写或选择 `agy` 的绝对路径（例如 `/opt/homebrew/bin/agy`）；其他历史读数以离线快照保存。
- 查询命令为 `agy usage --json`；版本低于要求或输出无法识别时会显示错误，不伪造数字。
- 「保存当前卡片为快照」必须手动点击，采集时间取卡片上一次真实获取时间；文件 mtime 只标记为「文件更新」。
- 「从 `agy usage --json` 导入」只解析你明确选择的 JSON；快照不联网、不后台刷新，卡片标题带采集时间，多个快照不会轮流冒充当前账号。

```bash
agy --version
agy usage --json
```

### OpenCode Go

- 在设置里用 `SecureField` 录入 API Key，保存到 **Security.framework Keychain**；固定 service + 稳定 UUID 账户。
- 也可以显式绑定本机已有来源：
  - legacy `auth.json`：来源身份是规范化文件路径；
  - OpenCode V2 `opencode.db`：来源身份是**规范化路径 + 具体 credential 记录 ID**。同一个数据库里的多个 Go 账号会分别出现在发现列表和额度面板中，不会合并。
- 发现扫描只列出账号名称与记录标识，不读取 Key。只有你在发现列表、手动数据库选择器或「绑定」按钮中明确选定一个具体记录后，应用才读取该记录一次做校验；之后只在额度请求时读取。
- 旧版只保存了「整个数据库」而没有记录 ID 的配置会**失败关闭**，不会改读数据库当前 `active` 记录；重新选择具体账号即可修复。legacy JSON 没有记录 ID，仍按过去的文件路径格式兼容。
- 更新或删除某个记录后，旧绑定也会失败关闭并提示重新选择；不会静默切换 Key、不会把另一个账号的数字写到这张卡上。
- 查询在运行时调用官方 OpenCode Go 额度接口。自动刷新静默读取钥匙串；若系统要求授权，可在设置里对该账号点按「解锁读取」。已读取的 Key 只在本次进程内复用，保存、清除或更换绑定会让旧值失效。
- 写入或清除 Keychain Key 成功后都会轮换该账号的随机非秘密 generation；V2 数据库记录账号的缓存身份来自「路径 + 记录 ID」的 SHA256，不使用数据库整体 mtime，因此别的账号写入不会让本账号缓存失效；legacy `auth.json` 仍按文件自身身份（设备/inode/大小/mtime）失效。
- 状态文案区分「未保存」「来源记录已不可用」「钥匙串访问被拒绝/交互取消」和真正的 HTTP 401；只有服务端返回 401 时才显示 Key 无效/已撤销。
- 多账号的缓存键、失败退避和在途请求彼此独立，一个账号失败不会把另一个账号置为退避。
- 余额/账单入口（浏览器打开）：<https://opencode.ai/docs/console/billing/>

发现列表是主路径；也可以点「从数据库选择具体账号」手动选择 `…/opencode/opencode.db`，应用会列出其中的具体记录供你挑选。不会按 `active` 标记自动选择。若用 `OPENCODE_DB` 指向自定义文件名或位置，直接在选择器中选中该数据库文件即可；应用只读取 `opencode-go` 的账号元数据，绑定具体记录后才读 Key。

本应用不附带任何示例 Key，也不会用假数据填满界面。

## 额度面板怎么读

首屏上方显示固定的额度窗口，未固定时显示当前剩余最低的窗口。下方按服务列出账号、当前窗口余量和需要处理的状态。点击账号详情可以查看：

- 来源与配置档名称；
- 每个额度组的窗口名（Codex 的 pool/slot、Antigravity 的 group/window、OpenCode 的 rolling/weekly/monthly）；
- 剩余百分比（有百分比时画进度条）或剩余计数；
- 重置时间（相对时间，悬停看绝对时间）；
- 获取时间；
- 状态：未配置、刷新中、错误、无数据、已过期、已更新。

刷新策略：

- 启动时先显示本地缓存，后台刷新只查询已启用的额度来源；
- 按设置间隔自动刷新，也可在面板中手动刷新；
- 同一时刻最多一个额度请求（串行），连续点击刷新会合并；
- 失败按 30 秒起指数退避，最长 15 分钟；手动刷新可以跳过普通退避，但 429 的 `Retry-After` 对手动刷新同样生效；
- 429 的自动退避取服务端 `Retry-After` 与指数退避的较大值；
- 同一配置的临时失败不会清空上一份缓存，卡片会同时显示旧数据和错误状态；
- 同一配置档 UUID 下修改 `CODEX_HOME`/可执行文件、删除配置档、更新或移除 OpenCode Key、更换 OpenCode 文件/数据库记录、清空缓存时，旧数字和旧请求结果立即失效；在途请求即使晚到也不能写回当前状态或持久缓存。OpenCode 记录被删除时请求失败关闭，不会改读数据库的 active 记录。

额度缓存只写入数字、时间、来源/分组标签、Codex 订阅档位、配置档 UUID 和非秘密配置身份（`~/Library/Application Support/AI Copilot/quota-cache.json`，目录名沿用旧版 `AI Copilot` 以兼容已有缓存，权限 0600），不含 Key、token、账号、原始路径或命令输出。Codex 的身份是规范化 `CODEX_HOME` + 可执行文件的 SHA256；Keychain OpenCode 账号只保存随机生成的配置 generation；V2 数据库账号保存「规范化路径 + 记录 ID」的 SHA256，legacy `auth.json` 保存文件自身身份，均不派生、哈希或保存 Key 本身。旧版没有 identity 的缓存会在加载时直接失效。

## 用量面板

在「用量」页点击「自动配置」可发现标准路径中的受支持来源。已有路径和明确停用的来源会保留。也可在「设置 → 用量来源」指定一个已有的绝对路径。用量只读取已启用的本机文件。

| 来源 | 期望输入 |
| --- | --- |
| Codex | 会话目录，常见为 `~/.codex/sessions` |
| OpenCode | 含 `opencode*.db` 的目录，或单个本机会话数据库 |
| Antigravity | 常见为 `~/.gemini/antigravity`，也可选对应的 CLI 数据目录或受支持的本机会话文件 |
| DSH | 常见为 `~/.dsh/sessions`，支持 `.jsonl` 和 `.jsonl.zst` |
| DSH Next | 独立的 DSH Next 会话目录。共用 DSH 目录时只需配置一次 |

面板行为：

- 「用量」页可见时按需增量同步，同一来源 5 分钟内不重复自动扫描。也可手动扫描。
- 总览和来源页都提供近 30 天的本地用量日历。日期格同时给出数值和色阶，可切换请求、输入、输出或缓存，点选日期查看当天的来源和模型明细。
- 扫描与汇总绑定当时已启用来源及其规范化路径。启用项、来源或路径一变，旧合计、错误、已扫描标记和 5 分钟 TTL 会立即清空；下次进入「用量」立即重扫。旧扫描或旧时间范围查询即使晚到也不会写回。
- 替换扫描只会在旧扫描真正结束后启动，避免两个刷新同时改写 core 的 active roots。
- 「总览」显示本机请求与 token 汇总。从来源菜单查看单个来源的热力图和模型明细。数字按 `K`、`M`、`B`、`T`、`P`、`E` 缩写，悬停可查看精确值。
- DSH 和 DSH Next 按会话请求标识去重。DeepSeek 和 OpenCode Go 可按服务展开，显示各客户端的用量，这些请求已计入总览。
- 启用 OpenCode 或 Antigravity 时，可从本机标准位置的 CC Switch 用量库补充对应客户端的会话记录。只读查询按 OpenCode 消息或 Antigravity 会话步骤对齐，同一请求优先使用原生记录。没有可对齐身份的代理行不进入统计。
- 本机 OpenCode 会话外，可在「OpenCode 工作区用量」按有权限的 Key 调取 7／30／90 天官方报表，日期采用 UTC。工作区报表无法按请求与本机日志核对，因此独立显示。
- 时间范围：今日 / 最近 7 天 / 最近 30 天。
- 每个供应商 × 模型显示：请求（回合）数、input、output、cache、reasoning tokens。
- 速度只在记录带可靠墙钟时长时计算，显示 `tok/s`、样本数和口径；无可靠时长显示「不计算」，不用 TTFT 冒充速度。
- 汇总卡显示所选来源的合计；若部分记录缺少 cache/reasoning 字段，显示「部分缺失」而不是把它当成 0。
- 状态区分：
  - **不可用**：未开启来源，或路径不存在/不合规；
  - **部分数据**：`UsageStore.refresh` 抛 `partialRefresh`，仍展示已成功导入的数据，并列出一部分失败位置；
  - **无数据**：来源读取成功，但所选时间范围没有记录。
- 用量索引放在 `~/Library/Application Support/AI Copilot/UsageCache/usage-core.sqlite3`（目录名同样沿用旧版，以保留已有数据），只含导入统计，不含原始日志副本。
- 读取 DSH 压缩会话需本机具备 `libzstd`，例如通过 `brew install zstd` 安装。未压缩会话直接可读。

## 隐私与边界

- 后台按设置刷新额度和检查应用版本。GitHub 版本查询使用公开发布元数据，用量统计及日志内容留在本机。
- 只有你点击「发现本机账号」时才会扫描：V2 `opencode.db` 以只读方式读取账号元数据（`id` / `label` / `type`），绑定前不会抽出 Key；旧 `auth.json` 在发现阶段只做 `stat`，不解包、不读内容。Codex 的 `auth.json` 始终只做元数据检查，不解析、不复制。
- 自动发现只认明确属于 `opencode-go`、且值类型为 API Key 的记录，不读取通用 `opencode` integration 的 OAuth/Zen 凭据。官方现行 OpenCode Go 文档使用 Console 登录，但通用 integration 里的 OAuth/Zen 不能证明每条都可用于 Go；若本机只有 Console 登录，设置页会提示添加符合 Go 要求的个人/服务帐户 Key，然后重新扫描。
- `OPENCODE_DB` 指向自定义位置时，应用不会自动扫描该路径；用「从数据库选择具体账号」直接选择该数据库文件即可，仍然只在你选中具体记录后才读取 Key。
- 额度缓存只含数字、时间、标签、Codex 订阅档位、配置档 UUID 和非秘密身份；额度缓存不写 Codex 原始路径；OpenCode Key 不哈希、不落盘，Keychain 账号存 Keychain，文件/数据库账号只在请求时读取所选记录。
- 界面不会生成示例额度或示例用量；拿不到就显示「未配置 / 错误 / 无数据 / 部分数据」。
- ad-hoc 签名重建后，macOS 可能要求再次授权对应的钥匙串项。后台刷新不会触发系统弹窗，可按需在设置中授权。
- 本机验收未使用真实账号发起额度查询，也未读取真实用户日志或真实 Keychain。账户层测试只用 `/private/tmp` 合成文件、内存 `UserDefaults` 和注入的凭据读取器，覆盖 v1 设置迁移、同一数据库两个 Go 记录、删除一个记录不串号、记录变更失败关闭和 Antigravity 快照；详见 `Tests/AICopilotTests/AccountScenarios.swift`。真实账号返回值、不同 CLI 版本的 schema 变化仍需在用户机器上验证。core 的单元测试由独立 owner 维护。
- UsageCore 的 SQLite schema 适配可能随上游版本变化；遇到不支持的格式会显示部分/不可用，而不是猜测数据。

## 已知环境问题

- 本机 Command Line Tools 的 SwiftPM manifest 库损坏，`swift build` 会对任何包报 `Invalid manifest` / 链接错误；`scripts/build-app.sh` 已内置直接 `swiftc` 回退。换到正常的 Xcode/CLT 后 SwiftPM 路径会自动恢复。
- 项目位于 iCloud/File Provider 管理的目录时，系统会给 `.app` 目录写入 `FinderInfo`，导致 `codesign --verify --strict` 失败；脚本用 `com.apple.fileprovider.ignore#P` 标记构建产物解决，不会改用户其它文件。
