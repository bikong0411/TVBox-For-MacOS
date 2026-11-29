import CryptoKit
import Foundation
import TVBoxCore

struct CatalogSnapshot: Codable, Sendable {
    static let preferenceKey = "catalogSnapshot.v1"

    private struct Scope: Encodable {
        let origin: String
        let site: Site
    }

    private struct Card: Codable, Sendable {
        let id: String
        let title: String
        let poster: String
        let note: String
        let year: String
        let area: String

        init?(_ video: Video) {
            guard !video.id.isEmpty, video.id.utf8.count <= 4096 else { return nil }
            id = video.id
            title = String(video.title.prefix(256))
            poster = video.poster.utf8.count <= 4096 ? video.poster : ""
            note = String(video.note.prefix(128))
            year = String(video.year.prefix(16))
            area = String(video.area.prefix(64))
        }

        var video: Video { Video(id: id, title: title, poster: poster, note: note, year: year, area: area) }
    }

    private let key: String
    private let fetchedAt: Date
    private let cards: [Card]
    let categories: [TVBoxCore.Category]

    init(key: String, videos: [Video], categories: [TVBoxCore.Category]) {
        self.key = key
        fetchedAt = .now
        cards = videos.prefix(48).compactMap(Card.init)
        self.categories = categories.prefix(128).filter { $0.id.utf8.count <= 1024 }.map {
            TVBoxCore.Category(id: $0.id, name: String($0.name.prefix(128)))
        }
    }

    static func key(for site: Site, origin: String) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(Scope(origin: origin, site: site)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func preview(for key: String, now: Date = .now) -> [Video]? {
        guard self.key == key, (0..<86_400).contains(now.timeIntervalSince(fetchedAt)), !cards.isEmpty else { return nil }
        return cards.map(\.video)
    }
}
