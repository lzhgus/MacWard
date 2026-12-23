import SwiftUI

extension SystemItem {
    var name: LocalizedStringKey {
        switch check {
        case .firewall: "Firewall"
        case .screen: "Screen Sharing"
        case .disk: "FileVault"
        case .updates: "Automatic Updates"
        case .login: "Automatic Login"
        case .wake: "Require Password After Sleep"
        case .remote: "Remote Login"
        case .files: "File Sharing"
        case .drop: "AirDrop"
        case .airplay: "AirPlay Receiver"
        case .gate: "Gatekeeper"
        case .sip: "System Integrity Protection"
        }
    }

    var displayValue: LocalizedStringKey {
        switch value {
        case .on: "On"
        case .off: "Off"
        case .unavailable: "Can’t read"
        case .changing: "Conversion in progress"
        case .custom: "Custom configuration"
        case .incomplete: "Not fully enabled"
        case .immediate: "Immediately"
        case .seconds(1): "1 second"
        case .seconds(let delay): "\(delay) seconds"
        case .everyone: "Everyone"
        case .contacts: "Contacts Only"
        }
    }

    var path: LocalizedStringKey {
        switch check {
        case .firewall: "System Settings › Network › Firewall"
        case .screen: "General › Sharing › Screen Sharing"
        case .disk: "Privacy & Security › FileVault"
        case .updates: "General › Software Update"
        case .login: "Users & Groups"
        case .wake: "Lock Screen"
        case .remote: "General › Sharing › Remote Login"
        case .files: "General › Sharing › File Sharing"
        case .drop, .airplay:
            if #available(macOS 27, *) { "General › AirDrop & Continuity" }
            else { "General › AirDrop & Handoff" }
        case .gate: "Privacy & Security"
        case .sip: "System Information › Software"
        }
    }

    var reason: LocalizedStringKey {
        if state == .unknown {
            switch (check, value) {
            case (.airplay, .on):
                return "AirPlay Receiver is on. Check who can connect at the location below."
            case (.airplay, _):
                return "No reliable receiver preference was available. Check AirPlay Receiver manually."
            case (.disk, .changing):
                return "Disk conversion is still in progress. Check FileVault again when it finishes."
            case (.sip, .custom):
                return "SIP uses a custom configuration. Review the protection status in System Information."
            case (.screen, _), (.files, _), (.remote, _):
                return "The service status couldn’t be read. Check its switch in General → Sharing."
            case (.updates, _), (.login, _), (.drop, _):
                return "A required preference was missing or unreadable. Verify it at the location below."
            default:
                return "The system didn’t return a recognized status. Verify it at the location below."
            }
        }
        switch check {
        case .firewall: return "The firewall can limit unwanted incoming connections."
        case .screen:
            return state == .normal ? "Screen Sharing is off."
                : "Turn off Screen Sharing when no one needs to view this Mac."
        case .disk: return "Disk encryption helps protect data if your Mac is lost."
        case .updates:
            return state == .normal ? "Automatic downloads and installation of system and security updates are enabled."
                : "Enable automatic downloads and installation of system and security updates."
        case .login:
            return state == .normal ? "Automatic login is off."
                : "Turn off automatic login to require authentication at startup."
        case .wake:
            return state == .normal ? "A password is required within one minute of waking."
                : "Require a password within one minute of waking."
        case .remote:
            return state == .normal ? "Remote Login is off."
                : "Turn off Remote Login when you don’t need remote terminal access."
        case .files:
            return state == .normal ? "File Sharing is off."
                : "Avoid sharing files unintentionally."
        case .drop:
            return state == .normal ? "AirDrop is not open to everyone."
                : "Limit AirDrop to contacts or turn it off."
        case .airplay: return "AirPlay Receiver is off."
        case .gate: return "Check where apps come from."
        case .sip: return "Restrict changes to protected system files."
        }
    }

    private var panel: String? {
        switch check {
        case .firewall: "com.apple.Network-Settings.extension"
        case .screen, .remote, .files: "com.apple.Sharing-Settings.extension"
        case .disk, .gate: "com.apple.settings.PrivacySecurity.extension"
        case .updates: "com.apple.Software-Update-Settings.extension"
        case .login: "com.apple.Users-Groups-Settings.extension"
        case .wake: "com.apple.Lock-Screen-Settings.extension"
        case .drop, .airplay: "com.apple.AirDrop-Handoff-Settings.extension"
        case .sip: nil
        }
    }

    @MainActor
    func openSettings() {
        let workspace = NSWorkspace.shared
        guard let panel else {
            workspace.open(URL(fileURLWithPath: "/System/Applications/Utilities/System Information.app"))
            return
        }
        guard let url = URL(string: "x-apple.systempreferences:\(panel)"), workspace.open(url) else {
            workspace.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
            return
        }
    }
}

struct SystemView: View {
    @Bindable var model: Checkup
    @State private var showAllowed = false

    var body: some View {
        let active = model.settings.indices.filter { model.reminderState(model.settings[$0].reminder) != .allowed }
        let allowed = model.settings.indices.filter { model.reminderState(model.settings[$0].reminder) == .allowed }
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                ForEach([CheckState.attention, .unknown, .normal], id: \.self) { state in
                    Status(state: state, count: active.filter { model.settings[$0].state == state }.count)
                }
                Spacer()
                Text("Select a row for its settings location").note(12)
            }
            if !active.isEmpty { rows(active) }
            if !allowed.isEmpty {
                DisclosureGroup("Reminders off (\(allowed.count))", isExpanded: $showAllowed) {
                    rows(allowed)
                }
            }
        }
    }

    private func rows(_ indices: [Int]) -> some View {
        VStack(spacing: 0) {
            ForEach(indices, id: \.self) { index in
                if index != indices.first { Divider() }
                section(model.settings[index], index: index).id(model.settings[index].id)
            }
        }.card()
    }

    private func section(_ item: SystemItem, index: Int) -> some View {
        let open = model.setting == index
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                model.setting = open ? nil : index
            } label: {
                HStack(spacing: 14) {
                    Text(item.name).fontWeight(.semibold)
                    Spacer()
                    Text(item.displayValue).note()
                    if model.reminderState(item.reminder) == .changed { Text("Things have changed").note(12) }
                    Status(state: item.state)
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption).frame(width: 16).accessibilityHidden(true)
                }.frame(height: 41).contentShape(Rectangle())
            }
            .accessibilityIdentifier(item.id)
            .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
            if open {
                if let reminder = item.reminder {
                    ReminderButton(model: model, reminder: reminder)
                }
                Text(item.reason).note()
                HStack(spacing: 14) {
                    Text(item.path).fontWeight(.semibold)
                    Button { item.openSettings() } label: {
                        Label(item.id == "sip" ? "View System Information" : "View System Settings",
                              systemImage: "arrow.up.right").actionStyle()
                    }.accessibilityIdentifier("open-\(item.id)")
                }.padding(.bottom, 14)
            }
        }.padding(.horizontal, 16)
    }
}
