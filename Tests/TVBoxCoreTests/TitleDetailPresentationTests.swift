import Testing
@testable import TVBoxCore

@Suite struct TitleDetailPresentationTests {
    @Test func groupsExplicitEpisodeVersionsAndPreservesOriginalIndices() {
        let labels = ["[3.0GB]E17.iso 【原画】", "[1.6GB]E17.mkv 【原画】", "[2.7GB]E18.iso", "S02E17.mkv", "E17-18.mkv", "第18集预告"]
        let episodes = labels.enumerated().map { Episode(name: $0.element, url: "opaque:\($0.offset)") }
        let groups = TitleDetailPresentation.episodeGroups(episodes)
        #expect(groups.map(\.id) == [.number(season: nil, episode: 17), .number(season: nil, episode: 18), .number(season: 2, episode: 17), .original(4), .original(5)])
        #expect(groups.first?.variants.map(\.episode) == Array(episodes.prefix(2)))
        #expect(groups.first?.variants.map(\.id) == [0, 1])
        #expect(groups.first?.variants.map(\.format) == ["ISO", "MKV"])
        #expect(groups.first?.variants.map(\.size) == ["3.0 GB", "1.6 GB"])
    }

    @Test func removesExactCopiesFromSynopsisWhileKeepingDistinctParagraphs() {
        let summary = "这是一段测试简介，记录了剧中角色经历的一次重要旅程。"
        #expect(TitleDetailPresentation.synopsis("\(summary)  \(summary)\n\n\(summary)\n后来还有另一段剧情。") == "\(summary)\n\n后来还有另一段剧情。")
        #expect(TitleDetailPresentation.synopsis("区域相同，故事不同。区域相同，结局不同。") == "区域相同，故事不同。区域相同，结局不同。")
    }
}
