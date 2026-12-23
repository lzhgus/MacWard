import SwiftUI

extension SystemCheck.Group {
    var title: LocalizedStringKey {
        switch self {
        case .login: "Login & Lock Screen"
        case .sharing: "Firewall & Sharing"
        case .updates: "macOS Updates"
        case .protection: "System Protection"
        case .developer: "Developer"
        }
    }
}

extension SystemCheck {
    var name: LocalizedStringKey {
        switch self {
        case .firewall: "Firewall"
        case .screen: "Screen Sharing"
        case .disk: "FileVault"
        case .stealth: "Firewall Stealth Mode"
        case .printing: "Printer Sharing"
        case .download: "Download Updates Automatically"
        case .install: "Install macOS Updates Automatically"
        case .security: "Security Responses & System Files"
        case .store: "App Store Automatic Updates"
        case .strength: "SSH Key Strength"
        case .forwarding: "SSH Agent Forwarding"
        case .hostCheck: "SSH Host Verification"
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
}

extension SystemItem {
    var name: LocalizedStringKey { check.name }

    var displayValue: LocalizedStringKey {
        switch value {
        case .on: "On"
        case .off: "Off"
        case .unavailable, .symlink: "Can’t read"
        case .changing: "Conversion in progress"
        case .custom: "Custom configuration"
        case .incomplete: "Not fully enabled"
        case .remoteAccess: "Remote access on"
        case .scoped: "Selected servers only"
        case .defaultOff: "Off by default"
        case .defaultAsk: "Ask by default"
        case .acceptNew: "Accept new hosts"
        case .weak: "Weak key found"
        case .strong: "No weak keys found"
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
        case .stealth: "Network › Firewall › Options"
        case .printing: "General › Sharing › Printer Sharing"
        case .download, .install, .security: "General › Software Update"
        case .store: "App Store › Settings › Automatic Updates"
        case .strength: "~/.ssh/*.pub"
        case .forwarding: "SSH client settings › ForwardAgent"
        case .hostCheck: "SSH client settings › StrictHostKeyChecking"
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
            case (_, .symlink):
                return "This file is a symbolic link. MacWard doesn’t follow it."
            case (.strength, _):
                return "We couldn’t verify the strength of the public keys in your SSH folder."
            case (.forwarding, _), (.hostCheck, _):
                return "We couldn’t verify this SSH setting. A file may be unreadable or a rule may depend on how you connect."
            case (.printing, _), (.stealth, _), (.download, _), (.install, _), (.security, _), (.store, _):
                return "macOS has no record of this setting, or your organization manages it."
            case (.login, _), (.drop, _):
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
        case .stealth:
            return "Stealth mode helps keep this Mac from responding to unexpected network probes."
        case .printing:
            if value == .remoteAccess { return "The printing service allows remote access. Check who needs access even if printer sharing is off." }
            return state == .normal ? "Printer sharing is off." : "Other people may be able to use printers shared by this Mac."
        case .download:
            if failures.contains(SystemCheck.automaticCheck) {
                return "This Mac won’t check for updates automatically."
            }
            return "Downloading updates in advance makes them ready to install sooner."
        case .install:
            return "Automatic installation helps keep macOS up to date."
        case .security:
            return "This checks security responses and system files. It doesn’t verify newer Background Security Improvements."
        case .store:
            return "This setting covers only apps from the App Store."
        case .strength:
            return state == .normal ? "We checked public keys only. They may not have matching private keys on this Mac."
                : "We found a DSA key or an RSA key under 2048 bits. Consider replacing it if you still use it."
        case .forwarding:
            if value == .defaultOff { return "SSH turns off agent forwarding by default." }
            if value == .scoped { return "Agent forwarding is enabled for selected servers. Only use it with servers you trust." }
            return state == .normal ? "Your SSH settings turn off agent forwarding."
                : "A server you connect to may use your keys to sign in elsewhere. Consider limiting forwarding to servers you trust."
        case .hostCheck:
            if value == .defaultAsk { return "By default, SSH asks before trusting a new server and refuses connections if its key changes." }
            if value == .scoped { return "SSH relaxes identity checks for selected servers. Only make exceptions for servers you trust." }
            if value == .acceptNew { return "SSH accepts new servers automatically but rejects changed host keys." }
            return state == .normal ? "SSH checks the server’s identity."
                : "SSH may connect even if a server’s identity has changed. Consider asking before connecting."
        case .login:
            return state == .normal ? "Automatic login is off."
                : "Turn off automatic login to require authentication at startup."
        case .wake:
            return wakeReason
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
        case .firewall, .stealth: "com.apple.Network-Settings.extension"
        case .screen, .remote, .files, .printing: "com.apple.Sharing-Settings.extension"
        case .disk, .gate: "com.apple.settings.PrivacySecurity.extension"
        case .download, .install, .security: "com.apple.Software-Update-Settings.extension"
        case .login: "com.apple.Users-Groups-Settings.extension"
        case .wake: "com.apple.Lock-Screen-Settings.extension"
        case .drop, .airplay: "com.apple.AirDrop-Handoff-Settings.extension"
        case .sip, .store, .strength, .forwarding, .hostCheck: nil
        }
    }

    @MainActor
    func openSettings() {
        let workspace = NSWorkspace.shared
        guard let panel else {
            if check == .sip { workspace.open(URL(fileURLWithPath: "/System/Applications/Utilities/System Information.app")) }
            if check == .store { workspace.open(URL(fileURLWithPath: "/System/Applications/App Store.app")) }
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
    @State private var expandedInfo: SystemInfo.Kind?

    var body: some View {
        let active = model.settings.indices.filter { model.reminderState(model.settings[$0].reminder) != .allowed }
        let allowed = model.settings.indices.filter { model.reminderState(model.settings[$0].reminder) == .allowed }
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                ForEach([CheckState.attention, .unknown, .normal], id: \.self) { state in
                    Status(state: state, count: active.filter { model.settings[$0].state == state }.count)
                }
                Spacer()
                if let date = model.checkedAt {
                    Text("Checked \(date.formatted(date: .abbreviated, time: .shortened))").note(12)
                }
            }
            ForEach(SystemCheck.Group.allCases, id: \.self) { group in
                let indices = group.checks.compactMap { check in active.first { model.settings[$0].check == check } }
                if !indices.isEmpty {
                    HStack {
                        Text(group.title).fontWeight(.semibold)
                        Spacer()
                        let summary = CheckupSummary(indices.map { model.settings[$0].state })
                        if summary.pending > 0 { Text("\(summary.pending) to review").note(12) }
                        if summary.unknown > 0 { Text("\(summary.unknown) unverified").note(12) }
                        if summary.state == .normal { Text("\(summary.normal) normal").note(12) }
                    }.padding(.top, 8)
                    rows(indices)
                }
            }
            if !allowed.isEmpty {
                DisclosureGroup("Reminders off (\(allowed.count))", isExpanded: $showAllowed) {
                    rows(allowed)
                }
            }
            if !model.information.isEmpty {
                HStack {
                    Text("More Information").fontWeight(.semibold)
                    Spacer()
                    Text("For reference only · Not counted").note(12)
                }.padding(.top, 8)
                VStack(spacing: 0) {
                    ForEach(model.information) { item in
                        if item.id != model.information.first?.id { Divider() }
                        informationRow(item)
                    }
                }.card()
            }
        }
        #if DEBUG
        .onChange(of: allowed, initial: true) {
            if model.isSample && !allowed.isEmpty { showAllowed = true }
        }
        #endif
    }

    private func informationRow(_ item: SystemInfo) -> some View {
        let open = expandedInfo == item.id
        let expandable = item.detail != nil || !item.apps.isEmpty
        let row = HStack(spacing: 12) {
            Text(item.title).fontWeight(.semibold).layoutPriority(1)
            Spacer()
            Text(verbatim: item.value).note().multilineTextAlignment(.trailing)
            if expandable {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.caption).frame(width: 16).accessibilityHidden(true)
            }
        }.frame(minHeight: 41).contentShape(Rectangle())
        return VStack(alignment: .leading, spacing: 6) {
            if expandable {
                Button { expandedInfo = open ? nil : item.id } label: { row }
                    .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
                if open {
                    VStack(alignment: .leading, spacing: 5) {
                        if let detail = item.detail { Text(detail).note() }
                        ForEach(item.apps.indices, id: \.self) { index in
                            Text(verbatim: item.apps[index])
                        }
                    }.padding(.bottom, 14)
                }
            } else { row.accessibilityElement(children: .combine) }
        }.padding(.horizontal, 16)
    }

    private func rows(_ indices: [Int]) -> some View {
        VStack(spacing: 0) {
            ForEach(indices, id: \.self) { index in
                if index != indices.first { Divider() }
                let item = model.settings[index]
                if item.state == .unchecked {
                    HStack {
                        Text(item.name)
                        Spacer()
                        Text("Not checked").note(12)
                    }.frame(minHeight: 41).padding(.horizontal, 16)
                } else {
                    section(item, index: index).id(item.id)
                }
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
                }.frame(minHeight: 41).contentShape(Rectangle())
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
                    if !SystemCheck.Group.developer.checks.contains(item.check) {
                        Button { item.openSettings() } label: {
                            let title: LocalizedStringKey = item.check == .sip ? "View System Information" :
                                item.check == .store ? "Open App Store" : "View System Settings"
                            Label(title, systemImage: "arrow.up.right").actionStyle()
                        }.accessibilityIdentifier("open-\(item.id)")
                    }
                }.padding(.bottom, 14)
            }
        }.padding(.horizontal, 16)
    }
}
