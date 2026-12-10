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

    // MARK: Results and plots

    func testAResultIsRead() throws {
        let result = try XCTUnwrap(MaximaResult(try JSONValue.parse(Data(#"{"id":"c1","ok":true,"text":"1/3","latex":"{{1}\\over{3}}","output":"hi","reused_cells":1}"#.utf8))))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.text, "1/3")
        let shown = MaximaShown(code: "integrate(x^2, x, 0, 1);", result: result)
        XCTAssertEqual(shown.tex, #"$$\frac{1}{3}$$"#)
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
                     "factorise x to the fourth minus one", "what is 17 times 23", "work out the limit of sin x over x", "simplify this"] {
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
