import XCTest
@testable import Manicule

/// Plays a prover's replies in order and answers every Lean check from `lean`, keeping what each was sent.
final class ProverStubProtocol: URLProtocol {
    nonisolated(unsafe) static var replies: [String] = []
    nonisolated(unsafe) static var lean: (String) -> String = { _ in #"{"ok":true,"messages":[],"sorries":[],"elapsed_s":0.1}"# }
    nonisolated(unsafe) static var proverBodies: [JSONValue] = []
    nonisolated(unsafe) static var leanCodes: [String] = []
    /// The service's index, as lean_search answers: by default it is still building, so Lean is asked instead.
    nonisolated(unsafe) static var search: (JSONValue) -> String = { _ in #"{"error":"The search index is still being built.","state":"indexing"}"# }
    nonisolated(unsafe) static var searches: [JSONValue] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let sent = (try? JSONValue.parse(body)) ?? .null
        let text: String
        if request.url?.host() == "api.openai.com" {
            Self.proverBodies.append(sent)
            text = Self.replies.isEmpty ? #"{"id":"r","output":[]}"# : Self.replies.removeFirst()
        } else if sent["params"]?["name"]?.stringValue == "lean_search" {
            let arguments = sent["params"]?["arguments"] ?? .null
            Self.searches.append(arguments)
            let content = Self.search(arguments)
            let isError = content.contains(#""state""#) || content.contains(#""error""#)
            text = #"{"jsonrpc":"2.0","id":1,"result":{"structuredContent":\#(content)\#(isError ? #","isError":true"# : "")}}"#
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
        let calls = LeanProver.functionCalls(in: reply)
        XCTAssertEqual(calls.map(\.id), ["c1", "c2"])
        XCTAssertEqual(calls.first?.name, "lean_check")
        XCTAssertEqual(calls.first?.arguments["code"]?.stringValue, "example : 1 = 1 := rfl")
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
        XCTAssertEqual(body["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue },
                       ["lean_check", "lean_edit", "set_plan", "search_mathlib", "show_progress", "ask_user"])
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

    // MARK: Searching Mathlib

    func testTheSearchProgramTakesOnlySafeFragments() throws {
        let program = try XCTUnwrap(LeanProver.searchProgram(["Int", " even ", "pow"]))
        XCTAssertTrue(program.contains(#"let queries : Array (List String) := #[["int", "even", "pow"]]"#), program)
        let two = try XCTUnwrap(LeanProver.searchProgram(queries: [["even", "pow"], ["dvd_of_dvd_pow"]]))
        XCTAssertTrue(two.contains(#"#[["even", "pow"], ["dvd_of_dvd_pow"]]"#), two)
        XCTAssertNil(LeanProver.searchProgram(queries: [["even"], ["bad\"name"]]), "one bad query spoils the program")
        XCTAssertNil(LeanProver.searchProgram([]))
        XCTAssertNil(LeanProver.searchProgram(["a", "b", "c", "d", "e"]), "at most four")
        XCTAssertNil(LeanProver.searchProgram(["even\"] ++ IO.println \"x"]), "nothing that could break out of the string")
    }

    func testSearchHitsAreSortedByQuery() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(true), "sorries": .array([]), "messages": .array([
            .object(["severity": .string("info"), "line": .number(2), "text": .string("[1] Nat.Prime.dvd_of_dvd_pow : ∀ {p m n : ℕ}, …")]),
            .object(["severity": .string("info"), "line": .number(2), "text": .string("[0] Int.even_pow : ∀ {m : ℤ} {n : ℕ}, Even (m ^ n) ↔ Even m ∧ n ≠ 0")]),
            .object(["severity": .string("info"), "line": .number(2), "text": .string("untagged")]),
        ])])))
        let hits = LeanProver.searchHits(check, queries: 2)
        XCTAssertEqual(hits[0], ["Int.even_pow : ∀ {m : ℤ} {n : ℕ}, Even (m ^ n) ↔ Even m ∧ n ≠ 0"])
        XCTAssertEqual(hits[1], ["Nat.Prime.dvd_of_dvd_pow : ∀ {p m n : ℕ}, …"])
        let results = try JSONValue.parse(Data(LeanProver.searchResults(hits[0]).utf8))
        XCTAssertEqual(results["results"]?.arrayValue?.first?.stringValue?.hasPrefix("Int.even_pow :"), true)
        XCTAssertNotNil(try JSONValue.parse(Data(LeanProver.searchResults([]).utf8))["hint"])
    }

    // MARK: Names Lean didn't know

    private func check(_ errors: [String]) throws -> LeanCheck {
        try XCTUnwrap(LeanCheck(.object(["ok": .bool(false), "sorries": .array([]), "messages": .array(errors.map {
            .object(["severity": .string("error"), "line": .number(1), "text": .string($0)])
        })])))
    }

    func testUnknownNamesAreReadFromLeansErrors() throws {
        let errors = try check([
            "Unknown constant `Int.odd_pow_of_odd`",
            "unknown identifier 'Real.irrational_sqrt_two'",
            "Function expected at\n  irrational\nbut this term has type\n  ?m.1\n\nNote: Expected a function",
            "type mismatch\n  h\nhas type\n  p = q",
        ])
        XCTAssertEqual(LeanClient.unknownNames(in: errors), ["Int.odd_pow_of_odd", "Real.irrational_sqrt_two", "irrational"])
    }

    func testANameIsSearchedForByItsLongestParts() {
        XCTAssertEqual(LeanClient.fragments(of: "Int.odd_pow_of_odd"), ["odd", "pow"])
        XCTAssertEqual(LeanClient.fragments(of: "Real.irrational_sqrt_two"), ["irrational", "sqrt", "two"])
        XCTAssertEqual(LeanClient.fragments(of: "irrational"), ["irrational"])
    }

    func testFeedbackOffersTheNamesLeanHas() throws {
        let feedback = try JSONValue.parse(Data(LeanProver.feedback(try check(["Unknown constant `Int.odd_pow_of_odd`"]),
                                                                    suggestions: ["for Int.odd_pow_of_odd: Int.odd_pow : …"]).utf8))
        XCTAssertEqual(feedback["did_you_mean"]?.arrayValue?.count, 1)
    }

    @MainActor
    func testTheVoiceModelIsToldToRetryWithAKnownName() throws {
        let reply = TutorSession.leanReply(try check(["Unknown identifier `irrational`"]), suggestions: ["for irrational: Irrational : ℝ → Prop"])
        XCTAssertEqual(reply["did_you_mean"]?.arrayValue?.first?.stringValue, "for irrational: Irrational : ℝ → Prop")
        XCTAssertTrue(reply["meaning"]?.stringValue?.contains("call lean_check again") == true)
    }

    func testTheProverIsToldWhatLeanCalledTheName() async throws {
        reset([Self.check("c1", "example (p : ℤ) (h : Odd p) : Odd (p^2) := Int.odd_pow_of_odd h 2"),
               Self.answer(proved: false, lean: "")]) { code in
            code.contains("#eval show CommandElabM")
                ? #"{"ok":true,"messages":[{"severity":"info","line":2,"column":0,"text":"[0] Odd.pow : ∀ {a : α} {n : ℕ}, Odd a → Odd (a ^ n)"}],"sorries":[],"elapsed_s":5}"#
                : #"{"ok":false,"messages":[{"severity":"error","line":1,"column":0,"text":"Unknown constant `Int.odd_pow_of_odd`"}],"sorries":[],"elapsed_s":0.1}"#
        }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertTrue(ProverStubProtocol.leanCodes.last?.contains(#"#[["odd", "pow"]]"#) == true, "searched for the name")
        let output = ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first?["output"]?.stringValue ?? ""
        let feedback = try JSONValue.parse(Data(output.utf8))
        XCTAssertEqual(feedback["did_you_mean"]?.arrayValue?.first?.stringValue?.hasPrefix("for Int.odd_pow_of_odd: Odd.pow"), true)
    }

    // MARK: Proofs only through Lean

    func testARoundIsLoggedWithItsTimeAndThinking() {
        let reply: JSONValue = .object(["usage": .object([
            "input_tokens": .number(5_000), "input_tokens_details": .object(["cached_tokens": .number(4_000)]),
            "output_tokens": .number(900), "output_tokens_details": .object(["reasoning_tokens": .number(700)]),
        ]), "output": .array([.object(["type": .string("function_call"), "name": .string("lean_check"), "call_id": .string("c")])])])
        XCTAssertEqual(LeanProver.roundLog(reply, effort: "low", took: .milliseconds(12_340)),
                       "Prover round: 12.3 s at low effort, 5000 tokens read (4000 cached), 900 written (700 thinking); calls lean_check.")
        var tiered = reply.objectValue ?? [:]
        tiered["service_tier"] = .string("priority")
        XCTAssertTrue(LeanProver.roundLog(.object(tiered), effort: "low", took: .seconds(1)).hasPrefix("Prover round: 1.0 s at low effort, priority tier,"))
    }

    func testTheVoiceIsToldPlainlyWhatTheProverDid() {
        XCTAssertTrue(TutorSession.proverNews(.object(["proved": .bool(true), "idea": .string("parity")]))
            .hasPrefix("The prover has finished and Lean checked the proof"))
        XCTAssertTrue(TutorSession.proverNews(.object(["question": .string("Which version?")])).contains("Ask them now, in your own words: Which version?"))
        XCTAssertTrue(TutorSession.proverNews(.object(["proved": .bool(false), "failed_step": .string("step 3")])).contains("couldn't confirm"))
        XCTAssertTrue(TutorSession.proverNews(.object(["error": .string("timed out")])).hasPrefix("The prover stopped with an error"))
    }

    func testProofRequestsAreRecognisedHoweverTheyArePut() {
        for asked in ["Show me a proof that the square root of 2 is irrational.",
                      "Can you help me understand the proof that probability is continuous?",
                      "generally prove that the square root of 2 is irrational",
                      "Why is the square root of 2 irrational?",
                      "show that every bounded monotone sequence converges",
                      "Explain why the harmonic series diverges.",
                      "I want to understand how this theorem works"] {
            XCTAssertTrue(TutorSession.asksForProof(asked), asked)
        }
        for asked in ["What's the integral of x cos x from 0 to 1?", "Plot sine of x.", "Provide the derivative of x squared.",
                      "Can you proofread this paragraph?", "How do I improve this?", "Check that 2 plus 2 is 4."] {
            XCTAssertFalse(TutorSession.asksForProof(asked), asked)
        }
    }

    @MainActor
    func testOpenAIIsAskedToHoldItsRepliesForTheApp() {
        let setup: JSONValue = .object(["systemInstruction": .object(["parts": .array([.object(["text": .string("Be brief.")])])])])
        let held = OpenAIRealtimeClient.sessionUpdate(from: setup, model: "gpt-realtime-2.1", voice: "marin", holdsReplies: true)
        let detection = held["session"]?["audio"]?["input"]?["turn_detection"]
        XCTAssertEqual(detection?["create_response"], .bool(false))
        XCTAssertEqual(detection?["interrupt_response"], .bool(true))
        let plain = OpenAIRealtimeClient.sessionUpdate(from: setup, model: "m", voice: "marin")
        XCTAssertNil(plain["session"]?["audio"]?["input"]?["turn_detection"]?["create_response"], "a compatible server answers by itself")
    }

    func testALongStepIsShortenedForTheOutline() {
        XCTAssertEqual(LeanProver.firstSentence(of: "Squaring gives $p^2 = 2q^2$. So $p^2$ is even."), "Squaring gives $p^2 = 2q^2$")
        XCTAssertEqual(LeanProver.firstSentence(of: String(repeating: "a", count: 120)).count, 88)
    }

    func testStepLeanStopsAtTheNextDeclaration() {
        let proof = LeanProof(proved: true, statement: "", steps: [], lean: """
        @[simp] lemma step1 : 1 = 1 := by
          rfl

        lemma step2 : 2 = 2 := rfl
        theorem main : True := trivial
        """, summary: "", failedStep: nil, checks: 1)
        XCTAssertEqual(proof.source(of: "step1"), "@[simp] lemma step1 : 1 = 1 := by\n  rfl")
        XCTAssertEqual(proof.source(of: "step2"), "lemma step2 : 2 = 2 := rfl")
    }

    func testAnUncheckedProofIsRecognised() {
        let proof = """
        \\begin{aligned}&\\text{Assume } \\sqrt{2} = \\frac{p}{q} \\text{ with } \\gcd(p,q)=1.\\\\
        &2 = \\frac{p^2}{q^2} \\implies p^2 = 2q^2.\\\\
        &\\text{So } p^2 \\text{ is even, hence } p \\text{ is even.}\\\\
        &\\text{Thus } q \\text{ is even, a contradiction.}\\end{aligned}
        """
        XCTAssertTrue(TutorSession.looksLikeProof(proof))
        let derivation = """
        \\int_0^1 x\\cos x\\,dx = \\big[x\\sin x\\big]_0^1 - \\int_0^1 \\sin x\\,dx\\\\
        = \\sin 1 + \\cos 1 - 1 \\approx 0.3818
        """
        XCTAssertFalse(TutorSession.looksLikeProof(derivation))
        XCTAssertFalse(TutorSession.looksLikeProof("x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}"))
    }

    // MARK: The loop

    private func prover(budget: LeanProver.Budget = LeanProver.Budget(),
                        progress: @escaping @Sendable (LeanProver.Progress) async -> Void = { _ in }) -> LeanProver {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProverStubProtocol.self]
        let session = URLSession(configuration: configuration)
        var lean = LeanClient(endpoint: URL(string: "https://abc.lambda-url.eu-west-1.on.aws/")!, region: "eu-west-1") {
            AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret")
        }
        lean.session = session
        return LeanProver(lean: lean, key: "test-key", model: "m", session: session, budget: budget, progress: progress)
    }

    private static func call(_ id: String, _ arguments: JSONValue, name: String = "lean_check") -> String {
        let encoded = String(decoding: try! arguments.serialized(pretty: false), as: UTF8.self)
        let item = try! JSONValue.object(["type": .string("function_call"), "name": .string(name), "call_id": .string(id),
                                          "arguments": .string(encoded)]).serialized(pretty: false)
        return #"{"id":"\#(id)-reply","output":[\#(String(decoding: item, as: UTF8.self))]}"#
    }

    private static func check(_ id: String, _ code: String) -> String { call(id, .object(["code": .string(code)])) }

    private static func answer(proved: Bool, lean: String) -> String {
        let answer = try! JSONValue.object([
            "proved": .bool(proved), "lean": .string(lean), "summary": .string("By parity."),
            "idea": .string("Parity forces both to be even."),
            "steps": .array([.object(["lemma": .string("step1"), "title": .string("$p^2$ is even"), "tex": .string("$p^2 = 2q^2$, so $p^2$ is even."),
                                      "formal": .string("$\\forall p, q \\in \\mathbb{Z},\\ p^2 = 2q^2 \\implies 2 \\mid p^2$")]),
                             .object(["lemma": .string("main"), "tex": .string("Hence $p$ is even. The rest follows.")])]),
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
        ProverStubProtocol.searches = []
        ProverStubProtocol.search = { _ in #"{"error":"The search index is still being built.","state":"indexing"}"# }
    }

    private func finished(_ outcome: LeanProver.Outcome) throws -> LeanProof {
        guard case .finished(let proof) = outcome else { throw XCTSkip("expected a finished proof, got \(outcome)") }
        return proof
    }

    func testAProofIsKeptWhenTheAppsOwnCheckPasses() async throws {
        reset([Self.check("c1", "first try"), Self.answer(proved: true, lean: Self.goodLean)])
        let proof = try finished(try await prover().start(claim: "p² = 2q² gives p² even", approach: "rewrite", context: ""))
        XCTAssertTrue(proof.proved)
        XCTAssertEqual(proof.checks, 1)
        XCTAssertEqual(ProverStubProtocol.leanCodes, ["first try", Self.goodLean], "the prover's check, then the app's own")
        XCTAssertEqual(proof.statement, "(p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)")
        XCTAssertEqual(ProverStubProtocol.proverBodies[1]["previous_response_id"]?.stringValue, "c1-reply")
        XCTAssertEqual(ProverStubProtocol.proverBodies.first?["reasoning"]?["effort"]?.stringValue, "medium", "plans with more thought")
        XCTAssertEqual(ProverStubProtocol.proverBodies[1]["reasoning"]?["effort"]?.stringValue, "low", "fixes with less")
        XCTAssertEqual(ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first?["content"]?.stringValue?.contains("set_plan"), true, "then asked for a plan")
        let output = ProverStubProtocol.proverBodies[1]["input"]?.arrayValue?.first
        XCTAssertEqual(output?["call_id"]?.stringValue, "c1")
        XCTAssertEqual(proof.idea, "Parity forces both to be even.")
        XCTAssertEqual(proof.steps.first?.formal, "$\\forall p, q \\in \\mathbb{Z},\\ p^2 = 2q^2 \\implies 2 \\mid p^2$")
        let told = TutorSession.stepsForVoice(proof).arrayValue ?? []
        XCTAssertEqual(told.count, 2)
        XCTAssertEqual(told.first?["title"]?.stringValue, "$p^2$ is even")
        XCTAssertEqual(told.first?["formal"]?.stringValue?.hasPrefix("$\\forall"), true)
        XCTAssertNil(told.last?["formal"], "a step without one sends none")
        XCTAssertEqual(TutorSession.stepText(proof, 1),
                       "Step 1 of 2: $p^2$ is even\n\n$p^2 = 2q^2$, so $p^2$ is even.\n\nFormally: $\\forall p, q \\in \\mathbb{Z},\\ p^2 = 2q^2 \\implies 2 \\mid p^2$")
        XCTAssertFalse(TutorSession.stepText(proof, 2).contains("Formally"), "no formal line without a formal statement")
        XCTAssertEqual(proof.steps.map(\.title), ["$p^2$ is even", "Hence $p$ is even"], "a missing title is the first sentence")
        XCTAssertEqual(proof.source(of: "step1"), "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2) := by rw [h]; exact even_two_mul _")
        XCTAssertEqual(proof.source(of: "main")?.hasPrefix("theorem main"), true)
        XCTAssertNil(proof.source(of: "step9"))
        let shown = TutorSession.provenText(claim: "the claim", proof: proof)
        XCTAssertTrue(shown.hasPrefix("Proof of the claim, checked in Lean\n\nParity forces both to be even.\n\n1. $p^2 = 2q^2$"), shown)
        XCTAssertTrue(shown.hasSuffix("Lean checked: (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)"), shown)
        XCTAssertFalse(shown.contains("lemma step1"), "the Lean file stays out of the panel")
    }

    func testAClaimedProofThatLeanRejectsIsNotKept() async throws {
        reset([Self.answer(proved: true, lean: Self.goodLean)]) { _ in
            #"{"ok":false,"messages":[{"severity":"error","line":1,"column":0,"text":"type mismatch"}],"sorries":[],"elapsed_s":0.1}"#
        }
        let proof = try finished(try await prover().start(claim: "c", approach: "a", context: ""))
        XCTAssertFalse(proof.proved)
        XCTAssertNotNil(proof.failedStep)
    }

    func testAClaimedProofWithASorryIsNotKept() async throws {
        reset([Self.answer(proved: true, lean: Self.goodLean + "\nlemma step2 : False := by sorry")])
        let proof = try finished(try await prover().start(claim: "c", approach: "a", context: ""))
        XCTAssertFalse(proof.proved)
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty, "refused before asking Lean")
    }

    func testTheProverIsStoppedWhenItsBudgetIsSpent() async throws {
        reset([Self.check("c1", "a"), Self.check("c2", "b"), Self.check("c3", "c"), Self.answer(proved: false, lean: "lemma step1 : True := trivial")])
        var budget = LeanProver.Budget()
        budget.checks = 2
        let proof = try finished(try await prover(budget: budget).start(claim: "c", approach: "a", context: ""))
        XCTAssertFalse(proof.proved)
        XCTAssertEqual(proof.checks, 2)
        XCTAssertEqual(ProverStubProtocol.leanCodes, ["a", "b"], "the third call was refused, not run")
        XCTAssertEqual(ProverStubProtocol.proverBodies.last?["tool_choice"], .string("none"))
    }

    func testAQuestionPausesTheProofAndTheAnswerResumesIt() async throws {
        reset([Self.call("q1", .object(["question": .string("By contradiction or by the rational root theorem?")]), name: "ask_user"),
               Self.answer(proved: true, lean: Self.goodLean)])
        let prover = prover()
        guard case .question(let question) = try await prover.start(claim: "c", approach: "", context: "") else {
            return XCTFail("expected a question")
        }
        XCTAssertEqual(question, "By contradiction or by the rational root theorem?")
        XCTAssertEqual(ProverStubProtocol.proverBodies.count, 1, "nothing more is asked while it waits")
        let proof = try finished(try await prover.answer("By contradiction"))
        XCTAssertTrue(proof.proved)
        let resumed = ProverStubProtocol.proverBodies.last
        XCTAssertEqual(resumed?["previous_response_id"]?.stringValue, "q1-reply")
        XCTAssertEqual(resumed?["input"]?.arrayValue?.first?["call_id"]?.stringValue, "q1")
        XCTAssertEqual(resumed?["input"]?.arrayValue?.first?["output"]?.stringValue, #"{"answer": "By contradiction"}"#)
    }

    func testARoundsSearchesShareOneLeanPass() async throws {
        let both = "{\"id\":\"s-reply\",\"output\":[" + [("s1", ["even", "pow"]), ("s2", ["dvd_of_dvd_pow"])].map { id, fragments in
            let arguments = String(decoding: try! JSONValue.object(["fragments": .array(fragments.map { .string($0) })]).serialized(pretty: false), as: UTF8.self)
            return String(decoding: try! JSONValue.object(["type": .string("function_call"), "name": .string("search_mathlib"), "call_id": .string(id),
                                                           "arguments": .string(arguments)]).serialized(pretty: false), as: UTF8.self)
        }.joined(separator: ",") + "]}"
        reset([both, Self.answer(proved: false, lean: "")]) { _ in
            #"{"ok":true,"messages":[{"severity":"info","line":2,"column":0,"text":"[0] Int.even_pow : …"},{"severity":"info","line":2,"column":0,"text":"[1] Prime.dvd_of_dvd_pow : …"}],"sorries":[],"elapsed_s":5}"#
        }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.leanCodes.count, 1, "one pass for both searches")
        let outputs = ProverStubProtocol.proverBodies.last?["input"]?.arrayValue ?? []
        XCTAssertEqual(outputs.map { $0["call_id"]?.stringValue }, ["s1", "s2"])
        XCTAssertTrue(outputs.first?["output"]?.stringValue?.contains("Int.even_pow") == true)
        XCTAssertTrue(outputs.last?["output"]?.stringValue?.contains("Prime.dvd_of_dvd_pow") == true)
    }

    func testTheServicesIndexAnswersWithoutLean() async throws {
        reset([Self.call("s1", .object(["fragments": .array([.string("Even"), .string("pow")])]), name: "search_mathlib"),
               Self.answer(proved: false, lean: "")])
        ProverStubProtocol.search = { _ in #"{"results":[["Int.even_pow : ∀ {m : ℤ} {n : ℕ}, Even (m ^ n) ↔ Even m ∧ n ≠ 0"]]}"# }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty, "no Lean program when the index answers")
        XCTAssertEqual(ProverStubProtocol.searches.first?["queries"], .array([.array([.string("even"), .string("pow")])]))
        XCTAssertEqual(ProverStubProtocol.searches.first?["limit"], .number(25))
        let output = ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first?["output"]?.stringValue ?? ""
        XCTAssertTrue(output.contains("Int.even_pow"), output)
    }

    func testLeanAnswersWhileTheIndexIsBuilding() async throws {
        reset([Self.call("s1", .object(["fragments": .array([.string("even"), .string("pow")])]), name: "search_mathlib"),
               Self.answer(proved: false, lean: "")]) { _ in
            #"{"ok":true,"messages":[{"severity":"info","line":2,"column":0,"text":"[0] Int.even_pow : …"}],"sorries":[],"elapsed_s":5}"#
        }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.searches.count, 1, "the index was asked first")
        XCTAssertEqual(ProverStubProtocol.leanCodes.count, 1, "then Lean")
        let output = ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first?["output"]?.stringValue ?? ""
        XCTAssertTrue(output.contains("Int.even_pow"), output)
    }

    func testTheFinalAnswerNeedNotRepeatTheLean() async throws {
        reset([Self.check("c1", "lemma step1 : 1 = 1 := rfl\ntheorem main : True := trivial"), Self.answer(proved: true, lean: "")])
        let proof = try finished(try await prover().start(claim: "c", approach: "a", context: ""))
        XCTAssertTrue(proof.proved)
        XCTAssertEqual(proof.lean, "lemma step1 : 1 = 1 := rfl\ntheorem main : True := trivial", "the last clean file stands")
        XCTAssertEqual(ProverStubProtocol.leanCodes.count, 2, "the prover's check, then the app's own")
    }

    func testNoCleanCheckMeansNoProof() async throws {
        reset([Self.check("c1", "theorem main : False := by simp"), Self.answer(proved: true, lean: "")]) { _ in
            #"{"ok":false,"messages":[{"severity":"error","line":1,"column":0,"text":"simp failed"}],"sorries":[],"elapsed_s":0.1}"#
        }
        let proof = try finished(try await prover().start(claim: "c", approach: "a", context: ""))
        XCTAssertFalse(proof.proved, "a claim of proof without a clean check doesn't count")
    }

    func testPriorityProcessingIsAskedForOnlyWhenSwitchedOn() async throws {
        XCTAssertNil(LeanProver.tiered(.object(["model": .string("m")]), nil)["service_tier"])
        XCTAssertEqual(LeanProver.tiered(.object(["model": .string("m")]), "priority")["service_tier"], .string("priority"))
        reset([Self.answer(proved: false, lean: "")])
        var budget = LeanProver.Budget()
        budget.serviceTier = "priority"
        _ = try await prover(budget: budget).start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.proverBodies.first?["service_tier"], .string("priority"))
        reset([Self.answer(proved: false, lean: "")])
        budget.serviceTier = nil
        _ = try await prover(budget: budget).start(claim: "c", approach: "a", context: "")
        XCTAssertNil(ProverStubProtocol.proverBodies.first?["service_tier"])
    }

    private static func search(_ id: String, fragments: [String]?, statement: String?) -> String {
        call(id, .object(["fragments": fragments.map { .array($0.map(JSONValue.string)) } ?? .null,
                          "statement": statement.map(JSONValue.string) ?? .null]), name: "search_mathlib")
    }

    private func searchOutput() throws -> JSONValue {
        try JSONValue.parse(Data((ProverStubProtocol.proverBodies.last?["input"]?.arrayValue?.first?["output"]?.stringValue ?? "{}").utf8))
    }

    func testAStatementIsSearchedByMeaning() async throws {
        reset([Self.search("s1", fragments: nil, statement: "∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y"),
               Self.answer(proved: false, lean: "")])
        ProverStubProtocol.search = { _ in
            #"{"matches_by_statement":[[{"name":"Real.exp_add","statement":"∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y","found_by":["semantic"],"score":0.923}]]}"#
        }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.searches.count, 1)
        let sent = try XCTUnwrap(ProverStubProtocol.searches.first)
        XCTAssertEqual(sent["statements"]?.arrayValue?.first?.stringValue, "∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y")
        XCTAssertNil(sent["queries"], "no fragments given")
        XCTAssertEqual(try searchOutput()["results"]?.arrayValue?.first?.stringValue?.hasPrefix("Real.exp_add : ∀ (x y : ℝ)"), true)
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty)
    }

    func testWithoutAKeyNamesAreSearchedAlone() async throws {
        reset([Self.search("s1", fragments: ["exp", "add"], statement: "Real.exp (x + y) = Real.exp x * Real.exp y"),
               Self.answer(proved: false, lean: "")])
        ProverStubProtocol.search = { arguments in
            arguments["query"] != nil || arguments["statements"] != nil
                ? #"{"error":"Semantic search isn't configured for this deployment (its owner hasn't set openaiKeyParameter); search by name fragments with queries"}"#
                : #"{"results":[["Real.exp_add : ∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y"]]}"#
        }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.searches.count, 3, "all in one call, then the statement apart, then names alone")
        let output = try searchOutput()
        XCTAssertEqual(output["results"]?.arrayValue?.first?.stringValue?.hasPrefix("Real.exp_add"), true)
        XCTAssertNotNil(output["note"], "the prover is told only names were searched")
    }

    func testATurnsSearchesGoInOneCall() async throws {
        func item(_ id: String, _ fragments: [String]?, _ statement: String?) -> String {
            let arguments = String(decoding: try! JSONValue.object(["fragments": fragments.map { .array($0.map(JSONValue.string)) } ?? .null,
                                                                    "statement": statement.map(JSONValue.string) ?? .null]).serialized(pretty: false), as: UTF8.self)
            return String(decoding: try! JSONValue.object(["type": .string("function_call"), "name": .string("search_mathlib"), "call_id": .string(id),
                                                           "arguments": .string(arguments)]).serialized(pretty: false), as: UTF8.self)
        }
        let turn = #"{"id":"t1","output":[\#(item("s1", ["even", "pow"], nil)),\#(item("s2", ["exp", "add"], "Real.exp (x + y) = Real.exp x * Real.exp y")),\#(item("s3", nil, "0 < Real.pi"))]}"#
        reset([turn, Self.answer(proved: false, lean: "")])
        ProverStubProtocol.search = { _ in #"""
            {"results":[["Int.even_pow : ∀ {m : ℤ} {n : ℕ}, Even (m ^ n) ↔ Even m ∧ n ≠ 0"],
                        ["Real.exp_add : ∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y", "Real.exp_add_mul : x"]],
             "matches_by_statement":[[{"name":"Real.exp_mul","statement":"m","found_by":["semantic"],"score":0.8},
                                      {"name":"Real.exp_add","statement":"∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y","found_by":["name","semantic"],"score":0.92}],
                                     [{"name":"Real.pi_pos","statement":"0 < Real.pi","found_by":["semantic"],"score":0.95}]]}
            """# }
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertEqual(ProverStubProtocol.searches.count, 1)
        let sent = try XCTUnwrap(ProverStubProtocol.searches.first)
        XCTAssertEqual(sent["queries"], .array([.array([.string("even"), .string("pow")]), .array([.string("exp"), .string("add")])]))
        XCTAssertEqual(sent["statements"]?.arrayValue?.count, 2)
        let outputs = ProverStubProtocol.proverBodies[1]["input"]?.arrayValue ?? []
        func names(_ id: String) throws -> [String] {
            let text = outputs.first { $0["call_id"]?.stringValue == id }?["output"]?.stringValue ?? "{}"
            return (try JSONValue.parse(Data(text.utf8))["results"]?.arrayValue ?? []).compactMap { $0.stringValue?.components(separatedBy: " : ").first }
        }
        XCTAssertEqual(try names("s1"), ["Int.even_pow"])
        XCTAssertEqual(try names("s2"), ["Real.exp_add", "Real.exp_mul", "Real.exp_add_mul"], "found both ways first, then by meaning, then by name")
        XCTAssertEqual(try names("s3"), ["Real.pi_pos"])
    }

    func testAStatementAloneNeedsTheIndex() async throws {
        reset([Self.search("s1", fragments: nil, statement: "Real.exp (x + y) = Real.exp x * Real.exp y"),
               Self.answer(proved: false, lean: "")])
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty, "Lean can't search by meaning")
        XCTAssertNotNil(try searchOutput()["error"])
    }

    // MARK: Shortcuts and review

    private static func verdict(_ json: String) -> String {
        let message = try! JSONValue.object(["type": .string("message"), "content": .array([
            .object(["type": .string("output_text"), "text": .string(json)]),
        ])]).serialized(pretty: false)
        return #"{"id":"review","output":[\#(String(decoding: message, as: UTF8.self))]}"#
    }

    private static let skeleton = """
    lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p := sorry
    lemma step2 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even q := sorry
    theorem main (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p ∧ Even q := ⟨step1 p q h, step2 p q h⟩
    """
    private static let filledIn = skeleton.replacingOccurrences(of: "sorry", with: "by exact parity")
    private static let departing = filledIn.replacingOccurrences(of: "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p", with: "lemma step1 (p : ℤ) : Even p")
    private static let usingTheClaim = filledIn.replacingOccurrences(of: "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p := by exact parity",
                                                                     with: "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p := by simpa using irrational_sqrt_two")

    /// Lean as the service answers it, with the probe's lines: banned lemmas the file uses, and the steps main's proof names.
    private static func probing(_ code: String) -> String {
        var lines: [String] = []
        if let start = code.range(of: "\n\nopen Lean in\n#eval") {
            let file = String(code[..<start.lowerBound]), program = String(code[start.lowerBound...])
            for name in ["irrational_sqrt_two", "irrational_sqrt_natCast_iff"] where program.contains("`" + name) && file.contains(name) {
                lines.append("manicule-uses _private.0.step1._proof_1 \(name)")
            }
            if program.contains("if true then"), let main = LeanProof.source(of: "main", in: file) {
                for step in ["step1", "step2", "step3"] where main.contains(step) {
                    lines.append("manicule-edge _private.0.main _private.0.\(step)")
                }
            }
        }
        let messages: [JSONValue] = lines.isEmpty ? [] : [.object(["severity": .string("info"), "line": .number(9), "text": .string(lines.joined(separator: "\n"))])]
        return String(decoding: try! JSONValue.object(["ok": .bool(true), "messages": .array(messages), "sorries": .array([]), "elapsed_s": .number(0.1)]).serialized(pretty: false), as: UTF8.self)
    }

    private static func plan(_ id: String, _ code: String) -> String { call(id, .object(["code": .string(code)]), name: "set_plan") }
    private static let agreed = verdict(#"{"accepted": true, "problems": []}"#)

    private func output(_ body: Int) throws -> JSONValue {
        try JSONValue.parse(Data((ProverStubProtocol.proverBodies[body]["input"]?.arrayValue?.first?["output"]?.stringValue ?? "{}").utf8))
    }

    func testDeclarationsAreReadWithTheirStatements() {
        let declared = LeanProver.declarations(in: Self.skeleton)
        XCTAssertEqual(declared.map(\.name), ["step1", "step2", "main"])
        XCTAssertEqual(declared.first?.statement, "(p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p")
    }

    func testTheProbeMapsWhatMainUses() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(true), "sorries": .array([]), "messages": .array([
            .object(["severity": .string("info"), "text": .string("manicule-edge _private.0.main._proof_1 _private.0.step3\nmanicule-edge _private.0.step3 _private.0.step1\nmanicule-edge _private.0.step1._proof_1 _private.0.step1")]),
        ])])))
        let graph = LeanProver.localUses(in: check)
        XCTAssertTrue(LeanProver.reaches(graph, from: "main", to: "step1"), "through step3")
        XCTAssertFalse(LeanProver.reaches(graph, from: "main", to: "step2"))
        XCTAssertTrue(LeanProver.probed("x", banning: [], mapping: true).contains("if true then"))
    }

    func testAPlanIsCheckedReviewedAndThenHeldTo() async throws {
        reset([Self.plan("p1", Self.skeleton), Self.agreed, Self.check("c1", Self.departing), Self.check("c2", Self.filledIn),
               Self.answer(proved: true, lean: "")], lean: Self.probing)
        let proof = try finished(try await prover().start(claim: "p² = 2q² makes p and q even", approach: "parity", context: ""))
        XCTAssertTrue(proof.proved)
        XCTAssertEqual(proof.lean, Self.filledIn)
        let review = ProverStubProtocol.proverBodies[1]
        XCTAssertEqual(review["instructions"]?.stringValue, LeanProver.planBrief)
        XCTAssertEqual(review["input"]?.arrayValue?.first?["content"]?.stringValue?.contains("step1 : (p q : ℤ)"), true)
        XCTAssertEqual(try output(2)["accepted"], .bool(true))
        let departed = try output(3)
        XCTAssertEqual(departed["clean"], .bool(false))
        XCTAssertEqual(departed["plan"]?.arrayValue?.first?.stringValue?.hasPrefix("step1's statement differs from the plan"), true)
        XCTAssertNil(try output(4)["plan"], "the filled-in file keeps to the plan")
    }

    func testAPlanWhoseStepIsTheClaimGoesBackWithoutAReview() async throws {
        let claimAsStep = "lemma step1 : Irrational (Real.sqrt 2) := sorry\ntheorem main : Irrational (Real.sqrt 2) := step1"
        reset([Self.plan("p1", claimAsStep), Self.answer(proved: false, lean: "")], lean: Self.probing)
        _ = try await prover().start(claim: "√2 is irrational", approach: "parity", context: "")
        let out = try output(1)
        XCTAssertEqual(out["accepted"], .bool(false))
        XCTAssertEqual(out["problems"]?.arrayValue?.first?.stringValue?.hasPrefix("step1 states the claim itself"), true)
        XCTAssertEqual(ProverStubProtocol.proverBodies.count, 2, "no reviewer was asked")
    }

    func testTheReviewersProblemsSendThePlanBack() async throws {
        let seen = Seen()
        reset([Self.plan("p1", Self.skeleton), Self.verdict(#"{"accepted": false, "problems": ["step2 should come from step1 by the approach's descent."]}"#),
               Self.answer(proved: false, lean: "")], lean: Self.probing)
        _ = try await prover { await seen.add($0) }.start(claim: "c", approach: "descent", context: "")
        let out = try output(2)
        XCTAssertEqual(out["accepted"], .bool(false))
        XCTAssertEqual(out["problems"]?.arrayValue?.first?.stringValue, "step2 should come from step1 by the approach's descent.")
        let notes = await seen.steps.compactMap { step -> String? in if case .note(let text) = step { return text } else { return nil } }
        XCTAssertEqual(notes.first?.hasPrefix("Reworking the plan"), true)
    }

    func testLeansErrorsInAPlanStayWithTheProver() async throws {
        let seen = Seen()
        reset([Self.plan("p1", Self.skeleton), Self.answer(proved: false, lean: "")], lean: { _ in
            #"{"ok":false,"messages":[{"severity":"error","line":3,"text":"unsolved goals"}],"sorries":[],"elapsed_s":0.1}"#
        })
        _ = try await prover { await seen.add($0) }.start(claim: "c", approach: "parity", context: "")
        let out = try output(1)
        XCTAssertEqual(out["problems"]?.arrayValue?.first?.stringValue, "line 3: unsolved goals")
        XCTAssertEqual(ProverStubProtocol.proverBodies.count, 2, "no reviewer for a plan Lean rejects")
        let notes = await seen.steps.filter { if case .note = $0 { return true } else { return false } }
        XCTAssertTrue(notes.isEmpty, "the student isn't shown Lean's errors")
    }

    func testAnEditReplacesDeclarationsByName() throws {
        let file = """
        open Real

        lemma step1 (p : ℤ) : Even (2 * p) := sorry

        /-- The second step. -/
        lemma step2 : True := sorry

        theorem main : True := step2
        """
        let changed = try XCTUnwrap(LeanProver.edited(file, with: """
        lemma helper : 1 = 1 := rfl

        /-- The second step, done. -/
        lemma step2 : True := by
          have := helper
          trivial
        """))
        XCTAssertEqual(changed, """
        open Real

        lemma step1 (p : ℤ) : Even (2 * p) := sorry

        lemma helper : 1 = 1 := rfl

        /-- The second step, done. -/
        lemma step2 : True := by
          have := helper
          trivial

        theorem main : True := step2
        """)
        let added = try XCTUnwrap(LeanProver.edited(file, with: "lemma extra : 2 = 2 := rfl"))
        XCTAssertTrue(added.contains("lemma extra : 2 = 2 := rfl\n\ntheorem main"), "a new lemma goes before main")
        XCTAssertNil(LeanProver.edited(file, with: "by simp"))
    }

    func testErrorsAreLocatedInTheirDeclaration() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(false), "sorries": .array([.object(["line": .number(1), "goal": .string("⊢ Even p")])]),
                                                     "messages": .array([.object(["severity": .string("error"), "line": .number(4), "text": .string("unsolved goals")])])])))
        let file = Self.skeleton.replacingOccurrences(of: "lemma step2 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even q := sorry",
                                                      with: "lemma step2 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even q := by\n  nlinarith")
        let feedback = try JSONValue.parse(Data(LeanProver.feedback(check, file: file).utf8))
        XCTAssertEqual(feedback["errors"]?.arrayValue?.first?.stringValue, "line 4 (main, its line 1): unsolved goals")
        XCTAssertEqual(feedback["declarations"]?["step1"]?.stringValue, "sorry")
        XCTAssertEqual(feedback["declarations"]?["step2"]?.stringValue, "checks")
        XCTAssertEqual(feedback["declarations"]?["main"]?.stringValue, "error")
    }

    func testAfterThePlanOnlyChangesAreSent() async throws {
        let step1 = "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p := by exact parity"
        reset([Self.plan("p1", Self.skeleton), Self.agreed, Self.call("e1", .object(["declarations": .string(step1)]), name: "lean_edit"),
               Self.answer(proved: false, lean: "")], lean: Self.probing)
        _ = try await prover().start(claim: "c", approach: "parity", context: "")
        let sent = try XCTUnwrap(ProverStubProtocol.leanCodes.last)
        XCTAssertEqual(LeanProver.declarations(in: sent).map(\.name), ["step1", "step2", "main"])
        XCTAssertTrue(sent.contains(step1) && sent.contains("Even q := sorry") && !sent.contains("Even p := sorry"), sent)
        let out = try output(3)
        XCTAssertNil(out["plan"], "the edited file keeps to the plan")
        XCTAssertEqual(out["declarations"]?["step2"]?.stringValue, "checks", "the stub reports no sorry")
    }

    func testATryOutLeavesTheFileAlone() async throws {
        let step1 = "lemma step1 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even p := by exact parity"
        reset([Self.plan("p1", Self.skeleton), Self.agreed, Self.check("c1", "example : (2 : ℤ) ∣ 4 := by decide"),
               Self.call("e1", .object(["declarations": .string(step1)]), name: "lean_edit"), Self.answer(proved: false, lean: "")], lean: Self.probing)
        _ = try await prover().start(claim: "c", approach: "parity", context: "")
        XCTAssertNotNil(try output(3)["scratch"])
        let edited = try XCTUnwrap(ProverStubProtocol.leanCodes.last)
        XCTAssertEqual(LeanProver.declarations(in: edited).map(\.name), ["step1", "step2", "main"], "the edit went into the plan's file")
        XCTAssertNil(try output(4)["plan"])
    }

    func testAnEditNeedsAFile() async throws {
        reset([Self.call("e1", .object(["declarations": .string("lemma a : True := trivial")]), name: "lean_edit"), Self.answer(proved: false, lean: "")])
        _ = try await prover().start(claim: "c", approach: "a", context: "")
        XCTAssertNotNil(try output(1)["error"])
        XCTAssertTrue(ProverStubProtocol.leanCodes.isEmpty)
    }

    func testMathlibsProofOfTheClaimIsNamedAndItsUseRefused() async throws {
        reset([Self.plan("p1", Self.skeleton), Self.agreed, Self.check("c1", Self.usingTheClaim), Self.answer(proved: false, lean: "")], lean: Self.probing)
        ProverStubProtocol.search = { _ in #"""
            {"matches":[{"name":"irrational_sqrt_two","statement":"Irrational √2","found_by":["semantic"],"score":0.844},
                        {"name":"irrational_sqrt_natCast_iff","statement":"∀ {n : ℕ}, Irrational √↑n ↔ ¬IsSquare n","found_by":["semantic"],"score":0.663}]}
            """# }
        _ = try await prover().start(claim: "c", approach: "parity", context: "")
        XCTAssertEqual(ProverStubProtocol.searches.first?["query"]?.stringValue, "∀ (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2), Even p ∧ Even q")
        XCTAssertEqual(try output(2)["mathlib_has"]?.arrayValue?.count, 1, "only the close match")
        let used = try output(3)
        XCTAssertEqual(used["clean"], .bool(false))
        XCTAssertEqual(used["not_allowed"]?.arrayValue?.first?.stringValue?.hasPrefix("step1 uses irrational_sqrt_two"), true)
    }

    func testAProofWithNoPlanIsAskedForOne() async throws {
        reset([Self.check("c1", Self.filledIn), Self.answer(proved: true, lean: ""), Self.plan("p1", Self.filledIn), Self.agreed,
               Self.answer(proved: true, lean: "")], lean: Self.probing)
        let proof = try finished(try await prover().start(claim: "c", approach: "parity", context: ""))
        XCTAssertTrue(proof.proved)
        XCTAssertEqual(try output(1)["plan"]?.stringValue?.hasPrefix("No plan agreed yet"), true)
        XCTAssertEqual(ProverStubProtocol.proverBodies[2]["input"]?.arrayValue?.first?["content"]?.stringValue?.contains("call set_plan") ?? false
                       || ProverStubProtocol.proverBodies[2]["input"]?.arrayValue?.first?["content"]?.stringValue?.contains("Call set_plan") ?? false, true)
    }

    func testAnAnswerToAQuestionBecomesPartOfTheAgreedApproach() async throws {
        reset([Self.call("q1", .object(["question": .string("Parity fails here. Try descent instead?")]), name: "ask_user"),
               Self.plan("p1", Self.skeleton), Self.agreed, Self.answer(proved: false, lean: "")], lean: Self.probing)
        let prover = prover()
        _ = try await prover.start(claim: "c", approach: "parity", context: "")
        _ = try await prover.answer("Yes, use descent.")
        let review = ProverStubProtocol.proverBodies[2]["input"]?.arrayValue?.first?["content"]?.stringValue ?? ""
        XCTAssertTrue(review.contains("The student answered: Yes, use descent."))
    }

    func testMainsBindersBecomeAForAll() {
        XCTAssertEqual(LeanProver.conclusion(of: "Irrational (Real.sqrt 2)"), "Irrational (Real.sqrt 2)")
        XCTAssertEqual(LeanProver.conclusion(of: "(p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : Even (p ^ 2)"),
                       "∀ (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2), Even (p ^ 2)")
        XCTAssertEqual(LeanProver.conclusion(of: "∀ x : ℝ, 0 ≤ x ^ 2"), "∀ x : ℝ, 0 ≤ x ^ 2", "a ∀'s colon isn't a binder's")
    }

    func testTheProbeNamesTheDeclarationThatUsesALemma() throws {
        let check = try XCTUnwrap(LeanCheck(.object(["ok": .bool(true), "sorries": .array([]), "messages": .array([
            .object(["severity": .string("info"), "line": .number(9), "text": .string("manicule-uses _private.0.step2 irrational_sqrt_natCast_iff\nmanicule-uses _private.0.step2._proof_1 irrational_sqrt_natCast_iff")]),
        ])])))
        let uses = LeanProver.offLimitUses(in: check)
        XCTAssertEqual(uses.map(\.declaration), ["step2"])
        XCTAssertEqual(uses.map(\.lemma), ["irrational_sqrt_natCast_iff"])
        XCTAssertEqual(LeanProver.probed("x", banning: []), "x", "nothing banned, nothing added")
        XCTAssertTrue(LeanProver.probed("x", banning: ["a.b", "not a name"]).contains("[`a.b]"))
    }

    func testProgressReachesThePanel() async throws {
        reset([Self.call("p1", .object(["text": .string("Plan: parity of $p$ and $q$.")]), name: "show_progress"),
               Self.check("c1", "x"), Self.answer(proved: false, lean: "")])
        let seen = Seen()
        _ = try await prover { await seen.add($0) }.start(claim: "c", approach: "a", context: "")
        let steps = await seen.steps
        XCTAssertEqual(steps, [.note("Plan: parity of $p$ and $q$."), .checking(1)])
    }

    @MainActor
    func testTheVoiceModelIsToldToHandProofsOver() {
        let with = TutorSession.instructions(for: .assistant, checksInLean: true, provesInLean: true)
        XCTAssertTrue(with.contains("prove_in_lean"))
        XCTAssertFalse(TutorSession.instructions(for: .assistant, checksInLean: true, provesInLean: false).contains("prove_in_lean"))
    }
}

private actor Seen {
    var steps: [LeanProver.Progress] = []
    func add(_ step: LeanProver.Progress) { steps.append(step) }
}
