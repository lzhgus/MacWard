import SwiftUI
import UserNotifications

@main
struct MacWardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: delegate.model, show: delegate.show)
        } label: {
            if delegate.model.newIssues, let icon = NSImage(named: "MenuBarIcon") {
                Image(nsImage: icon.addingIssueDot()).accessibilityLabel(Text("MacWard, new issues"))
            } else {
                Image("MenuBarIcon", label: Text(verbatim: "MacWard"))
                    .accessibilityLabel(Text(verbatim: "MacWard"))
            }
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView(model: delegate.model) }
    }
}

private let minimumWindowSize = NSSize(width: 960, height: 640)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let model = Checkup()
    private let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: minimumWindowSize),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: true
    )

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        if let page = Page.notificationTarget(for: response.actionIdentifier) {
            await show(page)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.mainWindowIsFrontmost = { [weak window] in NSApp.isActive && window?.isKeyWindow == true }
        window.delegate = self
        window.title = "MacWard"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        // Keep SwiftUI's content-dependent sizing off the window itself.
        let content = NSView(frame: NSRect(origin: .zero, size: minimumWindowSize))
        let host = NSHostingView(rootView: MainView(model: model))
        host.sizingOptions = []
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        window.contentView = content
        window.minSize = minimumWindowSize
        let frameName = "MacWardMain"
        if model.isolated || !window.setFrameUsingName(frameName) { window.center() }
        if !model.isolated { window.setFrameAutosaveName(frameName) }
        let launch = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = launch?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin { window.makeKeyAndOrderFront(nil) }
        model.updates.refresh(cacheOnly: true)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        for timer in model.checkTimers(target: self, selector: #selector(tick)) {
            RunLoop.main.add(timer, forMode: .default)
        }
    }

    @objc private func sleeping(_ notification: Notification) { model.willSleep() }
    @objc private func woke(_ notification: Notification) { model.didWake() }
    @objc private func tick(_ timer: Timer) { model.checkIfDue() }

    func windowDidBecomeKey(_ notification: Notification) { model.clearBadge() }

    func show(_ page: Page) {
        model.page = page
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(model.page)
        return false
    }
}

extension Color {
    private static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let canvas = pair(0xfaf9f5, 0x1e1d1b)
    static let sidebar = pair(0xefede6, 0x252420)
    static let paper = pair(0xfffefa, 0x2b2926)
    static let rule = pair(0xdedad1, 0x47433e)
    static let ink = pair(0x2e2922, 0xf5f0e5)
    static let muted = pair(0x635c53, 0xbcb6ab)
    static let gold = pair(0x92511a, 0xf1b878)
    static let onGold = pair(0xffffff, 0x302115)
    static let wash = pair(0xf7e8d4, 0x493421)
    static let warning = pair(0xac4018, 0xff9968)
    static let pending = pair(0xc67d31, 0xefaf62)
    static let good = pair(0x306752, 0x90ceb1)
    static let addedLine = pair(0xe4f5e9, 0x19392e)
    static let addedWord = pair(0xa5e3b8, 0x256244)
    static let removedLine = pair(0xfdeae7, 0x47282a)
    static let removedWord = pair(0xfab5ae, 0x833940)
    static let unknown = pair(0x928a80, 0x908880)
}

extension View {
    func card(radius: CGFloat = 12) -> some View {
        background(Color.paper, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(Color.rule, lineWidth: 0.75))
    }

    func note(_ size: CGFloat = 13) -> some View {
        font(.system(size: size)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
    }

    func actionStyle(primary: Bool = false) -> some View {
        font(.system(size: 13, weight: .medium)).padding(.horizontal, 15).padding(.vertical, 8)
            .foregroundStyle(primary ? Color.onGold : .ink)
            .background(primary ? Color.gold : .paper, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(primary ? Color.clear : .rule, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

extension CheckState {
    var symbol: String {
        switch self {
        case .high: "exclamationmark.triangle.fill"
        case .attention: "eye"
        case .normal: "checkmark.circle"
        case .unknown: "questionmark.circle"
        case .unchecked: "circle"
        }
    }
}

struct Status: View {
    let state: CheckState
    var count: Int?

    private var label: (Text, Color) {
        switch state {
        case .high: (Text("Warning"), .warning)
        case .attention: (count.map { Text("\($0) to review") } ?? Text("Review"), .gold)
        case .normal: (count.map { Text("\($0) normal") } ?? Text("Normal"), .good)
        case .unknown: (count.map { Text("\($0) unverified") } ?? Text("Unverified"), .muted)
        case .unchecked: (Text("Not checked yet"), .muted)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: state.symbol).accessibilityHidden(true)
            label.0
        }
        .font(.system(size: 12, weight: state == .high ? .semibold : .regular)).foregroundStyle(label.1)
        .accessibilityElement(children: .combine)
    }
}

struct ReminderButton: View {
    let model: Checkup
    let reminder: Reminder

    var body: some View {
        let allowed = model.reminderState(reminder) == .allowed
        HStack(spacing: 10) {
            Button {
                model.toggleReminder(reminder)
            } label: {
                Text(allowed ? "Remind me again" : "Stop reminding me").actionStyle()
            }
            .fixedSize()
            .accessibilityHint(allowed ? Text("") : Text("This only stops reminders. The risk is still there."))
            Text("This only stops reminders. The risk is still there.").note(12)
        }
    }
}

private struct MainView: View {
    @Bindable var model: Checkup
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Color.rule.frame(width: 0.5)
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Text(model.page.title).font(.system(size: 19, weight: .semibold))
                    Spacer()
                    if model.isSample {
                        Text("Sample data").note(12)
                    }
                    if model.page == .access && model.accessEnabled && !model.isSample {
                        Button {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.allowsMultipleSelection = true
                            panel.resolvesAliases = false
                            panel.canCreateDirectories = false
                            panel.begin { result in
                                if result == .OK { model.changeProjects(adding: panel.urls.map(\.path)) }
                            }
                        } label: {
                            Label("Check project folder", systemImage: "folder.badge.plus").actionStyle()
                        }.disabled(model.isChecking)
                    }
                    if model.timedOut && model.page != .updates { Text("Some checks timed out.").note(12) }
                    headerButton
                }
                .padding(.horizontal, 30).frame(height: 58)
                Color.rule.frame(height: 0.5)
                if model.page == .access && model.accessEnabled && !model.isSample {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rules last checked \(RuleReview.date.formatted(date: .long, time: .omitted)) for Claude Code \(RuleReview.claude), Codex \(RuleReview.codex), Pi \(RuleReview.pi), Gemini CLI \(RuleReview.gemini), Grok Build \(RuleReview.grok) and Antigravity CLI (agy) \(RuleReview.agy). Newer versions may work differently. MacWard can only detect custom settings folders set in your shell while a session is running.").note(12)
                        if model.tools.contains(where: { $0.finding?.agent == .agy }) {
                            Text("For agy, MacWard can’t see cloud policies, whether your account has Auto, project or shared rules, or changes made with /permissions during a session.").note(12)
                        }
                        if model.claudeVersionMissing {
                            Text("We couldn’t read your version of Claude Code.").note(12)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 32).padding(.top, 12)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        content.frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 32).padding(.vertical, 24)
                    }
                    .id(model.page)
                    .onChange(of: model.jump?.token) {
                        guard let jump = model.jump else { return }
                        DispatchQueue.main.async { proxy.scrollTo(jump.id, anchor: .center) }
                    }
                    .onChange(of: model.selectedSettingID) { _, id in
                        guard model.page == .system, let id else { return }
                        // Wait for the expanded row to acquire its new height.
                        DispatchQueue.main.async {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .background(Color.canvas)
        .font(.system(size: 14)).foregroundStyle(Color.ink).tint(.gold)
        .buttonStyle(.plain)
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
    }

    private var sidebar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40).accessibilityHidden(true)
                Text(verbatim: "MacWard").font(.system(size: 17, weight: .semibold))
                Spacer()
            }.padding(.leading, 8).padding(.top, 70).padding(.bottom, 26)
            ForEach(Array(Page.allCases.enumerated()), id: \.element) { index, page in
                let selected = model.page == page
                Button {
                    model.page = page
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: page.icon).frame(width: 18).foregroundStyle(selected ? Color.gold : .ink)
                        Text(page.title).fontWeight(selected ? .semibold : .regular)
                            .lineLimit(1).minimumScaleFactor(0.9)
                        Spacer(minLength: 0)
                        if let count = model.count(page), count > 0 {
                            Text(verbatim: "\(count)").note(12)
                        }
                    }
                    .padding(.horizontal, 9).frame(height: 40).contentShape(Rectangle())
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 8).fill(Color.paper).shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        }
                    }
                }
                .accessibilityLabel(Text(page.title))
                .accessibilityValue(model.count(page).map { Text(verbatim: String($0)) } ?? Text(""))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Spacer()
            Color.rule.frame(height: 0.5)
            Label(model.updates.enabled ? "Compared on this Mac" : "On this Mac only", systemImage: "lock")
                .note(12).frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .padding(.horizontal, 13).padding(.bottom, 12).frame(width: 196).background(Color.sidebar)
    }

    @ViewBuilder private var headerButton: some View {
        if model.page == .updates {
            if model.updates.enabled && !model.isSample {
                TimelineView(.explicit([Date.now, model.updates.retryAt].compactMap { $0 }.sorted())) { _ in
                    Button { model.updates.refresh() } label: {
                        Label("Check again", systemImage: "arrow.clockwise").actionStyle()
                    }.disabled(model.updates.busy || (model.updates.retryAt ?? .distantPast) > .now)
                        .keyboardShortcut("r")
                }
            }
        } else if model.isChecking {
            checking
        } else if model.checkedAt != nil {
            Button { model.scan() } label: {
                Label(model.page == .access ? "Scan again" : "Check again", systemImage: "arrow.clockwise")
                    .actionStyle(primary: model.page == .overview)
            }.keyboardShortcut("r")
        }
    }

    private var checking: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text("Checking…").note()
        }
    }

    private func checkupFact(_ icon: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Color.gold)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).note()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        if model.checkedAt == nil && model.page != .updates {
            VStack(spacing: 20) {
                VStack(spacing: 10) {
                    Image(systemName: "circle").font(.system(size: 54, weight: .ultraLight))
                        .foregroundStyle(Color.unknown).accessibilityHidden(true)
                    model.headline.font(.system(size: 26, weight: .semibold))
                    if model.isSample {
                        Text("Preview AI access, skills and system settings with sample data.")
                            .note().multilineTextAlignment(.center)
                    }
                }
                VStack(spacing: 0) {
                    checkupFact("hand.raised", "No system permissions needed",
                                "macOS may ask only if you choose a project folder or turn on notifications.")
                    Divider()
                    checkupFact("desktopcomputer", "Checked on this Mac",
                                "No account needed. Your results aren’t uploaded.")
                    Divider()
                    if model.skillsEnabled {
                        checkupFact("doc.text.magnifyingglass", "Skill records stay on this Mac",
                                    "The first check saves copies of small text files for comparison. Turn off Skill Changes in Settings to delete them.")
                    } else {
                        checkupFact("slider.horizontal.3", "Nothing changes without you",
                                    "You’ll see each change and confirm it first.")
                    }
                }.card()
                VStack(spacing: 10) {
                    Button { model.scan() } label: {
                        Label("Run checkup", systemImage: "magnifyingglass").actionStyle(primary: true)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isChecking)
                    Text("You can also open MacWard from the menu bar.").note(12)
                }
            }
            .frame(maxWidth: 560).frame(maxWidth: .infinity, minHeight: 460)
        } else {
            switch model.page {
            case .overview: Overview(model: model)
            case .access:
                if model.accessChecked { AccessView(model: model) }
                else { Text("Not checked").note() }
            case .skills: SkillsView(model: model)
            case .system: SystemView(model: model)
            case .updates: UpdateView(updates: model.updates)
            }
        }
    }
}

private struct MenuPanel: View {
    let model: Checkup
    let show: (Page) -> Void
    @State private var anchor = NSView()
    // Closing the window directly leaves the menu bar item thinking it is open, so the next click does nothing.
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @State private var collapsed: Set<Page> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 5) {
                let warning = model.priorities.contains { $0.state == .high }
                Label {
                    if model.isChecking { Text("Checking…") } else { model.headline.bold() }
                } icon: {
                    Image(systemName: warning ? CheckState.high.symbol : model.state.symbol)
                        .foregroundStyle(warning ? Color.warning : .ink)
                }
                HStack(spacing: 5) {
                    if let date = model.checkedAt {
                        Text("Checked \(date.formatted(date: .abbreviated, time: .shortened))")
                        Text(verbatim: "·")
                    }
                    Text(model.frequency.title)
                }.note(12)
                if model.lastWasAutomatic && model.accessChecked && !model.projectFolders.isEmpty {
                    model.projectTime.note(12)
                }
                if model.timedOut { Text("Some checks timed out.").note(12) }
                if model.isSample { Text("Sample data").note(12) }
            }.padding(8)
            Divider()
            let height = [Page.access, .system].reduce(CGFloat(124)) { total, page in
                total + (collapsed.contains(page) ? 0 : CGFloat(model.menuItems(page).count) * (page == .access ? 48 : 32))
            }
            ScrollView {
                VStack(spacing: 0) {
                    group(.access)
                    Button {
                        dismiss()
                        show(.skills)
                    } label: {
                        HStack {
                            Label(Page.skills.title, systemImage: Page.skills.icon).bold()
                            Spacer()
                            if let report = model.skills {
                                if report.state == .unknown { Status(state: .unknown) }
                                else { Text(verbatim: "\(model.count(.skills) ?? 0)").monospacedDigit() }
                            } else { Text("Not checked").note(12) }
                        }.padding(.leading, 21).padding(.trailing, 8).frame(height: 31).contentShape(Rectangle())
                    }.keyboardShortcut("3")
                    group(.system)
                    Button {
                        dismiss()
                        show(.updates)
                    } label: {
                        HStack {
                            Label(Page.updates.title, systemImage: Page.updates.icon).bold()
                            Spacer()
                            if let count = model.count(.updates) {
                                Text("\(count) available").note(12)
                            }
                        }.padding(.leading, 21).padding(.trailing, 8).frame(height: 31).contentShape(Rectangle())
                    }.keyboardShortcut("5")
                }
            }.frame(height: min(244, height))
            Divider()
            Button { model.scan() } label: {
                line("Check now", "arrow.clockwise", "⌘R")
            }.keyboardShortcut("r").disabled(model.isChecking)
            TimelineView(.explicit([Date.now, model.pausedUntil].compactMap { $0 }.sorted())) { _ in
                if let until = model.pausedUntil, model.pauseActive {
                    Button { model.pause(hours: 0) } label: {
                        line("Resume reminders", "bell", String(localized: "Paused until \(until.formatted(date: .abbreviated, time: .shortened))"))
                    }.keyboardShortcut("p", modifiers: [.command, .option])
                        .accessibilityHint(Text("Paused until \(until.formatted(date: .abbreviated, time: .shortened))"))
                } else {
                    Menu {
                        Button("1 hour") { model.pause(hours: 1) }
                        Button("1 day") { model.pause(hours: 24) }
                        Button("1 week") { model.pause(hours: 168) }
                    } label: {
                        line("Pause reminders", "moon", "⌥⌘P")
                    }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                        .keyboardShortcut("p", modifiers: [.command, .option])
                }
            }
            Divider()
            Button { dismiss(); show(.overview) } label: {
                line("Open MacWard", "macwindow", "⌘1")
            }.keyboardShortcut("1")
            Button {
                dismiss()
                NSApp.activate()
                openSettings()
            } label: {
                line("Settings…", "gearshape", "⌘,")
            }.keyboardShortcut(",")
            Button { open("blob/main/README.md") } label: {
                line("User guide", "questionmark.circle", "⌘?")
            }.keyboardShortcut("/", modifiers: [.command, .shift])
            Button { open("issues") } label: {
                line("Report a problem", "bubble.left", "⇧⌘F")
            }.keyboardShortcut("f", modifiers: [.command, .shift])
            Divider()
            Button { NSApp.terminate(nil) } label: {
                line("Quit MacWard", "power", "⌘Q")
            }.keyboardShortcut("q")
        }
        .buttonStyle(PanelButtonStyle()).padding(10).frame(width: 356)
        .onMoveCommand { direction in
            switch direction {
            case .down: NSApp.keyWindow?.selectNextKeyView(nil)
            case .up: NSApp.keyWindow?.selectPreviousKeyView(nil)
            default: break
            }
        }
        .background(Color.paper).foregroundStyle(Color.ink).tint(.gold)
        .background(PanelAnchor(view: anchor))
        .onAppear { model.clearBadge() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let panel = anchor.window, note.object as? NSWindow === panel { model.clearBadge() }
        }
        .onExitCommand { dismiss() }
    }

    private struct PanelAnchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private func open(_ path: String) {
        dismiss()
        NSWorkspace.shared.open(URL(string: "https://github.com/lzhgus/MacWard/" + path)!)
    }

    private func group(_ page: Page) -> some View {
        let rows = model.menuItems(page)
        let closed = collapsed.contains(page)
        return VStack(spacing: 0) {
            Button {
                if closed { collapsed.remove(page) } else { collapsed.insert(page) }
            } label: {
                HStack {
                    Image(systemName: closed ? "chevron.right" : "chevron.down").font(.caption)
                    Label(page.title, systemImage: page.icon).bold()
                    Spacer()
                    Text(verbatim: "\(rows.count)").monospacedDigit()
                }.padding(.horizontal, 8).frame(height: 31).contentShape(Rectangle())
            }
            .accessibilityLabel(Text(page.title) + Text(verbatim: " \(rows.count)"))
            .accessibilityValue(closed ? Text("Collapsed") : Text("Expanded"))
            .onKeyPress(.leftArrow) { collapsed.insert(page); return .handled }
            .onKeyPress(.rightArrow) { collapsed.remove(page); return .handled }
            if !closed {
                ForEach(rows, id: \.id) { row in
                    Button {
                        dismiss()
                        model.locate(row.id, on: page)
                        show(page)
                    } label: {
                        HStack(spacing: 6) {
                            Status(state: row.state).fixedSize()
                            if let tool = model.tools.first(where: { $0.id == row.id }) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tool.title)
                                    HStack(spacing: 5) {
                                        if !tool.name.isEmpty { Text(verbatim: tool.name) }
                                        if let name = tool.folderName { Text(verbatim: name).truncationMode(.middle) }
                                        else if tool.currentProcess { Text("Running session") }
                                    }.note(11)
                                }
                            } else if let item = model.settings.first(where: { $0.id == row.id }) {
                                Text(item.name)
                                Spacer(minLength: 0)
                                Text(item.displayValue).note(11)
                            }
                            Spacer(minLength: 0)
                        }.lineLimit(1).padding(.leading, 17).padding(.trailing, 6)
                            .frame(height: page == .access ? 48 : 32).contentShape(Rectangle())
                    }
                }
            }
        }
    }

    private func line(_ title: LocalizedStringKey, _ icon: String, _ keys: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).frame(width: 18).accessibilityHidden(true)
            Text(title)
            Spacer()
            Text(verbatim: keys).note(12).accessibilityHidden(true)
        }.padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
    }
}

private struct PanelButtonStyle: PrimitiveButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(.plain)
            .background(hovered ? Color.wash : .clear, in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovered = $0 }
            .focusable()
            .onKeyPress(.return) { configuration.trigger(); return .handled }
    }
}
