import SwiftUI

struct Overview: View {
    let model: Checkup

    private func open(_ item: Priority) {
        if item.id == "skills" { model.page = .skills; return }
        if let index = model.tools.firstIndex(where: { $0.id == item.id }) {
            model.tool = index
            model.page = .access
        } else if let index = model.settings.firstIndex(where: { $0.id == item.id }) {
            model.setting = index
            model.page = .system
        }
    }

    var body: some View {
        let rows = Priority.topThree(model.priorities)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 32) {
                dial
                VStack(alignment: .leading, spacing: 8) {
                    if let date = model.checkedAt {
                        HStack {
                            Text("This Mac  /")
                            Text(date, style: .time)
                        }.note(12)
                    }
                    model.headline.font(.system(size: 26, weight: .semibold))
                    if !model.isSample {
                        if !model.accessChecked {
                            Text("AI Access · Not checked").note()
                        } else if model.lastWasAutomatic && !model.projectFolders.isEmpty {
                            model.projectTime.note()
                        } else if model.projectFolders.isEmpty {
                            Text("We checked the default settings and running sessions of the AI tools we support. Individual projects may differ.").note()
                        } else {
                            Text("We compared the folders you selected with the default settings of supported AI tools. Running sessions were checked separately.").note()
                        }
                    } else if let first = rows.first {
                        if let tool = model.tools.first(where: { $0.id == first.id }) {
                            Text(tool.action).note()
                        } else if let setting = model.settings.first(where: { $0.id == first.id }) {
                            Text(setting.reason).note()
                        }
                    }
                    HStack(spacing: 18) {
                        Status(state: .attention, count: model.pending)
                        if let unknown = model.priorities.first(where: { $0.state == .unknown }) {
                            Button { open(unknown) } label: {
                                HStack(spacing: 3) {
                                    Status(state: .unknown, count: model.unknown)
                                    Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                                }
                            }.accessibilityIdentifier("first-unknown")
                        } else {
                            Status(state: .unknown, count: 0)
                        }
                        Status(state: .normal, count: model.normal)
                    }.padding(.top, 7)
                    if model.allowedCount > 0 { Text("Reminders off (\(model.allowedCount))").note(12) }
                }
            }.padding(.horizontal, 10).padding(.bottom, 24)

            if !rows.isEmpty {
                HStack {
                    Text("Suggested for review").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("By potential impact").note(12)
                }.padding(.bottom, 10)
                VStack(spacing: 0) {
                    ForEach(rows, id: \.id) { item in
                        if item != rows.first { Divider() }
                        if item.id == "skills" {
                            row(item, Page.skills.icon, "Review agent skills", "\(model.count(.skills) ?? 0) skills to review", .skills)
                        } else if let tool = model.tools.first(where: { $0.id == item.id }) {
                            row(item, item.state == .high ? "terminal" : "folder", tool.action, tool.summary, .access, tool)
                        } else if let setting = model.settings.first(where: { $0.id == item.id }) {
                            row(item, Page.system.icon, setting.name, setting.reason, .system)
                        }
                    }
                }.card()
            }
        }
    }

    private func segmentColor(_ state: CheckState) -> Color {
        switch state {
        case .high: .warning
        case .attention: .pending
        case .normal: .good
        case .unknown, .unchecked: .unknown
        }
    }

    private var dial: some View {
        ZStack {
            let items = model.priorities
            let total = items.count
            ForEach(items.indices, id: \.self) { i in
                let color = segmentColor(items[i].state)
                Circle().trim(from: 0.06 / CGFloat(total), to: 0.94 / CGFloat(total))
                    .stroke(color, lineWidth: 9)
                    .rotationEffect(.degrees(Double(i) * 360 / Double(total) - 90))
            }
            VStack(spacing: 0) {
                Text(verbatim: "\(model.pending)").font(.system(size: 54, design: .serif))
                Text("Review").note(12)
            }
        }.frame(width: 138, height: 138).padding(9).accessibilityHidden(true)
    }

    private func row(_ item: Priority, _ icon: String, _ title: LocalizedStringKey,
                     _ detail: LocalizedStringKey, _ page: Page, _ tool: Tool? = nil) -> some View {
        Button { open(item) } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Color.gold)
                    .frame(width: 36, height: 36).background(Color.wash, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    if let tool, !model.isSample {
                        HStack(spacing: 6) {
                            Text(verbatim: tool.name).fontWeight(.semibold)
                            Text(title)
                            if let folder = tool.folderName {
                                Text(verbatim: folder).note(12).lineLimit(1).truncationMode(.middle)
                            }
                            if tool.currentProcess { Text("Running session").note(12) }
                        }
                    } else { Text(title).fontWeight(.semibold) }
                    Text(detail).note()
                }
                Spacer(minLength: 0)
                if item.state == .high {
                    Status(state: .high)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.warning)).fixedSize()
                } else {
                    Text(page.title).note(12).fixedSize()
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, 18).frame(minHeight: 73).contentShape(Rectangle())
        }.accessibilityIdentifier(item.id)
    }
}
