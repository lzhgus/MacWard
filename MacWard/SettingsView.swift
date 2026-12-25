import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @Bindable var model: Checkup
    @Environment(\.scenePhase) private var phase

    private func command(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(verbatim: value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
        }
    }

    var body: some View {
        Form {
            Section("Checkups") {
                Picker(selection: $model.frequency) {
                    ForEach(Frequency.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text("Automatic checks")
                    Text("After your first check, MacWard checks while open. Project folders are skipped.")
                }.pickerStyle(.menu)
                Toggle(isOn: Binding(get: { model.updates.enabled }, set: { model.updates.setEnabled($0) })) {
                    Text("Check for app updates")
                    Text(UpdateView.privacy).fixedSize(horizontal: false, vertical: true)
                }.disabled(model.isSample)
            }
            Section("Reminders") {
                Toggle(isOn: Binding(get: { model.notifications }, set: { value in
                    Task { await model.setNotifications(value) }
                })) {
                    Text("Notify me about new issues")
                    Text("Notifications show only a count, without file locations or app names.")
                }.disabled(model.requesting || model.denied)
                if model.denied {
                    Text("Notifications aren’t allowed. You can turn them on for MacWard in System Settings.")
                    Button("View System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                }
                Toggle(isOn: Binding(get: { model.login == .enabled }, set: model.setLogin)) {
                    Text("Open MacWard at login")
                    Text("Starts in the menu bar without opening a window.")
                }
                if model.login == .requiresApproval || model.loginFailed {
                    Text("Check MacWard under Login Items in System Settings.")
                    Button("View System Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
            }.disabled(model.isSample || model.isolated)
            Section {
                Toggle("AI Access", isOn: Binding(get: { model.accessEnabled }, set: { model.setEnabled($0) }))
                Toggle(isOn: Binding(get: { model.skillsEnabled }, set: { model.setSkillsEnabled($0) })) {
                    Text("Skill Changes")
                    Text("Save local copies of small text files to compare skills. Turning this off deletes all skill records.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.skillsEnabled, let notice = model.skillNotice { Text(notice).note(12) }
                ForEach(SystemCheck.Group.allCases, id: \.self) { group in
                    DisclosureGroup {
                        ForEach(group.checks, id: \.self) { check in
                            let blocked = check == .stealth && !model.enabledChecks.contains(.firewall)
                            Toggle(check.name, isOn: Binding(get: { !blocked && model.enabledChecks.contains(check) },
                                                            set: { model.setEnabled($0, checks: [check]) }))
                                .disabled(blocked)
                        }
                    } label: {
                        let count = group.checks.filter {
                            model.enabledChecks.contains($0) && ($0 != .stealth || model.enabledChecks.contains(.firewall))
                        }.count
                        Toggle(isOn: Binding(get: { count > 0 }, set: { model.setEnabled($0, checks: group.checks) })) {
                            Text(group.title)
                            Text("\(count) of \(group.checks.count) enabled")
                        }
                    }
                }
            } header: {
                Text("What to check")
            } footer: {
                Text("Checks you turn off are marked “Not checked” and don’t count as normal.")
            }.disabled(model.isChecking || model.isSample)
            Section("Command Line and MCP") {
                if let setup = CommandSetup(app: Bundle.main.bundleURL) {
                    Text("Run a command in Terminal to set up read-only checks. Only the MacWard app can mark skills as reviewed.")
                        .fixedSize(horizontal: false, vertical: true)
                    command("Link macward in ~/.local/bin (must be on PATH)", setup.link)
                    command("Connect Claude Code", setup.claude)
                    command("Connect Codex", setup.codex)
                    Text("MacWard doesn’t upload results. An AI tool that requests them over MCP may send them to its provider.")
                        .note(12).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Move MacWard to Applications and reopen it before setting up the command line or MCP.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped).toggleStyle(.switch).tint(.gold)
        .frame(width: 540, height: 620)
        .task(id: phase) {
            if !model.isSample && !model.isolated { await model.refreshControls() }
        }
    }
}
