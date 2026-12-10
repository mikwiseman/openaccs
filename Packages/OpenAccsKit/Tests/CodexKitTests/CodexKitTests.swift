import Foundation
import OpenAccsCore
import Testing
@testable import CodexKit

@Suite struct ProfileTests {
    @Test func profilePathsLeaveRoomForMacOSUnixSockets() {
        let accounts = CodexAccounts(paths: Paths(home: URL(filePath: "/Users/mikwiseman")), secrets: MemorySecretStore())
        let socket = accounts.profileHome(Fake.info("bob")).appending(path: "app-server-daemon/daemon.sock")
        #expect(socket.path.utf8.count < 104)
    }

    @Test func opensAnotherAccountWithoutQuittingOrReplacingTheDefault() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        try box.park(Fake.auth("bob"), as: "bob")
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        #expect(try box.live() == Fake.auth("ana"))
        let home = box.accounts.profileHome(Fake.info("bob"))
        #expect(CodexAuthFile.identity(of: try Data(contentsOf: home.appending(path: "auth.json"))) == Fake.info("bob"))
        #expect(box.app.log.isEmpty) // no quit, daemon restart, or legacy launch
        #expect(box.app.profileLaunches == [home.path])
    }

    @Test func anExistingProfileOwnsItsRotatedLogin() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        try box.park(Fake.auth("bob"), as: "bob")
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        let home = box.accounts.profileHome(Fake.info("bob"))
        let rotated = Fake.auth("bob", refresh: "rt.new")
        try rotated.write(to: home.appending(path: "auth.json"))
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == rotated)
        #expect(try box.vault("bob") == rotated)
    }

    @Test func reopeningASignedOutWindowLetsTheNativeAppRenewItsLogin() async throws {
        let box = try Sandbox()
        try box.park(Fake.auth("bob"), as: "bob")
        let home = box.accounts.profileHome(Fake.info("bob"))
        let pid = try await box.accounts.open(Fake.info("bob"), activate: false)
        try FileManager.default.removeItem(at: home.appending(path: "auth.json"))
        #expect(try await box.accounts.open(Fake.info("bob"), activate: false) == pid)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
        #expect(box.app.profileLaunches == [home.path])
    }

    @Test func profilesShareSetupButKeepTheirOwnAuth() async throws {
        let box = try Sandbox()
        let config = box.paths.codexHome.appending(path: "config.toml")
        try Data("model = \"test-model\"\n".utf8).write(to: config)
        try box.park(Fake.auth("bob"), as: "bob")
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        let home = box.accounts.profileHome(Fake.info("bob"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: home.appending(path: "config.toml").path) == config.path)
        #expect(CodexAuthFile.identity(of: try Data(contentsOf: home.appending(path: "auth.json"))) == Fake.info("bob"))
    }

    @Test func existingAndNewProfilesSeeTheLocalPluginSetup() async throws {
        let box = try Sandbox()
        let source = box.paths.codexHome
        let fm = FileManager.default
        try box.park(Fake.auth("bob"), as: "bob")
        try box.park(Fake.auth("ana"), as: "ana")
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        let config = """
        model = "example"
        [marketplaces.studio]
        source_type = "local"
        source = "/example"
        [plugins."design@studio"]
        enabled = true
        """
        try Data(config.utf8).write(to: source.appending(path: "config.toml"))
        for name in ["rules", "agents", "plugins/cache/studio/design/1/skills", "plugins/cache/private-team/private/1"] {
            try fm.createDirectory(at: source.appending(path: name), withIntermediateDirectories: true)
        }
        try Data("[]".utf8).write(to: source.appending(path: "keybindings.json"))
        let index = ".tmp/bundled-marketplaces/default/.agents/plugins/marketplace.json"
        try fm.createDirectory(at: source.appending(path: index).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appending(path: index))
        for user in ["bob", "ana"] {
            _ = try await box.accounts.open(Fake.info(user), activate: false)
            let home = box.accounts.profileHome(Fake.info(user))
            for name in ["config.toml", "rules", "agents", "keybindings.json", "plugins/cache/studio/design/1/skills"] {
                #expect(home.appending(path: name).resolvingSymlinksInPath().path == source.appending(path: name).resolvingSymlinksInPath().path)
            }
            #expect(try Data(contentsOf: home.appending(path: index)) == Data("{}".utf8))
            #expect(!fm.fileExists(atPath: home.appending(path: "plugins/cache/private-team").path))
            #expect(try Data(contentsOf: home.appending(path: "auth.json")) == Fake.auth(user))
        }
    }

    @Test func profilesShareHistoryAndWriterLocksWithoutSharingTheLogin() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        try box.park(Fake.auth("bob"), as: "bob")
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        let home = box.accounts.profileHome(Fake.info("bob"))
        for name in ["sessions", "archived_sessions", "thread-writer-locks", "memories", "memories_v2", "attachments"] {
            let shared = box.paths.codexHome.appending(path: name)
            let linked = home.appending(path: name)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: linked.path) == shared.path)
            try Data("new content".utf8).write(to: linked.appending(path: "probe"))
            #expect(try String(contentsOf: shared.appending(path: "probe"), encoding: .utf8) == "new content")
        }
        #expect(try box.live() == Fake.auth("ana"))
    }

    /// Profiles from before 0.5.5 hold their own lock folders, made by Codex. A closed profile's stale lock files
    /// give way to the shared folder; anything else in it, and any history folder, is never replaced.
    @Test func aClosedProfileTradesItsOwnLockFoldersForTheSharedOnes() async throws {
        let box = try Sandbox()
        let fm = FileManager.default
        try box.setLive(Fake.auth("ana"))
        try box.park(Fake.auth("bob"), as: "bob")
        let home = box.accounts.profileHome(Fake.info("bob"))
        for name in ["mcp-oauth-locks", "thread-writer-locks"] {
            try fm.createDirectory(at: home.appending(path: name), withIntermediateDirectories: true)
            try Data().write(to: home.appending(path: "\(name)/0123.lock"))
        }
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        for name in ["mcp-oauth-locks", "thread-writer-locks"] {
            let shared = box.paths.codexHome.appending(path: name)
            #expect(try fm.destinationOfSymbolicLink(atPath: home.appending(path: name).path) == shared.path)
        }

        let other = try Sandbox()
        try other.park(Fake.auth("bob"), as: "bob")
        let kept = other.accounts.profileHome(Fake.info("bob")).appending(path: "mcp-oauth-locks")
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("not a lock".utf8).write(to: kept.appending(path: "notes.txt"))
        await #expect(throws: (any Error).self) { _ = try await other.accounts.open(Fake.info("bob"), activate: false) }
        #expect(try Data(contentsOf: kept.appending(path: "notes.txt")) == Data("not a lock".utf8))
    }

    @Test func bundledBrowserResolvesInsideEachProfileAfterSetup() async throws {
        let box = try Sandbox()
        let fm = FileManager.default
        let cache = "plugins/cache/openai-bundled"
        let service = "browser/1/scripts/browser-service.mjs"
        let shared = box.paths.codexHome.appending(path: cache)
        try fm.createDirectory(at: shared.appending(path: service).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bundled".utf8).write(to: shared.appending(path: service))
        try Data("[marketplaces.openai-bundled]\nsource_type = \"local\"\nsource = \"/example\"\n".utf8)
            .write(to: box.paths.codexHome.appending(path: "config.toml"))

        for user in ["existing", "new"] {
            let info = Fake.info(user)
            try box.park(Fake.auth(user), as: user)
            let profile = box.accounts.profileHome(info)
            let local = profile.appending(path: cache)
            if user == "existing" {
                try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: local, withDestinationURL: shared)
            }
            _ = try await box.accounts.open(info, activate: false)
            let file = local.appending(path: service)
            let expected = profile.resolvingSymlinksInPath().appending(path: "\(cache)/\(service)")
            try #require(file.resolvingSymlinksInPath().path == expected.path)
            #expect(try Data(contentsOf: file) == Data("bundled".utf8))
            try Data("profile update".utf8).write(to: file)
            _ = try await box.accounts.open(info, activate: false)
            #expect(try Data(contentsOf: file) == Data("profile update".utf8))
            #expect(try Data(contentsOf: shared.appending(path: service)) == Data("bundled".utf8))
        }
    }

    @Test func launchSharesTheNativeDatabaseDirectoryAndKeepsAuthPrivate() throws {
        let box = try Sandbox()
        let home = box.accounts.profileHome(Fake.info("bob"))
        let environment = CodexApp(paths: box.paths).environment(home: home)
        #expect(environment["CODEX_HOME"] == home.path)
        #expect(environment["CODEX_SQLITE_HOME"] == box.paths.codexHome.path)
        #expect(environment["CODEX_ELECTRON_USER_DATA_PATH"] == home.deletingLastPathComponent().appending(path: "Electron").path)
    }

    @Test func newProfilesKeepTheExistingProjectSidebarAndTheirOwnWindowPreferences() async throws {
        let box = try Sandbox()
        try box.park(Fake.auth("bob"), as: "bob")
        let home = box.accounts.profileHome(Fake.info("bob"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let filename = ".codex-global-state.json"
        let source: [String: Any] = [
            "local-projects": ["project-1": ["id": "project-1", "name": "Example", "rootPaths": ["/code/example"]]],
            "project-order": ["project-1"],
            "app-server-project-id-by-legacy-project-id-by-host": ["local:\(box.paths.codexHome.path)": ["project-1": "server-1"]],
            "electron-main-window-bounds": ["width": 900],
        ]
        try JSONSerialization.data(withJSONObject: source).write(to: box.paths.codexHome.appending(path: filename))
        try JSONSerialization.data(withJSONObject: ["electron-main-window-bounds": ["width": 700]]).write(to: home.appending(path: filename))
        _ = try await box.accounts.open(Fake.info("bob"), activate: false)
        let state = try #require(JSON.object(Data(contentsOf: home.appending(path: filename))))
        #expect((state["local-projects"] as? [String: Any])?["project-1"] != nil)
        #expect((state["electron-main-window-bounds"] as? [String: Int])?["width"] == 700)
        #expect((state["app-server-project-id-by-legacy-project-id-by-host"] as? [String: [String: String]])?["local:\(home.path)"]?["project-1"] == "server-1")
    }

    @Test func neverOverwritesAProfileSignedInAsSomeoneElse() async throws {
        let box = try Sandbox()
        try box.park(Fake.auth("bob"), as: "bob")
        let home = box.accounts.profileHome(Fake.info("bob"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Fake.auth("ana").write(to: home.appending(path: "auth.json"))
        await #expect(throws: CodexError.verifyFailed(found: "ana@example.com")) {
            try await box.accounts.open(Fake.info("bob"), activate: false)
        }
        #expect(box.app.profileLaunches.isEmpty)
    }
}

@Suite struct IdentityTests {
    @Test func readsAccountUserEmailAndPlan() {
        let info = CodexAuthFile.identity(of: Fake.auth("ana", plan: "plus"))
        #expect(info == CodexAccountInfo(userId: "user-ana", accountId: "acct-ana", email: "ana@example.com", plan: "plus"))
    }

    @Test func userIdFallsBackToUserIdThenSub() {
        func file(_ auth: [String: Any], sub: String?) -> Data {
            var claims: [String: Any] = ["https://api.openai.com/profile": ["email": "p@example.com"], "https://api.openai.com/auth": auth]
            claims["sub"] = sub
            let tokens: [String: Any] = ["id_token": Fake.jwt(claims), "access_token": "a", "refresh_token": "r", "account_id": "w1"]
            return try! JSONSerialization.data(withJSONObject: ["tokens": tokens])
        }
        let viaUserId = CodexAuthFile.identity(of: file(["user_id": "u2"], sub: "s3"))
        #expect(viaUserId?.userId == "u2")
        #expect(viaUserId?.email == "p@example.com")
        #expect(CodexAuthFile.identity(of: file([:], sub: "s3"))?.userId == "s3")
        #expect(CodexAuthFile.identity(of: file([:], sub: nil)) == nil)
    }

    @Test func rejectsApiKeyAndBrokenFiles() {
        #expect(CodexAuthFile.identity(of: Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"sk-x"}"#.utf8)) == nil)
        #expect(CodexAuthFile.identity(of: Data(#"{"tokens":{"id_token":"nope"}}"#.utf8)) == nil)
        #expect(CodexAuthFile.identity(of: Data("{\"tokens\":".utf8)) == nil)
    }

    @Test func rejectsAFileWhoseWorkspaceDisagreesWithItsIdToken() throws {
        func file(accountId: String?) throws -> Data {
            var root = try #require(JSON.object(Fake.auth("ana")))
            var tokens = Fake.tokens(Fake.auth("ana"))
            tokens["account_id"] = accountId
            root["tokens"] = tokens
            return try JSONSerialization.data(withJSONObject: root)
        }
        #expect(CodexAuthFile.identity(of: try file(accountId: "acct-bob")) == nil)  // ana's id_token, bob's workspace
        #expect(CodexAuthFile.identity(of: try file(accountId: "acct-ana")) == Fake.info("ana"))
        #expect(CodexAuthFile.identity(of: try file(accountId: nil))?.accountId == "acct-ana")
    }
}

@Suite struct VaultTests {
    @Test func checkInStoresExactBytesOnlyWhenChanged() async throws {
        let box = try Sandbox()
        #expect(try await box.accounts.checkIn() == nil)

        let live = Fake.auth("ana")
        try box.setLive(live)
        #expect(try await box.accounts.checkIn() == Fake.info("ana"))
        #expect(try box.vault("ana") == live)
        #expect(await box.accounts.hasVaultCopy(Fake.info("ana")))
        try await box.accounts.checkIn()
        #expect(box.secrets.writes == 1)

        let rotated = Fake.auth("ana", refresh: "rt.2")
        try box.setLive(rotated)
        try await box.accounts.checkIn()
        #expect(box.secrets.writes == 2)
        #expect(try box.vault("ana") == rotated)
    }

    @Test func checkInWaitsOutAHalfWrittenFile() async throws {
        let box = try Sandbox()
        let full = Fake.auth("ana")
        try box.setLive(full.prefix(40))  // Codex truncates, then writes in place
        let file = box.paths.codexAuthFile
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { try? full.write(to: file) }
        #expect(try await box.accounts.checkIn() == Fake.info("ana"))
        #expect(try box.vault("ana") == full)
    }

    @Test func forgetDeletesOnlyTheVaultCopy() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        try await box.accounts.checkIn()
        try await box.accounts.forget(Fake.info("ana"))
        #expect(try box.vault("ana") == nil)
        #expect(try box.live() == Fake.auth("ana"))
        #expect(box.app.log.isEmpty)
    }

    @Test func addAccountLogsInPrivatelyAndVaults() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        box.app.loginWrites = Fake.auth("bob")
        #expect(try await box.accounts.addAccount() == Fake.info("bob"))
        #expect(try box.vault("bob") == Fake.auth("bob"))
        let loginHome = try #require(box.app.loginHome)
        #expect(loginHome.path.hasPrefix(box.paths.appSupport.path))
        #expect(box.app.loginHomeMode == 0o700)
        #expect(!FileManager.default.fileExists(atPath: loginHome.path))
        #expect(try box.live() == Fake.auth("ana"))  // the live login is untouched
    }

    @Test func addAccountCleansUpWhenLoginLeavesNothing() async throws {
        let box = try Sandbox()
        await #expect(throws: CodexError.signInFailed) { try await box.accounts.addAccount() }
        let loginHome = try #require(box.app.loginHome)
        #expect(!FileManager.default.fileExists(atPath: loginHome.path))
    }

    @Test func signingInAgainRenewsAClosedProfile() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        let home = box.accounts.profileHome(Fake.info("bob"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let file = home.appending(path: "auth.json")
        try Fake.auth("bob", refresh: "expired").write(to: file)
        box.app.loginWrites = Fake.auth("bob", refresh: "new-login")
        _ = try await box.accounts.addAccount()
        _ = try await box.accounts.open(Fake.info("bob"))
        #expect(try Data(contentsOf: file) == box.app.loginWrites)
        #expect(try box.vault("bob") == box.app.loginWrites)
        #expect(try box.live() == Fake.auth("ana"))
    }

}

@Suite struct HolderTests {
    static let cli = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
    static let daemon = "/Users/me/.codex/packages/app-server-daemon/releases/0.163.0/CodexCLI.app/Contents/MacOS/codex"

    /// Holders in a fake process table: pid → (parent pid, executable path).
    func holders(_ box: Sandbox, _ table: [pid_t: (parent: pid_t, path: String)]) async -> [pid_t] {
        let entries = table.map { ProcessList.Entry(pid: $0.key, path: $0.value.path) }
        let parents = table.mapValues(\.parent)
        return await box.accounts.otherHolders(among: entries, parent: { parents[$0] }).map(\.pid).sorted()
    }

    @Test func theSharedDaemonAndItsUpdaterAreNotHolders() async throws {
        let box = try Sandbox()
        let (me, up) = (getpid(), getppid())
        try box.setDaemonPid("daemon.pid", pid: me, startSeconds: try #require(CodexAccounts.startSeconds(of: me)))
        try box.setDaemonPid("daemon-updater.pid", pid: up, startSeconds: try #require(CodexAccounts.startSeconds(of: up)))
        let table: [pid_t: (parent: pid_t, path: String)] = [
            me: (1, Self.daemon),
            up: (1, Self.daemon),
            4242: (4241, "/opt/homebrew/bin/codex"),  // a TUI from a standalone install
            4241: (1, "/bin/zsh"),
        ]
        #expect(await holders(box, table) == [4242])

        // A pid file whose process is gone (pid reused) protects nothing.
        try box.setDaemonPid("daemon.pid", pid: me, startSeconds: 1_790_768_499)
        #expect(await holders(box, table) == [me, 4242].sorted())
    }

    @Test func chatGPTsBundledCLICountsOnlyWhenTheAppDidNotStartIt() async throws {
        let table: [pid_t: (parent: pid_t, path: String)] = [
            100: (1, "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"),
            101: (100, Self.cli),  // the app's own app-server
            102: (101, "/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node"),
            103: (102, Self.cli),  // started by the app's agent, a few levels down
            104: (101, "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex-code-mode-host"),
            200: (1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
            201: (200, "/bin/zsh"),
            202: (201, Self.cli),  // ChatGPT's CLI run from Terminal
            203: (201, "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"),
            204: (201, "/Users/me/.codex/packages/0.150/codex"),
            205: (1, "/opt/tools/CodexCLI.app/Contents/MacOS/codex-helper"),
            206: (1, "/usr/local/bin/codex-code-mode-host"),
        ]
        #expect(await holders(try Sandbox(), table) == [202, 203, 204, 205])
    }
}

@Suite struct SwitchTests {
    /// Ana is live (with rotated tokens the vault hasn't seen), Bob is parked.
    func anaLiveBobParked() throws -> Sandbox {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana", refresh: "rt.rotated"))
        try box.park(Fake.auth("ana"), as: "ana")
        try box.park(Fake.auth("bob"), as: "bob")
        return box
    }

    @Test func quitsChecksInSwapsRelaunchesAndVerifies() async throws {
        let box = try anaLiveBobParked()
        try await box.accounts.switchTo(Fake.info("bob"))
        #expect(box.app.log == ["quit ana@example.com", "launch bob@example.com"])
        #expect(try box.live() == Fake.auth("bob"))
        #expect(try box.vault("ana") == Fake.auth("ana", refresh: "rt.rotated"))  // checked in before the swap
        let mode = try FileManager.default.attributesOfItem(atPath: box.paths.codexAuthFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(await box.accounts.liveIdentity() == Fake.info("bob"))
    }

    @Test func restartsALiveDaemonAfterTheSwap() async throws {
        let box = try anaLiveBobParked()
        let me = getpid()
        let start = try #require(CodexAccounts.startSeconds(of: me))
        let pidFile = box.paths.codexHome.appending(path: "app-server-daemon/daemon.pid")
        try FileManager.default.createDirectory(at: pidFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"pid":\#(me),"processIdentity":{"startSeconds":\#(start)}}"#.utf8).write(to: pidFile)
        try await box.accounts.switchTo(Fake.info("bob"))
        #expect(box.app.log == ["quit ana@example.com", "restartDaemon bob@example.com", "launch bob@example.com"])
    }

    @Test func ignoresAStaleDaemonPidFile() async throws {
        let box = try anaLiveBobParked()
        let pidFile = box.paths.codexHome.appending(path: "app-server-daemon/daemon.pid")
        try FileManager.default.createDirectory(at: pidFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Our own pid, but a different start time: the pid was reused.
        try Data(#"{"pid":\#(getpid()),"processIdentity":{"startSeconds":1790768499}}"#.utf8).write(to: pidFile)
        try await box.accounts.switchTo(Fake.info("bob"))
        #expect(box.app.log == ["quit ana@example.com", "launch bob@example.com"])

        #expect(CodexAccounts.livePid(pidFile: Data("\(getpid())\n".utf8)) == getpid())
        #expect(CodexAccounts.livePid(pidFile: Data("99999999".utf8)) == nil)
        #expect(CodexAccounts.livePid(pidFile: Data("garbage".utf8)) == nil)
    }

    @Test func abortsUntouchedWhenCodexWontQuit() async throws {
        let box = try anaLiveBobParked()
        box.app.quitSucceeds = false
        await #expect(throws: CodexError.appStillRunning) { try await box.accounts.switchTo(Fake.info("bob")) }
        #expect(box.app.log == ["quit ana@example.com"])
        #expect(try box.live() == Fake.auth("ana", refresh: "rt.rotated"))
        #expect(try box.vault("ana") == Fake.auth("ana"))
        #expect(box.secrets.writes == 0)
    }

    @Test func refusesKeychainOrEncryptedCredentialStores() async throws {
        for store in [#"cli_auth_credentials_store = "keyring""#, "cli_auth_credentials_store='auto' # note"] {
            let box = try anaLiveBobParked()
            try Data("model = \"gpt\"\n\(store)\n".utf8).write(to: box.paths.codexHome.appending(path: "config.toml"))
            await #expect(throws: CodexError.keychainCredentials) { try await box.accounts.switchTo(Fake.info("bob")) }
            #expect(box.app.log.isEmpty)
            #expect(try box.live() == Fake.auth("ana", refresh: "rt.rotated"))
        }
        let box = try anaLiveBobParked()
        try FileManager.default.createDirectory(at: box.paths.codexHome.appending(path: "secrets"), withIntermediateDirectories: true)
        await #expect(throws: CodexError.encryptedCredentials) { try await box.accounts.switchTo(Fake.info("bob")) }
        #expect(box.app.log.isEmpty)

        #expect(!CodexAccounts.storesCredentialsInKeychain("cli_auth_credentials_store = \"file\""))
        #expect(!CodexAccounts.storesCredentialsInKeychain("# cli_auth_credentials_store = \"keyring\""))
    }

    @Test func refusesWithoutAVaultCopy() async throws {
        let box = try anaLiveBobParked()
        await #expect(throws: CodexError.noSavedSignIn) { try await box.accounts.switchTo(Fake.info("cleo")) }
        #expect(box.app.log.isEmpty)
        #expect(try box.live() == Fake.auth("ana", refresh: "rt.rotated"))
    }

    @Test func refusesWhenTheLiveSignInCantBeSaved() async throws {
        let box = try anaLiveBobParked()
        try box.setLive(Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test"}"#.utf8))
        await #expect(throws: CodexError.unsavedSignIn) { try await box.accounts.switchTo(Fake.info("bob")) }
        #expect(box.app.log.isEmpty)
    }

    @Test func alreadyLiveJustOpensTheApp() async throws {
        let box = try anaLiveBobParked()
        try await box.accounts.switchTo(Fake.info("ana", plan: "plus"))  // plan changed; same login
        #expect(box.app.log == ["launch ana@example.com"])
        #expect(box.secrets.writes == 0)
    }

    @Test func launchesWithoutQuittingWhenCodexIsClosed() async throws {
        let box = try anaLiveBobParked()
        box.app.running = false
        try await box.accounts.switchTo(Fake.info("bob"))
        #expect(box.app.log == ["launch bob@example.com"])
    }

    @Test func verifyCatchesAnotherWriter() async throws {
        let box = try anaLiveBobParked()
        let file = box.paths.codexAuthFile
        box.app.onLaunch = { try? Fake.auth("ana").write(to: file) }  // a stale codex writes its login back
        await #expect(throws: CodexError.verifyFailed(found: "ana@example.com")) {
            try await box.accounts.switchTo(Fake.info("bob"))
        }
    }
}

@Suite struct UsageTests {
    /// `account/rateLimits/read` as codex-cli 0.174 answers for a Pro workspace.
    static func pro(_ name: String) -> Data {
        Data(#"{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":88,"windowDurationMins":10080,"resetsAt":1792874740},"secondary":null,"credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"individualLimit":null,"spendControlReached":false,"planType":"pro","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":88,"windowDurationMins":10080,"resetsAt":1792874740},"secondary":null}},"rateLimitResetCredits":{"availableCount":0,"credits":[]},"accountId":"acct-\#(name)","rateLimitUpsell":null}"#.utf8)
    }

    @Test func theLiveLoginIsAskedInTheDefaultHome() async throws {
        let box = try Sandbox()
        let live = Fake.auth("ana")
        try box.setLive(live)
        box.app.limits["default"] = .success(Self.pro("ana"))
        let usage = try await box.accounts.usage(Fake.info("ana"))
        #expect(usage.plan == "pro")
        #expect(usage.source == "Codex")
        #expect(box.app.limitsAsked == ["default"])
        #expect(try box.live() == live)
        #expect(box.secrets.writes == 0)
    }

    @Test func aProfileIsAskedInItsOwnHome() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        let home = box.accounts.profileHome(Fake.info("bob"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let rotated = Fake.auth("bob", refresh: "rt.rotated")
        try rotated.write(to: home.appending(path: "auth.json"))
        try box.park(Fake.auth("bob"), as: "bob")
        box.app.limits[home.path] = .success(Self.pro("bob"))
        _ = try await box.accounts.usage(Fake.info("bob"))
        #expect(box.app.limitsAsked == [home.path])
        // The profile keeps the login Codex rotated; a stale saved copy never replaces it.
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == rotated)
    }

    @Test func aSavedLoginGetsItsClosedProfileFirst() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        let parked = Fake.auth("bob")
        try box.park(parked, as: "bob")
        let home = box.accounts.profileHome(Fake.info("bob"))
        box.app.limits[home.path] = .success(Self.pro("bob"))
        _ = try await box.accounts.usage(Fake.info("bob"))
        let file = home.appending(path: "auth.json")
        #expect(try Data(contentsOf: file) == parked)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path))[.posixPermissions] as? Int == 0o600)
        #expect((try FileManager.default.attributesOfItem(atPath: home.path))[.posixPermissions] as? Int == 0o700)
        #expect(try box.live() == Fake.auth("ana"))
        #expect(box.secrets.writes == 0)
    }

    @Test func readOnlyNeverSeedsAProfile() async throws {
        let box = try Sandbox()
        try box.park(Fake.auth("bob"), as: "bob")
        await #expect(throws: UsageError.unexpected("Not refreshed")) {
            try await box.accounts.usage(Fake.info("bob"), refresh: false)
        }
        #expect(box.app.limitsAsked.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: box.accounts.profileHome(Fake.info("bob")).path))
    }

    @Test func aSignedOutHomeNeedsSignIn() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        box.app.limits["default"] = .failure(.needsSignIn)
        await #expect(throws: UsageError.needsSignIn) { try await box.accounts.usage(Fake.info("ana")) }
    }

    @Test func anAnswerForAnotherAccountIsRejected() async throws {
        let box = try Sandbox()
        try box.setLive(Fake.auth("ana"))
        box.app.limits["default"] = .success(Self.pro("bob"))
        await #expect(throws: UsageError.unexpected("The Codex account changed. Refresh limits.")) {
            try await box.accounts.usage(Fake.info("ana"))
        }

        // Codex signs in as someone else while it answers.
        let swapped = try Sandbox()
        try swapped.setLive(Fake.auth("ana"))
        swapped.app.limits["default"] = .success(Self.pro("ana"))
        let file = swapped.paths.codexAuthFile
        swapped.app.onLimits = { try? Fake.auth("bob").write(to: file) }
        await #expect(throws: UsageError.unexpected("The Codex account changed. Refresh limits.")) {
            try await swapped.accounts.usage(Fake.info("ana"))
        }
    }

    @Test func unknownAccountIsNotConnected() async throws {
        let box = try Sandbox()
        await #expect(throws: UsageError.notConnected) { try await box.accounts.usage(Fake.info("zed")) }
        #expect(box.app.limitsAsked.isEmpty)
    }
}

@Suite struct UsageParsingTests {
    let now = Date(timeIntervalSince1970: 1_792_000_000)

    @Test func proHasOnlyAWeeklyWindow() throws {
        let s = try CodexUsage.parse(UsageTests.pro("ana"), now: now)
        #expect(s.plan == "pro")
        #expect(s.windows == [UsageWindow(kind: .weekly, usedPercent: 88, resetsAt: Date(timeIntervalSince1970: 1_792_874_740))])
        #expect(s.credits == nil)
        #expect(s.resetsAvailable == 0)
        #expect(s.source == "Codex")
        #expect(CodexUsage.accountId(of: UsageTests.pro("ana")) == "acct-ana")
    }

    @Test func plusHasFiveHourAndWeeklyByWindowLength() throws {
        // Positions swapped on purpose: classification is by windowDurationMins.
        let json = #"{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":12,"windowDurationMins":10080,"resetsAt":1792500000},"secondary":{"usedPercent":40,"windowDurationMins":300,"resetsAt":1792003600}}}"#
        let s = try CodexUsage.parse(Data(json.utf8), now: now)
        #expect(s.window(.fiveHour) == UsageWindow(kind: .fiveHour, usedPercent: 40, resetsAt: now.addingTimeInterval(3600)))
        #expect(s.window(.weekly)?.usedPercent == 12)
        #expect(s.resetsAvailable == nil)
    }

    @Test func otherBucketsBecomeLabeledWindows() throws {
        let json = #"{"rateLimits":{"limitId":"codex","planType":"pro","primary":{"usedPercent":5,"windowDurationMins":10080,"resetsAt":1792500000}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":5,"windowDurationMins":10080,"resetsAt":1792500000}},"codex_bengalfox":{"limitId":"codex_bengalfox","limitName":"GPT-5.3-Codex-Spark","primary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":1792010000},"secondary":{"usedPercent":70,"windowDurationMins":10080,"resetsAt":1792500000}},"codex_other":{"limitId":"codex_other","limitName":null,"primary":null,"secondary":null}}}"#
        let s = try CodexUsage.parse(Data(json.utf8), now: now)
        #expect(s.windows.map(\.kind) == [.weekly, .fiveHour, .weekly])
        #expect(s.windows.map(\.label) == [nil, "GPT-5.3-Codex-Spark", "GPT-5.3-Codex-Spark"])
        #expect(s.window(.weekly)?.usedPercent == 5)
    }

    @Test func creditsAndBankedResets() throws {
        let json = #"{"rateLimits":{"limitId":"codex","planType":"plus","primary":null,"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"12.5"}},"rateLimitResetCredits":{"availableCount":2,"credits":null}}"#
        let s = try CodexUsage.parse(Data(json.utf8), now: now)
        #expect(s.credits == Credits(amount: 12.5, currency: "credits", label: "balance"))
        #expect(s.resetsAvailable == 2)
    }

    @Test func enterpriseSpendControlIsMonthly() throws {
        let json = #"{"rateLimits":{"limitId":"codex","planType":"enterprise_cbp_usage_based","primary":null,"secondary":null,"individualLimit":{"limit":"25000","used":"8000","remainingPercent":68,"resetsAt":1794000000},"spendControlReached":false}}"#
        let s = try CodexUsage.parse(Data(json.utf8), now: now)
        #expect(s.plan == "enterprise_cbp_usage_based")
        #expect(s.windows == [UsageWindow(kind: .monthly, usedPercent: 32, resetsAt: Date(timeIntervalSince1970: 1_794_000_000))])
    }

    @Test func garbageIsAnError() {
        #expect(throws: UsageError.self) { try CodexUsage.parse(Data("<html>".utf8), now: now) }
    }
}
