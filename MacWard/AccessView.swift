import SwiftUI

struct AccessView: View {
    @Bindable var model: Checkup
    @State private var expanded = false

    @State private var showNormal = false

    @State private var pending: FixPlan?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.isSample {
                if !model.projectFolders.isEmpty { model.projectTime.note(12) }
                ForEach(model.projectFolders, id: \.self) { folder in
                    let name = displayPath((folder as NSString).lastPathComponent)
                    let notices = model.projectNotices[folder, default: []]
                    HStack(spacing: 8) {
                        Image(systemName: "folder").foregroundStyle(Color.gold)
                        Text(verbatim: name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(displayPath(folder))
                        if !model.isChecking {
                            if let index = model.tools.firstIndex(where: { $0.scope.folder == folder }) {
                                Button {
                                    expanded = false
                                    model.tool = index
                                    if model.reminderState(model.tools[index].reminder) == .allowed { model.showMuted = true }
                                } label: {
                                    Label("View differences", systemImage: "chevron.right").note(12)
                                }
                            } else if model.projectNotices[folder] != nil && notices.isEmpty && !model.incompleteRoots.contains(folder) {
                                Text("We found no differences from the defaults for the risks we checked.").note(12)
                            }
                        }
                        Spacer()
                        Button { model.changeProjects(removing: folder) } label: {
                            Label("Remove", systemImage: "minus.circle").note(12)
                        }.disabled(model.isChecking).accessibilityLabel(Text("Remove \(name)"))
                    }
                    if model.incompleteRoots.contains(folder) {
                        Label("This may not be the top-level project folder. Results may be incomplete.", systemImage: "info.circle").note(12)
                    }
                    ForEach(notices.indices, id: \.self) { index in
                        Label { Text(notices[index].message) } icon: { Image(systemName: "info.circle") }.note(12)
                    }
                    if let note = model.tools.first(where: { $0.scope.folder == folder && !$0.issues.isEmpty }) {
                        Label { Text(note.summary) } icon: { Image(systemName: "questionmark.circle") }.note(12)
                    }
                }
                if let notice = model.fixNotice { Text(notice).note() }
                HStack {
                    ForEach(model.undoable, id: \.self) { fix in
                        Button {
                            pending = model.undoPlan(fix)
                        } label: {
                            Text(fix == .claude ? "Undo Claude Code change" : fix == .npm ? "Undo npm change" : "Undo pnpm change").actionStyle()
                        }.disabled(model.isChecking)
                    }
                }
            }
            if let selected = selectedToolIndex(model.tool, in: model.tools.indices) {
                toolBrowser(selected)
                    .onAppear { model.reconcileSelection() }
                    .onChange(of: model.showMuted) { model.reconcileSelection() }
            } else {
                Text("No supported AI tools found.").note()
            }
            if !model.uncheckedTools.isEmpty {
                Text("Not checked yet: \(model.uncheckedTools.formatted(.list(type: .and))). MacWard doesn’t support these tools yet.").note(12)
            }
        }
        .onChange(of: pending != nil) { model.previewing = pending != nil }
        .onDisappear { model.previewing = false }
        .alert(Text(pending?.undo == true ? "Undo this change?" : "Make this change?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { plan in
            Button("Cancel", role: .cancel) {}
            Button { Task { await model.confirm(plan) } } label: { Text(plan.undo ? "Undo" : "Confirm change") }
        } message: { plan in
            Text(verbatim: plan.confirmation)
        }
    }

    private func toolBrowser(_ selected: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let count = Set(model.tools.map(\.name).filter { !$0.isEmpty }).count
            if count == 1 {
                Text("Found 1 tool. These results show what AI can do, not what it has done.").note()
            } else if count > 1 {
                Text("Found \(count) tools. These results show what AI can do, not what it has done.").note()
            }
            if !model.isSample {
                if model.projectFolders.isEmpty {
                    Text("Individual projects may use different settings.").note()
                } else {
                    Text("Only differences from the default settings are shown for each project.").note()
                }
                Text("We only checked the options used when the AI tool started. We can’t see later changes in a chat or permissions set in the app.").note(12)
            }
            HStack(alignment: .top, spacing: 22) {
                VStack(spacing: 6) {
                    let active = model.tools.indices.filter { model.reminderState(model.tools[$0].reminder) != .allowed }
                    let normal = active.filter { model.tools[$0].state == .normal && model.tools[$0].scope.folder == nil && !model.isSample }
                    let allowed = model.tools.indices.filter { model.reminderState(model.tools[$0].reminder) == .allowed }
                    ForEach(active, id: \.self) { index in
                        if index == normal.first {
                            Button {
                                showNormal.toggle()
                            } label: {
                                Label("Normal results (\(normal.count))", systemImage: showNormal ? "chevron.down" : "chevron.right")
                                    .font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            }
                        }
                        if showNormal || !normal.contains(index) || index == selected {
                            toolRow(index, selected: selected)
                        }
                    }
                    if !allowed.isEmpty {
                        DisclosureGroup("Reminders off (\(allowed.count))", isExpanded: $model.showMuted) {
                            ForEach(allowed, id: \.self) { index in toolRow(index, selected: selected) }
                        }.padding(.horizontal, 8)
                    }
                }
                .frame(width: 242)
                .accessibilityElement(children: .contain)
                Group {
                    if model.tools[selected].issues.isEmpty { details(model.tools[selected]) }
                    else { projectIssues(model.tools[selected]) }
                }
                .accessibilityElement(children: .contain)
                // Keeps the details in view next to a long list, like CSS position: sticky.
                .visualEffect { content, proxy in
                    let room = (proxy.bounds(of: .named("tools"))?.height ?? 0) - proxy.size.height
                    return content.offset(y: min(max(0, 12 - proxy.frame(in: .scrollView).minY), max(0, room)))
                }
            }
            .coordinateSpace(.named("tools"))
        }
    }

    private func projectIssues(_ tool: Tool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: tool.folderName ?? "").fontWeight(.semibold).lineLimit(1)
            model.projectTime.note(12)
            Status(state: .unknown)
            ForEach(tool.issues.indices, id: \.self) { i in
                Text(tool.issues[i].message).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).card()
    }

    private func toolRow(_ index: Int, selected: Int) -> some View {
        let tool = model.tools[index]
        return Button {
            model.tool = index
            expanded = false
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if !tool.name.isEmpty { Text(verbatim: tool.name).fontWeight(.semibold) }
                    if let name = tool.folderName {
                        Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                    }
                    if tool.currentProcess && !model.isSample { Text("Running session").note(12) }
                }
                if let change = tool.finding?.difference {
                    Text(change.label).note(12).multilineTextAlignment(.leading)
                }
                if model.reminderState(tool.reminder) == .changed { Text("Things have changed").note(12) }
                HStack(spacing: 5) {
                    Text(tool.title).note(12)
                    Spacer(minLength: 0)
                    Status(state: tool.state).fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(11).contentShape(Rectangle())
            .background {
                if index == selected {
                    Color.clear.card(radius: 8).shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                }
            }
        }
        .id(tool.id)
        .accessibilityIdentifier("tool-\(index)")
        .accessibilityAddTraits(index == selected ? .isSelected : [])
    }

    private func details(_ tool: Tool) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: tool.name).note(12)
                    if let name = tool.folderName { Text(verbatim: name).fontWeight(.medium).lineLimit(1) }
                    if tool.currentProcess && !model.isSample { Text("Running session").note(12) }
                    Spacer()
                    if model.reminderState(tool.reminder) == .allowed { Text("Reminders off").note(12) }
                    if model.reminderState(tool.reminder) == .changed { Text("Things have changed").note(12) }
                    Status(state: tool.state)
                }
                if tool.scope.folder != nil { model.projectTime.note(12) }
                Text(tool.title).font(.system(size: 20, weight: .semibold))
            }
            if let item = tool.finding, let difference = item.difference, let baseline = item.baseline {
                Text(difference.label).fontWeight(.semibold)
                HStack {
                    Text("Default").note(12)
                    Status(state: baseline)
                    Image(systemName: "arrow.right").accessibilityLabel(Text("In this project"))
                    Status(state: item.state)
                }
                ForEach(item.deltas.indices, id: \.self) { index in
                    let (old, new) = item.deltas[index]
                    HStack {
                        if let target = new.target {
                            Text(verbatim: target == Source.Path.aws.rawValue ? "AWS" :
                                target == Source.Path.gcloud.rawValue ? "Google Cloud" : target)
                        }
                        if let a = old.source.minutes, let b = new.source.minutes {
                            Text("Waiting period  \(a.formatted()) → \(b.formatted()) min")
                        } else {
                            Text(label(new.capability))
                            Text(shortStatus(old.status))
                            Image(systemName: "arrow.right")
                            Text(shortStatus(new.status))
                        }
                    }.note(12)
                }
            }
            if tool.finding != nil || tool.state == .normal {
                Text(tool.summary).fixedSize(horizontal: false, vertical: true)
            }
            if tool.finding?.showsExtraOptionsNote == true {
                Text("This session was started with extra options, so it may have more access than shown here.").note().fixedSize(horizontal: false, vertical: true)
            }
            if let reminder = tool.reminder { ReminderButton(model: model, reminder: reminder) }
            if let finding = tool.finding {
                ForEach(Fix.allCases, id: \.self) { fix in
                    if let plan = finding.fixes[fix] {
                        Button {
                            pending = plan
                        } label: {
                            Text(fix == .claude ? "Ask me first in Claude Code" :
                                    fix == .npm ? "Wait one day in npm" : "Wait one day in pnpm").actionStyle()
                        }.disabled(model.isChecking)
                    } else if let reason = finding.blockedFixes[fix] {
                        Text(reason.message(for: fix)).note(12)
                    }
                }
                if let reason = finding.modeGuidance { Text(reason.message(for: .claude)).note(12) }
                if finding.evidence.contains(where: { $0.status == .symlink }) {
                    Text("The settings file is a link to another file, so we didn’t open it.").note()
                }
                if finding.risk == .sshLogin, let keys = finding.evidence.first(where: { $0.capability == .unprotectedKey }),
                   let count = keys.source.keyCount {
                    if finding.state != .normal || !finding.evidence.contains(where: { $0.capability == .permitsConnection && $0.status == .observed(false) }) {
                        if count == 1 { Text("One sign-in key has no password").note() }
                        else if count > 1 || !keys.source.partial { Text("\(count) sign-in keys without a password").note() }
                    }
                    if keys.source.partial { Text("Some files couldn’t be checked. The count may be incomplete.").note() }
                }
                if finding.risk == .freshPackage {
                    ForEach(finding.evidence.filter { $0.capability == .noWaitingPeriod }, id: \.target) { fact in
                        if let minutes = fact.source.minutes {
                            HStack {
                                Text(verbatim: fact.target ?? "")
                                if minutes == 0 {
                                    Text("New versions can be installed as soon as they’re released")
                                } else {
                                    Text("Wait after release is \(minutes.formatted(.number.precision(.fractionLength(0...4)))) min")
                                }
                            }.font(.callout)
                        }
                    }
                }
                if finding.risk == .cloudCredential {
                    Text("Checked only ~/.aws/credentials and ~/.config/gcloud/application_default_credentials.json. Didn't check ~/.aws/config, gcloud’s credentials.db and legacy_credentials.").note(12)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if tool.state == .high {
                VStack(alignment: .leading, spacing: 6) {
                    Text("These conditions all apply. Changing any one of them reduces the risk.").note(12)
                    ForEach(tool.conditions.indices, id: \.self) { i in
                        HStack {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.gold).accessibilityHidden(true)
                            Text(tool.conditions[i]).fontWeight(.semibold)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(Color.wash, in: RoundedRectangle(cornerRadius: 8))
            }
            if !tool.missing.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Label("What’s still unclear", systemImage: "questionmark.circle")
                        .fontWeight(.semibold)
                    if let finding = tool.finding {
                        ForEach(finding.missing, id: \.self) { capability in
                            let sources = finding.assessments.filter { $0.missing.contains(capability) }
                                .flatMap(\.evidence).filter { $0.capability == capability }
                            HStack(alignment: .top, spacing: 5) {
                                let targets = Set(sources.compactMap(\.target))
                                if targets.count == 1 {
                                    let target = targets.first ?? ""
                                    Text(verbatim: target == Source.Path.aws.rawValue ? "AWS" :
                                        target == Source.Path.gcloud.rawValue ? "Google Cloud" : target)
                                }
                                Text(gap(capability, sources, finding)).fixedSize(horizontal: false, vertical: true)
                            }.note()
                        }
                    } else if tool.missing.contains(.automaticRead) {
                        Text("Can the tool read files without approval?").note()
                    }
                    if tool.finding == nil && tool.missing.contains(.coversCredentialFile) {
                        Text("Can the tool read the key file?").note()
                    }
                }
            }
            if tool.state != .normal {
                if tool.finding == nil { paragraph("What it can access", tool.summary) }
                paragraph("Why it matters", tool.impact)
                VStack(alignment: .leading, spacing: 5) {
                    Text("To lower the risk").fontWeight(.semibold)
                    ForEach(tool.steps.indices, id: \.self) { i in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(verbatim: "\(i + 1).").foregroundStyle(Color.gold).bold()
                            Text(tool.steps[i])
                        }.font(.system(size: 13))
                    }
                }
            }
            Divider()
            DisclosureGroup("Technical details", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if let finding = tool.finding {
                        let versionUnverified = finding.limitation == .version || finding.limitation == .missingVersion
                        if versionUnverified {
                            Text("These details follow the rules we checked. Your version may behave differently.").fixedSize(horizontal: false, vertical: true)
                        }
                        if finding.risk == .sshLogin {
                            Text("Only files directly in ~/.ssh were checked. Keys elsewhere weren’t checked.")
                            Text("Password-protected keys may still work through ssh-agent or Keychain. We didn’t check those or try to connect.")
                        } else if finding.risk == .freshPackage {
                            if finding.scope.folder == nil {
                                Text("Environment variables and project settings may override these values. We didn’t check uv, bun or yarn.")
                            } else {
                                Text("Command-line options and environment variables can override these values. We didn’t check uv, bun or yarn.")
                            }
                        }
                        if finding.usesAuto {
                            Text("This assumes auto mode is available. If the model doesn’t support it or the service disables it, Claude Code falls back to manual mode.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let configured = finding.configured {
                            Text(configured ? "User settings file present" : "No user settings file")
                        }
                        if let mode = finding.sessionFlag, !finding.uncertainSession, !mode.key.isEmpty,
                           finding.agent == .claude || finding.agent == .codex {
                            if mode == .bypass { Text("Skips confirmation (bypass)") }
                            else { Text(verbatim: mode.key) }
                        }
                        ForEach(finding.evidence.indices, id: \.self) { i in
                            let fact = finding.evidence[i]
                            VStack(alignment: .leading, spacing: 2) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label(fact.capability)).fontWeight(.semibold)
                                    if fact.status == .limitedRule {
                                        Text("Only some actions are password-free (restricted rule)")
                                    } else if fact.status == .skipped && !versionUnverified && !finding.missing.contains(fact.capability) {
                                        Text(gap(fact.capability, [fact], finding)).fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        Text(status(fact))
                                    }
                                }
                                HStack(alignment: .top, spacing: 4) {
                                    Text(kind(fact.source.kind))
                                    Text(verbatim: location(fact)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    } else { Text(verbatim: tool.sources) }
                }.font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.ink).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.font(.system(size: 13)).foregroundStyle(Color.gold)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(18).card()
    }

    private func gap(_ cap: Capability, _ evidence: [Evidence], _ finding: Finding) -> LocalizedStringKey {
        let values = evidence.map(\.status)
        if values.contains(.exceptions) { return "Some packages may be exempt. We couldn’t verify which ones." }
        if evidence.contains(where: { $0.status == .classifier && $0.source.kind == .defaults && $0.source.field == .reviewer }) {
            return "By default, Codex may let AI review requests without asking you."
        }
        if values.contains(.classifier) { return "Requests that need review go to AI first, so you may not be asked." }
        if values.contains(.limitedRule) { return "Only some actions can run without a password. Check which ones and what they can change." }
        if values.contains(.changed) { return "A source changed during the check. Check again." }
        let commands = finding.evidence.filter { $0.capability == .automaticCommands }
        if values.contains(.skipped) && !commands.isEmpty && commands.allSatisfy({ $0.status == .observed(false) }) {
            return "The tool can’t run arbitrary commands on its own, so we didn’t check password exemptions."
        }
        if values.contains(.observed(true)) && values.contains(.observed(false)) {
            return "Sources disagree. Review the conflicting settings."
        }
        if values.contains(.unreadable) && cap != .passwordlessHighImpactRule && cap != .plaintextCloudSecret && cap != .unprotectedKey {
            return "We couldn’t safely open the settings file."
        }
        switch cap {
        case .automaticCommands: return "We couldn’t tell when the tool needs to ask before running a command."
        case .permitsAdminTool: return "We couldn’t tell whether this tool is allowed to run commands as an administrator."
        case .passwordlessHighImpactRule: return "We couldn’t check which administrator actions are allowed without a password."
        case .automaticRead: return "We couldn’t tell whether this tool needs to ask before reading files."
        case .coversCredentialFile: return "We couldn’t tell whether this tool can read the file that stores cloud account keys."
        case .automaticSSH: return "We couldn’t tell whether AI can start a sign-in attempt on its own."
        case .permitsSSHClient: return "We couldn’t tell whether the tool can use the sign-in program."
        case .canReadKey: return "We couldn’t tell whether the sign-in program can read the key."
        case .permitsConnection: return "We couldn’t tell whether the tool can connect to the server."
        case .unprotectedKey: return "We couldn’t read a key or recognize its format."
        case .automaticInstall: return "We couldn’t tell whether AI needs to ask before installing packages."
        case .writableDestination: return "We couldn’t tell whether the tool can write to the installation folder."
        case .resolvesNewVersions: return "We couldn’t tell whether the tool can look up new versions online."
        case .noWaitingPeriod: return "We couldn’t verify the installer version or its waiting period."
        case .plaintextCloudSecret: return "We couldn’t read the cloud account key file or recognize its format."
        }
    }

    private func shortStatus(_ status: SourceStatus) -> LocalizedStringKey {
        switch status {
        case .observed(true): "Yes"
        case .observed(false): "No"
        case .classifier: "AI decides"
        default: "Unverified"
        }
    }

    private func label(_ cap: Capability) -> LocalizedStringKey {
        switch cap {
        case .automaticCommands: "Automatic commands"
        case .permitsAdminTool: "Administrator command allowed"
        case .passwordlessHighImpactRule: "Broad passwordless access"
        case .automaticRead: "Automatic reading"
        case .coversCredentialFile: "Access to the key file"
        case .automaticSSH: "Automatic SSH or Git sign-in"
        case .permitsSSHClient: "SSH client allowed"
        case .canReadKey: "Access to the SSH key"
        case .permitsConnection: "Outbound connection allowed"
        case .unprotectedKey: "SSH key without a passphrase"
        case .automaticInstall: "Automatic package installation"
        case .writableDestination: "Writable installation folder"
        case .resolvesNewVersions: "Online version lookup"
        case .noWaitingPeriod: "No waiting period"
        case .plaintextCloudSecret: "Unencrypted cloud account key"
        }
    }

    private func status(_ fact: Evidence) -> LocalizedStringKey {
        switch fact.status {
        case .observed(let yes):
            switch fact.capability {
            case .automaticCommands: yes ? "Can run commands automatically" : "Can’t run arbitrary commands automatically"
            case .permitsAdminTool: yes ? "Can try to run administrator commands" : "Administrator access blocked"
            case .passwordlessHighImpactRule: yes ? "Broad access without a password" : "No broad password exemption found"
            case .automaticRead: yes ? "Can read without asking" : "Can’t read automatically"
            case .coversCredentialFile: yes ? "File is within reach" : "File is outside the allowed area"
            case .plaintextCloudSecret: yes ? "Unencrypted key found" : "No unencrypted key found"
            default: yes ? "Yes" : "No"
            }
        case .exceptions: "Exemptions need review"
        case .classifier: "AI reviews each request (classifier)"
        case .unreadable: "Unreadable"
        case .symlink: "The settings file is a link to another file, so we didn’t open it."
        case .unsupported: "Unrecognized or uncertain"
        case .skipped: "Not queried"
        case .changed: "Changed"
        default: "Unverified"
        }
    }

    private func kind(_ kind: Source.Kind) -> LocalizedStringKey {
        switch kind {
        case .defaults: "Default"
        case .managed: "Managed policy"
        case .session: "Running session"
        case .keys: "SSH key headers"
        case .sudo: "sudo rules"
        case .aws, .gcloud: "Cloud account key file"
        default: "Settings file"
        }
    }

    private func location(_ fact: Evidence) -> String {
        let source = fact.source
        let line = source.line.map { ":\($0)" } ?? ""
        let path = (source.path?.rawValue ?? "") + line
        let target = fact.target == source.path?.rawValue ? nil : fact.target
        return [path, source.field?.rawValue, target].compactMap { $0 }.joined(separator: " ")
    }

    private func paragraph(_ title: LocalizedStringKey, _ body: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold)
            Text(body).note()
        }
    }
}
