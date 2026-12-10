import XCTest
@testable import Manicule

/// Answers every request from `handler`, and keeps the requests it saw.
final class LeanStubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String))?
    nonisolated(unsafe) static var seen: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request)
        let (status, body) = Self.handler?(request) ?? (500, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class LeanServiceTests: XCTestCase {
    private let keys = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
    private let url = URL(string: "https://abc123.lambda-url.eu-west-1.on.aws/")!
    private let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
    private let date = Date(timeIntervalSince1970: 1_765_000_000)

    // MARK: Signing

    /// The expected signatures come from botocore's SigV4Auth signing the same request at the same time.
    func testSigningMatchesBotocore() {
        let headers = SigV4.headers(url: url, body: body, credentials: keys, region: "eu-west-1", service: "lambda", date: date)
        XCTAssertEqual(headers["x-amz-date"], "20251206T054640Z")
        XCTAssertNil(headers["x-amz-security-token"])
        XCTAssertEqual(headers["Authorization"], "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20251206/eu-west-1/lambda/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=3e735aecb8a7a2dcac04c9c747c5b889f53f3b45f58578bd18304a367b32bc7f")
    }

    func testTemporaryCredentialsSignTheirSessionToken() {
        var temporary = keys
        temporary.sessionToken = "TOKEN123"
        let headers = SigV4.headers(url: url, body: body, credentials: temporary, region: "eu-west-1", service: "lambda", date: date)
        XCTAssertEqual(headers["x-amz-security-token"], "TOKEN123")
        XCTAssertEqual(headers["Authorization"], "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20251206/eu-west-1/lambda/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, Signature=4bddbefc841fab38b9af987fd86a16772f3b58d438045b38d7421f60ee351e34")
    }

    func testTheTimestampIsUTCWithoutSeparators() {
        XCTAssertEqual(SigV4.timestamp(Date(timeIntervalSince1970: 0)), "19700101T000000Z")
        XCTAssertEqual(SigV4.timestamp(Date(timeIntervalSince1970: 1_798_761_599)), "20261231T235959Z")
    }

    // MARK: Settings

    func testTheRegionComesFromAFunctionURL() {
        XCTAssertEqual(LeanSettings.endpoint(" https://abc123.lambda-url.us-east-2.on.aws/ ")?.region, "us-east-2")
        XCTAssertNil(LeanSettings.endpoint("http://abc123.lambda-url.us-east-2.on.aws/"), "plain HTTP")
        XCTAssertNil(LeanSettings.endpoint("https://example.com/"), "not a function URL")
        XCTAssertNil(LeanSettings.endpoint("https://abc123.lambda-url.us-east-2.on.aws/?x=1"), "a query isn't signed")
        XCTAssertNil(LeanSettings.endpoint(""))
    }

    // MARK: Replies

    func testAClockProblemIsNamed() {
        let body = Data(#"{"message":"Signature expired: 20251206T054640Z is now earlier than 20251206T060000Z"}"#.utf8)
        XCTAssertThrowsError(try LeanClient.rpcResult(body, status: 403)) { error in
            guard case .refused(let why) = error as? LeanError else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("clock"), why)
        }
    }

    func testARefusedKeyPointsToSettings() {
        let body = Data(#"{"Message":"Forbidden. For troubleshooting Function URL authorization issues, see: https://docs.aws.amazon.com/lambda/latest/dg/urls-auth.html"}"#.utf8)
        XCTAssertThrowsError(try LeanClient.rpcResult(body, status: 403)) { error in
            guard case .refused(let why) = error as? LeanError else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("Settings › Lean"), why)
        }
    }

    func testServerFailuresAndRPCErrorsMeanUnavailable() {
        XCTAssertThrowsError(try LeanClient.rpcResult(Data("Internal Server Error".utf8), status: 502)) { error in
            XCTAssertEqual(error as? LeanError, .unavailable("Internal Server Error"))
        }
        let rpc = Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unknown tool"}}"#.utf8)
        XCTAssertThrowsError(try LeanClient.rpcResult(rpc, status: 200)) { error in
            guard case .unavailable(let why) = error as? LeanError else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("Unknown tool"), why)
        }
    }

    func testAServiceErrorCarriesItsState() {
        let result: JSONValue = .object(["isError": .bool(true), "structuredContent": .object([
            "error": .string("Lean is still starting."), "state": .string("timeout")])])
        XCTAssertThrowsError(try LeanClient.toolResult(result)) { error in
            XCTAssertEqual(error as? LeanError, .service("Lean is still starting.", state: "timeout"))
            XCTAssertTrue((error as? LeanError)?.isStarting == true)
        }
        XCTAssertFalse(LeanError.service("Broken", state: "failed").isStarting)
    }

    func testAServiceErrorCarriesTheServersReason() {
        let result: JSONValue = .object(["isError": .bool(true), "structuredContent": .object([
            "error": .string("Lean failed."), "state": .string("failed"), "detail": .string("the import came back empty")])])
        XCTAssertThrowsError(try LeanClient.toolResult(result)) { error in
            XCTAssertEqual(error as? LeanError, .service("Lean failed. (the import came back empty)", state: "failed"))
        }
    }

    func testTheTextContentStandsInForStructuredContent() throws {
        let result: JSONValue = .object(["content": .array([.object(["type": .string("text"),
                                                                     "text": .string(#"{"state":"ready"}"#)])])])
        XCTAssertEqual(LeanStatus(try LeanClient.toolResult(result)).state, .ready)
    }

    // MARK: Results

    func testACheckWithASorryIsNotClean() throws {
        let value = try JSONValue.parse(Data("""
        {"ok": true, "messages": [{"severity": "warning", "line": 1, "column": 8, "text": "declaration uses 'sorry'"}],
         "sorries": [{"line": 1, "column": 30, "goal": "⊢ 1 + 1 = 2"}], "elapsed_s": 0.01}
        """.utf8))
        let check = try XCTUnwrap(LeanCheck(value))
        XCTAssertTrue(check.ok)
        XCTAssertFalse(check.isClean)
        XCTAssertEqual(check.sorries.first?.goal, "⊢ 1 + 1 = 2")
        XCTAssertEqual(check.messages.first?.line, 1)
        XCTAssertFalse(check.messages.first?.isError ?? true)
    }

    func testAnErrorFreeCheckIsClean() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(true), "messages": .array([]), "sorries": .array([]),
                                                     "elapsed_s": .number(0.2)])))
        XCTAssertTrue(check.isClean)
        XCTAssertNil(LeanCheck(.object(["state": .string("ready")])), "not a check result")
    }

    func testAVerificationListsItsAxioms() throws {
        let value = try JSONValue.parse(Data("""
        {"verified": false, "reason": "axioms", "detail": "The proof depends on Lean.ofReduceBool.",
         "axioms": ["propext", "Lean.ofReduceBool"], "messages": [], "sorries": [], "elapsed_s": 0.3}
        """.utf8))
        let verification = try XCTUnwrap(LeanVerification(value))
        XCTAssertFalse(verification.verified)
        XCTAssertEqual(verification.reason, "axioms")
        XCTAssertEqual(verification.axioms, ["propext", "Lean.ofReduceBool"])
    }

    func testAnUnknownStateIsKeptApart() {
        XCTAssertEqual(LeanStatus(.object(["state": .string("hibernating")])).state, .unknown)
        XCTAssertEqual(LeanStatus(.object(["state": .string("starting"), "detail": .string("Started the instance")])).detail,
                       "Started the instance")
    }

    // MARK: The client

    private func stubbedClient() -> LeanClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LeanStubProtocol.self]
        let keys = keys
        var client = LeanClient(endpoint: url, region: "eu-west-1") { keys }
        client.session = URLSession(configuration: configuration)
        client.startingPause = .milliseconds(10)
        return client
    }

    private static func toolReply(_ content: String, isError: Bool = false) -> String {
        #"{"jsonrpc":"2.0","id":1,"result":{"structuredContent":\#(content)\#(isError ? #","isError":true"# : "")}}"#
    }

    func testACheckIsASignedToolCall() async throws {
        LeanStubProtocol.seen = []
        LeanStubProtocol.handler = { _ in (200, Self.toolReply(#"{"ok":true,"messages":[],"sorries":[],"elapsed_s":0.1}"#)) }
        let check = try await stubbedClient().check("example : 2 + 2 = 4 := by norm_num")
        XCTAssertTrue(check.isClean)
        let request = try XCTUnwrap(LeanStubProtocol.seen.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/") == true)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "x-amz-date"))
    }

    func testACheckIsAskedAgainWhileLeanStarts() async throws {
        LeanStubProtocol.seen = []
        LeanStubProtocol.handler = { _ in
            LeanStubProtocol.seen.count == 1
                ? (200, Self.toolReply(#"{"error":"Lean is starting.","state":"starting"}"#, isError: true))
                : (200, Self.toolReply(#"{"ok":false,"messages":[{"severity":"error","line":1,"column":10,"text":"unsolved goals"}],"sorries":[],"elapsed_s":0.1}"#))
        }
        let check = try await stubbedClient().check("example : 1 = 2 := by simp")
        XCTAssertEqual(LeanStubProtocol.seen.count, 2)
        XCTAssertFalse(check.ok)
        XCTAssertEqual(check.messages.first?.text, "unsolved goals")
    }

    func testABrokenServiceIsNotAskedAgain() async {
        LeanStubProtocol.seen = []
        LeanStubProtocol.handler = { _ in (200, Self.toolReply(#"{"error":"Lean is broken.","state":"failed"}"#, isError: true)) }
        do {
            _ = try await stubbedClient().check("example : True := trivial", attempts: 3)
            XCTFail("A failed service gave a result")
        } catch {
            XCTAssertEqual(error as? LeanError, .service("Lean is broken.", state: "failed"))
        }
        XCTAssertEqual(LeanStubProtocol.seen.count, 1)
    }

    // MARK: Sound held while connecting

    func testSoundHeardWhileConnectingIsKeptInOrderUpToALimit() {
        var held = HeldAudio()
        held.limit = 10
        held.append(Data([1, 2, 3, 4]))
        held.append(Data([5, 6, 7, 8]))
        XCTAssertEqual(held.bytes, 8)
        held.append(Data([9, 10, 11, 12]))
        XCTAssertEqual(held.chunks, [Data([5, 6, 7, 8]), Data([9, 10, 11, 12])], "the oldest goes first")
        XCTAssertEqual(held.drain(), [Data([5, 6, 7, 8]), Data([9, 10, 11, 12])])
        XCTAssertTrue(held.drain().isEmpty)
        XCTAssertEqual(held.bytes, 0)
    }

    // MARK: What the voice model is told

    @MainActor
    func testTheVoiceModelIsToldOfLeanOnlyWhenItIsSetUp() {
        XCTAssertTrue(TutorSession.instructions(for: .assistant, checksInLean: true).contains("lean_check"))
        XCTAssertFalse(TutorSession.instructions(for: .assistant, checksInLean: false).contains("lean_check"))
    }

    @MainActor
    func testTheVoiceModelHearsOnlyACleanCheckAsChecked() throws {
        let clean = try XCTUnwrap(LeanCheck(.object(["ok": .bool(true), "messages": .array([]), "sorries": .array([])])))
        XCTAssertEqual(TutorSession.leanReply(clean)["checked"], .bool(true))
        let failed = try XCTUnwrap(LeanCheck(.object(["ok": .bool(false), "sorries": .array([]), "messages": .array([
            .object(["severity": .string("error"), "line": .number(1), "column": .number(4), "text": .string("unsolved goals\n⊢ False")]),
        ])])))
        let reply = TutorSession.leanReply(failed)
        XCTAssertEqual(reply["checked"], .bool(false))
        XCTAssertEqual(reply["errors"]?.arrayValue?.first?.stringValue, "line 1: unsolved goals\n⊢ False")
    }

    func testASearchSaysWhenMeaningWasPartlyOrNotSearched() {
        XCTAssertNil(LeanClient.semanticNote(.object([:])))
        XCTAssertNil(LeanClient.semanticNote(.object(["semantic_coverage": .number(1)])))
        XCTAssertEqual(LeanClient.semanticNote(.object(["semantic_coverage": .number(0.973)]))?.contains("97%"), true)
        XCTAssertEqual(LeanClient.semanticNote(.object(["semantic_error": .string("Semantic search is still loading its vectors")]))?
            .contains("still loading"), true)
    }
}
