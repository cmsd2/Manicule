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
    func source(of lemma: String) -> String? { Self.source(of: lemma, in: lean) }

    static func source(of lemma: String, in lean: String) -> String? {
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
    /// The question being asked, kept with the answer as part of what was agreed.
    private var asked: String?
    private var claim = ""
    /// The approach the student agreed to, with any decisions they made along the way.
    private var agreed = ""
    /// Mathlib lemmas that do the claim's work, by name, with why: a file whose proofs use one doesn't count.
    private var offLimits: [String: String] = [:]
    /// Statements of main already searched for lemmas that restate them.
    private var searchedMains: Set<String> = []
    /// The agreed plan: the statement of each planned step and of main, as Lean states them, in order.
    private var plan: [(name: String, statement: String)]?
    private var planReviews = 0
    private var planAttempts = 0

    /// A lemma whose statement is at least this close in meaning to main's restates the claim. Measured on Mathlib:
    /// restatements score 0.82 to 0.89, unrelated lemmas up to about 0.77.
    static let restatementScore = 0.8
    /// How many plans a reviewer reads before the next one stands as it is.
    static let planReviewLimit = 3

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
        self.claim = claim
        agreed = approach.isEmpty ? "the most natural one for a student" : approach
        let first = Self.firstRequest(model: model, effort: budget.planningEffort, claim: claim, approach: approach, context: context)
        return try await run(from: try await timed { try await self.respond(first) })
    }

    /// Carries on after a question with the user's answer.
    func answer(_ text: String) async throws -> Outcome {
        guard let call = asking, let previous else { throw AIFailure(message: String(localized: "The prover isn't waiting for an answer.")) }
        asking = nil
        if let asked { agreed += "\nThe prover asked: \(asked)\nThe student answered: \(text)" }
        asked = nil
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
                asked = question.text
                return .question(question.text)
            }
            let next = Self.nextRequest(model: model, effort: budget.fixingEffort, previous: id, outputs: outputs, finishing: finishing || isSpent)
            reply = try await timed { try await self.respond(next) }
            // A reply that neither plans nor answers leaves the first answer standing.
            if Self.functionCalls(in: reply).isEmpty, let sendBack = try await askedForAPlan(reply),
               !Self.functionCalls(in: sendBack).isEmpty || Self.finalAnswer(in: sendBack) != nil {
                reply = sendBack
            }
        }
        return .finished(try await accepted(Self.finalAnswer(in: reply)))
    }

    /// A proof reported with no agreed plan goes back once, to be put to the reviewer through set_plan.
    private var askedForPlan = false
    private func askedForAPlan(_ reply: JSONValue) async throws -> JSONValue? {
        guard plan == nil, !askedForPlan, !isSpent, let id = reply["id"]?.stringValue,
              Self.finalAnswer(in: reply)?["proved"]?.boolValue == true else { return nil }
        askedForPlan = true
        let text = "Before the proof counts, its plan has to be agreed. Call set_plan with your file as it stands; then reply again."
        let next = Self.nextRequest(model: model, effort: budget.fixingEffort, previous: id,
                                    outputs: [.object(["role": .string("user"), "content": .string(text)])], finishing: false)
        return try await timed { try await self.respond(next) }
    }

    /// Checks a proposed plan in Lean, finds the Mathlib lemmas that restate its main, and has a reviewer read it against
    /// the agreed approach. An accepted plan fixes the statements of its steps and of main.
    private func proposePlan(_ code: String) async -> String {
        let declared = Self.declarations(in: code)
        guard let main = declared.first(where: { $0.name == "main" }) else {
            return #"{"accepted": false, "problems": ["The plan has no theorem main."]}"#
        }
        let steps = declared.filter { $0.name.hasPrefix("step") }
        if steps.isEmpty {
            return #"{"accepted": false, "problems": ["Give the steps of the approach as lemmas step1, step2 and so on, each proved by sorry for now."]}"#
        }
        if LeanProof.source(of: "main", in: code)?.range(of: #"\bsorry\b"#, options: .regularExpression) != nil {
            return #"{"accepted": false, "problems": ["Prove main from the steps now, with no sorry: that shows the steps are enough."]}"#
        }
        if let same = steps.first(where: { $0.statement == main.statement }) {
            return Self.encoded(.object(["accepted": .bool(false), "problems": .array([.string("\(same.name) states the claim itself; a step should be one move of the argument.")])]))
        }
        planAttempts += 1
        let restated = await restatements(of: code)
        guard let check = try? await lean.check(Self.probed(code, banning: Array(offLimits.keys), mapping: true), attempts: 3) else {
            return #"{"error": "Lean couldn't check the plan. Try once more."}"#
        }
        var problems = check.messages.filter(\.isError).prefix(5).map { ($0.line.map { "line \($0): " } ?? "") + String($0.text.prefix(600)) }
        let graph = Self.localUses(in: check)
        problems += steps.filter { !Self.reaches(graph, from: "main", to: $0.name) }.map { "main doesn't use \($0.name): prove main from the steps." }
        problems += Self.offLimitUses(in: check).map { "\($0.declaration) uses \($0.lemma), which states the claim itself." }
        var out: [String: JSONValue] = [:]
        if !restated.isEmpty {
            out["mathlib_has"] = .array(restated.map { .string(String($0.prefix(300))) })
            out["mathlib_has_why"] = .string("Mathlib proves the claim outright in these; the student wants the argument, so don't use them.")
        }
        var reviewed = false
        if problems.isEmpty, planReviews < Self.planReviewLimit {
            planReviews += 1
            problems = await reviewPlan(code, declared: declared)
            reviewed = true
        }
        if !problems.isEmpty {
            await TutorLog.write("Prover plan \(planAttempts) sent back by \(reviewed ? "the reviewer" : "Lean"): \(problems.joined(separator: " | "))")
            // Lean's errors are the prover's to fix; the reviewer's problems change the argument, so the student sees them.
            if reviewed { await progress(.note(String(localized: "Reworking the plan: \(problems[0])"))) }
            out["accepted"] = .bool(false)
            out["problems"] = .array(problems.map { .string($0) })
            return Self.encoded(.object(out))
        }
        plan = steps + [main]
        lastChecked = code
        await TutorLog.write("Prover plan \(planAttempts) agreed: \((steps + [main]).map { "\($0.name) : \($0.statement)" }.joined(separator: " | "))")
        out["accepted"] = .bool(true)
        out["next"] = .string("This skeleton is now the file. Prove each step in place of its sorry with lean_edit, sending only the declarations you change. Keep the statements of the steps and of main as they are; add helper lemmas as you like.")
        return Self.encoded(.object(out))
    }

    /// The reviewer's problems with a plan; none when it is the plan promised, or when no verdict comes back.
    private func reviewPlan(_ code: String, declared: [(name: String, statement: String)]) async -> [String] {
        let request = Self.planRequest(model: model, claim: claim, approach: agreed, declared: declared, main: LeanProof.source(of: "main", in: code) ?? "")
        guard let reply = try? await respond(request), let verdict = Self.finalAnswer(in: reply) else {
            await TutorLog.write("Prover plan: no verdict from the reviewer, so the plan stands.")
            return []
        }
        if verdict["accepted"]?.boolValue == true { return [] }
        return (verdict["problems"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
    }

    /// Where a checked file departs from the agreed plan: a planned statement changed or gone, or a step main no longer uses.
    private func departures(from code: String, _ check: LeanCheck) -> [String] {
        guard let plan else { return [] }
        let declared = Dictionary(Self.declarations(in: code).map { ($0.name, $0.statement) }, uniquingKeysWith: { first, _ in first })
        var found: [String] = []
        for planned in plan {
            switch declared[planned.name] {
            case nil: found.append("\(planned.name) is missing; the plan has \(planned.name) : \(planned.statement)")
            case let statement? where statement != planned.statement:
                found.append("\(planned.name)'s statement differs from the plan, which has \(planned.name) : \(planned.statement)")
            default: break
            }
        }
        let graph = Self.localUses(in: check)
        found += plan.filter { $0.name != "main" && declared[$0.name] != nil && !Self.reaches(graph, from: "main", to: $0.name) }
            .map { "main no longer uses \($0.name)" }
        return found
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
            return await checkFile(code)
        case "lean_edit":
            guard let edit = call.arguments["declarations"]?.stringValue, !edit.isEmpty else {
                return #"{"error": "lean_edit takes {\"declarations\": \"<Lean>\"}."}"#
            }
            guard let file = lastChecked else { return #"{"error": "There's no file to change yet: send the whole file with lean_check."}"# }
            guard let changed = Self.edited(file, with: edit) else {
                return #"{"error": "Give whole declarations, each starting with lemma, theorem, def or abbrev and its name."}"#
            }
            return await checkFile(changed)
        case "set_plan":
            guard let code = call.arguments["code"]?.stringValue else { return #"{"error": "set_plan takes {\"code\": \"<Lean>\"}."}"# }
            checks += 1
            await progress(.checking(checks))
            let clock = ContinuousClock(), started = clock.now
            let result = await timed { await self.proposePlan(code) }
            await TutorLog.write("Prover plan check: \(Self.seconds(clock.now - started)) s, with Lean and the review.")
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
        var byName: [(call: Call, fragments: [String])] = []
        var byStatement: [(call: Call, fragments: [String]?, statement: String)] = []
        for call in calls {
            let given = call.arguments["fragments"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let fragments = given.isEmpty ? nil : Self.cleaned(given)
            let statement = call.arguments["statement"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !given.isEmpty, fragments == nil {
                results[call.id] = #"{"error": "Give one to four name fragments of letters, digits, dots and underscores, such as [\"even\", \"pow\"]."}"#
            } else if !statement.isEmpty {
                byStatement.append((call, fragments, statement))
            } else if let fragments {
                byName.append((call, fragments))
            } else {
                results[call.id] = #"{"error": "Give a statement, name fragments, or both."}"#
            }
        }
        guard !byName.isEmpty || !byStatement.isEmpty else { return results }
        let described = byName.map { $0.fragments.joined(separator: " ") } + byStatement.map { String($0.statement.prefix(40)) }
        await progress(.searching(described.joined(separator: "; ")))
        let clock = ContinuousClock(), started = clock.now
        let lean = self.lean
        var named: (hits: [[String]], indexed: Bool)?
        var statements: [Int: Result<LeanClient.SearchResult, Error>] = [:]
        var together = false
        // Everything in one call when there's a statement to search; a deployment that can't answer that way is asked apart.
        if !byStatement.isEmpty, let both = try? await lean.search(names: byName.map(\.fragments),
                                                                   statements: byStatement.map { ($0.fragments, $0.statement) }) {
            named = byName.isEmpty ? nil : (both.names, true)
            for (index, found) in both.statements.enumerated() { statements[index] = .success(found) }
            together = true
        } else {
            (named, statements) = await searchApart(byName.map(\.fragments), byStatement.map { ($0.fragments, $0.statement) })
        }
        working += clock.now - started
        await TutorLog.write("Prover search: \(byName.count) by name\(named.map { $0.indexed ? " from the index" : " through Lean" } ?? ""), \(byStatement.count) by statement, \(together ? "in one call" : "apart"), in \(Self.seconds(clock.now - started)) s.")
        for (index, entry) in byName.enumerated() {
            if let named, named.hits.indices.contains(index) {
                await TutorLog.write("Prover searched \(entry.fragments.joined(separator: " ")): \(Self.names(named.hits[index]))")
            }
            if let named {
                results[entry.call.id] = Self.searchResults(named.hits.indices.contains(index) ? named.hits[index] : [])
            } else {
                results[entry.call.id] = #"{"error": "The search couldn't run. Try again, or use exact? in the step."}"#
            }
        }
        for (index, entry) in byStatement.enumerated() {
            switch statements[index] {
            case .success(let found):
                await TutorLog.write("Prover searched \"\(entry.statement)\"\(entry.fragments.map { " with " + $0.joined(separator: " ") } ?? ""): \(Self.names(found.matches.isEmpty ? (found.perQuery.first ?? []) : found.matches.map(\.line)))")
                let list = found.matches.isEmpty ? (found.perQuery.first ?? []) : found.matches.map(\.line)
                results[entry.call.id] = Self.searchResults(list, note: found.note)
            case .failure(let error):
                results[entry.call.id] = Self.encoded(.object(["error": .string("The search couldn't run (\(error.localizedDescription)). Try name fragments, or exact? in the step.")]))
            case nil:
                results[entry.call.id] = #"{"error": "The search couldn't run. Try again."}"#
            }
        }
        return results
    }

    /// Names in one request, as they share one pass over Mathlib, and each statement in a request of its own.
    private func searchApart(_ names: [[String]], _ entries: [(fragments: [String]?, statement: String)])
        async -> ((hits: [[String]], indexed: Bool)?, [Int: Result<LeanClient.SearchResult, Error>]) {
        let lean = self.lean
        async let named: (hits: [[String]], indexed: Bool)? = names.isEmpty ? nil : try? await lean.findNames(names)
        let statements = await withTaskGroup(of: (Int, Result<LeanClient.SearchResult, Error>).self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask {
                    do { return (index, .success(try await lean.search(entry.fragments.map { [$0] } ?? [], statement: entry.statement))) }
                    catch { return (index, .failure(error)) }
                }
            }
            var found: [Int: Result<LeanClient.SearchResult, Error>] = [:]
            for await (index, result) in group { found[index] = result }
            return found
        }
        return (await named, statements)
    }

    private func remember(_ code: String, clean: Bool) {
        lastChecked = code
        if clean { lastClean = code }
    }

    /// Checks a whole file in Lean and gives the prover what it needs to carry on.
    private func checkFile(_ code: String) async -> String {
        checks += 1
        let number = checks
        await progress(.checking(number))
        let clock = ContinuousClock(), started = clock.now
        var broken: [String] = []
        // Once there is a plan, a file without main is a try-out: it leaves the current file alone.
        let scratch = plan != nil && Self.mainStatement(in: code) == nil
        let result: String = await timed {
            let probe = Self.probed(code, banning: Array(self.offLimits.keys), mapping: self.plan != nil && !scratch)
            guard let check = try? await self.lean.check(probe, attempts: 3) else {
                return #"{"error": "Lean couldn't run that check. Try once more; if it fails again, reply with the JSON object."}"#
            }
            let uses = Self.offLimitUses(in: check).map { "\($0.declaration) uses \($0.lemma), in which Mathlib proves the claim outright." }
            if scratch {
                return Self.feedback(check, suggestions: await self.lean.suggestions(for: check), notAllowed: uses,
                                     extra: ["scratch": .string("This file has no main, so it was checked on its own; the current file is unchanged.")])
            }
            let departures = self.departures(from: code, check)
            self.remember(code, clean: check.isClean && uses.isEmpty && departures.isEmpty)
            var notes: [String: JSONValue] = [:]
            if !departures.isEmpty {
                notes["plan"] = .array(departures.map { .string($0) })
                notes["plan_why"] = .string("Keep the agreed statements. If a step is false or can't be proved, ask the student with ask_user, and once they agree, call set_plan with the new plan.")
            } else if self.plan == nil {
                notes["plan"] = .string("No plan agreed yet: call set_plan with the skeleton.")
            }
            broken = Self.standing(check, in: code).filter { $0.value != "checks" }.keys.sorted()
            return Self.feedback(check, suggestions: await self.lean.suggestions(for: check), notAllowed: uses, extra: notes, file: code)
        }
        let standing = scratch ? "a try-out on its own" : broken.isEmpty ? "nothing left to fix" : "still to fix: " + broken.joined(separator: ", ")
        await TutorLog.write("Prover check \(number): \(Self.seconds(clock.now - started)) s in Lean; \(standing).")
        return result
    }

    /// The first time a file states main a new way, Mathlib is searched by that statement; lemmas that restate it go off
    /// limits. Returns the newly banned ones, as "name : statement", for the prover to be told.
    private func restatements(of code: String) async -> [String] {
        guard let main = Self.mainStatement(in: code), !searchedMains.contains(main) else { return [] }
        searchedMains.insert(main)
        guard let found = try? await lean.search([], statement: Self.conclusion(of: main), limit: 5) else { return [] }
        let restating = found.matches.filter { ($0.score ?? 0) >= Self.restatementScore && offLimits[$0.name] == nil && Self.isLeanName($0.name) }
        for match in restating { offLimits[match.name] = "it states the claim itself" }
        if !restating.isEmpty {
            await TutorLog.write("Prover: off limits, as restatements of main: \(restating.map { "\($0.name) (\(String(format: "%.2f", $0.score ?? 0)))" }.joined(separator: ", "))")
        }
        return restating.map(\.line)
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
        // A proof the reviewer sent back has no clean file; the last one checked is checked again, and the probe decides.
        let code = written ?? (answer["proved"]?.boolValue == true ? lastClean ?? lastChecked : lastChecked) ?? ""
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
            } else if let check = try? await lean.check(Self.probed(code, banning: Array(offLimits.keys), mapping: plan != nil), attempts: 3), check.isClean {
                if let use = Self.offLimitUses(in: check).first {
                    failed = String(localized: "The proof leans on \(use.lemma), in which Mathlib proves the claim outright.")
                } else if let departure = departures(from: code, check).first {
                    failed = String(localized: "The proof doesn't follow the agreed plan: \(departure).")
                } else {
                    proved = true
                }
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
    Mathlib.Analysis.SpecialFunctions.Integrals.Basic: write no import or module lines). lean_edit changes the current \
    file and checks it: send only the declarations you change, whole, and it puts each in place of the one with the \
    same name. Writing costs time, so once there is a file, use lean_edit rather than sending the file again; errors \
    come back with the declaration they are in. To try something out on its own, send lean_check a small file with no \
    main: it is checked by itself and leaves the current file as it was. search_mathlib finds Mathlib lemmas by what they say, written as a Lean \
    statement of the lemma you need, by fragments of their names, or both: use it instead of guessing a lemma's name. \
    When you don't know a name, write the statement you want; it finds it far better than an English description. \
    Searches are cheap but each turn costs time: when you need several lemmas, send all the searches in the same turn, \
    as separate calls, and they are answered together. Inside a step, exact?, apply? \
    and rw? also find lemmas, and Lean's "Try this" message gives the name. show_progress puts a short line in front of \
    the student: say your plan once you have one, and then what changed at each milestone (a step that went through, a \
    step you are rethinking), not every check. ask_user asks the student a question and waits: use it only when you need \
    a decision only they can make, such as which of two approaches, or when the approach they chose can't work; never to \
    ask permission to carry on.

    Plan first. Turn the agreed approach into a skeleton and call set_plan with it before proving anything: one lemma \
    per step of the argument, named step1, step2 and so on, each stated with the hypotheses it needs and proved by \
    sorry, then theorem main, stating the claim, proved from the steps. Each step is one move a student would make on \
    paper, such as "$p$ is even"; none should state the claim or something that settles it. Lean checks that main \
    follows from the steps, and a reviewer reads the plan against the approach; fix what it says and call set_plan \
    again. Once the plan is accepted its statements are fixed: replace each sorry with a proof, adding helper lemmas as \
    you like, through lean_edit. Inside a step, Mathlib lemmas and automation for routine facts are welcome. Mathlib may already prove the \
    claim outright; set_plan lists such lemmas under mathlib_has, and the student wants the argument instead, so don't \
    search for the claim itself or use them. Don't use sorry, admit, axiom or native_decide in the finished proof.

    When a step won't check after a few tries, find out whether it is false before trying harder: check small cases \
    with decide or norm_num, or try to prove its negation. If it is false, or you are still stuck, don't change the plan \
    on your own: ask the student with ask_user, saying in a sentence what goes wrong (the counterexample, or the step \
    that won't go through) and the plan you would try instead. Once they agree, call set_plan with the new plan.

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
        function("lean_edit", "Change the current file and check it, sending only what changed: one or more whole declarations (lemma, theorem or def, with their proofs). Each replaces the declaration of the same name; a new one goes in before the next declaration you replace, or before main. Returns what lean_check returns, with each error's declaration and a status for every declaration.",
                 ["declarations": .object(["type": .string("string"), "description": .string("The declarations, in Lean, with no import lines.")])], required: ["declarations"]),
        function("set_plan", "Propose the plan, before proving anything: a Lean file with one lemma per step of the agreed approach, named step1, step2 and so on, each stated with its hypotheses and proved by sorry, and theorem main, stating the claim, proved from the steps with no sorry. Lean checks it and a reviewer reads it against the approach. Once accepted, the statements of the steps and of main are fixed. Returns accepted, or the problems to fix.",
                 ["code": .object(["type": .string("string"), "description": .string("The skeleton, with no import lines.")])], required: ["code"]),
        function("search_mathlib", "Find Mathlib lemmas. Give the Lean statement of the lemma you need, name fragments, or both: a statement finds lemmas by what they say, fragments by their names, and both together rank best. Returns up to 25, best first, each as \"name : statement\". Fast, and every search in a turn is answered together: send all the searches you need at once.",
                 ["fragments": .object(["type": .array([.string("array"), .string("null")]), "items": .object(["type": .string("string")]),
                                        "description": .string("One to four fragments of a name, such as [\"int\", \"even\", \"pow\"] or [\"dvd_of_dvd_pow\"], or null.")]),
                  "statement": .object(["type": .array([.string("string"), .string("null")]),
                                        "description": .string("What the lemma says, as a Lean statement, such as \"∀ (x y : ℝ), Real.exp (x + y) = Real.exp x * Real.exp y\", or null.")])],
                 required: ["fragments", "statement"]),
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
    static func feedback(_ check: LeanCheck, suggestions: [String] = [], notAllowed: [String] = [], extra: [String: JSONValue] = [:],
                         file: String? = nil) -> String {
        let blocks = file.map(Self.blocks(in:)) ?? []
        func located(_ line: Int?, _ text: String, limit: Int) -> JSONValue {
            var place = line.map { "line \($0)" } ?? ""
            if let line, let block = blocks.last(where: { $0.start <= line }), let name = block.name {
                place += " (\(name), its line \(line - block.start + 1))"
            }
            return .string((place.isEmpty ? "" : place + ": ") + String(text.prefix(limit)))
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
        if !notAllowed.isEmpty {
            out["clean"] = .bool(false)
            out["not_allowed"] = .array(notAllowed.map { .string($0) })
        }
        if let file {
            let standing = Self.standing(check, in: file)
            if standing.count > 1 { out["declarations"] = .object(standing.mapValues { .string($0) }) }
        }
        out.merge(extra) { _, new in new }
        if extra["plan"]?.arrayValue != nil { out["clean"] = .bool(false) }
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
    static func searchResults(_ found: [String], note: String? = nil) -> String {
        var out: [String: JSONValue] = ["results": .array(found.map { .string(String($0.prefix(400))) })]
        if found.isEmpty { out["hint"] = .string("Nothing matches. Try fewer or shorter fragments, a statement of what the lemma says, or exact? in the step.") }
        if let note { out["note"] = .string(note) }
        return encoded(.object(out))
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

    /// Where each declaration of a file starts and ends, by line from 1, with its name (nil for an example). A doc comment
    /// or attribute just above a declaration belongs to it; anything before the first one, such as open lines, belongs
    /// to none.
    static func blocks(in file: String) -> [(name: String?, start: Int, end: Int)] {
        let lines = file.components(separatedBy: "\n")
        let starts = #"^(?:@\[[^\]]*\]\s*)?(?:noncomputable\s+)?(?:private\s+|protected\s+)?(?:theorem|lemma|example|def|instance|abbrev)\b"#
        var beginnings: [Int] = []
        for (index, line) in lines.enumerated() where line.range(of: starts, options: .regularExpression) != nil {
            var start = index
            while start > 0 {
                let above = lines[start - 1].trimmingCharacters(in: .whitespaces)
                if above.hasPrefix("@[") {
                    start -= 1
                } else if above.hasSuffix("-/"), let opening = lines[..<start].lastIndex(where: { $0.contains("/--") }) {
                    start = opening
                } else {
                    break
                }
            }
            beginnings.append(start)
        }
        return beginnings.enumerated().map { number, start in
            let end = number + 1 < beginnings.count ? beginnings[number + 1] - 1 : lines.count - 1
            let text = lines[start...end].joined(separator: "\n")
            let name = text.range(of: #"(?:theorem|lemma|def|abbrev|instance)\s+([^\s(:{\[⦃]+)"#, options: .regularExpression)
                .map { String(text[$0]).split(whereSeparator: \.isWhitespace).dropFirst().first.map(String.init) ?? "" }
            return (name.flatMap { $0.isEmpty ? nil : $0 }, start + 1, end + 1)
        }
    }

    /// How each named declaration stands after a check: "checks", "error" or "sorry".
    static func standing(_ check: LeanCheck, in file: String) -> [String: String] {
        let blocks = blocks(in: file)
        func owner(_ line: Int?) -> String? {
            guard let line else { return nil }
            return blocks.last(where: { $0.start <= line && line <= $0.end })?.name
        }
        var standing: [String: String] = [:]
        for block in blocks { if let name = block.name { standing[name] = "checks" } }
        for sorry in check.sorries { if let name = owner(sorry.line), standing[name] == "checks" { standing[name] = "sorry" } }
        for message in check.messages where message.isError { if let name = owner(message.line) { standing[name] = "error" } }
        return standing
    }

    /// The file with each declaration in `edit` put in place of the one of the same name. A new declaration goes in
    /// before the first existing one the edit also replaces after it, or before main. Nil when the edit holds none.
    static func edited(_ file: String, with edit: String) -> String? {
        let editLines = edit.components(separatedBy: "\n")
        let incoming = blocks(in: edit)
        guard !incoming.isEmpty else { return nil }
        var lines = file.components(separatedBy: "\n")
        let preamble = editLines[0..<(incoming[0].start - 1)].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !lines.contains($0) }
        var pending: [[String]] = []
        for block in incoming {
            let text = Array(editLines[(block.start - 1)...(block.end - 1)])
            let current = blocks(in: lines.joined(separator: "\n"))
            if let name = block.name, let old = current.first(where: { $0.name == name }) {
                let replacement = pending.flatMap { $0 + [""] } + text.trimmedBlank() + [""]
                lines.replaceSubrange((old.start - 1)...(old.end - 1), with: replacement)
                pending = []
            } else {
                pending.append(text.trimmedBlank())
            }
        }
        if !pending.isEmpty {
            let current = blocks(in: lines.joined(separator: "\n"))
            let at = current.first(where: { $0.name == "main" }).map { $0.start - 1 } ?? lines.count
            lines.insert(contentsOf: pending.flatMap { $0 + [""] }, at: at)
        }
        if !preamble.isEmpty {
            let first = blocks(in: lines.joined(separator: "\n")).first.map { $0.start - 1 } ?? 0
            lines.insert(contentsOf: preamble, at: first)
        }
        return lines.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
    }

    static func isLeanName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_'!?]*(\.[A-Za-z_][A-Za-z0-9_'!?]*)*$"#, options: .regularExpression) != nil
    }

    /// Main's statement in the form Mathlib's statements are indexed in: "(n : ℕ) (h : 0 < n) : P n" becomes
    /// "∀ (n : ℕ) (h : 0 < n), P n". A statement with no binders before its colon is kept as it is.
    static func conclusion(of statement: String) -> String {
        let closing: [Character: Character] = ["(": ")", "{": "}", "[": "]", "⦃": "⦄"]
        var rest = Substring(statement)
        var binders: [Substring] = []
        while let open = rest.first, let close = closing[open] {
            var depth = 0
            guard let end = rest.indices.first(where: { index in
                if rest[index] == open { depth += 1 } else if rest[index] == close { depth -= 1 }
                return depth == 0
            }) else { return statement }
            binders.append(rest[...end])
            rest = rest[rest.index(after: end)...].drop(while: \.isWhitespace)
        }
        guard !binders.isEmpty, rest.hasPrefix(":"), !rest.hasPrefix(":=") else { return statement }
        return "∀ " + binders.joined(separator: " ") + ", " + rest.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    /// The file with a Lean program after it that reads the proof terms of the file's own declarations, so what simp and
    /// other tactics use counts too. It prints every off-limits lemma they use and, when `mapping`, which of the file's
    /// declarations each uses. With nothing to ask, the file is sent as it is.
    static func probed(_ code: String, banning names: [String], mapping: Bool = false) -> String {
        let names = names.filter(isLeanName).sorted()
        guard !names.isEmpty || mapping else { return code }
        return code + """


        open Lean in
        #eval show CoreM Unit from do
          let banned : List Name := [\(names.map { "`" + $0 }.joined(separator: ", "))]
          let mine := (← getEnv).constants.map₂.toList
          for (n, c) in mine do
            let used := c.getUsedConstantsAsSet
            for b in banned do
              if used.contains b then IO.println s!"manicule-uses {n} {b}"
            if \(mapping) then
              for (m, _) in mine do
                if used.contains m then IO.println s!"manicule-edge {n} {m}"
        """
    }

    /// "_private.0.step2._proof_1" is step2.
    static func baseName(_ name: String) -> String {
        var components = name.split(separator: ".").map(String.init)
        if components.first == "_private", let number = components.firstIndex(where: { Int($0) != nil }) {
            components = Array(components[(number + 1)...])
        }
        let base = components.prefix { !$0.hasPrefix("_") }.joined(separator: ".")
        return base.isEmpty ? name : base
    }

    private static func probeLines(_ check: LeanCheck, _ tag: String) -> [[String]] {
        check.messages.filter { $0.severity == "info" }
            .flatMap { $0.text.components(separatedBy: "\n") }
            .filter { $0.hasPrefix(tag + " ") }
            .map { $0.split(separator: " ").map(String.init) }
            .filter { $0.count == 3 }
    }

    /// Which of the file's declarations each of its declarations uses, from the probe.
    static func localUses(in check: LeanCheck) -> [String: Set<String>] {
        var graph: [String: Set<String>] = [:]
        for parts in probeLines(check, "manicule-edge") {
            let from = baseName(parts[1]), to = baseName(parts[2])
            if from != to { graph[from, default: []].insert(to) }
        }
        return graph
    }

    static func reaches(_ graph: [String: Set<String>], from start: String, to target: String) -> Bool {
        var seen: Set<String> = [start], queue = [start]
        while let next = queue.popLast() {
            for used in graph[next] ?? [] where !seen.contains(used) {
                if used == target { return true }
                seen.insert(used)
                queue.append(used)
            }
        }
        return false
    }

    /// The file's lemmas and theorems with their statements, in order, whitespace collapsed.
    static func declarations(in lean: String) -> [(name: String, statement: String)] {
        let pattern = #"(?m)^(?:@\[[^\]]*\]\s*)?(?:private\s+|protected\s+)?(?:theorem|lemma)\s+([^\s(:{\[⦃]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = lean as NSString
        return regex.matches(in: lean, range: NSRange(location: 0, length: text.length)).compactMap { match in
            let name = text.substring(with: match.range(at: 1))
            let rest = text.substring(from: match.range.location + match.range.length)
            guard let end = rest.range(of: ":=") else { return nil }
            var statement = rest[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if statement.hasPrefix(":") { statement = String(statement.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
            return (name, statement.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression))
        }
    }

    /// The off-limits lemmas the probe found, with the declaration that uses each, as the student's file names it.
    static func offLimitUses(in check: LeanCheck) -> [(declaration: String, lemma: String)] {
        var found: [(declaration: String, lemma: String)] = []
        for parts in probeLines(check, "manicule-uses") {
            let use = (declaration: baseName(parts[1]), lemma: parts[2])
            if !found.contains(where: { $0 == use }) { found.append(use) }
        }
        return found
    }

    /// The names in a list of search results, the first few, for the log.
    static func names(_ found: [String]) -> String {
        let names = found.prefix(4).map { String($0.split(separator: " ").first ?? "") }
        return names.isEmpty ? "nothing" : names.joined(separator: ", ")
    }

    static let planBrief = """
    You check the plan for a Lean 4 proof written for a student, before the work starts. The plan is a skeleton: lemmas \
    step1, step2 and so on with their statements, whose proofs come later, and theorem main proved from them. Lean has \
    checked that main follows from the steps. Reply with only a JSON object: {"accepted": true or false, "problems": ["..."]}.

    Accept when the steps carry out the agreed approach and main gets the claim from them as the approach says. Reject, \
    with one sentence per problem that names the step and says what to change, when:
    - a step states the claim, a generalisation of it, or a reformulation that leaves only a routine check, so the \
    argument would hide inside that step;
    - the steps follow a different approach from the agreed one, or leave out a move the approach needs;
    - a step is false as stated;
    - main's proof gets the claim some other way than from the steps, such as quoting Mathlib.

    Don't reject because Mathlib already has the result, because a step is easy or hard, or for style.
    """

    static func planRequest(model: String, claim: String, approach: String, declared: [(name: String, statement: String)], main: String) -> JSONValue {
        let asked = """
        Claim: \(claim)

        Agreed approach: \(approach)

        The steps:
        \(declared.filter { $0.name != "main" }.map { "\($0.name) : \($0.statement)" }.joined(separator: "\n"))

        main, with its proof:
        ```lean
        \(main)
        ```
        """
        return .object([
            "model": .string(model),
            "instructions": .string(planBrief),
            "input": .array([.object(["role": .string("user"), "content": .string(asked)])]),
            "reasoning": .object(["effort": .string("low")]),
        ])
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

private extension Array where Element == String {
    /// The lines without blank ones at either end.
    func trimmedBlank() -> [String] {
        let blank: (String) -> Bool = { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let first = firstIndex(where: { !blank($0) }), let last = lastIndex(where: { !blank($0) }) else { return [] }
        return Array(self[first...last])
    }
}
