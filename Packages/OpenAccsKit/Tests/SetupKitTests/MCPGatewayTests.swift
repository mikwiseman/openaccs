import CryptoKit
import Foundation
import Network
import OpenAccsCore
import Testing
@testable import SetupKit

@Suite struct MCPGatewayTests {
    @Test func securityRejectsOriginWrongHostMissingTokenAndBadRedirects() async throws {
        let home = try SetupHome()
        let secrets = MemorySecretStore()
        let state = MCPGatewayState(port: 0, token: "test-gateway-secret-token-1234567890abcd")
        let server = GatewayServer(name: "stripe", url: "https://mcp.stripe.com", authMode: .oauth)
        let paths = home.context().paths
        let auth = MCPGatewayAuth(secrets: secrets, http: StubHTTPClient(), paths: paths)
        let gateway = MCPGatewayServer(state: state, auth: auth, paths: paths, registry: { ["stripe": server] })
        let port = try await gateway.start(persistPort: false)
        defer { gateway.stop() }

        let session = makeNoRedirectSession()

        // Missing token -> 403
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp/stripe")!)
        req.httpMethod = "POST"
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, r1) = try await session.data(for: req)
        #expect((r1 as? HTTPURLResponse)?.statusCode == 403)

        // Wrong token -> 403
        req.setValue("wrong-token", forHTTPHeaderField: MCPGatewayState.tokenHeader)
        let (_, r2) = try await session.data(for: req)
        #expect((r2 as? HTTPURLResponse)?.statusCode == 403)

        // Browser Origin header -> 403 even with valid token
        req.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
        req.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let (_, r3) = try await session.data(for: req)
        #expect((r3 as? HTTPURLResponse)?.statusCode == 403)

        // Valid token, no Origin, not signed in -> 401 + WWW-Authenticate
        req.setValue(nil, forHTTPHeaderField: "Origin")
        let (_, r4) = try await session.data(for: req)
        let http4 = try #require(r4 as? HTTPURLResponse)
        #expect(http4.statusCode == 401)
        let www = try #require(http4.value(forHTTPHeaderField: "WWW-Authenticate"))
        #expect(www.contains("/.well-known/oauth-protected-resource/mcp/stripe"))

        // Bad redirect_uri in /oauth/as/stripe/authorize -> 400 (no open redirect)
        let badAuth = URL(string: "http://127.0.0.1:\(port)/oauth/as/stripe/authorize?response_type=code&client_id=c&redirect_uri=https://evil.example/cb&code_challenge=abc&code_challenge_method=S256")!
        let (_, r5) = try await session.data(from: badAuth)
        #expect((r5 as? HTTPURLResponse)?.statusCode == 400)

        // Destination checks
        #expect(MCPDestination.parseCredentialDestination("http://example.com/mcp") == nil)
        #expect(MCPDestination.parseCredentialDestination("https://user:pass@example.com/mcp") == nil)
        #expect(MCPDestination.parseCredentialDestination("https://mcp.stripe.com") != nil)
        #expect(MCPDestination.parseCredentialDestination("http://127.0.0.1:8080/mcp") != nil)
        #expect(MCPDestination.parseSafeLocalRedirect("claude://claude.ai/mcp-auth-callback/sdk") != nil)
        #expect(MCPDestination.parseSafeLocalRedirect("claude://evil.example/cb") == nil)
    }

    @Test func brokeredOAuthFlowSharesGrantAcrossAllClientsAndHandlesRefreshLock() async throws {
        let home = try SetupHome()
        let upstream = MockUpstreamMCPServer()
        let upstreamPort = try await upstream.start()
        defer { upstream.stop() }

        let secrets = MemorySecretStore()
        let state = MCPGatewayState(port: 0, token: "test-gateway-secret-token-abcdef12345678")
        let server = GatewayServer(
            name: "stripe",
            url: "http://127.0.0.1:\(upstreamPort)/mcp",
            disabledTools: ["dangerous_delete"]
        )
        let paths = home.context().paths
        let auth = MCPGatewayAuth(secrets: secrets, http: URLSessionHTTPClient(useSystemProxy: false), paths: paths)
        let gateway = MCPGatewayServer(state: state, auth: auth, paths: paths, registry: { ["stripe": server] })
        let gwPort = try await gateway.start(persistPort: false)
        defer { gateway.stop() }

        let session = makeNoRedirectSession()

        // 1. Discovery while signed out returns RFC 9728 + RFC 8414 metadata.
        let (prmData, prmResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(gwPort)/.well-known/oauth-protected-resource/mcp/stripe")!)
        #expect((prmResp as? HTTPURLResponse)?.statusCode == 200)
        let prm = try #require(JSONSerialization.jsonObject(with: prmData) as? [String: Any])
        #expect((prm["authorization_servers"] as? [String])?.first == "http://127.0.0.1:\(gwPort)/oauth/as/stripe")

        let (asData, asResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(gwPort)/.well-known/oauth-authorization-server/oauth/as/stripe")!)
        #expect((asResp as? HTTPURLResponse)?.statusCode == 200)
        let asMeta = try #require(JSONSerialization.jsonObject(with: asData) as? [String: Any])
        #expect(asMeta["client_id_metadata_document_supported"] as? Bool == true)
        #expect(asMeta["registration_endpoint"] as? String == "http://127.0.0.1:\(gwPort)/oauth/as/stripe/register")

        // 2. Client A clicks Connect -> /oauth/as/stripe/authorize -> redirects to upstream OAuth -> callback -> back to Client A.
        let verifier = "client-a-pkce-verifier-1234567890abcdef"
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
        let clientRedirect = "http://127.0.0.1:54321/callback"
        var authComps = URLComponents(string: "http://127.0.0.1:\(gwPort)/oauth/as/stripe/authorize")!
        authComps.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: "https://claude.ai/oauth/claude-code-client-metadata"),
            URLQueryItem(name: "redirect_uri", value: clientRedirect),
            URLQueryItem(name: "state", value: "client-state-1"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        let (_, rAuth) = try await session.data(from: authComps.url!)
        let httpAuth = try #require(rAuth as? HTTPURLResponse)
        #expect(httpAuth.statusCode == 302)
        let upstreamAuthLocation = try #require(httpAuth.value(forHTTPHeaderField: "Location"))
        #expect(upstreamAuthLocation.hasPrefix("http://127.0.0.1:\(upstreamPort)/oauth/authorize"))

        // Simulate user approving on upstream (upstream redirects to OpenAccs /oauth/upstream/callback).
        let (_, rUp) = try await session.data(from: URL(string: upstreamAuthLocation)!)
        let httpUp = try #require(rUp as? HTTPURLResponse)
        #expect(httpUp.statusCode == 302)
        let openAccsCallback = try #require(httpUp.value(forHTTPHeaderField: "Location"))
        #expect(openAccsCallback.hasPrefix("http://127.0.0.1:\(gwPort)/oauth/upstream/callback"))

        // OpenAccs exchanges upstream code, saves shared grant, redirects back to Client A's loopback callback.
        let (_, rCb) = try await session.data(from: URL(string: openAccsCallback)!)
        let httpCb = try #require(rCb as? HTTPURLResponse)
        #expect(httpCb.statusCode == 302)
        let backToClient = try #require(httpCb.value(forHTTPHeaderField: "Location"))
        let backComps = try #require(URLComponents(string: backToClient))
        #expect(backComps.queryItems?.first(where: { $0.name == "state" })?.value == "client-state-1")
        let localCode = try #require(backComps.queryItems?.first(where: { $0.name == "code" })?.value)

        // Client A exchanges local code + PKCE verifier at OpenAccs /oauth/as/stripe/token.
        var tokReq = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/oauth/as/stripe/token")!)
        tokReq.httpMethod = "POST"
        tokReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokReq.httpBody = Data("grant_type=authorization_code&code=\(localCode)&client_id=https%3A%2F%2Fclaude.ai%2Foauth%2Fclaude-code-client-metadata&redirect_uri=http%3A%2F%2F127.0.0.1%3A54321%2Fcallback&code_verifier=\(verifier)".utf8)
        let (tokData, tokResp) = try await session.data(for: tokReq)
        #expect((tokResp as? HTTPURLResponse)?.statusCode == 200)
        let tokObj = try #require(try JSONSerialization.jsonObject(with: tokData) as? [String: Any])
        #expect((tokObj["access_token"] as? String)?.hasPrefix("oa_local_") == true)

        // 3. Now Client B (Codex / Antigravity) calls /mcp/stripe with ZERO OAuth login -> works immediately!
        // Protected resource metadata also returns 404 now that OpenAccs holds the grant.
        let (_, prmAfter) = try await session.data(from: URL(string: "http://127.0.0.1:\(gwPort)/.well-known/oauth-protected-resource/mcp/stripe")!)
        #expect((prmAfter as? HTTPURLResponse)?.statusCode == 404)

        // tools/list strips disabled tool `dangerous_delete` and preserves `list_charges` + Mcp-Session-Id.
        var listReq = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/mcp/stripe")!)
        listReq.httpMethod = "POST"
        listReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        listReq.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
        listReq.httpBody = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        let (listData, listResp) = try await session.data(for: listReq)
        let listHTTP = try #require(listResp as? HTTPURLResponse)
        #expect(listHTTP.statusCode == 200)
        #expect(listHTTP.value(forHTTPHeaderField: "Mcp-Session-Id") == "up-sess-42")
        let listJSON = try #require(try JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let tools = ((listJSON["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        #expect(tools == ["list_charges"])

        // tools/call for disabled tool is blocked locally before reaching upstream.
        var callReq = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/mcp/stripe")!)
        callReq.httpMethod = "POST"
        callReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        callReq.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
        callReq.httpBody = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"dangerous_delete","arguments":{}}}"#.utf8)
        let (callData, _) = try await session.data(for: callReq)
        let callJSON = try #require(try JSONSerialization.jsonObject(with: callData) as? [String: Any])
        #expect((callJSON["error"] as? [String: Any])?["code"] as? Int == -32602)

        // 4. SSE streaming passes through verbatim.
        var sseReq = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/mcp/stripe")!)
        sseReq.httpMethod = "POST"
        sseReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        sseReq.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
        sseReq.httpBody = Data(#"{"jsonrpc":"2.0","id":4,"method":"stream_test"}"#.utf8)
        let (sseData, sseResp) = try await session.data(for: sseReq)
        #expect((sseResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true)
        #expect(String(decoding: sseData, as: UTF8.self).contains("data: {\"event\":\"chunk2\"}"))

        // 5. Concurrent refresh under rotating refresh token executes EXACTLY ONCE across 6 concurrent callers!
        var expired = try #require(await auth.readGrant(for: server))
        expired.expiresAt = Date().addingTimeInterval(30) // inside 5-minute refresh margin
        try await auth.saveGrant(expired, for: server)
        upstream.resetRefreshCount()

        let results = await withTaskGroup(of: Int.self) { group in
            for i in 0..<6 {
                group.addTask {
                    var r = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/mcp/stripe")!)
                    r.httpMethod = "POST"
                    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    r.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
                    r.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":\(10 + i),\"method\":\"ping\"}".utf8)
                    let (_, resp) = (try? await session.data(for: r)) ?? (Data(), URLResponse())
                    return (resp as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            var codes: [Int] = []
            for await c in group { codes.append(c) }
            return codes
        }
        #expect(results == [200, 200, 200, 200, 200, 200])
        #expect(upstream.refreshCount == 1)

        // 6. Sign-out drops grant and subsequent call returns 401 + WWW-Authenticate.
        await auth.signOut(server: server)
        let (_, rAfterOut) = try await session.data(for: listReq)
        #expect((rAfterOut as? HTTPURLResponse)?.statusCode == 401)
    }

    @Test func headersHelperCachesAndInvalidatesOn401() async throws {
        let home = try SetupHome()
        let upstream = MockUpstreamMCPServer()
        upstream.expectedStaticBearer = "helper-token-v2"
        let upstreamPort = try await upstream.start()
        defer { upstream.stop() }

        // Helper script writes token-v1 on first invocation and token-v2 on second invocation.
        let counter = home.url.appending(path: "helper-count")
        let script = home.url.appending(path: "helper.sh")
        try home.write("helper.sh", """
        #!/bin/sh
        n=0
        if [ -f "\(counter.path)" ]; then n=$(cat "\(counter.path)"); fi
        n=$((n + 1))
        echo "$n" > "\(counter.path)"
        if [ "$n" -eq 1 ]; then
          printf '{"Authorization":"Bearer helper-token-v1"}'
        else
          printf '{"Authorization":"Bearer helper-token-v2"}'
        fi
        """)
        chmod(script.path, 0o755)

        let secrets = MemorySecretStore()
        let state = MCPGatewayState(port: 0, token: "test-gateway-secret-token-helper12345678")
        let server = GatewayServer(
            name: "wai",
            url: "http://127.0.0.1:\(upstreamPort)/mcp",
            headersHelper: script.path
        )
        let paths = home.context().paths
        let auth = MCPGatewayAuth(secrets: secrets, http: URLSessionHTTPClient(useSystemProxy: false), paths: paths)
        let gateway = MCPGatewayServer(state: state, auth: auth, paths: paths, registry: { ["wai": server] })
        let gwPort = try await gateway.start(persistPort: false)
        defer { gateway.stop() }

        let session = makeNoRedirectSession()
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gwPort)/mcp/wai")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(state.token, forHTTPHeaderField: MCPGatewayState.tokenHeader)
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)

        // First call gets v1 -> upstream returns 401 -> gateway invalidates helper cache -> runs helper again (v2) -> 200 OK!
        let (_, r1) = try await session.data(for: req)
        #expect((r1 as? HTTPURLResponse)?.statusCode == 200)
        // Second call uses cached v2 -> helper NOT invoked a third time!
        let (_, r2) = try await session.data(for: req)
        #expect((r2 as? HTTPURLResponse)?.statusCode == 200)
        let invocations = try String(contentsOf: counter, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(invocations == "2")
    }

    @Test func gatewaySetupRoutesAllRemoteHTTPServersAcrossClaudeCodexAndAntigravityAndUndoes() throws {
        let home = try SetupHome()
        let state = MCPGatewayState(port: 49159, token: "test-gateway-token-1234567890abcdefghijk")
        try MCPGatewayState.save(state, paths: home.context().paths)

        try home.write(".claude.json", """
        {
          "mcpServers": {
            "stripe": {"type":"http","url":"https://mcp.stripe.com"},
            "context7": {"type":"http","url":"https://mcp.context7.com/mcp","headers":{"Authorization":"Bearer ${CONTEXT7_API_KEY}"}},
            "wai-company": {"type":"http","url":"https://waiwai.is/api/mcp/company","headersHelper":"/usr/bin/python3 /tmp/h.py"},
            "literal": {"type":"http","url":"https://api.example.com/mcp","headers":{"X-Api-Key":"literal-secret-value-1234567890abcdef"}},
            "localtool": {"type":"stdio","command":"my-local-mcp","args":[]}
          }
        }
        """)
        try home.write(".codex/config.toml", """
        [mcp_servers.stripe]
        url = "https://mcp.stripe.com"

        [mcp_servers.context7]
        url = "https://mcp.context7.com/mcp/oauth"

        [mcp_servers.wai-company]
        url = "https://waiwai.is/api/mcp/company"
        http_headers_helper = "/usr/bin/python3 /tmp/h.py"
        tool_timeout_sec = 120
        disabled_tools = ["meeting_create"]

        [mcp_servers.notion]
        url = "https://mcp.notion.com/mcp"

        [mcp_servers.localtool]
        command = "my-local-mcp"
        """)
        try home.write(".gemini/config/mcp_config.json", """
        {
          "mcpServers": {
            "stripe": {"disabled": true, "serverUrl": "https://mcp.stripe.com"}
          }
        }
        """)

        let context = home.context(run: gatewayClaudeCLI(home))
        let secrets = MemorySecretStore()
        MCPGatewaySetup.importPendingSecretHeaders(context: context, secrets: secrets)
        // Literal secret imported into Keychain, never written to disk configs.
        let secretKey = MCPGatewayRegistry.secretHeaderKey(server: "literal", header: "X-Api-Key")
        let storedSecret = try secrets.read(secretKey)
        #expect(String(data: try #require(storedSecret), encoding: .utf8) == "literal-secret-value-1234567890abcdef")

        let reports = OneSetup.scan(context)
        let mcpReport = try #require(reports.first { $0.area == .mcp })
        let agReport = try #require(reports.first { $0.area == .antigravity })
        let allChanges = mcpReport.changes + agReport.changes

        let applier = SetupApplier(context: context)
        let applied = applier.apply(allChanges)
        #expect(applied.skipped.isEmpty)

        // Verify mcp-gateway.json has all 5 remote servers and zero literal secret bytes.
        let registryRaw = try String(contentsOf: MCPGatewayRegistry.file(paths: context.paths), encoding: .utf8)
        #expect(!registryRaw.contains("literal-secret-value"))
        let registry = MCPGatewayRegistry.load(paths: context.paths)
        #expect(Set(registry.keys) == Set(["stripe", "context7", "wai-company", "literal", "notion"]))
        #expect(registry["context7"]?.url == "https://mcp.context7.com/mcp")
        #expect(registry["context7"]?.bearerTokenEnvVar == "CONTEXT7_API_KEY")
        #expect(registry["wai-company"]?.disabledTools == ["meeting_create"])
        #expect(registry["wai-company"]?.timeoutMs == 120_000)
        #expect(registry["literal"]?.secretHeaderNames == ["X-Api-Key"])

        // Verify Claude routes all 5 remote servers through OpenAccs and keeps localtool direct stdio.
        let claude = try #require(MCPSetup.readClaude(context))
        for name in ["stripe", "context7", "wai-company", "literal", "notion"] {
            let entry = try #require(claude.servers[name] as? [String: Any])
            #expect(entry["url"] as? String == "http://127.0.0.1:49159/mcp/\(name)")
            #expect((entry["headersHelper"] as? String)?.contains("mcp-auth") == true)
            #expect(entry["headers"] == nil)
        }
        #expect((claude.servers["localtool"] as? [String: Any])?["command"] as? String == "my-local-mcp")

        // Verify Codex routes all 5 remote servers through OpenAccs and keeps disabled_tools.
        let codexText = try #require(home.read(".codex/config.toml"))
        let codex = try #require(TOMLFile(text: codexText))
        for name in ["stripe", "context7", "wai-company", "literal", "notion"] {
            let table = try #require(codex.mcpServers[name]?.table)
            #expect(table["url"] == .string("http://127.0.0.1:49159/mcp/\(name)"))
            #expect(table["http_headers_helper"]?.string?.contains("mcp-auth") == true)
        }
        #expect(codex.mcpServers["wai-company"]?.table?["disabled_tools"] == .array([.string("meeting_create")]))

        // Verify Antigravity enables Stripe and routes all 5 remote servers natively with X-OpenAccs-Token (no npx mcp-remote!).
        let agRaw = try #require(home.read(".gemini/config/mcp_config.json"))
        #expect(!agRaw.contains("mcp-remote"))
        #expect(!agRaw.contains("literal-secret-value"))
        let agObj = try #require(JSONSerialization.jsonObject(with: Data(agRaw.utf8)) as? [String: Any])
        let agServers = try #require(agObj["mcpServers"] as? [String: [String: Any]])
        for name in ["stripe", "context7", "wai-company", "literal", "notion"] {
            #expect(agServers[name]?["serverUrl"] as? String == "http://127.0.0.1:49159/mcp/\(name)")
            #expect((agServers[name]?["headers"] as? [String: String])?[MCPGatewayState.tokenHeader] == state.token)
            #expect(agServers[name]?["disabled"] == nil)
        }
        #expect(agServers["wai-company"]?["disabledTools"] as? [String] == ["meeting_create"])

        // Second scan has zero MCP or Antigravity changes left!
        let rescan = OneSetup.scan(context)
        #expect(rescan.first { $0.area == .mcp }?.changes.isEmpty == true)
        #expect(rescan.first { $0.area == .antigravity }?.changes.filter { $0.id == "antigravity.mcp" }.isEmpty == true)

        // Undo restores everything cleanly.
        for entry in applied.applied.reversed() { try applier.undo(entry.id) }
        #expect(MCPSetup.readClaude(context)?.servers["stripe"].flatMap { ($0 as? [String: Any])?["url"] as? String } == "https://mcp.stripe.com")
    }
}

private func gatewayClaudeCLI(_ home: SetupHome) -> @Sendable ([String]) -> (status: Int32, output: String)? {
    { argv in
        guard argv.prefix(2) == ["claude", "mcp"], let sub = argv.dropFirst(2).first else { return nil }
        let file = home.url.appending(path: ".claude.json")
        var doc = ((try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        var servers = (doc["mcpServers"] as? [String: Any]) ?? [:]
        if sub == "add-json", argv.count >= 7 {
            let name = argv[5], raw = argv[6]
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) else { return (1, "bad json") }
            servers[name] = parsed
        } else if sub == "remove", argv.count >= 6 {
            servers.removeValue(forKey: argv[5])
        } else {
            return (1, "unsupported")
        }
        doc["mcpServers"] = servers
        if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file)
        }
        return (0, "")
    }
}

// MARK: Test Helpers

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private func makeNoRedirectSession() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    return URLSession(configuration: cfg, delegate: NoRedirectSessionDelegate(), delegateQueue: nil)
}

/// Minimal local mock upstream OAuth 2.1 + Streamable HTTP MCP server for end-to-end tests.
private final class MockUpstreamMCPServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mock-upstream-mcp")
    private var port: UInt16 = 0
    private var validAccessToken = "up_access_1"
    private var validRefreshToken = "up_refresh_1"
    private var _refreshCount = 0
    var expectedStaticBearer: String?

    var refreshCount: Int { lock.withLock { _refreshCount } }
    func resetRefreshCount() { lock.withLock { _refreshCount = 0 } }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        return try await withCheckedThrowingContinuation { cont in
            l.stateUpdateHandler = { [weak self] st in
                if case .ready = st, let p = l.port?.rawValue {
                    self?.lock.withLock { self?.listener = l; self?.port = p }
                    cont.resume(returning: p)
                } else if case .failed(let e) = st {
                    cont.resume(throwing: e)
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.start(queue: queue)
        }
    }

    func stop() {
        lock.withLock { listener?.cancel(); listener = nil }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        readAll(conn, buffer: Data()) { [weak self] raw in
            guard let self, let raw else { conn.cancel(); return }
            let reply = self.respond(to: raw)
            conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    private func readAll(_ conn: NWConnection, buffer: Data, done: @escaping @Sendable (Data?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, _ in
            var next = buffer
            if let data { next.append(data) }
            if let sep = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: next[..<sep.lowerBound], as: UTF8.self)
                let cl = head.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                if next.count - sep.upperBound >= cl {
                    done(next)
                    return
                }
            }
            if isComplete { done(next.isEmpty ? nil : next); return }
            self.readAll(conn, buffer: next, done: done)
        }
    }

    private func respond(to raw: Data) -> Data {
        guard let sep = raw.range(of: Data("\r\n\r\n".utf8)) else { return http(400, "application/json", "{}") }
        let head = String(decoding: raw[..<sep.lowerBound], as: UTF8.self)
        let body = Data(raw[sep.upperBound...])
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return http(400, "application/json", "{}") }
        let method = String(parts[0])
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let c = l.firstIndex(of: ":") {
                headers[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let comps = URLComponents(string: "http://127.0.0.1" + target)
        let path = comps?.path ?? target
        let p = lock.withLock { port }
        let base = "http://127.0.0.1:\(p)"

        if path == "/.well-known/oauth-protected-resource/mcp" || path == "/.well-known/oauth-protected-resource" {
            return http(200, "application/json", #"{"resource":"\#(base)/mcp","authorization_servers":["\#(base)"],"scopes_supported":["mcp"]}"#)
        }
        if path == "/.well-known/oauth-authorization-server" {
            return http(200, "application/json", #"{"issuer":"\#(base)","authorization_endpoint":"\#(base)/oauth/authorize","token_endpoint":"\#(base)/oauth/token","registration_endpoint":"\#(base)/oauth/register","token_endpoint_auth_methods_supported":["none"]}"#)
        }
        if path == "/oauth/register" && method == "POST" {
            return http(201, "application/json", #"{"client_id":"up_client_1"}"#)
        }
        if path == "/oauth/authorize" && method == "GET" {
            let redirect = comps?.queryItems?.first(where: { $0.name == "redirect_uri" })?.value ?? ""
            let state = comps?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return Data("HTTP/1.1 302 Found\r\nLocation: \(redirect)?code=up_code_1&state=\(state)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        if path == "/oauth/token" && method == "POST" {
            let formText = String(decoding: body, as: UTF8.self)
            if formText.contains("grant_type=refresh_token") {
                // Slow slightly so concurrent callers overlap and prove refresh lock deduplicates them.
                Thread.sleep(forTimeInterval: 0.08)
                let (newAccess, newRefresh): (String, String) = lock.withLock {
                    _refreshCount += 1
                    validAccessToken = "up_access_\(_refreshCount + 1)"
                    validRefreshToken = "up_refresh_\(_refreshCount + 1)"
                    return (validAccessToken, validRefreshToken)
                }
                return http(200, "application/json", #"{"access_token":"\#(newAccess)","refresh_token":"\#(newRefresh)","expires_in":3600,"token_type":"Bearer"}"#)
            }
            let (acc, ref) = lock.withLock { (validAccessToken, validRefreshToken) }
            return http(200, "application/json", #"{"access_token":"\#(acc)","refresh_token":"\#(ref)","expires_in":3600,"token_type":"Bearer"}"#)
        }
        if path == "/mcp" && method == "POST" {
            let expected = expectedStaticBearer ?? lock.withLock { validAccessToken }
            guard headers["authorization"] == "Bearer \(expected)" else {
                return Data("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource/mcp\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            let rpc = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let rpcMethod = rpc["method"] as? String ?? ""
            let id = rpc["id"] ?? 1
            if rpcMethod == "tools/list" {
                let json = #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"list_charges"},{"name":"dangerous_delete"}]}}"#
                return http(200, "application/json", json, extra: "Mcp-Session-Id: up-sess-42\r\n")
            }
            if rpcMethod == "stream_test" {
                let sse = "data: {\"event\":\"chunk1\"}\n\ndata: {\"event\":\"chunk2\"}\n\n"
                return http(200, "text/event-stream", sse, extra: "Mcp-Session-Id: up-sess-42\r\n")
            }
            return http(200, "application/json", #"{"jsonrpc":"2.0","id":\#(id),"result":{"ok":true}}"#, extra: "Mcp-Session-Id: up-sess-42\r\n")
        }
        return http(404, "application/json", #"{"error":"not_found"}"#)
    }

    private func http(_ status: Int, _ contentType: String, _ body: String, extra: String = "") -> Data {
        let data = Data(body.utf8)
        return Data("HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\n\(extra)Content-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data
    }
}
