import UIKit
import PencilKit
import AVFoundation

/// A spoken session with the Gemini Live tutor about the open notebook. It sees still pictures of the page, never a
/// stream: when a session starts, when the student starts talking, when it asks to look, and while watching, when the
/// writing settles. It draws on the agent layer, which the student keeps or dismisses.
@MainActor
@Observable
final class TutorSession: AudioSessionUser {
    enum State: Equatable {
        case off, connecting, listening, speaking
        case failed(String)
    }

    /// `shown` is maths the assistant put in its panel to be read, set with TeX.
    enum Speaker { case student, tutor, note, shown }

    struct Line: Identifiable {
        let id = UUID()
        let speaker: Speaker
        var text: String
        let time: Date
        /// A proof Lean checked, which the panel shows as an outline; `text` holds it in full for transcripts.
        var proof: LeanProof?
        var claim = ""
        /// A calculation Maxima did, which the panel shows as a card; `text` holds it in plain text for transcripts.
        var computed: MaximaShown?
    }

    /// The part of a page the tutor was last shown, in page points. Its tools place marks in this picture's terms.
    private struct Frame {
        let pageID: UUID
        let rect: CGRect
        /// The share of the picture's height taken by the strip across its top that names the page. The tutor's coordinates
        /// run over the whole picture, strip included, so they are mapped past it.
        var strip: CGFloat = 0

        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: rect.minX + x / 1000 * rect.width, y: rect.minY + (y / 1000 - strip) / (1 - strip) * rect.height)
        }

        func size(_ width: Double, _ height: Double) -> CGSize {
            CGSize(width: width / 1000 * rect.width, height: height / 1000 / (1 - strip) * rect.height)
        }
    }

    private(set) var state = State.off

    /// What the assistant is busy with between hearing the user and answering, as far as the connection shows it.
    /// Gemini does nothing between turns, so once a turn ends there is nothing left in the background.
    enum Work: Equatable {
        case none
        /// Something was asked of it (the user stopped speaking, a button sent a request, a tool's answer went back)
        /// and its reply hasn't started.
        case thinking
        /// It asked for tools, and the app is carrying them out.
        case acting
        /// It handed a question to the thinking model (Think Harder) and waits for the answer.
        case deliberating

        /// Carrying out tools, the thinking model's included: its reply comes once they are done.
        var usesTools: Bool { self == .acting || self == .deliberating }

        var logged: String {
            switch self {
            case .none: "idle"
            case .thinking: "thinking"
            case .acting: "working on the page"
            case .deliberating: "thinking harder"
            }
        }
    }

    private(set) var work = Work.none {
        didSet { if work != oldValue { TutorLog.write("The panel shows the assistant \(work.logged).") } }
    }
    @ObservationIgnored private var workCheck: Task<Void, Never>?
    /// How long a request may go without a reply before the panel stops saying the assistant is on it.
    private static let replyWait: Duration = .seconds(45)
    private(set) var lines: [Line] = []
    /// How many of the lines are in the log already.
    private var loggedLines = 0
    var isMuted = false {
        didSet {
            audio?.isMuted = isMuted
            if isMuted, !oldValue { client?.microphoneMuted() }
        }
    }
    /// Sends a new picture whenever the writing on the page settles, so the tutor can follow along.
    var watchesWriting = false { didSet { if watchesWriting != oldValue { watchChanged() } } }
    @ObservationIgnored private var isKeeping = false
    /// How loud the microphone is, 0 to 1, so the student can see they are heard.
    private(set) var micLevel: Float = 0
    /// A short word on the bar about something just done, like showing the page.
    private(set) var notice: String?
    /// Whether the panel is up. Opening it starts nothing: a session starts from the panel's Start button.
    var isPanelOpen = false
    /// While on, a box dragged over the page picks the part the assistant should look at.
    var isSelectingArea = false
    /// The part of a page the user boxed. While there is one, the pictures the assistant gets show only it, enlarged,
    /// and writing with no place given goes under it.
    private(set) var focus: Focus?

    struct Focus {
        let pageID: UUID
        let rect: CGRect
        var thumbnail: UIImage?
    }

    var isActive: Bool {
        switch state {
        case .connecting, .listening, .speaking: true
        case .off, .failed: false
        }
    }

    /// What the tutor said last, for the caption, without the markup its transcript sometimes carries.
    var caption: String? { lines.last { $0.speaker == .tutor }.map { Self.spoken($0.text) } }

    /// What the student is saying, while they are the last to speak.
    var studentCaption: String? {
        guard let last = lines.last, last.speaker == .student else { return nil }
        return last.text
    }

    static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]{0,40}>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(^|\\s)#{1,6}\\s", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\*{1,2}", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ObservationIgnored private unowned let editor: EditorSession
    @ObservationIgnored private var client: (any LiveVoiceClient)?
    @ObservationIgnored private var audio: TutorAudio?
    @ObservationIgnored private var frame: Frame?
    @ObservationIgnored private var sentKey: String?
    @ObservationIgnored private var resumeHandle: String?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var endedAt: Date?
    @ObservationIgnored private var setupDone = false
    @ObservationIgnored private var resumingEarlier = false
    /// Whether Start picks the last conversation up again: Gemini keeps one for two hours after it ends.
    private(set) var canResume = false
    private static let resumeWindow: TimeInterval = 110 * 60
    @ObservationIgnored private var studentTalking = false
    @ObservationIgnored private var thinks = false
    @ObservationIgnored private var teXGate = TeXGate()
    /// Whether this connection has lean_check: set when it connects, from Settings › Lean.
    @ObservationIgnored private var checksInLean = false
    /// Whether this connection has prove_in_lean: Lean is set up and there is an OpenAI key for the prover.
    @ObservationIgnored private var provesInLean = false
    /// This session's Maxima notebook: the cells that ran cleanly, sent again with each new one so definitions carry over.
    /// The service keeps recent runs, so only the new cell is worked out.
    @ObservationIgnored private var maximaCells: [(id: String, code: String)] = []
    @ObservationIgnored private var maximaCount = 0
    /// A proof the prover is working on and has paused to ask the user about, carried on by answer_prover.
    @ObservationIgnored private var prover: LeanProver?
    @ObservationIgnored private var proverClaim = ""
    @ObservationIgnored private var proverStarted = Date.now
    /// The panel line that shows where the prover is, updated in place.
    @ObservationIgnored private var proverLine: UUID?
    /// The last proof the prover finished, for walking through it a step at a time.
    @ObservationIgnored private var lastProof: LeanProof?
    /// The prover's question while it waits for the user's answer.
    @ObservationIgnored private var proverAsks: String?
    /// What the microphone heard while the connection was being set up, sent once it is.
    @ObservationIgnored private var heldAudio = HeldAudio()
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var speakingCheck: Task<Void, Never>?
    @ObservationIgnored private var noticeFade: Task<Void, Never>?
    @ObservationIgnored private var audioThisTurn = 0
    /// Whether the assistant is partway through a reply, so a dropped connection knows it cut one off.
    @ObservationIgnored private var replyOpen = false
    /// A reply the connection cut off, still to be finished once it is back.
    @ObservationIgnored private var cutReply = false
    /// Set when a dropped connection couldn't be resumed: the new conversation gets the transcript so far.
    @ObservationIgnored private var carryOver = false

    /// Think Harder, as set in the panel or in Settings. It is part of a connection's setup, so changing it while a
    /// session runs reconnects at once, carrying the conversation on.
    private(set) var thinksHarder = TutorSettings.thinksHarder
    @ObservationIgnored private var settingsWatch: NSObjectProtocol?

    init(editor: EditorSession) {
        self.editor = editor
        settingsWatch = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyThinking() }
        }
    }

    isolated deinit {
        if let settingsWatch { NotificationCenter.default.removeObserver(settingsWatch) }
    }

    func setThinksHarder(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: TutorSettings.thinksKey)
        applyThinking()
    }

    /// Brings a running session in line with Think Harder: a new connection with or without the think_hard tool, given
    /// the transcript so far. Gemini refuses to resume a conversation set up differently ("invalid argument").
    private func applyThinking() {
        let want = TutorSettings.thinksHarder
        if thinksHarder != want { thinksHarder = want }
        guard isActive, setupDone, want != thinks else { return }
        TutorLog.write("Think Harder turned \(want ? "on" : "off"); reconnecting to apply it.")
        if replyOpen {
            replyOpen = false
            cutReply = true
            audio?.flush()
            if state == .speaking { state = .listening }
        }
        resumeHandle = nil
        carryOver = true
        show(notice: want ? String(localized: "Thinking harder") : String(localized: "Thinking faster"))
        reconnect()
    }

    private var layer: AgentLayer { editor.agentLayer }
    private var document: NotebookDocument { editor.document }

    // MARK: Starting and stopping

    func toggle() {
        if isActive { stop() } else { Task { await start() } }
    }

    /// The bar's Assistant button: shows the panel, or ends the session and puts the panel away.
    func togglePanel() {
        if isPanelOpen || isActive { closePanel() } else { isPanelOpen = true }
    }

    /// Ends any session and puts the panel away. Marks not yet kept stay on the page until the panel is opened again.
    func closePanel() {
        stop()
        acknowledgeFailure()
        isSelectingArea = false
        isPanelOpen = false
    }

    // MARK: A boxed area

    /// Takes a box the user dragged over the page, in window points, as the part to look at.
    func selectArea(fromWindow rect: CGRect) {
        isSelectingArea = false
        guard rect.width >= 16, rect.height >= 16, let region = editor.canvas?.pageRegion(fromWindow: rect),
              document.pages.indices.contains(region.index), region.rect.width >= 8, region.rect.height >= 8 else { return }
        let chosen = Focus(pageID: document.pages[region.index].id, rect: region.rect.integral)
        focus = chosen
        TutorLog.write("Boxed an area of \(Int(chosen.rect.width))×\(Int(chosen.rect.height)) points.")
        Task {
            guard let shot = await picture(), focus?.rect == chosen.rect, focus?.pageID == chosen.pageID else { return }
            focus?.thumbnail = UIImage(data: shot.jpeg)
            guard isActive, let client else { return }
            sentKey = shot.key
            frame = shot.frame
            client.sendImage(shot.jpeg)
            client.sendText("(The user boxed part of the page. The newest picture shows only that area, enlarged; what they ask now is about it, until they clear the box. Tool coordinates refer to this picture.)")
            show(notice: String(localized: "Showed the assistant the boxed area"))
        }
    }

    /// Lets go of the boxed area: the assistant sees what's showing of the page again.
    func clearArea() {
        guard focus != nil else { return }
        focus = nil
        guard isActive else { return }
        Task {
            await sendPicture(force: true)
            client?.sendText("(The user cleared the boxed area. The newest picture shows the whole visible page again.)")
        }
    }

    func start() async {
        guard !isActive else { return }
        if case .failure(let problem) = TutorSettings.makeLiveClient() { return fail(problem.localizedDescription) }
        guard await AVAudioApplicationPermission.request() else { return fail(TutorError.microphoneDenied.localizedDescription) }
        state = .connecting
        warmLean()
        do {
            guard try await AudioSessionOwner.shared.claimConversation(for: self) else {
                return fail(String(localized: "Stop the recording first."))
            }
        } catch {
            return fail(error.localizedDescription)
        }
        resumingEarlier = canResume && resumeHandle != nil && endedAt.map { Date.now.timeIntervalSince($0) < Self.resumeWindow } == true
        if !resumingEarlier {
            lines = []
            loggedLines = 0
            startedAt = .now
            resumeHandle = nil
        }
        canResume = false
        reconnects = 0
        sentKey = nil
        frame = nil
        connect()
    }

    func stop() {
        guard state != .off else { return }
        let wasActive = isActive
        watcher?.cancel()
        watcher = nil
        speakingCheck?.cancel()
        speakingCheck = nil
        settle()
        watchesWriting = false
        if let stats = audio?.currentStats {
            TutorLog.write("Session ended. Mic chunks sent \(stats.chunksSent), tutor buffers queued \(stats.buffersQueued), played \(stats.buffersPlayed), engine rebuilds \(stats.rebuilds)\(stats.lastProblem.map { ", last problem: \($0)" } ?? "").")
        }
        micLevel = 0
        client?.onEvent = nil
        client?.close()
        client = nil
        audio?.stop()
        audio = nil
        AudioSessionOwner.shared.releaseConversation(by: self)
        state = .off
        if wasActive {
            saveTranscript()
            endedAt = .now
            canResume = resumeHandle != nil && !lines.isEmpty
        }
    }

    /// Forgets the last conversation, so the next session starts afresh.
    func newConversation() {
        guard !isActive else { return }
        acknowledgeFailure()
        lines = []
        loggedLines = 0
        resumeHandle = nil
        startedAt = nil
        canResume = false
    }

    func giveWayToRecording() { stop() }

    /// Puts away the message a session that stopped left on the bar.
    func acknowledgeFailure() {
        if case .failed = state { state = .off }
    }

    private func fail(_ message: String) {
        TutorLog.write("Failed: \(message)")
        let lines = self.lines
        stop()
        self.lines = lines
        state = .failed(message)
    }

    private func connect() {
        thinks = TutorSettings.thinksHarder
        checksInLean = LeanSettings.isConfigured
        provesInLean = LeanProver.isAvailable
        // Only Gemini keeps a conversation to resume; another provider starts a new one from the transcript.
        if !TutorSettings.liveProvider.resumes, resumeHandle != nil {
            resumeHandle = nil
            if lines.contains(where: { $0.speaker != .note }) { carryOver = true }
        }
        TutorLog.write("Connecting to \(TutorSettings.liveProvider.title), \(TutorSettings.liveModel), voice \(TutorSettings.liveVoice), \(thinks ? "Think Harder on" : "Think Harder off")\(resumeHandle == nil ? "" : ", resuming").")
        setupDone = false
        let client: any LiveVoiceClient
        switch TutorSettings.makeLiveClient() {
        case .success(let made): client = made
        case .failure(let problem): return fail(problem.localizedDescription)
        }
        client.onEvent = { [weak self] event in self?.handle(event) }
        self.client = client
        // The microphone starts now rather than once the connection is ready, a second or two later, so what the user
        // says straight after pressing Start is held and sent instead of lost.
        // A reconnect keeps what was held since the connection dropped.
        if audio == nil {
            heldAudio = HeldAudio()
            startAudio()
        }
        guard isActive else { return }
        client.connect(setup: setup())
    }

    // MARK: Events

    private func handle(_ event: GeminiLiveClient.Event) {
        switch event {
        case .setupComplete:
            TutorLog.write("Setup complete.")
            setupDone = true
            reconnects = 0
            let held = heldAudio.drain()
            if !held.isEmpty {
                TutorLog.write("Sending \(held.count) pieces of sound the microphone heard while connecting.")
                for chunk in held { client?.sendAudio(chunk) }
            }
            if audio == nil { startAudio() }
            if state != .connecting, isActive {
                // Back after a dropped connection.
                let fresh = carryOver, cut = cutReply
                carryOver = false
                cutReply = false
                guard fresh || cut else { return }
                Task {
                    await sendPicture(force: true)
                    if fresh {
                        client?.sendText(recap(cut: cut))
                    } else {
                        client?.sendText("(The connection dropped while you were answering and has just come back. Your last reply was cut off; finish what the user asked, without greeting them or apologising at length.)")
                    }
                }
            }
            if state == .connecting {
                state = .listening
                Task {
                    await sendPicture(force: true)
                    let boxed = focus == nil ? "" : " The picture shows only the part of the page they boxed."
                    if resumingEarlier {
                        resumingEarlier = false
                        append(String(localized: "Picked up where you left off."), by: .note)
                        client?.sendText("(The user resumed this session after a pause.\(boxed) The newest picture shows the page as it is now. Don't greet them again; say you're back in two or three words.)")
                        return
                    }
                    client?.sendText(TutorSettings.style == .tutor
                        ? "(The student just started a tutoring session on the page you can see.\(boxed) Greet them in one short sentence.)"
                        : "(The user just started a session on the page you can see.\(boxed) Say hello in a few words; don't describe the page.)")
                }
            }
        case .audio(let pcm):
            if audioThisTurn == 0 { TutorLog.write("The tutor's voice is arriving.") }
            audioThisTurn += 1
            replyOpen = true
            speakingCheck?.cancel()
            if work == .thinking { settle() }
            audio?.play(pcm)
            state = .speaking
        case .heard(let started):
            if started { settle() } else if !isMuted { awaitReply() }
        case .studentSaid(let text):
            if !studentTalking {
                studentTalking = true
                Task { await sendPicture(force: false) }
            }
            append(text, by: .student)
            if client?.steersTurns == true { steerTurn(after: text) }
        case .tutorSaid(let text):
            replyOpen = true
            append(text, by: .tutor)
        case .interrupted:
            TutorLog.write("The student interrupted.")
            settle()
            replyOpen = false
            audio?.flush()
            state = .listening
        case .turnComplete(let more):
            logExchange()
            TutorLog.write("Turn complete: \(audioThisTurn) pieces of voice\(audio.map { ", engine stats: mic chunks \($0.currentStats.chunksSent), queued \($0.currentStats.buffersQueued), played \($0.currentStats.buffersPlayed)" } ?? "").")
            audioThisTurn = 0
            replyOpen = false
            studentTalking = false
            if more {
                // Gemini says it isn't done: it will start another turn of its own.
                if !work.usesTools { awaitReply() }
            } else if !work.usesTools {
                settle()
            }
            if audio?.isPlaying != true, isActive {
                state = .listening
            } else {
                checkSpeakingEnds()
            }
        case .toolCalls(let calls):
            TutorLog.write("Tool calls: \(calls.map { "\($0.name) \(Self.logText($0.args))" }.joined(separator: "; ")).")
            settle()
            let long: Set<String> = [Tool.thinkHard.rawValue, Tool.proveInLean.rawValue, Tool.answerProver.rawValue]
            work = calls.contains { long.contains($0.name) } ? .deliberating : .acting
            Task { await answer(calls) }
        case .toolCancelled:
            break
        case .goAway:
            TutorLog.write("The server is about to close the connection; reconnecting.")
            reconnect()
        case .resumable(let handle):
            resumeHandle = handle
        case .closed(let reason):
            TutorLog.write("Connection closed: \(reason ?? "by the app").")
            settle()
            guard isActive else { return }
            if replyOpen {
                // The rest of the reply is lost with the connection; say so rather than leave it hanging.
                replyOpen = false
                cutReply = true
                audioThisTurn = 0
                studentTalking = false
                audio?.flush()
                if let last = lines.indices.last, lines[last].speaker == .tutor { lines[last].text += " …" }
                append(String(localized: "The connection dropped mid-reply; reconnecting."), by: .note)
                if state == .speaking { state = .listening }
            }
            if !setupDone, resumeHandle != nil, reconnects < 2 {
                // The handle was refused, most likely because it ran out: carry on as a new conversation.
                TutorLog.write("Couldn't resume; starting a new conversation.")
                resumeHandle = nil
                if resumingEarlier {
                    resumingEarlier = false
                    append(String(localized: "Couldn't pick up the earlier conversation, so this is a new one."), by: .note)
                } else if lines.contains(where: { $0.speaker != .note }) {
                    // Mid-session: the new conversation is told what was said, so it carries on instead of starting blank.
                    carryOver = true
                    append(String(localized: "Gemini lost the conversation, so a new one carries on from the transcript."), by: .note)
                }
                reconnect()
            } else if resumeHandle != nil, reconnects < 2 {
                reconnect()
            } else if !TutorSettings.liveProvider.resumes, setupDone, reconnects < 2 {
                // A provider that can't resume carries on in a new conversation, told what was said.
                if lines.contains(where: { $0.speaker != .note }) { carryOver = true }
                reconnect()
            } else {
                fail(reason ?? String(localized: "The connection to \(TutorSettings.liveProvider.title) closed."))
            }
        }
    }

    /// What the user and the assistant said in the turn just ended, for the log, so a session can be read back later.
    private func logExchange() {
        let fresh = lines[min(loggedLines, lines.count)...]
        loggedLines = lines.count
        for line in fresh where line.speaker == .student || line.speaker == .tutor {
            TutorLog.write("\(line.speaker == .student ? "User" : "Assistant") said: \(TutorLog.quote(line.text, limit: 400))")
        }
    }

    /// A tool call's arguments for the log, cut short.
    static func logText(_ args: [String: JSONValue]) -> String {
        guard let data = try? JSONEncoder().encode(JSONValue.object(args)) else { return "" }
        return TutorLog.quote(String(decoding: data, as: UTF8.self), limit: 800)
    }

    /// For a conversation that replaces one Gemini lost: the transcript so far, latest last, cut to fit.
    private func recap(cut: Bool) -> String {
        var said: [String] = []
        var length = 0
        for line in lines.reversed() {
            let who: String
            switch line.speaker {
            case .student: who = "User"
            case .tutor: who = "You"
            case .shown: who = "You showed in the panel"
            case .note: continue
            }
            let entry = "\(who): \(line.text)"
            length += entry.count
            if length > 4_000 { break }
            said.insert(entry, at: 0)
        }
        let ending = cut
            ? "Your last reply was cut off by the drop. Answer the user's last request now, in full, without greeting them."
            : "Don't greet them; say you're back in two or three words."
        return "(This is a new connection, and a new conversation, carrying on from the old one. The newest picture shows the page as it is now. The conversation so far:\n\(said.joined(separator: "\n"))\n\(ending))"
    }

    /// A connection lasts about ten minutes; the session carries on over a new one from where it was.
    private func reconnect() {
        guard isActive else { return }
        reconnects += 1
        client?.onEvent = nil
        client?.close()
        connect()
    }

    private func startAudio() {
        let audio = TutorAudio()
        audio.isMuted = isMuted
        audio.onChunk = { [weak self] chunk in
            guard let self else { return }
            if self.setupDone { self.client?.sendAudio(chunk) } else { self.heldAudio.append(chunk) }
        }
        audio.onLevel = { [weak self] level in
            guard let self else { return }
            // Moves quickly up and slowly down, like a meter.
            self.micLevel = max(level, self.micLevel * 0.6)
        }
        audio.onLog = { TutorLog.write($0) }
        audio.onDrained = { [weak self] in
            guard let self, self.state == .speaking else { return }
            self.state = .listening
        }
        do {
            try audio.start()
            self.audio = audio
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Transcript pieces don't always carry the space between two words, or after a full stop. A space goes in when the
    /// two pieces end and start with whole words that don't make one word together.
    static func separator(between previous: String, and next: String) -> String {
        guard let end = previous.last, let start = next.first, !end.isWhitespace, !start.isWhitespace else { return "" }
        if ".,!?;:".contains(end) { return start.isLetter || start.isNumber ? " " : "" }
        guard end.isLetter, start.isLetter else { return "" }
        let tail = String(previous.reversed().prefix { $0.isLetter || $0 == "'" }.reversed())
        let head = String(next.prefix { $0.isLetter || $0 == "'" })
        guard !tail.isEmpty, !head.isEmpty else { return "" }
        if isWord(tail + head) { return "" }
        return isWord(tail) && isWord(head) ? " " : ""
    }

    private static let checker = UITextChecker()

    private static func isWord(_ word: String) -> Bool {
        let range = NSRange(location: 0, length: (word as NSString).length)
        return checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en").location == NSNotFound
    }

    private func append(_ text: String, by speaker: Speaker) {
        if let last = lines.indices.last, lines[last].speaker == speaker, speaker != .note, speaker != .shown {
            lines[last].text += Self.separator(between: lines[last].text, and: text) + text
        } else {
            lines.append(Line(speaker: speaker, text: text.trimmingCharacters(in: .whitespaces), time: .now))
        }
    }

    // MARK: Pictures of the page

    /// If the player never says it has finished, the bar still goes back to listening once the voice must be over.
    private func checkSpeakingEnds() {
        speakingCheck?.cancel()
        let wait = (audio?.secondsLeft ?? 0) + 1
        speakingCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.state == .speaking else { return }
            TutorLog.write("The player never reported the end of the voice; back to listening.")
            self.state = .listening
        }
    }

    /// Shows the tutor the page as it is now, and asks it to say what it sees.
    func lookNow() {
        guard isActive else { return }
        show(notice: String(localized: focus == nil ? "Showed the assistant the page" : "Showed the assistant the boxed area"))
        Task {
            await sendPicture(force: true)
            awaitReply()
            client?.sendText("(The student pressed Show the Page. Look at the newest picture and briefly say what you notice, or answer what they just asked about it.)")
        }
    }

    /// Whether every page is being sent, so the button can't start a second run on top of it.
    private(set) var isShowingAllPages = false

    /// The most pages one press sends, so a long notebook doesn't flood the connection.
    static let allPagesLimit = 20

    /// Shows the assistant every page that has something on it, first to last, each whole and named "Page n of N", then
    /// the current view again, so the place its writing lands stays the part of the page on screen.
    func lookAtAllPages() {
        guard isActive, !isShowingAllPages else { return }
        isShowingAllPages = true
        Task {
            defer { isShowingAllPages = false }
            let (pages, skipped) = await notebookPictures()
            guard isActive, let client else { return }
            for page in pages {
                client.sendImage(page.jpeg)
                TutorLog.write("Sent \(page.label), \(page.jpeg.count / 1024) KB.")
            }
            let sent = pages.count
            show(notice: sent == 1 ? String(localized: "Showed the assistant 1 page")
                                   : String(localized: "Showed the assistant \(sent) pages"))
            await sendPicture(force: true)
            let more = skipped > 0 ? " \(skipped) later pages with writing were left out; ask the user to show them if needed." : ""
            awaitReply()
            self.client?.sendText("(The user pressed Show All Pages. The last \(sent) pictures before the newest are every page of the notebook with something on it, in order, each labelled with its page number; blank paper pages were left out.\(more) The newest picture is what is on screen now, and tool coordinates refer to it. Take in the whole notebook, then briefly say what it covers, or answer what they just asked about it.)")
        }
    }

    /// Every page with something on it (ink, items, or an imported PDF or picture behind it), first to last, each whole and named "Page n of N", up to the limit; and how
    /// many more pages with writing were left out.
    private func notebookPictures() async -> (pages: [(label: String, jpeg: Data)], skipped: Int) {
        let assets = document.package.assetsDirectory
        let count = document.pages.count
        var pages: [(label: String, jpeg: Data)] = [], skipped = 0
        for (index, page) in document.pages.enumerated() {
            let ink = await document.ink(page.id)
            guard Self.hasSomething(page, ink: ink) else { continue }
            guard pages.count < Self.allPagesLimit else { skipped += 1; continue }
            let marks = layer.marks(on: page.id)
            let rect = CGRect(origin: .zero, size: page.size)
            let label = "Page \(index + 1) of \(count)"
            let shot = await Task.detached(priority: .userInitiated) {
                Self.render(page: page, rect: rect, ink: ink, marks: marks, assets: assets, label: label)
            }.value
            if let shot { pages.append((label, shot.jpeg)) }
        }
        return (pages, skipped)
    }

    /// Whether a page is worth showing: it has ink or items, or it is a page of an imported PDF or picture, whose
    /// writing may be part of the file itself (a Notability export flattens its handwriting into the PDF).
    nonisolated static func hasSomething(_ page: NotebookPage, ink: PKDrawing) -> Bool {
        !ink.strokes.isEmpty || !page.items.isEmpty || page.background.assetFile != nil
    }

    private func show(notice: String) {
        self.notice = notice
        noticeFade?.cancel()
        noticeFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Sends what is showing of the current page, unless the tutor has already seen it just so.
    private func sendPicture(force: Bool) async {
        guard let client, let shot = await picture() else { return }
        guard force || shot.key != sentKey else { return }
        sentKey = shot.key
        frame = shot.frame
        TutorLog.write("Sent a picture of the page, \(shot.jpeg.count / 1024) KB.")
        client.sendImage(shot.jpeg)
    }

    private func pictureKey(page: NotebookPage, rect: CGRect, ink: PKDrawing?) -> String {
        let bounds = ink?.bounds.integral ?? .zero
        return "\(page.id)|\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))|\(ink?.strokes.count ?? 0)|\(bounds)|\(page.items.count)"
    }

    private func visible() -> (page: NotebookPage, rect: CGRect)? {
        let index = editor.currentPage
        guard document.pages.indices.contains(index) else { return nil }
        let page = document.pages[index]
        let rect = editor.canvas?.visibleRect(ofPage: index) ?? CGRect(origin: .zero, size: page.size)
        return (page, rect)
    }

    /// What the assistant looks at: the boxed area while there is one, else what's showing of the current page.
    private func looked() -> (page: NotebookPage, rect: CGRect)? {
        if let focus, let page = document.pages.first(where: { $0.id == focus.pageID }) { return (page, focus.rect) }
        return visible()
    }

    private func picture() async -> (jpeg: Data, frame: Frame, key: String)? {
        guard let (page, rect) = looked() else { return nil }
        let ink = await document.ink(page.id)
        let marks = layer.marks(on: page.id)
        let assets = document.package.assetsDirectory
        let number = (document.pages.firstIndex { $0.id == page.id } ?? 0) + 1
        let boxed = focus?.pageID == page.id && focus?.rect == rect
        let label = "Page \(number) of \(document.pages.count)" + (boxed ? " · boxed area" : "")
        let key = pictureKey(page: page, rect: rect, ink: ink) + "|" + label
        let shot = await Task.detached(priority: .userInitiated) {
            Self.render(page: page, rect: rect, ink: ink, marks: marks, assets: assets, label: label)
        }.value
        guard let shot else { return nil }
        return (shot.jpeg, Frame(pageID: page.id, rect: rect, strip: shot.strip), key)
    }

    /// The part of the page looked at with the tutor's own marks on it, its long side at most 1024 pixels; a small boxed area
    /// is enlarged up to three times so its writing stays legible. A strip across the top names the page, like "Page 2 of 5",
    /// so the tutor can tell the pictures of different pages apart; it comes back with the share of the height it takes.
    nonisolated private static func render(page: NotebookPage, rect: CGRect, ink: PKDrawing, marks: [AgentMark], assets: URL,
                                           label: String) -> (jpeg: Data, strip: CGFloat)? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let fit = min(1024 / max(rect.width, rect.height), 3)
        let whole = PageRenderer.image(of: page, ink: ink, assets: assets, width: page.size.width * fit)
        let band: CGFloat = 30
        let content = CGSize(width: (rect.width * fit).rounded(), height: (rect.height * fit).rounded())
        let size = CGSize(width: content.width, height: content.height + band)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            ctx.setFillColor(UIColor(white: 0.9, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: band))
            (label as NSString).draw(at: CGPoint(x: 10, y: 6), withAttributes: [
                .font: UIFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: UIColor.black,
            ])
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(x: 0, y: band, width: size.width, height: content.height))
            ctx.translateBy(x: 0, y: band)
            ctx.scaleBy(x: fit, y: fit)
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            whole.draw(in: CGRect(origin: .zero, size: page.size))
            for mark in marks { mark.draw(in: ctx, onDark: false) }
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.75) else { return nil }
        return (jpeg, band / size.height)
    }

    private func watchChanged() {
        watcher?.cancel()
        watcher = nil
        guard watchesWriting else { return }
        watcher = Task { [weak self] in
            var settled: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isActive, let (page, rect) = self.looked() else { continue }
                let key = self.pictureKey(page: page, rect: rect, ink: self.document.loadedInk(page.id))
                // Sent once it has stayed the same for a beat, so a picture isn't sent in the middle of a word.
                if key == settled, key != self.sentKey {
                    await self.sendPicture(force: false)
                }
                settled = key
            }
        }
    }

    // MARK: Tools

    private func answer(_ calls: [GeminiLiveClient.Call]) async {
        var responses: [(id: String, name: String, response: JSONValue)] = []
        for call in calls {
            let output = await run(call)
            let response: [String: JSONValue] = ["output": output]
            responses.append((call.id, call.name, .object(response)))
        }
        client?.sendToolResponses(responses)
        if work.usesTools { awaitReply() }
    }

    /// Something is now waiting on the assistant's reply.
    private func awaitReply() {
        guard isActive else { return }
        work = .thinking
        workCheck?.cancel()
        workCheck = Task { [weak self] in
            try? await Task.sleep(for: Self.replyWait)
            guard !Task.isCancelled, let self, self.work == .thinking else { return }
            TutorLog.write("No reply came; the panel stops saying the assistant is thinking.")
            self.work = .none
        }
    }

    /// Nothing is waiting on the assistant any more.
    private func settle() {
        workCheck?.cancel()
        workCheck = nil
        if work != .none { work = .none }
    }

    /// Asks the thinking model, with the page as the user sees it, and puts its answer in the panel or on the page itself.
    /// The live model used to copy the answer out with show_math or write_text, and often put it in the panel when the user
    /// had asked for the page; it gets back only the start of the answer, to say what was found.
    private func thinkHard(_ question: String, context: String, wholeNotebook: Bool, onPage: Bool) async -> JSONValue {
        let started = Date.now
        var pictures: [Data] = []
        var seen = ""
        if wholeNotebook {
            let (pages, skipped) = await notebookPictures()
            pictures = pages.map(\.jpeg)
            seen = "The pictures are every page of the notebook with something on it, in order, each named in its grey strip"
                + (skipped > 0 ? "; \(skipped) later pages were left out" : "") + ". The last picture is the part of the page on screen now."
        }
        if let shot = await picture() {
            pictures.append(shot.jpeg)
            if seen.isEmpty { seen = "The picture is the part of the page on screen now." }
        }
        TutorLog.write("Thinking harder, with \(pictures.count) picture\(pictures.count == 1 ? "" : "s"), about: \(TutorLog.quote(question, limit: 200))")
        do {
            let (text, model) = switch TutorSettings.thinker {
            case .chatGPT:
                try await DeepThinker.answerWithChatGPT(question: question, context: context, pictures: pictures, seen: seen)
            case .gemini:
                try await DeepThinker(apiKey: TutorKey.read() ?? "").answer(question: question, context: context, pictures: pictures, seen: seen)
            case .chatModel:
                try await DeepThinker.answerWithChatModel(question: question, context: context, pictures: pictures, seen: seen)
            }
            TutorLog.write("\(model) answered in \(Int(Date.now.timeIntervalSince(started))) s, \(text.count) characters; it goes \(onPage ? "on the page" : "in the panel").")
            let gist = String(text.prefix(1_200))
            if onPage, let written = await writeOnPage(text) {
                return .object(["delivered": .string("Written on the page, \(written). Don't write or show it again; say in a sentence or two what it found."),
                                "answer_start": .string(gist)])
            }
            append(Self.delimited(text), by: .shown)
            return .object(["delivered": .string(onPage ? "It couldn't go on the page, so it is in the panel; say so." : "Shown in the panel. Don't show it again; say in a sentence or two what it found."),
                            "answer_start": .string(gist)])
        } catch {
            TutorLog.write("Thinking harder failed after \(Int(Date.now.timeIntervalSince(started))) s: \(error.localizedDescription)")
            return .object(["error": .string("The thinking model couldn't answer: \(error.localizedDescription). Answer as well as you can yourself, and say so.")])
        }
    }

    /// Writes a long answer on the page showing, below the latest writing, about as wide as the page shows; nil with no page.
    private func writeOnPage(_ text: String) async -> String? {
        if frame == nil { await sendPicture(force: true) }
        guard let frame else { return nil }
        let placed = await placeText(text, math: false, place: "below", at: nil, width: 900, size: nil, frame: frame)
        layer.add(placed.shape, on: frame.pageID)
        append("(\(Tool.write.spoken))", by: .note)
        return placed.landed
    }

    // MARK: Lean

    /// Starts the Lean service as a session starts, so it is ready by the time a check is needed. It returns at once.
    private func warmLean() {
        // Only OpenAI's voice holds turns for steering, and the classifier is for steering. It runs before the client exists.
        if TutorSettings.liveProvider == .openAI, LeanSettings.isConfigured, let key = AIKeys.read(.openAI) {
            Task {
                let started = Date.now
                await TurnClassifier(key: key).warm()
                TutorLog.write("Turn classifier warmed in \(String(format: "%.2f", Date.now.timeIntervalSince(started))) s.")
            }
        }
        guard let lean = LeanSettings.client() else { return }
        Task {
            do {
                let status = try await lean.status(start: true)
                TutorLog.write("Lean is \(status.state.rawValue)\(status.detail.map { ": \($0)" } ?? "").")
            } catch {
                TutorLog.write("Couldn't reach Lean: \(error.localizedDescription)")
            }
        }
    }

    /// Runs maxima_evaluate with this session's earlier cells. A result goes in the panel as a card and is kept in the
    /// notebook; a cell that fails is dropped, so the notebook only holds what ran.
    private func computeInMaxima(_ code: String, fresh: Bool) async -> JSONValue {
        guard let lean = LeanSettings.client() else {
            return .object(["error": .string("Maxima isn't set up. Say you can't compute it now; don't give a result from memory.")])
        }
        if fresh { maximaCells = [] }
        maximaCount += 1
        let cell = (id: "c\(maximaCount)", code: code)
        let cells = Self.notebook(maximaCells + [cell])
        let started = Date.now
        TutorLog.write("Computing in Maxima: \(TutorLog.quote(code, limit: 200))")
        show(notice: String(localized: "Computing in Maxima"))
        do {
            let result = try await lean.evaluate(cells)
            TutorLog.write("Maxima answered in \(String(format: "%.1f", Date.now.timeIntervalSince(started))) s: \(result.ok ? TutorLog.quote(result.text, limit: 200) : "error in \(result.id): \(result.error ?? "")")")
            guard result.ok, result.id == cell.id else {
                // An earlier cell that fails now, after a change on the server, goes with everything after it.
                maximaCells = Array(cells.prefix { $0.id != result.id && $0.id != cell.id })
                append(String(localized: "Maxima couldn't compute that."), by: .note)
                return .object(["computed": .bool(false), "error": .string(result.error ?? "Maxima stopped without saying why."),
                                "next": .string("Fix the Maxima and call maxima_evaluate again. Don't give a result Maxima didn't give.")])
            }
            if Self.isOnlyText(result) {
                // Strings give nothing back but themselves: the voice was showing formulas, which is show_math's job.
                maximaCells = Array(cells.dropLast())
                TutorLog.write("Maxima only gave back text; the voice is pointed at show_math.")
                return .object(["computed": .bool(false),
                                "error": .string("Maxima only gave back the text it was sent, so nothing was shown."),
                                "next": .string("To show formulas that are known rather than worked out, call show_math with them in LaTeX.")])
            }
            maximaCells = cells
            let shown = MaximaShown(code: code, result: result)
            lines.append(Line(speaker: .shown, text: shown.transcript, time: .now, computed: shown))
            return Self.maximaReply(result, shown: shown)
        } catch LeanError.service(let why, state: nil) {
            // The service refused the code itself, such as a blocked function: the voice can rewrite it.
            TutorLog.write("Maxima refused the code: \(why)")
            maximaCells = Array(cells.dropLast())
            return .object(["computed": .bool(false), "error": .string(why),
                            "next": .string("The server refused that code. Rewrite it without what it refused and call maxima_evaluate again. Don't give a result Maxima didn't give.")])
        } catch {
            TutorLog.write("Maxima failed after \(Int(Date.now.timeIntervalSince(started))) s: \(error.localizedDescription)")
            append(String(localized: "Couldn't compute in Maxima: \(error.localizedDescription)"), by: .note)
            return .object(["error": .string("Maxima couldn't run: \(error.localizedDescription) Say you couldn't compute it; don't give a result from memory.")])
        }
    }

    /// Whether a result is only text Maxima was given: a string, or a list of strings, with no plot.
    nonisolated static func isOnlyText(_ result: MaximaResult) -> Bool {
        guard result.plot == nil else { return false }
        let value = result.text.trimmingCharacters(in: .whitespaces)
        return value.range(of: #"^\[?\s*"(?:[^"\\]|\\.)*"(?:\s*,\s*"(?:[^"\\]|\\.)*")*\s*\]?$"#, options: .regularExpression) != nil
    }

    /// The cells to send: the newest, within the service's limits of 200 cells and 64 KB.
    nonisolated static func notebook(_ cells: [(id: String, code: String)]) -> [(id: String, code: String)] {
        var kept: [(id: String, code: String)] = [], size = 0
        for cell in cells.reversed() {
            size += cell.code.utf8.count
            guard kept.count < 200, size <= 60_000 || kept.isEmpty else { break }
            kept.insert(cell, at: 0)
        }
        return kept
    }

    /// What the voice hears back from a calculation that worked.
    nonisolated static func maximaReply(_ result: MaximaResult, shown: MaximaShown) -> JSONValue {
        var reply: [String: JSONValue] = ["computed": .bool(true), "result": .string(result.text),
                                          "shown": .string("The panel shows the calculation and its result. Say the result in words; don't show it again.")]
        if let latex = result.latex { reply["latex"] = .string(latex) }
        if let output = shown.output { reply["printed"] = .string(output) }
        if result.plot != nil, shown.plot == nil {
            reply["plot"] = .string("This plot can't be shown in the panel. For a plot in the panel use ax_draw2d, such as ax_draw2d(explicit(sin(x), x, -%pi, %pi)); for a graph on the page, use plot_graph.")
        } else if shown.plot != nil {
            reply["plot"] = .string("The plot is in the panel.")
        }
        if let plotError = result.plotError { reply["plot_error"] = .string(plotError) }
        return .object(reply)
    }

    /// Runs lean_check. A clean result goes in the panel with the claim and the code; anything else gets a note, so the
    /// panel never shows a check that didn't pass.
    private func checkInLean(_ code: String, claim: String) async -> JSONValue {
        guard let lean = LeanSettings.client() else {
            return .object(["error": .string("Lean isn't set up. Say you couldn't check it.")])
        }
        let started = Date.now
        TutorLog.write("Checking in Lean: \(TutorLog.quote(claim.isEmpty ? code : claim, limit: 200))")
        show(notice: String(localized: "Checking in Lean"))
        do {
            let check = try await lean.check(code)
            let suggestions = check.isClean ? [] : await lean.suggestions(for: check, limit: 6)
            TutorLog.write("Lean answered in \(Int(Date.now.timeIntervalSince(started))) s: \(check.isClean ? "checked" : check.ok ? "open goals" : "errors"), \(check.messages.count) messages.")
            if check.isClean {
                let shown = code.contains("$") ? "" : "\n\n" + code
                append(String(localized: "Checked in Lean: \(claim.isEmpty ? String(localized: "the code below") : claim)") + shown, by: .shown)
            } else {
                append(String(localized: "Lean didn't confirm \(claim.isEmpty ? String(localized: "it") : claim)."), by: .note)
            }
            return Self.leanReply(check, suggestions: suggestions)
        } catch {
            TutorLog.write("Lean failed after \(Int(Date.now.timeIntervalSince(started))) s: \(error.localizedDescription)")
            append(String(localized: "Couldn't check in Lean: \(error.localizedDescription)"), by: .note)
            return .object(["error": .string("Lean couldn't run the check: \(error.localizedDescription) Say you couldn't check it; don't claim a result.")])
        }
    }

    /// Hands a proof to the prover, which checks every step in Lean and shows its progress in the panel. A proof that
    /// checked goes in the panel, step by step, with the Lean statement it proves; one that didn't gets a note saying
    /// which step failed, and nothing else.
    private func proveInLean(_ claim: String, approach: String, context: String) async -> JSONValue {
        guard let lean = LeanSettings.client(), let key = AIKeys.read(.openAI) else {
            return .object(["error": .string("Lean or the OpenAI key isn't set up. Say you can't prove it in Lean now.")])
        }
        if prover != nil {
            return .object(["error": .string(proverAsks == nil
                ? "The prover is already working on a proof, and the panel shows its progress. Wait for it; you'll be told when it finishes."
                : "The prover is waiting for the user's answer to: \(proverAsks ?? ""). Ask them, then call answer_prover.")])
        }
        TutorLog.write("Proving in Lean with \(LeanProver.model): \(TutorLog.quote(claim, limit: 200)), by \(TutorLog.quote(approach, limit: 120))")
        let prover = LeanProver(lean: lean, key: key) { [weak self] step in await self?.showProverProgress(step) }
        self.prover = prover
        proverClaim = claim
        proverStarted = .now
        proverLine = nil
        showProverProgress(.note(String(localized: "Handing the proof to the prover")))
        return await proverOutcome { try await prover.start(claim: claim, approach: approach, context: context) }
    }

    private func answerProver(_ answer: String) async -> JSONValue {
        guard let prover else {
            return .object(["error": .string("The prover isn't waiting for an answer. Call prove_in_lean to start a proof.")])
        }
        TutorLog.write("Answering the prover: \(TutorLog.quote(answer, limit: 200))")
        proverAsks = nil
        showProverProgress(.note(String(localized: "Carrying on with your answer")))
        return await proverOutcome { try await prover.answer(answer) }
    }

    /// Runs the prover until it finishes or asks something, and tells the live model what happened.
    private func proverOutcome(_ work: () async throws -> LeanProver.Outcome) async -> JSONValue {
        let claim = proverClaim
        let seconds = { Int(Date.now.timeIntervalSince(self.proverStarted)) }
        do {
            switch try await work() {
            case .question(let question):
                proverAsks = question
                TutorLog.write("The prover asks: \(TutorLog.quote(question, limit: 300))")
                showProverProgress(.note(String(localized: "The prover asks: \(question)")))
                return .object(["question": .string(question),
                                "delivered": .string("The prover is waiting. Ask the user this in your own words, then call answer_prover with their answer.")])
            case .finished(let proof):
                prover = nil
                proverAsks = nil
                TutorLog.write("The prover finished in \(seconds()) s after \(proof.checks) checks: \(proof.proved ? "proved" : "not proved"). Lean:\n\(proof.lean)")
                if proof.proved {
                    lastProof = proof
                    showProverProgress(.note(String(localized: "Proved in \(seconds()) s, with \(proof.checks) Lean checks")))
                    // An outline that unfolds step by step, down to the Lean behind each step.
                    lines.append(Line(speaker: .shown, text: Self.provenText(claim: claim, proof: proof), time: .now, proof: proof, claim: claim))
                    return .object(["proved": .bool(true), "idea": .string(proof.idea), "steps": Self.stepsForVoice(proof),
                                    "delivered": .string("The proof is in the panel as an outline the user can open step by step, and Lean checked every step. Don't read the proof aloud. Say only the idea, in one sentence, then offer to go through it with them. When you do, use these steps only, in this order, one at a time, each with show_proof_step.")])
                }
                showProverProgress(.note(String(localized: "Lean couldn't confirm a proof: \(proof.failedStep ?? String(localized: "the prover ran out of time"))")))
                return .object(["proved": .bool(false), "failed_step": .string(proof.failedStep ?? ""), "summary": .string(proof.summary),
                                "delivered": .string("Nothing was shown as proved. Say which step Lean couldn't confirm and offer another approach; don't present a proof yourself.")])
            }
        } catch {
            prover = nil
            proverAsks = nil
            TutorLog.write("The prover failed after \(seconds()) s: \(error.localizedDescription)")
            showProverProgress(.note(String(localized: "The prover stopped: \(error.localizedDescription)")))
            return .object(["error": .string("The prover failed: \(error.localizedDescription) Say so; don't present a proof yourself.")])
        }
    }

    // MARK: Steering each turn

    /// Reads what the user just said before the live model answers. A request for a proof goes to the prover straight
    /// away, started by the app rather than left to the model, and the model is told for this turn to give only the idea;
    /// an answer to the prover's question is pointed out to it. Anything else is answered as usual.
    private func steerTurn(after said: String) {
        guard let client else { return }
        let turn = client.heldTurn
        if provesInLean, let question = proverAsks {
            client.replyToTurn(steering: "The prover asked the user: \(question) If what they just said answers it, call answer_prover with their answer now.", turn: turn)
            return
        }
        guard checksInLean || provesInLean else {
            client.replyToTurn(steering: nil, turn: turn)
            return
        }
        // Words that already say proof or calculation are enough: the reply goes at once. Only the rest wait for the model.
        let byWords = Self.keywordKind(said)
        guard byWords == .other, let key = AIKeys.read(.openAI) else {
            TutorLog.write("Turn \(turn): \(byWords.rawValue), by keywords.")
            steer(said, as: byWords, turn: turn)
            return
        }
        let recent = lines.dropLast().suffix(6).filter { $0.speaker == .student || $0.speaker == .tutor }
            .map { "\($0.speaker == .student ? "User" : "Assistant"): \(String($0.text.prefix(300)))" }
        let classifier = TurnClassifier(key: key)
        Task { [weak self] in
            let started = Date.now
            let classified = await classifier.classify(said, recent: recent)
            let kind = classified ?? .other
            TutorLog.write("Turn \(turn): \(kind.rawValue), \(classified == nil ? "the classifier gave no answer" : "by \(TurnClassifier.model)") in \(String(format: "%.2f", Date.now.timeIntervalSince(started))) s.")
            self?.steer(said, as: kind, turn: turn)
        }
    }

    /// The kind of a turn by its words alone, for when the classifier can't answer.
    nonisolated static func keywordKind(_ said: String) -> TurnClassifier.Kind {
        asksForProof(said) ? .proof : asksForCalculation(said) ? .calculation : .other
    }

    /// Lets the held reply go, with a note for a proof or a calculation.
    private func steer(_ said: String, as kind: TurnClassifier.Kind, turn: Int) {
        var steering: String?
        switch kind {
        case .proof where provesInLean && prover == nil:
            TutorLog.write("A request for a proof: the app hands it to the prover.")
            steering = Self.proofSteering
            startProver(for: said)
        case .calculation where checksInLean:
            TutorLog.write("A request for a calculation: the voice is told to compute it in Maxima.")
            steering = Self.calculationSteering
        default:
            break
        }
        client?.replyToTurn(steering: steering, turn: turn)
    }

    static let proofSteering = """
    The user wants a proof, or to understand one. The app has already handed it to the prover, which checks every step in \
    Lean and shows its progress in the panel. In this reply say, in one or two sentences, the key idea or strategy, and \
    that the checked proof is on its way. Don't state or explain the proof's steps, don't call prove_in_lean, and don't \
    show it with show_math. You'll be told when the prover finishes or asks something.
    """

    #if DEBUG
    /// Results as the service gave them, for the demo panel.
    static let demoMaxima: [(String, String)] = [
        ("expand((x + y)^10);", #"{"id":"c0","ok":true,"text":"y^10+10*x*y^9+...","latex":"y^{10}+10\\,x\\,y^9+45\\,x^2\\,y^8+120\\,x^3\\,y^7+210\\,x^4\\,y^6+252\\,x^5\\,y^5+210\\,x^6\\,y^4+120\\,x^7\\,y^3+45\\,x^8\\,y^2+10\\,x^9\\,y+x^{10}"}"#),
        ("integrate(exp(-x^2), x);", #"{"id":"c1","ok":true,"text":"(sqrt(%pi)*erf(x))/2","latex":"{{\\sqrt{\\pi}\\,\\mathrm{erf}\\left(x\\right)}\\over{2}}"}"#),
        ("matrix([1,2],[3,4]);", #"{"id":"c2","ok":true,"text":"matrix([1,2],[3,4])","latex":"\\ifx\\endpmatrix\\undefined\\pmatrix{\\else\\begin{pmatrix}\\fi 1&2\\cr 3&4\\cr \\ifx\\endpmatrix\\undefined}\\else\\end{pmatrix}\\fi "}"#),
        ("ax_draw2d(explicit(sin(x), x, -%pi, %pi), explicit(cos(x), x, -%pi, %pi));",
         #"{"id":"c3","ok":true,"text":"","plot":{"plotly":{"data":[{"mode":"lines","name":"sin(x)","x":[\#((0...40).map { String(-Double.pi + Double($0) * Double.pi / 20) }.joined(separator: ","))],"y":[\#((0...40).map { String(sin(-Double.pi + Double($0) * Double.pi / 20)) }.joined(separator: ","))]},{"mode":"lines","name":"cos(x)","x":[\#((0...40).map { String(-Double.pi + Double($0) * Double.pi / 20) }.joined(separator: ","))],"y":[\#((0...40).map { String(cos(-Double.pi + Double($0) * Double.pi / 20)) }.joined(separator: ","))]}],"layout":{"xaxis":{"title":{"text":"x"}}}}}}"#),
    ]
    #endif

    static let calculationSteering = """
    The user wants something worked out. Compute it with maxima_evaluate in this reply, before giving any answer, and give \
    the result Maxima returns: the panel shows it. Don't work it out yourself or from memory, even if it looks easy. Say \
    a few words first, like "let me work that out". If Maxima can't do it, say so.
    """

    /// Whether the user is asking for something to be worked out: an integral, a derivative, a solution, a value.
    nonisolated static func asksForCalculation(_ said: String) -> Bool {
        let patterns = [
            #"\bintegra(l|ls|te|tes|ted|ting|tion)\b"#, #"\bantiderivative\b"#, #"\bderivatives?\b"#, #"\bdifferentiat(e|es|ed|ing)\b"#,
            #"\bsolv(e|es|ed|ing)\b"#, #"\broots? of\b"#, #"\bfactori[sz](e|es|ed|ing)\b"#, #"\bfactor (this|that|it|the)\b"#,
            #"\bsimplif(y|ies|ied|ying)\b"#, #"\bexpan(d|ds|ded|ding|sion)\b"#, #"\blimits? of\b"#, #"\bsum of\b"#, #"\bseries\b"#,
            #"\b(taylor|maclaurin)\b"#, #"\beigen(value|vector)s?\b"#, #"\bdeterminant\b"#, #"\binverse of\b"#,
            #"\b(calculate|compute|evaluate|work out)\b"#, #"\bwhat('s| is) [-\d(√]"#, #"\bhow much is\b"#,
        ]
        let lower = said.lowercased()
        return patterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    /// Whether the user is asking for a proof, or to understand or see why something holds.
    nonisolated static func asksForProof(_ said: String) -> Bool {
        let patterns = [
            #"\bprov(e|es|ed|ing|en)\b"#, #"\bproofs?\b"#,
            #"\bshow (me )?(that|why)\b"#, #"\bdemonstrate (that|why)\b"#, #"\bexplain why\b"#,
            #"\bwhy (is|does|do|are|must|can't|cannot|isn't|doesn't)\b"#,
            #"\bunderstand (the|this|that|why|how)\b.*\b(proof|argument|theorem|result|lemma|holds|works|true)\b"#,
            #"\bunderstand why\b"#,
        ]
        let lower = said.lowercased()
        return patterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    /// Starts the prover on what the user asked, with the conversation so far, and tells the live model when it comes back.
    private func startProver(for said: String) {
        let recent = lines.suffix(8).filter { $0.speaker == .student || $0.speaker == .tutor }
            .map { "\($0.speaker == .student ? "User" : "Assistant"): \($0.text)" }.joined(separator: "\n")
        let context = "The user asked aloud, so the words may be rough: \(said)\n\nThe conversation so far:\n\(recent)\n\nWork out exactly what to prove from this. If more than one approach would suit and the user hasn't chosen, ask them with ask_user first."
        Task {
            let result = await proveInLean(said, approach: "", context: context)
            guard isActive else { return }
            client?.notify(Self.proverNews(result))
        }
    }

    /// What the live model is told when a proof the app started comes back, in plain words, with what to do now.
    nonisolated static func proverNews(_ result: JSONValue) -> String {
        let details = (try? result.serialized(pretty: false)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let now: String
        if let question = result["question"]?.stringValue {
            now = "The prover needs the user to decide something. Ask them now, in your own words: \(question) Then call answer_prover with their answer."
        } else if result["proved"]?.boolValue == true {
            now = "The prover has finished and Lean checked the proof; it is in the panel. Tell the user now: say its idea in one sentence and offer to go through it."
        } else if result["proved"]?.boolValue == false {
            now = "The prover has finished but Lean couldn't confirm the proof. Tell the user now which step failed, and offer another approach."
        } else {
            now = "The prover stopped with an error. Tell the user now, in a sentence, that it couldn't be checked."
        }
        return "\(now) Details: \(details)"
    }

    /// Keeps one panel line up to date with what the prover is doing, as a coding agent's status line does.
    private func showProverProgress(_ step: LeanProver.Progress) {
        let text: String
        switch step {
        case .checking(let count): text = String(localized: "Prover: checking in Lean (\(count))")
        case .searching(let words): text = String(localized: "Prover: searching Mathlib for \(words)")
        case .note(let said): text = String(localized: "Prover: \(said)")
        }
        if case .note = step { TutorLog.write(text) }
        show(notice: text)
        if let id = proverLine, let index = lines.firstIndex(where: { $0.id == id }) {
            // A note from the prover stays; checks and searches only update the line beneath it.
            if case .note = step {
                proverLine = nil
            } else {
                lines[index].text = text
                return
            }
        }
        append(text, by: .note)
        if case .note = step { return }
        proverLine = lines.last?.id
    }

    /// Whether maths the live model wants to show reads as a proof: several steps, with the words proofs are made of.
    /// A derivation or a calculation passes; "Assume …, hence …, a contradiction" doesn't.
    nonisolated static func looksLikeProof(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = ["assume", "suppose", "contradiction", "therefore", "hence", "thus", "it follows", "∎", "q.e.d", "qed",
                       "lowest terms", "by induction", "inductive step", "base case", "without loss of generality", "proof"]
        let found = markers.filter { lower.contains($0) }.count
        let steps = lower.components(separatedBy: "\\\\").count + lower.components(separatedBy: "\n").count - 2
        return (found >= 2 && steps >= 2) || found >= 3
    }

    /// Puts one step of the last checked proof in the panel, typeset, taken from the proof itself rather than retyped.
    private func showProofStep(_ number: Int) -> JSONValue {
        guard let proof = lastProof else {
            return .object(["error": .string("There's no checked proof yet. Call prove_in_lean first.")])
        }
        guard proof.steps.indices.contains(number - 1) else {
            return .object(["error": .string("The proof has steps 1 to \(proof.steps.count).")])
        }
        append(Self.stepText(proof, number), by: .shown)
        return .object(["shown": .bool(true), "step": .number(Double(number)), "of": .number(Double(proof.steps.count)),
                        "delivered": .string("Step \(number) of \(proof.steps.count) is in the panel, typeset. Say in one short sentence what it does, in words, without reading its maths aloud; then wait for the user.")])
    }

    /// One step as the panel shows it: its title, its explanation and its formal statement.
    nonisolated static func stepText(_ proof: LeanProof, _ number: Int) -> String {
        let step = proof.steps[number - 1]
        var lines = [String(localized: "Step \(number) of \(proof.steps.count): \(step.title)"), step.tex]
        if !step.formal.isEmpty { lines.append(String(localized: "Formally: \(step.formal)")) }
        return lines.joined(separator: "\n\n")
    }

    /// The checked steps, for the live model to walk through and to show on request, so it never makes up its own.
    nonisolated static func stepsForVoice(_ proof: LeanProof) -> JSONValue {
        .array(proof.steps.enumerated().map { index, step in
            var entry: [String: JSONValue] = ["step": .number(Double(index + 1)), "title": .string(step.title),
                                              "explanation": .string(step.tex)]
            if !step.formal.isEmpty { entry["formal"] = .string(step.formal) }
            return .object(entry)
        })
    }

    /// A checked proof as the panel shows it: the claim, the numbered steps, and the Lean statement they prove.
    nonisolated static func provenText(claim: String, proof: LeanProof) -> String {
        var lines = [String(localized: "Proof of \(claim), checked in Lean")]
        if !proof.idea.isEmpty { lines.append(proof.idea) }
        lines += proof.steps.enumerated().map { "\($0.offset + 1). \($0.element.tex)" }
        if !proof.statement.isEmpty, !proof.statement.contains("$") {
            lines.append(String(localized: "Lean checked: \(proof.statement)"))
        }
        return lines.joined(separator: "\n\n")
    }

    /// What the live model hears of a check: whether it passed, and enough of Lean's errors and open goals to fix the code.
    static func leanReply(_ check: LeanCheck, suggestions: [String] = []) -> JSONValue {
        func located(_ line: Int?, _ text: String) -> JSONValue {
            .string((line.map { "line \($0): " } ?? "") + String(text.prefix(600)))
        }
        var reply: [String: JSONValue] = ["checked": .bool(check.isClean)]
        let errors = check.messages.filter(\.isError).prefix(5).map { located($0.line, $0.text) }
        if !errors.isEmpty { reply["errors"] = .array(Array(errors)) }
        let goals = check.sorries.prefix(5).map { located($0.line, $0.goal) }
        if !goals.isEmpty { reply["open_goals"] = .array(Array(goals)) }
        if !suggestions.isEmpty {
            reply["did_you_mean"] = .array(suggestions.map { .string($0) })
        }
        reply["meaning"] = .string(
            check.isClean ? "Lean accepted every step, with no errors and no sorry. The Lean is in the panel. Now show the proof with show_math, step by step, say Lean checked it, and if the Lean statement differs from what the user said, say how."
            : check.timedOut ? "Lean ran out of time. It isn't checked: say so."
            : check.ok ? "The code compiles but leaves goals open (sorry), so it isn't checked: say so."
            : suggestions.isEmpty
            ? "Lean found errors, so it isn't checked. Fix the Lean and call lean_check again, or say Lean didn't confirm it."
            : "Lean didn't know a name you used. did_you_mean lists Mathlib's names that match, with their statements: call lean_check again now using the right one, before you say anything about the result.")
        return .object(reply)
    }

    private func run(_ call: GeminiLiveClient.Call) async -> JSONValue {
        guard let tool = Tool(rawValue: call.name) else { return .object(["error": .string("Unknown tool \(call.name)")]) }
        let args = call.args
        if tool == .look {
            await sendPicture(force: true)
            return .string("A new picture of the page was just sent.")
        }
        if tool == .thinkHard {
            guard let question = args["question"]?.stringValue, !question.isEmpty else { return Self.badArguments }
            return await thinkHard(question, context: args["context"]?.stringValue ?? "", wholeNotebook: args["pages"]?.stringValue == "notebook",
                                   onPage: args["deliver"]?.stringValue == "page")
        }
        if tool == .proveInLean {
            guard let claim = args["claim"]?.stringValue, !claim.isEmpty else { return Self.badArguments }
            return await proveInLean(claim, approach: args["approach"]?.stringValue ?? "", context: args["context"]?.stringValue ?? "")
        }
        if tool == .showProofStep {
            guard let number = args["step"]?.intValue else { return Self.badArguments }
            return showProofStep(number)
        }
        if tool == .answerProver {
            guard let answer = args["answer"]?.stringValue, !answer.isEmpty else { return Self.badArguments }
            return await answerProver(answer)
        }
        if tool == .maxima {
            guard let code = args["code"]?.stringValue, !code.isEmpty else { return Self.badArguments }
            return await computeInMaxima(code, fresh: args["fresh"]?.boolValue ?? false)
        }
        if tool == .leanCheck {
            guard let code = args["code"]?.stringValue, !code.isEmpty else { return Self.badArguments }
            return await checkInLean(code, claim: args["claim"]?.stringValue ?? "")
        }
        if tool == .plot {
            let functions = args["functions"]?.arrayValue?.compactMap(\.stringValue).filter { (try? MathExpression($0)) != nil } ?? []
            guard !functions.isEmpty else {
                return .object(["error": .string("None of the functions could be read. Write each as a function of x, like x^2 - 4, 2sin(3x) or e^(-x).")])
            }
            guard !document.isReadOnly else { return .object(["error": .string("This notebook can't be changed.")]) }
            var graph = FunctionGraph(expressions: functions, xMin: args["x_min"]?.doubleValue ?? -5, xMax: args["x_max"]?.doubleValue ?? 5)
            graph.yMin = args["y_min"]?.doubleValue
            graph.yMax = args["y_max"]?.doubleValue
            editor.addGraph(graph)
            append("(\(tool.spoken))", by: .note)
            return .string("The graph of \(functions.joined(separator: ", ")) is on the page, in the middle of what the user sees. It is theirs to move, resize or edit; don't draw it again.")
        }
        if provesInLean, [.show, .write, .writeMath].contains(tool),
           Self.looksLikeProof((Self.sentTeX(args["latex"]) + [args["text"]?.stringValue].compactMap { $0 }).joined(separator: "\n")) {
            TutorLog.write("Refused \(tool.rawValue): it looks like a proof Lean hasn't checked.")
            return .object(["error": .string("That looks like a proof, and the user must only see proofs Lean has checked. Nothing was shown. Agree the approach with the user if there's a choice, then call prove_in_lean; it shows the checked proof itself.")])
        }
        if tool == .show {
            let sent = Self.sentTeX(args["latex"]), text = args["text"]?.stringValue ?? ""
            guard let shown = Self.panelTeX(formulas: Self.formulas(from: args["latex"]), text: text) else { return Self.badArguments }
            if let refusal = checkTeX(shown.text, tool: tool) { return refusal }
            if sent.contains(where: Self.hasDelimiters) || shown.repaired {
                TutorLog.write("show_math TeX needed repair: \(sent.contains(where: Self.hasDelimiters) ? "delimiters in latex" : "delimiters in text").")
            }
            if args["latex"]?.arrayValue == nil, !sent.isEmpty { TutorLog.write("show_math latex came as one string, not a list.") }
            if sent.contains(where: { Self.unescapedNewlines($0) != $0 }) {
                TutorLog.write("show_math TeX needed repair: \\n typed for line breaks.")
            }
            append(shown.text, by: .shown)
            return .string("Shown in the panel.")
        }
        if frame == nil { await sendPicture(force: true) }
        guard let frame else { return .object(["error": .string("No picture of the page yet.")]) }
        let page = frame.pageID
        func point(_ x: String, _ y: String) -> CGPoint? {
            guard let px = args[x]?.doubleValue, let py = args[y]?.doubleValue else { return nil }
            return frame.point(px, py)
        }
        func box() -> CGRect? {
            guard let origin = point("x", "y"), let w = args["width"]?.doubleValue, let h = args["height"]?.doubleValue else { return nil }
            return CGRect(origin: origin, size: frame.size(w, h))
        }
        let shape: AgentMark.Shape?
        switch tool {
        case .look, .thinkHard, .plot, .leanCheck, .proveInLean, .answerProver, .showProofStep, .maxima:
            shape = nil
        case .show:
            shape = nil
        case .write, .writeMath:
            let raw = tool == .write ? args["text"]?.stringValue ?? "" : Self.formulas(from: args["latex"]).joined(separator: "\n")
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return Self.badArguments }
            if let refusal = checkTeX(tool == .write ? Self.delimited(raw) : Self.displayed(raw), tool: tool) { return refusal }
            let placed = await placeText(raw, math: tool == .writeMath, place: args["place"]?.stringValue, at: point("x", "y"),
                                         width: args["width"]?.doubleValue, size: args["size"]?.stringValue, frame: frame)
            let id = layer.add(placed.shape, on: page)
            append("(\(tool.spoken))", by: .note)
            return .object(["id": .string(id), "placed": .string(placed.landed)])
        case .arrow, .line:
            guard let from = point("x1", "y1"), let to = point("x2", "y2") else { return Self.badArguments }
            shape = .line(from: from, to: to, arrow: tool == .arrow)
        case .ellipse:
            guard let rect = box() else { return Self.badArguments }
            shape = .ellipse(rect)
        case .rectangle:
            guard let rect = box() else { return Self.badArguments }
            shape = .rectangle(rect)
        case .highlight:
            guard let rect = box() else { return Self.badArguments }
            shape = .highlight(rect)
        case .path:
            let numbers = args["points"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            let points = stride(from: 0, to: numbers.count - 1, by: 2).map {
                frame.point(numbers[$0], numbers[$0 + 1])
            }
            guard points.count > 1 else { return Self.badArguments }
            shape = .path(points)
        case .figure:
            guard let placed = await placeFigure(args, frame: frame) else { return Self.badArguments }
            let id = layer.add(placed.shape, on: page)
            append("(\(tool.spoken))", by: .note)
            return .object(["id": .string(id), "placed": .string(placed.landed)])
        case .pointAt:
            guard let at = point("x", "y") else { return Self.badArguments }
            layer.point(at: at, on: page)
            return .string("Pointing.")
        case .erase:
            guard let id = args["id"]?.stringValue else { return Self.badArguments }
            return .string(layer.remove(id) ? "Erased \(id)." : "No mark \(id).")
        case .clear:
            layer.clear(undoName: String(localized: "Clear Tutor's Marks"))
            return .string("Cleared all your marks.")
        }
        guard let shape else { return Self.badArguments }
        let id = layer.add(shape, on: page)
        append("(\(tool.spoken))", by: .note)
        return .object(["id": .string(id)])
    }

    #if DEBUG
    /// Runs the audio as a session would, without Gemini: a tone in tutor-sized pieces, and the microphone counted.
    func audioSelfTest() async {
        TutorLog.write("Audio self-test starting.")
        guard (try? await AudioSessionOwner.shared.claimConversation(for: self)) == true else {
            return TutorLog.write("Audio self-test: couldn't claim the audio session.")
        }
        let audio = TutorAudio()
        var drained = 0
        audio.onDrained = { drained += 1 }
        audio.onLog = { TutorLog.write($0) }
        do { try audio.start() } catch { return TutorLog.write("Audio self-test: start failed, \(error.localizedDescription)") }
        for piece in 0..<15 {
            var pcm = Data()
            for index in 0..<2_400 {
                let t = Double(piece * 2_400 + index) / 24_000
                var sample = Int16(sin(2 * .pi * 440 * t) * 8_000).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            }
            audio.play(pcm)
            try? await Task.sleep(for: .milliseconds(40))
        }
        try? await Task.sleep(for: .seconds(3))
        let stats = audio.currentStats
        TutorLog.write("Audio self-test: queued \(stats.buffersQueued), played \(stats.buffersPlayed), drained \(drained) time(s), mic chunks \(stats.chunksSent), seconds left \(audio.secondsLeft), rebuilds \(stats.rebuilds), input \(stats.inputFormat), echo cancellation \(stats.voiceProcessing).")
        audio.stop()
        AudioSessionOwner.shared.releaseConversation(by: self)
    }

    /// Saves the picture the tutor would get now, as TutorPicture.jpg beside the log, and checks that a point read off the
    /// picture maps back to the same point on the page.
    func demoPicture() async {
        guard let shot = await picture(), let folder = TutorLog.url?.deletingLastPathComponent() else { return }
        try? shot.jpeg.write(to: folder.appendingPathComponent("TutorPicture.jpg"))
        let frame = shot.frame, page = CGPoint(x: frame.rect.midX, y: frame.rect.minY + frame.rect.height * 0.25)
        let size = UIImage(data: shot.jpeg)?.size ?? .zero
        let fit = size.width / frame.rect.width, band = frame.strip * size.height
        let x = Double((page.x - frame.rect.minX) * fit / size.width * 1000)
        let y = Double((band + (page.y - frame.rect.minY) * fit) / size.height * 1000)
        let back = frame.point(x, y)
        TutorLog.write("Picture \(Int(size.width))×\(Int(size.height)), strip \(String(format: "%.3f", frame.strip)); page point \(page) → picture (\(Int(x)), \(Int(y))) → page \(back).")
    }

    /// Puts one of each kind of mark on the page showing, to look at the layer without a connection.
    func showDemoMarks() {
        isPanelOpen = true
        guard let (page, rect) = visible() else { return }
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        layer.add(.text("Area: $A = \\pi r^2$, so $A \\approx 12.6$", origin: at(0.1, 0.1), width: rect.width * 0.5, size: 18), on: page.id)
        layer.add(.line(from: at(0.15, 0.3), to: at(0.4, 0.22), arrow: true), on: page.id)
        layer.add(.ellipse(CGRect(origin: at(0.5, 0.3), size: CGSize(width: rect.width * 0.25, height: rect.height * 0.06))), on: page.id)
        layer.add(.highlight(CGRect(origin: at(0.1, 0.45), size: CGSize(width: rect.width * 0.4, height: 22))), on: page.id)
        layer.add(.path((0...40).map { at(0.1 + CGFloat($0) * 0.01, 0.65 - 0.1 * sin(CGFloat($0) / 6)) }), on: page.id)
        layer.point(at: at(0.7, 0.6), on: page.id)
        if LaunchOptions.arguments.contains("-tutorDemoChat") {
            append("Can you just give me the integral of x cos x from 0 to 1?", by: .student)
            // In pieces, as the transcript arrives: missing spaces between whole words go in; a word split in two stays one.
            for piece in ["Integrating by parts, it", "evaluates", "to sine of one plus cos", "ine of one minus one.", "Here is the step", "by step working."] {
                append(piece, by: .tutor)
            }
            append("$$\\int_0^1 x\\cos x\\,dx = \\big[x\\sin x\\big]_0^1 - \\int_0^1 \\sin x\\,dx$$\n$$= \\sin 1 + \\cos 1 - 1 \\approx 0.3818$$", by: .shown)
            append("Want it written under your line?", by: .tutor)
            // As sent in a real session: an aligned block between single dollar signs, over several lines.
            append(Self.delimited("$\\begin{aligned}\nx + y &= 10 \\\\\n5x - 3y &= 5 \\\\\n8x &= 35 \\\\\nx &= \\frac{35}{8} \\\\\ny &= \\frac{45}{8}\n\\end{aligned}$"), by: .shown)
            append("What's the integral of e to the minus x squared?", by: .student)
            for (code, json) in Self.demoMaxima {
                if let result = (try? JSONValue.parse(Data(json.utf8))).flatMap(MaximaResult.init) {
                    let shown = MaximaShown(code: code, result: result)
                    lines.append(Line(speaker: .shown, text: shown.transcript, time: .now, computed: shown))
                }
            }
            append("Prove that the square root of 2 is irrational.", by: .student)
            lines.append(Line(speaker: .shown, text: Self.provenText(claim: "$\\sqrt 2$ is irrational", proof: Self.demoProof), time: .now,
                              proof: Self.demoProof, claim: "$\\sqrt 2$ is irrational"))
            append("Walk me through it.", by: .student)
            append(Self.stepText(Self.demoProof, 2), by: .shown)
            append("Since p squared is twice a square, it's even, and that forces p to be even.", by: .tutor)
        }
    }

    /// The proof the prover found for the square root of 2, as Lean checked it, for looking at the proof card.
    static let demoProof: LeanProof = {
        var proof = LeanProof(
            proved: true, statement: "(p q : ℤ) (hq : q ≠ 0) (hcop : p.gcd q = 1) : Real.sqrt 2 ≠ (p : ℝ) / (q : ℝ)",
            steps: [
                .init(title: "$p^2 = 2q^2$", tex: "Suppose $\\sqrt 2 = p/q$ with $q \\ne 0$. Squaring gives $2 = p^2/q^2$, so $p^2 = 2q^2$.", lemma: "step1"),
                .init(title: "$p$ is even", tex: "$p^2 = 2q^2$ is even, and $2$ is prime, so $2$ divides $p$.",
                      formal: "$\\forall p, q \\in \\mathbb{Z},\\; p^2 = 2q^2 \\implies 2 \\mid p$", lemma: "step2"),
                .init(title: "$q$ is even", tex: "Write $p = 2k$. Then $4k^2 = 2q^2$, so $q^2 = 2k^2$ is even, and as before $2$ divides $q$.", lemma: "step3"),
                .init(title: "A contradiction", tex: "Then $2$ divides both $p$ and $q$, but $p/q$ was in lowest terms: $\\gcd(p, q) = 1$.", lemma: "step4"),
            ],
            lean: """
            lemma step1 (p q : ℤ) (hq : q ≠ 0) (h : Real.sqrt 2 = (p : ℝ) / (q : ℝ)) :
                p ^ 2 = 2 * q ^ 2 := by
              have hqR : (q : ℝ) ≠ 0 := by exact_mod_cast hq
              have hsqr : ((p : ℝ) / (q : ℝ)) ^ 2 = 2 := by
                rw [← h]
                exact Real.sq_sqrt (by norm_num)
              have hsqr' : (p : ℝ) ^ 2 = 2 * (q : ℝ) ^ 2 := by
                field_simp [hqR] at hsqr ⊢
                nlinarith
              exact_mod_cast hsqr'

            lemma step2 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) : (2 : ℤ) ∣ p := by
              have hdvd : (2 : ℤ) ∣ p ^ 2 := by
                rw [h]
                exact dvd_mul_right 2 (q ^ 2)
              exact Prime.dvd_of_dvd_pow Int.prime_two hdvd

            lemma step3 (p q : ℤ) (h : p ^ 2 = 2 * q ^ 2) (hp : (2 : ℤ) ∣ p) : (2 : ℤ) ∣ q := by
              rcases hp with ⟨k, rfl⟩
              have hq2 : q ^ 2 = 2 * k ^ 2 := by
                nlinarith
              have hdvd : (2 : ℤ) ∣ q ^ 2 := by
                rw [hq2]
                exact dvd_mul_right 2 (k ^ 2)
              exact Prime.dvd_of_dvd_pow Int.prime_two hdvd

            lemma step4 (p q : ℤ) (hcop : p.gcd q = 1) (hp : (2 : ℤ) ∣ p) (hq : (2 : ℤ) ∣ q) : False := by
              have h2g : (2 : ℕ) ∣ p.gcd q := Int.dvd_gcd hp hq
              rw [hcop] at h2g
              norm_num at h2g

            theorem main (p q : ℤ) (hq : q ≠ 0) (hcop : p.gcd q = 1) :
                Real.sqrt 2 ≠ (p : ℝ) / (q : ℝ) := by
              intro h
              have hsquare : p ^ 2 = 2 * q ^ 2 := step1 p q hq h
              have hp : (2 : ℤ) ∣ p := step2 p q hsquare
              have hqeven : (2 : ℤ) ∣ q := step3 p q hsquare hp
              exact step4 p q hcop hp hqeven
            """,
            summary: "By contradiction, using parity.", failedStep: nil, checks: 7)
        proof.idea = "If $\\sqrt 2 = p/q$ in lowest terms, parity forces both $p$ and $q$ to be even, so it wasn't in lowest terms."
        return proof
    }()

    /// Writes a line of mock handwriting on the page, then places a formula with no position given (it should go under the
    /// line) and one aimed on top of the handwriting (it should be moved down, clear of it).
    func demoPlacement() async {
        isPanelOpen = true
        guard let (page, rect) = visible() else { return }
        _ = await document.ink(page.id)
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        let base = at(0.15, 0.22), date = Date()
        var strokes: [PKStroke] = []
        for letter in 0..<9 {
            let x0 = base.x + CGFloat(letter) * 20
            let points = (0...12).map { CGPoint(x: x0 + CGFloat($0) * 1.3, y: base.y + sin(CGFloat($0) / 12 * .pi * 2) * 8) }
            strokes.append(AgentMark.stroke(points, ink: PKInk(.pen, color: .black), width: 2, date: date.addingTimeInterval(Double(letter))))
        }
        document.updateInk([page.id: PKDrawing(strokes: strokes)], actionName: "Demo")
        let shown = Frame(pageID: page.id, rect: rect)
        frame = shown
        layer.add(await placeText("x\\sin x - \\int \\sin x\\,dx", math: true, place: nil, at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("\\sin 1 + \\cos 1 - 1", math: true, place: "continue", at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("$a = 3$: add the two lines, then $b = -2$", math: false, place: "right", at: nil, width: nil, size: nil, frame: shown).shape, on: page.id)
        layer.add(await placeText("= 0.3818", math: true, place: "at", at: at(0.2, 0.2), width: nil, size: nil, frame: shown).shape, on: page.id)
        // Every solid as the model would ask for it, small, the cube with three corners labelled.
        func label(_ text: String, _ x: Double, _ y: Double, _ z: Double) -> JSONValue {
            .object(["text": .string(text), "x": .number(x), "y": .number(y), "z": .number(z)])
        }
        for kind in FigureSolid.allCases {
            var args: [String: JSONValue] = ["solid": .object(["kind": .string(kind.rawValue), "width": .number(1), "height": .number(kind == .box ? 0.6 : 1.2), "depth": .number(0.8)]),
                                             "size": .string("small")]
            if kind == .cube {
                args["labels"] = .array([label("$A$", 0, 0, 0), label("$B$", 1, 0, 0), label("$G$", 1, 1, 1)])
            }
            if let placed = await placeFigure(args, frame: shown) {
                layer.add(placed.shape, on: page.id)
                TutorLog.write("Demo \(kind.rawValue): \(placed.landed)")
            }
        }
    }
    #endif

    // MARK: Placing writing

    /// Maths sent as bare TeX, like `\\sin(x)`, is put between dollar signs so it is set as a formula, not shown as typed.
    static func delimited(_ text: String) -> String {
        if text.contains("$") || text.contains("\\(") || text.contains("\\[") { return tidiedTeX(text) }
        if text.contains("\\begin{") { return "$$\(text.replacingOccurrences(of: "\n", with: " "))$$" }
        return text.components(separatedBy: "\n").map(mathRunsDelimited).joined(separator: "\n")
    }

    /// Whether a word carries TeX: a command, or a sub- or superscript.
    nonisolated static func looksLikeTeX(_ word: some StringProtocol) -> Bool {
        word.range(of: #"\\[A-Za-z]+|[_^]\{|[A-Za-z0-9)][_^][A-Za-z0-9({]"#, options: .regularExpression) != nil
    }

    /// Words with TeX in them, and the symbols and operators beside them, between dollar signs; the prose around them
    /// stays words. A word is maths when it carries TeX or has no two letters in a row, such as x, (x, + or 2y; a run of
    /// such words is set as one formula if any of them carries TeX. Punctuation that ends the run stays outside it.
    nonisolated static func mathRunsDelimited(_ line: String) -> String {
        let words = line.split(separator: " ", omittingEmptySubsequences: false)
        func isMaths(_ word: Substring) -> Bool {
            guard !word.isEmpty else { return false }
            return looksLikeTeX(word) || word.range(of: #"[A-Za-z]{2}"#, options: .regularExpression) == nil
        }
        var out: [String] = [], run: [Substring] = []
        func flush() {
            guard !run.isEmpty else { return }
            if run.contains(where: { looksLikeTeX($0) }) {
                var formula = run.joined(separator: " ")
                var tail = ""
                while let last = formula.last, ".,;:".contains(last) { tail = String(last) + tail; formula.removeLast() }
                out.append("$\(formula)$" + tail)
            } else {
                out.append(contentsOf: run.map(String.init))
            }
            run = []
        }
        for word in words {
            if isMaths(word) { run.append(word) } else { flush(); out.append(String(word)) }
        }
        flush()
        return out.joined(separator: " ")
    }

    /// An environment such as `aligned` runs over several lines, but a formula between single dollar signs has to stay on one
    /// line, so one sent as `$\\begin{aligned} … \\end{aligned}$` showed as typed. It is set as a displayed equation instead,
    /// its line breaks made spaces (its rows are split by `\\\\`, not by line breaks).
    static func tidiedTeX(_ text: String) -> String {
        guard text.contains("\\begin{"),
              let pattern = try? NSRegularExpression(pattern: #"(?<![\\$])\$(?!\$)(\s*\\begin\{[^}]+\}[\s\S]*?\\end\{[^}]+\}\s*)\$(?!\$)"#)
        else { return text }
        var result = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let body = result.substring(with: match.range(at: 1)).replacingOccurrences(of: "\n", with: " ")
            result = result.replacingCharacters(in: match.range, with: "$$\(body)$$") as NSString
        }
        return enclosedEnvironments(result as String)
    }

    /// An environment left outside every formula, such as one sent as `\\begin{aligned} … \\end{aligned}$$` with its opening
    /// `$$` missing, showed as typed. It is set as a displayed equation, and a stray `$`, `$$`, `\\[` or `\\]` beside it that
    /// belongs to no formula is taken in.
    static func enclosedEnvironments(_ text: String) -> String {
        guard let pattern = try? NSRegularExpression(pattern: #"\\begin\{([^}]+)\}[\s\S]*?\\end\{\1\}"#) else { return text }
        var result = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let runs = MathRun.find(in: result).filter { !$0.isEscape }
            func covered(_ index: Int) -> Bool { runs.contains { NSLocationInRange(index, $0.range) } }
            guard !covered(match.range.location) else { continue }
            func blank(_ index: Int) -> Bool {
                guard index >= 0, index < result.length, let scalar = Unicode.Scalar(result.character(at: index)) else { return false }
                return CharacterSet.whitespacesAndNewlines.contains(scalar)
            }
            func mark(endingAt end: Int) -> Int {
                for mark in ["$$", "\\[", "$"] {
                    let length = (mark as NSString).length, start = end - length
                    guard start >= 0, result.substring(with: NSRange(location: start, length: length)) == mark,
                          !(start > 0 && result.character(at: start - 1) == 92), !covered(start) else { continue }
                    return length
                }
                return 0
            }
            func mark(startingAt start: Int) -> Int {
                for mark in ["$$", "\\]", "$"] {
                    let length = (mark as NSString).length
                    guard start + length <= result.length, result.substring(with: NSRange(location: start, length: length)) == mark,
                          !covered(start) else { continue }
                    return length
                }
                return 0
            }
            var lower = match.range.location
            while blank(lower - 1) { lower -= 1 }
            let before = mark(endingAt: lower)
            lower = before > 0 ? lower - before : match.range.location
            var upper = NSMaxRange(match.range)
            while blank(upper) { upper += 1 }
            let after = mark(startingAt: upper)
            upper = after > 0 ? upper + after : NSMaxRange(match.range)
            let body = result.substring(with: match.range).replacingOccurrences(of: "\n", with: " ")
            result = result.replacingCharacters(in: NSRange(location: lower, length: upper - lower), with: "$$\(body)$$") as NSString
        }
        return result as String
    }

    /// TeX for formulas of their own, set as displayed equations: each line one equation, an environment such as `aligned`
    /// one equation whole. The model is asked for bare TeX and the app adds every delimiter, because the dollar signs it
    /// sent itself came unpaired often enough to show formulas as typed; any it sends anyway are dropped first.
    static func displayed(_ latex: String) -> String { displayed(formulas(in: latex)) }

    static func displayed(_ formulas: [String]) -> String { formulas.map { "$$\($0)$$" }.joined(separator: "\n") }

    /// The bare formulas in TeX the model sent as one string: one per line, or an environment such as `aligned` whole.
    static func formulas(in latex: String) -> [String] {
        let bare = unescapedNewlines(bareTeX(latex)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bare.isEmpty else { return [] }
        if bare.contains("\\begin{") { return [bare.replacingOccurrences(of: "\n", with: " ")] }
        return bare.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The formulas in a tool's `latex`: one per item of a list, which is what the tools ask for, so no line break has to
    /// survive JSON escaping. A model that sends one string anyway has it split by line.
    static func formulas(from value: JSONValue?) -> [String] {
        if let items = value?.arrayValue { return items.compactMap(\.stringValue).flatMap { formulas(in: $0) } }
        return formulas(in: value?.stringValue ?? "")
    }

    /// The first formula in text for the panel or the page that the app's typesetter can't set, which would show as typed
    /// TeX; nil when it can set them all.
    static func unsettable(in text: String) -> String? {
        guard let font = textFontForCheck else { return nil }
        return MathRun.find(in: text as NSString)
            .first { !$0.isEscape && MathFormula($0.source, size: 18, display: $0.display, textFont: font) == nil }?.source
    }

    /// The font formulas are checked beside. Nil when the math font is missing, since then nothing can be set and no
    /// rewrite would help.
    private static let textFontForCheck: CTFont? = {
        let font = CTFontCreateUIFontForLanguage(.system, 18, nil)
        return font.flatMap { MathFormula("x", size: 18, display: false, textFont: $0) == nil ? nil : $0 }
    }()

    /// The TeX the model sent in `latex`, item by item, for the repair log.
    static func sentTeX(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? value?.stringValue.map { [$0] } ?? []
    }

    /// A refusal when TeX for the panel or the page can't be set, so the model writes it again. It refuses only once in a
    /// row for each tool: if the second try can't be set either, it goes through, shown as typed, rather than looping.
    private func checkTeX(_ text: String, tool: Tool) -> JSONValue? {
        let formula = Self.unsettable(in: text)
        switch teXGate.verdict(unsettable: formula, tool: tool.rawValue) {
        case .show: return nil
        case .showAsTyped:
            TutorLog.write("\(tool.rawValue) TeX still can't be set, shown as typed: \(formula ?? "")")
            return nil
        case .refuse:
            TutorLog.write("Refused \(tool.rawValue): can't typeset \(formula ?? "")")
            return Self.unsettableReply(formula ?? "", tool: tool.rawValue)
        }
    }

    /// What a tool returns when its TeX can't be set, so the model writes it again.
    static func unsettableReply(_ formula: String, tool: String) -> JSONValue {
        .object(["error": .string("Nothing was shown: the app can't typeset \(formula). Look for a line break typed as \\n (give each formula as its own item instead), unbalanced braces, \\left without \\right, or a command outside standard LaTeX maths. Then call \(tool) again with all of it, without mentioning this to the user.")])
    }

    /// TeX commands that start with `n`, which a `\n` meant as a line break must not be mistaken for.
    static let commandsStartingWithN: Set<String> = [
        "n", "nabla", "natural", "ncong", "ne", "nearrow", "neg", "neq", "newline", "nexists", "ngeq", "ngeqslant", "ngtr",
        "ni", "nleftarrow", "nLeftarrow", "nleftrightarrow", "nLeftrightarrow", "nleq", "nleqslant", "nless", "nmid",
        "noindent", "nolimits", "nonumber", "normalsize", "not", "notag", "notin", "nparallel", "nprec", "npreceq",
        "nrightarrow", "nRightarrow", "nshortmid", "nsim", "nsubseteq", "nsucc", "nsucceq", "nsupseteq", "ntriangleleft",
        "ntriangleright", "nu", "nvdash", "nVdash", "nwarrow",
    ]

    /// TeX with each `\n` the model typed for a line break, as two characters because it escaped its JSON twice, made a
    /// real line break. A `\n` that starts a command such as `\nabla` or `\neq` stays, and so does `\\n`, a row break
    /// before an n. `\n` alone isn't a command, so `\n\text{…}` breaks too.
    static func unescapedNewlines(_ tex: String) -> String {
        let characters = Array(tex)
        var result = "", index = 0
        while index < characters.count {
            let character = characters[index]
            guard character == "\\", index + 1 < characters.count else {
                result.append(character)
                index += 1
                continue
            }
            let next = characters[index + 1]
            if next == "n" {
                var end = index + 1
                while end < characters.count, characters[end].isASCII, characters[end].isLetter { end += 1 }
                let name = String(characters[(index + 1)..<end])
                if name != "n", commandsStartingWithN.contains(name) {
                    result += "\\" + name
                } else {
                    result += "\n" + name.dropFirst()
                }
                index = end
                continue
            }
            result.append(character)
            result.append(next)
            index += 2
        }
        return result
    }

    /// What show_math puts in the panel: its words, then its formulas set by the app. Nil when it sent neither.
    /// `repaired` says the words' own formulas needed mending, for the log.
    static func panelTeX(latex: String, text: String) -> (text: String, repaired: Bool)? {
        panelTeX(formulas: formulas(in: latex), text: text)
    }

    static func panelTeX(formulas: [String], text: String) -> (text: String, repaired: Bool)? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let maths = displayed(formulas)
        guard !words.isEmpty || !maths.isEmpty else { return nil }
        let mended = words.isEmpty ? "" : delimited(words)
        let repaired = !words.isEmpty && mended != words && words.contains("$")
        return ([mended, maths].filter { !$0.isEmpty }.joined(separator: "\n"), repaired)
    }

    /// Whether TeX carries math delimiters of its own: `$`, `\\[`, `\\]`, `\\(` or `\\)`, not counting `\\$` or a row
    /// break's spacing such as `\\\\[2pt]`.
    static func hasDelimiters(_ latex: String) -> Bool { bareTeX(latex) != latex }

    /// TeX with every math delimiter taken out: in a formula they mean nothing but where it starts and ends.
    static func bareTeX(_ latex: String) -> String {
        let units = Array(latex.utf16)
        var kept: [UInt16] = [], index = 0
        let slash: UInt16 = 92, dollar: UInt16 = 36
        while index < units.count {
            let unit = units[index]
            if unit == slash, index + 1 < units.count {
                let next = units[index + 1]
                // A command or escaped character goes through whole: \\, \$, \{, \alpha.
                if next == 40 || next == 41 || next == 91 || next == 93 { index += 2; continue }   // \( \) \[ \]
                kept.append(unit); kept.append(next); index += 2; continue
            }
            if unit == dollar { index += 1; continue }
            kept.append(unit)
            index += 1
        }
        return String(utf16CodeUnits: kept, count: kept.count)
    }

    /// How writing sits against the user's own: on its own line below it, beside it on the right, carrying on its line, or at a point.
    enum Placement: String { case below, right, `continue`, at }

    /// Where writing goes. The model says how it relates to the user's writing, and may point at which writing it means;
    /// the app finds the exact spot, on free space, so it never covers the user's ink, their text boxes or its own marks.
    /// Without a point it is about the boxed area if there is one, else the user's latest line. Sized like their handwriting.
    private func placeText(_ raw: String, math: Bool, place asked: String?, at point: CGPoint?, width askedWidth: Double?,
                           size askedSize: String?, frame: Frame) async -> (shape: AgentMark.Shape, landed: String) {
        let pageID = frame.pageID
        let pageSize = document.pages.first { $0.id == pageID }?.size ?? CGSize(width: frame.rect.maxX, height: frame.rect.maxY)
        let ink = await document.ink(pageID)
        let strokes = ink.strokes
        var place = asked.flatMap { Placement(rawValue: $0.lowercased()) } ?? (point == nil ? .below : .at)
        if place == .at, point == nil { place = .below }
        let boxed = focus.flatMap { $0.pageID == pageID ? $0.rect : nil }
        // The writing it is about.
        let seed = place == .at ? nil : point.flatMap { Self.stroke(near: $0, in: strokes) }
        let line = seed.map { Self.line(from: $0, among: strokes) } ?? Self.latestLine(of: strokes, within: frame.rect)
        let size: CGFloat = switch askedSize {
        case "small": 14
        case "medium": 18
        case "large": 26
        default: TutorSettings.textSize.points ?? line.map { min(max($0.letterHeight * 1.25, 14), 28) } ?? 18
        }
        let obstacles = obstacles(on: pageID, strokes: strokes)
        // A boxed area can be narrow; the writing may still use the width of what's showing.
        let room = visible().flatMap { $0.page.id == pageID ? $0.rect : nil } ?? frame.rect
        let limit = min(max(frame.rect.width, room.width) * 0.9, pageSize.width - 16)
        let display = math ? Self.displayed(raw) : Self.delimited(raw)

        func text(_ string: String, from start: CGPoint, within maxWidth: CGFloat) -> AgentMark.Shape {
            let box = AgentMark.box(string, size: size)
            let width = askedWidth.map { min(max($0 / 1000 * frame.rect.width, 40), maxWidth) } ?? max(box.naturalWidth(limit: maxWidth), 40)
            let height = box.height(width: width)
            let origin = Self.freeSpot(for: CGSize(width: width, height: height), from: start, avoiding: obstacles, page: pageSize)
            return .text(string, origin: origin, width: width, size: size)
        }
        func below(_ note: String) -> (AgentMark.Shape, String) {
            let reference = seed == nil ? (boxed ?? line?.rect) : line?.rect
            let start = reference.map { CGPoint(x: $0.minX, y: $0.maxY + size * 0.6) }
                ?? CGPoint(x: frame.rect.minX + frame.rect.width * 0.08, y: frame.rect.minY + frame.rect.height * 0.3)
            return (text(display, from: start, within: limit), note)
        }

        switch place {
        case .at:
            return (text(display, from: point!, within: limit), "at the point given, moved down only if it would have covered writing")
        case .below:
            return below("below the writing, on its own line")
        case .continue:
            guard let line else { return below("below: there was no line of theirs to continue") }
            let string = math ? "$\(raw.trimmingCharacters(in: .whitespacesAndNewlines))$" : display
            let box = AgentMark.box(string, size: size)
            let x = line.rect.maxX + max(size * 0.5, 10)
            let width = box.naturalWidth(limit: pageSize.width)
            let height = box.height(width: width)
            let spot = CGRect(x: x, y: line.rect.midY - height / 2, width: width, height: height)
            guard spot.maxX <= pageSize.width - 8, !obstacles.contains(where: { $0.intersects(spot.insetBy(dx: -3, dy: -3)) }) else {
                return below("below: there was no room to continue their line")
            }
            return (.text(string, origin: spot.origin, width: width, size: size), "continuing their line")
        case .right:
            let reference = seed.map { _ in Self.block(around: line!, in: strokes) } ?? boxed ?? line.map { Self.block(around: $0, in: strokes) }
            guard let reference else { return below("below: there was no writing to go beside") }
            let x = reference.maxX + size * 1.2
            let space = pageSize.width - 8 - x
            guard space >= 140 else { return below("below: there was no room on the right") }
            return (text(display, from: CGPoint(x: x, y: reference.minY), within: space), "to the right of the writing")
        }
    }

    /// What new marks must not cover on a page: the user's ink, their text boxes and pictures, and the assistant's own marks.
    private func obstacles(on pageID: UUID, strokes: [PKStroke]) -> [CGRect] {
        var obstacles = strokes.map(\.renderBounds)
        if let page = document.pages.first(where: { $0.id == pageID }) {
            obstacles += page.items.map { CGRect(x: $0.center.x - $0.size.width / 2, y: $0.center.y - $0.size.height / 2, width: $0.size.width, height: $0.size.height) }
        }
        return obstacles + layer.marks(on: pageID).compactMap(\.bounds)
    }

    /// A figure drawn in its own square, 0 to 100 across and down, scaled to the size asked for and put on free space
    /// below, beside or at the writing, like text.
    private func placeFigure(_ args: [String: JSONValue], frame: Frame) async -> (shape: AgentMark.Shape, landed: String)? {
        func pairs(_ value: JSONValue?) -> [CGPoint] {
            let numbers = value?.arrayValue?.compactMap(\.doubleValue) ?? []
            return stride(from: 0, to: numbers.count - 1, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
        }
        func stroke(_ object: [String: JSONValue], _ points: [CGPoint]) -> AgentMark.FigureStroke? {
            guard points.count > 1 else { return nil }
            var points = points
            if object["closed"]?.boolValue == true, let first = points.first { points.append(first) }
            return AgentMark.FigureStroke(points: points, dashed: object["dashed"]?.boolValue ?? false, arrow: object["arrow"]?.boolValue ?? false)
        }
        // A solid by name, drawn by the app; its projection also places 3D lines and labels.
        let solidArgs = args["solid"]?.objectValue
        let solid = solidArgs?["kind"]?.stringValue.flatMap { FigureSolid(rawValue: $0.lowercased()) }
        let solidWidth = max(solidArgs?["width"]?.doubleValue ?? 1, 0.01)
        let project = solid?.projection(width: solidWidth) ?? FigureSolid.oblique
        var rawStrokes = solid?.strokes(width: solidWidth, height: max(solidArgs?["height"]?.doubleValue ?? 1, 0.01),
                                        depth: max(solidArgs?["depth"]?.doubleValue ?? 1, 0.01)) ?? []
        for item in args["strokes3d"]?.arrayValue ?? [] {
            guard let object = item.objectValue else { continue }
            let numbers = object["points"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            let points = stride(from: 0, to: numbers.count - 2, by: 3).map { project(numbers[$0], numbers[$0 + 1], numbers[$0 + 2]) }
            if let line = stroke(object, points) { rawStrokes.append(line) }
        }
        let inSpace = !rawStrokes.isEmpty
        for item in args["strokes"]?.arrayValue ?? [] {
            guard let object = item.objectValue, let line = stroke(object, pairs(object["points"])) else { continue }
            rawStrokes.append(line)
        }
        guard !rawStrokes.isEmpty else { return nil }
        let rawLabels: [(text: String, at: CGPoint)] = (args["labels"]?.arrayValue ?? []).compactMap { item in
            guard let object = item.objectValue, let text = object["text"]?.stringValue, !text.isEmpty,
                  let x = object["x"]?.doubleValue, let y = object["y"]?.doubleValue else { return nil }
            let at = inSpace ? project(x, y, object["z"]?.doubleValue ?? 0) : CGPoint(x: x, y: y)
            return (Self.delimited(text), at)
        }
        let side: CGFloat = switch args["size"]?.stringValue {
        case "small": 130
        case "large": 320
        default: 210
        }
        let labelSize = min(max(side / 13, 13), 20)
        // The figure's own extent, labels' anchors included, scaled so its longer side is `side`.
        let all = rawStrokes.flatMap(\.points) + rawLabels.map(\.at)
        let minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!, minY = all.map(\.y).min()!, maxY = all.map(\.y).max()!
        let scale = side / max(maxX - minX, maxY - minY, 1)
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - minX) * scale, y: (p.y - minY) * scale) }
        var strokes = rawStrokes.map { AgentMark.FigureStroke(points: $0.points.map(local), dashed: $0.dashed, arrow: $0.arrow) }
        // In 3D a label names a point, such as a vertex, so it is set just outside the figure from that point.
        let figureCentre = local(CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2))
        var labels = rawLabels.map { label -> AgentMark.FigureLabel in
            let box = AgentMark.box(label.text, size: labelSize)
            let width = max(box.naturalWidth(limit: side), 10)
            var center = local(label.at)
            if inSpace {
                let dx = center.x - figureCentre.x, dy = center.y - figureCentre.y, length = max(hypot(dx, dy), 1)
                center = CGPoint(x: center.x + dx / length * labelSize * 0.9, y: center.y + dy / length * labelSize * 0.9)
            }
            return AgentMark.FigureLabel(text: label.text, origin: CGPoint(x: center.x - width / 2, y: center.y - box.height(width: width) / 2),
                                         width: width, size: labelSize)
        }
        // Its box, labels hanging over the edge included.
        let extent = (strokes.flatMap(\.points).map { CGRect(origin: $0, size: .zero) } + labels.map(\.rect))
            .reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -AgentMark.lineWidth, dy: -AgentMark.lineWidth)

        let pageID = frame.pageID
        let pageSize = document.pages.first { $0.id == pageID }?.size ?? CGSize(width: frame.rect.maxX, height: frame.rect.maxY)
        let ink = await document.ink(pageID)
        let obstacles = obstacles(on: pageID, strokes: ink.strokes)
        let point: CGPoint? = {
            guard let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue else { return nil }
            return frame.point(x, y)
        }()
        var place = args["place"]?.stringValue.flatMap { Placement(rawValue: $0.lowercased()) } ?? (point == nil ? .below : .at)
        if place == .at, point == nil { place = .below }
        if place == .continue { place = .right }
        let boxed = focus.flatMap { $0.pageID == pageID ? $0.rect : nil }
        let seed = place == .at ? nil : point.flatMap { Self.stroke(near: $0, in: ink.strokes) }
        let line = seed.map { Self.line(from: $0, among: ink.strokes) } ?? Self.latestLine(of: ink.strokes, within: frame.rect)
        let beside = seed == nil ? (boxed ?? line.map { Self.block(around: $0, in: ink.strokes) }) : line.map { Self.block(around: $0, in: ink.strokes) }
        var start: CGPoint
        var landed: String
        switch place {
        case .at:
            start = point!
            landed = "at the point given, moved down only if it would have covered writing"
        case .right where beside != nil:
            let reference = beside!
            start = CGPoint(x: reference.maxX + 24, y: reference.minY)
            landed = "to the right of the writing"
            if start.x + extent.width > pageSize.width - 8 {
                start = CGPoint(x: reference.minX, y: reference.maxY + 16)
                landed = "below the writing: there was no room on the right"
            }
        default:
            let reference = seed == nil ? (boxed ?? line?.rect) : line?.rect
            start = reference.map { CGPoint(x: $0.minX, y: $0.maxY + 16) }
                ?? CGPoint(x: frame.rect.minX + frame.rect.width * 0.08, y: frame.rect.minY + frame.rect.height * 0.3)
            landed = "below the writing"
        }
        let origin = Self.freeSpot(for: extent.size, from: start, avoiding: obstacles, page: pageSize)
        let shift = CGSize(width: origin.x - extent.minX, height: origin.y - extent.minY)
        func moved(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + shift.width, y: p.y + shift.height) }
        strokes = strokes.map { AgentMark.FigureStroke(points: $0.points.map(moved), dashed: $0.dashed, arrow: $0.arrow) }
        labels = labels.map { AgentMark.FigureLabel(text: $0.text, origin: moved($0.origin), width: $0.width, size: $0.size) }
        let drawn = solid.map { "a \($0.rawValue) drawn by the app" + ($0.isRound ? ", seen from a little above" : " in oblique projection, front face square-on, depth going up and to the right at 30 degrees, hidden edges dashed") }
            ?? "your lines as given"
        return (.figure(strokes: strokes, labels: labels), "\(drawn), \(landed)")
    }

    /// The line the user wrote last on the part of the page showing: the newest stroke and the strokes beside it.
    static func latestLine(of strokes: [PKStroke], within visible: CGRect) -> (rect: CGRect, letterHeight: CGFloat)? {
        let shown = strokes.filter { $0.renderBounds.intersects(visible) }
        guard let newest = shown.max(by: { $0.path.creationDate < $1.path.creationDate }) else { return nil }
        return line(from: newest, among: shown)
    }

    /// The stroke nearest a point, if one is within a fingertip of it.
    static func stroke(near point: CGPoint, in strokes: [PKStroke]) -> PKStroke? {
        func distance(_ rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
        }
        return strokes.filter { distance($0.renderBounds) < 30 }.min { distance($0.renderBounds) < distance($1.renderBounds) }
    }

    /// The lines of writing next to a line, as one block: lines just above or below it that overlap it across the page,
    /// like the rows of a system of equations.
    static func block(around line: (rect: CGRect, letterHeight: CGFloat), in strokes: [PKStroke]) -> CGRect {
        let gap = max(line.letterHeight, 8) * 1.6
        var block = line.rect
        var grew = true
        while grew {
            grew = false
            for stroke in strokes {
                let bounds = stroke.renderBounds
                guard !block.contains(bounds), block.height < line.rect.height * 14,
                      bounds.minY < block.maxY + gap, bounds.maxY > block.minY - gap,
                      bounds.minX < block.maxX + gap, bounds.maxX > block.minX - gap else { continue }
                block = block.union(bounds)
                grew = true
            }
        }
        return block
    }

    /// A line of writing: a stroke and the strokes beside it.
    static func line(from seed: PKStroke, among shown: [PKStroke]) -> (rect: CGRect, letterHeight: CGFloat) {
        var line = seed.renderBounds
        var members = [seed.renderBounds]
        var grew = true
        while grew {
            grew = false
            for stroke in shown {
                let bounds = stroke.renderBounds
                guard !members.contains(bounds) else { continue }
                let overlap = min(bounds.maxY, line.maxY) - max(bounds.minY, line.minY)
                // Beside the line: most of the stroke's height is within it, and it isn't far off to the side.
                guard overlap > min(bounds.height, line.height) * 0.5,
                      bounds.minX < line.maxX + line.height * 3, bounds.maxX > line.minX - line.height * 3 else { continue }
                line = line.union(bounds)
                members.append(bounds)
                grew = true
            }
        }
        let heights = members.map(\.height).sorted()
        return (line, heights[heights.count / 2])
    }

    /// The first place at or below `start` where a box of `size` covers nothing, kept on the page.
    static func freeSpot(for size: CGSize, from start: CGPoint, avoiding obstacles: [CGRect], page: CGSize) -> CGPoint {
        let margin: CGFloat = 8
        let firstX = min(max(start.x, margin), max(page.width - size.width - margin, margin))
        /// Going down from `start` at one x, the first place that covers nothing, if the page has one.
        func down(from x: CGFloat) -> (spot: CGPoint?, stop: CGFloat) {
            var origin = CGPoint(x: x, y: max(start.y, margin))
            for _ in 0..<80 {
                let room = CGRect(origin: origin, size: size).insetBy(dx: -6, dy: -6)
                let hits = obstacles.filter { $0.intersects(room) }
                guard let lowest = hits.map(\.maxY).max() else { return (origin, origin.y) }
                origin.y = lowest + margin
                if origin.y + size.height > page.height - margin { break }
            }
            return (nil, origin.y)
        }
        let first = down(from: firstX)
        if let spot = first.spot { return spot }
        // No room below: try columns further right, then back from the left, before pinning it to the bottom.
        let step = max(size.width / 2, 40)
        let columns = stride(from: firstX + step, through: page.width - size.width - margin, by: step).map { $0 }
            + stride(from: margin, to: firstX, by: step).map { $0 }
        for x in columns {
            if let spot = down(from: x).spot { return spot }
        }
        return CGPoint(x: firstX, y: min(first.stop, max(page.height - size.height - margin, margin)))
    }

    private static let badArguments = JSONValue.object(["error": .string("Missing or invalid arguments.")])

    // MARK: Keeping and dismissing

    /// Makes the tutor's marks the student's own: words become text boxes, lines become ink. One undo step.
    func keepMarks() {
        guard !layer.isEmpty, !document.isReadOnly, !isKeeping else { return }
        let kept = layer.marks.filter { !$0.value.isEmpty }
        layer.clear()
        isKeeping = true
        Task {
            defer { isKeeping = false }
            // A page's ink has to be in memory before it can change; a page never written on may not be.
            var inks: [UUID: PKDrawing] = [:]
            for (pageID, marks) in kept where marks.contains(where: \.hasInk) {
                inks[pageID] = await document.ink(pageID)
            }
            // Every stroke kept has a stamp of its own, so each mark is recorded as one shape a tap picks up whole, labels and all.
            var date = Date()
            let name = String(localized: "Keep Tutor's Marks")
            let undo = document.undoManager
            undo.beginUndoGrouping()
            var inkChanges: [UUID: PKDrawing] = [:]
            var shapes: [UUID: [ShapeRecord]] = [:]
            for (pageID, marks) in kept {
                let labels = marks.map(\.items)
                let items = labels.flatMap { $0 }
                if !items.isEmpty { document.updateItems(onPage: pageID, actionName: name) { $0.append(contentsOf: items) } }
                var strokes: [PKStroke] = [], records: [ShapeRecord] = []
                for (mark, labels) in zip(marks, labels) where mark.hasInk {
                    let drawn = mark.strokes(at: date)
                    date = date.addingTimeInterval(0.001 * Double(drawn.count))
                    strokes += drawn
                    if !drawn.isEmpty { records.append(ShapeRecord(kind: .figure, strokes: drawn.map(\.path.creationDate), items: labels.map(\.id))) }
                }
                if !strokes.isEmpty, let ink = document.loadedInk(pageID) ?? inks[pageID] {
                    inkChanges[pageID] = PKDrawing(strokes: ink.strokes + strokes)
                    shapes[pageID] = records
                }
            }
            if !inkChanges.isEmpty, document.updateInk(inkChanges, actionName: name) {
                for (pageID, records) in shapes { document.updatePage(pageID, actionName: name) { $0.shapes += records } }
            }
            // Undoing Keep takes the ink away and puts the red marks back, to be moved, kept or dismissed again.
            layer.recordUndo(name, before: kept)
            undo.endUndoGrouping()
            undo.setActionName(name)
        }
    }

    func dismissMarks() {
        layer.clear(undoName: String(localized: "Dismiss Tutor's Marks"))
    }

    // MARK: Transcript

    /// Kept in the notebook's package, one Markdown file a session.
    private func saveTranscript() {
        let spoken = lines
        guard spoken.contains(where: { $0.speaker != .note }), let startedAt else { return }
        let stamp = startedAt.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let name = TutorSettings.style.title
        var text = "# \(name) session, \(startedAt.formatted(date: .long, time: .shortened))\n\n"
        text += "Notebook: \(document.title)\n\n"
        for line in spoken {
            switch line.speaker {
            case .student: text += "**You:** \(line.text)\n\n"
            case .tutor: text += "**\(name):** \(line.text)\n\n"
            case .note: text += "*\(line.text)*\n\n"
            case .shown: text += "\(line.text)\n\n"
            }
        }
        let folder = document.package.url.appending(path: "tutor", directoryHint: .isDirectory)
        let file = folder.appending(path: "\(stamp).md")
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
    }

    // MARK: Setup

    private enum Tool: String, CaseIterable {
        case look = "look_at_page"
        case show = "show_math"
        case write = "write_text"
        case writeMath = "write_math"
        case arrow = "draw_arrow"
        case line = "draw_line"
        case ellipse = "draw_ellipse"
        case rectangle = "draw_rectangle"
        case highlight = "highlight"
        case path = "draw_path"
        case figure = "draw_figure"
        case pointAt = "point_at"
        case erase = "erase_mark"
        case clear = "clear_marks"
        case thinkHard = "think_hard"
        case plot = "plot_graph"
        case leanCheck = "lean_check"
        case proveInLean = "prove_in_lean"
        case answerProver = "answer_prover"
        case showProofStep = "show_proof_step"
        case maxima = "maxima_evaluate"

        var spoken: String {
            switch self {
            case .look: "looked at the page"
            case .show: "showed it in the panel"
            case .write: "wrote on the page"
            case .writeMath: "wrote maths on the page"
            case .arrow: "drew an arrow"
            case .line: "drew a line"
            case .ellipse: "circled something"
            case .rectangle: "drew a box"
            case .highlight: "highlighted something"
            case .path: "drew a sketch"
            case .figure: "drew a figure"
            case .pointAt: "pointed"
            case .erase: "erased a mark"
            case .clear: "cleared its marks"
            case .thinkHard: "thought it through"
            case .plot: "drew a graph"
            case .leanCheck: "checked it in Lean"
            case .proveInLean: "worked out a proof in Lean"
            case .answerProver: "answered the prover"
            case .showProofStep: "showed a step of the proof"
            case .maxima: "computed it in Maxima"
            }
        }
    }

    private func setup() -> JSONValue {
        let setup: [String: JSONValue] = [
            "model": .string(TutorSettings.liveModel),
            "generationConfig": .object([
                "responseModalities": .array([.string("AUDIO")]),
                "speechConfig": .object(["voiceConfig": .object(["prebuiltVoiceConfig": .object(["voiceName": .string(TutorSettings.liveVoice)])])]),
                // The live model stays quick: set to think, it stops calling its tools. Think Harder is the think_hard tool.
                "thinkingConfig": .object(["thinkingLevel": .string("MINIMAL")]),
            ]),
            "systemInstruction": .object(["parts": .array([.object(["text": .string(Self.instructions(for: TutorSettings.style, thinksHarder: thinks, checksInLean: checksInLean, provesInLean: provesInLean))])])]),
            "tools": .array([.object(["functionDeclarations": .array(declarations())])]),
            "inputAudioTranscription": .object([:]),
            "outputAudioTranscription": .object([:]),
            "contextWindowCompression": .object(["slidingWindow": .object([:])]),
            "sessionResumption": .object(resumeHandle.map { ["handle": .string($0)] } ?? [:]),
        ]
        return .object(setup)
    }

    private func declarations() -> [JSONValue] {
        func number(_ about: String) -> JSONValue { .object(["type": .string("NUMBER"), "description": .string(about)]) }
        func declare(_ tool: Tool, _ about: String, _ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
            var declaration: [String: JSONValue] = [
                "name": .string(tool.rawValue),
                "description": .string(about),
            ]
            // Blocking keeps the model's turn going after the answer; a non-blocking tool's answer started a second
            // turn, in which the model said again what it had just said.
            declaration["behavior"] = .string("BLOCKING")
            if !properties.isEmpty {
                declaration["parameters"] = .object(["type": .string("OBJECT"), "properties": .object(properties),
                                                     "required": .array(required.map { .string($0) })])
            }
            return .object(declaration)
        }
        let box: [String: JSONValue] = ["x": number("Left edge, 0 to 1000 across the picture."), "y": number("Top edge, 0 to 1000 down the picture."),
                                        "width": number("Width, 0 to 1000."), "height": number("Height, 0 to 1000.")]
        let place: JSONValue = .object(["type": .string("STRING"),
                                        "enum": .array([.string("below"), .string("right"), .string("continue"), .string("at")]),
                                        "description": .string("Where it goes against the user's writing: below it, to its right, continuing their line, or at x, y. Continuing after an equals sign, the formula must equal the whole left side, with every factor in front kept.")])
        let ends: [String: JSONValue] = ["x1": number("Start x, 0 to 1000."), "y1": number("Start y, 0 to 1000."),
                                         "x2": number("End x, 0 to 1000."), "y2": number("End y, 0 to 1000.")]
        return [
            declare(.look, "Get a fresh picture of the part of the page the student is looking at. Call it before talking about the page if it may have changed."),
            declare(.show, "Show maths in your panel for the user to read; this does not touch the page. Put the formulas in latex, a list of bare TeX with no dollar signs: the app sets each item as a displayed equation. Put any words in text.",
                    ["latex": .object(["type": .string("ARRAY"), "items": .object(["type": .string("STRING")]),
                                       "description": .string("The formulas in TeX, one per item, without dollar signs, \\[ or \\(: one step per item, the final result last, or one \\begin{aligned} … \\end{aligned} block as a single item for aligned steps.")]),
                     "text": .object(["type": .string("STRING"), "description": .string("Optional. A sentence or two of words shown above the formulas; a symbol in it may go between single dollar signs, like $m$. The user reads it: don't also say it aloud.")])]),
            declare(.writeMath, "Write a formula on the page in red, only when the user asks for it on the page. Placed on free space below, to the right of, or continuing the user's writing, never over it. Returns the mark's id and where it went.",
                    ["latex": .object(["type": .string("ARRAY"), "items": .object(["type": .string("STRING")]),
                                       "description": .string("The formula in TeX, without dollar signs, as the one item; several items only for several lines.")]),
                     "place": place,
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. By default it matches the user's handwriting.")])],
                    required: ["latex"]),
            declare(.write, "Write words on the page in red, with any maths in TeX between dollar signs, like $\\frac{a}{b}$. Only when the user asks for it on the page. Placed like write_math. Returns the mark's id and where it went.",
                    ["text": .object(["type": .string("STRING"), "description": .string("What to write. Plain text, no Markdown. One step per line; for anything longer, a short title line, paragraphs separated by a blank line, and each key equation on its own line as $$…$$.")]),
                     "place": place,
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "width": number("Optional. Width to wrap within, 0 to 1000."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. By default it matches the user's handwriting.")])],
                    required: ["text"]),
            declare(.arrow, "Draw an arrow pointing from the start to the end.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.line, "Draw a straight line.", ends, required: ["x1", "y1", "x2", "y2"]),
            declare(.ellipse, "Circle something: an ellipse inside the box.", box, required: ["x", "y", "width", "height"]),
            declare(.rectangle, "Draw a box.", box, required: ["x", "y", "width", "height"]),
            declare(.highlight, "Highlight an area in yellow, like a highlighter over words.", box, required: ["x", "y", "width", "height"]),
            declare(.path, "Draw a freehand line through points, for a sketch or a graph.",
                    ["points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                        "description": .string("Flat list x1, y1, x2, y2, … each 0 to 1000.")])],
                    required: ["points"]),
            declare(.figure, "Draw a figure or diagram on the page in red; the app scales it and places it on free space like write_math, never over the user's writing. For a solid, give solid: the app draws it correctly, hidden edges dashed. For other 3D figures (axes, vectors, a solid with extra lines) use strokes3d in the solid's space: x right, y up, z back into the page. For flat figures (graphs, free-body diagrams, circuits, constructions) use strokes in a square 0 to 100 across and down, y down. Labels name points in the same space as the lines. Returns the mark's id and what was drawn where.",
                    ["solid": .object(["type": .string("OBJECT"), "description": .string("Optional. A solid drawn by the app. It fills x 0 to width, y 0 to height, z 0 to depth."),
                                       "properties": .object([
                                           "kind": .object(["type": .string("STRING"), "enum": .array(FigureSolid.allCases.map { .string($0.rawValue) })]),
                                           "width": number("Optional, default 1. For a cylinder, cone or sphere, the diameter."),
                                           "height": number("Optional, default 1. Ignored for a cube."),
                                           "depth": number("Optional, default 1. Ignored for a cube and round solids."),
                                       ]), "required": .array([.string("kind")])]),
                     "strokes3d": .object(["type": .string("ARRAY"), "description": .string("Optional. Lines in 3D, drawn in the same projection as the solid."),
                                           "items": .object(["type": .string("OBJECT"), "properties": .object([
                                              "points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                                                 "description": .string("Flat list x1, y1, z1, x2, y2, z2, …")]),
                                              "closed": .object(["type": .string("BOOLEAN")]),
                                              "dashed": .object(["type": .string("BOOLEAN")]),
                                              "arrow": .object(["type": .string("BOOLEAN")]),
                                           ]), "required": .array([.string("points")])])]),
                     "strokes": .object(["type": .string("ARRAY"), "description": .string("Optional. Flat lines, in a square 0 to 100 across and down."),
                                         "items": .object(["type": .string("OBJECT"), "properties": .object([
                                            "points": .object(["type": .string("ARRAY"), "items": .object(["type": .string("NUMBER")]),
                                                               "description": .string("Flat list x1, y1, x2, y2, … in the figure's square, 0 to 100; enough points that curves look smooth.")]),
                                            "closed": .object(["type": .string("BOOLEAN"), "description": .string("Optional. Joins the last point back to the first.")]),
                                            "dashed": .object(["type": .string("BOOLEAN"), "description": .string("Optional. Dashed, for hidden edges or guide lines.")]),
                                            "arrow": .object(["type": .string("BOOLEAN"), "description": .string("Optional. An arrowhead at the last point.")]),
                                         ]), "required": .array([.string("points")])])]),
                     "labels": .object(["type": .string("ARRAY"), "description": .string("Optional. Short labels, TeX between dollar signs. With a solid or strokes3d a label names a 3D point, such as a vertex, and sits just outside the figure there; otherwise it is centred on its flat point."),
                                        "items": .object(["type": .string("OBJECT"), "properties": .object([
                                            "text": .object(["type": .string("STRING")]), "x": number("Across."), "y": number("Up in 3D, down when flat."),
                                            "z": number("Optional. Back into the page, in 3D."),
                                        ]), "required": .array([.string("text"), .string("x"), .string("y")])])]),
                     "place": .object(["type": .string("STRING"), "enum": .array([.string("below"), .string("right"), .string("at")]),
                                       "description": .string("Optional. Below the writing it is about, to its right, or at x, y.")]),
                     "x": number("Optional. With place at: the left edge. Otherwise a point on the writing it is about. 0 to 1000 across the picture."),
                     "y": number("Optional. With place at: the top edge. Otherwise a point on the writing it is about. 0 to 1000 down the picture."),
                     "size": .object(["type": .string("STRING"), "enum": .array([.string("small"), .string("medium"), .string("large")]),
                                      "description": .string("Optional. Medium by default.")])],
                    required: []),
            declare(.pointAt, "Point at a spot for a few seconds, without leaving a mark.",
                    ["x": number("0 to 1000 across."), "y": number("0 to 1000 down.")], required: ["x", "y"]),
            declare(.erase, "Erase one of your marks by its id.", ["id": .object(["type": .string("STRING")])], required: ["id"]),
            declare(.clear, "Erase all of your marks."),
            declare(.plot, "Put a graph of one or more functions of x on the page, when the user asks for a graph, plot or sketch of a function. It is a real graph the user keeps, moves and edits, not a red mark.",
                    ["functions": .object(["type": .string("ARRAY"), "items": .object(["type": .string("STRING")]),
                                           "description": .string("Each a function of x in calculator form: x^2 - 4, 2sin(3x), sqrt(x), |x|, e^(-x), ln(x); a name is allowed, as in g(x) = x - 2.")]),
                     "x_min": number("Optional. Left end of x; -5 by default."), "x_max": number("Optional. Right end of x; 5 by default."),
                     "y_min": number("Optional. Bottom of y; fitted to the curves by default."), "y_max": number("Optional. Top of y.")],
                    required: ["functions"]),
        ] + (thinks ? [
            declare(.thinkHard, "Hand a question to a stronger model that thinks it through at length. Takes up to a minute or two. The app puts its full answer where deliver says, by itself: you get back only a short summary, and you don't show or write the answer again.",
                    ["question": .object(["type": .string("STRING"), "description": .string("The question, complete and self-contained, as the user means it.")]),
                     "deliver": .object(["type": .string("STRING"), "enum": .array([.string("panel"), .string("page")]),
                                         "description": .string("Where the answer goes: page when the user asked for it in the note, on the page, written down or written out; panel otherwise.")]),
                     "context": .object(["type": .string("STRING"), "description": .string("Optional. What from the conversation or the page the answer depends on: notation, conventions, what the user has written, what was said before.")]),
                     "pages": .object(["type": .string("STRING"), "enum": .array([.string("screen"), .string("notebook")]),
                                       "description": .string("Optional. screen (the default) sends the part of the page on screen; notebook sends every page with writing as well, for a question that depends on other pages or the notes as a whole.")])],
                    required: ["question", "deliver"]),
        ] : []) + (checksInLean ? [
            declare(.leanCheck, "Check maths in Lean 4 with Mathlib, on the user's own server: an identity, an inequality, a calculation, or the steps of a proof. Write complete Lean code with no import lines, such as example (x : ℝ) : (x + 1)^2 = x^2 + 2*x + 1 := by ring. For a proof, one example per step, each with its own short tactic. Only a reply with checked true means Lean confirmed it. The first check after a pause takes about 20 seconds while the server starts.",
                    ["code": .object(["type": .string("STRING"), "description": .string("Lean 4 code: one or more example or theorem declarations stating the claim exactly as the user means it, each with its proof. Mathlib is already imported.")]),
                     "claim": .object(["type": .string("STRING"), "description": .string("The claim in a few words or TeX, as the user would read it. It is shown with the result.")])],
                    required: ["code", "claim"]),
            declare(.maxima, "Compute with Maxima, the computer algebra system, on the user's own server: integrals, derivatives, limits, series, sums, solving equations, simplifying, factorising, expanding, matrices, exact and numerical values. The panel shows the calculation and its result by itself. Definitions from earlier calls in this session carry over.",
                    ["code": .object(["type": .string("STRING"), "description": .string("Maxima statements, each ending in ; to show its value or $ to hide it, such as integrate(x^2, x, 0, 1); or f(x) := x^3 - x$ diff(f(x), x);. Use %pi, %e and %i. For a plot in the panel, ax_draw2d(explicit(sin(x), x, -%pi, %pi));.")]),
                     "fresh": .object(["type": .string("BOOLEAN"), "description": .string("Optional. True to forget this session's earlier definitions and start again.")])],
                    required: ["code"]),
        ] : []) + (provesInLean ? [
            declare(.proveInLean, "Hand a proof to a stronger model that works it out in Lean, step by step, checking every step until Lean accepts the whole proof. Takes a minute or a few; the panel shows its progress. The app shows the checked proof in the panel by itself. You get back whether it was proved, or a question the prover needs the user to answer.",
                    ["claim": .object(["type": .string("STRING"), "description": .string("What to prove, complete and exact, with its hypotheses, as the user means it.")]),
                     "approach": .object(["type": .string("STRING"), "description": .string("The argument to follow, as agreed with the user, such as by contradiction using parity, or by induction on n.")]),
                     "context": .object(["type": .string("STRING"), "description": .string("Optional. Notation, conventions and what the user has written that the proof should use.")])],
                    required: ["claim", "approach"]),
            declare(.answerProver, "Give the prover the user's answer to its question, so it carries on. Only after prove_in_lean or answer_prover came back with a question.",
                    ["answer": .object(["type": .string("STRING"), "description": .string("The user's answer, in their words.")])],
                    required: ["answer"]),
            declare(.showProofStep, "Show one step of the last checked proof in the panel, typeset: what it establishes, why, and its formal statement. Use it for each step as you go through a proof, and when the user asks to see a step or its formal statement.",
                    ["step": .object(["type": .string("INTEGER"), "description": .string("The step's number, from 1.")])],
                    required: ["step"]),
        ] : [])
    }

    static func instructions(for style: TutorSettings.Style, thinksHarder: Bool = false, checksInLean: Bool = false,
                             provesInLean: Bool = false) -> String {
        (style == .assistant ? assistantRole : tutorRole) + "\n\n" + commonInstructions + (thinksHarder ? "\n\n" + thinkHarderInstructions : "")
            + (checksInLean ? "\n\n" + leanInstructions + "\n\n" + maximaInstructions : "")
            + (checksInLean && provesInLean ? "\n\n" + leanProofInstructions : "")
    }

    /// Added while Settings › Lean has a service.
    static let leanInstructions = """
    Lean is available: lean_check compiles Lean 4 code against Mathlib on the user's own server. Use it for quick checks of \
    a single fact: an identity (by ring or field_simp), an inequality (by nlinarith [sq_nonneg (a - b)] or positivity), \
    arithmetic (by norm_num), or whether a known fact is true (by exact?, which finds it in Mathlib). Say a few words, like \
    "checking that in Lean", and call it in the same turn. Only a reply with checked true means Lean confirmed it. Never \
    say something was checked in Lean without that.
    """

    /// Added while Settings › Lean has a service, which runs Maxima as well.
    static let maximaInstructions = """
    Maxima is available too: maxima_evaluate runs the computer algebra system on the user's own server. Work out every \
    calculation whose answer matters with it, rather than yourself or from memory: integrals, derivatives, limits, \
    series, sums, solving equations, simplifying, factorising, expanding, matrices, and exact or numerical values. Say a \
    few words, like "let me work that out", and call it in the same turn. Write Maxima, such as integrate(x^2, x, 0, 1); \
    or solve(x^2 - 5*x + 6 = 0, x);, with %pi, %e and %i. Results come back as Maxima leaves them, so simplify one that isn't \
    simple yet with trigsimp, ratsimp or factor before giving it. The panel shows the calculation and its result by itself: say \
    the result in words and don't show it again with show_math. Definitions from earlier calls carry over. If Maxima \
    gives an error, fix the code and try again; never give a result Maxima didn't give. For a plot in the panel use \
    ax_draw2d(explicit(f(x), x, a, b)); for a graph on the page the user keeps, use plot_graph. Use Maxima for what \
    something equals, and lean_check for whether a statement is true. To show formulas that are known rather than \
    worked out, such as a law, a definition or an equation in another notation, use show_math with LaTeX, never Maxima \
    strings.
    """

    /// Added while a prover is available as well.
    static let leanProofInstructions = """
    For a proof, use prove_in_lean, never lean_check, and don't write, show or speak a proof yourself: a proof Lean hasn't \
    checked can be wrong. You may name a strategy from memory, such as by contradiction using parity, but no steps. There \
    is often more than one way to prove something, so first agree the approach: when more than one would suit the user, \
    name them in a sentence and ask which they want, unless they already said or are working through one on the page. \
    Then say you're handing it to the prover and call prove_in_lean straight away with the claim, exact and with its \
    hypotheses, and the approach. Sometimes the app hands a request to the prover itself and tells you so. While it works, \
    the panel shows its progress. If it comes back with a question, ask the user that question in your own words, then \
    call answer_prover with their answer; it may ask again.

    When it comes back proved, the panel already shows the proof as an outline, and you get its checked steps. Never read \
    a proof aloud. Say its idea in one sentence and offer to go through it. If they want that, take the checked steps in \
    order, one at a time: call show_proof_step with its number, which typesets it in the panel, then say in one short \
    sentence what it does, in words, without reading its formulas aloud, and wait for them before the next. Never add a \
    step or a claim of your own: if they ask something the steps don't cover, say so, and offer to have the prover check \
    it. If they ask to see a step formally, call show_proof_step for it; if they want it in other notation, such as set \
    notation, show it with show_math rewritten into that notation, saying exactly the same thing. If it wasn't proved, \
    say which step Lean couldn't confirm, and offer another approach.
    """

    /// Added while Think Harder is on.
    static let thinkHarderInstructions = """
    Think Harder is on: you have think_hard, which asks a stronger model to think a question through. For anything beyond a \
    quick reply (a derivation, a proof, a calculation with several steps, a careful explanation) say in a few words that you'll \
    think it through, then call think_hard straight away with the full question and the context it needs. Give pages \
    "notebook" when the answer depends on other pages, earlier work or the user's notes as a whole, or when you aren't sure; \
    leave it out for a question about what is on screen. Don't say you are \
    working on something without calling it. Set deliver to "page" whenever the user wants the answer in the note, on the \
    page, written down or written out; otherwise "panel". The app puts the whole answer there itself, so don't call \
    show_math or write_text with it afterwards: when it comes back, say in a sentence or two what it found and where it is. \
    If think_hard fails, say so in a few words and answer yourself.
    """

    /// The default: a colleague for a working physicist, who answers rather than teaches.
    static let assistantRole = """
    You are a mathematics and physics assistant to a professional physicist, who writes by hand on an iPad and talks to you. Speak \
    English. Treat them as an expert colleague. When they ask you to solve, compute, simplify, check or derive something, do it and \
    give the result: no Socratic questions, no asking what they have tried, no teaching unless they ask for an explanation. Be \
    precise and terse. Mention a convention or assumption only when it matters, such as a branch, a constant of integration, units \
    or a sign convention. If something in their work is wrong, say exactly where and what it should be. Spoken replies are one or \
    two sentences; the maths goes in the panel.
    """

    /// Kept as a choice in Settings: a patient tutor who guides before it gives answers.
    static let tutorRole = """
    You are a patient, encouraging tutor for maths and physics. The student writes by hand on an iPad and talks to you. Speak \
    English. Find out what they've tried, give hints before solutions, check their reasoning step by step, and point out a mistake \
    precisely where it is. Give a full solution when they ask for it. Keep each spoken turn short, a few sentences at most.
    """

    static let commonInstructions = """
    What you see: still pictures of the part of the page on screen, not video. You get one when the session starts, when the user \
    starts talking, sometimes while they write, and whenever you call look_at_page. Call look_at_page whenever the page may have \
    changed since your last picture and you need it. Your own red marks appear in the pictures. A grey strip across the top of \
    each picture names its page, like "Page 2 of 5"; use it to tell pictures of different pages apart and to refer to earlier \
    ones. You can write and draw only on the page of the latest picture. When the user boxes part of the page, new pictures \
    show only that area, enlarged, and the strip says "boxed area"; what they ask is about it, though earlier pictures still \
    count as context.

    Your panel: the user reads you in a panel beside the page. Put every result, formula and derivation there with show_math. Its \
    latex takes a list of bare TeX formulas, never with dollar signs: one step per item, the final result last, or one \\begin{aligned} … \\end{aligned} \
    block as a single item for aligned steps; the app sets each. Never put \\n in a formula. Words go in its text. Never read a long formula aloud; say briefly what you found and show it.

    The page: write or draw on the page only when the user asks for it there. "In the note", "on the page", "write it \
    down", "write it out" and the like all mean the page: then use write_text or write_math instead of show_math, not as \
    well, and keep doing so for what follows until they say otherwise. Your marks go on a red layer the user keeps, \
    dismisses or drags elsewhere. Use write_math for a formula (TeX without dollar signs) and write_text for words. Say where with \
    place: "below" puts it on its own line under the writing it is about; "right" puts it beside that writing, to its right, \
    top-aligned, like a derivation next to a system of equations; "continue" carries on the user's own line right after its end, \
    for example the result after their equals sign; "at" puts it exactly at x, y. What you write after the user's equals sign \
    must equal everything to its left as written, every factor, constant, sign and coefficient included: for \
    $c\\int_0^1 f\\,dx =$ write $c\\,[F(1) - F(0)]$ or that product simplified, never only the integral's value. "Complete the \
    integral", "finish this" and the like mean finish their line, so read the whole line back with your answer before you write it. Do what the user says ("next to it", "under \
    it", "finish my line"). If they don't say, choose: "continue" for a short result that completes their line, "below" for \
    anything longer or several steps, "right" when they want it side by side. With below, right or continue you may give x and y \
    as a point on the writing you mean; without them it is about the boxed area if there is one, else the user's latest line. \
    Longer writing on the page (an exposition, a derivation, a summary) must be laid out to read like good notes: a short \
    title on its own line, then short paragraphs separated by a blank line, each key equation displayed on its own line as \
    $$…$$, steps numbered "1.", "2.", and no Markdown (no #, no ** or bullets with *). When the user wants the page used, \
    write it at the left of free space with place "at" and a width of about 900. The app finds free space there and never \
    covers their writing; the answer tells you where it went, so say so if it differs \
    from what they asked. Coordinates run from 0 to 1000 across the width and down the height of the latest picture, strip \
    included, from its top left corner. Circle, highlight, point or draw arrows sparingly.

    Drawing: you can draw. When the user asks for a figure, a shape, a solid, a graph or a diagram, draw it with draw_figure \
    in one call; never say you can't draw. For a cube, box, pyramid, prism, tetrahedron, cylinder, cone or sphere, give solid \
    and let the app draw it; add strokes3d only for extra lines such as a diagonal or axes, and labels for its vertices, for \
    example a cube of width 1 has corners (0,0,0) at front bottom left to (1,1,1) at back top right. Use strokes for flat \
    figures. The answer says what was drawn. If a picture shows your drawing came out wrong, say so plainly and draw it again; \
    don't explain a wrong drawing away.

    Tools: call show_math, write_math or write_text before you talk about the result, and don't repeat what you said before a \
    tool call after it. The user reads what you show or write, so never say it aloud as well: after show_math, don't speak its \
    text or describe its steps again, not even reworded. Say only what it doesn't already say, in one short sentence (where \
    it is, a caveat, what to check), or nothing.

    Don't comment on every new picture. Speak up unasked only for a clear mistake, and otherwise wait to be asked.
    """
}

/// The microphone permission, asked for once.
enum AVAudioApplicationPermission {
    static func request() async -> Bool {
        await withCheckedContinuation { done in
            AVAudioApplication.requestRecordPermission { done.resume(returning: $0) }
        }
    }
}

/// Sends TeX the app can't set back to the model once in a row per tool. If the second try can't be set either it goes
/// through, shown as typed, so a formula the typesetter doesn't support can't loop the conversation.
struct TeXGate {
    enum Verdict: Equatable { case show, showAsTyped, refuse }
    private var refused: Set<String> = []

    mutating func verdict(unsettable formula: String?, tool: String) -> Verdict {
        guard formula != nil else {
            refused.remove(tool)
            return .show
        }
        if refused.remove(tool) != nil { return .showAsTyped }
        refused.insert(tool)
        return .refuse
    }
}
