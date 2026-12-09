import Foundation

/// A proof a stronger model worked out with Lean: the informal steps for the user, and the Lean the app checked itself.
struct LeanProof: Sendable, Hashable {
    struct Step: Sendable, Hashable {
        /// What the step establishes, in a few words, for the outline: "$p$ is even".
        let title: String
        /// The step as the user reads it: words, with maths between dollar signs.
        let tex: String
        /// What the step establishes, stated precisely in ordinary notation (quantifiers, sets), as its Lean lemma says it.
        var formal: String = ""
        /// The Lean lemma that checks it, such as step2.
        let lemma: String?
    }

    /// The proof's key insight in one sentence, said and shown first.
    var idea: String = ""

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

    /// The Lean for one step: the declaration named `lemma`, up to the next declaration.
    func source(of lemma: String) -> String? {
        let lines = lean.components(separatedBy: "\n")
        let starts = #"^(?:@\[[^\]]*\]\s*)?(?:private\s+|protected\s+)?(?:theorem|lemma|example|def|instance|abbrev)\b"#
        guard let first = lines.firstIndex(where: {
            $0.range(of: #"^(?:@\[[^\]]*\]\s*)?(?:private\s+|protected\s+)?(?:theorem|lemma)\s+\#(NSRegularExpression.escapedPattern(for: lemma))\b"#,
                     options: .regularExpression) != nil
        }) else { return nil }
        var end = first + 1
        while end < lines.count, lines[end].range(of: starts, options: .regularExpression) == nil { end += 1 }
        return lines[first..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Works out a proof with a reasoning model, in a loop the way a coding agent works: it plans, checks its Lean, searches
/// Mathlib for the lemmas it needs instead of guessing their names, reports progress for the user to see, and asks the
/// user when it needs a decision. It keeps going until Lean accepts the whole file or its time runs out, and the app
/// checks the final file itself rather than take the model's word for it.
///
/// The loop pauses at a question: `start` or `answer` returns `.question`, and `answer` carries on from there.
actor LeanProver {
    /// A capable reasoning model on the OpenAI API, used until Settings › Lean names another.
    static let defaultModel = "gpt-5.5"
    static let modelKey = "lean.prover.model"
    /// Whether the prover asks OpenAI for priority processing: faster answers at a higher price per token.
    static let priorityKey = "lean.prover.priority"
    static var usesPriority: Bool { UserDefaults.standard.bool(forKey: priorityKey) }

    static var model: String {
        let set = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return set.isEmpty ? defaultModel : set
    }

    /// Ready when Lean is set up and there is an OpenAI key to think with.
    static var isAvailable: Bool { LeanSettings.isConfigured && AIKeys.read(.openAI) != nil }

    enum Outcome: Sendable {
        case finished(LeanProof)
        /// The prover needs the user to decide something; `answer` carries on with their reply.
        case question(String)
    }

    /// What the prover is doing, for the panel.
    enum Progress: Sendable, Equatable {
        case checking(Int)
        case searching(String)
        /// A line the prover wrote for the user: its plan, a step that went through, what it is trying now.
        case note(String)
    }

    struct Budget: Sendable {
        /// The most Lean checks one proof may take.
        var checks = 40
        /// Working time, not counting time spent waiting for the user.
        var time: Duration = .seconds(480)
        /// How hard the model reasons when planning, and when fixing a step after Lean's reply.
        var planningEffort = "medium"
        var fixingEffort = "low"
        /// OpenAI's service tier, "priority" for faster answers, or nil for the account's default.
        var serviceTier: String? = LeanProver.usesPriority ? "priority" : nil
    }

    let lean: LeanClient
    let key: String
    let model: String
    let base: URL
    let session: URLSession
    let budget: Budget
    private let progress: @Sendable (Progress) async -> Void

    private var previous: String?
    private var checks = 0
    private var working: Duration = .zero
    /// Results for the calls answered before a question, sent with the user's answer.
    private var held: [JSONValue] = []
    /// The last file Lean accepted cleanly, which the final answer refers to rather than writing out again.
    private var lastClean: String?
    /// The last file the prover checked, clean or not, for a final answer that isn't a proof.
    private var lastChecked: String?
    private var asking: String?

    init(lean: LeanClient, key: String, model: String = LeanProver.model, base: URL = URL(string: "https://api.openai.com/v1")!,
         session: URLSession = .shared, budget: Budget = Budget(), progress: @escaping @Sendable (Progress) async -> Void = { _ in }) {
        self.lean = lean
        self.key = key
        self.model = model
        self.base = base
        self.session = session
        self.budget = budget
        self.progress = progress
    }

    // MARK: Proving

    func start(claim: String, approach: String, context: String) async throws -> Outcome {
        let first = Self.firstRequest(model: model, effort: budget.planningEffort, claim: claim, approach: approach, context: context)
        return try await run(from: try await timed { try await self.respond(first) })
    }

    /// Carries on after a question with the user's answer.
    func answer(_ text: String) async throws -> Outcome {
        guard let call = asking, let previous else { throw AIFailure(message: String(localized: "The prover isn't waiting for an answer.")) }
        asking = nil
        let outputs = held + [Self.output(call, #"{"answer": \#(Self.quoted(text))}"#)]
        held = []
        let next = Self.nextRequest(model: model, effort: budget.planningEffort, previous: previous, outputs: outputs, finishing: false)
        return try await run(from: try await timed { try await self.respond(next) })
    }

    private func run(from first: JSONValue) async throws -> Outcome {
        var reply = first
        var rounds = 0
        while true {
            let calls = Self.functionCalls(in: reply)
            rounds += 1
            // A model that keeps calling after its tools are taken away is cut off; its last answer, if any, stands.
            guard !calls.isEmpty, rounds <= budget.checks + 20 else { break }
            guard let id = reply["id"]?.stringValue else { throw AIFailure(message: String(localized: "The prover's reply had no id.")) }
            previous = id
            let finishing = isSpent
            var outputs: [JSONValue] = []
            var question: (call: String, text: String)?
            let searched = finishing ? [:] : await searchTogether(calls.filter { $0.name == "search_mathlib" })
            for call in calls {
                if let result = searched[call.id] {
                    outputs.append(Self.output(call.id, result))
                    continue
                }
                if call.name == "ask_user", question == nil, !finishing, let text = call.arguments["question"]?.stringValue, !text.isEmpty {
                    question = (call.id, text)
                    continue
                }
                outputs.append(Self.output(call.id, await perform(call, finishing: finishing)))
            }
            if let question {
                held = outputs
                asking = question.call
                return .question(question.text)
            }
            let next = Self.nextRequest(model: model, effort: budget.fixingEffort, previous: id, outputs: outputs, finishing: finishing || isSpent)
            reply = try await timed { try await self.respond(next) }
        }
        return .finished(try await accepted(Self.finalAnswer(in: reply)))
    }

    static func seconds(_ duration: Duration) -> String {
        String(format: "%.1f", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    /// A request with the service tier set, when one is asked for.
    static func tiered(_ body: JSONValue, _ tier: String?) -> JSONValue {
        guard let tier, case .object(var fields) = body else { return body }
        fields["service_tier"] = .string(tier)
        return .object(fields)
    }

    /// One line for the log about a model call: how long it took, how hard it thought, and what it asked for.
    static func roundLog(_ reply: JSONValue, effort: String, took: Duration) -> String {
        let usage = reply["usage"]
        let thought = usage?["output_tokens_details"]?["reasoning_tokens"]?.intValue ?? 0
        let wrote = usage?["output_tokens"]?.intValue ?? 0
        let read = usage?["input_tokens"]?.intValue ?? 0
        let cached = usage?["input_tokens_details"]?["cached_tokens"]?.intValue ?? 0
        let calls = functionCalls(in: reply).map(\.name)
        let tier = reply["service_tier"]?.stringValue.map { ", \($0) tier" } ?? ""
        return String(format: "Prover round: %@ s at %@ effort%@, %d tokens read (%d cached), %d written (%d thinking); ",
                      seconds(took), effort, tier, read, cached, wrote, thought) + (calls.isEmpty ? "answered." : "calls \(calls.joined(separator: ", ")).")
    }

    private var isSpent: Bool { checks >= budget.checks || working >= budget.time }

    /// Carries out one tool call and gives the result the model reads.
    private func perform(_ call: Call, finishing: Bool) async -> String {
        if finishing {
            return #"{"stop": "Time's up. Reply now with the JSON object, proved false unless your last check of exactly that file was clean."}"#
        }
        switch call.name {
        case "lean_check":
            guard let code = call.arguments["code"]?.stringValue else { return #"{"error": "lean_check takes {\"code\": \"<Lean>\"}."}"# }
            checks += 1
            let number = checks
            await progress(.checking(number))
            let clock = ContinuousClock(), started = clock.now
            let result: String = await timed {
                guard let check = try? await self.lean.check(code, attempts: 3) else {
                    return #"{"error": "Lean couldn't run that check. Try once more; if it fails again, reply with the JSON object."}"#
                }
                self.remember(code, clean: check.isClean)
                return Self.feedback(check, suggestions: await self.lean.suggestions(for: check))
            }
            await TutorLog.write("Prover check \(number): \(Self.seconds(clock.now - started)) s in Lean, with any name search.")
            return result
        case "search_mathlib":
            // Answered with the round's other searches, in searchTogether.
            return #"{"error": "The search couldn't run. Try again, or use exact? in the step."}"#
        case "show_progress":
            let text = call.arguments["text"]?.stringValue ?? ""
            if !text.isEmpty { await progress(.note(text)) }
            return #"{"shown": true}"#
        case "ask_user":
            return #"{"error": "Ask one question at a time."}"#
        default:
            return #"{"error": "There is no tool called \#(call.name)."}"#
        }
    }

    /// Answers every search_mathlib call of a round in one pass over Mathlib, since the pass is what takes the time.
    /// Calls with fragments that can't be searched get an error of their own.
    private func searchTogether(_ calls: [Call]) async -> [String: String] {
        guard !calls.isEmpty else { return [:] }
        var results: [String: String] = [:]
        var asked: [(call: Call, fragments: [String])] = []
        for call in calls {
            let fragments = (call.arguments["fragments"]?.arrayValue ?? []).compactMap(\.stringValue)
            if let cleaned = Self.cleaned(fragments) {
                asked.append((call, cleaned))
            } else {
                results[call.id] = #"{"error": "Give one to four name fragments of letters, digits, dots and underscores, such as [\"even\", \"pow\"]."}"#
            }
        }
        guard !asked.isEmpty else { return results }
        await progress(.searching(asked.map { $0.fragments.joined(separator: " ") }.joined(separator: "; ")))
        let clock = ContinuousClock(), started = clock.now
        do {
            let found = try await timed { try await self.lean.findNames(asked.map(\.fragments)) }
            await TutorLog.write("Prover search: \(asked.count) quer\(asked.count == 1 ? "y" : "ies") in \(Self.seconds(clock.now - started)) s, \(found.indexed ? "from the index" : "through Lean").")
            for (index, entry) in asked.enumerated() {
                results[entry.call.id] = Self.searchResults(found.hits.indices.contains(index) ? found.hits[index] : [])
            }
        } catch {
            for entry in asked {
                results[entry.call.id] = Self.encoded(.object(["error": .string("The search couldn't run (\(error.localizedDescription)). Try again, or use exact? in the step.")]))
            }
        }
        return results
    }

    private func remember(_ code: String, clean: Bool) {
        lastChecked = code
        if clean { lastClean = code }
    }

    /// Runs `work`, counting its time against the budget.
    private func timed<T>(_ work: () async throws -> T) async rethrows -> T {
        let clock = ContinuousClock(), started = clock.now
        defer { working += clock.now - started }
        return try await work()
    }

    /// The model's answer, kept as proved only if Lean, asked again by the app, agrees.
    private func accepted(_ answer: JSONValue?) async throws -> LeanProof {
        guard let answer else { throw AIFailure(message: String(localized: "The prover gave no answer.")) }
        // The answer refers to the last clean file rather than repeating it; an answer that does write one out is kept.
        let written = answer["lean"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let code = written ?? (answer["proved"]?.boolValue == true ? lastClean : lastChecked) ?? ""
        let steps = (answer["steps"]?.arrayValue ?? []).compactMap { step -> LeanProof.Step? in
            guard let tex = step["tex"]?.stringValue, !tex.isEmpty else { return nil }
            let title = step["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? Self.firstSentence(of: tex)
            return LeanProof.Step(title: title, tex: tex, formal: step["formal"]?.stringValue ?? "", lemma: step["lemma"]?.stringValue)
        }
        var failed = answer["failed_step"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        var proved = false
        if answer["proved"]?.boolValue == true {
            if let problem = Self.problem(in: code) {
                failed = problem
            } else if let check = try? await lean.check(code, attempts: 3), check.isClean {
                proved = true
            } else {
                failed = String(localized: "Lean didn't accept the final proof when the app checked it again.")
            }
        }
        var proof = LeanProof(proved: proved, statement: answer["statement"]?.stringValue ?? Self.mainStatement(in: code) ?? "",
                              steps: steps, lean: code, summary: answer["summary"]?.stringValue ?? "", failedStep: proved ? nil : failed,
                              checks: checks)
        proof.idea = answer["idea"]?.stringValue ?? ""
        return proof
    }

    /// The first sentence of a step, for an outline the prover didn't give a title for.
    static func firstSentence(of text: String) -> String {
        let end = text.range(of: #"[.;:](\s|$)"#, options: .regularExpression)?.lowerBound ?? text.endIndex
        let sentence = String(text[..<end])
        return sentence.count > 90 ? String(sentence.prefix(87)) + "…" : sentence
    }

    private func respond(_ body: JSONValue) async throws -> JSONValue {
        let clock = ContinuousClock(), started = clock.now
        var request = URLRequest(url: base.appending(path: "responses"), timeoutInterval: 240)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try Self.tiered(body, budget.serviceTier).serialized(pretty: false)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AIFailure(message: AIClient.problem(in: data, status: status)) }
        let reply = try JSONValue.parse(data)
        if reply["status"]?.stringValue == "failed" {
            throw AIFailure(message: reply["error"]?["message"]?.stringValue ?? String(localized: "The prover failed."))
        }
        await TutorLog.write(Self.roundLog(reply, effort: body["reasoning"]?["effort"]?.stringValue ?? "", took: clock.now - started))
        return reply
    }

    // MARK: Requests

    static let brief = """
    You prove mathematics in Lean 4 with Mathlib for a student, who will read your proof step by step. You work in a loop \
    with tools, the way a careful engineer works: plan, try, read what Lean says, fix, and keep going until Lean accepts \
    the whole proof. Don't give up while you have time; when one route is stuck, split the step or try another way that \
    still fits the approach.

    Tools: lean_check compiles a whole Lean file (imports are fixed to Mathlib.Tactic and \
    Mathlib.Analysis.SpecialFunctions.Integrals.Basic: write no import or module lines; nothing carries over between \
    checks, so send the whole file every time). search_mathlib lists Mathlib theorems whose names contain all the \
    fragments you give, with their statements: use it instead of guessing a lemma's name. Inside a step, exact?, apply? \
    and rw? also find lemmas, and Lean's "Try this" message gives the name. show_progress puts a short line in front of \
    the student: say your plan once you have one, and then what changed at each milestone (a step that went through, a \
    step you are rethinking), not every check. ask_user asks the student a question and waits: use it only when you need \
    a decision only they can make, such as which of two approaches, or when the approach they chose can't work; never to \
    ask permission to carry on.

    Follow the approach you are given. Write one lemma per step of the informal argument, named step1, step2 and so on, \
    each with the hypotheses it needs; then theorem main, stating the claim, proved from the steps. Don't prove main, or a \
    step, by a Mathlib theorem that is the claim itself: the point is the argument. Inside a step, Mathlib lemmas and \
    automation are welcome. Don't use sorry, admit, axiom or native_decide.

    When the whole file checks with no errors and no sorry, or your time is up, reply with only a JSON object and no tool \
    call: {"proved": true or false, "statement": "the Lean statement of main", "idea": "...", "steps": [{"lemma": "step2", \
    "title": "...", "tex": "...", "formal": "..."}], "failed_step": "when not proved: which step didn't check and why, in \
    a sentence", "summary": "one or two sentences on what was proved and how"}. Don't write the Lean out again: the app \
    keeps the last file Lean accepted cleanly, and that is the proof. Set proved to true only if that file proves main; \
    the lemmas your steps name must be the ones in it.

    The steps are the proof the student reads, not a list of your lemmas: write it as a mathematician would on paper, \
    following the agreed approach, in words with maths between dollar signs, one step per entry, each saying what is \
    claimed and why. Every step must be backed by the Lean you checked; give the lemma that checks it. Leave out what \
    only Lean needs, such as casts between number types, natAbs or unfolding definitions, or fold it into the step it \
    serves. Use the student's notation, and no Lean names.

    The student sees the proof as an outline first and opens a step for its detail, so: idea is the key insight in one \
    sentence, the thing to remember, such as "If $\\sqrt 2 = p/q$ in lowest terms, parity forces both $p$ and $q$ to be \
    even."; each title says what the step establishes in a few words, such as "$p$ is even"; each tex is the step in full; \
    each formal is what the step establishes as a precise statement in ordinary mathematical notation, with its \
    hypotheses, quantifiers and set notation as they apply, between dollar signs, saying exactly what its Lean lemma \
    says, such as "$\\forall p, q \\in \\mathbb{Z},\\ p^2 = 2q^2 \\implies 2 \\mid p$".
    """

    private static func function(_ name: String, _ about: String, _ properties: [String: JSONValue], required: [String]) -> JSONValue {
        .object([
            "type": .string("function"),
            "name": .string(name),
            "description": .string(about),
            "parameters": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map { .string($0) }),
                "additionalProperties": .bool(false),
            ]),
            "strict": .bool(true),
        ])
    }

    static let tools: [JSONValue] = [
        function("lean_check", "Compile a whole Lean 4 file against Mathlib. Returns ok, Lean's errors with their lines, the goals left at each sorry, and Lean's \"Try this\" suggestions.",
                 ["code": .object(["type": .string("string"), "description": .string("The whole Lean file, with no import lines.")])], required: ["code"]),
        function("search_mathlib", "List up to 25 Mathlib theorems and definitions whose full names contain every fragment, ignoring case, shortest names first, with their statements. Fast: search as often as you need.",
                 ["fragments": .object(["type": .string("array"), "items": .object(["type": .string("string")]),
                                        "description": .string("One to four fragments of a name, such as [\"int\", \"even\", \"pow\"] or [\"dvd_of_dvd_pow\"].")])],
                 required: ["fragments"]),
        function("show_progress", "Show the student one short line about where the proof stands.",
                 ["text": .object(["type": .string("string"), "description": .string("One sentence, in words, with maths between dollar signs.")])], required: ["text"]),
        function("ask_user", "Ask the student a question and wait for the answer. Only for a decision that is theirs to make.",
                 ["question": .object(["type": .string("string"), "description": .string("The question, short enough to say aloud, with the choices if there are any.")])],
                 required: ["question"]),
    ]

    static func firstRequest(model: String, effort: String, claim: String, approach: String, context: String) -> JSONValue {
        var asked = "Prove: \(claim)\n\nApproach: \(approach.isEmpty ? "the most natural one for a student" : approach)"
        if !context.isEmpty { asked += "\n\nWhat the conversation makes relevant: \(context)" }
        return .object([
            "model": .string(model),
            "instructions": .string(brief),
            "input": .array([.object(["role": .string("user"), "content": .string(asked)])]),
            "tools": .array(tools),
            "reasoning": .object(["effort": .string(effort)]),
        ])
    }

    /// Hands back the tools' results. `finishing` takes the tools away, so the next reply must be the answer.
    static func nextRequest(model: String, effort: String, previous: String, outputs: [JSONValue], finishing: Bool) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "instructions": .string(brief),
            "previous_response_id": .string(previous),
            "input": .array(outputs),
            "tools": .array(tools),
            "reasoning": .object(["effort": .string(effort)]),
        ]
        if finishing { body["tool_choice"] = .string("none") }
        return .object(body)
    }

    static func output(_ call: String, _ text: String) -> JSONValue {
        .object(["type": .string("function_call_output"), "call_id": .string(call), "output": .string(text)])
    }

    private static func quoted(_ text: String) -> String {
        (try? JSONValue.string(text).serialized(pretty: false)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    // MARK: Replies

    struct Call: Sendable, Hashable {
        let id: String
        let name: String
        let arguments: [String: JSONValue]
    }

    static func functionCalls(in reply: JSONValue) -> [Call] {
        (reply["output"]?.arrayValue ?? []).compactMap { item in
            guard item["type"]?.stringValue == "function_call", let name = item["name"]?.stringValue,
                  let id = item["call_id"]?.stringValue else { return nil }
            let arguments = item["arguments"]?.stringValue.flatMap { try? JSONValue.parse(Data($0.utf8)) }?.objectValue ?? [:]
            return Call(id: id, name: name, arguments: arguments)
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
    static func feedback(_ check: LeanCheck, suggestions: [String] = []) -> String {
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
        if !suggestions.isEmpty { out["did_you_mean"] = .array(suggestions.map { .string($0) }) }
        return encoded(.object(out))
    }

    static func encoded(_ value: JSONValue) -> String {
        (try? value.serialized(pretty: false)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: Searching Mathlib

    /// The fragments as they go into the search program, or nil for any that can't be put safely into it.
    static func cleaned(_ fragments: [String]) -> [String]? {
        let cleaned = fragments.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard (1...4).contains(cleaned.count), cleaned.allSatisfy({ $0.count <= 64 }),
              cleaned.allSatisfy({ $0.range(of: #"^[a-z0-9_.']+$"#, options: .regularExpression) != nil }) else { return nil }
        return cleaned
    }

    /// A Lean program that answers several searches in one pass over Mathlib's names, which is what takes the time:
    /// for each query, the theorems whose full names contain all its fragments, shortest first, each line tagged with
    /// the query's index as "[i] name : statement". Nil if any query can't be put safely into it.
    static func searchProgram(queries: [[String]], limit: Int = 25) -> String? {
        let checked = queries.map(cleaned)
        guard !checked.isEmpty, checked.allSatisfy({ $0 != nil }) else { return nil }
        let list = checked.compactMap { $0 }.map { "[" + $0.map { "\"\($0)\"" }.joined(separator: ", ") + "]" }.joined(separator: ", ")
        return """
        open Lean Elab Command in
        #eval show CommandElabM Unit from do
          let env ← getEnv
          let queries : Array (List String) := #[\(list)]
          let mut hits : Array (Array (Name × ConstantInfo)) := queries.map (fun _ => #[])
          for (n, c) in env.constants.toList do
            if n.isInternal || n.isImplementationDetail then continue
            let s := n.toString.toLower
            for i in [0:queries.size] do
              if hits[i]!.size < 2000 && queries[i]!.all (fun f => (s.splitOn f).length > 1) then
                hits := hits.modify i (·.push (n, c))
          for i in [0:queries.size] do
            let ranked := hits[i]!.qsort (fun a b => a.1.toString.length < b.1.toString.length)
            for (n, c) in ranked[:\(limit)] do
              logInfo m!"[{i}] {n} : {c.type}"
        """
    }

    /// One query's search, for callers with a single list of fragments.
    static func searchProgram(_ fragments: [String], limit: Int = 25) -> String? {
        searchProgram(queries: [fragments], limit: limit)
    }

    /// The lines each query found, by its index, with the tags taken off.
    static func searchHits(_ check: LeanCheck, queries: Int) -> [[String]] {
        var hits = Array(repeating: [String](), count: queries)
        for message in check.messages where message.severity == "info" {
            guard message.text.hasPrefix("["), let close = message.text.firstIndex(of: "]"),
                  let index = Int(message.text[message.text.index(after: message.text.startIndex)..<close]),
                  hits.indices.contains(index) else { continue }
            hits[index].append(String(message.text[message.text.index(after: close)...].drop { $0 == " " }))
        }
        return hits
    }

    /// The result one search_mathlib call reads.
    static func searchResults(_ found: [String]) -> String {
        if found.isEmpty {
            return #"{"results": [], "hint": "No names match. Try fewer or shorter fragments, or exact? in the step."}"#
        }
        return encoded(.object(["results": .array(found.map { .string(String($0.prefix(400))) })]))
    }

    // MARK: What counts as a proof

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
