import CryptoKit
import Foundation
import OpenAccsCore

/// Auth status of one remote MCP server managed by the OpenAccs gateway.
public enum GatewayAuthStatus: Sendable, Equatable {
    /// Uses static headers, env vars, Keychain headers, or a header helper command.
    case headerAuth
    /// Public remote MCP server requiring no authentication.
    case publicServer
    /// Holds a valid OAuth 2.1 grant (or refreshable grant) in Keychain.
    case connected(expiresAt: Date?)
    /// Needs interactive OAuth sign-in.
    case needsSignIn
}

/// Safe user-facing error from the OAuth broker (never carries tokens, codes, or secrets).
public struct MCPGatewayAuthError: Error, LocalizedError, Equatable, Sendable {
    public var server: String
    public var detail: String
    public var rejected: Bool
    public var untrusted: Bool

    public init(server: String, detail: String, rejected: Bool = false, untrusted: Bool = false) {
        self.server = server
        self.detail = detail
        self.rejected = rejected
        self.untrusted = untrusted
    }

    public var errorDescription: String? { detail }
}

/// Persisted OAuth 2.1 grant held in macOS Keychain for one upstream MCP server.
public struct StoredMCPGrant: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var tokenEndpoint: String
    public var clientId: String
    public var issuedClientSecret: String?
    public var configuredClient: Bool = false
    public var issuer: String
    public var basicAuthOnly: Bool = false
    public var resource: String
    public var url: String
    public var scope: String?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil,
                tokenEndpoint: String, clientId: String, issuedClientSecret: String? = nil,
                configuredClient: Bool = false, issuer: String, basicAuthOnly: Bool = false,
                resource: String, url: String, scope: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.tokenEndpoint = tokenEndpoint
        self.clientId = clientId
        self.issuedClientSecret = issuedClientSecret
        self.configuredClient = configuredClient
        self.issuer = issuer
        self.basicAuthOnly = basicAuthOnly
        self.resource = resource
        self.url = url
        self.scope = scope
    }
}

/// Client OAuth session waiting for OpenAccs to finish upstream sign-in on its behalf.
public struct BrokeredClientSession: Sendable {
    public var serverName: String
    public var clientId: String
    public var redirectURI: URL
    public var clientState: String?
    public var codeChallenge: String
    public var codeChallengeMethod: String
    public var resource: String?
}

/// Owns upstream OAuth 2.1 tokens, PKCE sign-in flows, serialized refresh locks, and cached header-helper execution
/// for all remote MCP servers routed through the OpenAccs local gateway.
public actor MCPGatewayAuth {
    public struct Discovery: Sendable, Equatable {
        public var issuer: String
        public var authorizationEndpoint: String
        public var tokenEndpoint: String
        public var registrationEndpoint: String?
        public var scopes: [String]
        public var basicAuthOnly: Bool
        public var resource: String
    }

    private struct PendingSignIn {
        var startedAt: Date
        var signOutEpoch: Int
        var server: GatewayServer
        var discovery: Discovery
        var verifier: String
        var callbackURL: String
        var clientId: String
        var issuedClientSecret: String?
        var configuredClient: Bool
        var brokered: BrokeredClientSession?
    }

    private struct CachedDiscovery {
        var at: Date
        var value: Discovery
    }

    private struct CachedHelperHeaders {
        var at: Date
        var headers: [String: String]
    }

    private static let refreshMargin: TimeInterval = 5 * 60
    private static let discoveryTTL: TimeInterval = 10 * 60
    private static let pendingTTL: TimeInterval = 10 * 60
    private static let helperCacheTTL: TimeInterval = 60
    private static let maxMetadataBytes = 256 * 1024
    private static let oauthErrorCodes: Set<String> = [
        "invalid_request", "invalid_client", "invalid_grant", "unauthorized_client",
        "unsupported_grant_type", "invalid_scope", "access_denied", "server_error",
        "temporarily_unavailable",
    ]
    private static let terminalErrors: Set<String> = ["invalid_grant"]

    private let secrets: SecretStore
    private let http: HTTPClient
    private let paths: Paths
    private let now: @Sendable () -> Date
    private var onAuthChange: (@Sendable (String) -> Void)?

    private var discoveryCache: [String: CachedDiscovery] = [:]
    private var pendingByState: [String: PendingSignIn] = [:]
    private var signOutEpochs: [String: Int] = [:]
    private var refreshInFlight: [String: Task<String?, Never>] = [:]
    private var unsavedGrants: [String: StoredMCPGrant] = [:]
    private var helperCache: [String: CachedHelperHeaders] = [:]
    private var envCache: [String: String] = [:]
    private var observedAuthMode: [String: GatewayServer.AuthMode] = [:]
    private var waiters: [String: [CheckedContinuation<Result<Void, MCPGatewayAuthError>, Never>]] = [:]

    public init(secrets: SecretStore, http: HTTPClient = URLSessionHTTPClient(), paths: Paths = Paths(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.secrets = secrets
        self.http = http
        self.paths = paths
        self.now = now
    }

    public func setOnAuthChange(_ handler: (@Sendable (String) -> Void)?) {
        onAuthChange = handler
    }

    // MARK: Status & Token Access

    public func status(for server: GatewayServer) -> GatewayAuthStatus {
        if server.usesExplicitAuth { return .headerAuth }
        if server.authMode == .publicAccess || observedAuthMode[server.url] == .publicAccess { return .publicServer }
        guard let grant = readGrant(for: server) else { return .needsSignIn }
        if let expires = grant.expiresAt, expires <= now(), grant.refreshToken == nil {
            return .needsSignIn
        }
        return .connected(expiresAt: grant.expiresAt)
    }

    public func effectiveAuthMode(for server: GatewayServer) -> GatewayServer.AuthMode {
        if server.authMode != .auto { return server.authMode }
        return observedAuthMode[server.url] ?? .auto
    }

    public func recordObservedAuthMode(_ mode: GatewayServer.AuthMode, for server: GatewayServer) {
        let previous = observedAuthMode[server.url]
        observedAuthMode[server.url] = mode
        if previous != mode { onAuthChange?(server.name) }
    }

    public func holdsUsableGrant(for server: GatewayServer) -> Bool {
        switch status(for: server) {
        case .connected, .publicServer, .headerAuth: true
        case .needsSignIn: false
        }
    }

    /// Returns a fresh upstream access token, refreshing under a per-server lock if expired or refused.
    public func accessToken(for server: GatewayServer, refused: String? = nil) async -> String? {
        guard !server.usesExplicitAuth else { return nil }
        let key = grantKey(for: server)

        // If a refresh is already running for this server, await its result instead of racing on a rotating token.
        if let existing = refreshInFlight[key] {
            let token = await existing.value
            if let token, token != refused { return token }
        }

        guard let grant = readGrant(for: server) else { return nil }
        let isFresh = grant.accessToken != refused
            && (grant.expiresAt.map { $0.timeIntervalSince(now()) > Self.refreshMargin } ?? true)
        if isFresh { return grant.accessToken }

        guard grant.refreshToken != nil else {
            if refused != nil || (grant.expiresAt.map { $0 <= now() } ?? false) {
                deleteGrant(for: server)
            }
            return nil
        }

        let task = Task<String?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.performRefresh(server: server, grant: grant)
        }
        refreshInFlight[key] = task
        let result = await task.value
        refreshInFlight[key] = nil
        return result
    }

    /// Signs out one server, dropping its Keychain grant and invalidating any in-flight sign-in started earlier.
    public func signOut(server: GatewayServer) {
        let key = grantKey(for: server)
        signOutEpochs[key, default: 0] += 1
        pendingByState = pendingByState.filter { grantKey(for: $0.value.server) != key }
        helperCache.removeValue(forKey: server.name)
        deleteGrant(for: server)
        onAuthChange?(server.name)
    }

    // MARK: Upstream OAuth 2.1 Sign-In

    /// Starts upstream OAuth 2.1 + PKCE and returns the provider's authorization URL plus the state token.
    public func startAuthorization(
        for server: GatewayServer,
        callbackBaseURL: String,
        brokered: BrokeredClientSession? = nil
    ) async throws -> (authorizationURL: URL, state: String) {
        pruneExpiredPending()
        let key = grantKey(for: server)
        let epochAtStart = signOutEpochs[key, default: 0]

        guard MCPDestination.parseCredentialDestination(server.url) != nil else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) has an invalid upstream URL.", untrusted: true)
        }

        let discovery = try await discover(server: server)
        guard tokenEndpointTrusted(server: server, issuer: discovery.issuer, endpoint: discovery.tokenEndpoint) else {
            throw MCPGatewayAuthError(
                server: server.name,
                detail: "\(server.name) points to an untrusted OAuth token endpoint.",
                untrusted: true
            )
        }

        let callbackURL = "\(callbackBaseURL.trimmingTrailingSlash())/oauth/upstream/callback"
        let clientId: String
        let issuedClientSecret: String?
        let configuredClient: Bool

        if let configured = server.oauth {
            guard configuredIssuerAllowed(server: server, issuer: discovery.issuer) else {
                throw MCPGatewayAuthError(
                    server: server.name,
                    detail: "\(server.name) uses a different OAuth issuer than configured.",
                    untrusted: true
                )
            }
            clientId = configured.clientId
            issuedClientSecret = nil
            configuredClient = true
        } else if let regEndpoint = discovery.registrationEndpoint {
            let reg = try await registerClient(server: server, endpoint: regEndpoint, redirectURI: callbackURL)
            clientId = reg.clientId
            issuedClientSecret = reg.clientSecret
            configuredClient = false
        } else {
            throw MCPGatewayAuthError(
                server: server.name,
                detail: "\(server.name) requires a pre-registered OAuth client ID (no dynamic registration endpoint)."
            )
        }

        let state = MCPGatewayState.randomToken(bytes: 32)
        let verifier = MCPGatewayState.randomToken(bytes: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()

        let scopes = (server.oauth?.scopes.isEmpty == false ? server.oauth!.scopes : discovery.scopes)
        guard var components = URLComponents(string: discovery.authorizationEndpoint) else {
            throw MCPGatewayAuthError(server: server.name, detail: "Invalid authorization endpoint for \(server.name).")
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "response_type", value: "code"))
        items.append(URLQueryItem(name: "client_id", value: clientId))
        items.append(URLQueryItem(name: "redirect_uri", value: callbackURL))
        items.append(URLQueryItem(name: "state", value: state))
        items.append(URLQueryItem(name: "code_challenge", value: challenge))
        items.append(URLQueryItem(name: "code_challenge_method", value: "S256"))
        items.append(URLQueryItem(name: "resource", value: discovery.resource))
        if !scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " ")))
        }
        components.queryItems = items
        guard let authURL = components.url else {
            throw MCPGatewayAuthError(server: server.name, detail: "Could not construct sign-in URL for \(server.name).")
        }

        pendingByState[state] = PendingSignIn(
            startedAt: now(),
            signOutEpoch: epochAtStart,
            server: server,
            discovery: discovery,
            verifier: verifier,
            callbackURL: callbackURL,
            clientId: clientId,
            issuedClientSecret: issuedClientSecret,
            configuredClient: configuredClient,
            brokered: brokered
        )
        return (authURL, state)
    }

    /// Completes an upstream OAuth callback received at `/oauth/upstream/callback`.
    /// Returns the server name and any brokered client session waiting on this sign-in.
    public func completeUpstreamCallback(
        state: String,
        code: String?,
        error: String?
    ) async throws -> (serverName: String, brokered: BrokeredClientSession?) {
        pruneExpiredPending()
        guard let pending = pendingByState.removeValue(forKey: state) else {
            throw MCPGatewayAuthError(server: "MCP", detail: "This sign-in request expired or was already used. Try again.")
        }

        if let error, !error.isEmpty {
            let safe = Self.oauthErrorCodes.contains(error) ? error : "access_denied"
            let err = MCPGatewayAuthError(server: pending.server.name, detail: "\(pending.server.name) sign-in was cancelled (\(safe)).")
            notifyWaiters(state: state, result: .failure(err))
            throw err
        }

        guard let code, !code.isEmpty else {
            let err = MCPGatewayAuthError(server: pending.server.name, detail: "\(pending.server.name) did not return an authorization code.")
            notifyWaiters(state: state, result: .failure(err))
            throw err
        }

        let key = grantKey(for: pending.server)
        guard signOutEpochs[key, default: 0] == pending.signOutEpoch else {
            let err = MCPGatewayAuthError(server: pending.server.name, detail: "\(pending.server.name) was signed out while sign-in was in progress.")
            notifyWaiters(state: state, result: .failure(err))
            throw err
        }

        do {
            let secret = pending.issuedClientSecret ?? (pending.configuredClient ? readConfiguredClientSecret(for: pending.server) : nil)
            let tokenResponse = try await exchangeToken(
                server: pending.server,
                endpoint: pending.discovery.tokenEndpoint,
                form: [
                    "grant_type": "authorization_code",
                    "code": code,
                    "redirect_uri": pending.callbackURL,
                    "code_verifier": pending.verifier,
                    "resource": pending.discovery.resource,
                ],
                clientId: pending.clientId,
                clientSecret: secret,
                basicAuthOnly: pending.discovery.basicAuthOnly
            )

            // Re-check sign-out epoch after network call before saving grant.
            guard signOutEpochs[key, default: 0] == pending.signOutEpoch else {
                throw MCPGatewayAuthError(server: pending.server.name, detail: "\(pending.server.name) was signed out before sign-in finished.")
            }

            let grant = StoredMCPGrant(
                accessToken: tokenResponse.accessToken,
                refreshToken: tokenResponse.refreshToken,
                expiresAt: tokenResponse.expiresAt,
                tokenEndpoint: pending.discovery.tokenEndpoint,
                clientId: pending.clientId,
                issuedClientSecret: pending.issuedClientSecret,
                configuredClient: pending.configuredClient,
                issuer: pending.discovery.issuer,
                basicAuthOnly: pending.discovery.basicAuthOnly,
                resource: pending.discovery.resource,
                url: pending.server.url,
                scope: tokenResponse.scope
            )
            try saveGrant(grant, for: pending.server)
            notifyWaiters(state: state, result: .success(()))
            onAuthChange?(pending.server.name)
            return (pending.server.name, pending.brokered)
        } catch let authError as MCPGatewayAuthError {
            notifyWaiters(state: state, result: .failure(authError))
            throw authError
        } catch {
            let wrapped = MCPGatewayAuthError(server: pending.server.name, detail: error.localizedDescription)
            notifyWaiters(state: state, result: .failure(wrapped))
            throw wrapped
        }
    }

    /// Waits for a direct sign-in started with `startAuthorization` to complete or fail.
    public func waitForSignIn(state: String) async throws {
        let result: Result<Void, MCPGatewayAuthError> = await withCheckedContinuation { continuation in
            if pendingByState[state] == nil {
                continuation.resume(returning: .failure(MCPGatewayAuthError(server: "MCP", detail: "Sign-in is no longer active.")))
                return
            }
            waiters[state, default: []].append(continuation)
        }
        try result.get()
    }

    public func cancelSignIn(state: String) {
        pendingByState.removeValue(forKey: state)
        let err = MCPGatewayAuthError(server: "MCP", detail: "Sign-in cancelled.")
        notifyWaiters(state: state, result: .failure(err))
    }

    private func notifyWaiters(state: String, result: Result<Void, MCPGatewayAuthError>) {
        guard let list = waiters.removeValue(forKey: state) else { return }
        for cont in list { cont.resume(returning: result) }
    }

    // MARK: Explicit Header & Helper Resolution

    /// Resolves static headers, Keychain secret headers, env headers, bearer env var, and `headersHelper` for a server.
    public func explicitHeaders(for server: GatewayServer, forceRefresh: Bool = false) async throws -> [String: String] {
        var headers = server.staticHeaders

        for headerName in server.secretHeaderNames {
            let key = MCPGatewayRegistry.secretHeaderKey(server: server.name, header: headerName)
            if let data = try? secrets.read(key),
               let value = String(data: data, encoding: .utf8), !value.isEmpty {
                headers[headerName] = value
            }
        }

        for (headerName, envVar) in server.envHeaders {
            if let value = lookupEnv(envVar), !value.isEmpty {
                headers[headerName] = value
            }
        }

        if let bearerVar = server.bearerTokenEnvVar {
            if let value = lookupEnv(bearerVar), !value.isEmpty {
                headers["Authorization"] = "Bearer \(value)"
            }
        }

        if let helper = server.headersHelper {
            if !forceRefresh, let cached = helperCache[server.name],
               now().timeIntervalSince(cached.at) < Self.helperCacheTTL {
                headers.merge(cached.headers) { _, newer in newer }
            } else {
                let cwd = server.helperCwd.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? paths.home
                let supplied = try await runHeaderHelper(command: helper, cwd: cwd, serverName: server.name)
                helperCache[server.name] = CachedHelperHeaders(at: now(), headers: supplied)
                headers.merge(supplied) { _, newer in newer }
            }
        }

        return headers
    }

    public func invalidateHelperCache(for serverName: String) {
        helperCache.removeValue(forKey: serverName)
    }

    // MARK: Discovery (RFC 9728 + RFC 8414)

    public func discover(server: GatewayServer) async throws -> Discovery {
        if let cached = discoveryCache[server.url], now().timeIntervalSince(cached.at) < Self.discoveryTTL {
            return cached.value
        }

        guard let targetURL = MCPDestination.parseCredentialDestination(server.url) else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) has an invalid URL.", untrusted: true)
        }

        // Step 1: Probe server for WWW-Authenticate resource_metadata hint (POST ping or GET).
        var hintedResourceMetadata: URL?
        var hintedScopes: [String] = []
        if let probe = await probeForChallenge(url: targetURL) {
            hintedResourceMetadata = probe.resourceMetadata
            hintedScopes = probe.scopes
        }

        // Step 2: Fetch Protected Resource Metadata (RFC 9728).
        var prmCandidates: [URL] = []
        if let hinted = hintedResourceMetadata { prmCandidates.append(hinted) }
        prmCandidates += protectedResourceMetadataURLs(for: targetURL)

        var prm: [String: Any]?
        for candidate in prmCandidates {
            if let json = await fetchJSON(candidate) {
                prm = json
                break
            }
        }

        let origin = originString(of: targetURL)
        let resource = (prm?["resource"] as? String).flatMap {
            MCPDestination.parseCredentialDestination($0)?.absoluteString
        } ?? targetURL.absoluteString

        let issuerURLString: String
        if let servers = prm?["authorization_servers"] as? [String], let first = servers.first,
           let parsed = MCPDestination.parseCredentialDestination(first) {
            issuerURLString = parsed.absoluteString
        } else {
            issuerURLString = origin
        }

        guard let issuerURL = URL(string: issuerURLString) else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) has an invalid OAuth issuer.")
        }

        // Step 3: Fetch Authorization Server Metadata (RFC 8414 + OIDC fallback).
        var authMeta: [String: Any]?
        for candidate in authServerMetadataURLs(for: issuerURL) {
            if let json = await fetchJSON(candidate) {
                authMeta = json
                break
            }
        }

        guard let authMeta else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) does not expose OAuth discovery metadata.")
        }

        // RFC 8414 §3.3: returned issuer must match the issuer we queried.
        guard let namedIssuer = authMeta["issuer"] as? String,
              MCPDestination.sameIdentifier(namedIssuer, issuerURLString) else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) returned mismatched OAuth issuer metadata.", untrusted: true)
        }

        guard let authEndpointStr = authMeta["authorization_endpoint"] as? String,
              let authEndpoint = MCPDestination.parseCredentialDestination(authEndpointStr)?.absoluteString,
              let tokenEndpointStr = authMeta["token_endpoint"] as? String,
              let tokenEndpoint = MCPDestination.parseCredentialDestination(tokenEndpointStr)?.absoluteString else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) returned invalid OAuth endpoints.", untrusted: true)
        }

        let regEndpoint = (authMeta["registration_endpoint"] as? String)
            .flatMap { MCPDestination.parseCredentialDestination($0)?.absoluteString }

        let prmScopes = (prm?["scopes_supported"] as? [String]) ?? []
        let scopes = !hintedScopes.isEmpty ? hintedScopes : prmScopes

        let methods = authMeta["token_endpoint_auth_methods_supported"] as? [String]
        let basicAuthOnly = methods == nil
            || (methods!.contains("client_secret_basic") && !methods!.contains("client_secret_post"))

        let discovery = Discovery(
            issuer: namedIssuer,
            authorizationEndpoint: authEndpoint,
            tokenEndpoint: tokenEndpoint,
            registrationEndpoint: regEndpoint,
            scopes: scopes,
            basicAuthOnly: basicAuthOnly,
            resource: resource
        )
        discoveryCache[server.url] = CachedDiscovery(at: now(), value: discovery)
        return discovery
    }

    private func probeForChallenge(url: URL) async -> (resourceMetadata: URL?, scopes: [String])? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8)
        guard let (_, response) = try? await http.send(req),
              let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate") else {
            return nil
        }
        return parseWWWAuthenticate(challenge)
    }

    public static func parseWWWAuthenticate(_ header: String) -> (resourceMetadata: URL?, scopes: [String]) {
        func extract(_ param: String) -> String? {
            let pattern = #"(?i)\b"# + param + #"="([^"]+)""#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
                  let range = Range(match.range(at: 1), in: header) else { return nil }
            return String(header[range])
        }
        let metadata = extract("resource_metadata").flatMap(MCPDestination.parseCredentialDestination)
        let scopes = extract("scope")?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
        return (metadata, scopes)
    }

    private func parseWWWAuthenticate(_ header: String) -> (resourceMetadata: URL?, scopes: [String]) {
        Self.parseWWWAuthenticate(header)
    }

    private func protectedResourceMetadataURLs(for url: URL) -> [URL] {
        let origin = originString(of: url)
        let path = url.path
        var urls: [URL] = []
        if !path.isEmpty && path != "/" {
            let normalized = path.hasPrefix("/") ? path : "/" + path
            if let u = URL(string: "\(origin)/.well-known/oauth-protected-resource\(normalized)") { urls.append(u) }
        }
        if let u = URL(string: "\(origin)/.well-known/oauth-protected-resource") { urls.append(u) }
        return urls
    }

    private func authServerMetadataURLs(for issuer: URL) -> [URL] {
        let origin = originString(of: issuer)
        let path = issuer.path.trimmingTrailingSlash()
        var urls: [URL] = []
        if !path.isEmpty && path != "/" {
            let normalized = path.hasPrefix("/") ? path : "/" + path
            if let u = URL(string: "\(origin)/.well-known/oauth-authorization-server\(normalized)") { urls.append(u) }
            if let u = URL(string: "\(origin)/.well-known/openid-configuration\(normalized)") { urls.append(u) }
            if let u = URL(string: "\(origin)\(normalized)/.well-known/openid-configuration") { urls.append(u) }
        } else {
            if let u = URL(string: "\(origin)/.well-known/oauth-authorization-server") { urls.append(u) }
            if let u = URL(string: "\(origin)/.well-known/openid-configuration") { urls.append(u) }
        }
        return urls
    }

    private func fetchJSON(_ url: URL) async -> [String: Any]? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await http.send(req),
              response.statusCode == 200,
              data.count <= Self.maxMetadataBytes,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    // MARK: Registration & Token Exchange

    private func registerClient(server: GatewayServer, endpoint: String, redirectURI: String) async throws -> (clientId: String, clientSecret: String?) {
        guard let url = MCPDestination.parseCredentialDestination(endpoint) else {
            throw MCPGatewayAuthError(server: server.name, detail: "Invalid OAuth registration endpoint for \(server.name).", untrusted: true)
        }
        let payload: [String: Any] = [
            "client_name": "OpenAccs",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await http.send(req)
        } catch {
            throw MCPGatewayAuthError(server: server.name, detail: "Could not reach \(server.name)'s sign-in server.")
        }
        guard (200...299).contains(response.statusCode),
              data.count <= Self.maxMetadataBytes,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientId = obj["client_id"] as? String, !clientId.isEmpty else {
            throw MCPGatewayAuthError(server: server.name, detail: "\(server.name) refused dynamic client registration.")
        }
        let secret = (obj["client_secret"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (clientId, secret)
    }

    private struct TokenResult {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var scope: String?
    }

    private func exchangeToken(
        server: GatewayServer,
        endpoint: String,
        form: [String: String],
        clientId: String,
        clientSecret: String?,
        basicAuthOnly: Bool
    ) async throws -> TokenResult {
        guard let url = MCPDestination.parseCredentialDestination(endpoint) else {
            throw MCPGatewayAuthError(server: server.name, detail: "Invalid OAuth token endpoint for \(server.name).", untrusted: true)
        }

        var fields = form
        fields["client_id"] = clientId
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        if let clientSecret, !clientSecret.isEmpty {
            if basicAuthOnly {
                let encodedId = Self.formEncode(clientId)
                let encodedSecret = Self.formEncode(clientSecret)
                let cred = Data("\(encodedId):\(encodedSecret)".utf8).base64EncodedString()
                req.setValue("Basic \(cred)", forHTTPHeaderField: "Authorization")
            } else {
                fields["client_secret"] = clientSecret
            }
        }

        req.httpBody = Data(Self.formBody(fields).utf8)
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await http.send(req)
        } catch {
            throw MCPGatewayAuthError(server: server.name, detail: "Could not reach \(server.name)'s token server.")
        }

        let obj = (data.count <= Self.maxMetadataBytes)
            ? (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
            : nil

        if response.statusCode == 200,
           let accessToken = obj?["access_token"] as? String, !accessToken.isEmpty {
            let refreshToken = (obj?["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let expiresIn: Double? = if let n = obj?["expires_in"] as? NSNumber { n.doubleValue } else { nil }
            let expiresAt = expiresIn.flatMap { $0 > 0 ? now().addingTimeInterval($0) : nil }
            let scope = obj?["scope"] as? String
            return TokenResult(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt, scope: scope)
        }

        let rawCode = obj?["error"] as? String
        let safeCode = rawCode.flatMap { Self.oauthErrorCodes.contains($0) ? $0 : nil }
        let rejected = (response.statusCode == 400 || response.statusCode == 401)
            && safeCode.map { Self.terminalErrors.contains($0) } == true
        let detail = safeCode == "invalid_client"
            ? "\(server.name) rejected the OAuth client credentials."
            : "\(server.name) did not accept the sign-in\(safeCode.map { " (\($0))" } ?? ""). Sign in again."
        throw MCPGatewayAuthError(server: server.name, detail: detail, rejected: rejected)
    }

    private func performRefresh(server: GatewayServer, grant: StoredMCPGrant) async -> String? {
        guard let refreshToken = grant.refreshToken else { return nil }
        guard tokenEndpointTrusted(server: server, issuer: grant.issuer, endpoint: grant.tokenEndpoint) else {
            return nil
        }
        let secret = grant.issuedClientSecret ?? (grant.configuredClient ? readConfiguredClientSecret(for: server) : nil)
        do {
            let refreshed = try await exchangeToken(
                server: server,
                endpoint: grant.tokenEndpoint,
                form: [
                    "grant_type": "refresh_token",
                    "refresh_token": refreshToken,
                    "resource": grant.resource,
                ],
                clientId: grant.clientId,
                clientSecret: secret,
                basicAuthOnly: grant.basicAuthOnly
            )
            var next = grant
            next.accessToken = refreshed.accessToken
            if let rotated = refreshed.refreshToken { next.refreshToken = rotated }
            next.expiresAt = refreshed.expiresAt
            if let scope = refreshed.scope { next.scope = scope }

            let key = grantKey(for: server)
            do {
                try saveGrant(next, for: server)
                unsavedGrants.removeValue(forKey: key)
            } catch {
                // Keep rotated grant authoritative in memory even if Keychain write transiently fails.
                unsavedGrants[key] = next
            }
            return next.accessToken
        } catch let error as MCPGatewayAuthError where error.rejected {
            deleteGrant(for: server)
            onAuthChange?(server.name)
            return nil
        } catch {
            return nil
        }
    }

    // MARK: Trust & Grant Storage

    private func configuredIssuerAllowed(server: GatewayServer, issuer: String) -> Bool {
        if let pinned = server.oauth?.issuer {
            return MCPDestination.sameIdentifier(pinned, issuer)
        }
        guard server.oauth?.hasClientSecret == true,
              let issuerURL = URL(string: issuer),
              let serverURL = URL(string: server.url) else { return true }
        return originString(of: issuerURL) == originString(of: serverURL)
    }

    private func tokenEndpointTrusted(server: GatewayServer, issuer: String, endpoint: String) -> Bool {
        if let pinned = server.oauth?.tokenEndpoint {
            return URL(string: pinned)?.absoluteString == endpoint
        }
        guard server.oauth?.hasClientSecret == true,
              let endpointURL = URL(string: endpoint),
              let issuerURL = URL(string: issuer) else { return true }
        return originString(of: endpointURL) == originString(of: issuerURL)
    }

    private func grantMatches(server: GatewayServer, grant: StoredMCPGrant) -> Bool {
        guard grant.url == server.url,
              tokenEndpointTrusted(server: server, issuer: grant.issuer, endpoint: grant.tokenEndpoint) else {
            return false
        }
        if !grant.configuredClient { return server.oauth == nil }
        return server.oauth?.clientId == grant.clientId && configuredIssuerAllowed(server: server, issuer: grant.issuer)
    }

    public func grantKey(for server: GatewayServer) -> String {
        let hash = Digest.sha256(Data("\(server.name)\u{0}\(server.url)".utf8)).prefix(32)
        return "mcp-oauth:\(hash)"
    }

    public func readGrant(for server: GatewayServer) -> StoredMCPGrant? {
        let key = grantKey(for: server)
        if let held = unsavedGrants[key], grantMatches(server: server, grant: held) { return held }
        guard let data = try? secrets.read(key),
              let grant = try? JSON.decoder.decode(StoredMCPGrant.self, from: data),
              grantMatches(server: server, grant: grant) else { return nil }
        return grant
    }

    public func saveGrant(_ grant: StoredMCPGrant, for server: GatewayServer) throws {
        let key = grantKey(for: server)
        let data = try JSON.encoder.encode(grant)
        try secrets.write(data, for: key)
        unsavedGrants.removeValue(forKey: key)
    }

    private func deleteGrant(for server: GatewayServer) {
        let key = grantKey(for: server)
        unsavedGrants.removeValue(forKey: key)
        try? secrets.delete(key)
    }

    private func readConfiguredClientSecret(for server: GatewayServer) -> String? {
        guard server.oauth?.hasClientSecret == true,
              let data = try? secrets.read(MCPGatewayRegistry.oauthClientSecretKey(server: server.name)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Process / Env Helpers

    private func runHeaderHelper(command: String, cwd: URL, serverName: String) async throws -> [String: String] {
        var env = ProcessRunner.cleanEnvironment()
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", paths.home.appending(path: ".local/bin").path, "/usr/bin", "/bin"]
        let current = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (current + extraPaths.filter { !current.contains($0) }).joined(separator: ":")

        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(
                URL(filePath: "/bin/sh"),
                ["-c", command],
                environment: env,
                currentDirectory: cwd,
                timeout: .seconds(20)
            )
        } catch {
            throw MCPGatewayAuthError(server: serverName, detail: "Could not run header helper for \(serverName).")
        }
        guard result.status == 0,
              let obj = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: String] else {
            throw MCPGatewayAuthError(server: serverName, detail: "Header helper for \(serverName) returned invalid headers.")
        }
        return obj
    }

    private func lookupEnv(_ key: String) -> String? {
        guard key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return nil }
        if let direct = ProcessInfo.processInfo.environment[key], !direct.isEmpty { return direct }
        if let cached = envCache[key], !cached.isEmpty { return cached }

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        for (exe, args) in [("/bin/launchctl", ["getenv", key]), (shell, ["-lic", #"printenv "$1""#, "openaccs", key])] {
            let proc = Process(), pipe = Pipe()
            proc.executableURL = URL(filePath: exe)
            proc.arguments = args
            proc.standardInput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.standardOutput = pipe
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let val = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
                    if !val.isEmpty {
                        envCache[key] = val
                        return val
                    }
                }
            }
        }
        return nil
    }

    // MARK: Utilities

    private func pruneExpiredPending() {
        let cutoff = now().addingTimeInterval(-Self.pendingTTL)
        for (state, entry) in pendingByState where entry.startedAt < cutoff {
            pendingByState.removeValue(forKey: state)
            notifyWaiters(state: state, result: .failure(MCPGatewayAuthError(server: entry.server.name, detail: "Sign-in timed out.")))
        }
    }

    private func originString(of url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased()
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func formBody(_ params: [String: String]) -> String {
        params.sorted(by: { $0.key < $1.key })
            .map { "\(formEncode($0.key))=\(formEncode($0.value))" }
            .joined(separator: "&")
    }
}
