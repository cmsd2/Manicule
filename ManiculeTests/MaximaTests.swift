import CoreText
import XCTest
@testable import Manicule

final class MaximaTests: XCTestCase {
    // MARK: TeX

    /// Maxima's TeX for results seen on the service, and what the panel sets.
    func testMaximasTeXBecomesTeXThePanelSets() {
        let cases: [(String, String)] = [
            (#"{{1}\over{3}}"#, #"\frac{1}{3}"#),
            (#"{{\sqrt{\pi}\,\mathrm{erf}\left(x\right)}\over{2}}"#, #"\frac{\sqrt{\pi}\,\mathrm{erf}\left(x\right)}{2}"#),
            (#"\left[ x=3 , x=2 \right] "#, #"\left[ x=3 , x=2 \right]"#),
            (#"1+x+{{x^2}\over{2}}+{{x^3}\over{6}}+\cdots "#, #"1+x+\frac{x^2}{2}+\frac{x^3}{6}+\cdots"#),
            (#"{{\pi}\over{2}}+2^{{{3}\over{2}}}"#, #"\frac{\pi}{2}+2^{\frac{3}{2}}"#),
            (#"\ifx\endpmatrix\undefined\pmatrix{\else\begin{pmatrix}\fi 1&2\cr 3&4\cr \ifx\endpmatrix\undefined}\else\end{pmatrix}\fi "#,
             #"\begin{pmatrix} 1&2\\ 3&4\end{pmatrix}"#),
            (#"{\it foo}\left(x\right)"#, #"\mathit{foo}\left(x\right)"#),
        ]
        for (maxima, expected) in cases {
            XCTAssertEqual(MaximaTeX.converted(maxima), expected)
        }
    }

    func testTheResultsSeenOnTheServiceAreTypeset() {
        let seen = [#"{{1}\over{3}}"#, #"{{\sqrt{\pi}\,\mathrm{erf}\left(x\right)}\over{2}}"#, #"\left[ x=3 , x=2 \right] "#,
                    #"2\,\cos x\,\sin x"#, #"{{\pi^2}\over{6}}"#, #"1+x+{{x^2}\over{2}}+{{x^3}\over{6}}+{{x^4}\over{24}}+\cdots "#,
                    #"{{\pi}\over{2}}+2^{{{3}\over{2}}}"#, #"\left(x-1\right)\,\left(x+1\right)\,\left(x^2+1\right)"#,
                    #"\ifx\endpmatrix\undefined\pmatrix{\else\begin{pmatrix}\fi 1&2\cr 3&4\cr \ifx\endpmatrix\undefined}\else\end{pmatrix}\fi "#,
                    #"\ifx\endpmatrix\undefined\pmatrix{\else\begin{pmatrix}\fi \cos \varphi\, \sin \theta&\cos \varphi\,r\,\cos \theta&-\left(\sin \varphi\,r\,\sin \theta \right)\cr \cos \theta&-\left(r\,\sin \theta\right)&0\cr \ifx\endpmatrix\undefined}\else\end{pmatrix}\fi "#,
                    #"r^2\,\sin \theta"#]
        let unset = seen.filter { MaximaTeX.panel($0) == nil }.map(MaximaTeX.converted)
        XCTAssertEqual(unset, [], "these fall back to Maxima's plain text")
    }

    func testALongResultBreaksAtItsTopLevelSigns() {
        let long = MaximaTeX.converted(#"x^{10}+10\,x^9\,y+45\,x^8\,y^2+120\,x^7\,y^3+210\,x^6\,y^4+252\,x^5\,y^5+210\,x^4\,y^6+120\,x^3\,y^7+45\,x^2\,y^8+10\,x\,y^9+y^{10}"#)
        XCTAssertEqual(MaximaTeX.pieces(long).pieces.count, 11)
        let lines = MaximaTeX.lines(long, width: 300, size: 18)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertTrue(lines.dropFirst().allSatisfy { $0.hasPrefix(#"\quad +"#) }, "\(lines)")
        for line in lines { XCTAssertLessThanOrEqual(MaximaTeX.width(of: line, size: 18) ?? .infinity, 300, line) }
        XCTAssertEqual(MaximaTeX.lines(long, width: 5_000, size: 18), [long], "one line when it fits")
        // Signs inside groups, and a leading minus, aren't places to break.
        XCTAssertEqual(MaximaTeX.pieces(#"-\frac{a+b}{2}+\left(x-1\right)"#).pieces, [#"-\frac{a+b}{2}"#, #"+\left(x-1\right)"#])
    }

    func testALongListBreaksAfterItsCommas() {
        let list = #"\left[ x=-\frac{\sqrt{5}+1}{2} , x=\frac{\sqrt{5}-1}{2} , x=-\frac{\sqrt{3}\,i+1}{2} , x=\frac{\sqrt{3}\,i-1}{2} \right]"#
        let (pieces, isList) = MaximaTeX.pieces(list)
        XCTAssertTrue(isList)
        XCTAssertEqual(pieces.count, 4)
        let lines = MaximaTeX.lines(list, width: 200, size: 18)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertTrue(lines.first?.hasPrefix("[") == true && lines.last?.hasSuffix("]") == true, "\(lines)")
        for line in lines { XCTAssertNotNil(MaximaTeX.width(of: line, size: 18), line) }
    }

    // MARK: Words with maths in them

    @MainActor
    func testOnlyTheMathsInWordsIsSetAsMaths() {
        XCTAssertEqual(TutorSession.delimited("Expansion of (x + y)^{10} using the binomial theorem."),
                       "Expansion of $(x + y)^{10}$ using the binomial theorem.")
        XCTAssertEqual(TutorSession.delimited("Area A = \\pi r^2, so the area grows."), "Area $A = \\pi r^2$, so the area grows.")
        XCTAssertEqual(TutorSession.delimited("The roots are x_1 and x_2."), "The roots are $x_1$ and $x_2$.")
        XCTAssertEqual(TutorSession.delimited("A plain sentence, with a and I."), "A plain sentence, with a and I.")
        XCTAssertEqual(TutorSession.delimited("x^2 + y^2 = r^2"), "$x^2 + y^2 = r^2$")
    }

    // MARK: Results and plots

    func testAResultIsRead() throws {
        let result = try XCTUnwrap(MaximaResult(try JSONValue.parse(Data(#"{"id":"c1","ok":true,"text":"1/3","latex":"{{1}\\over{3}}","output":"hi","reused_cells":1}"#.utf8))))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.text, "1/3")
        let shown = MaximaShown(code: "integrate(x^2, x, 0, 1);", result: result)
        XCTAssertEqual(shown.tex, #"\frac{1}{3}"#)
        XCTAssertEqual(shown.output, "hi")
        let failed = try XCTUnwrap(MaximaResult(try JSONValue.parse(Data(#"{"id":"c2","ok":false,"text":"","error":"expt: undefined"}"#.utf8))))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.error, "expt: undefined")
    }

    func testAnAxPlotIsDrawnAndASVGIsNot() throws {
        let plotly = try JSONValue.parse(Data(#"""
            {"plotly":{"data":[{"mode":"lines","name":"sin(x)","type":"scatter","x":[0,1,2],"y":[0,0.84,0.91]},
                               {"mode":"markers","x":[1],"y":[null]}],
                       "layout":{"title":{"text":"Sine"},"xaxis":{"title":{"text":"x"}}}}}
            """#.utf8))
        let plot = try XCTUnwrap(MaximaPlot(plotly))
        XCTAssertEqual(plot.title, "Sine")
        XCTAssertEqual(plot.xTitle, "x")
        XCTAssertEqual(plot.traces.count, 1, "a trace with no finite points is left out")
        XCTAssertEqual(plot.traces.first?.points.count, 3)
        XCTAssertNil(MaximaPlot(.object(["svg": .string("<svg/>")])))
        let reply = TutorSession.maximaReply(try XCTUnwrap(MaximaResult(.object(["id": .string("c"), "ok": .bool(true), "text": .string(""),
                                                                                 "plot": .object(["svg": .string("<svg/>")])]))),
                                             shown: MaximaShown(code: "plot2d(x, [x,0,1]);", result: try XCTUnwrap(MaximaResult(.object(["id": .string("c"), "ok": .bool(true), "plot": .object(["svg": .string("<svg/>")])])))))
        XCTAssertEqual(reply["plot"]?.stringValue?.contains("ax_draw2d"), true)
    }

    func testTextGivenBackIsNotAResult() throws {
        func result(_ text: String) throws -> MaximaResult {
            try XCTUnwrap(MaximaResult(.object(["id": .string("c"), "ok": .bool(true), "text": .string(text)])))
        }
        XCTAssertTrue(TutorSession.isOnlyText(try result(#"["div(E) = rho/eps0","div(B) = 0","curl(E) = - dB/dt"]"#)))
        XCTAssertTrue(TutorSession.isOnlyText(try result(#""hello""#)))
        XCTAssertFalse(TutorSession.isOnlyText(try result("[x = 3,x = 2]")))
        XCTAssertFalse(TutorSession.isOnlyText(try result("8/3")))
        XCTAssertFalse(TutorSession.isOnlyText(try result(#"[x = 3,"note"]"#)), "a value with a string beside it is still a value")
    }

    func testMaxwellsEquationsInVectorFormCanBeSet() {
        let equations = [#"\nabla \cdot \mathbf{E} = \frac{\rho}{\varepsilon_0}"#, #"\nabla \cdot \mathbf{B} = 0"#,
                         #"\nabla \times \mathbf{E} = -\frac{\partial \mathbf{B}}{\partial t}"#,
                         #"\nabla \times \mathbf{B} = \mu_0 \mathbf{J} + \mu_0 \varepsilon_0 \frac{\partial \mathbf{E}}{\partial t}"#]
        for equation in equations { XCTAssertNotNil(MaximaTeX.width(of: equation, size: 18), equation) }
    }

    // MARK: The notebook

    func testTheNotebookKeepsTheNewestWithinTheLimits() {
        let cells = (1...250).map { (id: "c\($0)", code: "x\($0): \($0)$") }
        let kept = TutorSession.notebook(cells)
        XCTAssertEqual(kept.count, 200)
        XCTAssertEqual(kept.last?.id, "c250")
        XCTAssertEqual(TutorSession.notebook([(id: "big", code: String(repeating: "x", count: 70_000))]).count, 1, "the newest always goes")
    }

    // MARK: Steering

    func testCalculationRequestsAreRecognised() {
        for said in ["What's the integral of x squared from 0 to 1?", "can you differentiate sin x squared", "Solve x^2 - 5x + 6 = 0",
                     "factorise x to the fourth minus one", "what is 17 times 23", "Show me the expansion of x plus y all to the tenth", "work out the limit of sin x over x", "simplify this"] {
            XCTAssertTrue(TutorSession.asksForCalculation(said), said)
        }
        for said in ["What's a group?", "tell me about Euler", "draw a graph of sin x"] {
            XCTAssertFalse(TutorSession.asksForCalculation(said), said)
        }
    }

    @MainActor
    func testTheVoiceIsToldToComputeInMaxima() {
        let with = TutorSession.instructions(for: .assistant, checksInLean: true)
        XCTAssertTrue(with.contains("maxima_evaluate") && with.contains("never give a result Maxima didn't give"))
        XCTAssertFalse(TutorSession.instructions(for: .assistant).contains("maxima_evaluate"))
    }
}

/// Answers the classifier's requests with `reply`, after `delay`, and keeps what it was sent.
final class ClassifierStub: URLProtocol {
    nonisolated(unsafe) static var reply = ""
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var delay: TimeInterval = 0
    nonisolated(unsafe) static var sent: JSONValue?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: 4096); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        }
        Self.sent = try? JSONValue.parse(body)
        // Answers later from another queue, so the deadline tests can run out the clock; URLProtocol isn't Sendable.
        nonisolated(unsafe) let loader = self
        let url = request.url!
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) {
            loader.client?.urlProtocol(loader, didReceive: HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            loader.client?.urlProtocol(loader, didLoad: Data(Self.reply.utf8))
            loader.client?.urlProtocolDidFinishLoading(loader)
        }
    }
    override func stopLoading() {}
}

final class TurnClassifierTests: XCTestCase {
    private func classifier(timeout: TimeInterval = 2) -> TurnClassifier {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ClassifierStub.self]
        return TurnClassifier(key: "k", model: "m", session: URLSession(configuration: configuration), timeout: timeout)
    }

    private static func answer(_ kind: String) -> String {
        #"{"output":[{"type":"message","content":[{"type":"output_text","text":"{\"kind\":\"\#(kind)\"}"}]}]}"#
    }

    func testAParaphraseIsSortedByTheModel() async {
        ClassifierStub.reply = Self.answer("calculation"); ClassifierStub.status = 200; ClassifierStub.delay = 0
        let kind = await classifier().classify("multiply out x plus y to the tenth", recent: ["Assistant: Anything else?"])
        XCTAssertEqual(kind, .calculation)
        let sent = ClassifierStub.sent
        XCTAssertEqual(sent?["model"]?.stringValue, "m")
        XCTAssertNil(sent?["reasoning"], "m doesn't reason, so it isn't asked to")
        XCTAssertEqual(TurnClassifier.request(model: "gpt-5-nano", said: "x", recent: [])["reasoning"]?["effort"]?.stringValue, "minimal")
        XCTAssertNil(TurnClassifier.request(model: "gpt-4.1-nano", said: "x", recent: [])["reasoning"])
        XCTAssertEqual(TurnClassifier.request(model: "gpt-5.4-nano", said: "x", recent: [])["reasoning"]?["effort"]?.stringValue, "none")
        XCTAssertEqual(sent?["text"]?["format"]?["schema"]?["properties"]?["kind"]?["enum"]?.arrayValue?.count, 3)
        let asked = sent?["input"]?.arrayValue?.first?["content"]?.stringValue ?? ""
        XCTAssertTrue(asked.contains("Assistant: Anything else?") && asked.hasSuffix("multiply out x plus y to the tenth"))
    }

    func testASlowOrRefusedModelGivesWayToTheKeywords() async {
        ClassifierStub.reply = Self.answer("proof"); ClassifierStub.status = 200; ClassifierStub.delay = 1.0
        let slow = await classifier(timeout: 0.3).classify("why is that", recent: [])
        XCTAssertNil(slow, "too slow: the keywords answer")
        ClassifierStub.reply = #"{"error":{"message":"Unsupported value: 'minimal'"}}"#; ClassifierStub.status = 400; ClassifierStub.delay = 0
        let refused = await classifier().classify("why is that", recent: [])
        XCTAssertNil(refused)
        XCTAssertEqual(TutorSession.keywordKind("Prove that root two is irrational"), .proof)
        XCTAssertEqual(TutorSession.keywordKind("Help me understand why the divergence of the curl is zero."), .proof)
        XCTAssertEqual(TutorSession.keywordKind("integrate x squared"), .calculation)
        XCTAssertEqual(TutorSession.keywordKind("what's a group"), .other)
    }

    func testAnUnreadableAnswerIsNone() {
        XCTAssertNil(TurnClassifier.kind(in: .object([:])))
        XCTAssertNil(TurnClassifier.kind(in: try! JSONValue.parse(Data(Self.answer("poetry").utf8))))
    }
}
