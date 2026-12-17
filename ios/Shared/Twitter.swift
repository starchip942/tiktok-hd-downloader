import Foundation

/// X / Twitter through FxTwitter's free API, which lists every video quality X has.
enum Twitter {
    static func extract(_ link: URL) async throws -> Extraction {
        guard let id = capture(#"/status(?:es)?/(\d+)"#, link.path) else {
            throw AppError("Paste a link to a post (it has /status/ in it)")
        }
        let o = try await Net.json(Net.request(URL(string: "https://api.fxtwitter.com/i/status/\(id)")!,
                                               headers: ["User-Agent": "SaveMax/1.0"]))
        guard let tweet = o["tweet"] as? [String: Any] else {
            throw AppError((o["message"] as? String) ?? "Couldn't read that post")
        }
        var items = media(of: tweet)
        if items.isEmpty, let quote = tweet["quote"] as? [String: Any] { items = media(of: quote) }
        guard !items.isEmpty else { throw AppError("This post has no video or photo") }
        return Extraction(items: items, note: "best quality X has")
    }

    private static func media(of tweet: [String: Any]) -> [MediaItem] {
        let all = ((tweet["media"] as? [String: Any])?["all"] as? [[String: Any]]) ?? []
        var items: [MediaItem] = []
        for m in all {
            let type = m["type"] as? String
            if type == "photo", let s = m["url"] as? String, let plain = URL(string: s) {
                var urls: [URL] = []
                if var c = URLComponents(string: s) {
                    c.queryItems = (c.queryItems ?? []).filter { $0.name != "name" } + [URLQueryItem(name: "name", value: "orig")]
                    if let u = c.url { urls.append(u) }
                }
                urls.append(plain)
                items.append(.photo(RemoteFile(urls: urls)))
            } else if type == "video" || type == "gif" {
                let variants = ((m["variants"] as? [[String: Any]]) ?? [])
                    .filter { ($0["content_type"] as? String) == "video/mp4" }
                    .sorted { ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0) }
                var urls = variants.compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
                if let s = m["url"] as? String, let u = URL(string: s), !urls.contains(u) { urls.append(u) }
                if !urls.isEmpty { items.append(.video(RemoteFile(urls: urls))) }
            }
        }
        return items
    }
}
