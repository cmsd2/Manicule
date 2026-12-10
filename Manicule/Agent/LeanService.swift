import CryptoKit
import Foundation

// MARK: Credentials and signing

/// AWS credentials that may invoke a Lean deployment. Long-lived keys have no session token; temporary ones, as a Cognito
/// identity pool will hand out, have one and an expiry.
struct AWSCredentials: Sendable, Hashable {
    let accessKeyID: String
    let secretAccessKey: String
    var sessionToken: String?
}

/// AWS Signature Version 4, for the one kind of request the Lean service takes: a POST of a JSON body with no query.
enum SigV4 {
    /// The headers that sign a POST of `body` to `url`: x-amz-date, x-amz-security-token with temporary credentials, and
    /// Authorization. The request must also carry `Content-Type: application/json`, which is signed.
    static func headers(url: URL, body: Data, credentials: AWSCredentials, region: String, service: String,
                        date: Date) -> [String: String] {
        let stamp = timestamp(date), day = String(stamp.prefix(8))
        var canonical: [(String, String)] = [("content-type", "application/json"), ("host", host(of: url)), ("x-amz-date", stamp)]
        if let token = credentials.sessionToken { canonical.append(("x-amz-security-token", token)) }
        canonical.sort { $0.0 < $1.0 }
        let signedHeaders = canonical.map(\.0).joined(separator: ";")
        let path = url.path(percentEncoded: true)
        let request = ["POST", path.isEmpty ? "/" : path, url.query(percentEncoded: true) ?? "",
                       canonical.map { "\($0.0):\($0.1.trimmingCharacters(in: .whitespaces))\n" }.joined(),
                       signedHeaders, hex(SHA256.hash(data: body))].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let toSign = ["AWS4-HMAC-SHA256", stamp, scope, hex(SHA256.hash(data: Data(request.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data("AWS4\(credentials.secretAccessKey)".utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)))
        }
        let signature = hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: key))
        var headers = ["x-amz-date": stamp,
                       "Authorization": "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"]
        if let token = credentials.sessionToken { headers["x-amz-security-token"] = token }
        return headers
    }

    /// The host as signed: with the port only when the URL names one.
    static func host(of url: URL) -> String {
        let host = url.host(percentEncoded: true) ?? ""
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// `YYYYMMDD'T'HHMMSS'Z'` in UTC.
    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    private static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: Results

/// One of Lean's messages about the checked code. Lines count from 1 and columns from 0.
struct LeanMessage: Sendable, Hashable {
    let severity: String
    let line: Int?
    let column: Int?
    let text: String

    init(_ value: JSONValue) {
        severity = value["severity"]?.stringValue ?? "error"
        line = value["line"]?.intValue
        column = value["column"]?.intValue
        text = value["text"]?.stringValue ?? ""
    }

    var isError: Bool { severity == "error" }
}

/// A `sorry` in the checked code, with the goal Lean couldn't close there.
struct LeanSorry: Sendable, Hashable {
    let line: Int?
    let column: Int?
    let goal: String

    init(_ value: JSONValue) {
        line = value["line"]?.intValue
        column = value["column"]?.intValue
        goal = value["goal"]?.stringValue ?? ""
    }
}

/// What `lean_check` found. `ok` is Lean's verdict on errors alone: warnings and sorries leave it true.
struct LeanCheck: Sendable, Hashable {
    let ok: Bool
    let messages: [LeanMessage]
    let sorries: [LeanSorry]
    let elapsed: Double
    let timedOut: Bool
    let truncated: Bool

    init?(_ value: JSONValue) {
        guard let ok = value["ok"]?.boolValue else { return nil }
        self.ok = ok
        messages = value["messages"]?.arrayValue?.map(LeanMessage.init) ?? []
        sorries = value["sorries"]?.arrayValue?.map(LeanSorry.init) ?? []
        elapsed = value["elapsed_s"]?.doubleValue ?? 0
        timedOut = value["timed_out"]?.boolValue ?? false
        truncated = value["truncated"]?.boolValue ?? false
    }

    /// Whether the code compiled with nothing left open: the only result to call checked.
    var isClean: Bool { ok && sorries.isEmpty && !timedOut }
}

/// What `lean_verify` found: whether `proof` proves `statement` with no sorry and only the standard axioms.
struct LeanVerification: Sendable, Hashable {
    let verified: Bool
    /// verified, errors, incomplete, axioms, forbidden, timeout or lean_failed.
    let reason: String
    let detail: String
    let axioms: [String]
    let messages: [LeanMessage]
    let sorries: [LeanSorry]
    let elapsed: Double

    init?(_ value: JSONValue) {
        guard let verified = value["verified"]?.boolValue else { return nil }
        self.verified = verified
        reason = value["reason"]?.stringValue ?? (verified ? "verified" : "errors")
        detail = value["detail"]?.stringValue ?? ""
        axioms = value["axioms"]?.arrayValue?.compactMap(\.stringValue) ?? []
        messages = value["messages"]?.arrayValue?.map(LeanMessage.init) ?? []
        sorries = value["sorries"]?.arrayValue?.map(LeanSorry.init) ?? []
        elapsed = value["elapsed_s"]?.doubleValue ?? 0
    }
}

/// Whether the service is ready, as `lean_status` reports it.
struct LeanStatus: Sendable, Hashable {
    enum State: String, Sendable { case stopped, starting, stopping, installing, ready, failed, unknown }
    let state: State
    let detail: String?

    init(_ value: JSONValue) {
        state = value["state"]?.stringValue.flatMap(State.init(rawValue:)) ?? .unknown
        detail = value["detail"]?.stringValue
    }
}

/// Why a call to the Lean service didn't give a result. A check that ran is never one of these, however wrong the code.
enum LeanError: LocalizedError, Equatable {
    /// No endpoint or no credentials in Settings.
    case notConfigured
    /// AWS refused the signature: wrong or expired keys, a policy without invoke, or the device's clock is off.
    case refused(String)
    /// The service couldn't run the check. `state` is installing, timeout, starting or failed, or nil.
    case service(String, state: String?)
    /// The network or AWS failed, or the reply made no sense.
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: String(localized: "Lean isn't set up. Add the service's address and access key in Settings › Lean.")
        case .refused(let why): String(localized: "AWS refused the request to Lean: \(why)")
        case .service(let why, _): why
        case .unavailable(let why): String(localized: "Lean couldn't be reached: \(why)")
        }
    }

    /// Worth asking again in a few seconds: the service is still starting.
    var isStarting: Bool {
        if case .service(_, let state) = self { return state == "starting" || state == "timeout" }
        return false
    }
}

// MARK: The client

/// Calls a manicule-cloud Lean deployment: MCP tool calls, one JSON-RPC message per signed POST. The service is
/// stateless, so there is no session to set up. See manicule-cloud's docs/api.md.
struct LeanClient: Sendable {
    let endpoint: URL
    let region: String
    let credentials: @Sendable () async throws -> AWSCredentials
    var session: URLSession = .shared
    /// A check can wait 90 s for the service to start and then run for 60 s.
    var timeout: TimeInterval = 130
    /// How long to wait before asking again while the service is starting.
    var startingPause: Duration = .seconds(5)

    /// Asks for the service's state; with `start`, also starts a stopped service, without waiting for it.
    func status(start: Bool = true) async throws -> LeanStatus {
        LeanStatus(try await call("lean_status", ["start": .bool(start)]))
    }

    /// Checks Lean code against the service's fixed imports. `attempts` covers a service still starting.
    func check(_ code: String, fullMathlib: Bool = false, attempts: Int = 2) async throws -> LeanCheck {
        let result = try await call("lean_check", ["code": .string(code), "full_mathlib": .bool(fullMathlib)], attempts: attempts)
        guard let check = LeanCheck(result) else { throw LeanError.unavailable(String(localized: "The reply wasn't a check result.")) }
        return check
    }

    /// Checks that `proof` proves `statement`.
    func verify(statement: String, proof: String, fullMathlib: Bool = false, attempts: Int = 2) async throws -> LeanVerification {
        let result = try await call("lean_verify", ["statement": .string(statement), "proof": .string(proof),
                                                    "full_mathlib": .bool(fullMathlib)], attempts: attempts)
        guard let verification = LeanVerification(result) else {
            throw LeanError.unavailable(String(localized: "The reply wasn't a verification result."))
        }
        return verification
    }

    /// Calls a tool and gives its structured result, asking again after a pause while the service says it is starting.
    func call(_ tool: String, _ arguments: [String: JSONValue], attempts: Int = 1) async throws -> JSONValue {
        var attempt = 1
        while true {
            do {
                return try await callOnce(tool, arguments)
            } catch let error as LeanError where error.isStarting && attempt < attempts {
                attempt += 1
                try await Task.sleep(for: startingPause)
            }
        }
    }

    private func callOnce(_ tool: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        let reply = try await send(method: "tools/call", params: ["name": .string(tool), "arguments": .object(arguments)])
        return try Self.toolResult(reply)
    }

    /// One JSON-RPC request, signed, and its `result`.
    func send(method: String, params: [String: JSONValue]) async throws -> JSONValue {
        let body = try JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string(method),
                                         "params": .object(params)]).serialized(pretty: false)
        let keys: AWSCredentials
        do { keys = try await credentials() } catch { throw LeanError.notConfigured }
        var request = URLRequest(url: endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (field, value) in SigV4.headers(url: endpoint, body: body, credentials: keys, region: region, service: "lambda", date: .now) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LeanError.unavailable(error.localizedDescription)
        }
        return try Self.rpcResult(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The `result` of a JSON-RPC reply, or the error the HTTP status or the reply carries.
    static func rpcResult(_ data: Data, status: Int) throws -> JSONValue {
        let reply = try? JSONValue.parse(data)
        if status == 403 || status == 401 {
            let said = reply?["message"]?.stringValue ?? reply?["Message"]?.stringValue ?? "HTTP \(status)"
            let message = said.hasSuffix(".") ? String(said.dropLast()) : said
            let clock = ["Signature expired", "earlier than", "later than"].contains { message.contains($0) }
            throw LeanError.refused(clock ? String(localized: "this device's clock is off. Set it automatically and try again.")
                                          : String(localized: "check the access key in Settings › Lean (\(message))."))
        }
        guard (200..<300).contains(status), let reply else {
            let text = String(data: data.prefix(300), encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)"
            throw LeanError.unavailable(text)
        }
        if let error = reply["error"] {
            throw LeanError.unavailable(String(localized: "the service refused the request (\(error["message"]?.stringValue ?? "error \(error["code"]?.intValue ?? 0)")."))
        }
        guard let result = reply["result"] else { throw LeanError.unavailable(String(localized: "The reply had no result.")) }
        return result
    }

    /// The structured content of an MCP tool result, or the service error it reports.
    static func toolResult(_ result: JSONValue) throws -> JSONValue {
        let content = result["structuredContent"]
            ?? result["content"]?.arrayValue?.first?["text"]?.stringValue.flatMap { try? JSONValue.parse(Data($0.utf8)) }
        guard let content else { throw LeanError.unavailable(String(localized: "The reply had no result.")) }
        if result["isError"]?.boolValue == true {
            let error = content["error"]?.stringValue ?? String(localized: "Lean couldn't run the check.")
            let detail = content["detail"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            throw LeanError.service(detail.map { "\(error) (\($0))" } ?? error, state: content["state"]?.stringValue)
        }
        return content
    }
}

// MARK: Names Lean didn't know

extension LeanClient {
    /// The names Lean didn't recognise: unknown identifiers and constants, and a lower-case name Lean took for a variable
    /// because nothing by that name exists, as `irrational` for `Irrational`.
    static func unknownNames(in check: LeanCheck) -> [String] {
        var names: [String] = []
        for message in check.messages where message.isError {
            let text = message.text
            for pattern in [#"[Uu]nknown (?:identifier|constant|namespace) [`'‘]([^`'’\s]+)[`'’]"#,
                            #"Function expected at\s+([A-Za-z_][A-Za-z0-9_.']*)\s+but this term has type\s+\?m"#] {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text) else { continue }
                let name = String(text[range])
                if !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    /// What to search Mathlib for to find a name like `name`: the longest parts of its last component.
    static func fragments(of name: String) -> [String] {
        let last = name.split(separator: ".").last.map(String.init) ?? name
        var parts: [String] = []
        for part in last.lowercased().split(separator: "_").map(String.init) where !parts.contains(part) { parts.append(part) }
        let useful = parts.filter { $0.count >= 3 }
        return Array((useful.isEmpty ? parts : useful).sorted { $0.count > $1.count }.prefix(3))
    }

    /// Mathlib names, with their statements, that might be what the code meant where Lean didn't know a name. Empty when
    /// every name was known.
    func suggestions(for check: LeanCheck, limit: Int = 8) async -> [String] {
        let names = Array(Self.unknownNames(in: check).prefix(3))
        guard !names.isEmpty, let found = try? await findNames(names.map(Self.fragments(of:)), limit: limit) else { return [] }
        return zip(names, found.hits).flatMap { name, hits in hits.map { "for \(name): \(String($0.prefix(300)))" } }
    }

    /// For each query, the Mathlib names containing all its fragments, as "name : statement", shortest first. The
    /// service's index answers in a fraction of a second; a deployment without one, or whose index is still building or
    /// failed, is asked through a Lean program that takes several seconds. `indexed` says which answered.
    func findNames(_ queries: [[String]], limit: Int = 25) async throws -> (hits: [[String]], indexed: Bool) {
        let found = try await search(queries, statement: nil, limit: limit)
        return (found.perQuery, found.indexed)
    }

    /// What a search found: lemmas for each list of name fragments, and, for a statement, one list ranked by name and
    /// meaning together. Each entry is "name : statement".
    struct SearchResult: Sendable, Equatable {
        var perQuery: [[String]]
        var matches: [Match] = []
        /// The service's index answered, rather than a Lean program.
        var indexed: Bool
        /// Why the statement wasn't searched by meaning, when it wasn't.
        var note: String?

        struct Match: Sendable, Equatable {
            var name: String
            var statement: String
            /// How close the statement is in meaning, 0 to 1; nil for a lemma found by name alone.
            var score: Double?
            var line: String { "\(name) : \(statement)" }
        }
    }

    /// Searches Mathlib by name fragments, by a Lean statement of what the lemma says, or both. The statement needs the
    /// service's semantic search, which a deployment has only when its owner set an OpenAI key; without it, names are
    /// searched alone and `note` says so.
    func search(_ queries: [[String]], statement: String?, limit: Int = 25) async throws -> SearchResult {
        let statement = statement.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) }.flatMap { $0.isEmpty ? nil : $0 }
        let indexable = queries.count <= 10 && queries.allSatisfy { $0.allSatisfy { (1...64).contains($0.count) } }
        if indexable, !queries.isEmpty || statement != nil {
            do {
                return try await askIndex(queries, statement: statement, limit: limit)
            } catch LeanError.refused(let why) {
                throw LeanError.refused(why)
            } catch LeanError.service(let why, state: .none) where statement != nil && why.localizedCaseInsensitiveContains("semantic") {
                // No OpenAI key on this deployment: names alone, if there are any.
                guard !queries.isEmpty else { throw LeanError.unavailable(why) }
                var names = try await askIndex(queries, statement: nil, limit: limit)
                names.note = String(localized: "Searching by statement isn't set up on this server, so only names were searched.")
                return names
            } catch {
                // No such tool on an older deployment, or the index is building or failed: Lean answers names.
            }
        }
        guard !queries.isEmpty else {
            throw LeanError.unavailable(String(localized: "Searching by statement needs the server's search index, which isn't available now. Search by name fragments, or use exact? in the step."))
        }
        guard let program = LeanProver.searchProgram(queries: queries, limit: limit) else {
            throw LeanError.unavailable(String(localized: "Those names can't be searched for."))
        }
        let result = try await check(program, attempts: 3)
        guard result.ok else {
            throw LeanError.unavailable(result.messages.first(where: \.isError)?.text ?? String(localized: "The search failed."))
        }
        return SearchResult(perQuery: LeanProver.searchHits(result, queries: queries.count), indexed: false,
                            note: statement == nil ? nil : String(localized: "The search index isn't available now, so only names were searched."))
    }

    /// Name searches and statement searches in one call to the index, which embeds every statement in one request. Each
    /// statement may bring name fragments of its own: what both find comes first. Throws when the index can't answer this
    /// way (an older deployment, one without semantic search, or one still building), for the caller to search apart.
    func search(names: [[String]], statements entries: [(fragments: [String]?, statement: String)], limit: Int = 25)
        async throws -> (names: [[String]], statements: [SearchResult]) {
        let own = entries.compactMap(\.fragments)
        let queries = names + own
        let statements = entries.map { String($0.statement.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) }
        guard !statements.isEmpty, statements.count <= 10, statements.allSatisfy({ !$0.isEmpty }), queries.count <= 10,
              queries.allSatisfy({ $0.allSatisfy { (1...64).contains($0.count) } }) else {
            throw LeanError.unavailable(String(localized: "That batch is too large for one search."))
        }
        var arguments: [String: JSONValue] = ["limit": .number(Double(min(max(limit, 1), 100))),
                                              "statements": .array(statements.map(JSONValue.string))]
        if !queries.isEmpty { arguments["queries"] = .array(queries.map { .array($0.map(JSONValue.string)) }) }
        let result = try await call("lean_search", arguments)
        let lists = (result["results"]?.arrayValue ?? []).map { ($0.arrayValue ?? []).compactMap(\.stringValue) }
        let perStatement = result["matches_by_statement"]?.arrayValue ?? []
        guard lists.count == queries.count, perStatement.count == statements.count else {
            throw LeanError.unavailable(String(localized: "The search index gave an unexpected answer."))
        }
        let note = Self.semanticNote(result)
        var ownIndex = names.count
        let found = entries.enumerated().map { index, entry -> SearchResult in
            var semantic = (perStatement[index].arrayValue ?? []).compactMap { match -> SearchResult.Match? in
                guard let name = match["name"]?.stringValue,
                      match["found_by"]?.arrayValue?.contains(.string("semantic")) ?? true else { return nil }
                return SearchResult.Match(name: name, statement: match["statement"]?.stringValue ?? "", score: match["score"]?.doubleValue)
            }
            guard entry.fragments != nil else { return SearchResult(perQuery: [], matches: semantic, indexed: true, note: note) }
            let byName = lists[ownIndex].map { line -> SearchResult.Match in
                let parts = line.components(separatedBy: " : ")
                return SearchResult.Match(name: parts[0], statement: parts.dropFirst().joined(separator: " : "), score: nil)
            }
            ownIndex += 1
            // What both find first, in meaning's order; then the rest by meaning; then the rest by name.
            let named = Set(byName.map(\.name))
            semantic = semantic.filter { named.contains($0.name) } + semantic.filter { !named.contains($0.name) }
            let seen = Set(semantic.map(\.name))
            return SearchResult(perQuery: [lists[ownIndex - 1]], matches: Array((semantic + byName.filter { !seen.contains($0.name) }).prefix(limit)),
                                indexed: true, note: note)
        }
        return (Array(lists.prefix(names.count)), found)
    }

    /// What the prover should know about a statement search's results: that meaning wasn't searched, and why, or that only
    /// part of Mathlib is indexed by meaning yet, so a short list doesn't mean Mathlib has nothing.
    static func semanticNote(_ result: JSONValue) -> String? {
        if let error = result["semantic_error"]?.stringValue {
            return String(localized: "Searching by statement didn't run (\(error)), so only names were searched.")
        }
        if let coverage = result["semantic_coverage"]?.doubleValue, coverage < 1 {
            return String(localized: "Searching by statement covers \(Int((coverage * 100).rounded(.down)))% of Mathlib so far, so a lemma may be missing from these results.")
        }
        return nil
    }

    private func askIndex(_ queries: [[String]], statement: String?, limit: Int) async throws -> SearchResult {
        var arguments: [String: JSONValue] = ["limit": .number(Double(min(max(limit, 1), 100)))]
        if !queries.isEmpty { arguments["queries"] = .array(queries.map { .array($0.map(JSONValue.string)) }) }
        if let statement { arguments["query"] = .string(statement) }
        let result = try await call("lean_search", arguments)
        let lists = result["results"]?.arrayValue ?? []
        guard queries.isEmpty || lists.count == queries.count else {
            throw LeanError.unavailable(String(localized: "The search index gave an unexpected answer."))
        }
        let matches = (result["matches"]?.arrayValue ?? []).compactMap { match -> SearchResult.Match? in
            guard let name = match["name"]?.stringValue else { return nil }
            return SearchResult.Match(name: name, statement: match["statement"]?.stringValue ?? "", score: match["score"]?.doubleValue)
        }
        return SearchResult(perQuery: lists.map { ($0.arrayValue ?? []).compactMap(\.stringValue) }, matches: matches, indexed: true,
                            note: Self.semanticNote(result))
    }
}

// MARK: Settings

/// Where the Lean service is and the keys that reach it, as set in Settings › Lean. The address and region aren't secret;
/// the keys live in this device's keychain.
enum LeanSettings {
    static let endpointKey = "lean.endpoint"
    static let accessKeyAccount = "lean-access-key-id"
    static let secretKeyAccount = "lean-secret-access-key"
    static let sessionTokenAccount = "lean-session-token"

    static var endpointText: String { UserDefaults.standard.string(forKey: endpointKey) ?? "" }

    /// The endpoint and its region, when the address is a Lambda function URL: `https://<id>.lambda-url.<region>.on.aws/`.
    static func endpoint(_ text: String) -> (url: URL, region: String)? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https",
              url.query == nil, let host = url.host(), let region = region(ofHost: host) else { return nil }
        return (url, region)
    }

    static func region(ofHost host: String) -> String? {
        let parts = host.lowercased().split(separator: ".")
        guard parts.count == 5, parts[1] == "lambda-url", parts[3] == "on", parts[4] == "aws", !parts[2].isEmpty else { return nil }
        return String(parts[2])
    }

    static var savedCredentials: AWSCredentials? {
        guard let id = AIKeys.read(account: accessKeyAccount), let secret = AIKeys.read(account: secretKeyAccount) else { return nil }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: AIKeys.read(account: sessionTokenAccount))
    }

    static var isConfigured: Bool { endpoint(endpointText) != nil && savedCredentials != nil }

    /// A client for the configured service, or nil until both the address and the keys are set.
    static func client() -> LeanClient? {
        guard let (url, region) = endpoint(endpointText), savedCredentials != nil else { return nil }
        return LeanClient(endpoint: url, region: region) {
            guard let saved = savedCredentials else { throw LeanError.notConfigured }
            return saved
        }
    }
}

// MARK: Maxima

/// What maxima_evaluate gives for the last cell it ran: the cell that failed, when one did.
struct MaximaResult: Sendable, Equatable {
    let id: String
    let ok: Bool
    /// The value in Maxima's one-line form.
    let text: String
    let latex: String?
    /// What the cells printed, when that differs from the value.
    let output: String?
    let error: String?
    /// {"svg": …} from plot2d or {"plotly": {…}} from ax-plots.
    let plot: JSONValue?
    /// Why a plot was left out, such as being over 2 MB.
    let plotError: String?

    init?(_ value: JSONValue) {
        guard let id = value["id"]?.stringValue, let ok = value["ok"]?.boolValue else { return nil }
        self.id = id
        self.ok = ok
        text = value["text"]?.stringValue ?? ""
        latex = value["latex"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        output = value["output"]?.stringValue
        error = value["error"]?.stringValue
        plot = value["plot"]
        plotError = value["plot_error"]?.stringValue
    }
}

extension LeanClient {
    /// Runs Maxima cells on the service, from a fresh Maxima, and gives the last cell's result, or the first that failed.
    /// The service keeps recent runs, so cells that begin with an earlier call's run only the new ones.
    func evaluate(_ cells: [(id: String, code: String)]) async throws -> MaximaResult {
        let arguments: [String: JSONValue] = ["cells": .array(cells.map { .object(["id": .string($0.id), "code": .string($0.code)]) })]
        // One attempt: the service already waits up to 90 s for Maxima to start, and a voice turn can't wait longer.
        guard let result = MaximaResult(try await call("maxima_evaluate", arguments)) else {
            throw LeanError.unavailable(String(localized: "Maxima gave an unexpected answer."))
        }
        return result
    }
}
