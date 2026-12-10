import Foundation

/// Sorts a turn of the live conversation with a small, fast model, so the app can send proofs to the prover and
/// calculations to Maxima however the user phrased them. Keyword matching is the fallback when it can't answer in time.
struct TurnClassifier: Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case proof, calculation, other
    }

    static let modelKey = "tutor.classifier.model"
    static let defaultModel = "gpt-5.4-nano"

    /// The model, set with `defaults write com.freyphilipp.Manicule tutor.classifier.model <name>`.
    static var model: String {
        let set = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return set.isEmpty ? defaultModel : set
    }

    let key: String
    var model: String = TurnClassifier.model
    var base = URL(string: "https://api.openai.com/v1")!
    var session: URLSession = .shared
    /// The reply is held while this runs, so it gives up quickly: the keywords answer instead.
    var timeout: TimeInterval = 2

    /// The kind of the user's latest turn, or nil when the model couldn't say within `timeout`, all told.
    func classify(_ said: String, recent: [String]) async -> Kind? {
        let deadline = timeout
        return await withTaskGroup(of: Kind?.self) { group in
            group.addTask { await self.ask(said, recent: recent) }
            group.addTask {
                try? await Task.sleep(for: .seconds(deadline))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Opens the connection and wakes the model as a session starts, so the first turn isn't the slow one.
    func warm() async {
        _ = await ask("Hello", recent: [])
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-classifierBenchmark") {
            await logSmallModels()
            await benchmark()
        }
        #endif
    }

    #if DEBUG
    /// Sample turns with the kind each should get, for comparing models.
    static let samples: [(said: String, recent: [String], kind: Kind)] = [
        ("Multiply out x plus y to the fifth.", [], .calculation),
        ("Ready.", ["User: Walk me through it.", "Assistant: Here's the first step of the checked proof. Shall I go on?"], .other),
        ("Help me understand why the divergence of a curl is zero.", [], .proof),
        ("What are Maxwell's equations?", [], .other),
    ]

    /// Classifies the samples with each candidate model in turn and logs how many it got right and how long each took.
    /// Runs only when the app launches with `-classifierBenchmark`, since it adds about 20 s of calls.
    private func benchmark() async {
        for candidate in ["gpt-5-nano", "gpt-5.4-nano", "gpt-4o-mini", "gpt-4.1-mini"] {
            var probe = self
            probe.model = candidate
            probe.timeout = 6
            var right = 0, times: [String] = []
            for sample in Self.samples {
                let started = Date.now
                let kind = await probe.classify(sample.said, recent: sample.recent)
                times.append(String(format: "%.2f", Date.now.timeIntervalSince(started)))
                if kind == sample.kind { right += 1 }
            }
            await TutorLog.write("Classifier benchmark \(candidate): \(right)/\(Self.samples.count) right, \(times.joined(separator: " ")) s.")
        }
    }

    /// The small models this key can use, for choosing a faster classifier.
    private func logSmallModels() async {
        var request = URLRequest(url: base.appending(path: "models"), timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await session.data(for: request), let list = try? JSONValue.parse(data) else { return }
        let names = (list["data"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
            .filter { $0.contains("nano") || $0.contains("mini") }.sorted()
        await TutorLog.write("Small models this key can use: \(names.joined(separator: ", "))")
    }
    #endif

    /// One request; `classify` races it against its deadline.
    private func ask(_ said: String, recent: [String]) async -> Kind? {
        var request = URLRequest(url: base.appending(path: "responses"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? Self.request(model: model, said: said, recent: recent).serialized(pretty: false) else { return nil }
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            let reply = try JSONValue.parse(data)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                await TutorLog.write("Turn classifier refused: \(reply["error"]?["message"]?.stringValue ?? "no reason given")")
                return nil
            }
            return Self.kind(in: reply)
        } catch {
            if !Task.isCancelled { await TutorLog.write("Turn classifier failed: \(error.localizedDescription)") }
            return nil
        }
    }

    static let brief = """
    You sort one turn of a spoken maths tutoring conversation, so the app can route it. Give the kind of the user's \
    latest turn:
    - proof: they want a proof, to understand why something is true, or to have an argument checked.
    - calculation: they ask for something new to be worked out: an integral, a derivative, a limit, a sum or series, \
    solving or simplifying, expanding or factorising, a matrix operation, an exact or numerical value, or the same \
    again with other numbers. Their own words must ask for a result that hasn't been given yet.
    - other: anything else, such as a concept, a definition, history, a hint, a graph or drawing, small talk, an \
    answer to a question the assistant asked, or showing, writing out or explaining known formulas, laws or \
    definitions, such as Maxwell's equations in vector form: nothing is worked out there.
    Carrying on, agreeing, saying they're ready, asking to go on or to be walked through something already shown, \
    or asking about a step of it, is other, however much maths came before: "OK", "ready", "next step", "walk me \
    through it". Use the earlier turns for context: "now do it for 12" after a calculation is a calculation.
    """

    static func request(model: String, said: String, recent: [String]) -> JSONValue {
        let earlier = recent.isEmpty ? "" : "Earlier turns:\n" + recent.joined(separator: "\n") + "\n\n"
        var body: [String: JSONValue] = [
            "model": .string(model),
            "instructions": .string(brief),
            "input": .array([.object(["role": .string("user"), "content": .string(earlier + "The user's latest turn: " + said)])]),
            "store": .bool(false),
            "text": .object(["format": .object([
                "type": .string("json_schema"),
                "name": .string("turn"),
                "strict": .bool(true),
                "schema": .object([
                    "type": .string("object"),
                    "properties": .object(["kind": .object(["type": .string("string"),
                                                            "enum": .array(Kind.allCases.map { .string($0.rawValue) })])]),
                    "required": .array([.string("kind")]),
                    "additionalProperties": .bool(false),
                ]),
            ])]),
        ]
        // A model that reasons is asked to reason as little as it can; one that doesn't would refuse the setting.
        if let effort = leastEffort(model) { body["reasoning"] = .object(["effort": .string(effort)]) }
        return .object(body)
    }

    /// The least reasoning a model can be asked for: "none" from GPT-5.1 on, "minimal" for GPT-5 itself, and nothing
    /// for a model that doesn't reason, which would refuse the setting.
    static func leastEffort(_ model: String) -> String? {
        if model.hasPrefix("gpt-5.") { return "none" }
        if model.hasPrefix("gpt-5") { return "minimal" }
        return nil
    }

    /// The kind in the reply's JSON, or nil when there is none.
    static func kind(in reply: JSONValue) -> Kind? {
        let text = (reply["output"]?.arrayValue ?? [])
            .filter { $0["type"]?.stringValue == "message" }
            .flatMap { $0["content"]?.arrayValue ?? [] }
            .compactMap { $0["type"]?.stringValue == "output_text" ? $0["text"]?.stringValue : nil }
            .joined()
        return (try? JSONValue.parse(Data(text.utf8)))?["kind"]?.stringValue.flatMap(Kind.init(rawValue:))
    }
}
