import Foundation
import OpenAccsCore
import Testing
@testable import ClaudeKit

@Suite struct ClaudeMembershipTests {
    @Test func oneLoginHasTwoDistinctMemberships() async throws {
        let http = StubHTTPClient()
        http.on("https://claude.ai/api/account", .init(json: #"{"uuid":"account-a","email_address":"me@example.com","memberships":[{"organization":{"uuid":"team-a","name":"WaiWai Team","organization_type":"claude_team"}},{"organization":{"uuid":"personal-a","name":"Personal","plan_display_name":"Max"}},{"organization":{"uuid":"TEAM-A","name":"WaiWai Team"}}]}"#))
        let memberships = try await ClaudeDesktopUsage(http: http).fetchMemberships(session: "sk-ant-test", account: "ACCOUNT-A")
        #expect(memberships.count == 2)
        #expect(memberships.map(\.key.description) == ["account-a/team-a", "account-a/personal-a"])
        #expect(memberships.map(\.organizationName) == ["WaiWai Team", "Personal"])
        #expect(memberships.map(\.plan) == ["Team", "Max"])
        #expect(memberships.allSatisfy { $0.email == "me@example.com" })
        #expect(http.requests.count == 1)
    }

    @Test func rejectsChangedLoginBeforeImportingItsMemberships() async throws {
        let http = StubHTTPClient()
        http.on("https://claude.ai/api/account", .init(json: #"{"uuid":"account-b","memberships":[{"organization":{"uuid":"team-a","name":"Team"}}]}"#))
        await #expect(throws: UsageError.needsSignIn) {
            try await ClaudeDesktopUsage(http: http).fetchMemberships(session: "sk-ant-test", account: "account-a")
        }
    }

    @Test func oneLoginReadsDifferentLimitsForEachMembership() async throws {
        let http = StubHTTPClient()
        http.on("https://claude.ai/api/account", .init(json: #"{"uuid":"account-a"}"#))
        http.on("https://claude.ai/api/organizations/team-a/usage", .init(json: #"{"five_hour":{"utilization":10}}"#))
        http.on("https://claude.ai/api/organizations/personal-a/usage", .init(json: #"{"five_hour":{"utilization":100}}"#))
        let reader = ClaudeDesktopUsage(http: http)
        let team = try await reader.fetch(session: "sk-ant-test", account: ClaudeAccountKey(account: "account-a", org: "team-a")!)
        let personal = try await reader.fetch(session: "sk-ant-test", account: ClaudeAccountKey(account: "account-a", org: "personal-a")!)
        #expect(team.window(.fiveHour)?.usedPercent == 10)
        #expect(personal.window(.fiveHour)?.usedPercent == 100)
        #expect(http.requests.compactMap { $0.url?.path } == ["/api/account", "/api/organizations/team-a/usage", "/api/account", "/api/organizations/personal-a/usage"])
    }

    @Test func rejectsMalformedMembershipIdentity() async throws {
        for body in [
            #"{"uuid":"account-a"}"#,
            #"{"uuid":"account-a","memberships":[{"organization":{"name":"Team"}}]}"#,
            #"{"uuid":"account-a","memberships":[{"organization":{"uuid":"../other","name":"Team"}}]}"#,
        ] {
            let http = StubHTTPClient()
            http.on("https://claude.ai/api/account", .init(json: body))
            await #expect(throws: (any Error).self) {
                try await ClaudeDesktopUsage(http: http).fetchMemberships(session: "sk-ant-test", account: "account-a")
            }
        }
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
