import CryptoKit
import Foundation
import OpenAccsCore
import Security

/// Persisted port and local shared secret for the OpenAccs loopback MCP gateway.
/// Stored with 0600 permissions inside Application Support/OpenAccs; never synced across machines.
public struct MCPGatewayState: Codable, Sendable, Equatable {
    public static let defaultPort: UInt16 = 49159
    public static let tokenHeader = "X-OpenAccs-Token"

    public var port: UInt16
    public var token: String

    public init(port: UInt16 = Self.defaultPort, token: String) {
        self.port = port
        self.token = token
    }

    public static func file(paths: Paths = Paths()) -> URL {
        paths.appSupport.appending(path: "mcp-gateway-state.json")
    }

    public static func load(paths: Paths = Paths()) -> MCPGatewayState? {
        guard let data = try? Data(contentsOf: file(paths: paths)),
              let state = try? JSON.decoder.decode(MCPGatewayState.self, from: data),
              state.port >= 1024, state.token.count >= 32 else { return nil }
        return state
    }

    /// Loads the existing state or creates a new secret with the default port.
    public static func loadOrCreate(paths: Paths = Paths()) throws -> MCPGatewayState {
        if let existing = load(paths: paths) { return existing }
        let state = MCPGatewayState(port: defaultPort, token: randomToken(bytes: 32))
        try save(state, paths: paths)
        return state
    }

    public static func save(_ state: MCPGatewayState, paths: Paths = Paths()) throws {
        let data = try JSON.encoder.encode(state)
        try AtomicFile.write(data, to: file(paths: paths), permissions: 0o600)
    }

    public var baseURL: String { "http://127.0.0.1:\(port)" }

    public func mcpURL(for name: String) -> String {
        "\(baseURL)/mcp/\(name)"
    }

    /// Fast synchronous JSON output for `openaccs mcp-auth` (used by Claude `headersHelper` and Codex `http_headers_helper`).
    public static func authHeaderJSON(paths: Paths = Paths()) -> String? {
        guard let state = load(paths: paths) else { return nil }
        let obj = [tokenHeader: state.token]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// If `text` points at an OpenAccs local gateway endpoint (`http://127.0.0.1:<port>/mcp/<name>` or `localhost`),
    /// returns the server name; otherwise nil.
    public static func gatewayServerName(from urlText: String) -> String? {
        guard let components = URLComponents(string: urlText),
              components.scheme?.lowercased() == "http",
              let host = components.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "mcp", isValidServerName(parts[1]) else { return nil }
        return parts[1]
    }

    public static func isValidServerName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_-]*/) != nil
    }

    public static func randomToken(bytes count: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }
}

/// Canonical remote HTTP MCP server managed by the OpenAccs local gateway.
/// Secrets (OAuth tokens, literal secret headers, pre-registered client secrets) live only in SecretStore (Keychain).
public struct GatewayServer: Codable, Sendable, Equatable, Identifiable {
    public struct OAuthClientConfig: Codable, Sendable, Equatable {
        public var clientId: String
        public var hasClientSecret: Bool = false
        public var issuer: String?
        public var tokenEndpoint: String?
        public var scopes: [String] = []

        public init(clientId: String, hasClientSecret: Bool = false, issuer: String? = nil,
                    tokenEndpoint: String? = nil, scopes: [String] = []) {
            self.clientId = clientId
            self.hasClientSecret = hasClientSecret
            self.issuer = issuer
            self.tokenEndpoint = tokenEndpoint
            self.scopes = scopes
        }
    }

    /// Auth behavior for an upstream HTTP MCP server.
    public enum AuthMode: String, Codable, Sendable, Equatable {
        /// Detect automatically: if explicit headers exist use them; else try OAuth grant, or probe upstream once (handles public no-auth servers too).
        case auto
        /// Always requires an OAuth 2.1 grant.
        case oauth
        /// Public unauthenticated remote MCP server (e.g. docs servers).
        case publicAccess
    }

    public var id: String { name }
    public var name: String
    public var url: String
    /// "http" (Streamable HTTP) or "sse".
    public var transport: String = "http"
    public var authMode: AuthMode = .auto
    /// Environment variable passed as `Authorization: Bearer <value>`.
    public var bearerTokenEnvVar: String?
    /// Header name -> environment variable name.
    public var envHeaders: [String: String] = [:]
    /// Names of headers whose literal secret values are stored in SecretStore, never on disk.
    public var secretHeaderNames: [String] = []
    /// Non-secret static headers (e.g. static non-credential headers).
    public var staticHeaders: [String: String] = [:]
    /// Shell command printing a JSON object of HTTP headers (`headersHelper` / `http_headers_helper`).
    public var headersHelper: String?
    /// Working directory when executing `headersHelper`.
    public var helperCwd: String?
    public var timeoutMs: Int?
    public var enabledTools: [String]?
    public var disabledTools: [String] = []
    public var disabled: Bool = false
    public var oauth: OAuthClientConfig?

    public init(name: String, url: String, transport: String = "http",
                authMode: AuthMode = .auto,
                bearerTokenEnvVar: String? = nil, envHeaders: [String: String] = [:],
                secretHeaderNames: [String] = [], staticHeaders: [String: String] = [:],
                headersHelper: String? = nil, helperCwd: String? = nil,
                timeoutMs: Int? = nil, enabledTools: [String]? = nil,
                disabledTools: [String] = [], disabled: Bool = false,
                oauth: OAuthClientConfig? = nil) {
        self.name = name
        self.url = url
        self.transport = transport
        self.authMode = authMode
        self.bearerTokenEnvVar = bearerTokenEnvVar
        self.envHeaders = envHeaders
        self.secretHeaderNames = secretHeaderNames
        self.staticHeaders = staticHeaders
        self.headersHelper = headersHelper
        self.helperCwd = helperCwd
        self.timeoutMs = timeoutMs
        self.enabledTools = enabledTools
        self.disabledTools = disabledTools
        self.disabled = disabled
        self.oauth = oauth
    }

    /// True when this server supplies explicit credentials (env vars, Keychain headers, or helper script)
    /// rather than relying on interactive OAuth 2.1.
    public var usesExplicitAuth: Bool {
        bearerTokenEnvVar != nil
            || !envHeaders.isEmpty
            || !secretHeaderNames.isEmpty
            || headersHelper != nil
            || staticHeaders.keys.contains { $0.lowercased() == "authorization" }
    }

    public var hasToolFilter: Bool {
        enabledTools != nil || !disabledTools.isEmpty
    }

    public func allowsTool(_ toolName: String) -> Bool {
        if let enabledTools, !enabledTools.contains(toolName) { return false }
        return !disabledTools.contains(toolName)
    }

    /// Host label for compact UI display (e.g. `mcp.stripe.com`).
    public var host: String {
        URL(string: url)?.host ?? url
    }
}

/// On-disk registry of remote HTTP MCP servers routed through the OpenAccs gateway.
public enum MCPGatewayRegistry {
    public struct Document: Codable, Sendable, Equatable {
        public var version: Int = 1
        public var servers: [String: GatewayServer] = [:]

        public init(version: Int = 1, servers: [String: GatewayServer] = [:]) {
            self.version = version
            self.servers = servers
        }
    }

    public static func file(paths: Paths = Paths()) -> URL {
        paths.appSupport.appending(path: "mcp-gateway.json")
    }

    public static func load(paths: Paths = Paths()) -> [String: GatewayServer] {
        guard let data = try? Data(contentsOf: file(paths: paths)),
              let doc = try? JSON.decoder.decode(Document.self, from: data) else { return [:] }
        return doc.servers
    }

    public static func save(_ servers: [String: GatewayServer], paths: Paths = Paths()) throws {
        let doc = Document(version: 1, servers: servers)
        let data = try JSON.encoder.encode(doc)
        try AtomicFile.write(data, to: file(paths: paths), permissions: 0o600)
    }

    public static func encoded(_ servers: [String: GatewayServer]) throws -> Data {
        try JSON.encoder.encode(Document(version: 1, servers: servers))
    }

    public static func secretHeaderKey(server: String, header: String) -> String {
        let hash = Digest.sha256(Data("\(server)\u{0}\(header.lowercased())".utf8)).prefix(24)
        return "mcp-header:\(hash)"
    }

    public static func oauthClientSecretKey(server: String) -> String {
        let hash = Digest.sha256(Data(server.utf8)).prefix(24)
        return "mcp-oauth-client:\(hash)"
    }

    /// Reads the command line to place in Claude `headersHelper` and Codex `http_headers_helper`.
    public static func authHelperCommand(paths: Paths = Paths()) -> String {
        let link = paths.home.appending(path: ".local/bin/openaccs")
        if FileManager.default.isExecutableFile(atPath: link.path) {
            return "\(shellQuote(link.path)) mcp-auth"
        }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
           executable.path.hasSuffix("/Contents/MacOS/OpenAccs") {
            return "\(shellQuote(executable.path)) cli mcp-auth"
        }
        return "\(shellQuote(link.path)) mcp-auth"
    }

    private static func shellQuote(_ path: String) -> String {
        if path.wholeMatch(of: /[A-Za-z0-9_\/\.\-\+:@]+/) != nil { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Destination and redirect safety checks (adopted from T3 Code's mcpUpstreamDestination rules).
public enum MCPDestination {
    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    /// Where OpenAccs may send an upstream credential: HTTPS anywhere, plain HTTP only to loopback.
    /// URLs containing userinfo (`user:pass@host`) are refused.
    public static func parseCredentialDestination(_ text: String) -> URL? {
        guard let components = URLComponents(string: text),
              components.user == nil, components.password == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              let url = components.url else { return nil }
        if scheme == "https" { return url }
        if scheme == "http" && isLoopbackHost(host) { return url }
        return nil
    }

    /// Redirect URIs OpenAccs's local OAuth broker is allowed to redirect back to after upstream sign-in:
    /// loopback HTTP callbacks (Codex, Claude CLI, Antigravity, Cursor) and Claude Desktop's MCP callback scheme.
    public static func parseSafeLocalRedirect(_ text: String) -> URL? {
        guard let components = URLComponents(string: text),
              components.user == nil, components.password == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              let url = components.url else { return nil }
        if scheme == "http" && isLoopbackHost(host) { return url }
        if scheme == "claude" && host == "claude.ai" && components.path.hasPrefix("/mcp-auth-callback") {
            return url
        }
        return nil
    }

    /// RFC 8414 / 9728 identifier equality (trailing slash ignored).
    public static func sameIdentifier(_ left: String, _ right: String) -> Bool {
        left.trimmingTrailingSlash() == right.trimmingTrailingSlash()
    }
}

public extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public extension String {
    func trimmingTrailingSlash() -> String {
        hasSuffix("/") ? String(dropLast()) : self
    }

    /// Constant-time comparison for local gateway secrets.
    func constantTimeEquals(_ other: String) -> Bool {
        let a = Array(utf8), b = Array(other.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
