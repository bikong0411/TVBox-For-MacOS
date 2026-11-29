import Foundation

public enum TitleDetailPresentation {
    public struct EpisodeGroup: Identifiable, Sendable {
        public enum ID: Hashable, Sendable {
            case number(season: Int?, episode: Int)
            case original(Int)
        }

        public struct Variant: Identifiable, Sendable {
            public let id: Int
            public let episode: Episode
            public let format: String?
            public let size: String?
        }

        public let id: ID
        public fileprivate(set) var variants: [Variant]
    }

    private static let size = try! NSRegularExpression(pattern: #"(?i)^\[\s*(\d+(?:\.\d+)?)\s*([KMGT]I?B)\s*\]\s*"#)
    private static let format = try! NSRegularExpression(pattern: #"(?i)\.(iso|mkv|mp4|m4v|mov|avi|webm|ts|m2ts|wmv|flv)(?=$|[\s\[【(])"#)
    private static let fileEpisode = try! NSRegularExpression(pattern: #"(?i)^(?:s(\d{1,2}))?(?:episode|ep|e)\s*(\d{1,4})(?=$|\.(?!\d)|\s+(?!\d)|[_-](?!\d))"#)
    private static let plainEpisode = try! NSRegularExpression(pattern: #"^(?:第\s*(\d{1,4})\s*[集话話期]|(\d{1,4}))$"#)

    public static func episodeGroups(_ episodes: [Episode]) -> [EpisodeGroup] {
        var groups: [EpisodeGroup] = []
        var groupIndices: [EpisodeGroup.ID: Int] = [:]
        for (index, episode) in episodes.enumerated() {
            let name = episode.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let sizeMatch = Self.match(size, in: name)
            let bytes = sizeMatch.map { $0[1] + " " + $0[2].uppercased() }
            let base = sizeMatch.map { String(name.dropFirst($0[0].count)) } ?? name
            let format = Self.match(Self.format, in: base)?[1].uppercased()
            let identifier: EpisodeGroup.ID
            if let file = Self.match(fileEpisode, in: base), let number = Int(file[2]), number > 0,
               format != nil || file[0] == base {
                identifier = .number(season: Int(file[1]), episode: number)
            } else if let plain = Self.match(plainEpisode, in: base), let number = Int(plain[1] + plain[2]), number > 0 {
                identifier = .number(season: nil, episode: number)
            } else {
                identifier = .original(index)
            }
            let variant = EpisodeGroup.Variant(id: index, episode: episode, format: format, size: bytes)
            if let slot = groupIndices[identifier] {
                groups[slot].variants.append(variant)
            } else {
                groupIndices[identifier] = groups.count
                groups.append(EpisodeGroup(id: identifier, variants: [variant]))
            }
        }
        return groups
    }

    public static func synopsis(_ text: String) -> String {
        var seen = Set<String>()
        return text.components(separatedBy: .newlines).compactMap { raw -> String? in
            let paragraph = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !paragraph.isEmpty else { return nil }
            // Some sources concatenate two identical copies of the synopsis.
            // Compare around the midpoint to allow for spaces between them.
            let midpoint = paragraph.count / 2
            var content = paragraph
            if midpoint >= 10 {
                let split = paragraph.index(paragraph.startIndex, offsetBy: midpoint)
                let first = paragraph[..<split].trimmingCharacters(in: .whitespacesAndNewlines)
                let second = paragraph[split...].trimmingCharacters(in: .whitespacesAndNewlines)
                if first == second { content = first }
            }
            return seen.insert(content).inserted ? content : nil
        }.joined(separator: "\n\n")
    }

    private static func match(_ expression: NSRegularExpression, in text: String) -> [String]? {
        guard let result = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<result.numberOfRanges).map { index in
            Range(result.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
