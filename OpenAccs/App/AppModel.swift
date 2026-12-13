import AppKit
import ServiceManagement
import SwiftUI
import ClaudeKit
import CodexKit
import LimitsKit
import OpenAccsCore
import SetupKit

/// The real model: accounts on disk, live usage, Claude profiles and history sync, Codex switching.
@MainActor @Observable
final class AppModel: PanelModel {
    private(set) var rows: [PanelRow] = []
    var panelOrder = PanelOrder() {
        didSet {
            guard !readOnly, panelOrder != oldValue, let data = try? JSON.encoder.encode(panelOrder) else { return }
            defaults.set(data, forKey: "panelOrder")
        }
    }
    private(set) var menuBarUsage: UsageSnapshot?
    private(set) var isRefreshing = false
    private(set) var grokBotAccounts: [String] = []
    private(set) var notice: String?
    /// First load finished (snapshot mode waits for it).
    private(set) var isReady = false

    /// Off (the default): each Claude window keeps its own pinned chats. Chats and their settings sync either way.
    var syncPins = false {
        didSet {
            defaults.set(syncPins, forKey: "syncPins")
            if isReady { scheduleSync() }
        }
    }

    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    // MARK: Dependencies

    private let paths = Paths.current
    /// A test home (Debug, OPENACCS_HOME) keeps its own Keychain items and preferences.
    private let secrets: SecretStore = KeychainSecretStore(service: Paths.isOverridden ? "is.wai.openaccs.test" : "is.wai.openaccs")
    private let defaults = Paths.isOverridden ? UserDefaults(suiteName: "is.wai.openaccs.test") ?? .standard : .standard
    private let http: HTTPClient = URLSessionHTTPClient()
    private let store: AccountStore
    private let claude: ClaudeProfiles
    private let sync: CardSync
    private let claudeCLI: ClaudeCodeCLI
    private let codex: CodexAccounts
    private let codexApp: CodexApp
    private let zai: ZaiUsage
    private let kimi: KimiUsage
    private let grokBot: GrokBotUsage
    private let grokCLI: GrokCLI
    private let antigravity: AntigravityUsage
    /// Snapshot mode: read everything, write nothing, open no app.
    private let readOnly: Bool

    // MARK: State

    private var accounts: [Account] = []
    private var usage: [UUID: UsageSnapshot] = [:]
    /// Claude measurements belong to a membership, never to whichever org a window selected later.
    private var claudeUsage: [ClaudeAccountKey: UsageSnapshot] = [:]
    private var problems: [UUID: UsageError] = [:]
    private var runningClaude: [String: pid_t] = [:]
    private var runningCodex: [UUID: pid_t] = [:]
    private var pending: [UUID: Pending] = [:]
    /// The account each Claude profile's app loaded last, as Claude's log says.
    private var shownAccount: [UUID: String] = [:]
    /// Last measurements already saved by Claude. No credentials or extra sign-in.
    private var claudeAppUsage: [ClaudeAccountKey: UsageSnapshot] = [:]
    /// Limits a chat ran into, by account and window: Claude Code's own refusals, read as they happen.
    private var limitHits: [ClaudeAccountKey: [UsageWindow.Kind: LimitHit]] = [:]
    private var seenHits: Set<LimitHit> = []
    private var transcriptWatcher: FileWatcher?
    private var signInWatcher: FileWatcher?
    /// The account/org each Claude Code folder is signed in to, as last seen.
    private var cliSignIns: [String: String] = [:]
    private var liveCodex: CodexAccountInfo?
    private var lastFetch: [UUID: Date] = [:]
    private var codexAuthDate: Date?
    private var syncTask: Task<Void, Never>?
    private var watcher: FileWatcher?
    private var observers: [NSObjectProtocol] = []
    /// accounts.json exists but couldn't be read: never save over it this run.
    private var storeBroken = false
    /// Profiles (data folder paths) with an open/restart/add in flight: one at a time, never two launches.
    private var claudeBusy: Set<String> = []
    private var syncRun: Task<Void, Never>?
    /// Profiles `openClaude` is preparing; their sync may migrate them although they are "busy".
    private var openingNow: Set<UUID> = []
    /// The live Codex login the user removed from OpenAccs; not re-added until Codex signs in elsewhere.
    private var dismissedCodex: String? {
        get { defaults.string(forKey: "dismissedCodex") }
        set { defaults.set(newValue, forKey: "dismissedCodex") }
    }
    private var lastClaude: UUID? {
        didSet { defaults.set(lastClaude?.uuidString, forKey: "lastClaude") }
    }

    init(readOnly: Bool = false) {
        self.readOnly = readOnly
        store = AccountStore(file: paths.accountsFile)
        claude = ClaudeProfiles(paths: paths)
        sync = CardSync(paths: paths)
        claudeCLI = ClaudeCodeCLI(paths: paths)
        codexApp = CodexApp(paths: paths)
        codex = CodexAccounts(paths: paths, secrets: secrets, app: codexApp)
        zai = ZaiUsage(http: http)
        kimi = KimiUsage(http: http)
        grokBot = GrokBotUsage(paths: paths)
        grokCLI = GrokCLI(paths: paths)
        antigravity = AntigravityUsage(paths: paths)
        lastClaude = defaults.string(forKey: "lastClaude").flatMap(UUID.init)
        if let data = defaults.data(forKey: "panelOrder"), let order = try? JSON.decoder.decode(PanelOrder.self, from: data) {
            panelOrder = order
        }
        syncPins = defaults.bool(forKey: "syncPins")
        Task { await start() }
    }

    // MARK: Lifecycle

    private func start() async {
        let firstRun = !FileManager.default.fileExists(atPath: paths.accountsFile.path)
        do {
            accounts = try store.load()
        } catch {
            storeBroken = true
            let copy = readOnly ? nil : backupBrokenStore()
            notice = "accounts.json couldn't be read, so OpenAccs won't change it. " + (copy.map { "A copy is in \($0)." } ?? "")
        }
        if firstRun { await discover() }
        await adoptLiveCodex()
        refreshRunning()
        // Show saved measurements while the first network refresh runs.
        await readDesktopCache()
        rebuild()
        if !readOnly {
            observeApps()
            watchCards()
            watchTranscripts()
            watchCLISignIns()
            await syncClaude()
        }
        await refreshUsage(force: true)
        isReady = true
        guard !readOnly else { return }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.tick()
            }
        }
    }

    /// First launch: add profiles and signed-in apps already on this Mac.
    private func discover() async {
        for (i, found) in claude.discover().enumerated() {
            accounts.append(Account(provider: .claude, label: found.label, color: i % AccountColor.all.count,
                                    claude: ClaudeAccountInfo(dataDir: found.dataDir, legacyConfigDir: found.legacyConfigDir)))
        }
        for bot in grokBot.accounts() {
            accounts.append(Account(provider: .grok, label: "Grok Bot", color: nextColor(),
                                    grok: GrokAccountInfo(source: .grokBot, botAccount: bot)))
        }
        if let emails = try? await antigravity.accounts() { rememberAntigravity(emails) }
        save()
    }

    /// Snapshots the live Codex login into the vault and adds it when OpenAccs hasn't seen it yet
    /// (also catches sign-ins done inside Codex itself).
    private func adoptLiveCodex() async {
        let info = readOnly ? await codex.liveIdentity() : ((try? await codex.checkIn()) ?? nil)
        liveCodex = info
        codexAuthDate = modificationDate(paths.codexAuthFile)
        guard let info else { return }
        if let dismissed = dismissedCodex {
            if dismissed == Self.key(info) { return }
            if !readOnly { dismissedCodex = nil }
        }
        if let i = accounts.firstIndex(where: { $0.codex.map { Self.same($0, info) } ?? false }) {
            if accounts[i].codex?.plan != info.plan || accounts[i].codex?.email != info.email {
                accounts[i].codex = info
                save()
            }
        } else {
            accounts.append(Account(provider: .codex, label: info.email ?? "ChatGPT", color: nextColor(), codex: info))
            save()
        }
    }

    private func tick() async {
        refreshRunning()
        if modificationDate(paths.codexAuthFile) != codexAuthDate { await adoptLiveCodex() }
        await refreshUsage(force: false)
    }

    private func observeApps() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let id = app?.bundleIdentifier, id == BundleIDs.claude || id == BundleIDs.codex else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshRunning()
                    self.rebuild()
                    if id == BundleIDs.claude { self.scheduleSync() }
                }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == BundleIDs.claude, let pid = app?.processIdentifier else { return }
            MainActor.assumeIsolated { self?.claudeActivated(pid: pid) }
        })
    }

    /// Card folders of every profile: a change anywhere means a session to share.
    /// Claude Code writes a refusal with the exact reset time into a chat that runs into a limit. Read it as
    /// it happens, while the processes still show which window (account) wrote it; a refusal more than two
    /// minutes old, or one that more than one window could have written, is left alone.
    private func watchTranscripts() {
        guard transcriptWatcher == nil else { return }
        let projects = paths.claudeSharedConfigDir.appending(path: "projects", directoryHint: .isDirectory)
        let watcher = FileWatcher(paths: [projects], latency: 2, keepAll: true)
        transcriptWatcher = watcher
        Task { [weak self] in
            for await changed in watcher.changes {
                await self?.noteLimitHits(in: changed.filter { $0.hasSuffix(".jsonl") })
            }
        }
    }

    /// A Claude Code sign-in finished in Terminal: read limits now, not at the next five-minute round. Only a
    /// changed account/org counts, so the CLI rewriting `.claude.json` while it answers never loops.
    private func watchCLISignIns() {
        let dir = paths.claudeSignInsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cliSignIns = claudeCLI.folderIdentities()
        let watcher = FileWatcher(paths: [dir], latency: 1)
        signInWatcher = watcher
        Task { [weak self] in
            for await changed in watcher.changes where changed.contains(where: { $0.contains(".claude.json") }) {
                await self?.cliSignInsChanged()
            }
        }
    }

    private func cliSignInsChanged() async {
        let cli = claudeCLI
        let now = await Task.detached { cli.folderIdentities() }.value
        guard now != cliSignIns else { return }
        cliSignIns = now
        // A round already running may have asked before the sign-in finished.
        while isRefreshing { try? await Task.sleep(for: .milliseconds(200)) }
        for account in claudeAccounts { lastFetch[account.id] = nil }
        await refreshUsage(force: false)
    }

    private func noteLimitHits(in files: [String]) async {
        guard !files.isEmpty else { return }
        let claude = self.claude, seen = seenHits, since = Date().addingTimeInterval(-120)
        let found = await Task.detached {
            Set(files).flatMap { LimitHit.read(URL(filePath: $0), since: since) }.filter { !seen.contains($0) }
                .map { hit in (hit, claude.window(runningChat: hit.sessionId, cwd: hit.cwd, at: hit.at)?.standardizedFileURL.path) }
        }.value
        var changed = false
        // Each refusal is judged once: later, the chat may run in another window. It belongs to the account
        // that window showed when it ran into the limit, even if the window signs in to another one later.
        for (hit, dataDir) in found where seenHits.insert(hit).inserted {
            guard let dataDir, let account = claudeAccounts.first(where: { profile($0)?.dataDir.standardizedFileURL.path == dataDir }),
                  let key = profile(account)?.limitsAccount(addedAs: account.claude?.accountUuid),
                  (limitHits[key]?[hit.kind]?.at ?? .distantPast) < hit.at else { continue }
            limitHits[key, default: [:]][hit.kind] = hit
            changed = true
        }
        if changed { rebuild() }
    }

    private func watchCards() {
        watcher?.stop()
        let dirs = Array(Set(claudeAccounts.map { claude.resolve($0.claude!).dataDir.appending(path: "claude-code-sessions", directoryHint: .isDirectory) }))
        guard !dirs.isEmpty else { return }
        let watcher = FileWatcher(paths: dirs, latency: 2)
        self.watcher = watcher
        Task { [weak self] in
            for await _ in watcher.changes { self?.scheduleSync() }
        }
    }

    // MARK: Claude

    private var claudeAccounts: [Account] { accounts.filter { $0.provider == .claude && $0.claude != nil } }

    private func profile(_ account: Account) -> ClaudeProfile? {
        account.claude.map(claude.resolve)
    }

    private func isRunning(_ profile: ClaudeProfile) -> Bool {
        runningClaude[profile.dataDir.standardizedFileURL.path] != nil
    }

    private func refreshRunning() {
        runningClaude = Dictionary(claude.running().map { ($0.dataDir.standardizedFileURL.path, $0.pid) }, uniquingKeysWith: { a, _ in a })
    }

    private func claudeActivated(pid: pid_t) {
        guard let path = runningClaude.first(where: { $0.value == pid })?.key ?? claude.running().first(where: { $0.pid == pid })?.dataDir.standardizedFileURL.path else { return }
        let matching = claudeAccounts.filter { profile($0)?.dataDir.standardizedFileURL.path == path }
        guard let account = matching.first(where: { account in
            guard let info = account.claude, let p = profile(account) else { return false }
            return p.requestedMembershipIsSelected(info)
        }) ?? matching.first else { return }
        lastClaude = account.id
        rebuild()
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncClaude()
        }
    }

    /// Shares sessions between profiles that run on the shared `~/.claude` (not yet migrated ones are left out).
    /// One run at a time; a caller that arrives during a run waits for it, then runs again with fresh state.
    private func syncClaude() async {
        guard !readOnly else { return }
        while let current = syncRun { await current.value }
        let run = Task { await self.syncOnce(); self.syncRun = nil }
        syncRun = run
        await run.value
    }

    private func syncOnce() async {
        refreshRunning()
        // A profile on (or formerly on) its own config folder brings that folder's history into ~/.claude
        // whenever it is fully stopped (copy-only; the old folder is never changed).
        for account in claudeAccounts {
            guard let info = account.claude, info.legacyConfigDir != nil || info.migratedFrom != nil, let p = profile(account),
                  !claudeBusy.contains(p.dataDir.standardizedFileURL.path) || openingNow.contains(account.id) else { continue }
            guard !claude.mayBeRunning(p) else { continue }
            if claude.hasProcesses(p) {   // its Claude Code CLIs are still finishing: look again shortly
                scheduleSync()
                continue
            }
            // Moved already, and nothing changed in the old folder since the last import: nothing to do.
            // (Comparing its 2 GB with ~/.claude on every sync kept OpenAccs busy and windows waiting.)
            let folder = URL(filePath: info.legacyConfigDir ?? info.migratedFrom ?? "", directoryHint: .isDirectory)
            let fingerprint = await Task.detached { TranscriptMigration.fingerprint(of: folder) }.value
            if info.legacyConfigDir == nil, info.importedFingerprint == fingerprint { continue }
            do {
                try await migrateIfNeeded(account.id, fingerprint: fingerprint)
            } catch {
                notice = "\(account.label): couldn't move its history into ~/.claude (\(error.localizedDescription)). Nothing was changed in its old folder."
            }
        }
        refreshRunning()
        let shared = claudeAccounts.filter { $0.claude?.legacyConfigDir == nil }
        let profiles = Array(Set(shared.compactMap(profile)))
        let running = Set(runningClaude.keys.map { URL(filePath: $0, directoryHint: .isDirectory) })
        // Profiles still on their old config folder join history only after a restart (migration);
        // until then they only get a preview count, never writes.
        let legacy = claudeAccounts.filter { $0.claude?.legacyConfigDir != nil }.compactMap { a in profile(a).map { (a.id, $0) } }
        let sync = self.sync, pins = syncPins, claude = self.claude
        pending = await Task.detached {
            let plan = try? sync.plan(profiles: profiles, running: running, pins: pins)
            if let plan, !plan.isEmpty { _ = try? sync.apply(plan) }
            var counts: [UUID: Pending] = [:]
            for account in shared {
                guard let profile = account.claude.map(claude.resolve) else { continue }
                counts[account.id] = Pending(new: sync.pendingCount(for: profile, among: profiles),
                                             changed: profile.cardsDir.flatMap { plan?.waiting(in: $0) } ?? 0)
            }
            let runningPaths = Set(running.map(\.standardizedFileURL.path))
            for (id, profile) in legacy where runningPaths.contains(profile.dataDir.standardizedFileURL.path) {
                let preview = try? sync.plan(profiles: profiles + [profile], running: running, pins: pins)
                counts[id] = Pending(new: max(1, preview?.count(.create, for: profile.dataDir) ?? 1))
            }
            return counts
        }.value
        noteShownAccounts()
        rebuild()
    }

    /// Which account each profile's app shows. A profile remembers the first one it is seen with, so a
    /// window signed in to another account later says so instead of passing for the old one.
    private func noteShownAccounts() {
        var learned = false
        for account in claudeAccounts {
            guard var info = account.claude else { continue }
            let desktop = claude.resolve(info)
            if desktop.isConfirmed { shownAccount[account.id] = desktop.accountUuid }
            let known = Set(accounts.filter { $0.id != account.id }.compactMap {
                ClaudeAccountKey(account: $0.claude?.accountUuid, org: $0.claude?.organizationUuid)
            })
            desktop.recordIdentity(in: &info, knownMemberships: known)
            if info != account.claude, let i = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[i].claude = info
                learned = true
            }
        }
        if learned { save() }
    }

    /// "Signed in as ai42@…" when a profile's app shows another account than the one it was added with.
    private func accountNote(_ account: Account) -> String? {
        guard let expected = account.claude?.accountUuid, let shown = shownAccount[account.id], shown.lowercased() != expected.lowercased() else { return nil }
        let other = claudeAccounts.first { $0.id != account.id && $0.claude?.accountUuid?.lowercased() == shown.lowercased() }
        return other.map { "Signed in as \($0.label)" } ?? "Signed in as another account"
    }

    /// Imports an adopted profile's old history into `~/.claude` (profile must be stopped), then forgets the old folder.
    private func migrateIfNeeded(_ id: UUID, fingerprint: String) async throws {
        guard let account = accounts.first(where: { $0.id == id }),
              let legacy = account.claude?.legacyConfigDir ?? account.claude?.migratedFrom else { return }
        let firstTime = account.claude?.legacyConfigDir != nil
        let paths = self.paths
        let report = try await Task.detached {
            try TranscriptMigration.run(from: URL(filePath: legacy, directoryHint: .isDirectory),
                                        to: paths.claudeSharedConfigDir, backups: paths.backupsDir)
        }.value
        // The list may have changed during the copy: look the account up again. If the profile started
        // meanwhile (it would be on its old folder), keep it as is; the next stop copies again.
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        if let p = profile(accounts[i]), claude.mayBeRunning(p) || claude.hasProcesses(p) { return }
        // Done even with conflicts: the same old folder gives the same answer, so only a change in it imports again.
        accounts[i].claude?.importedFingerprint = fingerprint
        if firstTime {
            accounts[i].claude?.migratedFrom = legacy
            accounts[i].claude?.legacyConfigDir = nil
        }
        save()
        guard firstTime else { return }
        if !report.conflicts.isEmpty {
            let list = paths.backupsDir.appending(path: "migration-conflicts-\(Int(Date().timeIntervalSince1970)).txt")
            try? AtomicFile.write(Data((["Kept in \(legacy)/projects, differs from ~/.claude/projects:"] + report.conflicts).joined(separator: "\n").utf8), to: list)
            notice = "\(account.label): \(report.conflicts.count) file(s) differ from the shared copy and stayed in the old folder. List: \(list.path)"
        }
    }

    /// Runs `body` unless the profile already has an open/restart in flight (a double click does nothing).
    private func exclusively(_ account: Account, _ body: () async throws -> Void) async throws {
        guard let path = profile(account)?.dataDir.standardizedFileURL.path, claudeBusy.insert(path).inserted else { return }
        defer { claudeBusy.remove(path) }
        try await body()
    }

    private func openClaude(_ account: Account) async throws {
        guard var p = profile(account) else { return }
        refreshRunning()
        // Selecting an open account only shows its window. Restart is always an explicit action.
        if !isRunning(p) {
            // The sync migrates this profile first if it still uses its old config folder.
            openingNow.insert(account.id)
            defer { openingNow.remove(account.id) }
            await syncClaude()
            if accounts.first(where: { $0.id == account.id })?.claude?.legacyConfigDir != nil { throw AppError.migrationFailed }
            p = profile(accounts.first { $0.id == account.id } ?? account) ?? p
        }
        _ = try await claude.open(p)
        lastClaude = account.id
        refreshRunning()
        rebuild()
        try requireSelectedMembership(account)
    }

    private func requireSelectedMembership(_ account: Account) throws {
        guard let info = account.claude, info.organizationUuid != nil else { return }
        guard let current = profile(account), current.requestedMembershipIsSelected(info) else {
            throw AppError.selectMembership(account.label)
        }
    }

    // MARK: Usage

    func refresh() {
        Task { await refreshUsage(force: true) }
    }

    /// `openaccs refresh`: returns when every account has been asked.
    func refreshNow() async {
        await refreshUsage(force: true)
    }

    /// In a task of its own: a caller that goes away (Ctrl-C on `openaccs`) never cuts the fetches short and
    /// leaves them recorded as failures.
    private func refreshUsage(force: Bool) async {
        await Task { await self.askProviders(force: force) }.value
    }

    private func askProviders(force: Bool) async {
        if isRefreshing {
            while isRefreshing {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        grokBotAccounts = grokBot.accounts().filter { bot in !accounts.contains { $0.grok?.botAccount == bot } }
        noteShownAccounts()
        await readDesktopCache()
        for account in accounts {
            if let info = account.codex { runningCodex[account.id] = await codex.processID(info) }
        }
        rebuild()
        var groups: [ClaudeAccountKey: [Account]] = [:]
        for account in claudeAccounts {
            if let p = profile(account), let info = account.claude, let key = p.limitsAccount(addedAs: info) {
                groups[key, default: []].append(account)
            }
        }
        // Claude Code answers for the membership it is signed in to: the row's own folder, else any folder
        // signed in to the same account and organization. OpenAccs never holds a Claude sign-in itself.
        let cli = claudeCLI
        let folders = claudeAccounts.flatMap { [cli.connectionDir(for: $0.id).path] + [$0.claude?.cliConfigDir].compactMap { $0 } }
        let signIns = await Task.detached { [keys = Set(groups.keys)] in cli.signIns(folders, for: keys) }.value
        await withTaskGroup(of: (ids: [UUID], key: ClaudeAccountKey?, result: Result<UsageSnapshot, UsageError>?).self) { group in
            for account in accounts where account.provider != .claude && (force || isDue(account)) {
                group.addTask { [self] in ([account.id], nil, await self.fetchUsage(account)) }
            }
            for (key, accounts) in groups where force || accounts.contains(where: isDue) {
                let folder = signIns[key]
                group.addTask {
                    let result: Result<UsageSnapshot, UsageError>
                    do {
                        guard let folder else { throw UsageError.notConnected }
                        result = .success(try await cli.usage(configDir: URL(filePath: folder, directoryHint: .isDirectory)))
                    }
                    catch let error as UsageError { result = .failure(error) }
                    catch { result = .failure(.unexpected(error.localizedDescription)) }
                    return (accounts.map(\.id), key, result)
                }
            }
            for await (ids, key, result) in group {
                guard let result else { continue }
                if let key, case .success(let snapshot) = result { claudeUsage[key] = snapshot }
                for id in ids {
                    lastFetch[id] = Date()
                    switch result {
                    case .success(let snapshot):
                        if key == nil { usage[id] = snapshot }
                        problems[id] = nil
                    case .failure(let error):
                        problems[id] = error
                        if accounts.contains(where: { $0.id == id && $0.provider == .antigravity }) { usage[id] = nil }
                    }
                }
            }
        }
        rebuild()
    }

    private func readDesktopCache() async {
        let infos = claudeAccounts.compactMap(\.claude), claude = self.claude
        claudeAppUsage = await Task.detached {
            let known = infos.compactMap { info -> ClaudeProfile? in
                let profile = claude.resolve(info)
                return profile.accountUuid?.lowercased() == info.accountUuid?.lowercased() ? profile : nil
            }
            let keys = Set(known.compactMap { ClaudeAccountKey(account: $0.accountUuid, org: $0.orgUuid) })
            return Dictionary(uniqueKeysWithValues: keys.compactMap { key in
                ClaudeAppUsage.read(profiles: known, account: key).map { (key, $0) }
            })
        }.value
    }

    /// How often each source is worth asking (local files often, network and CLIs rarely). A read that failed on
    /// its own (offline, no answer, a Mac that fell asleep mid-read) is asked again at the next tick, so its
    /// error clears as soon as the cause does. Sign-in and setup problems wait for the person.
    private func isDue(_ account: Account) -> Bool {
        let interval: TimeInterval = switch (account.provider, problems[account.id]) {
        case (_, .network?), (_, .unexpected?): 60
        case (.grok, _): account.grok?.source == .grokBot ? 60 : 900
        case (.claude, _), (.codex, _), (.antigravity, _), (.kimi, _), (.zai, _): 300
        }
        return Date().timeIntervalSince(lastFetch[account.id] ?? .distantPast) >= interval
    }

    nonisolated private func fetchUsage(_ account: Account) async -> Result<UsageSnapshot, UsageError>? {
        do {
            return .success(try await fetchUsageThrowing(account))
        } catch let error as UsageError {
            return .failure(error)
        } catch {
            return .failure(.unexpected(error.localizedDescription))
        }
    }

    nonisolated private func fetchUsageThrowing(_ account: Account) async throws -> UsageSnapshot {
        switch account.provider {
        case .claude:
            throw UsageError.notConnected   // grouped by membership in askProviders
        case .codex:
            guard let info = account.codex else { throw UsageError.notConnected }
            return try await codex.usage(info, refresh: !readOnly)
        case .antigravity:
            guard let email = account.antigravityEmail else { throw UsageError.notConnected }
            return try await antigravity.usage(email: email)
        case .zai:
            return try await zai.fetch(apiKey: try apiKey(account), region: region(account))
        case .kimi:
            return try await kimi.fetch(apiKey: try apiKey(account), region: region(account))
        case .grok:
            guard let info = account.grok else { throw UsageError.notConnected }
            switch info.source {
            case .grokBot:
                guard let bot = info.botAccount, let snapshot = grokBot.read(account: bot) else { throw UsageError.notConnected }
                return snapshot
            case .cli:
                guard let home = info.home, !readOnly else { throw UsageError.notConnected }
                return try await grokCLI.usage(home: URL(filePath: home, directoryHint: .isDirectory))
            }
        }
    }

    nonisolated private func apiKey(_ account: Account) throws -> String {
        guard let data = try secrets.read(Self.keyName(account.id)), let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw UsageError.notConnected
        }
        return key
    }

    nonisolated private func region(_ account: Account) -> Region {
        Region(rawValue: account.apiKey?.region ?? "") ?? .global
    }

    nonisolated private static func keyName(_ id: UUID) -> String { "apikey:\(id.uuidString)" }

    // MARK: Rows

    private func rebuild() {
        var rows: [PanelRow] = []
        let now = Date()
        // Each Claude window once: whether it runs, and whose live limits it shows.
        var windows: [UUID: ClaudeProfile] = [:], keys: [UUID: ClaudeAccountKey] = [:]
        for account in claudeAccounts {
            guard let window = profile(account) else { continue }
            windows[account.id] = window
            keys[account.id] = account.claude.flatMap { window.limitsAccount(addedAs: $0) }
        }
        for account in accounts {
            var snapshot = account.provider == .antigravity ? usage[account.id] : usage[account.id]?.at(now)
            var error = errorText(problems[account.id], account: account, hasUsage: snapshot != nil)
            var needsSignIn = problems[account.id] == .needsSignIn
            if account.provider == .claude {
                let key = keys[account.id]
                snapshot = key.flatMap { claudeUsage[$0] }?.at(now)
                let saved = key.flatMap { claudeAppUsage[$0] }.flatMap { ClaudeAppUsage.current($0, now: now) }
                snapshot = UsageSnapshot.with(Array((key.flatMap { limitHits[$0] } ?? [:]).values), on: snapshot ?? saved, now: now)
                error = problems[account.id].map { problem in
                    switch problem {
                    case .needsSignIn, .notConnected: "Connect CLI for live limits"
                    case .network: "Couldn't refresh · offline"
                    default: problem.localizedDescription
                    }
                } ?? accountNote(account)
                if key == nil && error == nil { error = "Membership unknown · discover memberships" }
                if error == nil, let window = windows[account.id], let info = account.claude,
                   !window.requestedMembershipIsSelected(info) {
                    error = window.isConfirmed ? "Desktop uses another membership" : "Desktop selection unknown"
                }
                if error == nil, let snapshot, now.timeIntervalSince(snapshot.asOf) > UsageText.liveFor { error = "Usage is stale · refresh" }
                if snapshot == nil && error == nil { error = "Refresh to read limits" }
                needsSignIn = false
            }
            var row = PanelRow(
                id: account.id, provider: account.provider, label: account.label, color: account.color,
                plan: account.provider == .antigravity ? snapshot?.plan :
                    Self.plan(snapshot?.plan ?? account.claude?.plan ?? account.codex?.plan?.capitalized, label: account.label),
                state: state(of: account, window: windows[account.id], usage: snapshot),
                usage: snapshot, error: error, needsSignIn: needsSignIn
            )
            if account.provider == .claude {
                let waiting = (windows[account.id].map(isRunning) ?? false) ? pending[account.id] ?? Pending() : Pending()
                row.pendingSessions = waiting.new
                row.pendingChanges = waiting.changed
                row.limitsGroup = keys[account.id]?.description
                row.hasFolder = true
            }
            if account.provider == .claude, let profile = windows[account.id] {
                row.pid = runningClaude[profile.dataDir.standardizedFileURL.path]
                row.profilePath = profile.dataDir.path
                if let info = account.claude,
                   let key = ClaudeAccountKey(account: info.accountUuid, org: info.organizationUuid) ?? keys[account.id] {
                    let age = claudeUsage[key].map { now.timeIntervalSince($0.asOf) }
                    row.membership = ControlMembership(accountUuid: key.account, organizationUuid: key.org,
                        organizationName: info.organizationName, email: info.email,
                        observedAccountUuid: profile.accountUuid, observedOrganizationUuid: profile.orgUuid,
                        verified: keys[account.id] == key && age.map { (-60...UsageText.liveFor).contains($0) } == true && problems[account.id] == nil,
                        selected: profile.requestedMembershipIsSelected(info))
                }
            }
            if account.provider == .codex { row.pid = runningCodex[account.id] }
            rows.append(row)
        }
        markBest(&rows)
        self.rows = rows
        let claudeRows = rows.filter { $0.provider == .claude }
        // The rings use recent measurements only; stale or missing numbers draw an unknown outline.
        let selected = claudeRows.first { $0.id == lastClaude } ?? claudeRows.first { $0.state == .running } ?? claudeRows.first
        menuBarUsage = selected?.membership?.verified == true ? selected?.usage : nil
    }

    private func state(of account: Account, window: ClaudeProfile?, usage: UsageSnapshot?) -> PanelRow.State {
        switch account.provider {
        case .claude: (window.map(isRunning) ?? false) ? .running : .idle
        case .codex: runningCodex[account.id] != nil ? .running : .idle
        case .antigravity, .grok, .kimi, .zai: usage != nil ? .active : .idle
        }
    }

    /// Errors for Codex, Grok, Kimi and Z.ai. Claude explains its own above.
    private func errorText(_ problem: UsageError?, account: Account, hasUsage: Bool) -> String? {
        switch problem {
        case nil: nil
        case .needsSignIn:
            account.provider == .kimi || account.provider == .zai ? "Key no longer works" : "Sign in again"
        case .notConnected: "Not connected"
        case .noPlan: "No plan with limits"
        case .network: hasUsage ? nil : "Offline"
        case .unexpected(let message): message
        }
    }

    /// ✦ = most room left among a provider's signed-in accounts (in their tightest main window), or with none
    /// left anywhere, the one back soonest. Same rule as `openaccs best` (`ControlAccount.best`). Windows of one
    /// Claude account show the same numbers: the account is scored once and the ✦ goes on all of its windows.
    private func markBest(_ rows: inout [PanelRow]) {
        let now = Date()
        for provider in Provider.allCases {
            var groups = Set<String>()
            let scored = rows.indices.filter { i in
                rows[i].provider == provider && !rows[i].needsSignIn && rows[i].usage?.isCurrent(now: now) == true
                    && (provider != .claude || rows[i].membership?.verified == true)
                    && rows[i].limitsGroup.map { groups.insert($0).inserted } ?? true
            }.compactMap { i in rows[i].usage?.room.map { (i, $0) } }
            guard scored.count > 1, let best = Room.best(scored) else { continue }
            for i in rows.indices where i == best || (rows[best].limitsGroup != nil && rows[i].limitsGroup == rows[best].limitsGroup) {
                rows[i].isBest = true
            }
        }
    }

    // MARK: Actions

    /// Coordinator launch: wait for any operation already in flight, then inspect the actual process.
    /// Open profiles are untouched, even with pending sync changes or unknown limits.
    func launch(_ id: UUID) async throws -> ControlLaunchResult {
        guard let account = accounts.first(where: { $0.id == id }) else { throw AppError.accountRemoved }
        if let info = account.codex {
            guard !Paths.isOverridden else { throw AppError.testHome }
            let before = await codex.processID(info)
            let pid = try await codex.open(info, activate: false)
            runningCodex[id] = pid
            rebuild()
            return ControlLaunchResult(id: id, label: account.label, status: before == nil ? .opened : .alreadyOpen, pid: pid)
        }
        guard let p = profile(account) else { throw AppError.accountRemoved }
        let path = p.dataDir.standardizedFileURL.path
        while claudeBusy.contains(path) { try await Task.sleep(for: .milliseconds(100)) }
        guard accounts.contains(where: { $0.id == id }) else { throw AppError.accountRemoved }
        claudeBusy.insert(path)
        defer { claudeBusy.remove(path) }
        refreshRunning()
        if let pid = runningClaude[path] {
            rebuild()
            try requireSelectedMembership(account)
            return ControlLaunchResult(id: id, label: account.label, status: .alreadyOpen, pid: pid)
        }
        openingNow.insert(id)
        defer { openingNow.remove(id) }
        await syncClaude()
        guard let current = accounts.first(where: { $0.id == id }) else { throw AppError.accountRemoved }
        guard current.claude?.legacyConfigDir == nil else { throw AppError.migrationFailed }
        let pid = try await claude.open(profile(current) ?? p, activate: false)
        refreshRunning()
        rebuild()
        try requireSelectedMembership(current)
        return ControlLaunchResult(id: id, label: current.label, status: .opened, pid: pid)
    }

    func open(_ id: UUID) async throws {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        switch account.provider {
        case .claude:
            try await exclusively(account) { try await openClaude(account) }
        case .codex:
            guard let info = account.codex else { return }
            // A test home's sign-ins are fake; never launch the native app with them.
            guard !Paths.isOverridden else { throw AppError.testHome }
            runningCodex[id] = try await codex.open(info)
            rebuild()
            lastFetch[id] = nil
            await refreshUsage(force: false)
        case .antigravity:
            guard !Paths.isOverridden else { throw AppError.testHome }
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BundleIDs.antigravity) else {
                throw UsageError.unexpected("Install Google Antigravity to open this account.")
            }
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: .init())
        case .grok, .kimi, .zai:
            if let url = usagePage(account) { NSWorkspace.shared.open(url) }
        }
    }

    func restart(_ id: UUID) async throws {
        guard let account = accounts.first(where: { $0.id == id }), let p = profile(account) else { return }
        try await exclusively(account) {
            try await quitClaude(p)
            try await openClaude(account)
        }
    }

    private func quitClaude(_ p: ClaudeProfile) async throws {
        guard await claude.quit(p, timeout: .seconds(30)) else { throw AppError.claudeWontQuit }
        // Its bundled Claude Code processes may still be writing transcripts for a moment.
        for _ in 0..<100 where claude.hasProcesses(p) { try? await Task.sleep(for: .milliseconds(100)) }
        refreshRunning()
    }

    /// `openaccs connect`: reads the row's limits now and says what is missing.
    func connectExactLimits(_ id: UUID) async throws {
        await refreshNow()
        if let problem = problems[id] { throw problem }
    }

    func refreshProcessState() async {
        refreshRunning()
        noteShownAccounts()
        for account in accounts {
            if let info = account.codex { runningCodex[account.id] = await codex.processID(info) }
        }
        rebuild()
    }

    func rename(_ id: UUID, to label: String) {
        update(id) { $0.label = label }
    }

    func setColor(_ id: UUID, to color: Int) {
        update(id) { $0.color = color }
    }

    /// Removes the account from OpenAccs only. Never deletes a Claude profile, a login or history.
    func remove(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        if let info = account.codex {
            if let live = liveCodex, Self.same(live, info) {
                dismissedCodex = Self.key(info)   // Codex stays signed in; just stop showing it
            } else {
                Task { try? await codex.forget(info) }
            }
        }
        if account.apiKey != nil { try? secrets.delete(Self.keyName(id)) }
        accounts.removeAll { $0.id == id }
        usage[id] = nil
        problems[id] = nil
        save()
        rebuild()
        if account.provider == .claude { watchCards() }
    }

    func revealFolder(_ id: UUID) {
        guard let account = accounts.first(where: { $0.id == id }), let p = profile(account) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([p.dataDir])
    }

    func quit() { NSApplication.shared.terminate(nil) }

    // MARK: Adding

    func claudeCLIConnection(_ id: UUID) throws -> ClaudeCLIConnectionPlan {
        guard let info = accounts.first(where: { $0.id == id })?.claude else { throw AppError.accountRemoved }
        return try claudeCLI.connectionPlan(accountID: id, info: info)
    }

    func importClaudeMemberships(_ id: UUID?) async throws {
        guard !readOnly else { return }
        let source: ClaudeAccountInfo
        if let id {
            guard let info = accounts.first(where: { $0.id == id })?.claude else { throw AppError.accountRemoved }
            source = info
        } else {
            source = ClaudeAccountInfo()
        }
        let desktop = claude.resolve(source)
        // From the window's own folders on this Mac; a signed-in Claude Code names the organization.
        let cli = claudeCLI
        let folders = claudeAccounts.flatMap { [cli.connectionDir(for: $0.id).path] + [$0.claude?.cliConfigDir].compactMap { $0 } }
        let memberships = try claude.localMemberships(of: desktop) { key in
            cli.signIns(folders, for: [key])[key].flatMap { cli.identity(configDir: URL(filePath: $0, directoryHint: .isDirectory)) }
        }
        try claude.mergeMemberships(memberships, source: source, profile: desktop,
                                    accounts: &accounts, colorCount: AccountColor.all.count)
        save()
        watchCards()
        refreshRunning()
        await refreshUsage(force: true)
    }

    func addClaude(label: String) async throws {
        let id = UUID()
        let dir = try claude.makeProfileDirectory(id: id)
        // Before its first launch: the app settings and chat MCP servers of the default window, which the first sync
        // takes them from, else the window used last (its pins too, with pin sync). Its account's own settings follow
        // once it is signed in, at its first restart.
        let source = claudeAccounts.first { profile($0)?.isDefault == true } ?? claudeAccounts.first { $0.id == lastClaude } ?? claudeAccounts.first
        try AppSettings.seed(dir, from: source.flatMap(profile)?.dataDir, pins: syncPins,
                             permissionMode: AppSettings.permissionDefault(in: paths))
        let account = Account(id: id, provider: .claude, label: label.isEmpty ? "Claude" : label, color: nextColor(),
                              claude: ClaudeAccountInfo(dataDir: dir.path))
        accounts.insert(account, at: (accounts.lastIndex { $0.provider == .claude }).map { $0 + 1 } ?? 0)
        save()
        watchCards()
        try await exclusively(account) { try await openClaude(account) }
    }

    func addCodex() async throws {
        let info = try await codex.addAccount()
        if let i = accounts.firstIndex(where: { $0.codex.map { Self.same($0, info) } ?? false }) {
            accounts[i].codex = info
        } else {
            accounts.append(Account(provider: .codex, label: info.email ?? "ChatGPT", color: nextColor(), codex: info))
        }
        save()
        await refreshUsage(force: true)
    }

    func addAntigravity() async throws {
        let emails = try await antigravity.accounts()
        try Task.checkCancellation()
        // A refresh in progress may have captured its accounts before this import.
        while isRefreshing { try await Task.sleep(for: .milliseconds(100)) }
        rememberAntigravity(emails)
        save()
        rebuild()
        await refreshUsage(force: false)
    }

    private func rememberAntigravity(_ emails: [String]) {
        // A new desktop login may have replaced one whose last reading is still recent.
        for account in accounts where account.provider == .antigravity { lastFetch[account.id] = nil }
        for email in emails where !accounts.contains(where: { $0.antigravityEmail == email }) {
            accounts.append(Account(provider: .antigravity, label: email, color: nextColor(), antigravityEmail: email))
        }
    }

    func addGrokCLI() async throws {
        let id = UUID()
        let home = grokCLI.home(for: id)
        try await grokCLI.login(home: home)
        accounts.append(Account(id: id, provider: .grok, label: grokCLI.identity(home: home) ?? "Grok", color: nextColor(),
                                grok: GrokAccountInfo(source: .cli, home: home.path)))
        save()
        await refreshUsage(force: true)
    }

    func addGrokBot(account bot: String) async throws {
        accounts.append(Account(provider: .grok, label: "Grok Bot", color: nextColor(), grok: GrokAccountInfo(source: .grokBot, botAccount: bot)))
        save()
        await refreshUsage(force: true)
    }

    func addKimi(key: String, region: String) async throws {
        try await addKeyAccount(.kimi, key: key, region: region) { try await self.kimi.fetch(apiKey: $0, region: $1) }
    }

    func addZai(key: String, region: String) async throws {
        try await addKeyAccount(.zai, key: key, region: region) { try await self.zai.fetch(apiKey: $0, region: $1) }
    }

    /// Checks the key against the provider before saving it, so a typo never becomes an account.
    private func addKeyAccount(
        _ provider: Provider, key: String, region: String,
        check: (String, Region) async throws -> UsageSnapshot
    ) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = Region(rawValue: region) ?? .global
        let snapshot: UsageSnapshot
        do {
            snapshot = try await check(key, region)
        } catch UsageError.needsSignIn {
            throw AppError.keyRejected(provider.displayName)
        }
        let account = Account(provider: provider, label: provider.displayName, color: nextColor(),
                              apiKey: APIKeyAccountInfo(region: region.rawValue))
        try secrets.write(Data(key.utf8), for: Self.keyName(account.id))
        accounts.append(account)
        usage[account.id] = snapshot
        lastFetch[account.id] = Date()
        save()
        rebuild()
    }

    // MARK: Helpers

    private func update(_ id: UUID, _ change: (inout Account) -> Void) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        change(&accounts[i])
        save()
        rebuild()
    }

    private func save() {
        guard !readOnly, !storeBroken else { return }
        try? store.save(accounts)
    }

    private func nextColor() -> Int {
        let used = Set(accounts.map(\.color))
        return (0..<AccountColor.all.count).first { !used.contains($0) } ?? accounts.count % AccountColor.all.count
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func usagePage(_ account: Account) -> URL? {
        switch account.provider {
        case .grok: URL(string: "https://grok.com")
        case .kimi: URL(string: account.apiKey?.region == "china" ? "https://www.kimi.com/code/console" : "https://www.kimi.ai/code/console")
        case .zai: URL(string: account.apiKey?.region == "china" ? "https://open.bigmodel.cn" : "https://z.ai/manage-apikey/subscription")
        case .claude, .codex, .antigravity: nil
        }
    }

    /// The plan chip, unless it only repeats the label ("Grok Bot" + "Grok Bot Plan").
    static func plan(_ plan: String?, label: String) -> String? {
        guard let plan, !plan.isEmpty, !plan.lowercased().hasPrefix(label.lowercased()) else { return nil }
        let names = ["promax": "Pro Max", "pro": "Pro", "plus": "Plus", "max": "Max", "team": "Team", "free": "Free",
                     "self_serve_business_prolite": "Business", "business": "Business", "enterprise": "Enterprise"]
        return names[plan.lowercased()] ?? plan.replacingOccurrences(of: "_", with: " ").capitalized
    }

    nonisolated static func key(_ info: CodexAccountInfo) -> String { "\(info.userId):\(info.accountId)" }

    /// Copies an unreadable accounts.json into Backups before anything else happens. Returns the copy's folder.
    private func backupBrokenStore() -> String? {
        let copy = paths.backupsDir.appending(path: "accounts-\(Int(Date().timeIntervalSince1970)).json")
        guard (try? FileManager.default.createDirectory(at: paths.backupsDir, withIntermediateDirectories: true)) != nil,
              (try? FileManager.default.copyItem(at: paths.accountsFile, to: copy)) != nil else { return nil }
        return paths.backupsDir.path
    }

    nonisolated static func same(_ a: CodexAccountInfo, _ b: CodexAccountInfo) -> Bool {
        a.userId == b.userId && a.accountId == b.accountId
    }
}

/// What an open Claude window would load on a restart.
struct Pending: Equatable, Sendable {
    /// Sessions it has no card for (or got one after it launched).
    var new = 0
    /// Chats, pins and app settings that differ from the other windows'.
    var changed = 0

    var total: Int { new + changed }
}

enum AppError: LocalizedError {
    case selectMembership(String)
    case claudeWontQuit
    case keyRejected(String)
    case migrationFailed
    case testHome
    case accountRemoved

    var errorDescription: String? {
        switch self {
        case .selectMembership(let name): "Select \(name) in Claude’s account menu. This window is using another membership."
        case .claudeWontQuit: "Claude didn't quit. Finish or stop its running tasks and try again."
        case .keyRejected(let name): "\(name) didn't accept this key."
        case .migrationFailed: "Couldn't move this profile's history into ~/.claude, so it wasn't opened on the shared folder."
        case .testHome: "Desktop apps don't open with a test home (OPENACCS_HOME)."
        case .accountRemoved: "That account is no longer in OpenAccs."
        }
    }
}
