import Foundation
import OpenAccsCore

/// One organization membership of a Claude login: non-secret identity, learned on this Mac.
public struct ClaudeMembership: Sendable, Hashable {
    public let key: ClaudeAccountKey
    /// nil until a signed-in Claude Code CLI names the organization.
    public let organizationName: String?
    public let email: String?
    public let plan: String?

    public init(key: ClaudeAccountKey, organizationName: String? = nil, email: String? = nil, plan: String? = nil) {
        self.key = key
        self.organizationName = organizationName.flatMap { $0.isEmpty ? nil : $0 }
        self.email = email
        self.plan = plan
    }

    public var accountUuid: String { key.account }
    public var organizationUuid: String { key.org }
}

extension ClaudeProfile {
    /// Persist only identity actually observed in the desktop log.
    public func recordIdentity(in info: inout ClaudeAccountInfo, knownMemberships: Set<ClaudeAccountKey> = []) {
        guard isConfirmed, info.organizationUuid == nil,
              let key = ClaudeAccountKey(account: accountUuid, org: orgUuid),
              !knownMemberships.contains(key),
              info.accountUuid == nil || info.accountUuid?.lowercased() == key.account else { return }
        info.accountUuid = key.account
        info.organizationUuid = key.org
    }

    /// Requested quota identity is separate from the organization currently selected in the window.
    /// A different or unknown observed login cannot supply a pinned membership's quota.
    public func limitsAccount(addedAs info: ClaudeAccountInfo) -> ClaudeAccountKey? {
        if let stored = info.accountUuid, accountUuid?.lowercased() != stored.lowercased() { return nil }
        guard let organization = info.organizationUuid else { return limitsAccount(addedAs: info.accountUuid) }
        guard let stored = info.accountUuid, accountUuid?.lowercased() == stored.lowercased() else { return nil }
        return ClaudeAccountKey(account: stored, org: organization)
    }

    /// Exact selection proof for routing to a membership; an inferred card folder is insufficient.
    public func requestedMembershipIsSelected(_ info: ClaudeAccountInfo) -> Bool {
        guard isConfirmed, let expected = limitsAccount(addedAs: info),
              let observed = ClaudeAccountKey(account: accountUuid, org: orgUuid) else { return false }
        return expected == observed
    }
}

extension ClaudeProfiles {
    /// The memberships a window has used, read from its own folders on this Mac: Claude keeps one
    /// `<account>/<org>` session folder per membership, and its log names the one selected now.
    /// `describe` is what a signed-in Claude Code CLI says about a membership. Nothing is asked of claude.ai.
    public func localMemberships(of profile: ClaudeProfile,
                                 describe: (ClaudeAccountKey) -> ClaudeCLIIdentity? = { _ in nil }) throws -> [ClaudeMembership] {
        guard let account = profile.accountUuid?.lowercased() else { throw UsageError.needsSignIn }
        var keys = cardFolders(dataDir: profile.dataDir).filter { $0.account.lowercased() == account }
            .compactMap { ClaudeAccountKey(account: $0.account, org: $0.org) }
        if profile.isConfirmed, let selected = ClaudeAccountKey(account: profile.accountUuid, org: profile.orgUuid) { keys.append(selected) }
        var seen = Set<ClaudeAccountKey>()
        let memberships = keys.filter { seen.insert($0).inserted }.map { key in
            let who = describe(key)
            return ClaudeMembership(key: key, organizationName: who?.organization, email: who?.email)
        }
        guard !memberships.isEmpty else { throw UsageError.unexpected("Select a membership in Claude, then discover again") }
        return memberships
    }

    /// Import memberships of one desktop login without changing its selection.
    public func mergeMemberships(_ memberships: [ClaudeMembership], source: ClaudeAccountInfo,
                                 profile: ClaudeProfile, accounts: inout [Account], colorCount: Int) throws {
        if let expected = source.accountUuid, let observed = profile.accountUuid, observed.lowercased() != expected.lowercased() {
            throw UsageError.unexpected("Claude is signed in to another account")
        }
        if accounts.contains(where: {
            guard let info = $0.claude, info.organizationUuid == nil else { return false }
            return resolve(info).dataDir.standardizedFileURL.path == profile.dataDir.standardizedFileURL.path
        }) {
            guard profile.isConfirmed, let selected = ClaudeAccountKey(account: profile.accountUuid, org: profile.orgUuid),
                  memberships.contains(where: { $0.key == selected }) else {
                throw UsageError.unexpected("Select a membership in Claude, then discover again")
            }
        }
        for membership in memberships {
            let existing = accounts.firstIndex {
                guard let info = $0.claude else { return false }
                return info.accountUuid?.lowercased() == membership.accountUuid.lowercased()
                    && info.organizationUuid?.lowercased() == membership.organizationUuid.lowercased()
            }
            let unpinned = accounts.firstIndex {
                guard profile.isConfirmed, let info = $0.claude, info.organizationUuid == nil,
                      info.accountUuid == nil || info.accountUuid?.lowercased() == membership.accountUuid.lowercased() else { return false }
                return resolve(info).dataDir.standardizedFileURL.path == profile.dataDir.standardizedFileURL.path
                    && profile.orgUuid?.lowercased() == membership.organizationUuid.lowercased()
            }
            let info = ClaudeAccountInfo(dataDir: source.dataDir, legacyConfigDir: source.legacyConfigDir,
                accountUuid: membership.accountUuid,
                organizationUuid: membership.organizationUuid, organizationName: membership.organizationName,
                email: membership.email, plan: membership.plan)
            if let i = existing ?? unpinned {
                accounts[i].claude?.accountUuid = info.accountUuid
                accounts[i].claude?.organizationUuid = info.organizationUuid
                // What is unknown here never erases what the row already knows.
                if let name = info.organizationName { accounts[i].claude?.organizationName = name }
                if let email = info.email { accounts[i].claude?.email = email }
                if let plan = info.plan { accounts[i].claude?.plan = plan }
            } else {
                let used = Set(accounts.map(\.color))
                let color = (0..<colorCount).first { !used.contains($0) } ?? accounts.count % colorCount
                let label = membership.plan == "Max" ? "Personal Max"
                    : membership.organizationName ?? "Membership " + membership.organizationUuid.prefix(8)
                let account = Account(provider: .claude, label: label, color: color, claude: info)
                accounts.insert(account, at: (accounts.lastIndex { $0.provider == .claude }).map { $0 + 1 } ?? 0)
            }
        }
    }
}
