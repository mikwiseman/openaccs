import Foundation
import OpenAccsCore
import Testing
@testable import LimitsKit

@Suite struct AntigravityUsageTests {
    private let mailbox = "person@example.com"
    private let service = "http://127.0.0.1:51234/exa.language_server_pb.LanguageServerService/"
    private let summary = """
    {"response":{"groups":[
      {"displayName":"Claude and GPT models","buckets":[
        {"bucketId":"3p-weekly","window":"weekly","remainingFraction":1}]},
      {"displayName":"Gemini Models","description":"Gemini 4 Neon, Gemini 4 Hydrogen","buckets":[
        {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.75,"resetTime":"2026-12-05T12:36:26Z"},
        {"bucketId":"gemini-5h","window":"5h","remainingFraction":0,"resetTime":"2026-11-28T17:36:26.200Z"}]}
    ]}}
    """

    private func status(_ email: String) -> StubHTTPClient.Reply {
        .init(json: """
        {"userStatus":{"email":"\(email)","userTier":{"name":"Google AI Ultra"},"planStatus":{"planInfo":{"planName":"Pro"}}}}
        """)
    }

    private func reader(_ http: StubHTTPClient, running: Bool = true) throws -> AntigravityUsage {
        let home = try makeTempDir("antigravity")
        let daemon = home.appending(path: ".gemini/antigravity/daemon")
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        try Data(#"{"pid":42,"httpPort":51234,"csrfToken":"fixture"}"#.utf8)
            .write(to: daemon.appending(path: "hub_51234.json"))
        return AntigravityUsage(paths: Paths(home: home), http: http, processes: {
            running ? [.init(pid: 42, path: "/Applications/Antigravity.app/Contents/Resources/bin/language_server")] : []
        })
    }

    @Test func readsSharedGeminiLimitsAndSeparatePartnerLimits() async throws {
        let http = StubHTTPClient()
        http.on(service + "GetUserStatus", status(mailbox))
        http.on(service + "RetrieveUserQuotaSummary", .init(json: summary))
        let reader = try reader(http)
        #expect(try await reader.accounts() == [mailbox])
        let snapshot = try await reader.usage(email: mailbox.uppercased())
        #expect(snapshot.source == "Antigravity")
        #expect(snapshot.plan == "Google AI Ultra")
        #expect(snapshot.window(.fiveHour)?.usedPercent == 100)
        #expect(snapshot.window(.fiveHour)?.resetsAt == JSON.date("2026-11-28T17:36:26.200Z"))
        #expect(snapshot.window(.weekly)?.usedPercent == 25)
        #expect(snapshot.window(.weekly)?.resetsAt == JSON.date("2026-12-05T12:36:26Z"))
        let partner = try #require(snapshot.windows.first { $0.label == "Claude/GPT" })
        #expect(partner.kind == .weekly && partner.usedPercent == 0 && partner.resetsAt == nil)
        #expect(snapshot.windows.count == 3)
        #expect(http.requests.allSatisfy {
            $0.url?.host == "127.0.0.1" && $0.httpMethod == "POST"
                && $0.value(forHTTPHeaderField: "X-Codeium-Csrf-Token") == "fixture"
        })
    }

    @Test func missingAndDisabledBucketsNeverBecomeFullQuota() async throws {
        let http = StubHTTPClient()
        http.on(service + "GetUserStatus", status(mailbox))
        http.on(service + "RetrieveUserQuotaSummary", .init(json: """
        {"response":{"groups":[{"displayName":"Gemini Models","buckets":[
          {"window":"5h"},{"window":"weekly","remainingFraction":1,"disabled":true},
          {"window":"5h","remainingFraction":2},{"window":"weekly","remainingFraction":true}
        ]}]}}
        """))
        let reader = try reader(http)
        await #expect(throws: UsageError.self) { try await reader.usage(email: mailbox) }
    }

    @Test func localizedGroupNamesKeepTheirQuotaScope() async throws {
        let http = StubHTTPClient()
        http.on(service + "GetUserStatus", status(mailbox))
        let localized = summary.replacingOccurrences(of: "Gemini Models", with: "Modèles Gemini")
            .replacingOccurrences(of: "Claude and GPT models", with: "Modèles Claude et GPT")
        http.on(service + "RetrieveUserQuotaSummary", .init(json: localized))
        let snapshot = try await reader(http).usage(email: mailbox)
        #expect(snapshot.window(.fiveHour)?.usedPercent == 100)
        #expect(snapshot.windows.contains { $0.label == "Claude/GPT" })
    }

    @Test func neverAssignsAnotherAccountsQuotaEvenDuringASwitch() async throws {
        let http = StubHTTPClient()
        http.on(service + "GetUserStatus", status(mailbox), status("other@example.com"))
        http.on(service + "RetrieveUserQuotaSummary", .init(json: summary))
        let reader = try reader(http)
        await #expect(throws: UsageError.self) { try await reader.usage(email: mailbox) }
        let count = http.requests.count
        await #expect(throws: UsageError.self) { try await reader.usage(email: mailbox) }
        #expect(http.requests.dropFirst(count).allSatisfy { $0.url?.lastPathComponent == "GetUserStatus" })
    }

    @Test func ignoresStaleHubWithoutContactingItsPort() async throws {
        let http = StubHTTPClient()
        let reader = try reader(http, running: false)
        await #expect(throws: UsageError.self) { try await reader.accounts() }
        #expect(http.requests.isEmpty)
    }
}
