import Foundation

/// A public, bounded retrieval route. Model names, session data, arbitrary hyperlinks
/// and credentials never enter these requests. An index can only relocate its own page.
public struct PricePublication: Sendable, Equatable {
    public enum Route: String, Codable, Sendable {
        case primary, index, relocated, web, manual, rateCard
        public var label: String {
            switch self {
            case .primary: "官方原页"
            case .index: "官方目录"
            case .relocated: "目录新址"
            case .web: "网页表格"
            case .manual: "官方合订本"
            case .rateCard: "官方费率说明"
            }
        }
    }

    public let source: PriceSource
    public let route: Route
    public let url: URL

    public init(_ source: PriceSource) {
        self.init(source, .primary, source.url)
    }

    private init(_ source: PriceSource, _ route: Route, _ url: URL) {
        self.source = source; self.route = route; self.url = url
    }

    public var maxBytes: Int {
        switch route {
        case .index: 512_000
        case .manual: 12_000_000
        default: 1_500_000
        }
    }

    public var fallbacks: [PricePublication] {
        guard route == .primary else { return [] }
        if source == .review {
            let card = URL(string: "https://help.openai.com/en/articles/11481834-chatgpt-rate-card-business-enterpriseedu-credit-based-pricing")!
            return [Self(source, .rateCard, card)]
        }
        let root = url.deletingLastPathComponent()
        let index = Self(source, .index, root.appendingPathComponent("llms.txt"))
        let web = Self(source, .web, url.deletingPathExtension())
        let complete = Self(source, .manual, root.appendingPathComponent("llms-full.txt"))
        // The API website may show only a few short-context rows. Prefer a complete
        // single-file export. The plan site normally renders both tables as HTML.
        return source == .api ? [index, complete, web] : [index, web, complete]
    }

    /// No cross-site links, ports, queries, path traversal, code, or arbitrary redirects.
    public func relocated(in data: Data) -> PricePublication? {
        guard route == .index, source != .review, data.count <= maxBytes,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let root = source == .api ? "https://developers.openai.com/api/" : "https://learn.chatgpt.com/docs/"
        let allowed = ["pricing", "api pricing", "model pricing", "codex pricing", "chatgpt and codex pricing", "pricing and usage"]
        var found = Set<URL>()
        for line in text.split(whereSeparator: \.isNewline) where line.utf8.count < 2048 {
            guard let a = line.firstIndex(of: "["), let b = line.range(of: "]("), a < b.lowerBound,
                  let close = line[b.upperBound...].firstIndex(of: ")") else { continue }
            let label = line[line.index(after: a)..<b.lowerBound].lowercased()
            guard allowed.contains(label) else { continue }
            let candidate = String(line[b.upperBound..<close])
            let path: String
            if candidate.hasPrefix(root) {
                path = String(candidate.dropFirst(root.count))
            } else if candidate.hasPrefix(source == .api ? "/api/" : "/docs/") {
                path = String(candidate.dropFirst(source == .api ? 5 : 6))
            } else { continue }
            guard path.utf8.count <= 180,
                  path.range(of: #"^(?:[a-z0-9-]+/){0,6}[a-z0-9-]*(?:pricing|prices|rates|costs)[a-z0-9-]*\.md$"#,
                             options: .regularExpression) != nil,
                  let address = URL(string: root + path), address != source.url else { continue }
            found.insert(address)
        }
        guard found.count == 1, let address = found.first else { return nil }
        return Self(source, .relocated, address)
    }

    /// Limit the parser to one pricing chapter. Never search the full book for a
    /// collection of numbers that happen to resemble prices.
    public func page(in data: Data) throws -> Data {
        guard data.count > 0 && data.count <= maxBytes && route != .index else { throw PriceDocument.Invalid.structure }
        guard route == .manual else { return data }
        guard let book = String(data: data, encoding: .utf8) else { throw PriceDocument.Invalid.encoding }
        let titles = try NSRegularExpression(pattern: #"(?im)^# +(?:(?:OpenAI |ChatGPT |Codex |API |Model |ChatGPT and Codex )*Pricing(?: and usage)?|Model rates|API token prices)[ \t]*\r?$"#)
        let chapters = titles.matches(in: book, range: NSRange(book.startIndex..., in: book))
        guard chapters.count == 1, let match = chapters.first, let range = Range(match.range, in: book) else {
            throw PriceDocument.Invalid.structure
        }
        let remainder = book[range.upperBound...]
        let end = remainder.range(of: "\n# ")?.lowerBound ?? remainder.endIndex
        let chapter = book[range.lowerBound..<end]
        guard chapter.utf8.count < 1_500_000 else { throw PriceDocument.Invalid.structure }
        return Data(chapter.utf8)
    }
}
