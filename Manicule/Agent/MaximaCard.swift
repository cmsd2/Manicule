import Charts
import SwiftUI

/// A calculation Maxima did, as the panel shows it: what was asked, what came back, and any plot.
struct MaximaShown: Equatable {
    /// The Maxima the assistant ran, as it wrote it.
    var code: String
    /// The result as TeX the panel's typesetter can set; nil when it can't, and `text` is shown instead.
    var tex: String?
    /// The result in Maxima's own one-line form.
    var text: String
    /// What the calculation printed along the way, when that differs from its result.
    var output: String?
    var plot: MaximaPlot?

    init(code: String, result: MaximaResult) {
        self.code = code
        text = result.text
        tex = result.latex.flatMap(MaximaTeX.panel)
        output = result.output.flatMap { $0.isEmpty ? nil : $0 }
        plot = result.plot.flatMap(MaximaPlot.init)
    }

    /// For transcripts and copying: the calculation and its result in plain text.
    var transcript: String {
        var parts = ["Computed in Maxima: \(code)"]
        if !text.isEmpty { parts.append("= \(text)") }
        if let output { parts.append(output) }
        if plot != nil { parts.append("(a plot)") }
        return parts.joined(separator: "\n")
    }
}

/// A plot from ax-plots, read from its Plotly figure: lines and points, which is what ax_draw2d draws.
struct MaximaPlot: Equatable {
    struct Trace: Equatable, Identifiable {
        let id: Int
        let name: String
        let points: [CGPoint]
        let markers: Bool
    }

    var title: String?
    var xTitle: String?
    var yTitle: String?
    var traces: [Trace]

    /// Nil for a plot this can't draw, such as gnuplot's SVG from plot2d or a Plotly figure with no x-y traces.
    init?(_ plot: JSONValue) {
        guard let figure = plot["plotly"] else { return nil }
        func title(_ value: JSONValue?) -> String? {
            (value?["text"]?.stringValue ?? value?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        }
        let layout = figure["layout"]
        self.title = title(layout?["title"])
        xTitle = title(layout?["xaxis"]?["title"])
        yTitle = title(layout?["yaxis"]?["title"])
        traces = (figure["data"]?.arrayValue ?? []).enumerated().compactMap { index, trace in
            guard let xs = trace["x"]?.arrayValue?.map(\.doubleValue), let ys = trace["y"]?.arrayValue?.map(\.doubleValue) else { return nil }
            let points = zip(xs, ys).compactMap { x, y -> CGPoint? in
                guard let x, let y, x.isFinite, y.isFinite else { return nil }
                return CGPoint(x: x, y: y)
            }
            guard !points.isEmpty else { return nil }
            let mode = trace["mode"]?.stringValue ?? "lines"
            return Trace(id: index, name: trace["name"]?.stringValue ?? "", points: points, markers: !mode.contains("lines"))
        }
        guard !traces.isEmpty else { return nil }
    }
}

/// Maxima's TeX turned into TeX the panel's typesetter sets: `{a \over b}` becomes `\frac{a}{b}`, Maxima's plain-TeX
/// matrices become `pmatrix`, and `{\it x}` becomes `\mathit{x}`. Nil when the result still can't be set.
enum MaximaTeX {
    static func panel(_ latex: String) -> String? {
        let converted = converted(latex)
        guard !converted.isEmpty, width(of: converted, size: 17) != nil else { return nil }
        return converted
    }

    /// How wide a formula is set as a display beside text of `size`, as the panel sets it; nil when it can't be set.
    static func width(of tex: String, size: CGFloat) -> CGFloat? {
        let font = UIFont.systemFont(ofSize: size) as CTFont
        return MathFormula(tex, size: MathFormula.size(beside: font), display: true, textFont: font)?.width
    }

    /// A long result in lines no wider than `width`, broken before a + or − or = at its top level, or after a comma in a
    /// list such as solve's. A piece too wide on its own stays whole, and the panel fits it by setting it smaller.
    static func lines(_ tex: String, width: CGFloat, size: CGFloat) -> [String] {
        guard let whole = Self.width(of: tex, size: size), whole > width else { return [tex] }
        var (pieces, list) = self.pieces(tex)
        guard pieces.count > 1 else { return [tex] }
        if list {
            pieces[0] = "[" + pieces[0]
            pieces[pieces.count - 1] += "]"
        }
        var lines: [String] = [], current = pieces[0]
        for piece in pieces.dropFirst() {
            let joined = current + piece
            if let fits = Self.width(of: joined, size: size), fits <= width {
                current = joined
            } else {
                lines.append(current)
                current = (list ? "" : "\\quad ") + piece.trimmingCharacters(in: .whitespaces)
            }
        }
        lines.append(current)
        return lines
    }

    /// Where a formula can break: the text between break points, and whether it was a bracketed list, now unbracketed.
    static func pieces(_ tex: String) -> (pieces: [String], list: Bool) {
        var body = tex.trimmingCharacters(in: .whitespaces)
        let list = body.hasPrefix(#"\left["#) && body.hasSuffix(#"\right]"#)
        if list { body = String(body.dropFirst(6).dropLast(7)) }
        let chars = Array(body)
        var pieces: [String] = [], start = 0, depth = 0, index = 0
        func at(_ word: String) -> Bool {
            let word = Array(word)
            return index + word.count <= chars.count && Array(chars[index..<(index + word.count)]) == word
        }
        while index < chars.count {
            if at(#"\left"#) { depth += 1; index += 5; continue }
            if at(#"\right"#) { depth -= 1; index += 6; continue }
            let char = chars[index]
            if char == "\\", index + 1 < chars.count { index += 2; continue }
            if char == "{" { depth += 1 } else if char == "}" { depth -= 1 }
            if depth == 0 {
                if list, char == "," {
                    pieces.append(String(chars[start...index]))
                    start = index + 1
                } else if !list, "+-=".contains(char), index > start {
                    // A sign that follows another operator, or opens the formula, is a minus sign, not a place to break.
                    let before = chars[..<index].last { !$0.isWhitespace }
                    if let before, !"+-=({[^_,".contains(before) {
                        pieces.append(String(chars[start..<index]))
                        start = index
                    }
                }
            }
            index += 1
        }
        pieces.append(String(chars[start...]))
        return (pieces.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }, list)
    }

    static func converted(_ latex: String) -> String {
        var tex = latex
        tex = tex.replacingOccurrences(of: #"\ifx\endpmatrix\undefined\pmatrix{\else\begin{pmatrix}\fi"#, with: #"\begin{pmatrix}"#)
        tex = tex.replacingOccurrences(of: #"\ifx\endpmatrix\undefined}\else\end{pmatrix}\fi"#, with: #"\end{pmatrix}"#)
        tex = tex.replacingOccurrences(of: #"\cr"#, with: #"\\"#)
        tex = tex.replacingOccurrences(of: #"\\\\\s*\\end\{pmatrix\}"#, with: #"\\end{pmatrix}"#, options: .regularExpression)
        tex = tex.replacingOccurrences(of: #"\{\\it ([^{}]*)\}"#, with: #"\\mathit{$1}"#, options: .regularExpression)
        tex = tex.replacingOccurrences(of: #"\{\\rm ([^{}]*)\}"#, with: #"\\mathrm{$1}"#, options: .regularExpression)
        tex = fractions(tex)
        return tex.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Each `\over` turned into `\frac`, innermost first: the group around it splits at it into numerator and denominator.
    private static func fractions(_ tex: String) -> String {
        var chars = Array(tex)
        let over = Array(#"\over"#)
        while let at = chars.indices.first(where: { index in
            index + over.count <= chars.count && Array(chars[index..<(index + over.count)]) == over
                && (index + over.count == chars.count || !chars[index + over.count].isLetter)
        }) {
            // The brace that opens the group holding \over, and the one that closes it.
            var depth = 0, open: Int?
            for index in stride(from: at - 1, through: 0, by: -1) {
                if chars[index] == "}" { depth += 1 } else if chars[index] == "{" {
                    if depth == 0 { open = index; break }
                    depth -= 1
                }
            }
            depth = 0
            var close: Int?
            for index in (at + over.count)..<chars.count {
                if chars[index] == "{" { depth += 1 } else if chars[index] == "}" {
                    if depth == 0 { close = index; break }
                    depth -= 1
                }
            }
            guard let open, let close else { break }
            let numerator = unwrapped(String(chars[(open + 1)..<at]))
            let denominator = unwrapped(String(chars[(at + over.count)..<close]))
            chars.replaceSubrange(open...close, with: Array(#"\frac{\#(numerator)}{\#(denominator)}"#))
        }
        return String(chars)
    }

    /// A part that is one braced group, without its braces: Maxima writes `{{1}\over{3}}`.
    private static func unwrapped(_ part: String) -> String {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return trimmed }
        var depth = 0
        for (index, char) in trimmed.enumerated() {
            if char == "{" { depth += 1 } else if char == "}" { depth -= 1 }
            // The first brace closes before the end: two groups, such as {a}{b}, stay as they are.
            if depth == 0, index < trimmed.count - 1 { return trimmed }
        }
        return String(trimmed.dropFirst().dropLast())
    }
}

/// A calculation in the panel: the Maxima that was run, small, then its result typeset, and the plot if there is one.
struct MaximaCard: View {
    let shown: MaximaShown

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x2) {
            Label("Computed in Maxima", systemImage: "function")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.textSecondary)
            Text(shown.code)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Color.textSecondary)
                .textSelection(.enabled)
            if let tex = shown.tex {
                MaximaFormula(tex: tex)
            } else if !shown.text.isEmpty {
                Text(shown.text)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.ink)
                    .textSelection(.enabled)
            }
            if let output = shown.output {
                Text(output)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Color.textSecondary)
            }
            if let plot = shown.plot { MaximaPlotView(plot: plot) }
        }
        .padding(Space.x3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.hairline))
        .contextMenu {
            Button { UIPasteboard.general.string = shown.code } label: { Label("Copy the Maxima", systemImage: "doc.on.doc") }
            Button { UIPasteboard.general.string = shown.text } label: { Label("Copy the Result", systemImage: "doc.on.doc") }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A result set as displayed maths, in as many lines as the panel's width needs.
struct MaximaFormula: View {
    let tex: String
    var size: CGFloat = 18
    @State private var width: CGFloat = 0

    var body: some View {
        // A display leaves room beside it for a full stop, so the lines are measured a little short of the width.
        let room = max(width - size * 1.5, 120)
        TeXText(text: MaximaTeX.lines(tex, width: width > 0 ? room : .infinity, size: size).map { "$$\($0)$$" }.joined(separator: "\n"), size: size)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

struct MaximaPlotView: View {
    let plot: MaximaPlot

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x1) {
            if let title = plot.title {
                Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Color.ink)
            }
            Chart(points) { point in
                mark(point)
            }
            .chartXAxisLabel(plot.xTitle ?? "")
            .chartYAxisLabel(plot.yTitle ?? "")
            .chartLegend(plot.traces.count > 1 ? .visible : .hidden)
            .frame(height: 220)
            .accessibilityLabel(Text("A plot of \(plot.traces.map(label).joined(separator: ", "))"))
        }
    }

    private struct Plotted: Identifiable {
        let id: Int
        let series: String
        let x: Double
        let y: Double
        let markers: Bool
    }

    /// Every point of every trace, each with its series, for one Chart.
    private var points: [Plotted] {
        var all: [Plotted] = []
        for trace in plot.traces {
            let series = label(trace)
            for point in trace.points {
                all.append(Plotted(id: all.count, series: series, x: point.x, y: point.y, markers: trace.markers))
            }
        }
        return all
    }

    @ChartContentBuilder
    private func mark(_ point: Plotted) -> some ChartContent {
        if point.markers {
            PointMark(x: .value("x", point.x), y: .value("y", point.y))
                .foregroundStyle(by: .value("Series", point.series))
                .symbolSize(20)
        } else {
            LineMark(x: .value("x", point.x), y: .value("y", point.y), series: .value("Series", point.series))
                .foregroundStyle(by: .value("Series", point.series))
        }
    }

    private func label(_ trace: MaximaPlot.Trace) -> String {
        trace.name.isEmpty ? String(localized: "Series \(trace.id + 1)") : trace.name
    }
}
