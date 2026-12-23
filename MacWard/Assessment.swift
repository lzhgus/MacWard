enum Scope: Hashable {
    case user
    case project(String)
    case session(String)

    var key: String {
        switch self {
        case .user: "user"
        case .project: "project:" + (folderID ?? "")
        case .session(let mode): "session:" + mode
        }
    }
}

enum SourceStatus: Hashable {
    case observed(Bool)
    case unreadable, symlink
    case unsupported, limitedRule, changed, skipped, classifier, exceptions

    var unknown: Bool {
        if case .observed = self { return false }
        return true
    }
}

enum Capability: String, Hashable {
    case automaticCommands, permitsAdminTool, passwordlessHighImpactRule
    case automaticInstall, writableDestination, resolvesNewVersions, noWaitingPeriod
    case automaticRead, coversCredentialFile, plaintextCloudSecret
    case automaticSSH, permitsSSHClient, canReadKey, permitsConnection, unprotectedKey

    var isConcern: Bool {
        switch self {
        case .automaticCommands, .passwordlessHighImpactRule, .plaintextCloudSecret, .unprotectedKey:
            return true
        default:
            return false
        }
    }
}

enum Risk: String, CaseIterable {
    case administrator, freshPackage, cloudCredential, sshLogin

    var requirements: [Capability] {
        switch self {
        case .administrator: [.automaticCommands, .permitsAdminTool, .passwordlessHighImpactRule]
        case .freshPackage: [.automaticInstall, .writableDestination, .resolvesNewVersions, .noWaitingPeriod]
        case .cloudCredential: [.automaticRead, .coversCredentialFile, .plaintextCloudSecret]
        case .sshLogin: [.automaticSSH, .permitsSSHClient, .canReadKey, .permitsConnection, .unprotectedKey]
        }
    }
}

struct Source: Hashable {
    enum Kind: String {
        case configuration, managed, defaults, session, sudo, aws, gcloud, sample, keys
    }
    enum Path: String {
        case projectClaude = ".claude/settings.json", projectLocal = ".claude/settings.local.json"
        case projectCodex = ".codex/config.toml", projectRC = ".npmrc", workspace = "pnpm-workspace.yaml"
        case claudeManaged = "/Library/Application Support/ClaudeCode/managed-settings.json"
        case claudeFragments = "/Library/Application Support/ClaudeCode/managed-settings.d"
        case claudeProfile = "com.anthropic.claudecode"
        case codexProfile = "com.openai.codex"
        case codexManaged = "/etc/codex/managed_config.toml"
        case requirements = "/etc/codex/requirements.toml"
        case system = "/etc/codex/config.toml"
        case claude = "~/.claude/settings.json"
        case codex = "~/.codex/config.toml"
        case pi = "~/.pi/agent/settings.json", projectPi = ".pi/settings.json"
        case piTrust = "~/.pi/agent/trust.json"
        case piExtensions = "~/.pi/agent/extensions", projectExtensions = ".pi/extensions"
        case gemini = "~/.gemini/settings.json", projectGemini = ".gemini/settings.json"
        case geminiTrust = "~/.gemini/trustedFolders.json", policies = "~/.gemini/policies"
        case geminiDefaults = "/Library/Application Support/GeminiCli/system-defaults.json"
        case geminiSystem = "/Library/Application Support/GeminiCli/settings.json"
        case adminPolicies = "/Library/Application Support/GeminiCli/policies"
        case grok = "~/.grok/config.toml", projectGrok = ".grok/config.toml"
        case grokManaged = "~/.grok/managed_config.toml", systemGrok = "/etc/grok/managed_config.toml"
        case grokLock = "~/.grok/requirements.toml", systemGrokLock = "/etc/grok/requirements.toml"
        case grokGrants = "~/.grok/sessions", claudeLocal = "~/.claude/settings.local.json"
        case agy = "~/.gemini/antigravity-cli/settings.json"
        case ssh = "~/.ssh"
        case npm = "npm", pnpm = "pnpm"
        case npmrc = "~/.npmrc", pnpmrc = "~/Library/Preferences/pnpm/rc"
        case pnpmYAML = "~/Library/Preferences/pnpm/config.yaml"
        case aws = "~/.aws/credentials"
        case gcloud = "~/.config/gcloud/application_default_credentials.json"
    }
    let kind: Kind
    let path: Path?
    let line: Int?
    let field: Field?
    var keyCount: Int?
    var partial = false
    var minutes: Double?

    enum Field: String {
        case grokMode = "ui.permission_mode", grokApproval = "ui.approval_mode", yolo = "ui.yolo"
        case grokRules = "permission", grokSandbox = "sandbox.profile"
        case agentMode = "agentMode", toolPermission = "toolPermission", outside = "allowNonWorkspaceAccess"
        case tools = "defaultTools", geminiMode = "general.defaultApprovalMode"
        case allowedTools = "tools.allowed", includeDirectories = "context.includeDirectories"
        case geminiSandbox = "tools.sandbox", mcpTrust = "mcpServers.*.trust"
        case autoLock = "disableAutoMode", permissionAutoLock = "permissions.disableAutoMode"
        case mode = "permissions.defaultMode", rules = "permissions", sandbox = "sandbox.enabled"
        case approval = "approval_policy", reviewer = "approvals_reviewer"
        case isolation = "sandbox_mode", profile = "default_permissions"
        case network = "sandbox_workspace_write.network_access"
        case npmAge = "min-release-age", before = "before", pnpmAge = "minimumReleaseAge"
        case accessKey = "aws_secret_access_key", token = "aws_session_token"
        case refresh = "refresh_token", privateKey = "private_key", clientSecret = "client_secret"
    }

    init(_ kind: Kind, _ path: Path? = nil, line: Int? = nil, field: Field? = nil) {
        self.kind = kind
        self.path = path
        self.line = line
        self.field = field
    }
}

struct Evidence: Hashable {
    let capability: Capability
    let scope: Scope
    let status: SourceStatus
    let source: Source
    let tool: String?
    let target: String?

    init(_ capability: Capability, _ scope: Scope, _ status: SourceStatus, source: Source,
         tool: String? = nil, target: String? = nil) {
        self.tool = tool
        self.target = target
        self.capability = capability
        self.scope = scope
        self.status = status
        self.source = source
    }
}

enum CheckState {
    case unchecked, high, attention, unknown, normal
}

struct CheckupSummary {
    let pending: Int
    let unknown: Int
    let normal: Int
    let state: CheckState

    init(_ states: [CheckState]) {
        pending = states.filter { $0 == .attention || $0 == .high }.count
        unknown = states.filter { $0 == .unknown }.count
        normal = states.filter { $0 == .normal }.count
        if pending > 0 {
            state = .attention
        } else if states.isEmpty || states.contains(.unchecked) {
            state = .unchecked
        } else {
            state = unknown > 0 ? .unknown : .normal
        }
    }
}

func selectedToolIndex(_ selected: Int, in indices: Range<Int>) -> Int? {
    indices.contains(selected) ? selected : indices.first
}

// One evaluation concerns one local tool and one specific target (file, package or host).
struct Assessment {
    enum Conclusion: Equatable {
        case high, ruledOut, unknown
    }

    let evidence: [Evidence]
    let conclusion: Conclusion
    let missing: [Capability]
    let concerns: [Capability]
    private let shortWaitReminder: Bool

    init(_ risk: Risk, in scope: Scope, tool: String? = nil, target: String? = nil, evidence: [Evidence]) {
        var seen = Set<Evidence>()
        let applicable = evidence.filter {
            ($0.scope == .user || $0.scope == scope)
                && ($0.tool == nil || $0.tool == tool)
                && ($0.target == nil || $0.target == target)
                && risk.requirements.contains($0.capability) && seen.insert($0).inserted
        }
        self.evidence = applicable

        var contradicted = false
        var shortWait = false
        var missing = [Capability]()
        var concerns = [Capability]()
        for requirement in risk.requirements {
            let values = applicable.filter { $0.capability == requirement }.map(\.status)
            let positive = values.contains(.observed(true))
            let negative = values.contains(.observed(false))
            if positive && !negative && requirement.isConcern { concerns.append(requirement) }
            if values.isEmpty || values.contains(where: \.unknown) || (positive && negative) {
                missing.append(requirement)
                continue
            }
            if negative {
                // A short wait rules out immediate installation, but the other three checks still matter.
                if requirement == .noWaitingPeriod, applicable.contains(where: {
                    guard $0.capability == .noWaitingPeriod, let minutes = $0.source.minutes else { return false }
                    return minutes > 0 && minutes < 1440
                }) {
                    shortWait = true
                } else {
                    contradicted = true
                }
            }
        }
        if risk == .sshLogin && contradicted {
            concerns.removeAll()
            missing.removeAll()
        }
        if risk == .administrator && contradicted {
            let rules = Set(applicable.filter { $0.capability == .passwordlessHighImpactRule }.map(\.status))
            if rules == [.limitedRule] || (tool == Agent.grok.rawValue && rules == [.skipped]) {
                missing.removeAll { $0 == .passwordlessHighImpactRule }
            }
        }
        self.missing = contradicted && concerns.isEmpty ? missing.filter(\.isConcern) : missing
        self.concerns = concerns
        shortWaitReminder = shortWait && !contradicted && missing.isEmpty
        conclusion = contradicted || shortWait ? .ruledOut : missing.isEmpty ? .high : .unknown
    }

    var state: CheckState {
        if conclusion == .high { return .high }
        if !concerns.isEmpty || shortWaitReminder { return .attention }
        return missing.isEmpty ? .normal : .unknown
    }
}

struct Priority: Equatable {
    let id: String
    let state: CheckState
    let currentProcess: Bool
    let scope: Scope
    let order: Int

    init(_ id: String, _ state: CheckState, currentProcess: Bool = false, scope: Scope = .user, order: Int = 0) {
        self.id = id
        self.state = state
        self.currentProcess = currentProcess
        self.scope = scope
        self.order = order
    }

    static func topThree(_ items: [Priority]) -> [Priority] {
        let ranked = items.filter { $0.state == .high || $0.state == .attention }.sorted {
            if $0.state != $1.state { return $0.state == .high }
            if $0.currentProcess != $1.currentProcess { return $0.currentProcess }
            if $0.scope != $1.scope, $0.scope == .user || $1.scope == .user {
                return $0.scope == .user
            }
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.id < $1.id
        }
        var seen = Set<String>()
        return Array(ranked.filter { seen.insert($0.id).inserted }.prefix(3))
    }
}
