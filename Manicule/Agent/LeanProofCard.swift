import SwiftUI

/// A proof Lean checked, in the assistant's panel, as an outline that unfolds: the key idea, then one line per step saying
/// what it establishes. A step opens to its explanation, and that to the Lean that checks it, so a long proof takes a few
/// lines until the reader wants more.
struct LeanProofCard: View {
    let claim: String
    let proof: LeanProof
    @State private var open: Set<Int> = []
    @State private var leanShown: Set<Int> = []

    private let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x3) {
            header
            if !proof.idea.isEmpty {
                TeXText(text: proof.idea, size: 18)
                    .accessibilityLabel(Text("The idea: \(proof.idea)"))
            }
            VStack(alignment: .leading, spacing: Space.x1) {
                ForEach(Array(proof.steps.enumerated()), id: \.offset) { index, step in
                    stepRow(index, step)
                }
            }
            if !proof.statement.isEmpty {
                Text("Lean checked: \(proof.statement)")
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.x3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ink.opacity(0.04), in: shape)
        .overlay(shape.stroke(Color.hairline))
        .contextMenu {
            Button { UIPasteboard.general.string = TutorSession.provenText(claim: claim, proof: proof) } label: {
                Label("Copy Proof", systemImage: "doc.on.doc")
            }
            Button { UIPasteboard.general.string = proof.lean } label: { Label("Copy Lean", systemImage: "chevron.left.forwardslash.chevron.right") }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.x2) {
            Image(systemName: "checkmark.seal")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            TeXText(text: String(localized: "Proof that \(claim)"), size: 15)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Proof checked in Lean: \(claim)"))
    }

    @ViewBuilder
    private func stepRow(_ index: Int, _ step: LeanProof.Step) -> some View {
        let isOpen = open.contains(index)
        VStack(alignment: .leading, spacing: Space.x2) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { toggle(index, in: &open) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Space.x2) {
                    Text("\(index + 1).")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(Color.textSecondary)
                    TeXText(text: step.title, size: 16)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.textSecondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Step \(index + 1): \(step.title)"))
            .accessibilityHint(Text(isOpen ? "Hides the step" : "Shows the step"))
            if isOpen {
                VStack(alignment: .leading, spacing: Space.x2) {
                    TeXText(text: step.tex, size: 16)
                    if !step.formal.isEmpty {
                        VStack(alignment: .leading, spacing: Space.x1) {
                            Text("Formally")
                                .font(.caption)
                                .foregroundStyle(Color.textSecondary)
                            TeXText(text: step.formal, size: 16)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let lemma = step.lemma, let source = proof.source(of: lemma) {
                        Button(leanShown.contains(index) ? "Hide the Lean" : "Show the Lean") {
                            withAnimation(.snappy(duration: 0.2)) { toggle(index, in: &leanShown) }
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        if leanShown.contains(index) {
                            Text(source)
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.ink)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(Space.x2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                .padding(.leading, Space.x5)
            }
        }
    }

    private func toggle(_ index: Int, in set: inout Set<Int>) {
        if set.contains(index) { set.remove(index) } else { set.insert(index) }
    }
}
