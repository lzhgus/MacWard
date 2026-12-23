import XCTest

final class AssessmentTests: XCTestCase {
    private let a = Scope.project("A")
    private let b = Scope.project("B")

    private func facts(_ risk: Risk, in scope: Scope) -> [Evidence] {
        let conditions: [Capability]
        switch risk {
        case .administrator: conditions = [.automaticCommands, .permitsAdminTool, .passwordlessHighImpactRule]
        case .freshPackage: conditions = [.automaticInstall, .writableDestination, .resolvesNewVersions, .noWaitingPeriod]
        case .cloudCredential: conditions = [.automaticRead, .coversCredentialFile, .plaintextCloudSecret]
        case .sshLogin: conditions = [.automaticSSH, .permitsSSHClient, .canReadKey, .permitsConnection, .unprotectedKey]
        }
        return conditions.map { Evidence($0, scope, .observed(true), source: Source(.configuration)) }
    }

    func testEachNecessaryCondition() {
        for risk in Risk.allCases {
            let all = facts(risk, in: a)
            XCTAssertEqual(Assessment(risk, in: a, evidence: all).conclusion, .high)
            for item in all {
                let rest = all.filter { $0 != item }
                let condition = item.capability
                func evaluate(_ status: SourceStatus) -> Assessment {
                    Assessment(risk, in: a, evidence: rest + [Evidence(condition, a, status, source: Source(.configuration))])
                }
                XCTAssertEqual(evaluate(.observed(false)).conclusion, .ruledOut, "\(condition)")
                XCTAssertEqual(evaluate(.unreadable).conclusion, .unknown)
                XCTAssertEqual(evaluate(.unsupported).conclusion, .unknown)
                XCTAssertEqual(evaluate(.unreadable).missing, [condition])
                let unknown = risk == .freshPackage || condition == .plaintextCloudSecret || condition == .unprotectedKey
                XCTAssertEqual(evaluate(.unsupported).state, unknown ? .unknown : .attention)
                XCTAssertEqual(Assessment(risk, in: a, evidence: rest).conclusion, .unknown)
                let split = rest + [Evidence(condition, b, .observed(true), source: Source(.configuration))]
                for project in [a, b, .user] {
                    XCTAssertNotEqual(Assessment(risk, in: project, evidence: split).conclusion, .high)
                }
            }
        }
    }

    func testUserPolicyAppliesToBothProjectsAndOnlyOneDisablesAutomation() {
        for risk in Risk.allCases {
            let policy = Array(facts(risk, in: .user).dropFirst())
            let action = risk.requirements[0]
            let both = policy + [a, b].map { Evidence(action, $0, .observed(true), source: Source(.configuration)) }
            let changed = policy + [Evidence(action, a, .observed(false), source: Source(.configuration)), both.last!]
            for project in [a, b] {
                XCTAssertEqual(Assessment(risk, in: project, evidence: both).conclusion, .high)
            }
            let disabled = Assessment(risk, in: a, evidence: changed)
            XCTAssertEqual(disabled.conclusion, .ruledOut)
            let standalone = risk == .administrator || risk == .cloudCredential
            XCTAssertEqual(disabled.state, standalone ? .attention : .normal)
            XCTAssertEqual(disabled.concerns, standalone ? [risk.requirements.last!] : [])
            XCTAssertEqual(Assessment(risk, in: b, evidence: changed).conclusion, .high)
        }
    }

    func testExcludedFileKeepsPlaintextFindingAndUnreadableSource() {
        let items = [
            Evidence(.automaticRead, a, .unreadable, source: Source(.configuration)),
            Evidence(.coversCredentialFile, a, .observed(false), source: Source(.configuration)),
            Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.configuration))
        ]
        let result = Assessment(.cloudCredential, in: a, evidence: items)
        XCTAssertEqual(result.conclusion, .ruledOut)
        XCTAssertEqual(result.concerns, [.plaintextCloudSecret])
        XCTAssertEqual(result.missing, [.automaticRead])
        XCTAssertEqual(result.state, .attention)
        XCTAssertEqual(result.evidence, items)
    }

    func testConfirmedCredentialMakesHomeWhileAccessIsUnknown() {
        let result = Assessment(.cloudCredential, in: a, evidence: [
            Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.configuration)),
            Evidence(.automaticRead, a, .unreadable, source: Source(.configuration))
        ])
        let item = Priority("credential", result.state)
        XCTAssertEqual(Priority.topThree([Priority("admin", .high), item]).last, item)
        XCTAssertEqual(result.concerns, [.plaintextCloudSecret])
        XCTAssertEqual(result.missing, [.automaticRead, .coversCredentialFile])
        XCTAssertEqual(result.conclusion, .unknown)
    }

    func testConflictingSourcesAreUnknownRegardlessOfOrder() {
        let all = facts(.administrator, in: a)
        let denial = Evidence(.passwordlessHighImpactRule, .user, .observed(false), source: Source(.managed))
        for input in [all + [denial], [denial] + all] {
            let result = Assessment(.administrator, in: a, evidence: input)
            XCTAssertEqual(result.conclusion, .unknown)
            XCTAssertEqual(result.concerns, [.automaticCommands])
            XCTAssertEqual(result.state, .attention)
            XCTAssertEqual(result.evidence, input)
        }
        let other = Evidence(denial.capability, b, denial.status, source: Source(.configuration))
        XCTAssertEqual(Assessment(.administrator, in: a, evidence: all + [other]).state, .high)
    }

    func testSeparateDenialStillRulesOutCombinationWithConflict() {
        let input = [
            Evidence(.automaticCommands, a, .observed(false), source: Source(.configuration)),
            Evidence(.permitsAdminTool, a, .observed(true), source: Source(.configuration)),
            Evidence(.passwordlessHighImpactRule, a, .observed(true), source: Source(.configuration)),
            Evidence(.passwordlessHighImpactRule, a, .observed(false), source: Source(.managed))
        ]
        let result = Assessment(.administrator, in: a, evidence: input)
        XCTAssertEqual(result.conclusion, .ruledOut)
        XCTAssertEqual(result.missing, [.passwordlessHighImpactRule])
        XCTAssertTrue(result.concerns.isEmpty)
        XCTAssertEqual(result.state, .unknown)
    }

    func testNoEvidenceNeverPassesAndDuplicateOrRenamedSourcesDoNotChangeRisk() {
        for risk in Risk.allCases {
            XCTAssertEqual(Assessment(risk, in: a, evidence: []).state, .unknown)
            let all = facts(risk, in: a)
            let renamed = all.map { Evidence($0.capability, a, $0.status, source: Source(.defaults)) }
            let result = Assessment(risk, in: a, evidence: renamed + renamed)
            XCTAssertEqual(result.evidence, renamed)
            XCTAssertEqual(result.state, .high)
            XCTAssertEqual(result.concerns, Assessment(risk, in: a, evidence: all).concerns)
        }
    }

    func testOnlyExplicitNegativeEvidenceCanClearEveryConcern() {
        for risk in Risk.allCases {
            let negative = facts(risk, in: a).map { Evidence($0.capability, a, .observed(false), source: Source(.managed)) }
            XCTAssertEqual(Assessment(risk, in: a, evidence: negative).state, .normal)
            let partial = Assessment(risk, in: a, evidence: Array(negative.dropLast()))
            XCTAssertEqual(partial.state, risk == .administrator || risk == .cloudCredential ? .unknown : .normal)
            XCTAssertEqual(partial.conclusion, .ruledOut)
            let first = facts(risk, in: a)[0]
            let gaps = Assessment(risk, in: a, evidence: [first])
            XCTAssertEqual(gaps.conclusion, .unknown)
            XCTAssertEqual(gaps.concerns, risk == .administrator ? [first.capability] : [])
        }
    }

    func testUncheckedItemsCannotPassTheCheckup() {
        let summary = CheckupSummary([.normal, .unchecked, .normal])
        XCTAssertEqual(summary.normal, 2)
        XCTAssertEqual(summary.state, .unchecked)
        XCTAssertEqual(CheckupSummary([.unchecked, .attention]).state, .attention)
        XCTAssertEqual(CheckupSummary([.unknown, .unchecked]).state, .unchecked)
        XCTAssertEqual(CheckupSummary([.normal]).state, .normal)
    }

    func testToolSelectionHandlesEmptyAndShortenedLists() {
        XCTAssertNil(selectedToolIndex(0, in: 0..<0))
        XCTAssertEqual(selectedToolIndex(3, in: 0..<1), 0)
        XCTAssertEqual(selectedToolIndex(1, in: 0..<2), 1)
    }

    func testRankingAndLimit() {
        let items = [
            Priority("a", .attention), Priority("b", .high, scope: a),
            Priority("z", .high, currentProcess: true), Priority("d", .high),
            Priority("c", .high), Priority("c", .high), Priority("0", .unknown)
        ]
        XCTAssertEqual(Priority.topThree(items).map(\.id), ["z", "c", "d"])
        XCTAssertEqual(Priority.topThree(items.reversed()), Priority.topThree(items))
        XCTAssertEqual(Priority.topThree([items[0], items[1], items[6]]).map(\.id), ["b", "a"])
        XCTAssertTrue(Priority.topThree([Priority("x", .normal), Priority("y", .unchecked)]).isEmpty)
    }

    func testToolsAndCredentialTargetsCannotCrossPair() {
        let source = Source(.configuration)
        let read = Evidence(.automaticRead, a, .observed(true), source: source, tool: "Claude Code")
        let aws = Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.aws, .aws), target: "aws")
        let clean = Evidence(.plaintextCloudSecret, .user, .observed(false), source: Source(.gcloud, .gcloud), target: "gcloud")
        func covers(_ tool: String, _ file: String, _ value: Bool) -> Evidence {
            Evidence(.coversCredentialFile, a, .observed(value), source: source, tool: tool, target: file)
        }
        let mixed = [read, covers("Codex", "aws", true), aws]
        for tool in ["Claude Code", "Codex"] {
            XCTAssertNotEqual(Assessment(.cloudCredential, in: a, tool: tool, target: "aws", evidence: mixed).state, .high)
        }
        let both = [aws, clean, covers("Claude Code", "aws", true), covers("Claude Code", "gcloud", false)]
        XCTAssertEqual(Assessment(.cloudCredential, in: a, tool: "Claude Code", target: "aws", evidence: both + [read]).state, .high)
        let off = Evidence(.automaticRead, a, .observed(false), source: source, tool: "Claude Code")
        XCTAssertEqual(Assessment(.cloudCredential, in: a, tool: "Claude Code", target: "aws", evidence: both + [off]).state, .attention)
    }

    func testConflictIsNotResolvedByScopeOrSourceOrder() {
        let user = Evidence(.automaticCommands, .user, .observed(false), source: Source(.managed))
        let project = facts(.administrator, in: a)
        for list in [project + [user], [user] + project] {
            let result = Assessment(.administrator, in: a, evidence: list)
            XCTAssertEqual(result.conclusion, .unknown)
            XCTAssertEqual(result.missing, [.automaticCommands])
        }
    }

    func testGapsAfterExclusionAndIncompleteDenial() {
        let off = Evidence(.automaticCommands, a, .observed(false), source: Source(.configuration))
        let gap = Evidence(.automaticCommands, a, .unreadable, source: Source(.managed))
        XCTAssertEqual(Assessment(.administrator, in: a, evidence: [off, gap]).conclusion, .unknown)
        let noRule = Evidence(.passwordlessHighImpactRule, .user, .observed(false), source: Source(.sudo))
        let result = Assessment(.administrator, in: a, evidence: [off, noRule])
        XCTAssertTrue(result.missing.isEmpty)
        XCTAssertEqual(result.state, .normal)
    }

    func testSamplesUseSupportedToolsAndRealFindings() {
        XCTAssertEqual(Set(Tool.samples.map(\.name)), ["Claude Code", "Codex"])
        XCTAssertEqual(Tool.samples.map(\.state), [.high, .attention, .normal])
        XCTAssertEqual(Tool.cloudSample(.observed(false)).state, .normal)
        XCTAssertEqual(Tool.loginSample(.unreadable).state, .unknown)
        XCTAssertEqual(Tool.credentialSample.missing, [.automaticRead, .coversCredentialFile])
        for tool in Tool.samples {
            XCTAssertEqual(tool.finding?.state, tool.state)
        }
    }

    func testStableFindingIdentityAndSessionPriority() {
        var first = Tool.credentialSample
        first.scope = a
        var second = first
        second.scope = b
        var session = first
        session.risk = .administrator
        session.currentProcess = true
        let values = [first, second, session].map { Priority($0.id, $0.state, currentProcess: $0.currentProcess, scope: $0.scope) }
        for input in [values, Array(values.reversed())] {
            XCTAssertEqual(Priority.topThree(input).map(\.id), [session.id, first.id, second.id])
        }
    }

    func testProjectIdentityAndStructuredSources() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }
        let link = dir.appendingPathComponent("Link")
        try files.createSymbolicLink(at: link, withDestinationURL: dir)
        XCTAssertEqual(Scope.project(at: dir), Scope.project(at: link))
        if files.fileExists(atPath: dir.appendingPathComponent("link").path) {
            XCTAssertEqual(Scope.project(at: dir), Scope.project(at: dir.appendingPathComponent("link")))
        }
        let key = UUID().uuidString
        try key.write(to: dir.appendingPathComponent("credentials"), atomically: true, encoding: .utf8)
        let item = Evidence(.plaintextCloudSecret, .user, .observed(true), source: Source(.aws, .aws, line: 1))
        for value in [item, Tool.credentialSample, SystemItem.samples] as [Any] {
            XCTAssertFalse(String(reflecting: value).contains(key))
        }
    }
}
