import XCTest
@testable import Manicule

/// Plays a prover's replies in order and answers every Lean check from `lean`, keeping what each was sent.
final class ProverStubProtocol: URLProtocol {
    nonisolated(unsafe) static var replies: [String] = []
    nonisolated(unsafe) static var lean: (String) -> String = { _ in #"{"ok":true,"messages":[],"sorries":[],"elapsed_s":0.1}"# }
    nonisolated(unsafe) static var proverBodies: [JSONValue] = []
    nonisolated(unsafe) static var leanCodes: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let sent = (try? JSONValue.parse(body)) ?? .null
        let text: String
        if request.url?.host() == "api.openai.com" {
            Self.proverBodies.append(sent)
            text = Self.replies.isEmpty ? #"{"id":"r","output":[]}"# : Self.replies.removeFirst()
        } else {
            let code = sent["params"]?["arguments"]?["code"]?.stringValue ?? ""
            Self.leanCodes.append(code)
            let content = Self.lean(code)
            text = #"{"jsonrpc":"2.0","id":1,"result":{"structuredContent":\#(content)}}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class LeanProverTests: XCTestCase {
    private static let goodLean = """
    lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2) := by rw [h]; exact even_two_mul _
    theorem main (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2) := step1 p q h
    """

    // MARK: Replies

    func testToolCallsAreReadFromTheOutput() {
        let reply: JSONValue = .object(["id": .string("r1"), "output": .array([
            .object(["type": .string("reasoning")]),
            .object(["type": .string("function_call"), "name": .string("lean_check"), "call_id": .string("c1"),
                     "arguments": .string(#"{"code":"example : 1 = 1 := rfl"}"#)]),
            .object(["type": .string("function_call"), "name": .string("something_else"), "call_id": .string("c2"), "arguments": .string("{}")]),
        ])])
        XCTAssertEqual(LeanProver.functionCalls(in: reply), [LeanProver.Call(id: "c1", code: "example : 1 = 1 := rfl")])
    }

    func testTheFinalAnswerIsTheJSONInTheMessage() {
        let reply: JSONValue = .object(["output": .array([.object(["type": .string("message"), "content": .array([
            .object(["type": .string("output_text"), "text": .string("Here it is:\n```json\n{\"proved\": true, \"summary\": \"Done.\"}\n```")]),
        ])])])])
        XCTAssertEqual(LeanProver.finalAnswer(in: reply)?["summary"]?.stringValue, "Done.")
    }

    func testFeedbackCarriesErrorsGoalsAndSuggestions() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(false), "sorries": .array([
            .object(["line": .number(3), "column": .number(2), "goal": .string("⊢ Even p")]),
        ]), "messages": .array([
            .object(["severity": .string("error"), "line": .number(2), "text": .string("unknown identifier 'Int.odd_pow'")]),
            .object(["severity": .string("info"), "line": .number(4), "text": .string("Try this: exact even_two_mul q")]),
            .object(["severity": .string("info"), "line": .number(5), "text": .string("2")]),
        ])])))
        let feedback = try JSONValue.parse(Data(LeanProver.feedback(check).utf8))
        XCTAssertEqual(feedback["clean"], .bool(false))
        XCTAssertEqual(feedback["errors"]?.arrayValue?.first?.stringValue, "line 2: unknown identifier 'Int.odd_pow'")
        XCTAssertEqual(feedback["sorry_goals"]?.arrayValue?.first?.stringValue, "line 3: ⊢ Even p")
        XCTAssertEqual(feedback["suggestions"]?.arrayValue?.count, 1, "only Try this messages are suggestions")
    }

    // MARK: What counts as a proof

    func testShortcutsAreRefused() {
        XCTAssertNil(LeanProver.problem(in: Self.goodLean))
        XCTAssertNotNil(LeanProver.problem(in: Self.goodLean + "\nlemma step2 : False := by sorry"))
        XCTAssertNotNil(LeanProver.problem(in: "axiom cheat : False\n" + Self.goodLean))
        XCTAssertNotNil(LeanProver.problem(in: Self.goodLean.replacingOccurrences(of: "by rw [h]; exact even_two_mul _", with: "by native_decide")))
        XCTAssertNotNil(LeanProver.problem(in: "lemma step1 : True := trivial"), "no theorem main")
        XCTAssertNil(LeanProver.problem(in: Self.goodLean + "\n-- no extra axioms needed"), "axioms isn't axiom")
    }

    func testTheMainStatementIsTakenFromTheLean() {
        XCTAssertEqual(LeanProver.mainStatement(in: Self.goodLean), "(p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)")
        XCTAssertEqual(LeanProver.mainStatement(in: "theorem main :\n  Irrational (Real.sqrt 2) := by\n  sorry"), "Irrational (Real.sqrt 2)")
    }

    // MARK: Requests

    func testTheFirstRequestCarriesTheClaimApproachAndTool() {
        let body = LeanProver.firstRequest(model: "m", effort: "medium", claim: "√2 is irrational", approach: "contradiction", context: "")
        XCTAssertEqual(body["model"]?.stringValue, "m")
        XCTAssertEqual(body["tools"]?.arrayValue?.first?["name"]?.stringValue, "lean_check")
        let asked = body["input"]?.arrayValue?.first?["content"]?.stringValue ?? ""
        XCTAssertTrue(asked.contains("√2 is irrational") && asked.contains("contradiction"), asked)
        XCTAssertNil(body["previous_response_id"])
    }

    func testTheLastRequestTakesTheToolAway() {
        let output: JSONValue = .object(["type": .string("function_call_output"), "call_id": .string("c1"), "output": .string("{}")])
        let going = LeanProver.nextRequest(model: "m", effort: "medium", previous: "r1", outputs: [output], finishing: false)
        XCTAssertEqual(going["previous_response_id"]?.stringValue, "r1")
        XCTAssertNil(going["tool_choice"])
        XCTAssertEqual(LeanProver.nextRequest(model: "m", effort: "medium", previous: "r1", outputs: [output], finishing: true)["tool_choice"],
                       .string("none"))
    }

    // MARK: The loop

    private func prover() -> LeanProver {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProverStubProtocol.self]
        let session = URLSession(configuration: configuration)
        var lean = LeanClient(endpoint: URL(string: "https://abc.lambda-url.eu-west-1.on.aws/")!, region: "eu-west-1") {
            AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret")
        }
        lean.session = session
        var prover = LeanProver(lean: lean, key: "test-key", model: "m")
        prover.session = session
        return prover
    }

    private static func call(_ id: String, _ code: String) -> String {
        let arguments = String(decoding: try! JSONValue.object(["code": .string(code)]).serialized(pretty: false), as: UTF8.self)
        let item = try! JSONValue.object(["type": .string("function_call"), "name": .string("lean_check"), "call_id": .string(id),
                                          "arguments": .string(arguments)]).serialized(pretty: false)
        return #"{"id":"\#(id)-reply","output":[\#(String(decoding: item, as: UTF8.self))]}"#
    }

    private static func answer(proved: Bool, lean: String) -> String {
        let answer = try! JSONValue.object([
            "proved": .bool(proved), "lean": .string(lean), "summary": .string("By parity."),
            "steps": .array([.object(["lemma": .string("step1"), "tex": .string("$p^2 = 2q^2$, so $p^2$ is even.")])]),
            "failed_step": .string(proved ? "" : "step2 didn't check"),
        ]).serialized(pretty: false)
        let message = try! JSONValue.object(["type": .string("message"), "content": .array([
            .object(["type": .string("output_text"), "text": .string(String(decoding: answer, as: UTF8.self))]),
        ])]).serialized(pretty: false)
        return #"{"id":"final","output":[\#(String(decoding: message, as: UTF8.self))]}"#
    }

    private func reset(_ replies: [String], lean: @escaping (String) -> String = { _ in #"{"ok":true,"messages":[],"sorries":[],"elapsed_s":0.1}"# }) {
        ProverStubProtocol.replies = replies
        ProverStubProtocol.lean = lean
        ProverStubProtocol.proverBodies = []
        ProverStubProtocol.leanCodes = []
    }

    func testAProofIsKeptWhenTheAppsOwnCheckPasses() async throws {
        reset([Self.call("c1", "first try"), Self.answer(proved: true, lean: Self.goodLean)])
        let proof = try await prover().prove(claim: "p² = 2q² gives p² even", approach: "rewrite", context: "")
        XCTAssertTrue(proof.proved)
        XCTAssertEqual(proof.checks, 1)
        XCTAssertEqual(ProverStubProtocol.leanCodes, ["first try", Self.goodLean], "the prover's check, then the app's own")
        XCTAssertEqual(proof.statement, "(p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)")
        XCTAssertEqual(ProverStubProtocol.proverBodies.last?["previous_response_id"]?.stringValue, "c1-reply")
        let output = ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first
        XCTAssertEqual(output?["call_id"]?.stringValue, "c1")
        let shown = TutorSession.provenText(claim: "the claim", proof: proof)
        XCTAssertTrue(shown.hasPrefix("Proof of the claim, checked in Lean\n\n1. $p^2 = 2q^2$"), shown)
        XCTAssertTrue(shown.hasSuffix("Lean checked: (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)"), shown)
        XCTAssertFalse(shown.contains("lemma step1"), "the Lean file stays out of the panel")
    }

    func testAClaimedProofThatLeanRejectsIsNotKept() async throws {
        reset([Self.answer(proved: true, lean: Self.goodLean)]) { _ in
            #"{"ok":false,"messages":[{"severity":"error","line":1,"column":0,"text":"type mismatch"}],"sorries":[],"elapsed_s":0.1}"#
        }
        let proof = try await prover().prove(claim: "c", approach: "a", context: "")
        XCTAssertFalse(proof.proved)
        XCTAssertNotNil(proof.failedStep)
    }

    func testAClaimedProofWithASorryIsNotKept() async throws {
        reset([Self.answer(proved: true, lean: Self.goodLean + "\nlemma step2 : False := by sorry")])
        let proof = try await prover().prove(claim: "c", approach: "a", context: "")
        XCTAssertFalse(proof.proved)
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty, "refused before asking Lean")
    }

    func testTheProverIsStoppedAfterItsChecks() async throws {
        reset([Self.call("c1", "a"), Self.call("c2", "b"), Self.call("c3", "c"), Self.answer(proved: false, lean: "lemma step1 : True := trivial")])
        var prover = prover()
        prover.maxChecks = 2
        let proof = try await prover.prove(claim: "c", approach: "a", context: "")
        XCTAssertFalse(proof.proved)
        XCTAssertEqual(proof.checks, 2)
        XCTAssertEqual(ProverStubProtocol.leanCodes, ["a", "b"], "the third call was refused, not run")
        XCTAssertEqual(ProverStubProtocol.proverBodies.last?["tool_choice"], .string("none"))
    }

    @MainActor
    func testTheVoiceModelIsToldToHandProofsOver() {
        let with = TutorSession.instructions(for: .assistant, checksInLean: true, provesInLean: true)
        XCTAssertTrue(with.contains("prove_in_lean"))
        XCTAssertFalse(TutorSession.instructions(for: .assistant, checksInLean: true, provesInLean: false).contains("prove_in_lean"))
    }
}
