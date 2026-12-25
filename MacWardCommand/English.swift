import Foundation

// Keep machine codes out of human-readable findings, including --all and diff.
extension Risk {
    var label: String {
        switch self {
        case .administrator: "Administrator access"
        case .cloudCredential: "Cloud account keys"
        case .freshPackage: "Package installation"
        case .sshLogin: "SSH sign-in"
        }
    }
}

extension Capability {
    var label: String {
        switch self {
        case .automaticCommands: "commands without approval"
        case .permitsAdminTool: "permission to run admin commands"
        case .passwordlessHighImpactRule: "broad admin rights without a password"
        case .automaticInstall: "installation without approval"
        case .writableDestination: "write access to the install folder"
        case .resolvesNewVersions: "access to new releases"
        case .noWaitingPeriod: "the wait before installing new releases"
        case .automaticRead: "file access without approval"
        case .coversCredentialFile: "access to the key file"
        case .plaintextCloudSecret: "whether a cloud key is stored in plain text"
        case .automaticSSH: "sign-in attempts without approval"
        case .permitsSSHClient: "permission to use SSH"
        case .canReadKey: "access to the SSH key"
        case .permitsConnection: "network access"
        case .unprotectedKey: "whether every SSH key has a password"
        }
    }
}

extension SkillSignal.ID {
    var label: String {
        switch self {
        case .knownFile: "File matches a report on malicious skills"
        case .encodedCode: "Encoded script"
        case .autoRun: "Asks AI to run a script automatically"
        case .bundledModules: "Bundled packages"
        case .nativeProgram: "Bundled program"
        case .hiddenText: "Hidden characters"
        case .temporaryHost: "Temporary web address"
        case .keysAndNetwork: "Script mentions credentials and makes network requests"
        case .grantsCommands: "When active, this skill lets Claude Code run commands without asking"
        case .ownHooks: "Can run its own commands automatically at certain times"
        }
    }
}

extension SkillChange.Kind {
    var label: String {
        switch self {
        case .added: "Added"
        case .removed: "Removed"
        case .modified: "Modified"
        case .permission: "Permissions changed for"
        case .link: "Link changed for"
        }
    }
}

extension Finding {
    var commandSummary: String {
        if dependsOnRoot { return "Could not verify which project settings apply. Check the project root." }
        if uncertainSession || limitation == .options { return "Startup options did not establish the session’s permissions." }
        switch limitation {
        case .missingVersion: return "Could not verify the installed version or which rules apply."
        case .version: return "The installed version is newer than the rules in MacWard."
        case .settings: return "Could not verify which settings apply."
        case .unverified: return "Could not verify what this tool can do without asking."
        case .options, nil: break
        }
        if state == .attention {
            switch review {
            case .classifier: return "AI may approve requests without asking you each time."
            case .extensions: return "Extensions or MCP tools may change what Pi can do."
            case .rules: return "Permission rules may allow actions without asking you."
            case .directories: return "Can read other folders. Access to cloud keys is unclear."
            case .edits: return "Can edit files without asking each time. Admin access is separate."
            case .provisionalRead: return "A cloud key is unencrypted. Access without approval is unclear."
            case nil: break
            }
        }
        switch risk {
        case .administrator:
            if state == .high { return "Could make admin changes without asking you or requiring a password." }
            if concerns.contains(.automaticCommands) {
                return "Can run commands without asking. Password-free admin access is unclear."
            }
            if concerns.contains(.passwordlessHighImpactRule) {
                return "Your account allows admin actions without a password. AI access is unclear."
            }
            if state == .unknown { return "Could not verify whether the tool can use admin privileges on its own." }
            return "No way to make admin changes independently was found."
        case .cloudCredential:
            if state == .high {
                return agent == .grok || agent == .agy
                    ? "May be able to read an unencrypted cloud key without asking."
                    : "Can read an unencrypted cloud key without asking."
            }
            if concerns.contains(.plaintextCloudSecret) { return "A cloud account key is stored in plain text." }
            if state == .unknown { return "Could not fully check both locations for unencrypted cloud keys." }
            return "No unencrypted cloud keys were found in the two locations checked."
        case .freshPackage:
            if state == .high { return "Could install a package as soon as it’s published, without asking." }
            if state == .attention { return "The wait before installing new releases is less than a day." }
            if missing.contains(.noWaitingPeriod) { return "Could not verify how long the installer waits for new releases." }
            if state == .unknown { return "Could not verify whether new releases can be installed without asking." }
            return "No way to install new releases immediately without approval was found."
        case .sshLogin:
            if state == .high {
                return gitOnlySSH ? "Can use your key to connect to a Git repository without asking."
                    : "Could try to sign in as you. The server may refuse the connection."
            }
            if concerns.contains(.unprotectedKey) { return "An SSH key has no password. That alone doesn’t grant access." }
            if state == .unknown { return "Could not verify whether the tool can try to sign in without asking." }
            return "No way to sign in independently with the keys checked was found."
        }
    }
}

extension SystemCheck {
    var label: String {
        switch self {
        case .disk: "FileVault"
        case .login: "Automatic login"
        case .sip: "System Integrity Protection"
        case .gate: "Gatekeeper"
        case .remote: "Remote Login"
        case .screen: "Screen Sharing"
        case .files: "File Sharing"
        case .download: "Automatic update downloads"
        case .install: "Automatic macOS update installation"
        case .security: "Automatic installation of security responses and system files"
        case .store: "Automatic App Store updates"
        case .wake: "Password requirement after sleep"
        case .firewall: "Firewall"
        case .stealth: "Firewall stealth mode"
        case .printing: "Printer Sharing"
        case .drop: "AirDrop"
        case .airplay: "AirPlay Receiver"
        case .strength: "SSH key strength"
        case .forwarding: "SSH agent forwarding"
        case .hostCheck: "SSH host verification"
        }
    }
}

extension SystemItem.Value {
    var code: String {
        switch self {
        case .on: "on"
        case .off: "off"
        case .unavailable: "unavailable"
        case .symlink: "symlink"
        case .changing: "changing"
        case .custom: "custom"
        case .incomplete: "incomplete"
        case .immediate: "immediate"
        case .seconds: "seconds"
        case .everyone: "everyone"
        case .contacts: "contacts"
        case .remoteAccess: "remoteAccess"
        case .scoped: "scoped"
        case .defaultOff: "defaultOff"
        case .defaultAsk: "defaultAsk"
        case .acceptNew: "acceptNew"
        case .weak: "weak"
        case .strong: "strong"
        }
    }
}

extension SystemItem {
    var commandSummary: String {
        if check == .download && failures.contains(SystemCheck.automaticCheck) {
            return value == .off ? "Automatic update checks and downloads are off." : "Automatic update checks are off."
        }
        switch value {
        case .on, .off:
            let on = value == .on
            switch check {
            case .wake: return on ? "A password is required after sleep." : "No password is required after sleep."
            case .download: return "Automatic update downloads are \(on ? "on" : "off")."
            case .store: return "Automatic App Store updates are \(on ? "on" : "off")."
            case .airplay where on: return "AirPlay Receiver is on. Check who can connect."
            case .hostCheck where !on: return "SSH may connect even if a server’s identity has changed."
            default: return "\(check.label) is \(on ? "on" : "off")."
            }
        case .unavailable: return "Could not read \(check.label)."
        case .symlink: return "Could not check \(check.label). The file is a symbolic link."
        case .changing: return "FileVault conversion is still in progress."
        case .custom: return "System Integrity Protection uses a custom configuration."
        case .incomplete: return "\(check.label) is only partially enabled."
        case .remoteAccess: return "The printing service allows remote access."
        case .scoped:
            return check == .forwarding ? "SSH agent forwarding is on for selected servers."
                : "SSH relaxes identity checks for selected servers."
        case .defaultOff: return "SSH agent forwarding is off by default."
        case .defaultAsk: return "By default, SSH asks before trusting a new server."
        case .acceptNew: return "SSH accepts new servers automatically but rejects changed host keys."
        case .weak: return "A weak SSH public key was found."
        case .strong: return "No weak SSH public keys were found."
        case .immediate, .seconds(0): return "A password is required immediately after sleep."
        case .seconds(let seconds):
            let minutes = seconds.isMultiple(of: 60)
            let count = minutes ? seconds / 60 : seconds
            let unit = minutes ? "minute" : "second"
            return "A password is required \(count) \(unit)\(count == 1 ? "" : "s") after sleep."
        case .everyone: return "AirDrop is open to everyone."
        case .contacts: return "AirDrop is limited to contacts."
        }
    }
}
