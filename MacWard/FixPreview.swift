import Foundation

extension Finding {
    func package(_ fix: Fix) -> Assessment? {
        assessments.first { assessment in
            assessment.evidence.contains { $0.capability == .noWaitingPeriod && $0.target == fix.rawValue }
        }
    }

    func fixState(_ fix: Fix) -> CheckState? {
        if agent != .claude && agent != .codex { return nil }
        if fix == .claude { return scope == .user && agent == .claude ? state : nil }
        return risk == .freshPackage && !uncertainSession ? package(fix)?.state : nil
    }
}

enum FixPreview {
    static func add(to rows: inout [Finding], files: LocalFiles) {
        for fix in Fix.allCases {
            let improved: [Int]
            if fix == .claude {
                improved = claudeImprovements(&rows, files)
            } else {
                improved = rows.indices.filter { i in
                    let row = rows[i]
                    guard let old = row.fixState(fix), old != .normal,
                          var facts = row.package(fix)?.evidence,
                          let n = facts.firstIndex(where: { $0.capability == .noWaitingPeriod }),
                          facts[n].source.minutes.map({ $0 < 1440 }) ?? (facts[n].status == .unsupported)
                    else { return false }
                    var source = Source(.configuration, fix.file, field: fix == .npm ? .npmAge : .pnpmAge)
                    source.minutes = 1440
                    facts[n] = Evidence(.noWaitingPeriod, .user, .observed(false), source: source, target: fix.rawValue)
                    let updated = Assessment(.freshPackage, in: row.scope, tool: row.agent.rawValue,
                                             target: fix.rawValue, evidence: facts)
                    return improves(from: old, to: updated.state)
                }
            }
            guard !improved.isEmpty else { continue }
            do {
                try supported(fix, files)
                let plan = try FixEditor.preview(fix, files: files)
                guard files.unchanged() else { continue }
                for i in improved {
                    // Unknown waits can explain a malformed file, but never authorize a change.
                    if fix == .claude || rows[i].package(fix)?.evidence.contains(where: {
                        $0.capability == .noWaitingPeriod && $0.source.minutes != nil
                    }) == true { rows[i].fixes[fix] = plan }
                }
            } catch {
                for i in improved { rows[i].blockedFixes[fix] = error as? FixError ?? .unsafe }
            }
        }
    }

    private static func broadGrant(_ rule: String) -> Bool {
        let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let tool = rule.prefix { $0 != "(" }
        if tool == "Bash" { return rule == "Bash" || rule.contains("*") }
        return ["PowerShell", "Agent", "Monitor"].contains(String(tool))
    }

    private static func claudeImprovements(_ rows: inout [Finding], _ files: LocalFiles) -> [Int] {
        let indices = rows.indices.filter { rows[$0].fixState(.claude) != nil }
        guard !indices.isEmpty else { return [] }
        guard var policy = try? ClaudePolicy.load(files) else {
            for i in indices where rows[i].evidence.contains(where: { $0.source.path == .claude && $0.status == .unsupported }) {
                rows[i].blockedFixes[.claude] = .invalid
            }
            return []
        }
        guard policy.mode == nil || policy.mode == "auto" || policy.mode == "bypassPermissions" else { return [] }
        let version = files.claudeVersion()
        var blocked: FixError?
        if indices.contains(where: { rows[$0].usesAuto }) {
            // Simulate manual cleanup only to decide which rows need guidance. Never offer this edit.
            if policy.allow.contains(where: broadGrant) {
                blocked = .broadGrant
                policy.allow.removeAll(where: broadGrant)
            }
            if policy.mayAutoAllow(version) {
                blocked = blocked == nil ? .sandboxGrant : .bothGrants
                policy.autoSandbox = false
            }
        }
        policy.mode = "default"
        policy.origins[.mode] = .claude
        let context = policy.context(home: files.home, version: version)
        var improved: [Int] = []
        for i in indices {
            let old = rows[i]
            var facts = old.evidence.filter { $0.tool == nil }
            // Reproduce the rescan's decision to skip sudo.
            if old.risk == .administrator,
               context.evidence.contains(where: { $0.capability == .automaticCommands && $0.status == .observed(false) }),
               !rows.contains(where: { item in
                   (item.agent != .claude || item.scope != .user) && item.evidence.contains {
                       $0.capability == .automaticCommands && $0.status != .observed(false)
                   }
               }) {
                facts = [Evidence(.passwordlessHighImpactRule, .user, .skipped, source: Source(.sudo))]
            }
            for fact in old.evidence where fact.tool != nil {
                if let after = context.evidence.first(where: {
                    $0.capability == fact.capability && $0.target == fact.target
                }), risk(after.status) > risk(fact.status) { return [] }
            }
            let updated = Finding(old.risk, context, facts: facts)
            if level(updated.state) > level(old.state) { return [] }
            if improves(from: old.state, to: updated.state) { improved.append(i) }
        }
        if let blocked {
            for i in improved { rows[i].modeGuidance = blocked }
            return []
        }
        return improved
    }

    static func supported(_ fix: Fix, _ files: LocalFiles) throws {
        let env = files.isolated ? [] : ProcessInfo.processInfo.environment.keys.map { $0.lowercased().replacingOccurrences(of: "_", with: "-") }
        switch fix {
        case .claude:
            guard let version = files.claudeVersion(), version.wholeMatch(of: #/2\.1\.[0-9]+/#) != nil,
                  let patch = Int(version.dropFirst(4)), patch >= 283,
                  !env.contains("claude-config-dir") else { throw FixError.overridden }
            guard try !ClaudePolicy.load(files).managed else { throw FixError.overridden }
        case .npm, .pnpm:
            guard files.knownVersions.contains(fix.rawValue) else { throw FixError.unknownVersion }
            guard fix == .npm ? files.npmSupported : files.pnpmSupported else { throw FixError.version }
            guard !env.contains("npm-config-userconfig"),
                  !env.contains("npm-config-" + fix.ageKey),
                  !env.contains("npm-config-" + fix.ageKey + "-exclude") else { throw FixError.overridden }
            if fix == .npm {
                guard !env.contains("npm-config-before") else { throw FixError.overridden }
            } else {
                guard !env.contains("xdg-config-home"), !env.contains("npm-config-globalconfig"),
                      !env.contains("pnpm-config-minimum-release-age") else { throw FixError.overridden }
                if let rc = try files.read(.npmrc) {
                    do {
                        if try ConfigEdit(.pnpm, input: rc, undo: nil).record.previous != nil {
                            throw FixError.npmrcOverride
                        }
                    } catch FixError.invalidWait { throw FixError.invalidOverride }
                    catch FixError.invalid { throw FixError.invalidNpmrc }
                }
            }
        }
    }

    static func improves(from old: CheckState, to new: CheckState) -> Bool {
        !(old == .attention && new == .unknown) && level(new) < level(old)
    }

    static func level(_ state: CheckState) -> Int {
        switch state {
        case .normal: 0
        case .unknown, .unchecked: 1
        case .attention: 2
        case .high: 3
        }
    }

    private static func risk(_ status: SourceStatus) -> Int {
        status == .observed(true) ? 2 : status == .observed(false) ? 0 : 1
    }
}
