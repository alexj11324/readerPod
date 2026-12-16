import Foundation

/// Parses only publisher-advertised Podcasting 2.0 tracks for a uniquely
/// matched episode. There is no transcription or third-party fallback here.
public enum PodcastRSSTranscript {
    public enum Format: Int, Sendable {
        case webVTT, subRip, plainText
    }

    public struct Track: Equatable, Sendable {
        public let url: URL
        public let language: String?
        public let format: Format
    }

    public struct Document: Sendable {
        public let text: String
        public let mediaType: String?

        public init(text: String, mediaType: String? = nil) {
            self.text = text
            self.mediaType = mediaType
        }
    }

    /// Bad HTTP, unparseable tracks and mismatched speech languages never
    /// hide a valid lower-priority original track on the same episode.
    public static func loadFirst(
        _ tracks: [Track],
        fetch: (Track) async -> Document?
    ) async -> [ContentBlock] {
        for track in tracks.prefix(4) {
            guard !Task.isCancelled else { return [] }
            guard let document = await fetch(track), !Task.isCancelled else { continue }
            let blocks = parse(document, format: track.format)
            if !blocks.isEmpty { return blocks }
        }
        return []
    }

    public static func normalizedEpisodeTitle(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public static func isEligiblePublisherURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host.contains("."), host.utf8.contains(where: { (97...122).contains($0) }),
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443
        else { return false }
        return true
    }

    public static func sameEnclosure(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = enclosureIdentity(lhs), let right = enclosureIdentity(rhs) else { return false }
        return left == right
    }

    /// A matching title must not substitute an episode when the existing
    /// save already identifies the recording. Never send the enclosure into
    /// the directory query; compare the directory response on this device.
    public static func matchesDirectoryEpisode(
        title: String, author: String, enclosure: String?,
        candidateTitle: String?, candidateAuthor: String?, candidateEnclosure: String?
    ) -> Bool {
        let target = normalizedEpisodeTitle(title)
        guard !target.isEmpty, let candidateTitle,
              normalizedEpisodeTitle(candidateTitle) == target else { return false }
        if let enclosure {
            guard let candidateEnclosure, sameEnclosure(enclosure, candidateEnclosure) else { return false }
        }
        let artist = normalizedEpisodeTitle(author)
        return artist.isEmpty || candidateAuthor.map { normalizedEpisodeTitle($0) == artist } == true
    }

    /// Chooses only among typed publisher references projected by canonical Edge feedsmith.
    public static func candidates(
        from entries: [EdgeFeedEntryDTO],
        episodeAudioURL: String?,
        episodeTitle: String
    ) -> [Track] {
        let title = normalizedEpisodeTitle(episodeTitle)
        let audio = episodeAudioURL.flatMap(enclosureIdentity)
        let podcastEntries = entries.filter { $0.podcast != nil }
        let exactAudio = audio.map { value in
            podcastEntries.filter { entry in
                guard let enclosure = entry.podcast?.audioURL else { return false }
                return enclosureIdentity(enclosure) == value
            }
        } ?? []
        let exactTitle = title.isEmpty ? [] : podcastEntries.filter { normalizedEpisodeTitle($0.title) == title }
        let episode: EdgeFeedEntryDTO?
        if exactAudio.count == 1 {
            episode = exactAudio.first
        } else if !exactAudio.isEmpty {
            let matches = exactAudio.filter { normalizedEpisodeTitle($0.title) == title }
            episode = matches.count == 1 ? matches.first : nil
        } else {
            episode = exactTitle.count == 1 && (audio == nil || exactTitle.first?.podcast?.audioURL == nil)
                ? exactTitle.first : nil
        }
        guard let podcast = episode?.podcast, podcast.transcriptInventory == "references",
              let references = podcast.transcripts else { return [] }

        let allowed = references.prefix(24).compactMap { reference -> Track? in
            let declaration = reference.language?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tag = languageTag(declaration)
            if let declaration, !declaration.isEmpty, declaration.lowercased() != "und", tag == nil { return nil }
            guard let url = URL(string: reference.url), isEligiblePublisherURL(url),
                  let media = reference.type?.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() else { return nil }
            switch media {
            case "text/vtt": return Track(url: url, language: tag, format: .webVTT)
            case "application/x-subrip", "application/srt", "text/srt":
                return Track(url: url, language: tag, format: .subRip)
            case "text/plain": return Track(url: url, language: tag, format: .plainText)
            default: return nil
            }
        }
        let wanted = languageTag(podcast.audioLanguage)
        let primaries = Set(allowed.compactMap { $0.language?.split(separator: "-").first })
        let ranked = allowed.enumerated().compactMap { index, track -> (Int, Int, Track)? in
            let rank: Int
            if let wanted {
                if track.language == wanted { rank = 0 }
                else if track.language?.split(separator: "-").first == wanted.split(separator: "-").first { rank = 1 }
                else if track.language == nil { rank = 2 }
                else { return nil }
            } else {
                // No trusted audio language: conflicting labels are not
                // evidence that any of those tracks is in the original language.
                if track.language != nil && primaries.count > 1 { return nil }
                rank = track.language == nil ? 0 : 1
            }
            return (rank, index, track)
        }.sorted {
            ($0.0, $0.2.format.rawValue, $0.1) < ($1.0, $1.2.format.rawValue, $1.1)
        }
        var seen: Set<URL> = []
        return ranked.map { $0.2 }.filter { seen.insert($0.url).inserted }
    }

    public static func parse(_ document: Document, format: Format) -> [ContentBlock] {
        let media = document.mediaType?.lowercased().split(separator: ";").first
        guard media != "text/html", media != "application/xhtml+xml", document.text.utf8.count <= 2_097_152 else { return [] }
        let raw = document.text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<"),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else { return [] }
        let lines = raw.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if format == .plainText {
            let lines = lines.filter { !$0.isEmpty }
            guard let first = lines.first?.lowercased(),
                  !["access denied", "forbidden", "not found", "unauthorized",
                    "403 forbidden", "404 not found", "internal server error", "service unavailable"].contains(first),
                  !looksLikeCaptionDocument(lines),
                  lines.contains(where: {
                      $0.split(maxSplits: 2, whereSeparator: \.isWhitespace).count >= 3 ||
                          $0.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]{3}"#,
                                   options: .regularExpression) != nil
                  }) else { return [] }
            // Keep a bounded view hierarchy without truncating long transcripts.
            // Only untimed rows are grouped; timed cues retain every interval.
            let width = (lines.count + 1_999) / 2_000
            return stride(from: 0, to: lines.count, by: width).enumerated().map { index, start in
                let text = lines[start..<min(start + width, lines.count)].joined(separator: "\n")
                return ContentBlock(locatorID: LocatorBuilder.blockLocator(position: index, plainText: text),
                             position: index, blockType: "paragraph", plainText: text)
            }
        }

        let groups = lines.joined(separator: "\n").components(separatedBy: "\n\n")
        if format == .webVTT && !(lines.first.map { $0 == "WEBVTT" || $0.hasPrefix("WEBVTT ") || $0.hasPrefix("WEBVTT\t") } ?? false) {
            return []
        }
        var cues: [(start: Int, end: Int, text: String)] = []
        for group in groups {
            let parts = group.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let head = parts.first,
                  !["WEBVTT", "NOTE", "STYLE", "REGION"].contains(head.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""),
                  let rule = parts.prefix(2).firstIndex(where: { $0.contains("-->") }) else { continue }
            let span = parts[rule].components(separatedBy: "-->")
            guard span.count == 2,
                  let start = cueTimestamp(span[0].trimmingCharacters(in: .whitespaces), format: format),
                  let rawEnd = span[1].split(whereSeparator: \.isWhitespace).first,
                  let end = cueTimestamp(String(rawEnd), format: format), end > start else { continue }
            let textLines = parts.dropFirst(rule + 1)
            guard !textLines.contains(where: { $0.contains("-->") }) else { continue }
            let text = textLines.joined(separator: " ")
                .replacingOccurrences(of: #"<v\s+([^>]+)>"#, with: "$1: ", options: .regularExpression)
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            if !text.isEmpty {
                guard cues.count < 10_000 else { return [] }
                cues.append((start, end, text))
            }
        }
        return cues.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .enumerated().map { position, entry in
                let cue = entry.element
                return ContentBlock(locatorID: LocatorBuilder.blockLocator(position: position, plainText: cue.text),
                                    position: position, blockType: "paragraph", plainText: cue.text,
                                    podcastCueTiming: PodcastCueTiming(startMS: cue.start, endMS: cue.end))
            }
    }

    /// Header or opening timing stanza, not prose mentioning subtitle
    /// formats or arrows. Recognize the shape even when the timestamps
    /// would fail the timed parser; a malformed caption is not plain text.
    private static func looksLikeCaptionDocument(_ lines: [String]) -> Bool {
        guard let first = lines.first else { return false }
        if first == "WEBVTT" || first.hasPrefix("WEBVTT ") || first.hasPrefix("WEBVTT\t") { return true }
        let firstIsIndex = first.utf8.allSatisfy { (48...57).contains($0) }
        let openingRule = firstIsIndex && lines.count > 1 ? lines[1] : first
        guard openingRule.contains("-->") else { return false }
        let span = openingRule.components(separatedBy: "-->")
        guard span.count == 2,
              let end = span[1].split(whereSeparator: \.isWhitespace).first else { return false }
        let shape = #"^[+-]?[0-9]+(?::[0-9]+){1,2}[.,][0-9]+$"#
        let start = span[0].trimmingCharacters(in: .whitespaces)
        return start.range(of: shape, options: .regularExpression) != nil
            && end.range(of: shape, options: .regularExpression) != nil
    }

    private static func cueTimestamp(_ raw: String, format: Format) -> Int? {
        let fields = raw.split(separator: format == .subRip ? "," : ".", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[1].count == 3,
              fields[1].utf8.allSatisfy({ (48...57).contains($0) }), let ms = Int(fields[1]) else { return nil }
        let parts = fields[0].split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[parts.count - 2].count == 2, parts[parts.count - 1].count == 2,
              let minute = Int(parts[parts.count - 2]), minute < 60,
              let second = Int(parts[parts.count - 1]), second < 60 else { return nil }
        let hours: Int
        if parts.count == 3 {
            guard parts[0].count >= 2, let parsedHours = Int(parts[0]), parsedHours < 1_000 else { return nil }
            hours = parsedHours
        } else {
            guard format != .subRip else { return nil }
            hours = 0
        }
        return ((hours * 60 + minute) * 60 + second) * 1_000 + ms
    }

    private static func enclosureIdentity(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.fragment = nil
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        return parts.string
    }

    private static func languageTag(_ raw: String?) -> String? {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-").lowercased()
        guard let value, !value.isEmpty, value != "und",
              value.range(
                  of: #"^[a-z]{2,8}(?:-[a-z0-9]{2,8})*(?:-[a-wy-z0-9](?:-[a-z0-9]{2,8})+)*(?:-x(?:-[a-z0-9]{1,8})+)?$"#,
                  options: .regularExpression
              ) != nil else { return nil }
        return value
    }
}
