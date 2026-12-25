import SwiftUI
import ServiceManagement
import UserNotifications

enum Page: CaseIterable {
    case overview, access, skills, system, updates

    static func notificationTarget(for action: String) -> Page? {
        action == UNNotificationDefaultActionIdentifier ? .overview : nil
    }

    var title: LocalizedStringKey {
        switch self {
        case .overview: "Overview"
        case .access: "AI Access"
        case .skills: "Skill Changes"
        case .system: "System Security"
        case .updates: "App Updates"
        }
    }

    var icon: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .access: "text.viewfinder"
        case .skills: "doc.text.magnifyingglass"
        case .system: "desktopcomputer"
        case .updates: "arrow.down.to.line"
        }
    }
}

extension NSImage {
    func addingIssueDot() -> NSImage {
        let image = NSImage(size: size, flipped: false) { [self] bounds in
            draw(in: bounds)
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let dot = CGRect(x: bounds.maxX - 5, y: bounds.maxY - 5, width: 5, height: 5)
            // A transparent gap keeps the dot distinct on either menu bar appearance.
            context.setBlendMode(.clear)
            context.fillEllipse(in: dot.insetBy(dx: -1.25, dy: -1.25))
            context.setBlendMode(.normal)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillEllipse(in: dot)
            return true
        }
        image.isTemplate = true
        return image
    }
}

extension SystemItem {
    var wakeReason: LocalizedStringKey {
        if value == .immediate { return "A password is required immediately after waking." }
        return state == .normal ? "A password is required within one minute of waking."
            : "Require a password within one minute of waking."
    }
}

enum Frequency: Int, CaseIterable {
    case daily = 24, sixHours = 6, manual = 0

    var title: LocalizedStringKey {
        switch self {
        case .daily: "Daily"
        case .sixHours: "Every 6 hours"
        case .manual: "Manual only"
        }
    }
}

@MainActor
struct SystemControls {
    var loginStatus: () -> SMAppService.Status
    var setLogin: (Bool) throws -> Void
    var authorization: () async -> UNAuthorizationStatus
    var request: () async throws -> Bool
    var send: (Int) async -> Void = { _ in }

    static let live = Self(
        loginStatus: { SMAppService.mainApp.status },
        setLogin: { enabled in
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        },
        authorization: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
        request: { try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) },
        send: { count in
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.body = count == 1 ? String(localized: "1 new issue to review") :
                String(localized: "\(count) new issues to review")
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    )
}

@MainActor
@Observable
final class Checkup {
    @ObservationIgnored lazy var updates = AppUpdates(defaults: defaults, home: LocalFiles.current().home,
                                                     sample: isSample, now: now)
    private let controls: SystemControls
    let now: () -> Date
    var frequency: Frequency {
        didSet {
            guard !isSample else { return }
            retryPending = false
            defaults.set(frequency.rawValue, forKey: "frequency")
            if defaults.bool(forKey: "manualCheckCompleted") { schedule(from: checkedAt ?? now()) }
        }
    }
    private(set) var pausedUntil: Date?
    private(set) var login = SMAppService.Status.notRegistered
    private(set) var loginFailed = false
    private(set) var notifications: Bool
    private(set) var denied = false
    private(set) var requesting = false
    private(set) var disabled: Set<String>
    private(set) var accessChecked = false
    var accessEnabled: Bool { !disabled.contains("access") }
    var skillsEnabled: Bool { !disabled.contains("skills") }
    private var scanSkills: Bool {
        #if MACWARD_TESTS
        guard isolated else { return false }
        #endif
        return skillsEnabled
    }
    private var checksEnabled: Bool { accessEnabled || scanSkills || !enabledChecks.isEmpty }
    private(set) var skills: SkillReport?
    private(set) var skillNotice: LocalizedStringKey?
    private var permissions = SkillPermissions()
    private let history: SkillHistory
    let home: String

    var enabledChecks: Set<SystemCheck> {
        Set(SystemCheck.allCases.filter { !disabled.contains($0.rawValue) })
    }

    func pause(hours: Int) {
        clearBadge()
        pausedUntil = hours > 0 ? now().addingTimeInterval(TimeInterval(hours * 3600)) : nil
        if !isSample { defaults.set(pausedUntil, forKey: "pausedUntil") }
    }

    var pauseActive: Bool { pausedUntil.map { $0 > now() } ?? false }

    func refreshControls() async {
        login = controls.loginStatus()
        denied = await controls.authorization() == .denied
        if denied && notifications { await setNotifications(false) }
    }

    func setLogin(_ enabled: Bool) {
        loginFailed = false
        do { try controls.setLogin(enabled) } catch { loginFailed = true }
        login = controls.loginStatus()
    }

    func setNotifications(_ enabled: Bool) async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        if enabled {
            let status = await controls.authorization()
            if status == .notDetermined {
                notifications = (try? await controls.request()) == true
            } else {
                notifications = status == .authorized || status == .provisional
            }
            denied = !notifications
        } else {
            notifications = false
        }
        defaults.set(notifications, forKey: "notify")
    }

    func setEnabled(_ enabled: Bool, checks: [SystemCheck]? = nil) {
        guard !isChecking else { return }
        let ids = checks?.map(\.rawValue) ?? ["access"]
        if enabled { disabled.subtract(ids) } else { disabled.formUnion(ids) }
        if !isSample { defaults.set(Array(disabled), forKey: "disabledChecks") }
        if !accessEnabled {
            permissions = SkillPermissions()
            skills?.apply(permissions)
            accessChecked = false
            tools = []
            projectCheckedAt = nil
            projectNotices = [:]
            incompleteRoots = []
            uncheckedTools = []
            claudeVersionMissing = false
        }
        if !enabledChecks.contains(.firewall) { information.removeAll { $0.id == .firewall } }
        if enabledChecks.isEmpty { information = [] }
        applySettings(settings)
    }

    private func applySettings(_ results: [SystemItem]) {
        let selected = setting.flatMap { settings.indices.contains($0) ? settings[$0].check : nil }
        let enabled = enabledChecks
        settings = SystemCheck.allCases.compactMap { check in
            if !enabled.contains(check) || (check == .stealth && !enabled.contains(.firewall)) {
                return SystemItem(check, .unavailable, .unchecked)
            }
            return results.first { $0.check == check }
        }
        if checkedAt != nil { setting = settings.firstIndex { $0.check == selected } }
    }

    func systemRows(in group: SystemCheck.Group? = nil) -> (indices: [Int], summary: CheckupSummary) {
        let indices = group?.checks.compactMap { check in
            settings.firstIndex { $0.check == check }
        } ?? Array(settings.indices)
        let states = indices.compactMap { index in
            let item = settings[index]
            return reminderState(item.reminder) == .allowed ? nil : item.state
        }
        return (indices, CheckupSummary(states))
    }

    func menuItems(_ page: Page) -> [Priority] {
        guard checkedAt != nil, page != .updates && page != .overview else { return [] }
        let items = priorities.filter { item in
            if item.id == "skills" { return page == .skills }
            return page == (item.order == 0 ? .access : .system)
        }
        return [CheckState.high, .attention, .unknown].flatMap { state in items.filter { $0.state == state } }
    }

    private(set) var jump: (id: String, token: UUID)?
    func locate(_ id: String, on page: Page) {
        self.page = page
        guard menuItems(page).contains(where: { $0.id == id }) else { return }
        if page == .access, let index = tools.firstIndex(where: { $0.id == id }) { tool = index }
        if page == .system { setting = settings.firstIndex { $0.id == id } }
        jump = (id, UUID())
    }

    var page = Page.overview
    var checkedAt: Date?
    var tool = 0
    var showMuted = false
    var setting: Int? = 0
    var selectedSettingID: String? {
        setting.flatMap { settings.indices.contains($0) ? settings[$0].id : nil }
    }

    var projectTime: Text {
        guard let date = projectCheckedAt else { return Text("Project folders haven’t been checked yet.") }
        return Text("Project folders last checked \(date.formatted(date: .abbreviated, time: .shortened))")
    }
    var tools: [Tool] = []
    private(set) var projectFolders: [String] = []
    private(set) var projectNotices: [String: [ProjectNotice]] = [:]
    private(set) var incompleteRoots = Set<String>()
    var settings: [SystemItem] = []
    var information: [SystemInfo] = []
    private(set) var isSample = false
    private(set) var uncheckedTools: [String] = []
    private(set) var claudeVersionMissing = false
    private var scanTask: Task<Void, Never>?
    private(set) var applying = false
    var isChecking: Bool { scanTask != nil || applying }
    var fixNotice: LocalizedStringKey?
    private(set) var undoable: [Fix] = []
    let isolated: Bool

    private let defaults: UserDefaults
    private var allowed: AllowedRisks

    init(defaults: UserDefaults? = nil, controls: SystemControls? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.controls = controls ?? .live
        let files = LocalFiles.current()
        isolated = files.isolated
        home = files.home
        let defaults = defaults ?? files.preferences
        self.defaults = defaults
        history = SkillHistory(SkillRecords(files: files, defaults: defaults))
        disabled = Set(defaults.stringArray(forKey: "disabledChecks") ?? [])
        frequency = Frequency(rawValue: defaults.object(forKey: "frequency") as? Int ?? 24) ?? .daily
        pausedUntil = defaults.object(forKey: "pausedUntil") as? Date
        notifications = defaults.bool(forKey: "notify")
        allowed = AllowedRisks.load(defaults)
        baseline = IssueBaseline(defaults.dictionary(forKey: "issueBaseline") as? [String: Int])
        projectFolders = defaults.stringArray(forKey: "projectFolders") ?? []
        #if DEBUG
        let args = CommandLine.arguments
        if args.contains("--sample") || args.contains("--sample=default") {
            isSample = true
            tools = Tool.samples
            settings = SystemItem.samples
            skills = SkillReport.sample(now().addingTimeInterval(-86400))
        } else if args.contains("--sample=normal") || args.contains("--sample=unknown") || args.contains("--sample=partial") {
            isSample = true
            let claude = args.contains("--sample=partial") ? Tool.credentialSample : Tool.cloudSample(.observed(false))
            let codex = Tool.loginSample(args.contains("--sample=unknown") ? .unreadable : .observed(false))
            tools = [claude, codex]
            settings = SystemItem.normalSamples
        }
        if isSample {
            allowed.records = []
            disabled = []
            notifications = false
            pausedUntil = nil
            information = [SystemInfo.toggle(.guest, false), SystemInfo.account((0, "20 80")),
                           SystemInfo.toggle(.terminal, true)].compactMap { $0 }
        }
        #endif
        if !isSample && frequency != .manual && defaults.bool(forKey: "manualCheckCompleted") {
            nextCheck = now().addingTimeInterval(180)
        }
    }

    @discardableResult
    func changeProjects(adding paths: [String] = [], removing removed: String? = nil) -> Task<Void, Never> {
        guard accessEnabled, !isSample, !applying else { return Task {} }
        if let removed {
            projectFolders.removeAll { $0 == removed }
            baseline.removeProject(removed)
            defaults.set(baseline.levels, forKey: "issueBaseline")
        }
        for path in paths where !projectFolders.contains(path) { projectFolders.append(path) }
        defaults.set(projectFolders, forKey: "projectFolders")
        guard let removed else { return scan() }
        applying = true
        return Task {
            var failed = false
            do { try await history.remove(folder: removed) }
            catch { failed = true }
            applying = false
            await scan().value
            if failed { skillNotice = "Couldn’t delete the skill records for this folder." }
        }
    }

    @discardableResult
    func setSkillsEnabled(_ enabled: Bool) -> Task<Void, Never>? {
        guard !isChecking, !isSample, enabled != skillsEnabled else { return nil }
        if enabled { disabled.remove("skills") } else { disabled.insert("skills") }
        defaults.set(Array(disabled), forKey: "disabledChecks")
        skillNotice = nil
        guard !enabled else { return nil }
        skills = nil
        baseline.clearSkills()
        defaults.set(baseline.levels, forKey: "issueBaseline")
        applying = true
        return Task {
            defer { applying = false }
            do { try await history.remove() }
            catch { skillNotice = "Couldn’t delete the skill records. Check folder permissions." }
        }
    }

    func reviewSkills(_ id: String? = nil) async {
        guard !isChecking, !isSample, skillsEnabled, var report = skills else { return }
        applying = true
        defer { applying = false }
        skillNotice = nil
        for i in report.rows.indices {
            let row = report.rows[i]
            guard row.canReview, id.map({ $0 == row.id }) ?? row.bulk else { continue }
            do {
                report.rows[i] = try await history.review(row.snapshot, at: now())
                baseline.clearSkills(row)
            } catch LocalFiles.Failure.changed {
                skillNotice = "The skill changed again. Check again before marking it as reviewed."
                break
            } catch {
                skillNotice = "Couldn’t save the skill record. Check folder permissions."
                break
            }
        }
        defaults.set(baseline.levels, forKey: "issueBaseline")
        report.apply(permissions)
        skills = report
    }

    func reminderState(_ reminder: Reminder?) -> ReminderState { allowed.state(reminder) }

    func toggleReminder(_ reminder: Reminder) {
        allowed.toggle(reminder, defaults: isSample ? nil : defaults)
        if tools.indices.contains(tool), reminderState(tools[tool].reminder) == .allowed {
            showMuted = true
        }
    }

    func reconcileSelection() {
        guard let index = selectedToolIndex(tool, in: tools.indices) else { return }
        tool = index
        guard !showMuted, reminderState(tools[index].reminder) == .allowed else { return }
        if let first = tools.firstIndex(where: { $0.state != .normal && reminderState($0.reminder) != .allowed }) {
            tool = first
        } else {
            showMuted = true
        }
    }

    private(set) var nextCheck: Date?
    private(set) var projectCheckedAt: Date?
    private(set) var lastWasAutomatic = false
    private(set) var timedOut = false
    private(set) var newIssues = false
    var previewing = false
    private var asleep = false
    private var automaticScan = false
    private var retryPending = false
    private var baseline: IssueBaseline
    var manualTimeout: Duration = .seconds(60)
    var automaticTimeout: Duration = .seconds(15)
    @ObservationIgnored var mainWindowIsFrontmost: () -> Bool = { false }

    func checkTimers(target: Any, selector: Selector) -> [Timer] {
        let regular = Timer(fireAt: now().addingTimeInterval(60), interval: 60, target: target,
                            selector: selector, userInfo: nil, repeats: true)
        regular.tolerance = 10
        guard let due = nextCheck else { return [regular] }
        let startup = Timer(fireAt: due, interval: 0, target: target, selector: selector, userInfo: nil, repeats: false)
        return [startup, regular]
    }

    func clearBadge() { newIssues = false }

    private func schedule(from date: Date) {
        nextCheck = frequency == .manual || isSample ? nil :
            date.addingTimeInterval(TimeInterval(frequency.rawValue * 3600))
    }

    func willSleep() {
        asleep = true
        let interrupted = updates.cancelAutomatic()
        let scanning = scanTask != nil && automaticScan
        if scanning {
            scanTask?.cancel()
            scanTask = nil
        }
        if (scanning || interrupted) && frequency != .manual { nextCheck = now() }
    }

    func didWake() {
        asleep = false
        if let due = nextCheck { nextCheck = max(due, now().addingTimeInterval(180)) }
    }

    @discardableResult
    func checkIfDue() -> Task<Void, Never>? {
        updates.markExpired()
        guard !asleep, let due = nextCheck, now() >= due,
              !isChecking, !previewing, checksEnabled || updates.enabled else { return nil }
        schedule(from: now())
        if !checksEnabled { return updates.refresh(automatic: true) }
        return scan(automatic: true)
    }

    private func publishChanges(automatic: Bool, sessionsChecked: Bool, freshSkills: Bool = false,
                                freshSystem: Bool = true, freshAccess: Bool = true) async {
        let complete = automatic || !freshAccess || !accessChecked ? [] : projectFolders.compactMap { folder -> String? in
            guard projectNotices[folder] != nil, !incompleteRoots.contains(folder),
                  !tools.contains(where: { !$0.issues.isEmpty && $0.scope.folder == folder }) else { return nil }
            return Scope.project(folder).folderID
        }
        let freshTools = automatic ? tools.filter { $0.scope.folder == nil } : tools
        let count = baseline.compare(tools: freshAccess ? freshTools : [], settings: freshSystem ? settings : [],
                                     allowed: allowed, checkedProjects: Set(complete), sessionsChecked: sessionsChecked,
                                     skills: freshSkills ? skills : nil, automatic: automatic)
        defaults.set(baseline.levels, forKey: "issueBaseline")
        guard automatic, count > 0, !pauseActive, !mainWindowIsFrontmost() else { return }
        newIssues = true
        if notifications && !isolated { await controls.send(count) }
    }

    @ObservationIgnored var readAccess: @Sendable (LocalFiles, [String]) async -> AgentScan.Results = {
        await AgentScan.review(files: $0, folders: $1)
    }

    @ObservationIgnored var readSkills: @Sendable (LocalFiles, [String], ContinuousClock.Instant,
                                                   [String: [SkillLocation]]) async throws -> SkillScan = {
        try await SkillHistory.scan($0, folders: $1, deadline: $2, retained: $3)
    }
    @ObservationIgnored var readSystem: (@Sendable (Set<SystemCheck>) async -> ([SystemItem], [SystemInfo]))?
    var skillTimeout: Duration = .seconds(11)

    private enum Result {
        case system([SystemItem], [SystemInfo])
        case access(AgentScan.Results, Bool)
        case skills(SkillReport?)
        case timeout
    }

    @discardableResult
    func scan(automatic: Bool = false, read: (@Sendable () async -> [SystemItem])? = nil) -> Task<Void, Never> {
        guard !applying else { return Task {} }
        if read == nil && !isSample { updates.refresh(automatic: automatic) }
        if !automatic { fixNotice = nil }
        timedOut = false
        automaticScan = automatic
        scanTask?.cancel()
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if isSample {
                accessChecked = true
                reconcileSelection()
                checkedAt = now()
                scanTask = nil
                return
            }
            await runChecks(automatic: automatic, read: read)
        }
        scanTask = task
        return task
    }

    private func runChecks(automatic: Bool, read: (@Sendable () async -> [SystemItem])?) async {
        // A reader may be blocked in a system call. Publish each result on arrival and never
        // wait for a cancelled reader to return before ending the check.
        let (stream, sink) = AsyncStream<Result>.makeStream()
        var jobs: [Task<Void, Never>] = []
        defer {
            sink.finish()
            for job in jobs { job.cancel() }
        }
        let folders = automatic ? [] : projectFolders
        let enabled = enabledChecks
        let inspect = accessEnabled && read == nil
        let files = LocalFiles.current()
        let checkSkills = scanSkills && read == nil
        if !enabled.isEmpty && (!isolated || read != nil || readSystem != nil) {
            jobs.append(Task { [readSystem] in
                if let read { sink.yield(.system(await read(), [])) }
                else {
                    let reader = readSystem ?? { await MacPosture.scan(enabled: $0) }
                    let (items, info) = await reader(enabled)
                    sink.yield(.system(items, info))
                }
            })
        }
        if inspect {
            jobs.append(Task { [readAccess] in
                let result = await readAccess(files, folders)
                sink.yield(.access(result, files.sessionsChecked))
            })
        }
        var skillJob: Task<Void, Never>?
        if checkSkills {
            let source = LocalFiles.current()
            let retained = automatic ? skills?.projectLocations ?? [:] : [:]
            let deadline = ContinuousClock.now + min(skillTimeout, .seconds(10))
            let date = now()
            let worker = Task<Void, Never> { [readSkills, history] in
                do {
                    let scan = try await readSkills(source, folders, deadline, retained)
                    let result = try await history.compare(scan, at: date)
                    sink.yield(.skills(result))
                } catch { sink.yield(.skills(nil)) }
            }
            skillJob = worker
            jobs.append(worker)
        }
        var remaining = jobs.count
        if checkSkills {
            jobs.append(Task { [skillTimeout] in
                do { try await Task.sleep(for: skillTimeout) } catch { return }
                sink.yield(.skills(nil))
            })
        }
        let timeout = automatic ? automaticTimeout : manualTimeout
        jobs.append(Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            sink.yield(.timeout)
        })
        var systemDone = false, accessDone = false, skillsDone = false, freshSkills = false, sessionsChecked = false
        var iterator = stream.makeAsyncIterator()
        while remaining > 0, let result = await iterator.next() {
            guard !Task.isCancelled else { return }
            switch result {
            case .system(let items, let info):
                applySettings(items)
                information = info
                systemDone = true
            case .access(let results, let checked):
                accessDone = true
                sessionsChecked = checked
                accessChecked = true
                updateTools(results, files: files, automatic: automatic)
                reconcileSelection()
            case .skills(let report):
                guard !skillsDone else { continue }
                skillsDone = true
                freshSkills = report != nil
                skillJob?.cancel()
                applySkills(report, automatic: automatic, permissions: accessDone ? permissions : SkillPermissions())
            case .timeout:
                timedOut = true
                if checkSkills && !skillsDone {
                    applySkills(nil, automatic: automatic, permissions: accessDone ? permissions : SkillPermissions())
                }
                break
            }
            if timedOut { break }
            checkedAt = now()
            remaining -= 1
        }
        guard !Task.isCancelled else { return }
        scanTask = nil
        if timedOut {
            if automatic && frequency != .manual {
                if retryPending { schedule(from: now()) }
                else { nextCheck = now().addingTimeInterval(900) }
                retryPending.toggle()
            }
        } else {
            retryPending = false
            checkedAt = now()
            if read == nil && !automatic && (checksEnabled || updates.enabled) {
                defaults.set(true, forKey: "manualCheckCompleted")
            }
            if read == nil && defaults.bool(forKey: "manualCheckCompleted") { schedule(from: now()) }
        }
        lastWasAutomatic = automatic
        guard read == nil, defaults.bool(forKey: "manualCheckCompleted") else { return }
        await publishChanges(automatic: automatic, sessionsChecked: sessionsChecked, freshSkills: freshSkills,
                             freshSystem: systemDone, freshAccess: accessDone)
    }

    private func applySkills(_ report: SkillReport?, automatic: Bool, permissions: SkillPermissions) {
        guard var fresh = report else {
            var previous = skills ?? SkillReport()
            previous.complete = false
            skills = previous
            return
        }
        if automatic, let old = skills {
            let paths = Set(fresh.rows.map(\.id))
            fresh.rows += old.rows.filter { $0.snapshot.folder != nil && !paths.contains($0.id) }
        }
        fresh.apply(permissions, keepingProjects: automatic)
        skills = fresh
        skillNotice = nil
    }


    private func updateTools(_ results: AgentScan.Results, files: LocalFiles, automatic: Bool = false) {
        permissions.update(results, automatic: automatic)
        skills?.apply(permissions, keepingProjects: automatic)
        undoable = FixEditor(files: files, defaults: defaults).availableUndos()
        let previous = selectedToolIndex(tool, in: tools.indices).map { tools[$0].id }
        let retained = automatic ? tools.filter { $0.scope.folder != nil } : []
        if !automatic {
            projectCheckedAt = now()
            projectNotices = Dictionary(results.projects.map { ($0.folder, $0.notices) }, uniquingKeysWith: { first, _ in first })
            incompleteRoots = Set(results.projects.filter { $0.root.incomplete }.map(\.folder))
        }
        uncheckedTools = results.uncheckedTools
        claudeVersionMissing = results.claudeVersionMissing
        tools = results.rows.map(Tool.real) + retained
        for project in results.projects where !project.issues.isEmpty {
            tools.append(Tool(name: "", state: .unknown, title: "Project folder",
                              summary: project.issues[0].message, impact: "", steps: [], sources: "",
                              scope: .project(project.folder), issues: project.issues))
        }
        tool = tools.firstIndex { $0.id == previous } ?? 0
    }

    func undoPlan(_ fix: Fix) -> FixPlan? {
        do {
            return try FixEditor(files: .current(), defaults: defaults).plan(fix, undo: true)
        } catch {
            fixNotice = (error as? FixError ?? .invalid).message(for: fix)
            return nil
        }
    }

    func confirm(_ plan: FixPlan) async {
        guard accessEnabled, !isSample, !applying else { return }
        guard scanTask == nil else {
            fixNotice = "A check is in progress. Please try again shortly."
            return
        }
        applying = true
        defer { applying = false }
        let files = LocalFiles.current()
        let editor = FixEditor(files: files, defaults: defaults)
        do {
            let current = plan.undo ? [] : await AgentScan.scan(files: files)
            if !plan.undo {
                guard current.contains(where: { $0.fixes[plan.fix] == plan }), files.unchanged() else { throw FixError.changed }
            }
            guard !Task.isCancelled else { throw FixError.changed }
            try editor.commit(plan)
            let fresh = LocalFiles.current()
            let results = await AgentScan.review(files: fresh, folders: projectFolders)
            let after = results.rows.filter { $0.scope.folder == nil }
            updateTools(results, files: fresh)
            reconcileSelection()
            await publishChanges(automatic: false, sessionsChecked: fresh.sessionsChecked)
            let checked = try? FixEditor.preview(plan.fix, files: fresh)
            if plan.undo {
                let restored = checked != nil && checked?.record.previous == plan.record.previous
                fixNotice = restored ? "Undone. The previous setting was restored in the file." : "We couldn’t verify the change. Please check the file."
            } else {
                let verified = (try? FixPreview.supported(plan.fix, fresh)) != nil && fresh.unchanged() &&
                    checked?.record.previous == plan.fix.value
                var improved = false
                var worse = false
                for before in current {
                    guard let old = before.fixState(plan.fix),
                          let now = after.first(where: {
                              $0.scope == before.scope && $0.agent == before.agent && $0.risk == before.risk
                          })?.fixState(plan.fix) else { continue }
                    if FixPreview.level(now) > FixPreview.level(old) { worse = true }
                    if before.fixes[plan.fix] != nil && FixPreview.improves(from: old, to: now) { improved = true }
                }
                if !verified || !improved || worse {
                    fixNotice = "The setting was saved, but we couldn’t confirm a lower risk. You can undo it."
                } else if plan.fix == .claude {
                    fixNotice = "Done. We checked again and the risk is lower."
                } else {
                    let other = plan.fix.otherInstaller
                    let immediate = after.contains { row in
                        row.package(other)?.evidence.contains {
                            $0.capability == .noWaitingPeriod && $0.status == .observed(true)
                        } == true
                    }
                    if immediate {
                        fixNotice = plan.fix == .npm
                            ? "npm now waits one day. pnpm can still install new releases immediately."
                            : "pnpm now waits one day. npm can still install new releases immediately."
                    } else {
                        fixNotice = plan.fix == .npm ? "npm now waits one day." : "pnpm now waits one day."
                    }
                }
            }
        } catch {
            fixNotice = (error as? FixError ?? .write).message(for: plan.fix)
        }
    }

    var priorities: [Priority] {
        let access = tools.filter { $0.finding?.difference != .stricter && reminderState($0.reminder) != .allowed }
        let system = settings.filter { !disabled.contains($0.id) && ($0.check != .stealth || !disabled.contains("firewall")) && reminderState($0.reminder) != .allowed }
        return access.map { Priority($0.id, $0.state, currentProcess: $0.currentProcess, scope: $0.scope) }
            + (skills.map { [Priority("skills", $0.state, order: 1)] } ?? [])
            + system.map { Priority($0.id, $0.state, order: $0.check.impactOrder) }
    }

    private var summary: CheckupSummary { CheckupSummary(priorities.map(\.state)) }
    var allowedCount: Int {
        tools.filter { reminderState($0.reminder) == .allowed }.count +
        settings.filter { reminderState($0.reminder) == .allowed }.count
    }
    var pending: Int { summary.pending }
    var unknown: Int { summary.unknown }
    var normal: Int { summary.normal }

    func count(_ page: Page) -> Int? {
        if page == .updates { return updates.count }
        guard checkedAt != nil else { return nil }
        switch page {
        case .skills: return skills?.rows.filter(\.pending).count
        case .access: return tools.compactMap(\.reminder).filter { reminderState($0) != .allowed }.count
        case .system: return settings.compactMap(\.reminder).filter { reminderState($0) != .allowed }.count
        default: return nil
        }
    }

    var state: CheckState {
        guard checkedAt != nil else { return .unchecked }
        if priorities.isEmpty && allowedCount > 0 { return .normal }
        return summary.state
    }

    var headline: Text {
        if state == .unchecked { return checkedAt == nil ? Text("Not checked yet") : Text("Not checked") }
        if pending == 1 { return Text("1 item to review") }
        if pending > 1 { return Text("\(pending) items to review") }
        if state == .unknown { return Text("Some items couldn’t be verified") }
        return Text("No items to review")
    }
}

struct Tool {
    let name: String
    let state: CheckState
    let title: LocalizedStringKey
    let summary: LocalizedStringKey
    let impact: LocalizedStringKey
    let steps: [LocalizedStringKey]
    let sources: String
    var action: LocalizedStringKey = "View AI access"
    var conditions: [LocalizedStringKey] = []
    var missing: [Capability] = []
    var risk: Risk = .cloudCredential
    var scope: Scope = .user
    var currentProcess = false
    var finding: Finding?
    var reminder: Reminder? {
        if let finding { return finding.reminder }
        guard state == .high || state == .attention else { return nil }
        let kind = scope.folderID.map { "project-" + $0 } ?? (currentProcess ? "session" : "user")
        return Reminder(subject: "sample|\(risk.rawValue)|\(kind)", method: "", warning: state == .high)
    }
    var issues: [ProjectIssue] = []
    var folderName: String? { scope.folder.map { displayPath(($0 as NSString).lastPathComponent) } }
    var id: String { "\(name)|\(risk.rawValue)|\(scope.key)" }

    #if DEBUG
    static let credentialSample = cloudSample(.observed(true))

    static func cloudSample(_ key: SourceStatus) -> Tool {
        let claude = AgentContext(agent: .claude, session: nil)
        return real(Finding(.cloudCredential, claude, facts: [
            Evidence(.automaticRead, .user, .unreadable, source: Source(.sample, .claude)),
            Evidence(.coversCredentialFile, .user, .unreadable, source: Source(.sample, .claude)),
            Evidence(.plaintextCloudSecret, .user, key, source: Source(.aws, .aws), target: Source.Path.aws.rawValue),
            Evidence(.plaintextCloudSecret, .user, .observed(false), source: Source(.gcloud, .gcloud), target: Source.Path.gcloud.rawValue)
        ]))
    }

    static func loginSample(_ key: SourceStatus) -> Tool {
        let codex = AgentContext(agent: .codex, session: nil)
        return real(Finding(.sshLogin, codex, facts: [
            Evidence(.unprotectedKey, .user, key, source: Source(.keys, .ssh))
        ]))
    }

    static let samples: [Tool] = {
        let session = Session(agent: .claude, flag: .bypass)
        let claude = ClaudePolicy().context(home: "/Users/Demo", session: session)
        let warning = Finding(.administrator, claude, facts: [
            Evidence(.passwordlessHighImpactRule, .user, .observed(true), source: Source(.sudo))
        ])
        let codex = AgentContext(agent: .codex, session: nil)
        let login = Finding(.sshLogin, codex, facts: Risk.sshLogin.requirements.map {
            Evidence($0, .user, .observed($0 != .permitsConnection), source: Source(.sample))
        })
        return [real(warning), credentialSample, real(login)]
    }()
    #endif
}

extension Tool {
    private static func uncertainty(_ item: Finding) -> LocalizedStringKey? {
        if item.dependsOnRoot {
            return "We can see the settings in this folder, but can’t confirm which ones apply. Try checking the project root."
        }
        if item.uncertainSession || item.limitation == .options {
            return "We can’t tell what this session is allowed to do from the startup information. Check the current permissions in the AI tool."
        }
        if item.limitation == .missingVersion {
            return "We couldn’t verify the version of \(item.agent.rawValue), so we can’t tell whether these rules apply."
        }
        if item.limitation == .version {
            if item.agent == .claude { return "This version of Claude Code is newer than the rules in this version of MacWard." }
            return "This version of \(item.agent.rawValue) is newer than the rules in this version of MacWard."
        }
        if item.limitation == .unverified { return "We can’t confirm what \(item.agent.rawValue) can do without asking under these settings. Check the permissions in the tool." }
        if item.limitation == .settings {
            return "We couldn’t verify which settings apply to \(item.agent.rawValue). Check the settings file and its location."
        }
        if item.state == .attention {
            switch item.review {
            case .provisionalRead: return "We found an unencrypted cloud account key. We haven’t confirmed whether \(item.agent.rawValue) can read it without asking."
            case .classifier:
                if item.agent == .agy && item.evidence.contains(where: { $0.source.kind == .defaults }) {
                    return "Most personal accounts start in Auto. If it’s available, AI may approve requests without asking you."
                }
                return "AI may review requests first. We can’t tell whether it would allow changes to your Mac."
            case .extensions: return "Pi extensions or MCP tools may block actions or add new capabilities. MacWard can’t tell which actions are allowed."
            case .rules: return "\(item.agent.rawValue) has rules that may allow actions without asking you. Check what they allow."
            case .directories: return "\(item.agent.rawValue) can also read other folders. We can’t tell whether it can read your cloud account keys there."
            case .edits: return "\(item.agent.rawValue) can edit files without asking you each time. That alone doesn’t give it administrator access."
            case nil: break
            }
        }
        return nil
    }

    private static func firstStep(_ item: Finding, _ fallback: LocalizedStringKey) -> LocalizedStringKey {
        if item.agent == .grok || item.agent == .agy {
            if item.review == .rules { return "Review the permissions in \(item.agent.rawValue) and remove any rules you don’t need." }
            if item.risk == .cloudCredential && item.state == .high {
                return "Run the tool in an isolated environment where it can’t access the key file."
            }
        }
        if item.agent == .pi {
            if item.risk == .cloudCredential {
                return "Pi can read files with read, grep or bash. Remove those tools or run Pi in an isolated environment."
            }
            return "Pi has no built-in option to ask each time. Remove bash from its tools or run Pi in an isolated environment."
        }
        if item.agent == .gemini {
            switch item.review {
            case .rules: return "Review the tools Gemini CLI can use without asking and remove any permissions you don’t need."
            case .edits: return "Choose the default approval mode so Gemini CLI asks before editing files."
            case .directories: return "Remove folders that Gemini CLI doesn’t need to read."
            default: break
            }
            if case .gemini(let flags) = item.sessionFlag, flags.mode == "yolo" {
                return "Start Gemini CLI without YOLO mode. To block it, set security.disableYoloMode to true in your settings."
            }
        }
        return fallback
    }

    static func real(_ item: Finding) -> Tool {
        let admin = item.risk == .administrator
        let high = item.state == .high
        let running: Bool
        if case .session = item.scope { running = true } else { running = false }
        if item.risk == .sshLogin || item.risk == .freshPackage { return localRisk(item, running: running) }
        let title: LocalizedStringKey = admin ? "Administrator access" : "Cloud account keys"
        let summary: LocalizedStringKey
        if let reason = uncertainty(item) {
            summary = reason
        } else if admin {
            if high {
                summary = "This tool could make changes to your Mac as an administrator without asking you or requiring a password."
            } else if item.concerns.contains(.automaticCommands) && item.evidence.contains(where: { $0.status == .limitedRule }) {
                summary = running
                    ? "This session can run commands without asking you. Only some actions can run without a password, and we couldn’t verify what they can change."
                    : "These settings let AI run commands without asking you. Only some actions can run without a password, and we couldn’t verify what they can change."
            } else if item.concerns.contains(.automaticCommands) {
                summary = "This tool can run commands without asking you. We couldn’t tell whether it can make administrator changes without a password."
            } else if item.concerns.contains(.passwordlessHighImpactRule) {
                summary = "Your account allows some administrator actions without a password. We couldn’t tell whether this tool can perform them on its own."
            } else if item.evidence.contains(where: { $0.status == .classifier }) {
                if item.agent == .codex && item.evidence.contains(where: { $0.status == .classifier && $0.source.kind == .defaults }) {
                    summary = "We couldn’t tell whether this tool can use administrator privileges without asking you."
                } else if item.agent == .claude && !running && item.usesAuto &&
                    item.evidence.contains(where: { $0.capability == .automaticCommands && $0.source.kind == .defaults }) {
                    summary = "If auto mode is available, AI reviews requests first and may not ask you. We can't tell whether it would allow changes to your Mac."
                } else {
                    summary = "AI reviews requests without asking you each time. We can’t tell whether it would allow changes to your Mac."
                }
            } else if item.state == .unknown {
                summary = "We couldn’t tell whether this tool can use administrator privileges without asking you."
            } else if item.agent == .codex {
                summary = item.scope.folder != nil ? "Here, Codex can run commands but can’t directly make changes as an administrator." : running
                    ? "This session can run commands but can’t directly make changes as an administrator."
                    : "By default, Codex can run commands but can’t directly make changes as an administrator. It may also be able to read files outside the project."
            } else {
                summary = "Under these settings, we found no way for the tool to use administrator privileges on its own."
            }
        } else {
            if high && (item.agent == .grok || item.agent == .agy) {
                summary = "This tool can read files outside your project without asking. It may be able to read your unencrypted cloud account key."
            } else if high {
                summary = "This tool can read an unencrypted cloud account key without asking you."
            } else if item.concerns.contains(.plaintextCloudSecret) {
                summary = "We found a cloud account key stored in plain text."
            } else if item.state == .unknown {
                summary = "We couldn’t fully check both locations for unencrypted cloud account keys."
            } else if item.assessments.allSatisfy({ result in
                result.evidence.contains { $0.capability == .coversCredentialFile && $0.status == .observed(true) }
            }) {
                if running && !item.usesAuto {
                    summary = "This session can read files in both locations without asking you. We found no unencrypted cloud account keys there and can’t tell whether AI accessed the files."
                } else if item.usesAuto {
                    summary = "If automatic mode is active, Claude Code may read files in your home folder without asking. We found no unencrypted cloud account keys in the two places we checked."
                } else if item.agent == .codex {
                    summary = "Codex can read files outside the current project folder without asking you. We found no unencrypted cloud account keys in the two places we checked."
                } else if item.agent == .pi {
                    summary = "Pi can read files outside the project without asking you. We found no unencrypted cloud account keys in the two places we checked."
                } else if item.agent == .gemini {
                    summary = "Gemini CLI can read both files without asking you. We found no unencrypted cloud account keys in either location."
                } else if item.agent == .claude {
                    summary = "Claude Code can read both files without asking you. We found no unencrypted cloud account keys in either location."
                } else {
                    summary = "We found no unencrypted cloud account keys in the two places we checked."
                }
            } else {
                summary = "We found no unencrypted cloud account keys in the two places we checked."
            }
        }
        let impact: LocalizedStringKey = admin
            ? "An administrator can change system files. This check can’t tell whether the tool has changed any."
            : "Anyone with a valid key may be able to access your cloud account. MacWard doesn’t test keys or check whether they’ve been used."
        let steps: [LocalizedStringKey] = admin
            ? [firstStep(item, "Set the tool to ask you before running commands."),
               "Ask an administrator to check which actions can run without a password."]
            : [firstStep(item, "Limit the tool’s file access to the project folder."),
               "Store keys securely. If a key may have been exposed, replace it through your cloud provider."]
        let conditions: [LocalizedStringKey] = admin
            ? ["The tool can run commands without asking you",
               "The tool is allowed to run administrator commands",
               "Your account allows a wide range of administrator actions without a password"]
            : ["The tool can read files without asking you",
               "The tool has access to the file containing the key",
               "That file contains an unencrypted cloud account key"]
        return Tool(name: item.agent.rawValue, state: item.state, title: title, summary: summary,
                    impact: impact, steps: steps, sources: "", action: title, conditions: conditions,
                    missing: item.missing, risk: item.risk, scope: item.scope, currentProcess: running, finding: item)
    }

    private static func localRisk(_ item: Finding, running: Bool) -> Tool {
        let login = item.risk == .sshLogin
        let gitOnly = item.gitOnlySSH && item.state == .high
        let title: LocalizedStringKey = gitOnly ? "Git repository access" : login ? "Server sign-in" : "Package installation"
        let blocked = item.evidence.contains { $0.capability == (login ? .permitsConnection : .resolvesNewVersions) && $0.status == .observed(false) }
        let summary: LocalizedStringKey
        if let reason = uncertainty(item) {
            summary = reason
        } else if login {
            let key = item.evidence.first { $0.capability == .unprotectedKey }
            if gitOnly {
                summary = "AI can use your key to connect to a Git repository without asking you. Some Git commands can also run other programs on the server."
            } else if item.state == .high {
                summary = "AI may try to sign in to a server as you. We don’t know whether the server would let it in."
            } else if item.state == .normal, blocked, let count = key?.source.keyCount, count > 0 {
                summary = count == 1
                    ? "We found one SSH key without a password. Under the current settings, \(item.agent.rawValue) can’t use it to connect over the network."
                    : "We found \(count) SSH keys without a password. Under the current settings, \(item.agent.rawValue) can’t use them to connect over the network."
            } else if item.concerns.contains(.unprotectedKey) {
                summary = "We found a sign-in key with no password. That alone doesn’t mean AI can sign in."
            } else if item.state == .normal {
                summary = key?.status == .observed(false)
                    ? "We found no unprotected sign-in keys in the folder we checked."
                    : "These settings prevent the tool from signing in on its own."
            } else if item.missing.contains(.unprotectedKey) {
                summary = "We couldn’t check every sign-in key for password protection."
            } else {
                summary = "We couldn’t tell whether AI can start a sign-in attempt without asking you."
            }
        } else if item.state == .high {
            summary = "AI could install a package as soon as it’s published, without asking you."
        } else if item.state == .attention {
            summary = "The wait for new releases is less than a day."
        } else if item.missing.contains(.noWaitingPeriod) {
            summary = "We couldn’t tell how long the installer waits before using a new release."
        } else if item.state == .unknown {
            summary = "We couldn’t tell whether AI can install new releases on its own."
        } else if blocked {
            summary = "The current network settings prevent this tool from downloading new releases directly."
        } else {
            summary = "We found no way for AI to install a new release immediately on its own."
        }
        let impact: LocalizedStringKey = login
            ? "A server might treat a request made with your key as coming from you."
            : "A new package might have been tampered with. It could be installed before anyone notices."
        let steps: [LocalizedStringKey] = login
            ? [firstStep(item, gitOnly ? "Have AI ask before Git connects to the network. Commands like push, pull, fetch, and clone are examples and may not all be allowed."
                       : "Have the tool ask before connecting to a server."),
               "Protect sign-in keys with a password or use a hardware key."]
            : [firstStep(item, "Have the tool ask before installing packages."), "Set a waiting period for new releases and check for exceptions."]
        let conditions: [LocalizedStringKey] = login
            ? ["AI can start a sign-in attempt without asking",
               "The tool can use the sign-in program",
               "The program can read your sign-in key",
               "The tool’s settings allow a network connection",
               "A sign-in key has no password"]
            : ["AI can start installing packages without asking",
               "The tool can write to the installation folder",
               "The tool can look up new versions online",
               "The installer doesn’t wait before using new releases"]
        return Tool(name: item.agent.rawValue, state: item.state, title: title, summary: summary,
                    impact: impact, steps: steps, sources: "", action: title, conditions: conditions,
                    missing: item.missing, risk: item.risk, scope: item.scope, currentProcess: running, finding: item)
    }
}

extension FixError {
    func message(for fix: Fix) -> LocalizedStringKey {
        let name = fix == .claude ? "Claude Code" : fix.rawValue
        let path = self == .invalidOverride || self == .invalidNpmrc ? Source.Path.npmrc.rawValue : fix.file.rawValue
        return switch self {
        case .broadGrant: "Switching modes could let more actions run without asking. Review broad permissions in Claude Code before switching to Manual."
        case .sandboxGrant: "Switching modes could let commands run without asking. Turn off automatic command approval in Claude Code before switching to Manual."
        case .bothGrants: "Switching modes could let more actions run without asking. Review broad permissions and turn off automatic command approval before switching to Manual."
        case .npmrcOverride: "The pnpm waiting period is set in ~/.npmrc. You can change it there."
        case .unknownVersion: "We couldn’t verify the version of \(name), so we can’t set its waiting period."
        case .version: "MacWard can’t set a waiting period for this version of \(name)."
        case .readOnly: "\(name)’s settings file (\(path)) is read-only."
        case .unsafe: "We couldn’t safely change \(name)’s settings (\(path)). Please check the file and its folder."
        case .invalid, .invalidNpmrc: "We couldn’t understand the \(name) settings file (\(path)), so we left it alone. Please check the file."
        case .invalidWait, .invalidOverride: "The \(name) waiting period in \(path) needs a number. We left the file alone."
        case .metadata: "We couldn’t preserve the file’s permissions or other properties. Nothing was changed."
        case .changed: "The file or settings changed. Please check again before making a change."
        case .replaced: "Someone changed this setting later. We left it alone."
        case .write: "We couldn’t save the change. The original file is untouched."
        case .overridden: "We couldn’t verify that your version and settings allow this change. Please check manually."
        }
    }
}

extension FixPlan {
    var confirmation: String {
        let name = fix.rawValue
        let effect: String
        var detail: String
        let key: String
        if fix == .claude {
            effect = undo ? restoredMode : String(localized: "In new sessions, Claude Code will ask before acting unless you’ve already allowed the action. You can undo this change.")
            detail = String(localized: "Running sessions and sessions that specify a mode at startup won’t change. A project’s automatic approvals or saved rules may let commands run without asking again.")
            key = "permissions.defaultMode"
        } else {
            if undo {
                effect = String(localized: "The next time you run \(name), it will use the previous waiting period.")
                detail = String(localized: "New versions may be available sooner. Installations already in progress won’t change.")
            } else {
                effect = String(localized: "Starting with your next command, \(name) will wait one day before installing new releases. You can undo this change.")
                detail = String(localized: "Security fixes may also have to wait a day. Installations already in progress won’t change.")
            }
            key = fix.ageKey + " " + (fix == .npm ? String(localized: "(days)") : String(localized: "(minutes)"))
        }
        if record.created {
            if undo {
                detail += " " + (record.createdDirectory == nil
                    ? String(localized: "MacWard will remove the file it created only if nothing else is in it.")
                    : String(localized: "MacWard will remove the file and folder it created only if they’re empty."))
            } else {
                detail += " " + (createsFolder
                    ? String(localized: "MacWard will create the pnpm folder and settings file.")
                    : String(localized: "MacWard will create the settings file."))
            }
        }
        let previous = record.previous ?? String(localized: "not set")
        let change = undo ? "\(fix.value) → \(previous)" : "\(previous) → \(fix.value)"
        return "\(effect)\n\n\(detail)\n\n\(fix.file.rawValue)\n\(key)   \(change)"
    }

    private var restoredMode: String {
        switch record.previous {
        case "bypassPermissions":
            String(localized: "In new sessions, Claude Code will take actions without asking you first.")
        case "auto":
            String(localized: "In new Claude Code sessions, AI will review requests when auto mode is available and may not ask you.")
        case "plan":
            String(localized: "In new sessions, Claude Code will start by planning before editing files.")
        case "acceptEdits":
            String(localized: "In new sessions, Claude Code can edit project files without asking you first.")
        case "dontAsk":
            String(localized: "In new sessions, Claude Code will deny requests that would normally need your approval.")
        case "default", "manual":
            String(localized: "In new sessions, Claude Code will ask before actions you haven’t already allowed.")
        default:
            String(localized: "New Claude Code sessions will use the built-in mode, which may let AI review actions without asking you.")
        }
    }
}

extension ProjectIssue {
    var message: LocalizedStringKey {
        switch self {
        case .unavailable: "We couldn’t open this folder safely. It may have moved, or access may be restricted."
        case .noTools: "There’s no supported AI tool to compare with this project."
        case .packages: "We couldn’t verify the package settings for this project. Check the project’s waiting period."
        case .settings(let agent): "We couldn’t verify the \(agent.rawValue) settings for this project. Check the file and its format."
        }
    }
}

extension ProjectNotice {
    var message: LocalizedStringKey {
        switch self {
        case .trust(let agent):
            "Some \(agent.rawValue) settings may only take effect after you trust this folder. Review them before you decide."
        case .commands(let agent):
            "This project may run commands automatically through \(agent.rawValue). We haven’t checked what they do. Only trust projects you know."
        }
    }
}

extension ProjectChange {
    var label: LocalizedStringKey {
        switch self {
        case .wider: "Less restrictive than the default"
        case .stricter: "More restrictive than the default"
        case .mixed: "Some limits are looser and others are stricter"
        case .verified: "Confirmed in this project"
        case .uncertain: "Some project settings couldn’t be verified"
        }
    }
}

// Only the risk category, scope and severity survive a restart. An unreadable
// result cannot establish recovery. Muted and paused results still advance the baseline.
struct IssueBaseline {
    private(set) var levels: [String: Int]?
    init(_ saved: [String: Int]? = nil) {
        if let saved, saved.values.allSatisfy({ $0 == 1 || $0 == 2 }) { levels = saved }
    }

    mutating func removeProject(_ folder: String) {
        guard let id = Scope.project(folder).folderID else { return }
        levels = levels?.filter { !$0.key.hasPrefix(id + "|") && !$0.key.hasPrefix("skill|" + id + "|") }
    }

    mutating func clearSkills(_ row: SkillRow? = nil) {
        if let row { levels?[row.baselineKey] = nil }
        else { levels = levels?.filter { !$0.key.hasPrefix("skill|") } }
    }

    mutating func compare(tools: [Tool], settings: [SystemItem], allowed: AllowedRisks,
                          checkedProjects: Set<String> = [], sessionsChecked: Bool = false,
                          skills: SkillReport? = nil, automatic: Bool = false) -> Int {
        let previous = levels
        var next = previous ?? [:]
        // Several sessions can share a key. Only the highest level participates,
        // with an active reminder winning a tie over a muted one.
        var current: [String: (level: Int, notify: Bool)] = [:]
        func record(_ key: String, _ state: CheckState, _ reminder: Reminder?) {
            let unresolved = state == .unknown || state == .unchecked
            let level = reminder.map { $0.warning ? 2 : 1 } ?? (unresolved ? previous?[key] ?? 0 : 0)
            let notify = reminder != nil && allowed.state(reminder) != .allowed
            if let old = current[key], old.level > level || (old.level == level && old.notify) { return }
            current[key] = (level, notify)
        }
        // Project scans only return differences. A complete scan with no
        // difference clears an earlier finding for that folder.
        if sessionsChecked { next = next.filter { !$0.key.hasPrefix("session|") } }
        for folder in checkedProjects {
            next = next.filter { !$0.key.hasPrefix(folder + "|") }
        }
        for tool in tools where tool.finding != nil {
            let agent = switch tool.finding?.agent {
            case .claude: "1"
            case .codex, nil: "2"
            case .pi: "3"
            case .gemini: "4"
            case .grok: "5"
            case .agy: "6"
            }
            let scope = tool.scope.folderID ?? (tool.currentProcess ? "session" : "user")
            let method = tool.finding?.sessionFlag?.reminderMethod ?? ""
            record("\(scope)|\(agent)|\(tool.risk.rawValue)|\(method)", tool.state, tool.reminder)
        }
        for item in settings {
            record(item.id, item.state, item.reminder)
        }
        var count = 0
        for (key, result) in current {
            if let previous, result.notify, result.level > previous[key, default: 0] { count += 1 }
            next[key] = result.level == 0 ? nil : result.level
        }
        if let skills {
            if skills.complete {
                next = next.filter { !$0.key.hasPrefix(automatic ? "skill|user|" : "skill|") }
            }
            var fresh = false
            for row in skills.rows where !automatic || row.snapshot.folder == nil {
                let key = row.baselineKey
                if row.state == .unknown { next[key] = previous?[key]; continue }
                let level = row.state == .high ? 2 : row.state == .attention ? 1 : 0
                if let previous, level > previous[key, default: 0] { fresh = true }
                next[key] = level == 0 ? nil : level
            }
            if fresh && !skills.first { count += 1 }
        }
        levels = next
        return count
    }
}
