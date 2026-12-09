import Foundation

/// A proof a stronger model worked out with Lean: the informal steps for the user, and the Lean the app checked itself.
struct LeanProof: Sendable, Hashable {
    struct Step: Sendable, Hashable {
        /// The step as the user reads it: words, with maths between dollar signs.
        let tex: String
        /// The Lean lemma that checks it, such as step2.
        let lemma: String?
    }

    /// True only when the app's own check of `lean` passed: no errors, no sorry, nothing forbidden, and a theorem main.
    let proved: Bool
    /// The Lean statement of the main theorem, for the user to compare with what they meant.
    let statement: String
    let steps: [Step]
    let lean: String
    let summary: String
    /// Which step didn't check, and why, when the proof isn't done.
    let failedStep: String?
    /// How many times the prover called Lean.
    let checks: Int
}

/// Works out a proof with a reasoning model that checks its Lean as it goes. The model writes one lemma per step of
/// the agreed argument and assembles `theorem main` from them, calling lean_check until the file compiles cleanly or it
/// runs out of rounds; the app then checks the final file itself rather than take the model's word for it.
struct LeanProver: Sendable {
    /// A capable reasoning model on the OpenAI API, used until Settings › Lean names another.
    static let defaultModel = "gpt-5.5"
    static let modelKey = "lean.prover.model"

    static var model: String {
        let set = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return set.isEmpty ? defaultModel : set
    }

    /// Ready when Lean is set up and there is an OpenAI key to think with.
    static var isAvailable: Bool { LeanSettings.isConfigured && AIKeys.read(.openAI) != nil }

    let lean: LeanClient
    let key: String
    var model: String = LeanProver.model
    var base = URL(string: "https://api.openai.com/v1")!
    var session: URLSession = .shared
    /// The most Lean checks one proof may take.
    var maxChecks = 12
    /// When to stop asking for more checks and take the best attempt.
    var timeLimit: Duration = .seconds(300)
    var effort = "medium"

    // MARK: Proving

    /// Proves `claim` by `approach`, reporting each check through `progress`.
    func prove(claim: String, approach: String, context: String,
               progress: @Sendable (Int) async -> Void = { _ in }) async throws -> LeanProof {
        let clock = ContinuousClock(), started = clock.now
        var checks = 0
        var reply = try await respond(Self.firstRequest(model: model, effort: effort, claim: claim, approach: approach, context: context))
        var rounds = 0
        while true {
            let calls = Self.functionCalls(in: reply)
            // A model that keeps calling after the tool is taken away is cut off; its last answer, if any, stands.
            rounds += 1
            if calls.isEmpty || rounds > maxChecks + 3 { break }
            let outOfTime = clock.now - started > timeLimit
            var outputs: [JSONValue] = []
            for call in calls {
                let output: String
                if checks >= maxChecks || outOfTime {
                    output = #"{"stop": "No more checks are allowed. Reply now with the JSON object, proved false unless the last check was clean."}"#
                } else if let code = call.code {
                    checks += 1
                    await progress(checks)
                    output = (try? await lean.check(code, attempts: 3)).map(Self.feedback)
                        ?? #"{"error": "Lean couldn't run that check. Try again once; if it fails again, reply with the JSON object."}"#
                } else {
                    output = #"{"error": "lean_check takes {\"code\": \"<Lean>\"}."}"#
                }
                outputs.append(.object(["type": .string("function_call_output"), "call_id": .string(call.id), "output": .string(output)]))
            }
            guard let id = reply["id"]?.stringValue else { throw AIFailure(message: String(localized: "The prover's reply had no id.")) }
            let finishing = checks >= maxChecks || outOfTime
            reply = try await respond(Self.nextRequest(model: model, effort: effort, previous: id, outputs: outputs, finishing: finishing))
        }
        let answer = Self.finalAnswer(in: reply)
        return try await accepted(answer, checks: checks)
    }

    /// The model's answer, kept as proved only if Lean, asked again by the app, agrees.
    private func accepted(_ answer: JSONValue?, checks: Int) async throws -> LeanProof {
        guard let answer else { throw AIFailure(message: String(localized: "The prover gave no answer.")) }
        let lean = answer["lean"]?.stringValue ?? ""
        let steps = (answer["steps"]?.arrayValue ?? []).compactMap { step -> LeanProof.Step? in
            guard let tex = step["tex"]?.stringValue, !tex.isEmpty else { return nil }
            return LeanProof.Step(tex: tex, lemma: step["lemma"]?.stringValue)
        }
        var failed = answer["failed_step"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        var proved = false
        if answer["proved"]?.boolValue == true {
            if let problem = Self.problem(in: lean) {
                failed = problem
            } else if let check = try? await self.lean.check(lean, attempts: 3), check.isClean {
                proved = true
            } else {
                failed = String(localized: "Lean didn't accept the final proof when the app checked it again.")
            }
        }
        return LeanProof(proved: proved, statement: answer["statement"]?.stringValue ?? Self.mainStatement(in: lean) ?? "",
                         steps: steps, lean: lean, summary: answer["summary"]?.stringValue ?? "", failedStep: proved ? nil : failed,
                         checks: checks)
    }

    private func respond(_ body: JSONValue) async throws -> JSONValue {
        var request = URLRequest(url: base.appending(path: "responses"), timeoutInterval: 240)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.serialized(pretty: false)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AIFailure(message: AIClient.problem(in: data, status: status)) }
        let reply = try JSONValue.parse(data)
        if reply["status"]?.stringValue == "failed" {
            throw AIFailure(message: reply["error"]?["message"]?.stringValue ?? String(localized: "The prover failed."))
        }
        return reply
    }

    // MARK: Requests

    static let brief = """
    You prove mathematics in Lean 4 with Mathlib for a student, who will read your proof step by step. Check your Lean \
    with the lean_check tool. Its imports are fixed (Mathlib.Tactic and Mathlib.Analysis.SpecialFunctions.Integrals.Basic): \
    write no import or module lines. Nothing carries over between checks, so send the whole file every time.

    Follow the approach you are given. Write one lemma per step of the informal argument, named step1, step2 and so on, each \
    with the hypotheses it needs, as a student would write the steps; then theorem main, stating the claim, proved from the \
    steps. Don't prove main, or a step, by a Mathlib theorem that is the claim itself: the point is the argument. Inside a \
    step, Mathlib lemmas and automation are welcome. Never guess a lemma's name: use exact?, apply? or simp? in that step \
    and Lean's "Try this" message gives the name; then write it in. Don't use sorry, admit, axiom or native_decide.

    Check early and after every change. Read Lean's errors, fix the step they point to, and check again. If a step won't \
    go through, split it into smaller steps or prove it another way that still fits the approach.

    When the whole file checks with no errors and no sorry, or you can't make more progress, reply with only a JSON \
    object and no tool call: {"proved": true or false, "statement": "the Lean statement of main", "steps": [{"lemma": \
    "step2", "tex": "..."}], "lean": "the whole file as last checked", "failed_step": "when not proved: which step \
    didn't check and why, in a sentence", "summary": "one or two sentences on what was proved and how"}. Set proved to \
    true only if your last check of exactly that file was clean.

    The steps are the proof the student reads, not a list of your lemmas: write it as a mathematician would on paper, \
    following the agreed approach, in words with maths between dollar signs, one step per entry, each saying what is \
    claimed and why. Every step must be backed by the Lean you checked; give the lemma that checks it. Leave out what \
    only Lean needs, such as casts between number types, natAbs or unfolding definitions, or fold it into the step it \
    serves. Use the student's notation, and no Lean names.
    """

    static let tool: JSONValue = .object([
        "type": .string("function"),
        "name": .string("lean_check"),
        "description": .string("Compile Lean 4 code against Mathlib. Returns ok, Lean's errors with their lines, the goals left at each sorry, and Lean's info messages, including \"Try this\" suggestions from exact? and apply?."),
        "parameters": .object([
            "type": .string("object"),
            "properties": .object(["code": .object(["type": .string("string"), "description": .string("The whole Lean file, with no import lines.")])]),
            "required": .array([.string("code")]),
            "additionalProperties": .bool(false),
        ]),
        "strict": .bool(true),
    ])

    static func firstRequest(model: String, effort: String, claim: String, approach: String, context: String) -> JSONValue {
        var asked = "Prove: \(claim)\n\nApproach: \(approach.isEmpty ? "the most natural one for a student" : approach)"
        if !context.isEmpty { asked += "\n\nWhat the conversation makes relevant: \(context)" }
        return .object([
            "model": .string(model),
            "instructions": .string(brief),
            "input": .array([.object(["role": .string("user"), "content": .string(asked)])]),
            "tools": .array([tool]),
            "reasoning": .object(["effort": .string(effort)]),
        ])
    }

    /// Hands back Lean's results. `finishing` takes the tool away, so the next reply must be the answer.
    static func nextRequest(model: String, effort: String, previous: String, outputs: [JSONValue], finishing: Bool) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "instructions": .string(brief),
            "previous_response_id": .string(previous),
            "input": .array(outputs),
            "tools": .array([tool]),
            "reasoning": .object(["effort": .string(effort)]),
        ]
        if finishing { body["tool_choice"] = .string("none") }
        return .object(body)
    }

    // MARK: Replies

    struct Call: Sendable, Hashable {
        let id: String
        let code: String?
    }

    static func functionCalls(in reply: JSONValue) -> [Call] {
        (reply["output"]?.arrayValue ?? []).compactMap { item in
            guard item["type"]?.stringValue == "function_call", item["name"]?.stringValue == "lean_check",
                  let id = item["call_id"]?.stringValue else { return nil }
            let arguments = item["arguments"]?.stringValue.flatMap { try? JSONValue.parse(Data($0.utf8)) }
            return Call(id: id, code: arguments?["code"]?.stringValue)
        }
    }

    /// The JSON object in the reply's text.
    static func finalAnswer(in reply: JSONValue) -> JSONValue? {
        let text = (reply["output"]?.arrayValue ?? [])
            .filter { $0["type"]?.stringValue == "message" }
            .flatMap { $0["content"]?.arrayValue ?? [] }
            .compactMap { $0["type"]?.stringValue == "output_text" ? $0["text"]?.stringValue : nil }
            .joined()
        return AIClient.jsonObject(in: text)
    }

    /// What the prover learns from one check: enough of every error to fix it, the open goals, and Lean's suggestions.
    static func feedback(_ check: LeanCheck) -> String {
        func located(_ line: Int?, _ text: String, limit: Int) -> JSONValue {
            .string((line.map { "line \($0): " } ?? "") + String(text.prefix(limit)))
        }
        var out: [String: JSONValue] = ["ok": .bool(check.ok), "clean": .bool(check.isClean)]
        let errors = check.messages.filter(\.isError).prefix(10).map { located($0.line, $0.text, limit: 1_500) }
        if !errors.isEmpty { out["errors"] = .array(Array(errors)) }
        let goals = check.sorries.prefix(5).map { located($0.line, $0.goal, limit: 1_000) }
        if !goals.isEmpty { out["sorry_goals"] = .array(Array(goals)) }
        let hints = check.messages.filter { $0.severity == "info" && $0.text.contains("Try this") }.prefix(10)
            .map { located($0.line, $0.text, limit: 600) }
        if !hints.isEmpty { out["suggestions"] = .array(Array(hints)) }
        if check.timedOut { out["timed_out"] = .bool(true) }
        return (try? JSONValue.object(out).serialized(pretty: false)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Why the final file can't count as a proof whatever Lean says, or nil.
    static func problem(in lean: String) -> String? {
        if lean.isEmpty { return String(localized: "The prover gave no Lean.") }
        let banned = ["sorry", "admit", "axiom", "native_decide", "implemented_by", "extern", "unsafe", "opaque"]
        if let word = banned.first(where: { lean.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }) {
            return String(localized: "The proof uses \(word), which doesn't count as a proof.")
        }
        if mainStatement(in: lean) == nil { return String(localized: "The Lean has no theorem main.") }
        return nil
    }

    /// The statement of `theorem main`, from its name to `:=`.
    static func mainStatement(in lean: String) -> String? {
        guard let start = lean.range(of: #"theorem\s+main\b"#, options: .regularExpression) else { return nil }
        let rest = lean[start.upperBound...]
        guard let end = rest.range(of: ":=") else { return nil }
        var statement = rest[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        if statement.hasPrefix(":") { statement = String(statement.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return statement.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }
}
