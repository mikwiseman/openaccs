import Foundation
import OpenAccsCore

/// Limits as Codex itself reports them: `account/rateLimits/read` on its own `codex app-server`.
/// Codex signs the request and renews its sign-in; OpenAccs never sends a Codex token anywhere.
enum CodexUsage {
    /// Starts `codex app-server` on stdio, asks once and lets it exit. Returns the answer's `result`.
    static func read(executable: URL, environment: [String: String], directory: URL) async throws -> Data {
        let server = try LineProcess(executable, ["app-server"], environment: environment, currentDirectory: directory)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        server.send(json: ["id": 0, "method": "initialize",
                           "params": ["clientInfo": ["name": "openaccs", "title": "OpenAccs", "version": version]]])
        server.send(json: ["method": "initialized"])
        server.send(json: ["id": 1, "method": "account/rateLimits/read"])
        let reply = await server.firstJSON(timeout: .seconds(30)) { JSON.double($0["id"]) == 1 }
        // Let Codex exit on stdin EOF: it may be saving a renewed sign-in.
        await server.finish(grace: .seconds(10))
        guard let reply else { throw UsageError.unexpected("Codex did not answer") }
        if let result = reply["result"] as? [String: Any] { return try JSONSerialization.data(withJSONObject: result) }
        let message = text((reply["error"] as? [String: Any])?["message"]) ?? "no limits"
        if message.contains("authentication required") { throw UsageError.needsSignIn }
        throw UsageError.unexpected("Codex: " + message.prefix(200))
    }

    /// Maps `GetAccountRateLimitsResponse`. Windows are classified by `windowDurationMins`, never by
    /// primary/secondary position.
    static func parse(_ data: Data, now: Date = Date()) throws -> UsageSnapshot {
        guard let root = JSON.object(data), let main = root["rateLimits"] as? [String: Any] else {
            throw UsageError.unexpected("Unreadable Codex limits")
        }
        var windows = self.windows(of: main, label: nil)
        // Credit-metered workspaces have no rate limit, only a monthly spend limit.
        if windows.isEmpty, let limit = main["individualLimit"] as? [String: Any], let left = JSON.double(limit["remainingPercent"]) {
            windows.append(UsageWindow(kind: .monthly, usedPercent: 100 - left, resetsAt: JSON.date(limit["resetsAt"])))
        }
        let buckets = root["rateLimitsByLimitId"] as? [String: Any] ?? [:]
        for id in buckets.keys.sorted() where id != text(main["limitId"]) ?? "codex" {
            guard let bucket = buckets[id] as? [String: Any] else { continue }
            windows += self.windows(of: bucket, label: text(bucket["limitName"]) ?? id)
        }

        var credits: Credits?
        if let c = main["credits"] as? [String: Any], c["hasCredits"] as? Bool == true,
           let balance = JSON.double(c["balance"]), balance > 0 {
            credits = Credits(amount: balance, currency: "credits", label: "balance")
        }
        let resets = JSON.double((root["rateLimitResetCredits"] as? [String: Any])?["availableCount"]).map { Int($0) }
        return UsageSnapshot(
            plan: text(main["planType"]), windows: windows, credits: credits,
            resetsAvailable: resets, asOf: now, source: "Codex"
        )
    }

    /// The workspace the answer is for, when Codex's backend names it.
    static func accountId(of data: Data) -> String? {
        text(JSON.object(data)?["accountId"])
    }

    private static func windows(of bucket: [String: Any], label: String?) -> [UsageWindow] {
        ["primary", "secondary"].compactMap { key in
            guard let w = bucket[key] as? [String: Any], let used = JSON.double(w["usedPercent"]) else { return nil }
            let minutes = JSON.double(w["windowDurationMins"]).map { Int($0) }
            return UsageWindow(kind: kind(minutes: minutes), label: label, usedPercent: used, resetsAt: JSON.date(w["resetsAt"]))
        }
    }

    private static func kind(minutes: Int?) -> UsageWindow.Kind {
        switch minutes {
        case 300?: .fiveHour
        case 10_080?: .weekly
        case let m? where (28 * 1440...31 * 1440).contains(m): .monthly
        default: .other
        }
    }
}
