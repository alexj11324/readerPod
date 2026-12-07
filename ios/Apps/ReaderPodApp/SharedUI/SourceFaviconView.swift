import SwiftUI

/// Reusable website favicon view that loads the real site icon via Google's high-resolution
/// favicon service (`sz=128`) inside a crisp rounded-rect container with a subtle 0.5pt border,
/// falling back to a clean editorial monogram only while loading or if the image fails.
public struct SourceFaviconView: View {
    public let domain: String
    public let fallbackTitle: String
    public let size: CGFloat
    public let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    public init(
        domain: String,
        fallbackTitle: String = "",
        size: CGFloat = 40,
        cornerRadius: CGFloat = 10
    ) {
        self.domain = domain
        self.fallbackTitle = fallbackTitle
        self.size = size
        self.cornerRadius = cornerRadius
    }

    private var cleanDomain: String {
        let trimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
           let host = URL(string: trimmed)?.host?.lowercased() {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return trimmed
            .replacingOccurrences(of: "www.", with: "")
            .components(separatedBy: "/").first ?? trimmed
    }

    private var faviconURL: URL? {
        guard !cleanDomain.isEmpty, cleanDomain.contains(".") else { return nil }
        let encoded = cleanDomain.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanDomain
        return URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=128")
    }

    private var initials: String {
        let source = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? cleanDomain
            : fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = source.replacingOccurrences(of: "www.", with: "")
        let words = cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "-" })
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return "\(first)\(second)".uppercased()
        }
        let prefix = String(cleaned.prefix(2)).uppercased()
        return prefix.isEmpty ? "R" : prefix
    }

    private var fallbackBackground: Color {
        let palette: [Color] = [
            Color(red: 0.18, green: 0.34, blue: 0.56),
            Color(red: 0.16, green: 0.38, blue: 0.32),
            Color(red: 0.58, green: 0.28, blue: 0.22),
            Color(red: 0.32, green: 0.27, blue: 0.48),
            Color(red: 0.22, green: 0.24, blue: 0.28),
            Color(red: 0.52, green: 0.40, blue: 0.18)
        ]
        let seed = (cleanDomain.isEmpty ? fallbackTitle : cleanDomain)
            .unicodeScalars
            .reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[abs(seed) % palette.count]
    }

    private var containerBackground: Color {
        colorScheme == .dark ? Color(white: 0.94) : Color.white
    }

    public var body: some View {
        ZStack {
            if let faviconURL {
                AsyncImage(url: faviconURL) { phase in
                    switch phase {
                    case .success(let image):
                        ZStack {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(containerBackground)

                            image
                                .resizable()
                                .interpolation(.high)
                                .scaledToFit()
                                .padding(max(3, size * 0.14))
                        }
                    case .empty, .failure:
                        fallbackMonogram
                    @unknown default:
                        fallbackMonogram
                    }
                }
            } else {
                fallbackMonogram
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }

    private var fallbackMonogram: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(fallbackBackground)

            Text(initials)
                .font(.system(size: max(9, size * (initials.count > 1 ? 0.36 : 0.44)), weight: .bold, design: .serif))
                .foregroundStyle(.white.opacity(0.94))
                .minimumScaleFactor(0.65)
                .lineLimit(1)
        }
    }
}
