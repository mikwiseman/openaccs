import Foundation
import OpenAccsCore
import Testing
@testable import ClaudeKit

@Suite struct ClaudeMembershipTests {
    private let dir = FileManager.default.temporaryDirectory.appending(path: "openaccs-membership-\(UUID())")

    @Test func confirmedDesktopIdentityIsPersistedWithoutFollowingLaterSelection() throws {
        var info = ClaudeAccountInfo(dataDir: dir.path)
        let personal = ClaudeProfile(dataDir: URL(filePath: dir.path, directoryHint: .isDirectory), isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        personal.recordIdentity(in: &info)
        #expect(info.accountUuid == "account-a")
        #expect(info.organizationUuid == "personal-a")
        let store = AccountStore(file: dir.appending(path: "accounts.json"))
        try store.save([Account(provider: .claude, label: "Personal", claude: info)])
        var saved = try #require(store.load().first?.claude)
        let team = ClaudeProfile(dataDir: URL(filePath: dir.path, directoryHint: .isDirectory), isDefault: false, accountUuid: "account-a", orgUuid: "team-a", isConfirmed: true)
        team.recordIdentity(in: &saved)
        #expect(saved == info)
    }

    @Test func ambiguousProfileDoesNotPinAGuessedMembership() throws {
        var info = ClaudeAccountInfo(dataDir: dir.path, accountUuid: "account-a")
        var guessed = ClaudeProfile(dataDir: URL(filePath: dir.path, directoryHint: .isDirectory), isDefault: false, accountUuid: "account-a", orgUuid: "personal-a")
        guessed.orgIsGuess = true
        guessed.recordIdentity(in: &info)
        #expect(info.organizationUuid == nil)
        let original = Account(provider: .claude, label: "Login", claude: info)
        var accounts = [original]
        let profiles = ClaudeProfiles(paths: Paths(home: dir))
        #expect(throws: (any Error).self) {
            try profiles.mergeMemberships(memberships(), source: info, profile: guessed, accounts: &accounts, colorCount: 5)
        }
        #expect(accounts.first { $0.id == original.id } == original)
        #expect(accounts.count == 1)
        guessed.isConfirmed = true
        guessed.orgIsGuess = false
        try profiles.mergeMemberships(memberships(), source: info, profile: guessed, accounts: &accounts, colorCount: 5)
        let once = accounts
        try profiles.mergeMemberships(memberships(), source: info, profile: guessed, accounts: &accounts, colorCount: 5)
        #expect(accounts == once)
        #expect(accounts.count == 2)
        #expect(accounts.first { $0.id == original.id }?.claude?.organizationUuid == "personal-a")
    }

    @Test func repeatedDiscoveryKeepsRowsAndIsolatesNativeConnections() throws {
        var source = ClaudeAccountInfo(dataDir: dir.path, legacyConfigDir: "/tmp/legacy", cliConfigDir: "/tmp/personal-cli", accountUuid: "account-a")
        source.migratedFrom = "/tmp/old"
        source.importedFingerprint = "keep-fingerprint"
        let original = Account(provider: .claude, label: "My Personal", color: 3, claude: source)
        var accounts = [original]
        let profile = ClaudeProfile(dataDir: URL(filePath: dir.path, directoryHint: .isDirectory), isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        let profiles = ClaudeProfiles(paths: Paths(home: dir))
        let found = try memberships()
        try profiles.mergeMemberships(found, source: source, profile: profile, accounts: &accounts, colorCount: 5)
        let once = accounts
        try profiles.mergeMemberships(found, source: source, profile: profile, accounts: &accounts, colorCount: 5)
        #expect(accounts == once)
        #expect(accounts.count == 2)
        let personal = try #require(accounts.first { $0.id == original.id })
        #expect(personal.claude?.organizationUuid == "personal-a")
        #expect(personal.label == "My Personal")
        #expect(personal.color == 3)
        #expect(personal.claude?.cliConfigDir == "/tmp/personal-cli")
        #expect(personal.claude?.migratedFrom == "/tmp/old")
        #expect(personal.claude?.importedFingerprint == "keep-fingerprint")
        let team = try #require(accounts.first { $0.claude?.organizationUuid == "team-a" })
        #expect(team.claude?.cliConfigDir == nil)
        #expect(team.claude?.email == personal.claude?.email)
        #expect(personal.claude?.plan == "Max")
        #expect(team.claude?.plan == "Team")
    }

    @Test func revokedSelectedMembershipDoesNotLeaveAnUnpinnedDuplicate() throws {
        let info = ClaudeAccountInfo(dataDir: dir.path, accountUuid: "account-a")
        let original = Account(provider: .claude, label: "Personal", claude: info)
        var accounts = [original]
        let profile = ClaudeProfile(dataDir: dir, isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        let available = try memberships().filter { $0.organizationUuid == "team-a" }
        #expect(throws: UsageError.unexpected("Select a membership in Claude, then discover again")) {
            try ClaudeProfiles(paths: Paths(home: dir)).mergeMemberships(available, source: info, profile: profile,
                                                                       accounts: &accounts, colorCount: 5)
        }
        #expect(accounts == [original])
    }

    @Test func discoveryCannotReplaceAnExistingUnpinnedLogin() throws {
        let info = ClaudeAccountInfo(dataDir: dir.path, accountUuid: "account-b")
        let original = Account(provider: .claude, label: "Other login", claude: info)
        var accounts = [original]
        let profile = ClaudeProfile(dataDir: dir, isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        #expect(throws: UsageError.unexpected("Claude is signed in to another account")) {
            try ClaudeProfiles(paths: Paths(home: dir)).mergeMemberships(memberships(), source: info, profile: profile,
                                                                       accounts: &accounts, colorCount: 5)
        }
        #expect(accounts == [original])
    }

    @Test func confirmedObservationDoesNotDuplicateAnExistingCanonicalMembership() {
        var info = ClaudeAccountInfo(accountUuid: "account-a")
        let profile = ClaudeProfile(dataDir: dir, isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        profile.recordIdentity(in: &info, knownMemberships: [ClaudeAccountKey(account: "account-a", org: "personal-a")!])
        #expect(info.organizationUuid == nil)
    }

    @Test func anotherLoginCannotReplaceStoredIdentity() {
        var info = ClaudeAccountInfo(accountUuid: "account-b")
        let observed = ClaudeProfile(dataDir: URL(filePath: dir.path, directoryHint: .isDirectory), isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        observed.recordIdentity(in: &info)
        #expect(info.accountUuid == "account-b")
        #expect(info.organizationUuid == nil)
    }

    private func memberships() throws -> [ClaudeMembership] {
        [ClaudeMembership(key: try #require(ClaudeAccountKey(account: "account-a", org: "personal-a")),
                          organizationName: "Personal", email: "me@example.com", plan: "Max"),
         ClaudeMembership(key: try #require(ClaudeAccountKey(account: "account-a", org: "team-a")),
                          organizationName: "WaiWai", email: "me@example.com", plan: "Team")]
    }

    /// Discovery reads the window's own session folders; nothing is asked of claude.ai.
    @Test func membershipsComeFromTheWindowsOwnFolders() throws {
        let data = dir.appending(path: "profile", directoryHint: .isDirectory)
        for folder in ["account-a/personal-a", "account-a/team-a", "account-b/other-b"] {
            try FileManager.default.createDirectory(at: data.appending(path: "claude-code-sessions/\(folder)"), withIntermediateDirectories: true)
        }
        let profiles = ClaudeProfiles(paths: Paths(home: dir))
        let window = ClaudeProfile(dataDir: data, isDefault: false, accountUuid: "ACCOUNT-A", orgUuid: "new-a", isConfirmed: true)
        let found = try profiles.localMemberships(of: window) { key in
            key.org == "team-a" ? ClaudeCLIIdentity(email: "me@example.com", organization: "WaiWai", accountUuid: "account-a", organizationUuid: "team-a") : nil
        }
        // Folders of this login, plus the membership its log shows now; another login's folder is not its.
        #expect(found.map(\.key.description) == ["account-a/personal-a", "account-a/team-a", "account-a/new-a"])
        #expect(found.map(\.organizationName) == [nil, "WaiWai", nil])
        #expect(found.map(\.email) == [nil, "me@example.com", nil])

        let signedOut = ClaudeProfile(dataDir: data, isDefault: false, accountUuid: nil, orgUuid: nil)
        #expect(throws: UsageError.needsSignIn) { try profiles.localMemberships(of: signedOut) }
        let unused = ClaudeProfile(dataDir: dir.appending(path: "empty"), isDefault: false, accountUuid: "account-a", orgUuid: "team-a")
        #expect(throws: UsageError.unexpected("Select a membership in Claude, then discover again")) {
            try profiles.localMemberships(of: unused)
        }
    }

    @Test func discoveryWithoutNamesKeepsWhatARowKnowsAndLabelsNewRowsByOrganization() throws {
        let info = ClaudeAccountInfo(dataDir: dir.path, accountUuid: "account-a", organizationUuid: "personal-a",
                                     organizationName: "Personal", email: "me@example.com", plan: "Max")
        var accounts = [Account(provider: .claude, label: "Mine", claude: info)]
        let profile = ClaudeProfile(dataDir: dir, isDefault: false, accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        let bare = try memberships().map { ClaudeMembership(key: $0.key) }
        try ClaudeProfiles(paths: Paths(home: dir)).mergeMemberships(bare, source: info, profile: profile, accounts: &accounts, colorCount: 5)
        #expect(accounts.first?.claude == info)
        #expect(accounts.last?.label == "Membership team-a")
        #expect(accounts.count == 2)
    }

    @Test func quotasStayPinnedWhileTheWindowSelectsAnotherMembership() {
        let profile = ClaudeProfile(dataDir: URL(filePath: "/tmp/claude-membership"), isDefault: false,
                                    accountUuid: "account-a", orgUuid: "personal-a", isConfirmed: true)
        let team = ClaudeAccountInfo(accountUuid: "ACCOUNT-A", organizationUuid: "TEAM-A")
        #expect(profile.limitsAccount(addedAs: team)?.description == "account-a/team-a")
        #expect(!profile.requestedMembershipIsSelected(team))
        let personal = ClaudeAccountInfo(accountUuid: "account-a", organizationUuid: "personal-a")
        #expect(profile.requestedMembershipIsSelected(personal))
        #expect(profile.orgUuid == "personal-a")
    }

    @Test func wrongOrUnknownObservedAccountCannotResolveAPinnedMembership() {
        let team = ClaudeAccountInfo(accountUuid: "account-a", organizationUuid: "team-a")
        for observed in ["account-b", nil] as [String?] {
            let profile = ClaudeProfile(dataDir: URL(filePath: "/tmp/claude-membership"), isDefault: false,
                                        accountUuid: observed, orgUuid: "team-a", isConfirmed: true)
            #expect(profile.limitsAccount(addedAs: team) == nil)
            #expect(!profile.requestedMembershipIsSelected(team))
        }
    }

    @Test func unconfirmedFolderIsNotSelectionProof() {
        let profile = ClaudeProfile(dataDir: URL(filePath: "/tmp/claude-membership"), isDefault: false,
                                    accountUuid: "account-a", orgUuid: "team-a")
        #expect(!profile.requestedMembershipIsSelected(ClaudeAccountInfo(accountUuid: "account-a", organizationUuid: "team-a")))
    }

    @Test func unpinnedProfilesKeepTheirExistingLimitsResolution() {
        let profile = ClaudeProfile(dataDir: URL(filePath: "/tmp/claude-membership"), isDefault: false,
                                    accountUuid: "account-a", orgUuid: "team-a", isConfirmed: true)
        #expect(profile.limitsAccount(addedAs: ClaudeAccountInfo(accountUuid: "account-a")) ==
                profile.limitsAccount(addedAs: "account-a"))
        #expect(profile.limitsAccount(addedAs: ClaudeAccountInfo(accountUuid: "different-login")) == nil)
    }
}
