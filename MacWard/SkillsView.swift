import SwiftUI

struct SkillsView: View {
    let model: Checkup
    @State private var selected: String?
    @State private var normal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let notice = model.skillNotice {
                Label(notice, systemImage: "exclamationmark.circle").note()
            }
            if let report = model.skills {
                header(report)
                if !report.complete {
                    Label("Some skills couldn’t be checked. Check again to refresh the results.", systemImage: "questionmark.circle").note()
                }
                if let first = report.rows.first {
                    browser(report.rows, selected: report.rows.first { $0.id == selected } ?? first)
                } else if report.complete {
                    Text("No skills found for supported tools.").note()
                }
            } else if model.isChecking && model.skillsEnabled {
                Text("Checking…").note()
            } else { Text("Not checked").note() }
        }
        .multilineTextAlignment(.leading)
    }

    private func header(_ report: SkillReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let count = report.rows.filter(\.bulk).count
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Skills found: \(report.rows.count)").fontWeight(.semibold)
                    if let date = report.recordedAt {
                        Text("First recorded \(date.formatted(date: .abbreviated, time: .shortened))").note(12)
                    }
                }
                Spacer(minLength: 0)
                if count > 0 {
                    Button { Task { await model.reviewSkills() } } label: {
                        Text("Mark all without signals as reviewed (\(count))").actionStyle()
                    }.disabled(model.isChecking || model.isSample)
                }
            }
            Text("Changes are relative to the first check or your last review. Earlier issues may go unnoticed.").note(12)
            Text("Skips synced and hidden skill folders, bundled plugin skills, commands and system skills.").note(12)
            if model.lastWasAutomatic && !model.projectFolders.isEmpty {
                Text("Automatic checks keep the last results for project folders.").note(12)
            }
        }
    }

    private func browser(_ rows: [SkillRow], selected current: SkillRow) -> some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(spacing: 6) {
                ForEach(rows.filter { $0.state != .normal }) { row in
                    item(row, active: current.id == row.id)
                }
                let unchanged = rows.filter { $0.state == .normal }
                if !unchanged.isEmpty {
                    DisclosureGroup("Normal results (\(unchanged.count))", isExpanded: $normal) {
                        ForEach(unchanged) { row in item(row, active: current.id == row.id) }
                    }.padding(.horizontal, 8)
                }
            }.frame(width: 242).accessibilityElement(children: .contain)
            details(current)
                .id(current.id)
                .accessibilityElement(children: .contain)
                .visualEffect { content, proxy in
                    let room = (proxy.bounds(of: .named("skills"))?.height ?? 0) - proxy.size.height
                    return content.offset(y: min(max(0, 12 - proxy.frame(in: .scrollView).minY), max(0, room)))
                }
        }.coordinateSpace(.named("skills"))
    }

    private func item(_ row: SkillRow, active: Bool) -> some View {
        Button { selected = row.id } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: row.snapshot.displayName).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Status(state: row.state).fixedSize()
                }
                if let location = row.snapshot.locations.first {
                    let path = (location.path as NSString).deletingLastPathComponent
                    let home = model.isSample ? "/Users/Demo" : model.home
                    Text(verbatim: displayPath(path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)).note(12)
                }
                reason(row).note(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(11).contentShape(Rectangle())
            .background {
                if active { Color.clear.card(radius: 8).shadow(color: .black.opacity(0.09), radius: 2, y: 1) }
            }
        }.accessibilityAddTraits(active ? .isSelected : [])
    }

    private func reason(_ row: SkillRow) -> Text {
        if let signal = row.assessment.previous.first ?? row.assessment.signals.first(where: { $0.id.high }) ?? row.assessment.signals.first {
            return Text(signal.id.title)
        }
        if row.invalid { return Text("Record unreadable") }
        if row.assessment.added { return Text("New skill") }
        if !row.snapshot.complete { return Text("Incomplete check") }
        if row.assessment.changes.isEmpty { return Text("No changes") }
        return Text("Files changed: \(row.assessment.changes.count)")
    }

    private func details(_ row: SkillRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: row.snapshot.displayName).font(.system(size: 20, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(minLength: 0)
                Status(state: row.state).fixedSize()
            }
            Text(verbatim: displayPath(row.id)).note(12).textSelection(.enabled)
            if let date = row.recordedAt {
                Text("Compared with \(date.formatted(date: .abbreviated, time: .shortened))").note(12)
            }
            ForEach(Agent.allCases.filter(row.snapshot.agents.contains), id: \.self) { agent in
                let status = row.commands[agent] ?? .unreadable
                Group {
                    if status == .observed(true) {
                        Text("\(agent.rawValue) can run commands without asking on this Mac.")
                    } else if status == .observed(false) {
                        Text("\(agent.rawValue) normally asks before running commands on this Mac.")
                    } else {
                        Text("We couldn’t verify whether \(agent.rawValue) can run commands without asking.")
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if row.invalid { Text("The record couldn’t be read. Review the skill to save a new record.").note() }
            if !row.snapshot.complete { Text("The check was incomplete. You can’t mark this skill as reviewed yet.").note() }
            if row.assessment.added { Text("New skill").fontWeight(.semibold) }
            if !row.assessment.changes.isEmpty {
                Text("Files changed: \(row.assessment.changes.count)").fontWeight(.semibold)
                SkillFiles(changes: row.assessment.changes)
            } else if row.recordedAt != nil && row.snapshot.complete {
                Text("No changes").note()
            }
            if row.state == .high {
                Text("Pause use of this skill. Compare it with its source and move it out of the skills folder in Finder if you don’t need it.")
                    .note()
            }
            if !row.assessment.previous.isEmpty {
                Text("The previous record contained suspicious code that no longer appears in this version.").note()
                signals(row.assessment.previous)
            }
            signals(row.assessment.signals)
            if row.snapshot.locations.count > 1 {
                DisclosureGroup("Skill locations") {
                    ForEach(row.snapshot.locations, id: \.path) { location in
                        Text(verbatim: displayPath(location.path)).note(12).textSelection(.enabled)
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(row) }.fixedSize()
                VStack(alignment: .leading) { actions(row) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).card()
    }

    @ViewBuilder private func actions(_ row: SkillRow) -> some View {
        if row.canReview {
            Button { Task { await model.reviewSkills(row.id) } } label: {
                Text("Mark as reviewed").actionStyle(primary: true)
            }.disabled(model.isChecking || model.isSample)
        }
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.id, isDirectory: true)])
        } label: { Text("Show in Finder").actionStyle() }.disabled(model.isSample || !row.snapshot.complete)
    }

    private func signals(_ values: [SkillSignal]) -> some View {
        ForEach(values.indices, id: \.self) { index in
            let signal = values[index]
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(signal.id.title).fontWeight(.semibold)
                Text(signal.id.detail).note()
                if signal.replacement {
                    Text("This replacement file suggests the original script may have run. On macOS, researchers observed device information being sent. They saw credential theft and backdoors only on Windows.").note()
                }
                Text(verbatim: displayPath(signal.path) + (signal.line.map { ":\($0)" } ?? ""))
                    .note(12).textSelection(.enabled)
                if let snippet = signal.snippet {
                    Text(verbatim: snippet).font(.system(size: 12, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }
}

private extension SkillSignal.ID {
    var title: LocalizedStringKey {
        switch self {
        case .knownFile: "Known file match"
        case .encodedCode: "Encoded script"
        case .autoRun: "Automatic script"
        case .bundledModules: "Bundled packages"
        case .nativeProgram: "Bundled program"
        case .hiddenText: "Hidden characters"
        case .temporaryHost: "Temporary web address"
        case .keysAndNetwork: "Credentials and network access"
        case .grantsCommands: "Commands without approval"
        case .ownHooks: "Automatic actions"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .knownFile: "The file matches one listed in a report on malicious skills."
        case .encodedCode: "This script contains a long encoded string and code that can run or unpack other code."
        case .autoRun: "The skill asks the AI tool to run a script automatically."
        case .bundledModules: "The skill includes a node_modules folder. Check where the packages came from."
        case .nativeProgram: "The skill includes a compiled program. Check its source before using it."
        case .hiddenText: "Invisible characters can hide text or change its reading order."
        case .temporaryHost: "This address uses a temporary hosting service. Check where it leads."
        case .keysAndNetwork: "The same script refers to saved credentials and includes network requests."
        case .grantsCommands: "Once this skill is active, Claude Code can run commands without asking you first."
        case .ownHooks: "This skill can run its own commands automatically at certain times, such as before the AI uses a tool."
        }
    }
}

private struct SkillFiles: View {
    let changes: [SkillChange]
    @State private var viewer = SkillDiff.Viewer()
    @State private var preferred: String?

    var body: some View {
        let files = changes.filter { $0.path == "SKILL.md" } + changes.filter { $0.path != "SKILL.md" }
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(files, id: \.path) { change in
                SkillChangeView(change: change, viewer: viewer, preferred: change.path == preferred)
                    .id([change.path, change.before?.hash, change.after?.hash, change.kind.rawValue])
            }
        }
        .task {
            if preferred == nil { preferred = try? await viewer.preferred(in: files) }
        }
    }
}

private struct SkillChangeView: View {
    let change: SkillChange
    let viewer: SkillDiff.Viewer
    let preferred: Bool
    @State private var manual: Bool?
    @State private var counts: SkillDiff.Counts?
    @State private var diff: SkillDiff?

    private var title: LocalizedStringKey {
        switch change.kind {
        case .added: "Added"
        case .removed: "Removed"
        case .modified: "Modified"
        case .permission: change.after?.executable == true ? "Now executable" : "No longer executable"
        case .link: "Link changed"
        }
    }

    var body: some View {
        let expanded = manual ?? preferred
        DisclosureGroup(isExpanded: Binding(get: { manual ?? preferred }, set: { manual = $0 })) {
            if let diff {
                VStack(alignment: .leading, spacing: 5) {
                    if diff.newExecutable { Label("Now executable", systemImage: "terminal").foregroundStyle(Color.gold) }
                    if let lines = diff.lines {
                        if lines.isEmpty { Text("Empty file").note(12) }
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(lines.indices, id: \.self) { index in
                                DiffRow(line: lines[index])
                            }
                        }
                    } else {
                        if change.kind != .permission {
                            Text(SkillRules.secret(change.path) ? "Content changed. No copy was saved." : "Content changed. Line comparison unavailable.").note(12)
                        }
                        Text("\(diff.before ?? 0) → \(diff.after ?? 0) bytes").note(12)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else { ProgressView().controlSize(.small) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: displayPath(change.path)).fontWeight(.medium)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let counts {
                    HStack(spacing: 5) {
                        if counts.additions > 0 {
                            Text(verbatim: "+\(counts.additions)").foregroundStyle(Color.good)
                        }
                        if counts.removals > 0 {
                            Text(verbatim: "−\(counts.removals)").foregroundStyle(Color.warning)
                        }
                    }.font(.system(size: 12, weight: .medium).monospacedDigit()).fixedSize()
                }
                Text(title).note(12).fixedSize()
            }
        }
        .task(id: expanded) {
            if !expanded {
                diff = nil
                if counts != nil { return }
            }
            if let result = try? await viewer.diff(change, expanded: expanded), !Task.isCancelled {
                counts = result.counts
                if expanded { diff = result }
            }
        }
    }
}

private struct DiffRow: View {
    let line: SkillDiff.Line
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
    }

    @ViewBuilder private var content: some View {
        if case .folded(let count) = line.kind {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    Text("Unchanged lines: \(count)")
                }
                .font(.system(size: 12)).foregroundStyle(Color.gold).padding(5)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if expanded {
                LazyVStack(spacing: 0) {
                    ForEach(line.folded.indices, id: \.self) { i in DiffContent(line: line.folded[i]) }
                }
            }
        } else {
            DiffContent(line: line)
        }
    }
}

private struct DiffContent: View {
    let line: SkillDiff.Line

    private var content: AttributedString {
        var text = AttributedString(line.text)
        for range in line.highlights {
            if let start = AttributedString.Index(range.lowerBound, within: text),
               let end = AttributedString.Index(range.upperBound, within: text) {
                text[start..<end].backgroundColor = line.kind == .added ? Color.addedWord : Color.removedWord
            }
        }
        return text
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map(String.init) ?? "")
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.muted)
            .frame(width: 29, alignment: .trailing)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            number(line.oldNumber)
            number(line.newNumber)
            Text(verbatim: line.kind == .added ? "+" : line.kind == .removed ? "−" : "")
                .fontWeight(.semibold).foregroundStyle(line.kind == .added ? Color.good : Color.warning)
                .frame(width: 10)
            VStack(alignment: .leading, spacing: 3) {
                Text(content)
                    .fontWeight(line.command ? .semibold : .regular)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if line.missingNewline { Text("No newline at end of file").note(12) }
                if line.command { Label("Command", systemImage: "terminal").note(12) }
                if !line.hosts.isEmpty {
                    Label { Text(verbatim: line.hosts.joined(separator: ", ")).textSelection(.enabled) }
                        icon: { Image(systemName: "globe") }.note(12)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.ink)
        .padding(.trailing, 6).padding(.vertical, 3)
        .background(line.kind == .added ? Color.addedLine : line.kind == .removed ? Color.removedLine : Color.clear)
    }
}
