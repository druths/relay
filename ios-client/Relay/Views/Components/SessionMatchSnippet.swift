import SwiftUI

/// The snippet under a search result: who said it, then the matching
/// stretch of their message with the hits highlighted.
struct SessionMatchSnippet: View {
    let match: SessionSearchMatch
    let agentName: String
    let fontSize: CGFloat
    var lineLimit = 3

    @Environment(\.relayTheme) private var theme

    var body: some View {
        Text(attributed)
            .font(theme.bodyFont(size: fontSize))
            .foregroundStyle(theme.textTertiary)
            .lineLimit(lineLimit)
    }

    private var attributed: AttributedString {
        var speaker = AttributedString(match.role == "user" ? "You: " : "\(agentName): ")
        speaker.foregroundColor = theme.textQuaternary
        var out = speaker
        for segment in match.segments {
            var run = AttributedString(segment.text)
            if segment.hit {
                run.foregroundColor = theme.textPrimary
                run.backgroundColor = theme.primary.opacity(0.28)
            }
            out += run
        }
        return out
    }
}
