import Foundation
import OpenAccsCore

/// Non-secret identity returned by Claude's account endpoint for one membership of the current login.
public struct ClaudeMembership: Sendable, Hashable {
    public let key: ClaudeAccountKey
    public let organizationName: String
    public let email: String?
    public let plan: String?

    public var accountUuid: String { key.account }
    public var organizationUuid: String { key.org }

    /// The installed Claude desktop reads `/api/account.memberships[].organization` with these fields.
    /// Reject incomplete identity instead of importing a row that cannot select the right quota.
    static func parse(_ owner: [String: Any], account: String) throws -> [ClaudeMembership] {
        guard (owner["uuid"] as? String)?.lowercased() == account.lowercased() else { throw UsageError.needsSignIn }
        guard let memberships = owner["memberships"] as? [[String: Any]] else {
            throw UsageError.unexpected("Claude did not return its memberships")
        }
        var seen = Set<ClaudeAccountKey>()
        return try memberships.compactMap { membership in
            guard let organization = membership["organization"] as? [String: Any],
                  let key = ClaudeAccountKey(account: account, org: organization["uuid"] as? String) else {
                throw UsageError.unexpected("Claude returned a membership without a valid identity")
            }
            guard seen.insert(key).inserted else { return nil }
            let name = (organization["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let explicitPlan = (organization["plan_display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let plan: String? = if let explicitPlan, !explicitPlan.isEmpty { explicitPlan } else {
                switch organization["organization_type"] as? String {
                case "claude_max": "Max"
                case "claude_pro": "Pro"
                case "claude_team": "Team"
                case "claude_enterprise": "Enterprise"
                default: nil
                }
            }
            return ClaudeMembership(key: key, organizationName: name.flatMap { $0.isEmpty ? nil : $0 } ?? key.org,
                                    email: owner["email_address"] as? String, plan: plan)
        }
    }
}

extension ClaudeProfile {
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
