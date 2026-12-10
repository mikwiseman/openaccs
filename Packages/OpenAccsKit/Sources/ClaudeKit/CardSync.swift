import Foundation
import OpenAccsCore

/// One change to a Code-tab card folder.
public struct SyncOperation: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        /// A new card for a session the profile lacks (exclusive create; fine while it runs).
        case create
        /// A stopped profile's older card gets the newest title and activity time.
        case update
        /// An OpenAccs-made copy of a deleted session moves to Backups (stopped profiles only).
        case remove
        /// A stopped profile's sidebar gets the agreed pins: its localStorage, then its config (`file`; no `cliSessionId`).
        case pins
        /// A stopped profile gets the agreed app settings: its localStorage, then its config and new-session defaults.
        case settings
    }

    public var kind: Kind
    /// The profile's data folder.
    public var dataDir: URL
    public var file: URL
    public var cliSessionId: String
    /// Bytes to write (create, update).
    var contents: Data?
    /// The card as planned; apply skips the change if the file changed since (update, remove).
    var expected: Data?
    /// The folder is (or may be) the one its profile's app shows: edit it only while that app is closed.
    var requiresStopped = true
    /// The chat settings the card holds once written (create, update).
    var settles: [String: String]?
    /// Keep a copy of the old card first; not needed when only its activity time moves on.
    var backup = true
    /// The chats the sidebar pins once written, and the card sessionIds it pins them by (pins).
    var pins: [String]?
    var pinIds: [String]?
    /// What the profile's app settings get (settings).
    var settings: AppSettings.Write?
}

public struct SyncPlan: Sendable, Hashable {
    public var operations: [SyncOperation]
    /// Deleted sessions noticed while planning; apply remembers them so they are never recreated.
    public var tombstones: [String]
    /// Chat settings to remember for the next sync; nil when nothing new.
    var records: SyncRecords?
    /// What differs in the folders an open app has loaded, by folder path: chats whose settings differ, pins
    /// (with pin sync) and app settings. They catch up when that app restarts, shown as "N changes".
    public var waiting: [String: Int] = [:]

    public var isEmpty: Bool { operations.isEmpty && tombstones.isEmpty && records == nil }

    /// Changes in an open app's folder that wait for a restart: chats, pins and app settings.
    public func waiting(in cardsDir: URL) -> Int {
        waiting[cardsDir.standardizedFileURL.path] ?? 0
    }

    /// Number of operations of one kind, optionally for one profile ("3 new sessions").
    public func count(_ kind: SyncOperation.Kind, for dataDir: URL? = nil) -> Int {
        let path = dataDir?.standardizedFileURL.path
        return operations.filter { $0.kind == kind && (path == nil || $0.dataDir.standardizedFileURL.path == path) }.count
    }
}

public struct SyncReport: Sendable, Hashable {
    public var created = 0
    public var updated = 0
    public var removed = 0
    /// Changes left out because the file changed since planning or the profile may be running.
    public var skipped = 0
    public var failures: [String] = []
}

/// What `apply` remembers about chat settings: the agreed values and what each folder held.
struct SyncRecords: Sendable, Hashable {
    var settings: [String: [String: String]]
    var seen: [String: [String: [String: String]]]
    var pins: [String]?
    var pinsSeen: [String: [String]] = [:]
    var appSettings: [String: String]?
    var appSettingsSeen: [String: [String: String]] = [:]
}

/// Keeps every profile's Code-tab session list complete over the shared `~/.claude` transcripts, in
/// every account folder of every profile, with the same chat settings everywhere (and pins, when asked),
/// and the same app settings in every profile.
/// Cards are copied through an allow-list (never account-bound fields), created exclusively,
/// edited only where no open app has them loaded after a backup, and never deleted (moved to Backups).
public struct CardSync: Sendable {
    public let paths: Paths
    let claude: ClaudeProfiles
    let cache = CardCache()

    public init(paths: Paths) {
        self.init(claude: ClaudeProfiles(paths: paths))
    }

    init(claude: ClaudeProfiles) {
        self.paths = claude.paths
        self.claude = claude
    }

    /// Card fields that are safe to carry to another account. Not `isStarred`: a pin stays in the window that set it.
    static let copiedFields = [
        "sessionId", "cliSessionId", "cwd", "originCwd", "title", "titleSource", "createdAt", "lastActivityAt",
        "isArchived", "model", "effort", "permissionMode", "completedTurns", parentField,
    ]

    /// The chat that started this one, which the sidebar nests it under. Only the window that started it
    /// writes it, so every copy takes it from whichever card holds it.
    static let parentField = "spawnedFrom"

    /// A chat setting that is the same in every window: the last change anywhere wins.
    struct Setting: Sendable {
        enum FirstTime: Sendable {
            /// On only if every window has it on (archive: nothing shown disappears).
            case all
            /// From the copy used last.
            case freshest
        }

        /// A card field, or `parent.field` for one inside an object (`sessionSettings.ultracode`).
        var key: String
        /// true/false (missing = false); otherwise a string (missing = no opinion).
        var isFlag: Bool
        var firstTime: FirstTime
        /// Fields that go with this one, copied from the card that holds the agreed value.
        var companions: [String] = []

        private var path: (parent: String?, field: String) {
            let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : (nil, key)
        }

        func value(in object: [String: Any]) -> String? {
            let (parent, field) = path
            let raw = parent.map { (object[$0] as? [String: Any])?[field] } ?? object[field]
            return isFlag ? ((raw as? Bool) ?? false ? "true" : "false") : raw as? String
        }

        /// Sets it, keeping everything else in its parent object.
        func set(_ value: String, in object: inout [String: Any]) {
            let (parent, field) = path
            guard let parent else {
                object[field] = typed(value)
                return
            }
            var inner = object[parent] as? [String: Any] ?? [:]
            inner[field] = typed(value)
            object[parent] = inner
        }

        func typed(_ value: String) -> Any {
            isFlag ? value == "true" : value
        }
    }

    static let settings = [
        Setting(key: "isArchived", isFlag: true, firstTime: .all),
        Setting(key: "permissionMode", isFlag: false, firstTime: .freshest, companions: ["autoChosenInApp", "bypassChosenInApp"]),
        Setting(key: "effort", isFlag: false, firstTime: .freshest),
        Setting(key: "model", isFlag: false, firstTime: .freshest),
        Setting(key: "sessionSettings.ultracode", isFlag: true, firstTime: .freshest),
    ]
    static let refreshedFields = ["title", "titleSource", "lastActivityAt"]
    /// Titles someone chose: a rename in the app ("user") or through Claude's rename tool ("tool").
    /// Claude itself never lets an "auto" title replace these.
    static let chosenTitleSources: Set<String> = ["user", "tool"]

    /// What a sync would do now. Reads only; `running` = data folders of running profiles. Without `pins`, each
    /// window keeps its own pins and the last agreement is forgotten, so turning pin sync on later unpins nothing.
    public func plan(profiles: [ClaudeProfile], running: Set<URL>, pins syncsPins: Bool = true) throws -> SyncPlan {
        let runningPaths = Set(running.map(\.standardizedFileURL.path))
        // Each profile's folder for the account its app shows ("current"), plus one per account signed in
        // there before: the app reads those again on that account's next sign-in, so they can be edited
        // even while it runs. Unless Claude's log confirmed which folder the app shows: then any of them
        // may be loaded, so all of them wait for it to close.
        var targets: [ClaudeProfile] = [], current = Set<String>(), live = Set<String>(), guarded = Set<String>()
        for profile in profiles {
            let isRunning = runningPaths.contains(profile.dataDir.standardizedFileURL.path)
            let shown = profile.cardsDir?.standardizedFileURL.path
            let isSure = shown != nil && profile.isConfirmed
            for folder in claude.folders(of: profile) {
                guard let dir = folder.cardsDir?.standardizedFileURL.path else { continue }
                targets.append(folder)
                if dir == shown { current.insert(dir) }
                if dir == shown || !isSure { guarded.insert(dir) }
                if isRunning && (dir == shown || !isSure) { live.insert(dir) }
            }
        }
        let scan = try Scan(profiles: targets, paths: paths, cache: cache)
        let madeByUs = Set(scan.state.created.map(\.file))
        let agreement = Agreement(scan: scan, current: current, madeByUs: madeByUs)
        var operations: [SyncOperation] = []
        var waiting: [String: Int] = [:]
        for folder in scan.folders {
            let dir = folder.dir.path, dataDir = folder.profile.dataDir, isGuarded = guarded.contains(dir)
            var names = folder.names
            for id in scan.universe.keys.sorted() where !folder.claims.contains(id) {
                guard let source = scan.universe[id],
                      let (name, data, settles) = Self.newCard(from: source, settings: agreement.settings[id] ?? [:],
                                                               companions: agreement.companions[id], parent: scan.parents[id],
                                                               avoiding: &names) else { continue }
                operations.append(SyncOperation(kind: .create, dataDir: dataDir, file: folder.dir.appending(path: name), cliSessionId: id,
                                                contents: data, requiresStopped: isGuarded, settles: settles))
            }
            let isLive = live.contains(dir)
            var behind = 0
            for card in folder.cards {
                guard let id = card.cliSessionId else { continue }
                if scan.deleted.contains(id) {
                    guard !isLive, madeByUs.contains(card.file.path), let raw = card.contents() else { continue }
                    operations.append(SyncOperation(kind: .remove, dataDir: dataDir, file: card.file, cliSessionId: id,
                                                    expected: raw, requiresStopped: isGuarded))
                    continue
                }
                guard let fresh = scan.universe[id] else { continue }
                let wanted = agreement.settings[id] ?? [:], parent = scan.parents[id]
                if isLive {
                    if Self.differs(card.object, from: wanted) || (parent != nil && card.object[Self.parentField] == nil) { behind += 1 }
                } else if let (fields, settles, onlyActivity) = Self.updated(card, from: fresh, settings: wanted,
                                                                              companions: agreement.companions[id], parent: parent),
                          let (raw, data) = card.edited(to: fields) {
                    operations.append(SyncOperation(kind: .update, dataDir: dataDir, file: card.file, cliSessionId: id, contents: data,
                                                    expected: raw, requiresStopped: isGuarded, settles: settles, backup: !onlyActivity))
                }
            }
            if behind > 0 { waiting[dir] = behind }
        }
        var records = SyncRecords(settings: scan.state.settings, seen: scan.state.seen)
        if syncsPins {
            let pins = pinPlan(profiles: profiles, running: runningPaths, scan: scan, creating: operations)
            operations += pins.operations
            waiting.merge(pins.waiting, uniquingKeysWith: +)
            records.pins = pins.agreed ?? scan.state.pins
            records.pinsSeen = scan.state.pinsSeen.merging(pins.seen) { _, new in new }
        }
        let app = settingsPlan(profiles: profiles, running: runningPaths, state: scan.state, after: operations)
        operations += app.operations
        waiting.merge(app.waiting, uniquingKeysWith: +)
        records.appSettings = app.agreed
        records.appSettingsSeen = scan.state.appSettingsSeen.merging(app.seen) { _, new in new }
        // Added to what was remembered (a chat missing from one scan keeps its history); deleted chats go.
        records.settings.merge(agreement.settings) { _, new in new }
        for (dir, chats) in agreement.seen { records.seen[dir, default: [:]].merge(chats) { _, new in new } }
        for id in scan.deleted {
            records.settings[id] = nil
            for dir in records.seen.keys { records.seen[dir]?[id] = nil }
        }
        let isNew = records.settings != scan.state.settings || records.seen != scan.state.seen
            || records.pins != scan.state.pins || records.pinsSeen != scan.state.pinsSeen
            || records.appSettings != scan.state.appSettings || records.appSettingsSeen != scan.state.appSettingsSeen
        return SyncPlan(operations: operations, tombstones: scan.noticedDeletions.sorted(), records: isNew ? records : nil, waiting: waiting)
    }

    /// Carries out a plan. Re-checks every edit against the disk and the running apps first.
    public func apply(_ plan: SyncPlan) throws -> SyncReport {
        let before = try SyncState.load(paths.syncStateFile)
        var state = before
        if let records = plan.records {
            state.settings = records.settings
            state.seen = records.seen
            state.pins = records.pins
            state.pinsSeen = records.pinsSeen
            state.appSettings = records.appSettings
            state.appSettingsSeen = records.appSettingsSeen
        }
        let backups = Backups(base: paths.backupsDir, label: "card-sync")
        var report = SyncReport()
        for op in plan.operations {
            let folder = op.file.deletingLastPathComponent()
            do {
                switch op.kind {
                case .create:
                    guard let contents = op.contents, FS.noLinks(below: op.dataDir, to: folder) else {
                        report.skipped += 1
                        continue
                    }
                    if !FS.exists(folder) { try FS.makeDirectory(folder) }
                    guard try AtomicFile.createExclusively(contents, at: op.file) else {
                        report.skipped += 1
                        continue
                    }
                    state.created.append(SyncState.Created(file: op.file.path, cliSessionId: op.cliSessionId, createdAt: Date()))
                    report.created += 1
                case .update, .remove:
                    // Asked right before each edit: a profile may start while a long plan runs.
                    let stopped = !op.requiresStopped || claude.runningByPath().map { $0[op.dataDir.standardizedFileURL.path] == nil } ?? false
                    guard stopped, FS.noLinks(below: op.dataDir, to: folder), FS.isRegularFile(op.file),
                          let expected = op.expected, (try? Data(contentsOf: op.file)) == expected else {
                        report.skipped += 1
                        continue
                    }
                    if op.kind == .update, let contents = op.contents {
                        if op.backup { try backups.copy(op.file) }
                        try AtomicFile.write(contents, to: op.file)
                        report.updated += 1
                    } else {
                        try backups.move(op.file)
                        state.created.removeAll { $0.file == op.file.path }
                        report.removed += 1
                    }
                case .pins:
                    let stopped = claude.runningByPath().map { $0[op.dataDir.standardizedFileURL.path] == nil } ?? false
                    // localStorage is what the app reads at launch; without it the config change would be undone.
                    guard stopped, FS.isRegularFile(op.file), let contents = op.contents, let expected = op.expected,
                          (try? Data(contentsOf: op.file)) == expected, let value = op.pinIds.flatMap({ PinList.storageValue($0) }),
                          ChromiumLocalStorage.set(value, for: PinList.storageKey, origin: PinList.origin, in: op.dataDir) else {
                        report.skipped += 1
                        continue
                    }
                    if let old = PinList(dataDir: op.dataDir)?.backup() { try backups.save(old, for: op.file) }
                    try AtomicFile.write(contents, to: op.file)
                    state.pinsSeen[op.dataDir.standardizedFileURL.path] = op.pins
                    report.updated += 1
                case .settings:
                    let stopped = claude.runningByPath().map { $0[op.dataDir.standardizedFileURL.path] == nil } ?? false
                    let storage = op.dataDir.appending(path: "Local Storage/leveldb", directoryHint: .isDirectory)
                    guard stopped, let write = op.settings, [write.config, write.presets].compactMap({ $0 }).allSatisfy({
                              FS.isRegularFile($0.file) && (try? Data(contentsOf: $0.file)) == $0.expected
                          }),
                          // localStorage first, as for pins. A window that never ran has none: its app reads the copies.
                          !FS.exists(storage) || write.storage.allSatisfy({ AppSettings.apply($0, in: op.dataDir) }) else {
                        report.skipped += 1
                        continue
                    }
                    for part in [write.config, write.presets].compactMap({ $0 }) {
                        if let backup = part.backup { try backups.save(backup, for: part.file) }
                        try AtomicFile.write(part.contents, to: part.file)
                    }
                    state.appSettingsSeen[op.dataDir.standardizedFileURL.path] = write.seen
                    report.updated += 1
                }
                if let settles = op.settles { state.seen[folder.standardizedFileURL.path, default: [:]][op.cliSessionId] = settles }
            } catch {
                report.failures.append("\(op.file.lastPathComponent): \(error.localizedDescription)")
            }
        }
        state.tombstones = Set(state.tombstones).union(plan.tombstones).sorted()
        if state != before { try state.save(to: paths.syncStateFile) }
        return report
    }

    /// Sessions a running profile has not loaded: missing from it, or created by OpenAccs after it launched.
    /// 0 for a profile that is not running (it loads everything at launch).
    public func pendingCount(for profile: ClaudeProfile, among profiles: [ClaudeProfile]) -> Int {
        let path = profile.dataDir.standardizedFileURL.path
        // Over the same folders as `plan`, so sessions replaced in an older folder aren't counted as missing.
        guard let process = claude.processes().first(where: {
            guard let args = $0.arguments, !ClaudeProfiles.isHelper(args) else { return false }
            return claude.dataDir(fromArguments: args).standardizedFileURL.path == path
        }), let cardsDir = profile.cardsDir?.standardizedFileURL.path,
            let scan = try? Scan(profiles: (profiles + [profile]).flatMap(claude.folders(of:)), paths: paths, cache: cache),
            let folder = scan.folders.first(where: { $0.dir.path == cardsDir }) else { return 0 }
        let launch = process.launchDate ?? .distantFuture
        let createdAt = Dictionary(scan.state.created.map { ($0.file, $0.createdAt) }, uniquingKeysWith: max)
        return scan.universe.keys.filter { id in
            let mine = folder.cards.filter { $0.claims.contains(id) }
            return mine.allSatisfy { card in createdAt[card.file.path].map { $0 > launch } ?? false }
        }.count
    }

    /// Every sidebar brought to the agreed pins: a stopped profile's localStorage and config get them (nothing
    /// else in either changes); an open one counts them as waiting until it restarts. A chat is pinned there by the card the
    /// app shows (in its current folder, including one this sync creates), or by the card it pins it by already.
    func pinPlan(profiles: [ClaudeProfile], running: Set<String>, scan: Scan, creating: [SyncOperation])
        -> (operations: [SyncOperation], agreed: [String]?, seen: [String: [String]], waiting: [String: Int]) {
        struct Window {
            var profile: ClaudeProfile
            var key: String
            var list: PinList
            /// cliSessionId → the sessionId to pin it by; sessionIds not found in any card of the profile.
            var card: [String: String]
            var unknown: [String]
            /// The chats it pins now.
            var now: [String]
        }
        var windows: [Window] = []
        for profile in profiles {
            let key = profile.dataDir.standardizedFileURL.path
            guard !windows.contains(where: { $0.key == key }), let list = PinList(dataDir: profile.dataDir) else { continue }
            let current = profile.cardsDir?.standardizedFileURL.path
            var chat: [String: String] = [:], card: [String: String] = [:]
            for folder in scan.folders where folder.profile.dataDir.standardizedFileURL.path == key {
                for c in folder.cards {
                    guard let id = c.cliSessionId else { continue }
                    if folder.dir.path == current { card[id] = card[id] ?? c.sessionId; chat[c.sessionId] = id }
                    else if chat[c.sessionId] == nil { chat[c.sessionId] = id }
                }
            }
            for op in creating where op.kind == .create && op.file.deletingLastPathComponent().standardizedFileURL.path == current {
                let id = op.file.deletingPathExtension().lastPathComponent
                card[op.cliSessionId] = card[op.cliSessionId] ?? id
                chat[id] = op.cliSessionId
            }
            var now: [String] = []
            for id in list.ids {
                guard let c = chat[id], !now.contains(c) else { continue }
                now.append(c)
                if card[c] == nil { card[c] = id }
            }
            windows.append(Window(profile: profile, key: key, list: list, card: card, unknown: list.ids.filter { chat[$0] == nil }, now: now))
        }
        guard !windows.isEmpty else { return ([], nil, [:], [:]) }
        let agreed = PinAgreement.merge(scan.state.pins, holders: windows.map {
            PinAgreement.Holder(now: $0.now, seen: scan.state.pinsSeen[$0.key], modified: $0.list.modified)
        }, deleted: scan.deleted)
        var operations: [SyncOperation] = [], seen: [String: [String]] = [:], waiting: [String: Int] = [:]
        for window in windows {
            seen[window.key] = window.now
            let shown = agreed.filter { window.card[$0] != nil }
            if running.contains(window.key) {
                let differ = Set(window.now).symmetricDifference(shown).count
                if differ > 0, let dir = window.profile.cardsDir?.standardizedFileURL.path { waiting[dir, default: 0] += differ }
                continue
            }
            let ids = shown.compactMap { window.card[$0] } + window.unknown
            guard Set(ids) != Set(window.list.ids), let data = window.list.with(ids) else { continue }
            operations.append(SyncOperation(kind: .pins, dataDir: window.profile.dataDir, file: window.list.file, cliSessionId: "",
                                            contents: data, expected: window.list.raw, pins: shown, pinIds: ids))
        }
        return (operations, agreed, seen, waiting)
    }

    /// Every profile brought to the agreed app settings: a stopped one gets them written (after its pins when
    /// those change too: both go into its config); an open one counts what differs as waiting until it restarts.
    func settingsPlan(profiles: [ClaudeProfile], running: Set<String>, state: SyncState, after planned: [SyncOperation])
        -> (operations: [SyncOperation], agreed: [String: String]?, seen: [String: [String: String]], waiting: [String: Int]) {
        var windows: [AppSettings.Window] = []
        for profile in profiles {
            guard !windows.contains(where: { $0.key == profile.dataDir.standardizedFileURL.path }), let window = AppSettings.read(profile) else { continue }
            windows.append(window)
        }
        guard !windows.isEmpty else { return ([], state.appSettings, [:], [:]) }
        var result = AppSettings.agree(windows, agreed: state.appSettings, seen: state.appSettingsSeen)
        // The user chose this in Claude's native settings. Newly authorized accounts need their own
        // desktop opt-in; the legacy global toggle loses to an empty per-account map.
        if AppSettings.permissionDefault(in: paths) == "bypassPermissions" {
            result["bypassPermissionsModeEnabled"] = true
            result["bypassPermissionsOptIn"] = true
        } else {
            result.removeValue(forKey: "bypassPermissionsOptIn")
        }
        var operations: [SyncOperation] = [], seen: [String: [String: String]] = [:], waiting: [String: Int] = [:]
        for window in windows {
            seen[window.key] = window.digests
            if running.contains(window.key) {
                let differ = AppSettings.differences(window, result)
                if differ > 0, let dir = window.profile.cardsDir?.standardizedFileURL.path { waiting[dir, default: 0] += differ }
                continue
            }
            let pins = planned.last { $0.kind == .pins && $0.dataDir.standardizedFileURL.path == window.key }
            guard let write = AppSettings.write(window, result, base: pins?.contents) else { continue }
            operations.append(SyncOperation(kind: .settings, dataDir: window.profile.dataDir, file: window.config.file, cliSessionId: "",
                                            settings: write))
        }
        return (operations, result.compactMapValues(AppSettings.digest), seen, waiting)
    }

    // MARK: Cards

    /// A copy of `source` through the allow-list with the agreed chat settings and the chat that started it,
    /// named after its sessionId unless that name is taken.
    static func newCard(from source: Card, settings wanted: [String: String], companions: [String: Any]?, parent: Any? = nil,
                        avoiding names: inout Set<String>) -> (String, Data, [String: String])? {
        var card: [String: Any] = [:]
        for key in copiedFields {
            if let value = source.object[key], !(value is NSNull) { card[key] = value }
        }
        if card[parentField] == nil { card[parentField] = parent }
        apply(wanted, companions: companions, to: &card)
        var sessionId = source.sessionId
        if !(sessionId.hasPrefix("local_") && FS.isSafeName(sessionId)) || names.contains(sessionId + ".json") {
            repeat { sessionId = "local_" + UUID().uuidString.lowercased() } while names.contains(sessionId + ".json")
        }
        card["sessionId"] = sessionId
        guard let data = try? JSONSerialization.data(withJSONObject: card, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        names.insert(sessionId + ".json")
        return (sessionId + ".json", data, values(of: card))
    }

    /// `card`'s chat fields with lastActivityAt from `fresh` (and its title and titleSource too unless someone
    /// chose the card's title), the agreed chat settings and the chat that started it if the card lacks it, plus
    /// whether nothing but the activity time and that link changed (nothing the card held is lost).
    /// nil when nothing changes.
    static func updated(_ card: Card, from fresh: Card, settings wanted: [String: String], companions: [String: Any]?,
                        parent: Any? = nil) -> ([String: Any], [String: String], Bool)? {
        var object = card.object
        if fresh.lastActivityAt > card.lastActivityAt {
            let titleIsChosen = (card.object["titleSource"] as? String).map(chosenTitleSources.contains) ?? false
            for key in titleIsChosen ? ["lastActivityAt"] : refreshedFields {
                if let value = fresh.object[key], !(value is NSNull) { object[key] = value }
            }
        }
        if object[parentField] == nil { object[parentField] = parent }
        apply(wanted, companions: companions, to: &object)
        guard !(object as NSDictionary).isEqual(to: card.object) else { return nil }
        var additionsOnly = object
        additionsOnly["lastActivityAt"] = card.object["lastActivityAt"]
        additionsOnly[parentField] = card.object[parentField]
        return (object, values(of: object), (additionsOnly as NSDictionary).isEqual(to: card.object))
    }

    /// Sets each agreed setting the card lacks, with the fields that go with it (from the card that holds
    /// the agreed value, also when this card has the value already: Auto means more with its flag).
    static func apply(_ wanted: [String: String], companions: [String: Any]?, to object: inout [String: Any]) {
        for setting in settings {
            guard let target = wanted[setting.key] else { continue }
            if setting.value(in: object) != target { setting.set(target, in: &object) }
            if let companions, !setting.companions.isEmpty, setting.value(in: companions) == target {
                for key in setting.companions { object[key] = companions[key] }
            }
        }
    }

    static func differs(_ object: [String: Any], from wanted: [String: String]) -> Bool {
        settings.contains { setting in wanted[setting.key].map { $0 != setting.value(in: object) } ?? false }
    }

    /// The card's chat settings (choices it has no value for are left out).
    static func values(of object: [String: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for setting in settings { result[setting.key] = setting.value(in: object) }
        return result
    }
}

/// The chat settings every folder should hold. What changed since the last sync wins (the newest change
/// if several), else what was agreed before. A chat never synced before keeps every pin a window shows
/// and takes the rest from where it ran last; folders of accounts signed in before don't vote.
struct Agreement {
    /// Chat → setting → value.
    var settings: [String: [String: String]] = [:]
    /// Chat → the card holding the agreed permission mode, for the fields that go with it.
    var companions: [String: [String: Any]] = [:]
    /// What each folder holds now: folder path → chat → setting → value.
    var seen: [String: [String: [String: String]]] = [:]

    init(scan: Scan, current: Set<String>, madeByUs: Set<String>) {
        var holders: [String: [(dir: String, card: Card)]] = [:]
        for folder in scan.folders {
            for card in folder.cards {
                guard let id = card.cliSessionId, scan.universe[id] != nil else { continue }
                holders[id, default: []].append((folder.dir.path, card))
                seen[folder.dir.path, default: [:]][id] = CardSync.values(of: card.object)
            }
        }
        for (id, list) in holders {
            var agreed: [String: String] = [:]
            for setting in CardSync.settings {
                let values = list.map { (holder: $0, value: setting.value(in: $0.card.object)) }
                let changes = values.filter { item in
                    guard let value = item.value, let last = scan.state.seen[item.holder.dir]?[id]?[setting.key] else { return false }
                    return value != last
                }
                if let newest = changes.max(by: { $0.holder.card.modified < $1.holder.card.modified }) {
                    agreed[setting.key] = newest.value
                } else if let before = scan.state.settings[id]?[setting.key] {
                    agreed[setting.key] = before
                } else {
                    let shown = values.filter { current.contains($0.holder.dir) }
                    let pool = shown.isEmpty ? values : shown
                    switch setting.firstTime {
                    case .all: agreed[setting.key] = pool.allSatisfy { $0.value == "true" } ? "true" : "false"
                    case .freshest:
                        // A value from an old folder still beats none (no mode opens a chat in Manual). Among
                        // copies used at the same time, the one last opened, then one Claude wrote (OpenAccs's
                        // older copies kept the settings they were made with), then the newest file.
                        let known = pool.contains { $0.value != nil } ? pool : values
                        agreed[setting.key] = known.filter { $0.value != nil }.max { a, b in
                            let (x, y) = (a.holder.card, b.holder.card)
                            return (x.lastActivityAt, x.lastFocusedAt, madeByUs.contains(x.file.path) ? 0 : 1, x.modified)
                                < (y.lastActivityAt, y.lastFocusedAt, madeByUs.contains(y.file.path) ? 0 : 1, y.modified)
                        }?.value
                    }
                }
            }
            settings[id] = agreed
            // The flags come from a card where someone chose that mode in the app (it has them), preferably
            // one Claude wrote, then the one opened last, then the newest.
            if let mode = agreed["permissionMode"], let flags = CardSync.settings.first(where: { $0.key == "permissionMode" })?.companions {
                func rank(_ card: Card) -> (Int, Int, Double, Date) {
                    (flags.contains { card.object[$0] != nil } ? 1 : 0, madeByUs.contains(card.file.path) ? 0 : 1, card.lastFocusedAt, card.modified)
                }
                companions[id] = list.filter { $0.card.object["permissionMode"] as? String == mode }
                    .max { rank($0.card) < rank($1.card) }?.card.object
            }
        }
    }
}

/// One card file as read from disk, with only the fields a sync uses: Claude also writes account data
/// into cards (`remoteMcpServersConfig` alone can be 600 KB), which stays on disk until a card is edited.
struct Card {
    /// The fields a sync copies, and the ones that go with a permission mode.
    static let fields = Set(CardSync.copiedFields + CardSync.settings.flatMap { [String($0.key.prefix { $0 != "." })] + $0.companions })

    var file: URL
    /// The file as it was read: an edit reads the whole file again only while it is still this one.
    var version: FileVersion
    /// The card's `fields`.
    var object: [String: Any]
    var sessionId: String
    /// nil after /clear until the next message starts a new transcript. Such a card is never a source
    /// and never edited; it only claims its lineage.
    var cliSessionId: String?
    var lastActivityAt: Double
    /// When the chat was last opened in this profile; 0 if never.
    var lastFocusedAt: Double
    /// Earlier transcript ids this card replaced (`priorCliSessionIds`, `preClearCliSessionId`, and
    /// `unarchivedCliSessionId` while it has no `cliSessionId`).
    var lineage: Set<String>
    /// Every transcript id this card stands for in its profile.
    var claims: Set<String>

    /// When the file last changed (which copy changed a setting last).
    var modified: Date { version.modificationDate }

    init?(file: URL, version: FileVersion, raw: Data) {
        guard let object = JSON.object(raw), let sessionId = object["sessionId"] as? String else { return nil }
        let cli = object["cliSessionId"] as? String
        if let cli, !FS.isSafeName(cli) { return nil }
        self.file = file
        self.version = version
        self.object = object.filter { Self.fields.contains($0.key) }
        self.sessionId = sessionId
        cliSessionId = cli
        lastActivityAt = JSON.double(object["lastActivityAt"]) ?? 0
        lastFocusedAt = JSON.double(object["lastFocusedAt"]) ?? 0
        let unarchived = object["unarchivedCliSessionId"] as? String
        var lineage = Set((object["priorCliSessionIds"] as? [Any] ?? []).compactMap { $0 as? String })
        if let id = object["preClearCliSessionId"] as? String { lineage.insert(id) }
        if let cli { lineage.remove(cli) } else if let unarchived { lineage.insert(unarchived) }
        self.lineage = lineage
        claims = lineage.union([cli, unarchived].compactMap { $0 })
    }

    /// Enough to become a new session elsewhere.
    var isCopyable: Bool { object["cwd"] is String }

    /// The whole file, if it is still the version this card was read from.
    func contents() -> Data? {
        guard FS.version(file) == version, let data = try? Data(contentsOf: file), FS.version(file) == version else { return nil }
        return data
    }

    /// The whole file now, and with these values for the card's `fields` (everything else as it is).
    func edited(to values: [String: Any]) -> (Data, Data)? {
        guard let raw = contents(), var object = JSON.object(raw) else { return nil }
        for key in Self.fields { object[key] = values[key] }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return (raw, data)
    }
}

/// Cards read before, by file: one is parsed again only when its file changes, so a sync looks at each
/// file instead of parsing every card (a profile's cards can add up to 100 MB).
final class CardCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (version: FileVersion, card: Card?)] = [:]
    /// Files parsed so far.
    private(set) var reads = 0

    var cards: [Card] { lock.withLock { entries.values.compactMap(\.card) } }

    /// The card in `file`; nil when it isn't a regular file or a card.
    func card(at file: URL) -> Card? {
        guard let version = FS.version(file) else { return nil }
        if let entry = lock.withLock({ entries[file.path] }), entry.version == version { return entry.card }
        let card = (try? Data(contentsOf: file)).flatMap { Card(file: file, version: version, raw: $0) }
        lock.withLock {
            entries[file.path] = (version, card)
            reads += 1
        }
        return card
    }

    /// Forgets the files of `dir` that are gone.
    func keep(_ names: Set<String>, in dir: URL) {
        let prefix = dir.path + "/"
        lock.withLock {
            entries = entries.filter { path, _ in !path.hasPrefix(prefix) || names.contains(String(path.dropFirst(prefix.count))) }
        }
    }
}

/// One profile's current card folder.
struct CardFolder {
    var profile: ClaudeProfile
    var dir: URL
    /// The folder exists and was listed (only then can a missing card mean "deleted").
    var listed: Bool
    var names: Set<String> = []
    var cards: [Card] = []
    /// `deleted_<cliSessionId>` files Claude writes when a session is deleted.
    var tombstones: Set<String> = []
    var claims: Set<String> = []

    /// nil when the folder can't be used safely (symlinked, not a directory, unreadable).
    init?(profile: ClaudeProfile, cache: CardCache) {
        guard let cardsDir = profile.cardsDir else { return nil }
        self.profile = profile
        dir = cardsDir.standardizedFileURL
        guard FS.noLinks(below: profile.dataDir, to: dir) else { return nil }
        guard FS.exists(dir) else {
            listed = false
            return
        }
        guard let names = FS.names(in: dir) else { return nil }
        listed = true
        self.names = Set(names)
        for name in names.sorted() {
            if name.hasPrefix("deleted_") {
                let id = String(name.dropFirst("deleted_".count))
                if FS.isSafeName(id) { tombstones.insert(id) }
                continue
            }
            guard name.hasPrefix("local_"), name.hasSuffix(".json"), let card = cache.card(at: dir.appending(path: name)) else { continue }
            cards.append(card)
            claims.formUnion(card.claims)
        }
        cache.keep(self.names, in: dir)
    }
}

/// Everything a sync decision needs, read once.
struct Scan {
    var folders: [CardFolder] = []
    var state: SyncState
    /// Sessions that must never be recreated.
    var deleted: Set<String>
    /// Deletions not yet in the sync state.
    var noticedDeletions: Set<String>
    /// cliSessionId → freshest copyable card of a live session whose transcript exists.
    var universe: [String: Card] = [:]
    /// cliSessionId → the chat that started it, from any card that knows it.
    var parents: [String: Any] = [:]

    init(profiles: [ClaudeProfile], paths: Paths, cache: CardCache) throws {
        state = try SyncState.load(paths.syncStateFile)
        var seen = Set<String>()
        for profile in profiles {
            guard let folder = CardFolder(profile: profile, cache: cache), seen.insert(folder.dir.path).inserted else { continue }
            folders.append(folder)
        }

        var noticed = folders.reduce(into: Set<String>()) { $0.formUnion($1.tombstones) }
        // A card OpenAccs created that is gone (and not replaced) was deleted by the user.
        for entry in state.created {
            let file = URL(filePath: entry.file)
            guard let folder = folders.first(where: { $0.listed && $0.dir.path == file.deletingLastPathComponent().path }) else { continue }
            if !FS.exists(file) && !folder.claims.contains(entry.cliSessionId) { noticed.insert(entry.cliSessionId) }
        }
        noticed.subtract(state.tombstones)
        noticedDeletions = noticed
        deleted = noticed.union(state.tombstones)

        let superseded = folders.reduce(into: Set<String>()) { set, folder in folder.cards.forEach { set.formUnion($0.lineage) } }
        let transcripts = TranscriptIndex(projects: paths.claudeSharedConfigDir.appending(path: "projects", directoryHint: .isDirectory))
        for folder in folders {
            for card in folder.cards {
                if let id = card.cliSessionId, parents[id] == nil, let parent = card.object[CardSync.parentField], !(parent is NSNull) {
                    parents[id] = parent
                }
            }
            for card in folder.cards where card.isCopyable {
                guard let id = card.cliSessionId, !deleted.contains(id), !superseded.contains(id) else { continue }
                if let current = universe[id], current.lastActivityAt >= card.lastActivityAt { continue }
                guard transcripts.exists(id) else { continue }
                universe[id] = card
            }
        }
    }
}

/// `~/.claude/projects/<any>/<id>.jsonl`, listed once.
struct TranscriptIndex {
    private var locations: [String: [URL]] = [:]

    init(projects: URL) {
        let fm = FileManager.default
        for project in (try? fm.contentsOfDirectory(atPath: projects.path)) ?? [] {
            let dir = projects.appending(path: project, directoryHint: .isDirectory)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".jsonl") {
                locations[String(name.dropLast(".jsonl".count)), default: []].append(dir.appending(path: name))
            }
        }
    }

    /// True when a regular file (not a link) holds that transcript.
    func exists(_ id: String) -> Bool {
        file(for: id) != nil
    }

    /// The regular file (not a link) holding that transcript; the newest when a chat has copies in several
    /// project folders (it moved to another folder or worktree).
    func file(for id: String) -> URL? {
        locations[id]?.filter(FS.isRegularFile).max { (FS.modificationDate($0) ?? .distantPast) < (FS.modificationDate($1) ?? .distantPast) }
    }
}

/// `claude-sync.json`: cards OpenAccs created (for deletion detection and undo), deleted sessions, and
/// the chat settings of the last sync.
struct SyncState: Codable, Equatable {
    struct Created: Codable, Hashable {
        var file: String
        var cliSessionId: String
        var createdAt: Date
    }

    var created: [Created] = []
    var tombstones: [String] = []
    /// Chat settings agreed at the last sync: chat → setting → value.
    var settings: [String: [String: String]] = [:]
    /// What each card folder held then (or got from OpenAccs): folder path → chat → setting → value.
    var seen: [String: [String: [String: String]]] = [:]
    /// The chats every sidebar pins, in order, agreed at the last sync (nil before the first one).
    var pins: [String]?
    /// What each profile's sidebar pinned then (or got from OpenAccs): data folder path → chats.
    var pinsSeen: [String: [String]] = [:]
    /// The app settings agreed at the last sync (nil before the first one), and what each profile held then
    /// (or got from OpenAccs): data folder path → setting → digest. Digests only: MCP servers can hold keys.
    var appSettings: [String: String]?
    var appSettingsSeen: [String: [String: String]] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        created = try c.decodeIfPresent([Created].self, forKey: .created) ?? []
        tombstones = try c.decodeIfPresent([String].self, forKey: .tombstones) ?? []
        settings = try c.decodeIfPresent([String: [String: String]].self, forKey: .settings) ?? [:]
        seen = try c.decodeIfPresent([String: [String: [String: String]]].self, forKey: .seen) ?? [:]
        pins = try c.decodeIfPresent([String].self, forKey: .pins)
        pinsSeen = try c.decodeIfPresent([String: [String]].self, forKey: .pinsSeen) ?? [:]
        appSettings = try c.decodeIfPresent([String: String].self, forKey: .appSettings)
        appSettingsSeen = try c.decodeIfPresent([String: [String: String]].self, forKey: .appSettingsSeen) ?? [:]
    }

    static func load(_ url: URL) throws -> SyncState {
        guard let data = try? Data(contentsOf: url) else { return SyncState() }
        return try JSON.decoder.decode(SyncState.self, from: data)
    }

    func save(to url: URL) throws {
        try AtomicFile.write(JSON.encoder.encode(self), to: url, permissions: 0o600)
    }
}
