import XCTest
import UIKit
@testable import Manicule

/// Words and formulas set together, as the assistant writes a long answer: formulas sit on the words' baseline, and a
/// displayed equation stands on its own line, centred, clear of the lines around it.
@MainActor
final class TeXLayoutTests: XCTestCase {
    static let exposition = """
    Projective Representations in Quantum Theory

    1. Quantum states are rays. The vectors $|\\psi\\rangle$ and $e^{i\\theta}|\\psi\\rangle$ describe the same pure state. A continuous group connected to the identity, such as $SO(3)$, acts by unitaries. On vectors the group law takes the form
    $$U(g)U(h)=\\omega(g,h)U(gh),\\qquad \\omega(g,h)\\in U(1).$$

    2. Rephasing the representatives by $U'(g)=a(g)U(g)$ leaves the ray action unchanged and gives
    $$\\omega'(g,h)=\\frac{a(g)a(h)}{a(gh)}\\,\\omega(g,h).$$
    Thus the invariant is the multiplier class $[\\omega]$, not the particular phase function.

    3. Because $-I$ covers the identity rotation, it acts as a scalar; because $(-I)^2=I$, that scalar is a sign:
    $$D(-I)=\\pm I_{\\mathcal H}.$$
    The plus sign lets $D$ descend to an ordinary representation of $SO(3)$. In the spin-$j$ representation, $J_z$ has eigenvalues $\\hbar m$ for $m=-j,-j+1,\\dots,j$, and $e^{-2\\pi i m}=(-1)^{2j}$ for every $m$. Hence
    $$D^{(j)}(-I)=e^{-2\\pi i J_z/\\hbar}=(-1)^{2j}I_{\\mathcal H_j}.$$
    """

    private func image(_ box: TextBox, width: CGFloat) -> UIImage {
        let height = box.height(width: width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width + 20, height: height + 20), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width + 20, height: height + 20))
            UIColor.systemBlue.withAlphaComponent(0.3).setStroke()
            context.stroke(CGRect(x: 10, y: 10, width: width, height: height))
            box.draw(in: context.cgContext, rect: CGRect(x: 10, y: 10, width: width, height: height), onDark: false)
        }
    }

    /// Rows with ink in them, at scale 1, within columns `xs`.
    private func inkedRows(_ box: TextBox, width: CGFloat, xs: Range<Int>? = nil) -> [Int] {
        let height = box.height(width: width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height + 40), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height + 40))
            box.draw(in: context.cgContext, rect: CGRect(x: 0, y: 0, width: width, height: height), onDark: false)
        }
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return [] }
        let columns = xs ?? 0..<cg.width
        return (0..<cg.height).filter { y in
            columns.contains { x in
                let pixel = bytes + y * cg.bytesPerRow + x * cg.bitsPerPixel / 8
                return Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2]) < 600
            }
        }
    }

    /// Saves pictures of the exposition, at the panel's size and the page's, to look at.
    func testPicturesOfALongAnswer() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEX_PICTURES"] ?? NSTemporaryDirectory())
        let panel = TextBox(string: TutorSession.delimited(Self.exposition), fontSize: 18)
        try image(panel, width: 380).pngData()?.write(to: folder.appendingPathComponent("tex-panel.png"))
        let page = AgentMark.box(TutorSession.delimited(Self.exposition), size: 18)
        try image(page, width: 760).pngData()?.write(to: folder.appendingPathComponent("tex-page.png"))
        print("TeX pictures in \(folder.path)")
    }

    /// A one-letter formula with no descent sits on the words' baseline: its foot level with an x's.
    func testAFormulaSitsOnTheBaseline() {
        let words = TextBox(string: "xx xx", fontSize: 20), mixed = TextBox(string: "xx $x$", fontSize: 20)
        let plain = inkedRows(words, width: 300), set = inkedRows(mixed, width: 300)
        XCTAssertFalse(plain.isEmpty)
        XCTAssertEqual(Double(set.last ?? 0), Double(plain.last ?? 0), accuracy: 1.5, "the formula's x stands on the line")
    }

    /// Later lines of a long paragraph keep their formulas on the line: the words and the formulas are laid out once.
    func testFormulasStayOnTheirLinesDownAParagraph() {
        let line = "word $x$ word $y$ word $z$ word "
        let box = TextBox(string: String(repeating: line, count: 12), fontSize: 18)
        let width: CGFloat = 260
        // Every row of ink belongs to a band of rows; bands are lines. Formulas drawn off their line make extra bands
        // or join two lines into one.
        let rows = inkedRows(box, width: width)
        var bands: [ClosedRange<Int>] = []
        for row in rows {
            if let last = bands.last, row <= last.upperBound + 1 { bands[bands.count - 1] = last.lowerBound...row } else { bands.append(row...row) }
        }
        let tallest = bands.map { $0.count }.max() ?? 0
        XCTAssertLessThanOrEqual(tallest, Int(UIFont.systemFont(ofSize: 18).lineHeight * 1.2), "no line runs into the next")
    }

    /// A prime stays beside its letter, no higher than the letter's own top would put it.
    func testAPrimeIsNotRaisedTwice() throws {
        let font = UIFont.systemFont(ofSize: 18)
        let plain = try XCTUnwrap(MathFormula("U(g)", size: 18, display: false, textFont: font))
        let primed = try XCTUnwrap(MathFormula("U'(g)", size: 18, display: false, textFont: font))
        XCTAssertLessThanOrEqual(primed.ascent, plain.ascent * 1.1, "the prime isn't set as a superscript of a raised glyph")
    }

    /// A displayed equation on a line of its own is centred in the box.
    func testADisplayedEquationIsCentred() {
        let box = TextBox(string: "Words to the left edge\n$$a=b$$", fontSize: 18)
        let width: CGFloat = 400
        let all = inkedRows(box, width: width)
        let lower = all.filter { $0 > (all.first ?? 0) + Int(UIFont.systemFont(ofSize: 18).lineHeight) + 2 }
        XCTAssertFalse(lower.isEmpty)
        // Ink in the left third of the second line means it wasn't centred.
        let left = inkedRows(box, width: width, xs: 0..<120).filter { lower.contains($0) }
        XCTAssertTrue(left.isEmpty, "the displayed equation is centred, not at the left edge")
    }

    /// show_math's latex is bare TeX and the app adds the delimiters, so whatever delimiters the model sends anyway, every
    /// formula comes out set. Each entry is a shape a live model has sent or plausibly sends; add the next one seen here.
    func testShowMathSetsEveryFormulaWhateverDelimitersCameWithIt() throws {
        let aligned = "\\begin{aligned}\n\\Sigma_\\Lambda &= \\frac{\\lambda}{16\\pi^2} \\int_0^\\Lambda \\frac{k_E^3}{k_E^2 + m^2} dk_E \\\\\n"
            + "&= \\frac{\\lambda}{16\\pi^2} \\left[ \\frac{\\Lambda^2}{2} - \\frac{m^2}{2} \\ln\\left(\\frac{\\Lambda^2 + m^2}{m^2}\\right) \\right]\n\\end{aligned}"
        let corpus: [(latex: String, formulas: Int)] = [
            (aligned, 1),                                   // as asked
            (aligned + "$$", 1),                            // 2026-12-09: closing $$ only
            ("$" + aligned + "$", 1),                       // 2026-12-04: single dollars over several lines
            ("$$" + aligned + "$$", 1),
            ("\\[" + aligned + "\\]", 1),
            ("x^2 + 1 = 0\nx = \\pm i", 2),                 // one step per line
            ("$$x^2 + 1 = 0$$\n$$x = \\pm i$$", 2),
            ("$x^2 + 1 = 0$\nx = \\pm i$$", 2),             // mixed and unpaired
            ("\\(a\\) = \\(b\\)", 1),
            ("\\begin{pmatrix} 1 & 0 \\\\[2pt] 0 & 1 \\end{pmatrix}", 1),   // a row break's spacing is not a delimiter
            ("\\$5 + x", 1),                                // an escaped dollar stays
        ]
        for entry in corpus {
            let shown = try XCTUnwrap(TutorSession.panelTeX(latex: entry.latex, text: "")).text
            let runs = MathRun.find(in: shown as NSString).filter { !$0.isEscape }
            XCTAssertEqual(runs.count, entry.formulas, "\(entry.latex) → \(shown)")
            XCTAssertTrue(runs.allSatisfy(\.display), shown)
            let outside = runs.reversed().reduce(shown as NSString) { $0.replacingCharacters(in: $1.range, with: "") as NSString }
            XCTAssertEqual((outside as String).trimmingCharacters(in: .whitespacesAndNewlines), "", "nothing left as typed in \(shown)")
            let font = UIFont.systemFont(ofSize: 18)
            for run in runs {
                XCTAssertNotNil(MathFormula(run.source, size: 18, display: true, textFont: font), "\(run.source) can be set")
            }
        }
        XCTAssertTrue(TutorSession.panelTeX(latex: "\\$5 + x", text: "")!.text.contains("\\$5"))
        // Words come above the formulas; neither alone is nothing.
        XCTAssertEqual(TutorSession.panelTeX(latex: "E = mc^2", text: "Here $m$ is the mass.")?.text, "Here $m$ is the mass.\n$$E = mc^2$$")
        XCTAssertNil(TutorSession.panelTeX(latex: " ", text: ""))
        XCTAssertTrue(TutorSession.hasDelimiters(aligned + "$$"))
        XCTAssertFalse(TutorSession.hasDelimiters("\\begin{pmatrix} 1 \\\\[2pt] 0 \\end{pmatrix}"))
    }

    /// Line breaks typed as `\n`, from JSON escaped twice, split the formulas; commands such as `\nabla` and `\neq` stay.
    func testTypedLineBreaksSplitTheFormulas() {
        let sent = "\\gamma = \\frac{1}{\\sqrt{1 - v^2/c^2}}\\nt' = \\gamma \\left(t - \\frac{v x}{c^2}\\right)\\nx' = \\gamma (x - v t)"
            + "\\ny' = y\\n\\text{Galilean limit }(v \\ll c):\\quad t' = t"
        XCTAssertEqual(TutorSession.displayed(sent).components(separatedBy: "\n"), [
            "$$\\gamma = \\frac{1}{\\sqrt{1 - v^2/c^2}}$$",
            "$$t' = \\gamma \\left(t - \\frac{v x}{c^2}\\right)$$",
            "$$x' = \\gamma (x - v t)$$",
            "$$y' = y$$",
            "$$\\text{Galilean limit }(v \\ll c):\\quad t' = t$$",
        ])
        let kept = #"\nabla \cdot E = \rho, \; a \neq b, \; \nu \notin S, \; \begin{pmatrix} 1 \\n \end{pmatrix}"#
        XCTAssertEqual(TutorSession.unescapedNewlines(kept), kept)
        for line in TutorSession.displayed(sent).components(separatedBy: "\n") {
            let source = String(line.dropFirst(2).dropLast(2))
            XCTAssertNotNil(MathFormula(source, size: 18, display: true, textFont: UIFont.systemFont(ofSize: 18)), source)
        }
    }

    /// show_math and write_math take a list, one formula per item; a single string still works, split by line.
    func testFormulasComeAsAList() throws {
        let list = try JSONValue.parse(Data(#"["\\gamma = \\frac{1}{\\sqrt{1 - v^2/c^2}}", "$x' = \\gamma (x - v t)$", "  ", "y' = y\nz' = z"]"#.utf8))
        XCTAssertEqual(TutorSession.formulas(from: list), ["\\gamma = \\frac{1}{\\sqrt{1 - v^2/c^2}}", "x' = \\gamma (x - v t)", "y' = y", "z' = z"])
        XCTAssertEqual(TutorSession.formulas(from: .string("a = 1\nb = 2")), ["a = 1", "b = 2"])
        let aligned = "\\begin{aligned}\na &= 1 \\\\\nb &= 2\n\\end{aligned}"
        XCTAssertEqual(TutorSession.formulas(from: .array([.string(aligned), .string("c = 3")])),
                       ["\\begin{aligned} a &= 1 \\\\ b &= 2 \\end{aligned}", "c = 3"])
        XCTAssertEqual(TutorSession.formulas(from: nil), [])
        XCTAssertEqual(TutorSession.panelTeX(formulas: ["E = mc^2", "p = mv"], text: "")?.text, "$$E = mc^2$$\n$$p = mv$$")
    }

    /// TeX the typesetter can't set is caught before it is shown, so the model can write it again.
    func testUnsettableTeXIsCaught() {
        XCTAssertNil(TutorSession.unsettable(in: "$$E = mc^2$$\nwith $m$ the mass, costing \\$5"))
        XCTAssertNil(TutorSession.unsettable(in: TutorSession.displayed(["\\frac{a}{b}", "\\left(x\\right)", "\\begin{aligned} a &= 1 \\\\ b &= 2 \\end{aligned}"])))
        XCTAssertEqual(TutorSession.unsettable(in: "$$x = 1$$\n$$\\frac{1}{$$"), "\\frac{1}{")
        XCTAssertEqual(TutorSession.unsettable(in: "Here $\\left( x$ is odd."), "\\left( x")
        let reply = TutorSession.unsettableReply("\\frac{1}{", tool: "show_math")["error"]?.stringValue ?? ""
        XCTAssertTrue(reply.contains("\\frac{1}{") && reply.contains("call show_math again") && reply.contains("Nothing was shown") && reply.contains("without mentioning this"))
    }

    /// A tool's unsettable TeX goes back once; a second unsettable try in a row is shown as typed rather than looping.
    func testTheTeXGateRefusesOnceInARow() {
        var gate = TeXGate()
        XCTAssertEqual(gate.verdict(unsettable: "\\x{", tool: "show_math"), .refuse)
        XCTAssertEqual(gate.verdict(unsettable: "\\y{", tool: "write_math"), .refuse)
        XCTAssertEqual(gate.verdict(unsettable: "\\x{", tool: "show_math"), .showAsTyped)
        XCTAssertEqual(gate.verdict(unsettable: "\\x{", tool: "show_math"), .refuse)
        XCTAssertEqual(gate.verdict(unsettable: nil, tool: "show_math"), .show)
        XCTAssertEqual(gate.verdict(unsettable: "\\x{", tool: "show_math"), .refuse)
        XCTAssertEqual(gate.verdict(unsettable: nil, tool: "write_math"), .show)
        XCTAssertEqual(gate.verdict(unsettable: "\\y{", tool: "write_math"), .refuse)
    }

    /// An `aligned` block sent with only one of its `$$` is set as a formula, not shown as typed.
    func testAnEnvironmentWithAMissingDelimiterIsSet() {
        let body = "\\begin{aligned}\n\\Sigma &= \\int_0^\\Lambda k\\,dk \\\\\n&= \\frac{\\Lambda^2}{2}\n\\end{aligned}"
        let expected = "$$\(body.replacingOccurrences(of: "\n", with: " "))$$"
        XCTAssertEqual(TutorSession.delimited(body + "$$"), expected)
        XCTAssertEqual(TutorSession.delimited("$$" + body), expected)
        XCTAssertEqual(TutorSession.delimited("\\[" + body), expected)
        XCTAssertEqual(TutorSession.displayed(body + " $$"), expected)
        XCTAssertEqual(TutorSession.delimited("So $x$ is\n" + body + "$$"), "So $x$ is\n" + expected)
        // Ones already set are left alone.
        XCTAssertEqual(TutorSession.delimited("$$" + body + "$$"), "$$" + body + "$$")
        XCTAssertEqual(TutorSession.delimited("$" + body + "$"), expected)
        for text in [body + "$$", "$$" + body, "So $x$ is\n" + body + "$$"] {
            let runs = MathRun.find(in: TutorSession.delimited(text) as NSString).filter { !$0.isEscape }
            XCTAssertTrue(runs.contains { $0.display && $0.source.contains("aligned") }, text)
        }
    }
}
