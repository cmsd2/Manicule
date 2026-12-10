import SwiftUI

/// Where the assistant's panel sits: floating over the page, or in a column of its own beside it.
enum AssistantDock: String, CaseIterable {
    case floating, leading, trailing

    static let key = "assistant.panel.dock"
    /// The share of the editor's width the column takes, between the page and it.
    static let shareKey = "assistant.panel.dockShare"
    /// Narrowest the column gets, wide enough for the row of session controls, and narrowest the page beside it gets.
    static let minWidth: CGFloat = 390
    static let minPageWidth: CGFloat = 360
    /// The editor needs this much width before the panel can stand beside the page; narrower, it floats.
    static let minRoom: CGFloat = minWidth + minPageWidth

    var isDocked: Bool { self != .floating }
}

/// The assistant's panel, floating over the page: the conversation, with the maths it shows set as formulas, and its controls.
/// Dragged by its title bar, resized by its top left or bottom right corner, folded down to a strip; it stays inside the frame; where it was and how big stay for next time.
struct AssistantPanel: View {
    @Bindable var tutor: TutorSession
    let layer: AgentLayer
    /// The room it may float in, and the edges kept clear for the tool tray.
    let area: CGSize
    let clear: EdgeInsets
    /// In a column beside the page, filling it: not moved, resized or folded here; the divider beside it sets its width.
    var docked = false

    /// Its top left corner as a share of the room; below zero means not placed yet (it then starts low and centred).
    @AppStorage("assistant.panel.left") private var left = -1.0
    @AppStorage("assistant.panel.top") private var top = -1.0
    @AppStorage("assistant.panel.width") private var storedWidth = 460.0
    @AppStorage("assistant.panel.height") private var storedHeight = 360.0
    @AppStorage("assistant.panel.folded") private var folded = false
    @AppStorage(AssistantDock.key) private var dock = AssistantDock.floating
    /// What a drag is doing to it, and how far it has gone.
    @State private var drag: (kind: DragKind, by: CGSize)?
    @State private var showsSettings = false
    /// Whether the conversation keeps the newest line in view. Scrolling up to read stops it, until the user scrolls
    /// back down or speaks again; otherwise each new word or progress update would pull them back down.
    @State private var followsLatest = true
    @State private var atLatest = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum DragKind { case move, bottomRight, topLeft }

    /// Wide enough for the session's row of controls.
    private static let minSize = CGSize(width: 390, height: 240)
    private static let headerHeight: CGFloat = 52

    var body: some View {
        if docked { dockedBody } else { floatingBody }
    }

    /// The panel as a column beside the page, from the bar down to the screen's bottom edge.
    private var dockedBody: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.surface.ignoresSafeArea(.container, edges: .bottom))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Assistant"))
            .accessibilityIdentifier("assistant.panel")
    }

    private var floatingBody: some View {
        let rect = liveRect
        return content
        .frame(width: rect.width, height: rect.height, alignment: .top)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.hairline))
        .overlay(alignment: .bottomTrailing) { if !folded { grip(.bottomRight) } }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
        .position(x: rect.midX, y: rect.midY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Assistant"))
        .accessibilityIdentifier("assistant.panel")
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            if docked || !folded {
                Divider()
                controls
                if let focus = tutor.focus {
                    focusRow(focus)
                }
                Divider()
                conversation
                if !layer.isEmpty {
                    Divider()
                    marksRow
                }
            }
        }
    }

    // MARK: Size and place

    /// The room it lives in: the whole frame, less the tool tray's edge. It never goes past it, moved or resized.
    private var bounds: CGRect {
        CGRect(x: clear.leading, y: clear.top, width: max(area.width - clear.leading - clear.trailing, Self.minSize.width),
               height: max(area.height - clear.top - clear.bottom, Self.headerHeight))
    }

    /// Where it rests between drags, unfolded size, kept inside the room. Not placed yet, it starts at the bottom, centred.
    private var restingRect: CGRect {
        let room = bounds
        let width = min(max(storedWidth, Self.minSize.width), room.width)
        let height = min(max(storedHeight, Self.minSize.height), room.height)
        let x = left < 0 ? room.midX - width / 2 : left * area.width
        let y = top < 0 ? room.maxY - height : top * area.height
        return CGRect(x: min(max(x, room.minX), room.maxX - width), y: min(max(y, room.minY), room.maxY - height), width: width, height: height)
    }

    /// Where it is now, with a drag under way. Moving slides it inside the room; each corner grip changes the size while the
    /// opposite corner stays put, and stops where the panel meets the room's edge.
    private var liveRect: CGRect {
        let room = bounds, rest = restingRect
        var rect = rest
        if let drag {
            let d = drag.by
            switch drag.kind {
            case .move:
                rect.origin = CGPoint(x: rest.minX + d.width, y: rest.minY + d.height)
            case .bottomRight:
                rect.size = CGSize(width: min(max(rest.width + d.width, Self.minSize.width), room.maxX - rest.minX),
                                   height: min(max(rest.height + d.height, Self.minSize.height), room.maxY - rest.minY))
            case .topLeft:
                let x = min(max(rest.minX + d.width, room.minX), rest.maxX - Self.minSize.width)
                let y = folded ? rest.minY : min(max(rest.minY + d.height, room.minY), rest.maxY - Self.minSize.height)
                rect = CGRect(x: x, y: y, width: rest.maxX - x, height: rest.maxY - y)
            }
        }
        if folded { rect.size.height = Self.headerHeight }
        rect.origin.x = min(max(rect.minX, room.minX), room.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, room.minY), room.maxY - rect.height)
        return rect
    }

    private func commit() {
        let rect = liveRect
        storedWidth = rect.width
        if !folded { storedHeight = rect.height }
        left = area.width > 0 ? rect.minX / area.width : 0.2
        top = area.height > 0 ? rect.minY / area.height : 0.5
        drag = nil
    }

    private func dragGesture(_ kind: DragKind) -> some Gesture {
        DragGesture(minimumDistance: kind == .move ? 3 : 1, coordinateSpace: .global)
            .onChanged { drag = (kind, $0.translation) }
            .onEnded { _ in commit() }
    }

    /// A corner to drag to resize: the bottom right one, or the top left one, so a panel pushed into a corner can grow out of it.
    private func grip(_ kind: DragKind) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.textSecondary)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
            .highPriorityGesture(dragGesture(kind))
            .accessibilityLabel(Text(kind == .topLeft ? "Resize from the Top Left" : "Resize"))
            .accessibilityHint(Text("Drag to make the panel bigger or smaller."))
    }

    // MARK: Header and controls

    private var header: some View {
        HStack(spacing: Space.x2) {
            if !docked {
                grip(.topLeft)
                    .padding(.leading, -Space.x2)
            }
            status
            Spacer(minLength: Space.x2)
            if folded, !docked {
                if tutor.isActive {
                    iconButton("stop.fill", label: "End Session", tint: .white, fill: Color(uiColor: AgentMark.ink)) { tutor.stop() }
                } else {
                    iconButton("play.fill", label: "Start Session") { Task { await tutor.start() } }
                }
            }
            iconButton("gearshape", label: "Assistant Settings") { showsSettings = true }
                .accessibilityIdentifier("assistant.settings")
                .popover(isPresented: $showsSettings) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.x4) { TutorSettingsSection() }
                            .padding(Space.x4)
                    }
                    .frame(idealWidth: 420, idealHeight: 560)
                    .presentationCompactAdaptation(.sheet)
                }
            layoutMenu
            if !docked {
                iconButton(folded ? "chevron.up" : "chevron.down", label: folded ? "Expand" : "Fold") {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { folded.toggle() }
                }
            }
            iconButton("xmark", label: tutor.isActive ? "End Session and Close" : "Close") { tutor.closePanel() }
                .accessibilityIdentifier("assistant.close")
        }
        .padding(.horizontal, Space.x3)
        .frame(height: Self.headerHeight)
        .contentShape(Rectangle())
        .gesture(dragGesture(.move), isEnabled: !docked)
        .accessibilityAction(named: Text("Move to the Top")) { if !docked { top = 0 } }
        .accessibilityAction(named: Text("Move to the Bottom")) { if !docked { top = 1 } }
    }

    /// Floating over the page, or beside it on the left or the right.
    private var layoutMenu: some View {
        Menu {
            Picker(selection: Binding(get: { dock }, set: { new in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { dock = new }
            })) {
                Label("Floating", systemImage: "macwindow.on.rectangle").tag(AssistantDock.floating)
                Label("Beside the Page, on the Left", systemImage: "rectangle.lefthalf.inset.filled").tag(AssistantDock.leading)
                Label("Beside the Page, on the Right", systemImage: "rectangle.righthalf.inset.filled").tag(AssistantDock.trailing)
            } label: {
                Text("Layout")
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: dock == .trailing ? "rectangle.righthalf.inset.filled"
                  : dock == .leading ? "rectangle.lefthalf.inset.filled" : "rectangle.split.2x1")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(docked ? Color(uiColor: AgentMark.ink) : Color.ink)
                .frame(width: 36, height: 36)
                .background(Color.ink.opacity(docked ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .help(Text("Layout"))
        .accessibilityLabel(Text("Assistant Layout"))
        .accessibilityIdentifier("assistant.layout")
    }

    /// Starting and ending, and what the assistant gets to see and hear.
    private var controls: some View {
        HStack(spacing: Space.x2) {
            if tutor.isActive {
                Button { tutor.stop() } label: { Label("End", systemImage: "stop.fill").fixedSize() }
                    .buttonStyle(.manicule(.destructive, compact: true))
                    .accessibilityLabel(Text("End Session"))
                    .accessibilityIdentifier("tutor.end")
                iconButton(tutor.isMuted ? "mic.slash.fill" : "mic.fill", label: tutor.isMuted ? "Unmute" : "Mute",
                           on: tutor.isMuted) { tutor.isMuted.toggle() }
                iconButton("eye", label: "Show the Page") { tutor.lookNow() }
                iconButton(tutor.watchesWriting ? "pencil.and.scribble" : "pencil.slash",
                           label: tutor.watchesWriting ? "Stop Following My Writing" : "Follow My Writing",
                           on: tutor.watchesWriting) { tutor.watchesWriting.toggle() }
                iconButton("rectangle.stack", label: "Show All Pages", on: tutor.isShowingAllPages) { tutor.lookAtAllPages() }
                    .disabled(tutor.isShowingAllPages)
                    .accessibilityIdentifier("assistant.showAllPages")
            } else {
                Button { Task { await tutor.start() } } label: {
                    Label(tutor.state == .connecting ? "Connecting…" : (tutor.canResume ? "Continue" : "Start Session"),
                          systemImage: "play.fill").fixedSize()
                }
                .buttonStyle(.manicule(.primary, compact: true))
                .disabled(tutor.state == .connecting)
                .accessibilityHint(tutor.canResume ? Text("Picks up the last conversation where it left off.") : Text(""))
                .accessibilityIdentifier("tutor.start")
                if !tutor.lines.isEmpty, tutor.state != .connecting {
                    Button { tutor.newConversation() } label: { Label("New", systemImage: "square.and.pencil").fixedSize() }
                        .buttonStyle(.manicule(.secondary, compact: true))
                        .help(Text("New Conversation"))
                        .accessibilityLabel(Text("New Conversation"))
                }
            }
            Spacer(minLength: 0)
            iconButton("brain", label: tutor.thinksHarder ? "Stop Thinking Harder" : "Think Harder", on: tutor.thinksHarder) {
                tutor.setThinksHarder(!tutor.thinksHarder)
            }
            .accessibilityIdentifier("assistant.thinkHarder")
            iconButton("rectangle.dashed", label: tutor.isSelectingArea ? "Cancel Selecting an Area" : "Select an Area",
                       on: tutor.isSelectingArea) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.15)) { tutor.isSelectingArea.toggle() }
            }
            .accessibilityIdentifier("assistant.selectArea")
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, Space.x3)
        .padding(.vertical, Space.x2)
    }

    /// The boxed area, small, with a way to let go of it.
    private func focusRow(_ focus: TutorSession.Focus) -> some View {
        HStack(spacing: Space.x3) {
            Group {
                if let image = focus.thumbnail {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Color.ink.opacity(0.06)
                }
            }
            .frame(maxWidth: 96, maxHeight: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.hairline))
            .accessibilityHidden(true)
            Text("New pictures show only this area.")
                .font(.footnote)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            iconButton("xmark.circle", label: "Clear the Area") { tutor.clearArea() }
        }
        .padding(.horizontal, Space.x3)
        .padding(.bottom, Space.x2)
    }

    private var status: some View {
        HStack(spacing: Space.x2) {
            Group {
                if busy && !reduceMotion {
                    // Breathes while the assistant owes a reply, so a quiet wait doesn't look like nothing is happening.
                    dot.phaseAnimator([1.0, 0.3]) { dot, fade in dot.opacity(fade) } animation: { _ in .easeInOut(duration: 0.7) }
                } else {
                    dot
                }
            }
            .frame(width: 20, height: 20)
            Text(statusText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.ink)
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private var dot: some View {
        Circle()
            .fill(dotColor)
            .frame(width: 10, height: 10)
            .scaleEffect(hearing ? 1 + CGFloat(tutor.micLevel) * 0.9 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: tutor.micLevel)
    }

    /// The dot grows with the voice it hears, so the user can see the microphone works.
    private var hearing: Bool { tutor.state == .listening && !tutor.isMuted && tutor.work == .none }

    /// Thinking or carrying out tools: the assistant owes a reply. Only shown while it isn't speaking.
    private var busy: Bool { tutor.state == .listening && tutor.work != .none }

    private var statusText: LocalizedStringKey {
        switch tutor.state {
        case .off: "Assistant"
        case .connecting: "Connecting…"
        case .listening where tutor.work == .thinking: "Thinking…"
        case .listening where tutor.work == .acting: "Working on the page…"
        case .listening where tutor.work == .deliberating: "Thinking harder…"
        case .listening: tutor.isMuted ? "Muted" : "Listening"
        case .speaking: "Speaking"
        case .failed: "Stopped"
        }
    }

    private var dotColor: Color {
        switch tutor.state {
        case .listening where tutor.work != .none: Color(uiColor: AgentMark.ink)
        case .listening: tutor.isMuted ? .gray : .green
        case .speaking: Color(uiColor: AgentMark.ink)
        case .connecting: .orange
        case .off, .failed: .gray
        }
    }

    private func iconButton(_ symbol: String, label: LocalizedStringKey, on: Bool = false, tint: Color? = nil, fill: Color? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint ?? (on ? Color(uiColor: AgentMark.ink) : Color.ink))
                .frame(width: 36, height: 36)
                .background(fill ?? Color.ink.opacity(on ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(label))
        .accessibilityLabel(Text(label))
    }

    // MARK: Conversation

    private var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.x3) {
                    if tutor.lines.isEmpty, !isFailed {
                        Text(tutor.isActive ? "Ask about your page. Results and working show up here."
                                            : "Start a session to talk about the page. To ask about one part of it, select an area with the dashed box. You can drag the red marks the assistant leaves to move them.")
                            .font(.callout)
                            .foregroundStyle(Color.textSecondary)
                    }
                    ForEach(tutor.lines) { line in
                        entry(line).id(line.id)
                    }
                    if let notice = tutor.notice {
                        Label(notice, systemImage: "eye")
                            .font(.footnote)
                            .foregroundStyle(Color.textSecondary)
                    }
                    if case .failed(let message) = tutor.state {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(Color.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(Space.x4)
                .padding(.bottom, Space.x4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 32
            } action: { _, isAtLatest in
                atLatest = isAtLatest
            }
            // Only the reader's own scrolling decides: content growing below doesn't change the scroll phase.
            .onScrollPhaseChange { _, phase in
                if phase == .idle { followsLatest = atLatest }
            }
            .onChange(of: tutor.lines.last?.text) {
                if followsLatest { reader.scrollTo(Self.bottom, anchor: .bottom) }
            }
            .onChange(of: tutor.lines.count) {
                if tutor.lines.last?.speaker == .student { followsLatest = true }
                if followsLatest { reader.scrollTo(Self.bottom, anchor: .bottom) }
            }
            .onAppear { reader.scrollTo(Self.bottom, anchor: .bottom) }
        }
    }

    private static let bottom = "assistant.bottom"

    private var isFailed: Bool {
        if case .failed = tutor.state { return true }
        return false
    }

    @ViewBuilder
    private func entry(_ line: TutorSession.Line) -> some View {
        switch line.speaker {
        case .student:
            Text(line.text)
                .font(.callout)
                .foregroundStyle(Color.textSecondary)
                .padding(.horizontal, Space.x3)
                .padding(.vertical, Space.x2)
                .background(Color.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .textSelection(.enabled)
                .accessibilityLabel(Text("You said: \(line.text)"))
        case .tutor:
            let said = TutorSession.spoken(line.text)
            if said.contains("$") {
                // Gemini's transcript of what it says can carry the TeX it read out; set it as formulas.
                TeXText(text: said, size: 17)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(said)
                    .font(.body)
                    .foregroundStyle(Color.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        case .shown:
            if let computed = line.computed {
                MaximaCard(shown: computed)
            } else if let proof = line.proof {
                LeanProofCard(claim: line.claim, proof: proof)
            } else {
                TeXText(text: line.text, size: 18)
                    .padding(Space.x3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.hairline))
                    .contextMenu {
                        Button { UIPasteboard.general.string = line.text } label: { Label("Copy TeX", systemImage: "doc.on.doc") }
                    }
                    .accessibilityLabel(Text(line.text))
            }
        case .note:
            Text(line.text)
                .font(.footnote.italic())
                .foregroundStyle(Color.textSecondary)
        }
    }

    // MARK: Marks

    private var marksRow: some View {
        HStack(spacing: Space.x2) {
            Text("Red marks on the page")
                .font(.footnote)
                .foregroundStyle(Color.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: Space.x2)
            Button { tutor.keepMarks() } label: { Label("Keep", systemImage: "checkmark").fixedSize() }
                .buttonStyle(.manicule(.secondary, compact: true))
                .accessibilityLabel(Text("Keep the Assistant's Marks"))
            Button { tutor.dismissMarks() } label: { Label("Dismiss", systemImage: "xmark").fixedSize() }
                .buttonStyle(.manicule(.secondary, compact: true))
                .accessibilityLabel(Text("Dismiss the Assistant's Marks"))
                .padding(.trailing, docked ? 0 : 26)
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, Space.x3)
        .padding(.vertical, Space.x2)
    }
}

/// Text with TeX between dollar signs set as formulas, as on the page, wrapping to the width it is given.
struct TeXText: View {
    let text: String
    var size: CGFloat = 17
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let box = TextBox(string: text, fontSize: size)
        let dark = scheme == .dark
        TeXLayout(box: box) {
            Canvas { context, canvas in
                context.withCGContext { ctx in
                    box.draw(in: ctx, rect: CGRect(origin: .zero, size: canvas), onDark: dark)
                }
            }
        }
    }
}

/// As wide as offered, as tall as the text set at that width.
private struct TeXLayout: Layout {
    let box: TextBox

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? 360, 2_000)
        return CGSize(width: width, height: box.height(width: max(width, 40)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Covers the page while an area is being picked: a box dragged with a finger or the Pencil becomes what the assistant looks at.
struct AreaPicker: View {
    let tutor: TutorSession
    @State private var start: CGPoint?
    @State private var end: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            ZStack(alignment: .top) {
                Color.black.opacity(0.06)
                if let box {
                    Rectangle()
                        .fill(Color(uiColor: AgentMark.ink).opacity(0.08))
                        .overlay(Rectangle().stroke(Color(uiColor: AgentMark.ink), style: StrokeStyle(lineWidth: 2, dash: [7, 5])))
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX - frame.minX, y: box.midY - frame.minY)
                }
                if box == nil {
                    Label("Drag a box around what you want help with", systemImage: "rectangle.dashed")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, Space.x4)
                        .padding(.vertical, Space.x2)
                        .background(Color.surface, in: Capsule())
                        .overlay(Capsule().stroke(Color.hairline))
                        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                        .padding(.top, Space.x4)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        start = value.startLocation
                        end = value.location
                    }
                    .onEnded { value in
                        let rect = Self.rect(value.startLocation, value.location)
                        start = nil
                        end = nil
                        tutor.selectArea(fromWindow: rect)
                    }
            )
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Area picker"))
        .accessibilityHint(Text("Drag a box around the part of the page to ask about."))
        .accessibilityAction(.escape) { tutor.isSelectingArea = false }
    }

    private var box: CGRect? {
        guard let start, let end else { return nil }
        return Self.rect(start, end)
    }

    private static func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

/// The bar's button that shows and hides the assistant's panel. Sessions start from the panel.
struct TutorButton: View {
    let tutor: TutorSession

    var body: some View {
        let open = tutor.isPanelOpen || tutor.isActive
        Button { tutor.togglePanel() } label: {
            Label(open ? "Hide Assistant" : "Assistant", systemImage: open ? "person.wave.2.fill" : "person.wave.2")
        }
        .accessibilityIdentifier("editor.tutor")
    }
}
