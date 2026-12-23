# MacWard

**See what AI can do on your Mac.**

[简体中文](README.zh-Hans.md) · [Report a security issue](SECURITY.md)

MacWard checks the permissions of six AI tools (Claude Code, Codex, Pi, Gemini CLI, Grok Build and Antigravity CLI) and reviews up to 20 macOS security settings. It shows what these tools **could do** with their current access. It can’t tell you what they actually did.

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

## Keep an eye on changes

After your first checkup, MacWard checks again once a day while it’s open. You can choose every 6 hours or manual checks in **Settings**, and turn off any check you don’t need. Automatic checks skip your project folders. When one finds something new, a dot appears on the menu bar icon. Notifications and opening at login are off until you turn them on.

**App Updates** can show which apps in your Applications folder have a newer version in the [Homebrew Cask](https://formulae.brew.sh/cask/) list. It’s off by default. MacWard can’t match every app, so some stay unverified. It doesn’t download or install updates.

## Read the results

| Result | Meaning |
| --- | --- |
| **Warning** | All the conditions for one of the risks above are present. Changing one may be enough to lower the risk. |
| **Review** | There’s a specific setting or finding worth a look, even if the full combination wasn’t confirmed. |
| **Unverified** | MacWard couldn’t reach a conclusion with the evidence available. Check the details for what’s missing. |
| **Normal** | This check found no issue under the rules it applied. It doesn’t guarantee safety. |

If you accept a risk, choose **Stop reminding me**. This changes reminders only. You can choose **Remind me again**, and a riskier result can bring a reminder back.

MacWard isn’t antivirus software. It doesn’t inspect the behavior of project scripts, hooks, extensions or MCP servers. If it finds another AI tool it doesn’t support yet, such as OpenCode, Copilot CLI or Cursor, it lists the name and doesn’t check it.

The rules were last checked on **December 23, 2026**, with these versions:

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

## Privacy

Checks run on your Mac. MacWard has no account, analytics or upload service. It makes no network requests unless you turn on app update checks.

With app update checks on, MacWard downloads one public version list from `formulae.brew.sh`, at most once a day, and compares it on your Mac. It sends no installed app names, versions or device IDs. The site can see your IP address. Turning the feature off stops the requests and deletes the saved list.

MacWard doesn’t start an AI session, install a package, test a key or connect to a server.

<details>
<summary>What a check can read</summary>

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
