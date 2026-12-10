import Foundation

/// A function the live model asked to run.
struct LiveVoiceCall: Sendable {
    let id: String
    let name: String
    let args: [String: JSONValue]
}

/// What a live voice connection reports, whichever provider is on the other end.
enum LiveVoiceEvent {
    case setupComplete
    /// 16-bit little-endian PCM at 24 kHz, mono.
    case audio(Data)
    case studentSaid(String)
    /// The server heard the user start (true) or stop (false) speaking.
    case heard(Bool)
    case tutorSaid(String)
    case interrupted
    /// `more` is the model saying the turn ended but it means to carry on with another of its own.
    case turnComplete(more: Bool)
    case toolCalls([LiveVoiceCall])
    case toolCancelled([String])
    case goAway
    case resumable(String)
    case closed(String?)
}

/// One live voice connection. The assistant builds its setup in Gemini Live's form (system instruction, function
/// declarations, voice); a client for another provider translates it.
@MainActor
protocol LiveVoiceClient: AnyObject {
    var onEvent: ((LiveVoiceEvent) -> Void)? { get set }
    func connect(setup: JSONValue)
    func close()
    /// 16-bit PCM at 16 kHz, mono, as the microphone sends it.
    func sendAudio(_ pcm: Data)
    func sendImage(_ jpeg: Data)
    /// A note from the app that the model answers, such as "the user just started a session".
    func sendText(_ text: String)
    func sendToolResponses(_ responses: [(id: String, name: String, response: JSONValue)])
    /// Whether the app hears what the user said before the model answers, and so can steer each turn.
    var steersTurns: Bool { get }
    /// The number of the turn being held for steering, counted from the session's start; the app passes it back to
    /// `replyToTurn`, so a late answer can't release a later turn.
    var heldTurn: Int { get }
    /// Lets the model answer held turn `turn`, with an extra direction for that turn only. Nothing happens if that turn
    /// is no longer the one held.
    func replyToTurn(steering: String?, turn: Int)
    /// The user muted the microphone. A turn they were in the middle of ends there, so it still gets its answer.
    func microphoneMuted()
    /// News from the app that the model should act on now, such as work finishing in the background. Unlike `sendText`
    /// it isn't the user speaking, and it joins a turn the app is holding rather than starting a reply of its own.
    func notify(_ text: String)
}

/// Which service the live assistant talks through.
enum LiveVoiceProvider: String, CaseIterable, Identifiable, Sendable {
    case gemini
    /// OpenAI's Realtime API.
    case openAI
    /// Any server that speaks OpenAI's Realtime protocol, such as xAI's Grok voice or Azure OpenAI.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gemini: String(localized: "Gemini Live")
        case .openAI: String(localized: "OpenAI Realtime")
        case .custom: String(localized: "Other (Realtime-Compatible)")
        }
    }

    var voices: [String] {
        switch self {
        case .gemini: TutorSettings.voices
        case .openAI, .custom: ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]
        }
    }

    var defaultVoice: String { voices[0] }

    var defaultModel: String {
        switch self {
        case .gemini: TutorSettings.model
        case .openAI: "gpt-realtime"
        case .custom: ""
        }
    }

    /// Whether the conversation can be picked up again after the connection drops. Only Gemini keeps one.
    var resumes: Bool { self == .gemini }
}

extension TutorSettings {
    static let liveProviderKey = "tutor.live.provider"
    static let realtimeVoiceKey = "tutor.live.voice"
    static let liveModelKey = "tutor.live.model"
    static let liveURLKey = "tutor.live.url"
    /// The keychain entry for a Realtime-compatible server's key. OpenAI's own uses the chat key.
    static let liveKeyAccount = "realtime-api-key"

    static var liveProvider: LiveVoiceProvider {
        UserDefaults.standard.string(forKey: liveProviderKey).flatMap(LiveVoiceProvider.init) ?? .gemini
    }

    /// The voice for the provider in use: Gemini's own setting, or the Realtime one.
    static var liveVoice: String {
        let provider = liveProvider
        guard provider != .gemini else { return voice }
        let set = UserDefaults.standard.string(forKey: realtimeVoiceKey) ?? ""
        return set.isEmpty ? provider.defaultVoice : set
    }

    static var liveModel: String {
        let provider = liveProvider
        guard provider != .gemini else { return model }
        let set = UserDefaults.standard.string(forKey: liveModelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return set.isEmpty ? provider.defaultModel : set
    }

    /// The WebSocket address of a Realtime-compatible server, such as wss://api.x.ai/v1/realtime.
    static var liveURL: URL? {
        switch liveProvider {
        case .gemini: return nil
        case .openAI: return URL(string: OpenAIRealtimeClient.endpoint)
        case .custom:
            guard let text = UserDefaults.standard.string(forKey: liveURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: text), url.scheme == "wss" || url.scheme == "ws", url.host() != nil else { return nil }
            return url
        }
    }

    static var liveKey: String? {
        switch liveProvider {
        case .gemini: TutorKey.read()
        case .openAI: AIKeys.read(.openAI)
        case .custom: AIKeys.read(account: liveKeyAccount)
        }
    }

    /// A new client for the provider in use, or why there can't be one.
    @MainActor
    static func makeLiveClient() -> Result<any LiveVoiceClient, TutorError> {
        guard let key = liveKey else { return .failure(.noKey) }
        switch liveProvider {
        case .gemini:
            return .success(GeminiLiveClient(apiKey: key))
        case .openAI, .custom:
            guard let url = liveURL else { return .failure(.noServer) }
            let model = liveModel
            guard !model.isEmpty || liveProvider == .custom else { return .failure(.noServer) }
            // OpenAI's own server holds a reply until the app asks; a compatible server might answer anyway, twice.
            return .success(OpenAIRealtimeClient(endpoint: url, apiKey: key, model: model, voice: liveVoice,
                                                 holdsReplies: liveProvider == .openAI))
        }
    }
}

/// One connection to a server that speaks OpenAI's Realtime protocol (the GA form): JSON events over a WebSocket, voice
/// as 24 kHz PCM both ways. It takes the assistant's Gemini-form setup and turns it into a `session.update`.
@MainActor
final class OpenAIRealtimeClient: LiveVoiceClient {
    nonisolated static let endpoint = "wss://api.openai.com/v1/realtime"

    var onEvent: ((LiveVoiceEvent) -> Void)?
    private let base: URL
    private let apiKey: String
    private let model: String
    private let voice: String
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var reading: Task<Void, Never>?
    private var isClosing = false
    private var setupSent = false
    private var configured = false
    /// A reply is being made, so the user speaking interrupts it.
    private var responding = false
    private var lastAudio: Date?
    /// Calls collected while a reply runs, handed on together when it ends, as Gemini hands them.
    private var calls: [LiveVoiceCall] = []
    /// A reply was asked for while one ran; it is asked for again once that one is done.
    private var wantsReply = false
    /// The server doesn't answer the user by itself: the app reads what they said first, then asks for the reply.
    private let holdsReplies: Bool
    /// The user stopped speaking and the app hasn't yet asked for the reply.
    private var turnWaiting = false
    /// The held turn's number; each end of speech starts a new one.
    private(set) var heldTurn = 0
    /// Whether the server heard the user start speaking and not yet stop.
    private var userSpeaking = false
    private var turnFallback: Task<Void, Never>?
    /// How long to wait for the transcript before answering without it.
    nonisolated static let transcriptWait: Duration = .milliseconds(3500)

    var steersTurns: Bool { holdsReplies }

    init(endpoint: URL, apiKey: String, model: String, voice: String, holdsReplies: Bool = false) {
        base = endpoint
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.holdsReplies = holdsReplies
    }

    func connect(setup: JSONValue) {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        if !model.isEmpty, !(parts.queryItems ?? []).contains(where: { $0.name == "model" }) {
            parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "model", value: model)]
        }
        guard let url = parts.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 32 << 20
        self.session = session
        self.task = task
        task.resume()
        send(Self.sessionUpdate(from: setup, model: model, voice: voice, holdsReplies: holdsReplies))
        setupSent = true
        reading = Task { [weak self] in await self?.read(task) }
    }

    func close() {
        isClosing = true
        turnFallback?.cancel()
        reading?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    // MARK: Translating the setup

    /// Gemini's schema types are upper case ("OBJECT"); JSON Schema's are lower case. Gemini-only keys are dropped.
    static func schema(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var out: [String: JSONValue] = [:]
            for (key, item) in object {
                if key == "type", let type = item.stringValue { out[key] = .string(type.lowercased()) } else { out[key] = schema(item) }
            }
            return .object(out)
        case .array(let items): return .array(items.map(schema))
        default: return value
        }
    }

    static func sessionUpdate(from setup: JSONValue, model: String, voice: String, holdsReplies: Bool = false) -> JSONValue {
        let instructions = setup["systemInstruction"]?["parts"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
        let declarations = setup["tools"]?.arrayValue?.flatMap { $0["functionDeclarations"]?.arrayValue ?? [] } ?? []
        let tools: [JSONValue] = declarations.compactMap { declaration in
            guard let name = declaration["name"]?.stringValue else { return nil }
            let parameters = declaration["parameters"].map(schema) ?? .object(["type": .string("object"), "properties": .object([:])])
            return .object(["type": .string("function"), "name": .string(name),
                            "description": .string(declaration["description"]?.stringValue ?? ""), "parameters": parameters])
        }
        let format: JSONValue = .object(["type": .string("audio/pcm"), "rate": .number(24_000)])
        var session: [String: JSONValue] = [
            "type": .string("realtime"),
            "instructions": .string(instructions),
            "output_modalities": .array([.string("audio")]),
            "audio": .object([
                "input": .object([
                    "format": format,
                    "transcription": .object(["model": .string("gpt-4o-mini-transcribe")]),
                    "turn_detection": .object(holdsReplies
                        ? ["type": .string("server_vad"), "create_response": .bool(false), "interrupt_response": .bool(true)]
                        : ["type": .string("server_vad")]),
                ]),
                "output": .object(["format": format, "voice": .string(voice)]),
            ]),
            "tools": .array(tools),
            "tool_choice": .string("auto"),
        ]
        if !model.isEmpty { session["model"] = .string(model) }
        return .object(["type": .string("session.update"), "session": .object(session)])
    }

    // MARK: Sending

    func sendAudio(_ pcm: Data) {
        send(.object(["type": .string("input_audio_buffer.append"), "audio": .string(Self.upsampled(pcm).base64EncodedString())]))
    }

    func sendImage(_ jpeg: Data) {
        send(.object(["type": .string("conversation.item.create"),
                      "item": .object(["type": .string("message"), "role": .string("user"),
                                       "content": .array([.object(["type": .string("input_image"),
                                                                   "image_url": .string("data:image/jpeg;base64,\(jpeg.base64EncodedString())")])])])]))
    }

    func sendText(_ text: String) {
        send(.object(["type": .string("conversation.item.create"),
                      "item": .object(["type": .string("message"), "role": .string("user"),
                                       "content": .array([.object(["type": .string("input_text"), "text": .string(text)])])])]))
        askForReply()
    }

    func sendToolResponses(_ responses: [(id: String, name: String, response: JSONValue)]) {
        for response in responses {
            let output = (try? JSONEncoder().encode(response.response)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            send(.object(["type": .string("conversation.item.create"),
                          "item": .object(["type": .string("function_call_output"), "call_id": .string(response.id), "output": .string(output)])]))
        }
        askForReply()
    }

    func notify(_ text: String) {
        send(.object(["type": .string("conversation.item.create"),
                      "item": .object(["type": .string("message"), "role": .string("system"),
                                       "content": .array([.object(["type": .string("input_text"), "text": .string(text)])])])]))
        // A held turn's reply, asked for once its transcript arrives, will see this too: asking now would make two.
        if !turnWaiting { askForReply() }
    }

    func replyToTurn(steering: String?, turn: Int) {
        guard holdsReplies, turnWaiting, turn == heldTurn else {
            if holdsReplies { TutorLog.write("A steer for turn \(turn) came after it was over; turn \(heldTurn) is \(turnWaiting ? "held" : "not held").") }
            return
        }
        turnWaiting = false
        turnFallback?.cancel()
        if let steering {
            send(.object(["type": .string("conversation.item.create"),
                          "item": .object(["type": .string("message"), "role": .string("system"),
                                           "content": .array([.object(["type": .string("input_text"), "text": .string(steering)])])])]))
        }
        askForReply()
    }

    /// The reply waits for the transcript, so the app can steer it; if none comes in time, it goes ahead anyway.
    private func holdTurn() {
        guard holdsReplies else { return }
        heldTurn += 1
        turnWaiting = true
        turnFallback?.cancel()
        let turn = heldTurn
        turnFallback = Task { [weak self] in
            try? await Task.sleep(for: Self.transcriptWait)
            guard !Task.isCancelled, let self, self.turnWaiting, self.heldTurn == turn else { return }
            TutorLog.write("No steer came in time; answering without it.")
            self.replyToTurn(steering: nil, turn: turn)
        }
    }

    func microphoneMuted() {
        // The server can't hear silence that is never sent, so it would wait for the end of this turn for ever.
        guard userSpeaking else { return }
        userSpeaking = false
        send(.object(["type": .string("input_audio_buffer.commit")]))
        onEvent?(.heard(false))
        holdTurn()
        TutorLog.write("Muted while speaking: the turn ends there.")
    }

    private func askForReply() {
        if responding { wantsReply = true } else { send(.object(["type": .string("response.create")])) }
    }

    /// 16 kHz PCM to 24 kHz, by straight lines between samples: the microphone's rate to the one Realtime takes.
    nonisolated static func upsampled(_ pcm: Data) -> Data {
        let count = pcm.count / 2
        guard count > 1 else { return pcm }
        let samples: [Int16] = pcm.withUnsafeBytes { raw in (0..<count).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) } }
        let outCount = count * 3 / 2
        var out = [Int16](repeating: 0, count: outCount)
        for index in 0..<outCount {
            let position = Double(index) * 2 / 3
            let left = min(Int(position), count - 1), right = min(left + 1, count - 1)
            let fraction = position - Double(left)
            out[index] = Int16((Double(samples[left]) * (1 - fraction) + Double(samples[right]) * fraction).rounded())
        }
        var data = Data(capacity: outCount * 2)
        for sample in out { withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private func send(_ message: JSONValue) {
        guard let task, let data = try? JSONEncoder().encode(message), let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.finish(error.localizedDescription) }
        }
    }

    // MARK: Receiving

    private func read(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let event = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
                handle(event)
            } catch {
                var reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
                if reason?.isEmpty ?? true { reason = task.closeCode == .invalid ? error.localizedDescription : "Closed (\(task.closeCode.rawValue))" }
                finish(reason)
                return
            }
        }
    }

    private func finish(_ reason: String?) {
        guard task != nil else { return }
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
        onEvent?(.closed(isClosing ? nil : reason))
    }

    /// Event names from both the GA protocol and the earlier beta, which some compatible servers still send.
    private func handle(_ event: JSONValue) {
        guard let type = event["type"]?.stringValue else { return }
        switch type {
        case "session.updated":
            if !configured {
                configured = true
                onEvent?(.setupComplete)
            }
        case "response.created":
            responding = true
        case "response.output_audio.delta", "response.audio.delta":
            if let encoded = event["delta"]?.stringValue, let pcm = Data(base64Encoded: encoded) {
                lastAudio = .now
                onEvent?(.audio(pcm))
            }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            if let text = event["delta"]?.stringValue, !text.isEmpty { onEvent?(.tutorSaid(text)) }
        case "conversation.item.input_audio_transcription.completed":
            if let text = event["transcript"]?.stringValue, !text.isEmpty { onEvent?(.studentSaid(text)) }
        case "input_audio_buffer.speech_started":
            userSpeaking = true
            onEvent?(.heard(true))
            if turnWaiting {
                // They carried on speaking: the reply waits for the end of this, with what came before.
                turnWaiting = false
                turnFallback?.cancel()
            }
            // The server cuts its reply off itself; what is queued to play goes too.
            if responding || lastAudio.map({ Date.now.timeIntervalSince($0) < 20 }) == true {
                lastAudio = nil
                onEvent?(.interrupted)
            }
        case "input_audio_buffer.speech_stopped":
            userSpeaking = false
            onEvent?(.heard(false))
            holdTurn()
        case "response.function_call_arguments.done":
            guard let name = event["name"]?.stringValue, let id = event["call_id"]?.stringValue else { break }
            let args = event["arguments"]?.stringValue.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }?.objectValue ?? [:]
            if !calls.contains(where: { $0.id == id }) { calls.append(LiveVoiceCall(id: id, name: name, args: args)) }
        case "response.done":
            responding = false
            // Calls the streaming events missed are in the finished reply.
            for item in event["response"]?["output"]?.arrayValue ?? [] where item["type"]?.stringValue == "function_call" {
                guard let id = item["call_id"]?.stringValue, let name = item["name"]?.stringValue, !calls.contains(where: { $0.id == id }) else { continue }
                let args = item["arguments"]?.stringValue.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }?.objectValue ?? [:]
                calls.append(LiveVoiceCall(id: id, name: name, args: args))
            }
            if event["response"]?["status"]?.stringValue == "failed" {
                let why = event["response"]?["status_details"]?["error"]?["message"]?.stringValue ?? "unknown"
                TutorLog.write("Realtime reply failed: \(why)")
            }
            if calls.isEmpty {
                onEvent?(.turnComplete(more: false))
            } else {
                let made = calls
                calls = []
                onEvent?(.toolCalls(made))
            }
            if wantsReply {
                wantsReply = false
                send(.object(["type": .string("response.create")]))
            }
        case "error":
            let message = event["error"]?["message"]?.stringValue ?? "unknown"
            TutorLog.write("Realtime error: \(message)")
            // An error before the session is set up means it never will be.
            if !configured { finish(message) }
        default:
            break
        }
    }
}

/// Microphone sound held while a live connection is set up, so speech that starts before the server is ready isn't lost.
/// Keeps the latest `limit` bytes: about ten seconds of 16 kHz, 16-bit sound by default.
struct HeldAudio {
    private(set) var chunks: [Data] = []
    private(set) var bytes = 0
    var limit = 320_000

    mutating func append(_ chunk: Data) {
        chunks.append(chunk)
        bytes += chunk.count
        while bytes > limit, let first = chunks.first {
            bytes -= first.count
            chunks.removeFirst()
        }
    }

    /// Everything held, oldest first, leaving nothing.
    mutating func drain() -> [Data] {
        defer { chunks = []; bytes = 0 }
        return chunks
    }
}
