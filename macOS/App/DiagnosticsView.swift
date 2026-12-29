import SwiftUI

struct SignalStrip: View {
    let history: SignalHistory
    var body: some View {
        if !history.intervals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Canvas { context, size in
                    let scale = (size.width - 4) / max(history.observed, 0.001)
                    var x = CGFloat.zero
                    for entry in history.intervals {
                        let w = CGFloat(entry.seconds) * scale
                        let body = CGRect(x: x, y: 3, width: max(0.5, w - 1), height: 9)
                        let solid = body.width * (1 - entry.fractionPassed)
                        context.fill(Path(CGRect(x: x, y: 3, width: solid, height: 9)), with: .color(.accentColor))
                        if entry.fractionPassed > 0 {
                            var clipped = context
                            clipped.clip(to: Path(CGRect(x: x + solid, y: 3, width: body.width - solid, height: 9)))
                            var hatch = Path()
                            for pos in stride(from: x + solid - 9, to: body.maxX, by: 4) {
                                hatch.move(to: CGPoint(x: pos, y: 12))
                                hatch.addLine(to: CGPoint(x: pos + 9, y: 3))
                            }
                            clipped.stroke(hatch, with: .color(.primary), lineWidth: 1.5)
                        }
                        x += w
                    }
                    context.fill(Path(CGRect(x: size.width - 2, y: 0, width: 2, height: 15)), with: .color(.primary))
                }.frame(height: 15).accessibilityHidden(true)
                Text(history.summary).font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if history.warning {
                    Label(L10n.radio("Some audio passed through"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                    Text(L10n.radio("%@ sent the source audio when restored audio wasn’t ready in time.", Product.name))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.accessibilityElement(children: .combine)
        }
    }
}

struct StreamDetails: View {
    let face: StreamFace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.radio("Stream Details")).font(.headline).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("detailsHeading")
                if !face.peers.isEmpty {
                    ForEach(Array(face.peers.enumerated()), id: \.offset) { _, peer in
                        Label(peer, systemImage: "hifispeaker").textSelection(.enabled)
                    }
                } else {
                    StatusLine(face: face)
                }
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    if let source = face.source { row(L10n.radio("Source"), source) }
                    if let model = face.model { row(L10n.common("Model"), model) }
                    row(L10n.radio("Output"), L10n.radio("24-bit Ogg FLAC · 44.1 kHz · Stereo"))
                    if let host = face.host { row(L10n.radio("Address"), host) }
                }
                if !face.history.intervals.isEmpty {
                    Divider()
                    SignalStrip(history: face.history)
                }
                if face.phase == .stalled, let last = face.lastActive {
                    Text(L10n.radio("Last output at %@", last.formatted(date: .omitted, time: .standard))).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("detailsContent")
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 350)
        .frame(maxHeight: 356)
        .fixedSize(horizontal: true, vertical: true)
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}
