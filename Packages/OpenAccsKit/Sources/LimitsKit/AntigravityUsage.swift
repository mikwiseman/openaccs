import Foundation
import OpenAccsCore

/// Reads the signed-in desktop app's model quota groups through its local hub.
public struct AntigravityUsage: Sendable {
    private struct Hub: Decodable {
        let pid: Int32
        let httpPort: UInt16
        let csrfToken: String
    }

    private struct User {
        let email: String
        let plan: String?
    }

    private let paths: Paths
    private let http: any HTTPClient
    private let processes: @Sendable () -> [ProcessList.Entry]

    public init(paths: Paths, http: any HTTPClient = URLSessionHTTPClient(useSystemProxy: false),
                processes: @escaping @Sendable () -> [ProcessList.Entry] = ProcessList.all) {
        self.paths = paths
        self.http = http
        self.processes = processes
    }

    public func accounts() async throws -> [String] {
        let sessions = try await sessions()
        return Set(sessions.map { $0.user.email }).sorted()
    }

    public func usage(email: String) async throws -> UsageSnapshot {
        let sessions = try await sessions()
        guard let session = sessions.first(where: { $0.user.email == email.lowercased() }) else {
            throw UsageError.unexpected("Select this Google account in Antigravity.")
        }
        let report = try await call("RetrieveUserQuotaSummary", hub: session.hub)
        // Quotas have no account ID. A sign-in can change between these two desktop calls.
        let confirmed = try await user(at: session.hub)
        guard confirmed.email == session.user.email else {
            throw UsageError.unexpected("The Google account changed. Refresh limits.")
        }
        let groups = (report["response"] as? [String: Any])?["groups"] as? [[String: Any]] ?? []
        let windows = groups.flatMap(Self.windows)
        guard !windows.isEmpty else { throw UsageError.unexpected("Antigravity hasn't reported any limits.") }
        return UsageSnapshot(plan: confirmed.plan, windows: windows, asOf: Date(), source: "Antigravity")
    }

    private func sessions() async throws -> [(hub: Hub, user: User)] {
        let directory = paths.antigravityDaemonDir
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let hubs = files.filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .compactMap { url -> Hub? in
                guard let data = try? Data(contentsOf: url), let hub = try? JSONDecoder().decode(Hub.self, from: data),
                      hub.httpPort > 0, !hub.csrfToken.isEmpty else { return nil }
                return hub
            }
        let offline = UsageError.unexpected("Open Antigravity and sign in to read limits.")
        guard !hubs.isEmpty else { throw offline }
        // Stale descriptors can point at ports reassigned to another process after the app quits.
        let running = Set(processes().filter { $0.path.hasSuffix("/Antigravity.app/Contents/Resources/bin/language_server") }.map(\.pid))
        var sessions: [(hub: Hub, user: User)] = []
        var failure = offline
        for hub in hubs where running.contains(hub.pid) {
            do { sessions.append((hub, try await user(at: hub))) }
            catch let error as UsageError { failure = error }
        }
        guard !sessions.isEmpty else { throw failure }
        return sessions
    }

    private func user(at hub: Hub) async throws -> User {
        let result = try await call("GetUserStatus", hub: hub)
        guard let status = result["userStatus"] as? [String: Any], let email = nonEmpty(status["email"]) else {
            throw UsageError.needsSignIn
        }
        let tier = status["userTier"] as? [String: Any]
        let plan = (status["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any]
        return User(email: email.lowercased(), plan: nonEmpty(tier?["name"]) ?? nonEmpty(plan?["planName"]))
    }

    private func call(_ method: String, hub: Hub) async throws -> [String: Any] {
        let url = URL(string: "http://127.0.0.1:\(hub.httpPort)/exa.language_server_pb.LanguageServerService/\(method)")!
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        let (data, response) = try await http.send(request)
        guard response.statusCode == 200, let object = JSON.object(data) else {
            throw UsageError.unexpected("Antigravity couldn't read its account limits (HTTP \(response.statusCode)).")
        }
        return object
    }

    private static func windows(in group: [String: Any]) -> [UsageWindow] {
        guard let name = nonEmpty(group["displayName"]), let buckets = group["buckets"] as? [[String: Any]] else { return [] }
        // The main windows are shared by Gemini models, including Neon. Partner limits are independent.
        let periods: [(String, UsageWindow.Kind)] = [("5h", .fiveHour), ("weekly", .weekly)]
        return periods.compactMap { period, kind in
            guard let bucket = buckets.first(where: { $0["window"] as? String == period && $0["disabled"] as? Bool != true }),
                  let fraction = bucket["remainingFraction"] as? NSNumber, CFGetTypeID(fraction) != CFBooleanGetTypeID(),
                  (0...1).contains(fraction.doubleValue) else { return nil }
            let label: String? = switch bucket["bucketId"] as? String {
            case "gemini-5h", "gemini-weekly": nil
            case "3p-5h", "3p-weekly": "Claude/GPT"
            default: name
            }
            return UsageWindow(kind: kind, label: label, usedPercent: 100 - 100 * fraction.doubleValue,
                               resetsAt: JSON.date(bucket["resetTime"]))
        }
    }
}
