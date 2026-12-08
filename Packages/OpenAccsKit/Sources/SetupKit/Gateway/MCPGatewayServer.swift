import CryptoKit
import Foundation
import Network
import OpenAccsCore

/// Loopback-only HTTP/1.1 MCP gateway and brokered OAuth 2.1 server running inside OpenAccs.
/// Every Claude, Codex, and Antigravity session talks to `http://127.0.0.1:<port>/mcp/<name>`.
public final class MCPGatewayServer: @unchecked Sendable {
    public typealias RegistryProvider = @Sendable () -> [String: GatewayServer]

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 8 * 1024 * 1024
    private static let localCodeTTL: TimeInterval = 180

    private let auth: MCPGatewayAuth
    private let registryProvider: RegistryProvider
    private let paths: Paths
    private let queue = DispatchQueue(label: "is.wai.openaccs.mcp-gateway", qos: .userInitiated)
    private let localCodes = LocalOAuthStore()
    private let upstreamClient = StreamingHTTPClient()

    private let stateLock = NSLock()
    private var _state: MCPGatewayState
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    public var state: MCPGatewayState { stateLock.withLock { _state } }
    public var port: UInt16 { state.port }
    public var baseURL: String { state.baseURL }

    public init(
        state: MCPGatewayState,
        auth: MCPGatewayAuth,
        paths: Paths = Paths(),
        registry: RegistryProvider? = nil
    ) {
        self._state = state
        self.auth = auth
        self.paths = paths
        self.registryProvider = registry ?? { MCPGatewayRegistry.load(paths: paths) }
    }

    /// Starts listening on `127.0.0.1:<requestedPort>` (or an ephemeral port if `0`, or falls back to ephemeral
    /// if the saved port is occupied). Returns the actual bound port.
    @discardableResult
    public func start(persistPort: Bool = true) async throws -> UInt16 {
        let requested = state.port
        do {
            let bound = try await startListener(on: requested)
            updateBoundPort(bound, persist: persistPort && bound != requested)
            return bound
        } catch {
            guard requested != 0 else { throw error }
            let bound = try await startListener(on: 0)
            updateBoundPort(bound, persist: persistPort)
            return bound
        }
    }

    public func stop() {
        let (oldListener, conns): (NWListener?, [NWConnection]) = stateLock.withLock {
            let l = listener
            listener = nil
            let c = Array(activeConnections.values)
            activeConnections.removeAll()
            return (l, c)
        }
        oldListener?.cancel()
        for conn in conns { conn.cancel() }
    }

    deinit { stop() }

    /// Starts an upstream OAuth sign-in initiated directly from OpenAccs UI or CLI.
    public func startDirectSignIn(server name: String) async throws -> (authorizationURL: URL, state: String) {
        guard let server = registryProvider()[name], !server.disabled else {
            throw MCPGatewayAuthError(server: name, detail: "MCP server \"\(name)\" is not configured.")
        }
        return try await auth.startAuthorization(for: server, callbackBaseURL: baseURL, brokered: nil)
    }

    private func updateBoundPort(_ bound: UInt16, persist: Bool) {
        let updated: MCPGatewayState = stateLock.withLock {
            _state.port = bound
            return _state
        }
        if persist { try? MCPGatewayState.save(updated, paths: paths) }
    }

    private func startListener(on rawPort: UInt16) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = rawPort == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: rawPort) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OnceFlag()
            listener.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .ready:
                    guard resumed.take() else { return }
                    let actual = listener.port?.rawValue ?? rawPort
                    self?.stateLock.withLock { self?.listener = listener }
                    continuation.resume(returning: actual)
                case .failed(let error):
                    guard resumed.take() else { return }
                    listener.cancel()
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard resumed.take() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        stateLock.withLock { activeConnections[id] = connection }
        let disconnectSignal = DisconnectSignal()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                disconnectSignal.trigger()
                _ = self?.stateLock.withLock { self?.activeConnections.removeValue(forKey: id) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        Task { [weak self] in
            defer {
                connection.cancel()
                _ = self?.stateLock.withLock { self?.activeConnections.removeValue(forKey: id) }
            }
            guard let self else { return }
            await self.serveConnection(connection, disconnect: disconnectSignal)
        }
    }

    // MARK: HTTP/1.1 Connection Handling

    private func serveConnection(_ connection: NWConnection, disconnect: DisconnectSignal) async {
        do {
            guard let request = try await readHTTPRequest(from: connection) else { return }
            await route(request, on: connection, disconnect: disconnect)
        } catch HTTPError.payloadTooLarge {
            await sendSimple(connection, status: 413, contentType: "application/json", body: Data(#"{"error":"payload_too_large"}"#.utf8))
        } catch HTTPError.badRequest {
            await sendSimple(connection, status: 400, contentType: "application/json", body: Data(#"{"error":"bad_request"}"#.utf8))
        } catch {
            // Connection dropped or unreadable before headers completed.
        }
    }

    private func route(_ req: HTTPRequest, on connection: NWConnection, disconnect: DisconnectSignal) async {
        // Strict Host header check (stops DNS rebinding attacks).
        guard isAllowedHost(req.header("host")) else {
            await sendJSON(connection, status: 403, object: ["error": "forbidden_host"])
            return
        }

        let path = req.path
        let currentBase = baseURL

        // 1. Health check (requires token + no Origin)
        if path == "/health" && req.method == "GET" {
            guard req.header("origin") == nil, hasValidGatewayToken(req) else {
                await sendJSON(connection, status: 403, object: ["error": "forbidden"])
                return
            }
            let servers = registryProvider()
            await sendJSON(connection, status: 200, object: [
                "status": "ok",
                "port": Int(port),
                "servers": servers.count,
            ])
            return
        }

        // 2. MCP Streamable HTTP endpoint: /mcp/<name>
        if path.hasPrefix("/mcp/") {
            guard req.header("origin") == nil, hasValidGatewayToken(req) else {
                await sendJSON(connection, status: 403, object: ["error": "forbidden"])
                return
            }
            let tail = String(path.dropFirst(5))
            // Support /mcp/<name>/.well-known/oauth-protected-resource fallback
            if tail.hasSuffix("/.well-known/oauth-protected-resource") {
                let name = String(tail.dropLast("/.well-known/oauth-protected-resource".count))
                await handleProtectedResourceMetadata(name: name, base: currentBase, on: connection)
                return
            }
            guard !tail.contains("/"), MCPGatewayState.isValidServerName(tail) else {
                await sendJSON(connection, status: 404, object: ["error": "not_found"])
                return
            }
            await handleMCP(name: tail, request: req, on: connection, disconnect: disconnect)
            return
        }

        // 3. RFC 9728 Protected Resource Metadata
        if path.hasPrefix("/.well-known/oauth-protected-resource/") && req.method == "GET" {
            let tail = String(path.dropFirst("/.well-known/oauth-protected-resource/".count))
            let name = tail.hasPrefix("mcp/") ? String(tail.dropFirst(4)) : tail
            await handleProtectedResourceMetadata(name: name, base: currentBase, on: connection)
            return
        }

        // 4. RFC 8414 Authorization Server Metadata (path-inserted or suffix)
        if req.method == "GET" {
            if path.hasPrefix("/.well-known/oauth-authorization-server/oauth/as/") {
                let name = String(path.dropFirst("/.well-known/oauth-authorization-server/oauth/as/".count))
                await handleAuthServerMetadata(name: name, base: currentBase, on: connection)
                return
            }
            if path.hasPrefix("/oauth/as/") && path.hasSuffix("/.well-known/oauth-authorization-server") {
                let trimmed = String(path.dropFirst("/oauth/as/".count).dropLast("/.well-known/oauth-authorization-server".count))
                await handleAuthServerMetadata(name: trimmed, base: currentBase, on: connection)
                return
            }
        }

        // 5. Upstream OAuth callback (browser redirect from Stripe, Linear, Sentry, etc.)
        if path == "/oauth/upstream/callback" && req.method == "GET" {
            await handleUpstreamCallback(request: req, on: connection)
            return
        }

        // 6. Local OAuth broker endpoints: /oauth/as/<name>/{register,authorize,token}
        if path.hasPrefix("/oauth/as/") {
            let parts = path.dropFirst("/oauth/as/".count).split(separator: "/").map(String.init)
            if parts.count == 2, MCPGatewayState.isValidServerName(parts[0]) {
                let serverName = parts[0], action = parts[1]
                switch (req.method, action) {
                case ("POST", "register"):
                    guard req.header("origin") == nil else {
                        await sendJSON(connection, status: 403, object: ["error": "forbidden"])
                        return
                    }
                    await handleLocalRegister(serverName: serverName, request: req, on: connection)
                    return
                case ("GET", "authorize"):
                    await handleLocalAuthorize(serverName: serverName, request: req, base: currentBase, on: connection)
                    return
                case ("POST", "token"):
                    guard req.header("origin") == nil else {
                        await sendJSON(connection, status: 403, object: ["error": "forbidden"])
                        return
                    }
                    await handleLocalToken(serverName: serverName, request: req, on: connection)
                    return
                default:
                    break
                }
            }
        }

        await sendJSON(connection, status: 404, object: ["error": "not_found"])
    }

    // MARK: MCP Relay

    private func handleMCP(
        name: String,
        request req: HTTPRequest,
        on connection: NWConnection,
        disconnect: DisconnectSignal
    ) async {
        guard ["POST", "GET", "DELETE"].contains(req.method) else {
            await sendSimple(connection, status: 405, contentType: "application/json", body: Data(#"{"error":"method_not_allowed"}"#.utf8))
            return
        }
        guard let server = registryProvider()[name], !server.disabled else {
            await sendJSON(connection, status: 404, object: ["error": "unknown_server"])
            return
        }
        guard let upstreamURL = MCPDestination.parseCredentialDestination(server.url) else {
            await sendJSON(connection, status: 502, object: ["error": "invalid_upstream_url"])
            return
        }

        // Enforce disabled/enabled tools policy on tools/call before contacting upstream.
        var isToolsList = false
        if req.method == "POST", server.hasToolFilter, !req.body.isEmpty,
           let rpc = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
           let method = rpc["method"] as? String {
            if method == "tools/list" {
                isToolsList = true
            } else if method == "tools/call",
                      let params = rpc["params"] as? [String: Any],
                      let toolName = params["name"] as? String,
                      !server.allowsTool(toolName) {
                var errorBody: [String: Any] = [
                    "jsonrpc": "2.0",
                    "error": [
                        "code": -32602,
                        "message": "Tool \"\(toolName)\" is disabled in OpenAccs.",
                    ],
                ]
                if let id = rpc["id"] { errorBody["id"] = id }
                await sendJSON(connection, status: 200, object: errorBody)
                return
            }
        }

        let needsAuthChallenge = { [baseURL] in
            [
                "WWW-Authenticate": "Bearer resource_metadata=\"\(baseURL)/.well-known/oauth-protected-resource/mcp/\(name)\"",
            ]
        }

        // Resolve upstream headers/token.
        var upstreamHeaders: [String: String] = [:]
        var usedOAuthToken: String?
        let mode = await auth.effectiveAuthMode(for: server)

        if server.usesExplicitAuth {
            do {
                upstreamHeaders = try await auth.explicitHeaders(for: server)
            } catch {
                await sendJSON(connection, status: 502, object: ["error": "header_helper_failed", "message": error.localizedDescription])
                return
            }
        } else if mode == .publicAccess {
            // Public no-auth remote MCP server: forward directly with no Authorization header.
        } else if let token = await auth.accessToken(for: server) {
            usedOAuthToken = token
            upstreamHeaders["Authorization"] = "Bearer \(token)"
        } else if mode == .oauth {
            await sendJSON(connection, status: 401, object: [
                "error": "mcp_sign_in_required",
                "message": "Sign in to \(name) to connect it across Claude, Codex, and Antigravity.",
            ], extraHeaders: needsAuthChallenge())
            return
        }
        // When mode == .auto and no grant is stored yet, try upstream once without Authorization:
        // public servers (like openaiDeveloperDocs) succeed with 200; OAuth servers return 401 and cache .oauth.

        func buildUpstreamRequest(extraHeaders: [String: String]) -> URLRequest {
            var out = URLRequest(url: upstreamURL)
            out.httpMethod = req.method
            out.timeoutInterval = req.method == "GET" ? 3600 : max(30, Double(server.timeoutMs ?? 120_000) / 1000.0)
            // Forward only safe MCP transport headers (never client Authorization or X-OpenAccs-Token).
            for (k, v) in req.headers {
                if k == "accept" || k == "content-type" || k == "last-event-id" || k.hasPrefix("mcp-") {
                    out.setValue(v, forHTTPHeaderField: k)
                }
            }
            for (k, v) in extraHeaders {
                out.setValue(v, forHTTPHeaderField: k)
            }
            if req.method == "POST" && !req.body.isEmpty {
                out.httpBody = req.body
            }
            return out
        }

        do {
            var stream = try await upstreamClient.open(buildUpstreamRequest(extraHeaders: upstreamHeaders), disconnect: disconnect)

            // Retry once on upstream 401 after refreshing OAuth token or cached headersHelper.
            if stream.response.statusCode == 401 {
                stream.cancel()
                if let usedOAuthToken {
                    if let refreshed = await auth.accessToken(for: server, refused: usedOAuthToken) {
                        var retriedHeaders = upstreamHeaders
                        retriedHeaders["Authorization"] = "Bearer \(refreshed)"
                        stream = try await upstreamClient.open(buildUpstreamRequest(extraHeaders: retriedHeaders), disconnect: disconnect)
                    } else {
                        await sendJSON(connection, status: 401, object: [
                            "error": "mcp_sign_in_required",
                            "message": "Sign in to \(name) again.",
                        ], extraHeaders: needsAuthChallenge())
                        return
                    }
                } else if server.headersHelper != nil {
                    if let fresh = try? await auth.explicitHeaders(for: server, forceRefresh: true) {
                        stream = try await upstreamClient.open(buildUpstreamRequest(extraHeaders: fresh), disconnect: disconnect)
                    }
                }
            }

            // If upstream still returns 401 for an OAuth server, remember it requires OAuth and advertise our local metadata.
            if stream.response.statusCode == 401 && !server.usesExplicitAuth {
                stream.cancel()
                await auth.recordObservedAuthMode(.oauth, for: server)
                await sendJSON(connection, status: 401, object: [
                    "error": "mcp_sign_in_required",
                    "message": "Sign in to \(name) again.",
                ], extraHeaders: needsAuthChallenge())
                return
            }

            // If an unauthenticated probe succeeded on an auto-mode server, remember it is a public no-auth server.
            if !server.usesExplicitAuth && usedOAuthToken == nil && mode == .auto && (200...299).contains(stream.response.statusCode) {
                await auth.recordObservedAuthMode(.publicAccess, for: server)
            }

            var forwardedHeaders: [(String, String)] = []
            var responseContentType = "application/json"
            for (rawKey, rawVal) in stream.response.allHeaderFields {
                guard let key = rawKey as? String, let val = rawVal as? String else { continue }
                let lower = key.lowercased()
                if lower == "content-type" {
                    responseContentType = val
                    forwardedHeaders.append(("Content-Type", val))
                } else if lower.hasPrefix("mcp-") {
                    forwardedHeaders.append((key, val))
                }
            }

            // Filter tools/list responses when server defines enabledTools/disabledTools.
            if isToolsList && stream.response.statusCode == 200 {
                var full = Data()
                for try await chunk in stream.chunks {
                    if full.count + chunk.count > Self.maxBodyBytes {
                        stream.cancel()
                        await sendJSON(connection, status: 502, object: ["error": "upstream_response_too_large"])
                        return
                    }
                    full.append(chunk)
                }
                let filtered = Self.filterToolsListBody(full, contentType: responseContentType, server: server)
                await sendSimple(
                    connection,
                    status: stream.response.statusCode,
                    contentType: responseContentType,
                    body: filtered,
                    extraHeaders: forwardedHeaders.filter { $0.0.lowercased() != "content-type" }
                )
                return
            }

            // Default path: verbatim chunked byte-for-byte streaming (supports JSON and live SSE).
            let status = stream.response.statusCode
            if status == 202 || status == 204 || status == 405 {
                stream.cancel()
                await sendSimple(
                    connection,
                    status: status,
                    contentType: nil,
                    body: Data(),
                    extraHeaders: forwardedHeaders
                )
                return
            }

            var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
            for (k, v) in forwardedHeaders {
                head += "\(k): \(v)\r\n"
            }
            head += "Cache-Control: no-store\r\n"
            head += "Transfer-Encoding: chunked\r\n"
            head += "Connection: close\r\n\r\n"
            guard await writeAll(Data(head.utf8), to: connection) else {
                stream.cancel()
                return
            }

            for try await chunk in stream.chunks where !chunk.isEmpty {
                let frame = Self.chunkFrame(chunk)
                if !(await writeAll(frame, to: connection)) {
                    stream.cancel()
                    return
                }
            }
            _ = await writeAll(Data("0\r\n\r\n".utf8), to: connection)
        } catch {
            if !disconnect.isTriggered {
                await sendJSON(connection, status: 502, object: [
                    "error": "upstream_unreachable",
                    "message": "Could not reach \(name) at \(server.host).",
                ])
            }
        }
    }

    // MARK: Brokered Local OAuth 2.1 Endpoints

    private func handleProtectedResourceMetadata(name: String, base: String, on connection: NWConnection) async {
        guard MCPGatewayState.isValidServerName(name),
              let server = registryProvider()[name],
              !server.disabled,
              !server.usesExplicitAuth else {
            await sendJSON(connection, status: 404, object: ["error": "not_found"])
            return
        }
        // When OpenAccs already holds a usable grant, omit OAuth discovery so clients connect directly
        // without showing a redundant "Not logged in" badge.
        if await auth.holdsUsableGrant(for: server) {
            await sendJSON(connection, status: 404, object: ["error": "already_connected"])
            return
        }
        await sendJSON(connection, status: 200, object: [
            "resource": "\(base)/mcp/\(name)",
            "authorization_servers": ["\(base)/oauth/as/\(name)"],
            "bearer_methods_supported": ["header"],
        ])
    }

    private func handleAuthServerMetadata(name: String, base: String, on connection: NWConnection) async {
        guard MCPGatewayState.isValidServerName(name),
              let server = registryProvider()[name],
              !server.disabled,
              !server.usesExplicitAuth else {
            await sendJSON(connection, status: 404, object: ["error": "not_found"])
            return
        }
        let issuer = "\(base)/oauth/as/\(name)"
        await sendJSON(connection, status: 200, object: [
            "issuer": issuer,
            "authorization_endpoint": "\(issuer)/authorize",
            "token_endpoint": "\(issuer)/token",
            "registration_endpoint": "\(issuer)/register",
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none"],
            "client_id_metadata_document_supported": true,
        ])
    }

    private func handleLocalRegister(serverName: String, request req: HTTPRequest, on connection: NWConnection) async {
        guard let server = registryProvider()[serverName], !server.disabled, !server.usesExplicitAuth else {
            await sendJSON(connection, status: 404, object: ["error": "not_found"])
            return
        }
        guard let body = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let rawRedirects = body["redirect_uris"] as? [String],
              !rawRedirects.isEmpty,
              rawRedirects.allSatisfy({ MCPDestination.parseSafeLocalRedirect($0) != nil }) else {
            await sendJSON(connection, status: 400, object: ["error": "invalid_redirect_uri"])
            return
        }
        let clientId = "openaccs-client-\(MCPGatewayState.randomToken(bytes: 12))"
        await sendJSON(connection, status: 201, object: [
            "client_id": clientId,
            "redirect_uris": rawRedirects,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ])
    }

    private func handleLocalAuthorize(serverName: String, request req: HTTPRequest, base: String, on connection: NWConnection) async {
        guard let server = registryProvider()[serverName], !server.disabled, !server.usesExplicitAuth else {
            await sendHTML(connection, status: 404, title: "Unknown MCP server", message: "OpenAccs could not find \"\(serverName)\".")
            return
        }
        let q = req.query
        guard q["response_type"] == "code",
              let clientId = q["client_id"], !clientId.isEmpty,
              let redirectRaw = q["redirect_uri"], let redirectURI = MCPDestination.parseSafeLocalRedirect(redirectRaw),
              let challenge = q["code_challenge"], !challenge.isEmpty,
              (q["code_challenge_method"] ?? "S256") == "S256" else {
            await sendHTML(connection, status: 400, title: "Invalid sign-in request", message: "The MCP client sent an unsupported OAuth request.")
            return
        }

        let session = BrokeredClientSession(
            serverName: serverName,
            clientId: clientId,
            redirectURI: redirectURI,
            clientState: q["state"],
            codeChallenge: challenge,
            codeChallengeMethod: "S256",
            resource: q["resource"]
        )

        // If OpenAccs already holds a valid upstream grant, finish immediately with zero upstream prompt!
        if await auth.holdsUsableGrant(for: server) {
            let localCode = await localCodes.issueCode(for: session)
            await finishClientRedirect(session: session, code: localCode, on: connection)
            return
        }

        // Otherwise redirect browser straight to the upstream provider's real OAuth page.
        do {
            let (upstreamAuthURL, _) = try await auth.startAuthorization(
                for: server,
                callbackBaseURL: base,
                brokered: session
            )
            await sendRedirect(connection, location: upstreamAuthURL.absoluteString)
        } catch {
            await sendHTML(
                connection,
                status: 502,
                title: "Couldn't start \(serverName) sign-in",
                message: error.localizedDescription
            )
        }
    }

    private func handleUpstreamCallback(request req: HTTPRequest, on connection: NWConnection) async {
        let q = req.query
        guard let state = q["state"], !state.isEmpty else {
            await sendHTML(connection, status: 400, title: "Sign-in incomplete", message: "Missing OAuth state parameter.")
            return
        }
        do {
            let (serverName, brokered) = try await auth.completeUpstreamCallback(
                state: state,
                code: q["code"],
                error: q["error"]
            )
            if let brokered {
                let localCode = await localCodes.issueCode(for: brokered)
                await finishClientRedirect(session: brokered, code: localCode, on: connection)
            } else {
                await sendHTML(
                    connection,
                    status: 200,
                    title: "\(serverName) connected",
                    message: "\(serverName) is now connected in OpenAccs for Claude, Codex, and Antigravity. You can close this tab."
                )
            }
        } catch {
            await sendHTML(
                connection,
                status: 400,
                title: "Sign-in did not complete",
                message: error.localizedDescription
            )
        }
    }

    private func handleLocalToken(serverName: String, request req: HTTPRequest, on connection: NWConnection) async {
        guard let server = registryProvider()[serverName], !server.disabled, !server.usesExplicitAuth else {
            await sendJSON(connection, status: 400, object: ["error": "invalid_request"])
            return
        }
        let form = Self.parseFormBody(req.body)
        let grantType = form["grant_type"] ?? ""

        if grantType == "authorization_code" {
            guard let code = form["code"],
                  let clientId = form["client_id"],
                  let redirectURI = form["redirect_uri"],
                  let verifier = form["code_verifier"],
                  await localCodes.consume(
                    code: code,
                    serverName: serverName,
                    clientId: clientId,
                    redirectURI: redirectURI,
                    codeVerifier: verifier
                  ) else {
                await sendJSON(connection, status: 400, object: ["error": "invalid_grant"])
                return
            }
            await sendJSON(connection, status: 200, object: [
                "access_token": "oa_local_\(MCPGatewayState.randomToken(bytes: 24))",
                "token_type": "Bearer",
                "expires_in": 86_400,
                "refresh_token": "oa_refresh_\(MCPGatewayState.randomToken(bytes: 24))",
            ])
            return
        }

        if grantType == "refresh_token" {
            guard await auth.holdsUsableGrant(for: server) else {
                await sendJSON(connection, status: 400, object: ["error": "invalid_grant"])
                return
            }
            await sendJSON(connection, status: 200, object: [
                "access_token": "oa_local_\(MCPGatewayState.randomToken(bytes: 24))",
                "token_type": "Bearer",
                "expires_in": 86_400,
                "refresh_token": form["refresh_token"] ?? "oa_refresh_\(MCPGatewayState.randomToken(bytes: 24))",
            ])
            return
        }

        await sendJSON(connection, status: 400, object: ["error": "unsupported_grant_type"])
    }

    private func finishClientRedirect(session: BrokeredClientSession, code: String, on connection: NWConnection) async {
        guard var components = URLComponents(url: session.redirectURI, resolvingAgainstBaseURL: false) else {
            await sendHTML(connection, status: 200, title: "\(session.serverName) connected",
                           message: "\(session.serverName) is connected across Claude, Codex, and Antigravity.")
            return
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "code", value: code))
        if let state = session.clientState {
            items.append(URLQueryItem(name: "state", value: state))
        }
        components.queryItems = items
        guard let target = components.url?.absoluteString else { return }

        if session.redirectURI.scheme?.lowercased() == "http" {
            await sendRedirect(connection, location: target)
        } else {
            // Custom scheme (e.g. Claude Desktop `claude://`): render a clean localhost page with both
            // automatic handoff and a direct user-clickable button, while confirming OpenAccs already saved the token.
            let escaped = Self.htmlEscape(target)
            let safeName = Self.htmlEscape(session.serverName)
            let html = """
            <!doctype html>
            <html><head><meta charset="utf-8"><title>\(safeName) connected</title>
            <style>body{font-family:-apple-system,system-ui,sans-serif;max-width:460px;margin:14vh auto;padding:0 24px;color:#111;line-height:1.5}
            h1{font-size:20px;margin:0 0 8px}p{color:#555;margin:0 0 20px}
            a.btn{display:inline-block;background:#111;color:#fff;text-decoration:none;padding:10px 18px;border-radius:999px;font-weight:500}
            @media(prefers-color-scheme:dark){body{background:#111;color:#f5f5f7}p{color:#a1a1a6}a.btn{background:#f5f5f7;color:#111}}</style>
            </head><body>
            <h1>\(safeName) is connected</h1>
            <p>Saved in OpenAccs for Claude, Codex, and Antigravity. Return to your app, or reload MCP servers if it does not update automatically.</p>
            <a class="btn" href="\(escaped)">Return to app</a>
            <script>setTimeout(function(){ window.location.href = \(Self.jsString(target)); }, 150);</script>
            </body></html>
            """
            await sendSimple(connection, status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        }
    }

    // MARK: Tool List Filtering

    /// Filters disallowed tools from `tools/list` responses (supports plain JSON and SSE `data:` payloads).
    static func filterToolsListBody(_ data: Data, contentType: String, server: GatewayServer) -> Data {
        guard server.hasToolFilter else { return data }
        if contentType.lowercased().contains("text/event-stream") {
            let text = String(decoding: data, as: UTF8.self)
            let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            var out: [String] = []
            for line in lines {
                let s = String(line)
                if s.hasPrefix("data:") {
                    let payload = s.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if let filtered = filterToolsListJSON(Data(payload.utf8), server: server) {
                        out.append("data: " + String(decoding: filtered, as: UTF8.self))
                        continue
                    }
                }
                out.append(s)
            }
            return Data(out.joined(separator: "\n").utf8)
        }
        return filterToolsListJSON(data, server: server) ?? data
    }

    private static func filterToolsListJSON(_ data: Data, server: GatewayServer) -> Data? {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var result = obj["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else { return nil }
        result["tools"] = tools.filter { tool in
            guard let name = tool["name"] as? String else { return true }
            return server.allowsTool(name)
        }
        obj["result"] = result
        return try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    }

    // MARK: Security Helpers

    private func isAllowedHost(_ rawHost: String?) -> Bool {
        guard let rawHost, !rawHost.isEmpty else { return false }
        let expectedPort = port
        let lower = rawHost.lowercased()
        return lower == "127.0.0.1:\(expectedPort)"
            || lower == "localhost:\(expectedPort)"
            || lower == "[::1]:\(expectedPort)"
    }

    private func hasValidGatewayToken(_ req: HTTPRequest) -> Bool {
        guard let supplied = req.header(MCPGatewayState.tokenHeader.lowercased()) else { return false }
        return supplied.constantTimeEquals(state.token)
    }

    // MARK: HTTP/1.1 Parser & Writer

    private enum HTTPError: Error { case badRequest, payloadTooLarge, closed }

    private struct HTTPRequest {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data

        func header(_ lowercasedName: String) -> String? { headers[lowercasedName] }
    }

    private func readHTTPRequest(from connection: NWConnection) async throws -> HTTPRequest? {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        while buffer.range(of: delimiter) == nil {
            guard let chunk = try await receiveChunk(from: connection) else {
                if buffer.isEmpty { return nil }
                throw HTTPError.badRequest
            }
            buffer.append(chunk)
            if buffer.count > Self.maxHeaderBytes && buffer.range(of: delimiter) == nil {
                throw HTTPError.payloadTooLarge
            }
        }

        guard let headerEnd = buffer.range(of: delimiter) else { throw HTTPError.badRequest }
        let headerData = buffer[..<headerEnd.lowerBound]
        var remaining = Data(buffer[headerEnd.upperBound...])

        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw HTTPError.badRequest }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { throw HTTPError.badRequest }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        guard let components = URLComponents(string: "http://127.0.0.1" + (rawTarget.hasPrefix("/") ? rawTarget : "/" + rawTarget)) else {
            throw HTTPError.badRequest
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key] {
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }

        if headers["expect"]?.lowercased().contains("100-continue") == true {
            _ = await writeAll(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), to: connection)
        }

        let body: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = try await readChunkedBody(initial: remaining, from: connection)
        } else if let clRaw = headers["content-length"], let cl = Int(clRaw) {
            guard cl >= 0 else { throw HTTPError.badRequest }
            guard cl <= Self.maxBodyBytes else { throw HTTPError.payloadTooLarge }
            while remaining.count < cl {
                guard let chunk = try await receiveChunk(from: connection) else { throw HTTPError.closed }
                remaining.append(chunk)
            }
            body = remaining.prefix(cl)
        } else {
            body = Data()
        }

        return HTTPRequest(method: method, path: components.path, query: query, headers: headers, body: body)
    }

    private func readChunkedBody(initial: Data, from connection: NWConnection) async throws -> Data {
        var buffer = initial
        var decoded = Data()
        let crlf = Data("\r\n".utf8)

        func ensureLine() async throws -> String {
            while buffer.range(of: crlf) == nil {
                guard let chunk = try await receiveChunk(from: connection) else { throw HTTPError.closed }
                buffer.append(chunk)
                if buffer.count > Self.maxHeaderBytes { throw HTTPError.payloadTooLarge }
            }
            let r = buffer.range(of: crlf)!
            let line = String(decoding: buffer[..<r.lowerBound], as: UTF8.self)
            buffer.removeSubrange(..<r.upperBound)
            return line
        }

        while true {
            let sizeLine = try await ensureLine().split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeLine, radix: 16), size >= 0 else { throw HTTPError.badRequest }
            if size == 0 { break }
            guard decoded.count + size <= Self.maxBodyBytes else { throw HTTPError.payloadTooLarge }
            while buffer.count < size + 2 {
                guard let chunk = try await receiveChunk(from: connection) else { throw HTTPError.closed }
                buffer.append(chunk)
            }
            decoded.append(buffer.prefix(size))
            buffer.removeFirst(size + 2)
        }
        return decoded
    }

    private func receiveChunk(from connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func writeAll(_ data: Data, to connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func sendJSON(_ connection: NWConnection, status: Int, object: [String: Any], extraHeaders: [String: String] = [:]) async {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        await sendSimple(
            connection,
            status: status,
            contentType: "application/json",
            body: data,
            extraHeaders: extraHeaders.sorted(by: { $0.key < $1.key })
        )
    }

    private func sendRedirect(_ connection: NWConnection, location: String) async {
        await sendSimple(connection, status: 302, contentType: nil, body: Data(), extraHeaders: [("Location", location)])
    }

    private func sendHTML(_ connection: NWConnection, status: Int, title: String, message: String) async {
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><title>\(Self.htmlEscape(title))</title>
        <style>body{font-family:-apple-system,system-ui,sans-serif;max-width:460px;margin:14vh auto;padding:0 24px;color:#111;line-height:1.5}
        h1{font-size:20px;margin:0 0 8px}p{color:#555;margin:0}
        @media(prefers-color-scheme:dark){body{background:#111;color:#f5f5f7}p{color:#a1a1a6}}</style>
        </head><body><h1>\(Self.htmlEscape(title))</h1><p>\(Self.htmlEscape(message))</p></body></html>
        """
        await sendSimple(connection, status: status, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
    }

    private func sendSimple(
        _ connection: NWConnection,
        status: Int,
        contentType: String?,
        body: Data,
        extraHeaders: [(String, String)] = []
    ) async {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "Cache-Control: no-store\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        _ = await writeAll(payload, to: connection)
    }

    private static func chunkFrame(_ data: Data) -> Data {
        var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
        frame.append(data)
        frame.append(Data("\r\n".utf8))
        return frame
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 204: "No Content"
        case 302: "Found"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 502: "Bad Gateway"
        default: "Status"
        }
    }

    private static func parseFormBody(_ data: Data) -> [String: String] {
        let text = String(decoding: data, as: UTF8.self)
        var out: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard let rawK = kv.first else { continue }
            let rawV = kv.count > 1 ? kv[1] : ""
            let k = String(rawK).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawK)
            let v = String(rawV).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawV)
            out[k] = v
        }
        return out
    }

    private static func htmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func jsString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arr = String(data: data, encoding: .utf8), arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }
}

// MARK: Local OAuth Authorization Code Store

private actor LocalOAuthStore {
    private struct IssuedCode {
        var session: BrokeredClientSession
        var issuedAt: Date
    }

    private var codes: [String: IssuedCode] = [:]

    func issueCode(for session: BrokeredClientSession) -> String {
        prune()
        let code = MCPGatewayState.randomToken(bytes: 24)
        codes[code] = IssuedCode(session: session, issuedAt: Date())
        return code
    }

    func consume(code: String, serverName: String, clientId: String, redirectURI: String, codeVerifier: String) -> Bool {
        prune()
        guard let entry = codes.removeValue(forKey: code) else { return false }
        guard entry.session.serverName == serverName,
              entry.session.clientId == clientId,
              entry.session.redirectURI.absoluteString == redirectURI else { return false }
        let derived = Data(SHA256.hash(data: Data(codeVerifier.utf8))).base64URLEncodedString()
        return derived.constantTimeEquals(entry.session.codeChallenge)
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-180)
        codes = codes.filter { $0.value.issuedAt >= cutoff }
    }
}

// MARK: Streaming Upstream HTTP Client (No Redirects + Instant SSE Flush + Cancellation)

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}

private final class DisconnectSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false
    private var handlers: [@Sendable () -> Void] = []

    var isTriggered: Bool { lock.withLock { triggered } }

    func trigger() {
        let toRun: [@Sendable () -> Void] = lock.withLock {
            if triggered { return [] }
            triggered = true
            let list = handlers
            handlers.removeAll()
            return list
        }
        for h in toRun { h() }
    }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        let runNow: Bool = lock.withLock {
            if triggered { return true }
            handlers.append(handler)
            return false
        }
        if runNow { handler() }
    }
}

private struct UpstreamStream: Sendable {
    let response: HTTPURLResponse
    let chunks: AsyncThrowingStream<Data, Error>
    let cancel: @Sendable () -> Void
}

private final class StreamingHTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class TaskState: @unchecked Sendable {
        var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
        var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    }

    private let lock = NSLock()
    private var tasks: [Int: TaskState] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func open(_ request: URLRequest, disconnect: DisconnectSignal) async throws -> UpstreamStream {
        let task = session.dataTask(with: request)
        let state = TaskState()
        var streamCont: AsyncThrowingStream<Data, Error>.Continuation!
        let chunks = AsyncThrowingStream<Data, Error> { cont in
            streamCont = cont
            cont.onTermination = { _ in task.cancel() }
        }
        state.streamContinuation = streamCont

        lock.withLock { tasks[task.taskIdentifier] = state }
        disconnect.onDisconnect { task.cancel() }

        let response: HTTPURLResponse = try await withCheckedThrowingContinuation { cont in
            lock.withLock { state.responseContinuation = cont }
            task.resume()
        }

        return UpstreamStream(response: response, chunks: chunks, cancel: { task.cancel() })
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never follow upstream redirects so bearer tokens can never leave the configured host.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let cont: CheckedContinuation<HTTPURLResponse, Error>? = lock.withLock {
            guard let s = tasks[dataTask.taskIdentifier] else { return nil }
            let c = s.responseContinuation
            s.responseContinuation = nil
            return c
        }
        if let http = response as? HTTPURLResponse {
            cont?.resume(returning: http)
            completionHandler(.allow)
        } else {
            cont?.resume(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let cont: AsyncThrowingStream<Data, Error>.Continuation? = lock.withLock {
            tasks[dataTask.taskIdentifier]?.streamContinuation
        }
        cont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state: TaskState? = lock.withLock { tasks.removeValue(forKey: task.taskIdentifier) }
        guard let state else { return }
        if let respCont = state.responseContinuation {
            state.responseContinuation = nil
            respCont.resume(throwing: error ?? URLError(.unknown))
        }
        if let error {
            state.streamContinuation?.finish(throwing: error)
        } else {
            state.streamContinuation?.finish()
        }
    }
}
