// Run from the repository root on macOS:
// xcrun swiftc -parse-as-library Sources/{MediaAPI,WorkInfo}.swift Tests/WorkInfoTests.swift -o /tmp/julplayer-work-tests && /tmp/julplayer-work-tests
// Pass a writable SMB directory as the first argument to test Finder visibility on that share.
import Foundation

// Exercise both catalogue and web-search entry points using the same structured output as the API.
private final class ReceptionFixture: URLProtocol {
    static let official = "https://studio.example/harbor"
    static let viewers = "https://viewers.example/harbor/reviews"
    static let individual = "https://anilist.co/review/7"
    static let reaction = "관람평에서는 수작이라는 평이 많습니다. 배가 끊긴 밤의 구조 장면이 특히 긴장된다는 이야기가 반복됩니다."
    static let plot = "마지막 배가 떠난 섬에서 등대를 지키는 수진은 낯선 배의 구조 신호를 듣습니다. 폭풍이 오기 전에 배를 찾으려 하지만 무전기가 고장 납니다."

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body: Data
        if let data = request.httpBody { body = data }
        else {
            let stream = request.httpBodyStream!
            stream.open()
            defer { stream.close() }
            var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                precondition(count >= 0)
                if count == 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
            body = data
        }
        let input = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
        let url = request.url!
        let result: [String: Any]
        if url.host == "graphql.anilist.co" {
            let title = (input["variables"] as! [String: String])["search"]!
            let bins: [[String: Int]]
            switch title {
            case "Low scores": bins = [["score": 40, "amount": 80], ["score": 70, "amount": 20]]
            case "Few votes": bins = [["score": 100, "amount": 2]]
            case "Missing bin": bins = [["amount": 20]]
            default: bins = [["score": 80, "amount": 7], ["score": 40, "amount": 3]]
            }
            let anime: [String: Any] = [
                "id": 7, "title": ["english": title], "siteUrl": Self.official, "format": "TV",
                "description": "A lighthouse keeper hears a distress call.", "startDate": ["year": 2020], "averageScore": 76,
                "reviews": ["nodes": [["siteUrl": Self.individual]]],
                "stats": ["scoreDistribution": bins],
            ]
            result = ["data": ["Page": ["media": [anime]]]]
        } else {
            precondition(url.path == "/v1/responses" && input["tool_choice"] as? String == "required")
            let query = input["input"] as! String
            let tool = (input["tools"] as! [[String: Any]])[0]
            if let filters = tool["filters"] as? [String: [String]] {
                precondition(filters["allowed_domains"] == ["namu.wiki"] && input["max_tool_calls"] as? Int == 2)
                precondition(input["model"] as? String == "example-custom" && input["reasoning"] == nil)
                reply(Self.wikiResult(query), url: url)
                return
            }
            precondition(input["model"] as? String == OpenAIModel.standard.id)
            let context = (try? JSONSerialization.jsonObject(with: Data(query.utf8))) as? [String: Any]
            let title = context?["title"] as? String ?? query
            if let context {
                precondition(context["viewerReviewURLs"] as? [String] == [Self.individual])
                precondition(context["distribution"] as? String != nil && context["season"] as? Int == 1)
            }
            let invented = "https://invented.example/harbor"
            var audience: [String: Any] = ["summary": Self.reaction, "overviewURL": Self.viewers + "?utm_source=test", "reviewURLs": [Self.individual]]
            if title == "Unverified overview" { audience["overviewURL"] = invented }
            if title == "Missing review" { audience["reviewURLs"] = [invented] }
            if title == "Individual only" { audience["overviewURL"] = Self.individual }
            let guide: [String: Any] = ["audience": title == "No public feedback" ? NSNull() as Any : audience,
                                        "synopsis": Self.plot, "spoiler": "결말 해설.", "urls": [Self.official]]
            let work: [String: Any] = [
                "title": title, "format": "영화", "year": 2020, "genres": "드라마", "credits": "", "length": "",
                "rating": "관객 8/10", "ratingURL": Self.viewers, "synopsis": Self.plot,
                "urls": [Self.official, Self.viewers], "guide": guide,
            ]
            let answer: [String: Any] = context == nil ? ["works": [work]] : guide
            let text = String(decoding: try! JSONSerialization.data(withJSONObject: answer), as: UTF8.self)
            let sources = [Self.official, Self.viewers, Self.individual].map { ["url": $0] }
            result = ["status": "completed", "output": [
                ["type": "web_search_call", "action": ["sources": sources]],
                ["type": "message", "content": [["type": "output_text", "text": text]]],
            ]]
        }
        reply(result, url: url)
    }

    private static func wikiResult(_ query: String) -> [String: Any] {
        let page = NamuWiki.url(for: "테스트 항구")!.absoluteString
        let address: String
        switch query {
        case "Other site": address = official
        case "Search page": address = "https://namu.wiki/Search?q=test"
        default: address = page
        }
        let hasPlot = query != "Title only"
        let reaction = ["summary": Self.reaction, "overviewURL": page + "#s-4", "reviewURLs": [String]()] as [String: Any]
        let guide: [String: Any] = ["synopsis": plot, "audience": reaction, "urls": [page], "spoiler": NSNull()]
        let work: [String: Any] = [
            "title": "테스트 항구", "year": 2020, "season": query.hasPrefix("Wrong season") ? 1 : 2,
            "format": "애니메이션", "genres": "모험", "rating": "미확인 평점", "ratingURL": viewers, "credits": "", "length": "",
            "synopsis": hasPlot ? plot : "", "guide": hasPlot ? guide as Any : NSNull(), "urls": [address],
        ]
        let answer = String(decoding: try! JSONSerialization.data(withJSONObject: ["works": [work]]), as: UTF8.self)
        let sources = (query == "Unverified" ? [official] : [address, viewers]).map { ["url": $0] }
        return ["status": "completed", "output": [
            ["type": "web_search_call", "action": ["sources": sources]],
            ["type": "message", "content": [["type": "output_text", "text": answer]]],
        ]]
    }

    private func reply(_ result: [String: Any], url: URL) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: result))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
enum WorkInfoTests {
    static func checkRatings() throws {
        let score = "AniList 69/100 · 2,987명 평가"
        let legacy = "# Example\n\n- **장르**  드라마\n- **AniList 평점**  69/100 · 2,987명 평가\n\n## 메모\n\n- **평점**  내 메모"
        let old = WorkInfoDocument(legacy)
        precondition(old.title == "Example" && old.rating == score && old.bodyLines.contains("- **장르**  드라마"))
        precondition(old.bodyLines.contains("- **평점**  내 메모") && !old.bodyLines.contains { $0.contains("69/100") })
        let saved = """
            # Example
            **평점**  IMDb 8.2/10
            ## 관객 반응
            \(ReceptionFixture.reaction)
            관람평 출처 · [관람평](\(ReceptionFixture.viewers))
            ## 출처
            - [작품](\(ReceptionFixture.official))
            ## 기본 정보
            - **장르**  드라마
            ## 스포일러 주의
            결말 해설.
            """
        let web = WorkInfoDocument(saved.replacingOccurrences(of: "\n", with: "\r\n"))
        precondition(web.rating == "IMDb 8.2/10" && web.bodyLines.contains(ReceptionFixture.reaction))
        precondition(web.bodyLines.contains("- **장르**  드라마") && web.spoilerLines.contains("결말 해설."))
        precondition(!web.bodyLines.contains { $0.contains("출처") || $0.contains("https://") })
        let note = "내 메모\n- **평점**  9/10"
        let plain = WorkInfoDocument(note)
        precondition(plain.title == nil && plain.bodyLines.joined(separator: "\n") == note)

        for rating in [score, nil] {
            let work = WorkRecord(id: "test", title: "Example", aliases: [], year: nil, format: "", rating: rating,
                                  fields: [("장르", "드라마")], synopsis: "Original synopsis.", sources: [])
            let text = work.markdown()
            let header = "# Example\n\n**평점**  \(rating ?? WorkInfoDocument.noRating)\n\n"
            precondition(text.hasPrefix(header) && WorkInfoDocument(text).rating == rating)
        }
    }

    static func checkGuides() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReceptionFixture.self]
        let api = MediaAPI(session: URLSession(configuration: config))
        let works = try await WorkLookup.anime(query: "Harbor", api: api)
        var anime = works.first!
        precondition(anime.distribution?.contains("70%가 80~100점") == true && anime.viewerReviewURLs.count == 1)
        precondition(anime.markdown().contains(anime.distribution!) && anime.markdown().contains(anime.synopsis))

        anime.guide = try await WorkLookup.guide(for: anime, season: 1, key: "fixture", model: .standard, api: api)
        let rich = anime.markdown(season: 1)
        let parsed = WorkInfoDocument(rich)
        let headings = parsed.bodyLines.filter { $0.hasPrefix("## ") }
        precondition(headings == [WorkGuide.audienceHeading, WorkGuide.synopsisHeading, "## 기본 정보"])
        precondition(parsed.rating == anime.rating && parsed.bodyLines.contains(ReceptionFixture.reaction))
        precondition(parsed.bodyLines.contains(ReceptionFixture.plot) && parsed.bodyLines.contains("- **시즌**  1"))
        precondition(!rich.contains("출처") && !rich.contains("https://"))
        precondition(parsed.spoilerLines.contains("결말 해설.") && !parsed.bodyLines.contains("결말 해설."))

        for query in ["Unverified overview", "Missing review", "No public feedback"] {
            let movies = try await WorkLookup.web(query: query, key: "fixture", model: .standard, api: api)
            let film = movies.first!
            precondition(film.guide != nil && film.guide?.audience == nil && film.guide?.synopsis == ReceptionFixture.plot)
            precondition(film.markdown().contains("관람평을 확인하지 못했습니다") && !film.markdown().contains(ReceptionFixture.reaction))
            precondition(!film.markdown().contains("invented.example"))
        }
        let individual = try await WorkLookup.anime(query: "Individual only", api: api).first!
        let guide = try await WorkLookup.guide(for: individual, season: 1, key: "fixture", model: .standard, api: api)
        precondition(guide.audience == nil && guide.audienceText(distribution: individual.distribution).contains("70%"))
        let low = try await WorkLookup.anime(query: "Low scores", api: api).first!
        precondition(low.distribution?.contains("80%가 50점 이하") == true)
        let sparse = try await WorkLookup.anime(query: "Few votes", api: api).first!
        precondition(sparse.distribution?.contains("평가가 2건") == true)
        let incomplete = try await WorkLookup.anime(query: "Missing bin", api: api).first!
        precondition(incomplete.distribution == nil && incomplete.rating?.contains("20명") == true)
        let films = try await WorkLookup.web(query: "Harbor", key: "fixture", model: .standard, api: api)
        let film = films.first!
        precondition(film.guide?.audience == ReceptionFixture.reaction && film.rating == "관객 8/10")
        precondition(!film.markdown().contains("출처") && !film.markdown().contains("https://"))
        let model = try OpenAIModel("example-custom")
        let hit = try await WorkLookup.web(query: "테스트 항구", scope: .namuWiki, season: 2, key: "fixture", model: model, api: api)
        precondition(hit.count == 1 && hit[0].guide?.audience == ReceptionFixture.reaction && hit[0].rating == nil)
        precondition(hit[0].guide?.synopsis == ReceptionFixture.plot && !hit[0].markdown().contains("https://"))
        for query in ["Other site", "Search page", "Unverified", "Title only", "Wrong season"] {
            let results = try await WorkLookup.web(query: query, scope: .namuWiki, season: query == "Wrong season" ? 2 : nil,
                                                   key: "fixture", model: model, api: api)
            precondition(results.isEmpty)
        }
        let article = NamuWiki.url(for: "강철삼국지".decomposedStringWithCanonicalMapping)!
        precondition(article.path == "/w/강철삼국지" && NamuWiki.isArticle(article))
        precondition(NamuWiki.url(for: "A #1?")!.fragment == nil && NamuWiki.url(for: " ") == nil)
        let search = URLComponents(url: NamuWiki.url(for: "A & B", season: 2, year: 2020)!, resolvingAgainstBaseURL: false)!
        precondition(search.path == "/Search" && search.queryItems == [URLQueryItem(name: "q", value: "A & B 시즌 2 2020")])
    }

    static func main() async throws {
        try checkRatings()
        try await checkGuides()
        let files = FileManager.default
        let base = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? files.temporaryDirectory
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let decomposed = "카우보이 비밥/시즌 2".decomposedStringWithCanonicalMapping
        let season = root.appendingPathComponent(decomposed, isDirectory: true)
        try files.createDirectory(at: season, withIntermediateDirectories: true)
        let episodes = ["01.mkv", "02.mkv"].map { season.appendingPathComponent($0) }
        for episode in episodes { try Data().write(to: episode) }
        // Finder and enumerators may express the same path with distinct Unicode and mount prefixes.
        let siblings = try files.contentsOfDirectory(at: season, includingPropertiesForKeys: nil)
        for (index, episode) in episodes.enumerated() {
            let work = WorkIdentity(movie: episode.standardizedFileURL, siblings: siblings)
            precondition(work.search == "카우보이 비밥 Season 2" && work.episode == index + 1)
            precondition(work.document.lastPathComponent == "작품정보.md")
        }

        let releases = ["Example.S01E01.mkv", "Example.S02E01.mkv"].map { root.appendingPathComponent($0) }
        let first = WorkIdentity(movie: releases[0], siblings: releases)
        let second = WorkIdentity(movie: releases[1], siblings: releases)
        precondition(first.document.lastPathComponent == "작품정보 S01.md")
        precondition(second.document.lastPathComponent == "작품정보 S02.md")
        let film = root.appendingPathComponent("Another Movie (1998) [1080p].mkv")
        let mixed = releases + [film]
        precondition(WorkIdentity(movie: releases[0], siblings: mixed).document.lastPathComponent == "Example.S01E01.md")
        let standalone = WorkIdentity(movie: film, siblings: mixed)
        precondition(standalone.title == "Another Movie" && standalone.year == 1998)
        precondition(standalone.document.lastPathComponent == "Another Movie (1998) [1080p].md")

        let original = "# Example\n\n## 배경과 줄거리\n\nOriginal synopsis.\n"
        let url = first.document
        let created = try SidecarFile.create(original, at: url)
        let overwritten = try SidecarFile.create("duplicate", at: url)
        precondition(created && !overwritten)
        let subtitle = root.appendingPathComponent("Example.ja.srt")
        let addedSubtitle = try SidecarFile.create("1\n00:00:00,000 --> 00:00:01,000\nExample\n", at: subtitle)
        precondition(addedSubtitle)
        func visibleFiles() throws -> Set<String> {
            let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            return Set(entries.map(\.lastPathComponent))
        }
        let afterCreation = try visibleFiles()
        precondition(afterCreation.contains(url.lastPathComponent) && afterCreation.contains(subtitle.lastPathComponent))
        let saved = try SidecarFile.read(url)
        precondition(saved == original)
        print("Work information regression tests passed.")
    }
}
