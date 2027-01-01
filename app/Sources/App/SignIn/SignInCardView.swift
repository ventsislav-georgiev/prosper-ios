import SwiftUI

/// #3584: a host name on lines of its own: large, whole, left to right. SwiftUI's Text puts hyphens into a long name at the large
/// text sizes, and a hyphen makes another host of it. A UILabel breaks between any two letters and adds nothing.
struct SignInHost: UIViewRepresentable {
    let host: String
    var style = UIFont.TextStyle.title2

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        let line = NSMutableParagraphStyle()
        (line.lineBreakMode, line.hyphenationFactor, line.usesDefaultHyphenation) = (.byCharWrapping, 0, false)
        (line.baseWritingDirection, line.alignment) = (.leftToRight, .left)
        let size = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize))
        let plain = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: plain.pointSize, weight: .semibold), compatibleWith: size)
        label.attributedText = NSAttributedString(string: host, attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: line])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? .infinity
        let size = uiView.sizeThatFits(CGSize(width: width, height: .infinity))
        return CGSize(width: min(size.width, width), height: size.height)
    }
}

/// #3584: a session's name on one line that is as high as any other. An agent can stack marks on a letter, and they would paint over
/// the lines around it.
struct SignInSessionLine: View {
    let text: String
    var body: some View {
        Text(verbatim: "Xg").hidden().accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) { Text(verbatim: text).lineLimit(1) }
            .clipped()
    }
}

extension AttributedString {
    /// For a host inside a sentence: at the large text sizes Text would end a line with "accounts.-". A place to break after each dot
    /// that stands inside a word keeps the hyphen out. Only for drawing: VoiceOver gets the plain text.
    var breaksAtDots: AttributedString {
        var out = self
        for at in characters.indices.reversed() where characters[at] == "." {
            let next = characters.index(after: at)
            if next < endIndex, !characters[next].isWhitespace { out.characters.insert("\u{200B}", at: next) }
        }
        return out
    }
}

/// #3584: one card of a sign-in. It only says what was tapped.
struct SignInCardView: View {
    let card: SignInCard
    let act: (SignInCard.Action) -> Void

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    if let title = card.title { Text(AttributedString(title).breaksAtDots).font(.headline).accessibilityLabel(Text(verbatim: title)).accessibilityAddTraits(.isHeader) }
                    if let host = card.host { SignInHost(host: host) }
                    ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(line.text.breaksAtDots).fixedSize(horizontal: false, vertical: true)
                            if let session = line.session { SignInSessionLine(text: session) }
                        }
                        .font(.callout)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: line.string))
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                ForEach(card.choices, id: \.word) { choice in
                    Button { act(choice.action) } label: {
                        Text(verbatim: choice.word).fontWeight(choice == card.choices.first ? .semibold : nil)
                    }
                    .accessibilityLabel(Text(verbatim: choice.spoken))
                }
            } footer: {
                if let note = card.note { Text(verbatim: note) }
            }
        }
    }
}
