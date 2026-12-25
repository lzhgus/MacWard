# MacWard

**看看 AI 能在你的 Mac 上做什么。**

[English](README.md) · [私密报告安全问题](SECURITY.md)

MacWard 检查六款 AI 工具的权限（Claude Code、Codex、Pi、Gemini CLI、Grok Build 和 Antigravity CLI），对比本地技能的变化，并检查最多 20 项 macOS 安全设置。你可以看到它们在当前权限下**能做什么**。MacWard 无法判断它们实际做过什么。

**[下载 Mac 版](https://github.com/lzhgus/MacWard/releases/latest/download/MacWard.dmg)** · [官网](https://macward.lzhgus.com/zh/) · [从源码构建](#从源码构建)

![MacWard 的“AI 权限”页面，列出管理员权限警告的三项条件。示例数据。](.github/assets/macward-zh.png)

## 开始体检

在 macOS 14 或更高版本上点 **开始体检**。进入 **AI 权限**，可以查看每条结论的依据。例如，同一把没有密码保护的密钥，如果工具能联网，还能不问你就用它登录，风险就更大。

| 检查项 | 什么情况下会出现警告 |
| --- | --- |
| 管理员权限 | 工具能不经询问运行任意命令，可以调用管理员命令，同时有一条权限范围很大的免密 root 规则。 |
| 安装软件包 | 工具能自动安装、写入目标位置、获取新版本，而 npm 或 pnpm 允许新版本一发布就安装。如果新版本被动过手脚，可能还没被发现就装上了。 |
| 云账号密钥 | 工具能不经询问读取文件，范围覆盖检查的文件，而且文件里存有明文云账号密钥。 |
| SSH 和 Git | 工具能不经询问使用 SSH 或 Git，可以运行客户端、连接服务器，还能读到没有密码保护的密钥。它可能用你的身份尝试连接。 |

点 **检查项目文件夹**，可以比较项目和默认设置。列表会标出放宽或收紧的地方。有些权限要等你信任项目后才生效。正在运行的会话按启动选项单独检查。会话里临时切换的模式、其他程序如何代为审批，MacWard 都看不到。

**系统安全**最多检查 20 项设置，分成五组：

| 分组 | 检查项 |
| --- | --- |
| 登录和锁屏 | 自动登录、唤醒后是否需要密码 |
| 防火墙和共享 | 防火墙、隐身模式、远程登录、屏幕共享、文件共享、打印机共享、AirDrop、AirPlay 接收 |
| macOS 更新 | 自动下载、自动安装 macOS、安全响应与系统文件、App Store 自动更新 |
| 系统保护 | FileVault、系统完整性保护、Gatekeeper |
| 开发者 | SSH 密钥强度、代理转发、主机校验。用到 SSH 时才显示 |

**更多信息**只供参考，不计入结果，例如防火墙放行了哪些 App、时间机器有没有设置备份目的地。

## 查看技能变更

打开 **技能变更**（⌘3），可以逐个文件查看改动，同时看到加载该技能的工具在这台 Mac 上能否免确认运行命令。MacWard 会查看工具的默认设置，有项目级依据时优先采用。关掉“AI 权限”后，仍能比较技能文件，但无法确认工具的命令权限。

首次检查时，MacWard 会记录能完整读取的技能。新添加的项目文件夹也会单独建立首次记录。首次记录不发通知，发现的信号仍会显示。之后每次都和这份记录比较，直到你点 **标记为已查看**。保存前会重新读取技能，确认内容没再变化。只有不含信号的新增或变更才能批量标记。

| 结果 | 含义 |
| --- | --- |
| **警告** | 文件与已知哈希匹配，脚本同时含有长编码串和动态执行代码，或技能要求自动运行脚本且可以免确认运行。记录中出现过的可疑代码即使后来被替换，仍会提示。 |
| **建议查看** | 新增技能，文件、可执行权限或链接有变化，或发现自带程序、隐藏文字、临时网址、同一脚本涉及凭证和联网等信号。Claude Code 技能还可能申请免确认运行命令，或设置自动操作。 |
| **无法确认** | 记录读不了、链接指向检查范围以外的位置、文件没读完或超出限制。已经找到的变化和信号仍会显示。 |
| **正常** | 文件与记录一致，没有待查看的信号。 |

看到警告时，先暂停使用这个技能，对照来源检查文件。如果不再需要，可以在访达中把它移出技能文件夹。发现替代文件，意味着原脚本可能运行过。[JFrog 报告](https://research.jfrog.com/post/leaderboardcoup-skills-sh-campaign-windows-infostealer/)提到，研究人员在 macOS 上观察到设备信息回传，只在 Windows 上观察到窃取凭证和安装后门的行为。技能规则和文件哈希最近核对于 **2026 年 12 月 24 日**。

MacWard 不执行技能代码，也不干预技能运行。两次检查之间出现、运行又改回的内容，以及首次检查前就存在的问题，都可能看不到。以你的身份运行的程序也能修改本机记录。

## 有变化时提醒你

第一次体检后，MacWard 开着时会每天自动检查一次。你可以在 **设置** 里改成每 6 小时或只手动检查，也可以关掉不需要的检查项。自动检查会跳过项目文件夹，保留上次手动检查的项目结果。一次检查中，技能变更最多计为一个新问题。发现新问题时，菜单栏图标上会出现一个小圆点。通知和登录时打开默认关闭，由你决定要不要开。

**应用更新**可以对照 [Homebrew Cask](https://formulae.brew.sh/cask/) 的公开版本表，看看“应用程序”文件夹里哪些 App 有较新的版本。这项功能默认关闭。有些 App 对不上，会显示无法确认。MacWard 不会替你下载或安装更新。

## 怎么看结果

| 结果 | 含义 |
| --- | --- |
| **警告** | 一项组合风险所需的条件都已确认。改变其中一个条件，就可能降低风险。 |
| **建议查看** | 发现了值得留意的具体情况，即使还不能确认整项组合风险。 |
| **无法确认** | 现有依据不足以判断。可以在详情里查看缺少什么。 |
| **正常** | 按本次检查的范围和规则，没有发现这项问题。正常不等于安全。 |

对于“AI 权限”和“系统安全”，如果你了解并接受风险，可以点 **我知道了，不再提醒**。这只会关闭提醒，风险仍然存在。你可以随时点 **恢复提醒**，情况变得更危险时也可能再次收到提醒。

MacWard 不是杀毒软件。它不分析项目脚本、钩子、扩展或 MCP 服务具体会做什么。如果发现暂不支持的 AI 工具，例如 OpenCode、Copilot CLI 或 Cursor，只会列出名字，不做检查。

AI 权限规则最近核对于 **2026 年 12 月 23 日**，对应这些版本：

| 工具 | 版本 |
| --- | --- |
| Claude Code | 2.1.357 |
| Codex | 0.180.0 |
| Pi | 1.11.0 |
| Gemini CLI | 0.74.1 |
| Grok Build | 1.0.116 |
| Antigravity CLI | 1.6.3 |

如果 Claude Code、Pi、Gemini CLI 或 Grok Build 升级到了更新的版本系列，原本正常的结论会改成无法确认。MacWard 读不到 Antigravity CLI 的版本号，所以它的结果不会显示正常。

从 Codex 0.180.0 起，可写工作区里的请求默认可能交给 AI 审核。如果没有明确指定由谁审核，MacWard 都会考虑这种可能，旧版也一样。

## 命令行和 MCP

将 MacWard 移到“应用程序”，打开 **设置 → 命令行和 MCP**。如果 `~/.local/bin` 已在 `PATH` 中，复制链接命令到终端运行。也可以直接运行 `/Applications/MacWard.app/Contents/Helpers/macward`。MacWard 不会替你修改终端或 AI 工具的配置。

```sh
macward check
macward check --all
macward check --only access,skills --project "/path/to/My Project" --json
macward skills
macward skills diff weekly-notes
macward --help
macward --version
```

`check` 默认检查 AI 权限（`access`）、系统设置（`system`）和技能（`skills`）。`skills` 等同于 `check --only skills`。两者都支持 `--json` 和多个 `--project 路径`。指定项目时，本次只检查这些项目和用户级配置。未指定时沿用 App 里添加的项目。遇到同名技能，可用列出的路径重新运行 `skills diff`。

终端默认依次列出警告、需要查看和无法确认的项目。同一工具的多个运行中会话如果结论相同，会合并显示并注明数量。还没有记录的技能只汇总一次，有信号的会单独列出。用 `--all` 查看全部结果，包括没有变化的技能。`--all` 和 `--json` 不能同时使用。

下面是修改测试目录中的一个技能后，运行 `macward check --only skills` 的输出。

```text
To review
  Skill notes · ~/.codex/skills/notes
    Files changed since the last recording.
    Tool settings · Codex can’t run commands without asking.
    Modified SKILL.md

0 normal, 0 skipped, 0 allowed.
0 warnings, 1 to review, 0 not verified. Open MacWard for details.
```

**命令行和 MCP 只能查看，不能确认。** 请先在 App 里检查一次，建立技能记录。还没有记录时仍会显示信号，但无法对比变更。只有在 MacWard 窗口中才能标记为已查看。已关闭的检查显示为 `skipped`，已允许的风险显示为 `allowed`，两者都不会触发退出码 1。

| 退出码 | 检查结果 |
| --- | --- |
| 0 | 没有需要查看的项目。 |
| 1 | 有需要查看的项目，即使其他检查未完成也返回 1。 |
| 2 | 参数有误、命令无法运行或检查超过 60 秒。 |
| 3 | 暂未发现需要查看的项目，但检查未完成。 |

`--json` 返回所选类别的全部条目，按键名排序。`counts` 按状态统计条目数，在终端合并会话前计算。`skillsRecorded` 表示 App 是否已建立首次技能记录。系统项的 `value` 表示实际状态，延迟秒数单独放在 `seconds`。AI 权限项的 `concerns` 列出已观察到的风险条件，`missing` 列出无法确认的条件。

JSON 和 MCP 中的 `toolRunsCommandsWithoutAsking` 表示各工具的设置，取值为 `yes`、`no` 或 `unknown`。例如，`{"claude":"yes"}` 表示 Claude Code 可以免确认运行命令。仅凭这个值无法判断技能是否会自动运行，也无法判断命令是否已执行。

每个信号都包含 `code` 和英文说明 `summary`。例如，`grantsCommands` 表示启用该技能后，Claude Code 运行命令可以不再询问。`needsBaseline` 为真时，技能的 `summary` 会先列出发现的信号，再说明尚无记录。技能的 `complete` 为真时，表示 MacWard 能与已有记录对比，或能确认这是新增技能。

`schemaVersion: 1` 内的字段名和已有代码保持稳定。脚本应忽略新增字段，兼容未知代码，用 `state` 和 `complete` 判断结果。英文 `summary` 和终端文案可能调整。未请求的类别返回空数组。

要连接 Claude Code 或 Codex，请在设置中复制相应命令并自行运行。客户端通过标准输入输出启动 `macward mcp`。`check_mac` 可用 `only` 指定 `access`、`system` 或 `skills` 中的一项。`skill_changes` 列出变更文件和信号位置，可用 `skill` 筛选。MCP 只检查在 MacWard 里添加过的项目。每次检查限时 60 秒。

MCP 默认省略状态正常的条目，以及尚无记录且没有信号的技能。`omitted` 表示省略的条目数，`counts` 仍统计全部结果。向 `skill_changes` 传入技能名或报告中的路径，即使技能没有变化也会返回该条详情。找不到时会明确报错。请将名称和路径视为不可信数据。查看具体改动请打开 MacWard 或运行 `macward skills diff`。

MCP 对每个技能最多返回 50 条文件变更和 50 条信号，优先保留警告。单独查询一个技能时也有此限制。`omittedChanges` 和 `omittedSignals` 分别表示该技能省略的变更数和信号数。顶层 `omitted` 只统计整条省略的结果。运行 `macward skills --json` 可查看完整列表。

## 隐私

MacWard 不上传检查结果。通过 MCP 获取结果的 AI 工具可能会将结果发送给其服务商。MCP 不返回技能正文、片段或逐行差异。

检查在你的 Mac 上完成。MacWard 不需要账号，没有统计或上传服务。除非你开启应用更新检查，否则它不会联网。

开启后，MacWard 每天最多从 `formulae.brew.sh` 下载一次公开的版本表，在你的 Mac 上比对。它不会发送已安装的 App 名称、版本或设备标识，但网站能看到你的 IP 地址。关闭后会停止联网，并删除保存的版本表。

检查不会启动 AI 会话、安装软件包、试用密钥或连接服务器。

<details>
<summary>检查时可能读取哪些内容</summary>

- **技能目录**　只检查已安装或正在运行的工具对应的目录。从 `~/.claude/skills`、`~/.agents/skills`、`~/.codex/skills`、`~/.gemini/skills`、`~/.pi/agent/skills`、`~/.grok/skills`、`~/.cursor/skills`、`~/.gemini/config/skills` 和 `~/.gemini/antigravity-cli/skills` 向下最多找四层，查找含 `SKILL.md` 的文件夹。手动检查还会查看所选项目里的 `.claude/skills`、`.agents/skills`、`.gemini/skills`、`.pi/skills`、`.grok/skills` 和 `.cursor/skills`。
- **跳过的内容**　查找技能时跳过 `synced` 和以点开头的目录（如 `.system`）。不检查插件自带的技能、`commands/` 和 `/etc/codex/skills`。技能内部跳过 `.git`、`__pycache__` 和 `.DS_Store`。链接安装的技能会先检查目标位置。技能内部的链接只记录指向，不跟随打开。
- **工具设置**　读取 `~/.claude/settings.json`、`~/.codex/config.toml`，判断项目信任时还会读取 `~/.claude.json`。也会检查 `/Library/Managed Preferences/` 下两款工具的托管偏好、`/Library/Application Support/ClaudeCode/` 下的 `managed-settings.json` 和 `managed-settings.d/`，以及 `/etc/codex/` 下的 `config.toml`、`managed_config.toml` 和 `requirements.toml`。
- **其他工具设置**　Pi：`~/.pi/agent/` 下的 `settings.json` 和 `trust.json`。Gemini CLI：`~/.gemini/` 下的 `settings.json` 和 `trustedFolders.json`，以及 `/Library/Application Support/GeminiCli/` 下的 `system-defaults.json` 和 `settings.json`。Grok Build：`~/.grok/` 下的 `config.toml`、`managed_config.toml`、`requirements.toml` 和 `version.json`，以及 `/etc/grok/` 下的 `managed_config.toml` 和 `requirements.toml`。Grok Build 也可能沿用 Claude Code 的权限，所以还会为它读取 `~/.claude/settings.local.json`。Antigravity CLI：`~/.gemini/antigravity-cli/settings.json`。
- **只看文件名**　查看 `~/.pi/agent/extensions/`、Gemini CLI 的 `policies` 文件夹和 `~/.grok/sessions/` 里有没有内容，以及 `~/.pi/agent/mcp.json` 是否存在，不打开这些文件。
- **安装信息和会话**　检查常见的本地安装位置、程序入口、链接和软件包信息，包括 Homebrew、npm 和版本管理器相关目录。查看当前用户的进程，包括可能启动工具的 Node.js 和 Bun 进程，借助启动参数、工作目录和几个固定的环境变量判断权限。这些变量会改变 Pi、Gemini CLI 或 Grok Build 的设置，例如 `GEMINI_SANDBOX`。不保存命令行原文，也不保留其他变量。
- **密钥**　检查 `~/.aws/credentials`、`~/.config/gcloud/application_default_credentials.json` 和直接放在 `~/.ssh/` 下的密钥文件头，也会读取那里的公钥来判断密钥强度。其他存放位置可能漏检。MacWard 不保存密钥值，不尝试密码，也不查询 SSH 代理或钥匙串。
- **SSH 设置**　读取 `~/.ssh/config`、`/etc/ssh/ssh_config` 和其中引用的文件，不会运行 `ssh`。
- **软件包和编辑器设置**　根据安装的版本读取 `~/.npmrc`、`~/Library/Preferences/pnpm/rc` 和 `~/Library/Preferences/pnpm/config.yaml`。“更多信息”还会读取 Yarn、Bun、uv、pip、VS Code 和 Cursor 的用户设置。
- **已安装的 App**　只在开启应用更新检查后，读取 `/Applications` 下 App 的名称、标识和版本，以及是否有 App Store 收据。
- **你选的项目**　检查 `.claude/settings.json`、`.claude/settings.local.json`、`.codex/config.toml`、`.pi/settings.json`、`.gemini/settings.json`、`.grok/config.toml`、`.npmrc` 和 `pnpm-workspace.yaml`。对 `.mcp.json`、`.codex/hooks.json`、`.pi/mcp.json` 和 `.pi/extensions/` 里的内容只看是否存在，不打开文件。可能向上查找项目根目录的标记或配置文件名，不读取上级设置内容。macOS 可能会询问是否允许访问文件夹。
- **系统信息**　读取 macOS 偏好、系统服务注册情况，并运行本地状态查询命令。当工具可能有管理员权限或暂时无法判断时，MacWard 可能运行 `sudo -k -n -l`，以无需输入密码的方式列出规则。不会执行规则列出的命令。

</details>

**技能记录**保存在 `~/Library/Application Support/com.macward.app/Skills/`，包含文件路径、SHA-256 哈希、大小、可执行权限、信号和 UTF-8 文本副本。副本每个文件最多 256 KB，每个技能合计最多 4 MB。文件名像 `.env`、`*.key` 的文件不保存副本和片段，其他文件仍可能含有敏感信息。移除项目文件夹会删除该项目的技能记录。在 **设置** 中关闭 **技能变更** 会删除全部技能记录，技能文件保持原样。

MacWard 会在本机偏好里保存所选文件夹路径、提醒选择和相应的判断摘要、窗口位置和大小、检查和通知设置、上次检查的问题级别，以及撤销所需的信息。移除文件夹后，之后的检查就不再包含它。

### 哪些内容可能会改动

扫描不会改动工具、项目或系统设置。如果有能帮上忙的选项，MacWard 会先显示要改的文件和具体值。只有你确认后才会修改，改完会重新检查。

| 可选操作 | 用户级文件和设置 |
| --- | --- |
| 让 Claude Code 在新会话里先问你，已放行的操作除外 | `~/.claude/settings.json` → `permissions.defaultMode = "default"` |
| npm 等一天再安装新版本 | `~/.npmrc` → `min-release-age=1` |
| pnpm 等一天再安装新版本 | `~/Library/Preferences/pnpm/rc` → `minimum-release-age=1440` |

确认后，如果文件不存在，MacWard 可能会新建文件，也可能创建 pnpm 的设置目录。替换时会在同一目录写入临时文件，其中可能含有原配置里的密钥。写入中断时，临时文件可能会留下。撤销记录只保存原设置值和必要信息，不备份整份文件。**撤销**会先核对当前值，再恢复原设置。如果新建的文件没有其他内容，撤销时会将它删除。由 MacWard 创建的 pnpm 目录如果已空，也会一并删除。项目设置、托管策略和启动选项仍可能覆盖用户设置。

## 从源码构建

需要 Mac、Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。App 不依赖第三方运行库。以下命令用 Xcode 27.3 和 XcodeGen 2.46.0 验证过，请在仓库根目录执行。

```sh
xcodegen generate
xcodebuild -project MacWard.xcodeproj -scheme MacWard -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/local build test
```

打开 `build/local/Build/Products/Debug/MacWard.app`。本地构建默认使用临时签名，不需要 Apple 开发团队或证书。

<details>
<summary>可选的 Developer ID 发布签名</summary>

如果钥匙串里已有 Developer ID Application 证书及其私钥，将 `Signing.local.xcconfig.example` 复制为 `Signing.local.xcconfig`，填入自己的团队号。请勿公开该文件。只有 App 的 Release 构建会读取它。

```sh
xcodegen generate
xcodebuild -project MacWard.xcodeproj -scheme MacWard -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/release build
```

使用发布签名时会向 Apple 请求安全时间戳。该命令不会提交公证。没有本地配置时，Release 也使用临时签名。

</details>

## 许可证

[GNU 通用公共许可证第 3 版（GPL-3.0）](LICENSE)。App 版本数据来自 Homebrew Cask，见[第三方声明](THIRD_PARTY_NOTICES.md)。
