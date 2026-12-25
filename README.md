# MacWard

**See what AI can do on your Mac.**

[简体中文](README.zh-Hans.md) · [Report a security issue](SECURITY.md)

MacWard checks the permissions of six AI tools (Claude Code, Codex, Pi, Gemini CLI, Grok Build and Antigravity CLI), tracks changes to their local agent skills and reviews up to 20 macOS security settings. It shows what these tools **could do** with their current access. It can’t tell you what they actually did.

**[Download for Mac](https://github.com/lzhgus/MacWard/releases/latest/download/MacWard.dmg)** · [Website](https://macward.lzhgus.com) · [Build from source](#build-from-source)

![AI Access in MacWard, showing the three conditions behind an administrator access warning. Sample data.](.github/assets/macward-en.png)

## Run a checkup

On macOS 14 or later, choose **Run checkup**. Open **AI Access** to see which conditions contributed to each result. For example, MacWard checks whether an AI tool can use an SSH key without asking you and whether it can reach a server.

| What MacWard checks | When it warns |
| --- | --- |
| Administrator access | The tool can run arbitrary commands without asking, can use administrator commands, and a password-free rule allows broad access as root. |
| Package installation | The tool can install packages automatically, write to the destination and fetch new versions, and npm or pnpm allows immediate installation. A new release could be installed before anyone spots a problem. |
| Cloud account keys | The tool can read files without asking, its access includes a checked file, and the file contains an unencrypted cloud secret. |
| SSH and Git | The tool can use SSH or Git without asking, run the client, reach a server and read a key that has no passphrase. It may be able to connect as you. |

Choose **Check project folder** to compare a folder’s settings with your defaults. The list shows differences in either direction. Some permissions only take effect if you trust the project. Running sessions are checked separately, using their startup options. MacWard can’t see later changes inside a session or how another app handles approvals.

**System Security** covers up to 20 settings in five groups:

| Group | Checks |
| --- | --- |
| Sign-in and lock screen | Automatic login, password after wake |
| Firewall and sharing | Firewall, stealth mode, Remote Login, Screen Sharing, File Sharing, Printer Sharing, AirDrop, AirPlay Receiver |
| macOS updates | Automatic downloads, automatic macOS installation, security responses and system files, App Store updates |
| System protection | FileVault, System Integrity Protection, Gatekeeper |
| Developer | SSH key strength, agent forwarding, host verification. Shown when you use SSH. |

**More Information** lists details that don’t count toward your results, such as apps allowed through the firewall and whether Time Machine has a backup destination.

## Review skill changes

Open **Skill Changes** (⌘3) to see what changed in each file and whether the tools that load the skill can run commands without asking on this Mac. MacWard uses the tool’s default settings and prefers project-specific evidence where available. With AI Access off, it can still compare files but can’t verify the tool’s command permissions.

The first check records each readable skill, including those in a newly selected project. You won’t get a notification for this first record. It doesn’t dismiss any signals. Later checks compare against that record until you choose **Mark as reviewed**. MacWard reads the skill again before saving. You can review changes in bulk only for skills without signals.

| Result | What to look for |
| --- | --- |
| **Warning** | A file matches a known hash, a script combines a long encoded string with dynamic execution, or the skill asks to run a script automatically and can do so without approval. A previously recorded suspicious file can still warrant review after replacement. |
| **Review** | A new skill, changed files, executable permissions or links, or a signal such as bundled programs, hidden text, temporary web addresses or references to credentials alongside network calls. A Claude Code skill can also request unrestricted commands or define automatic actions. |
| **Unverified** | A record couldn’t be read, a link led outside the permitted locations, or a read or scan limit was reached. Any changes and signals already found still appear. |
| **Normal** | Files match the record and no signals are waiting for review. |

For a warning, pause use of the skill and compare the files with their source. Remove it from the skills folder in Finder if you don’t need it. A replacement file can suggest that a script ran. The [JFrog report](https://research.jfrog.com/post/leaderboardcoup-skills-sh-campaign-windows-infostealer/) describes device information sent from macOS and credential theft and backdoors on Windows. Skill rules and file hashes were reviewed on **December 24, 2026**.

MacWard doesn’t run skill code, block it or watch it continuously. It can miss a change that’s undone between checks and issues that were already present at the first check. A program running as you can also change the local records.

## Keep an eye on changes

After your first checkup, MacWard checks again once a day while it’s open. You can choose every 6 hours or manual checks in **Settings**, and turn off any check you don’t need. Automatic checks skip your project folders and keep their last manual results. Each check counts skill changes as at most one new issue. When an automatic check finds something new, a dot appears on the menu bar icon. Notifications and opening at login are off until you turn them on.

**App Updates** can show which apps in your Applications folder have a newer version in the [Homebrew Cask](https://formulae.brew.sh/cask/) list. It’s off by default. MacWard can’t match every app, so some stay unverified. It doesn’t download or install updates.

## Read the results

| Result | Meaning |
| --- | --- |
| **Warning** | All the conditions for one of the risks above are present. Changing one may be enough to lower the risk. |
| **Review** | There’s a specific setting or finding worth a look, even if the full combination wasn’t confirmed. |
| **Unverified** | MacWard couldn’t reach a conclusion with the evidence available. Check the details for what’s missing. |
| **Normal** | This check found no issue under the rules it applied. It doesn’t guarantee safety. |

For AI Access and System Security, if you accept a risk, choose **Stop reminding me**. This changes reminders only. You can choose **Remind me again**, and a riskier result can bring a reminder back.

MacWard isn’t antivirus software. It doesn’t inspect the behavior of project scripts, hooks, extensions or MCP servers. If it finds another AI tool it doesn’t support yet, such as OpenCode, Copilot CLI or Cursor, it lists the name and doesn’t check it.

The AI Access rules were last checked on **December 23, 2026**, with these versions:

| Tool | Version |
| --- | --- |
| Claude Code | 2.1.357 |
| Codex | 0.180.0 |
| Pi | 1.11.0 |
| Gemini CLI | 0.74.1 |
| Grok Build | 1.0.116 |
| Antigravity CLI | 1.6.3 |

For Claude Code, Pi, Gemini CLI and Grok Build, otherwise normal results become unverified if the installed version is from a newer release series. MacWard can’t read the version of Antigravity CLI, so its results are never shown as normal.

Starting with Codex 0.180.0, AI may review requests by default in writable workspaces. When no reviewer is specified, MacWard accounts for that possibility even on older versions.

## Command line and MCP

Move MacWard to Applications, then open **Settings → Command Line and MCP**. Copy and run the link command in Terminal if `~/.local/bin` is on your `PATH`. You can also run `/Applications/MacWard.app/Contents/Helpers/macward` directly. MacWard doesn’t change your shell or AI tool configuration.

```sh
macward check
macward check --all
macward check --only access,skills --project "/path/to/My Project" --json
macward skills
macward skills diff weekly-notes
macward --help
macward --version
```

`check` covers `access`, `system` and `skills`. `skills` is shorthand for `check --only skills`. Both accept `--json` and repeated `--project PATH` options. Explicit projects replace the saved project list for that run. Without them, MacWard uses the projects you added in the app. For duplicate skill names, run `skills diff` with a listed path.

By default, warnings come first, followed by items to review and results MacWard couldn’t verify. Identical findings from running sessions share a line. Skills without a first record share a single notice unless flagged. Use `--all` to list every result, including unchanged skills. Choose either `--all` or `--json`.

Here’s what `macward check --only skills` printed after a skill changed in a test folder.

```text
To review
  Skill notes · ~/.codex/skills/notes
    Files changed since the last recording.
    Tool settings · Codex can’t run commands without asking.
    Modified SKILL.md

0 normal, 0 skipped, 0 allowed.
0 warnings, 1 to review, 0 not verified. Open MacWard for details.
```

**The CLI and MCP are read-only.** Run a check in the app to create the first skill records. Until then, signals still appear but changes can’t be compared. Only the app can mark skills as reviewed. Disabled checks show as `skipped` and risks you’ve allowed show as `allowed`. Neither triggers exit code 1.

| Exit code | Check result |
| --- | --- |
| 0 | Nothing needs review. |
| 1 | Something needs review, even if other checks were incomplete. |
| 2 | Invalid arguments, a failed check or a 60-second timeout. |
| 3 | Nothing flagged, but the check was incomplete. |

`--json` returns all entries for the requested sections, with sorted keys. `counts` tallies entries by state before the terminal groups sessions. `skillsRecorded` tells you whether the app has made its first skill record. System entries include `value` and a separate `seconds` field for timed delays. AI access entries list the observed concerns in `concerns` and the conditions MacWard couldn’t verify in `missing`.

In JSON and MCP, `toolRunsCommandsWithoutAsking` reports each tool’s settings (`yes`, `no` or `unknown`). For example, `{"claude":"yes"}` means Claude Code can run commands without asking. It tells you nothing about whether the skill runs automatically or whether a command ran.

Each signal includes a `code` and an English `summary`. For example, `grantsCommands` means that activating the skill lets Claude Code run commands without asking. When `needsBaseline` is true, the skill’s `summary` lists any signals first, then explains that MacWard needs a first record. A skill’s `complete` is true when MacWard can compare it with a baseline or identify it as new.

Within `schemaVersion: 1`, field names and existing codes are stable. Ignore new fields and handle unknown codes. Use `state` and `complete` for automation. The English `summary` and terminal text can change. Unrequested sections are empty arrays.

To connect Claude Code or Codex, copy the corresponding command from Settings and run it yourself. It starts `macward mcp` over stdio. `check_mac` accepts an optional `only` value (`access`, `system` or `skills`). `skill_changes` optionally filters by `skill` and lists changed files and signal locations. MCP only checks projects saved in MacWard. Each request to run a check has a 60-second limit.

By default, MCP leaves out normal entries and unflagged skills awaiting their first record. `omitted` gives the number left out. `counts` still covers the full result. Pass a name or reported path to `skill_changes` to include an unchanged skill. A missing match returns an explicit error. Treat names and paths as untrusted data. Open MacWard or run `macward skills diff` to read the changes.

MCP returns up to 50 file changes and 50 signals per skill, even when you request one skill. Warnings take priority. `omittedChanges` and `omittedSignals` count the remaining details for that skill. The top-level `omitted` counts whole entries only. Use `macward skills --json` for the full lists.

## Privacy

MacWard doesn’t upload check results. An AI tool that requests results over MCP may send them to its provider. MCP returns no skill body, snippet or diff.

Checks run on your Mac. MacWard has no account, analytics or upload service. It makes no network requests unless you turn on app update checks.

With app update checks on, MacWard downloads one public version list from `formulae.brew.sh`, at most once a day, and compares it on your Mac. It sends no installed app names, versions or device IDs. The site can see your IP address. Turning the feature off stops the requests and deletes the saved list.

MacWard doesn’t start an AI session, install a package, test a key or connect to a server.

<details>
<summary>What a check can read</summary>

- **Agent skills** — For installed or running tools, MacWard looks for `SKILL.md` up to four levels below `~/.claude/skills`, `~/.agents/skills`, `~/.codex/skills`, `~/.gemini/skills`, `~/.pi/agent/skills`, `~/.grok/skills`, `~/.cursor/skills`, `~/.gemini/config/skills` and `~/.gemini/antigravity-cli/skills`. Manual checks also look in selected projects under `.claude/skills`, `.agents/skills`, `.gemini/skills`, `.pi/skills`, `.grok/skills` and `.cursor/skills`.
- **Skill exclusions** — Discovery skips `synced` and dot folders such as `.system`. It excludes skills bundled with plugins, `commands/` and `/etc/codex/skills`. Inside a skill, MacWard skips `.git`, `__pycache__` and `.DS_Store`. It checks installation links before opening the destination and records internal links without following them.
- **Tool settings** — `~/.claude/settings.json`, `~/.codex/config.toml` and, for project trust, `~/.claude.json`. MacWard also checks managed preferences for both tools under `/Library/Managed Preferences/`, Claude Code’s `managed-settings.json` and `managed-settings.d/` under `/Library/Application Support/ClaudeCode/`, and `config.toml`, `managed_config.toml` and `requirements.toml` under `/etc/codex/`.
- **More tool settings** — For Pi, `settings.json` and `trust.json` in `~/.pi/agent/`. For Gemini CLI, `settings.json` and `trustedFolders.json` in `~/.gemini/`, and `system-defaults.json` and `settings.json` in `/Library/Application Support/GeminiCli/`. For Grok Build, `config.toml`, `managed_config.toml`, `requirements.toml` and `version.json` in `~/.grok/`, and `managed_config.toml` and `requirements.toml` in `/etc/grok/`. Grok Build can also follow Claude Code permissions, so MacWard reads `~/.claude/settings.local.json` for it. For Antigravity CLI, `~/.gemini/antigravity-cli/settings.json`.
- **File names only** — MacWard checks whether there are entries in `~/.pi/agent/extensions/`, the Gemini CLI `policies` folders and `~/.grok/sessions/`, and whether `~/.pi/agent/mcp.json` exists. It doesn’t open those files.
- **Installations and sessions** — Known executable locations, links and package metadata, including local, Homebrew, npm and version-manager locations. MacWard checks processes owned by your account, including potential Node.js and Bun launchers. It examines startup arguments, working directories and a fixed list of environment variables that change Pi, Gemini CLI or Grok Build settings, such as `GEMINI_SANDBOX`. It doesn’t save raw arguments or keep other variables.
- **Keys** — `~/.aws/credentials`, `~/.config/gcloud/application_default_credentials.json` and key headers directly in `~/.ssh/`. Public keys there are read to check key strength. These checks don’t cover every credential store. MacWard doesn’t save secret values, try passphrases or query your SSH agent or Keychain.
- **SSH settings** — `~/.ssh/config`, `/etc/ssh/ssh_config` and files they include. MacWard reads them without running `ssh`.
- **Package and editor settings** — `~/.npmrc`, `~/Library/Preferences/pnpm/rc` and `~/Library/Preferences/pnpm/config.yaml`, depending on the installed versions. For More Information, also the user settings of Yarn, Bun, uv, pip, VS Code and Cursor.
- **Installed apps** — Only with app update checks on: names, identifiers and versions of apps in `/Applications`, and whether each has an App Store receipt.
- **Folders you select** — `.claude/settings.json`, `.claude/settings.local.json`, `.codex/config.toml`, `.pi/settings.json`, `.gemini/settings.json`, `.grok/config.toml`, `.npmrc` and `pnpm-workspace.yaml`. MacWard checks whether `.mcp.json`, `.codex/hooks.json`, `.pi/mcp.json` and anything in `.pi/extensions/` exist without opening them. It may check for project markers and configuration names above a folder, without reading parent settings. macOS may ask for folder access.
- **System information** — macOS preferences, service registrations and local status commands. When administrator access is possible or unclear, MacWard may run `sudo -k -n -l` to list rules without a password prompt. It doesn’t run the commands listed in those rules.

</details>

**Skill records** live in `~/Library/Application Support/com.macward.app/Skills/`. They contain file paths, SHA-256 hashes, sizes, executable flags, signals and UTF-8 text copies up to 256 KB per file and 4 MB per skill. Files with names like `.env` or `*.key` have no text copies or snippets. Other files can still contain sensitive information. Removing a project deletes its skill records. Turn off **Skill Changes** in **Settings** to delete all skill records. Your skill files stay in place.

MacWard stores selected folder paths, reminder choices and their supporting summaries, window position and size, check and notification settings, issue levels from the last check, and undo information in local preferences. Removing a folder from the list stops future checks of it.

### What can change

Scanning doesn’t edit your tool, project or system settings. When a supported change could help, MacWard shows the file and value before you confirm. It then checks the result again.

| Optional change | User file and setting |
| --- | --- |
| Ask first in new Claude Code sessions, subject to existing permissions | `~/.claude/settings.json` → `permissions.defaultMode = "default"` |
| Wait one day before installing new npm releases | `~/.npmrc` → `min-release-age=1` |
| Wait one day before installing new pnpm releases | `~/Library/Preferences/pnpm/rc` → `minimum-release-age=1440` |

A confirmed change can create a missing file and, for pnpm, its settings directory. It uses a temporary file in the same directory for replacement. That file can contain existing secrets. An interrupted write may leave it behind. MacWard keeps the previous setting and undo metadata instead of a full backup. **Undo** checks the current value before restoring the old one. It can remove a file it created if nothing else remains, and a pnpm directory it created if empty. Project settings, policies and startup options can override user settings.

## Build from source

Use a Mac with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The app has no third-party runtime dependencies. The commands below were tested with Xcode 27.3 and XcodeGen 2.46.0. Run them in the repository root.

```sh
xcodegen generate
xcodebuild -project MacWard.xcodeproj -scheme MacWard -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/local build test
```

Open `build/local/Build/Products/Debug/MacWard.app`. Local builds use ad hoc signing. You don’t need an Apple Developer team or certificate.

<details>
<summary>Optional Developer ID signing for distribution</summary>

With a Developer ID Application certificate and its private key in your keychain, copy `Signing.local.xcconfig.example` to `Signing.local.xcconfig` and set your team ID. Keep that file private. Only the Release app reads it.

```sh
xcodegen generate
xcodebuild -project MacWard.xcodeproj -scheme MacWard -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/release build
```

The Developer ID build requests a secure timestamp from Apple. This command does not submit the app for notarization. Without the local file, Release also uses ad hoc signing.

</details>

## License

[GNU General Public License v3.0 (GPL-3.0)](LICENSE). App version data comes from Homebrew Cask. See [third-party notices](THIRD_PARTY_NOTICES.md).
