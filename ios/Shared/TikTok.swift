import Foundation

/// Uses the same Cloudflare helper as the website: it asks MusicallyDown for the
/// HD file from before TikTok's compression, and reads photo posts from TikTok itself.
enum TikTok {
    static let helper = URL(string: "https://asafa.metesahin10.workers.dev/")!

    static func extract(_ link: URL) async throws -> Extraction {
        var c = URLComponents(url: helper, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        let o = try await Net.json(Net.request(c.url!))
        guard o["ok"] as? Bool == true else {
            throw AppError((o["error"] as? String) ?? "The TikTok helper couldn't get this post")
        }
        let headers = ["User-Agent": Net.desktopUA, "Referer": "https://www.tiktok.com/"]

        if (o["type"] as? String) == "photo" {
            let images = (o["images"] as? [[String]]) ?? []
            let items: [MediaItem] = images.compactMap { list in
                let urls = list.compactMap(URL.init(string:))
                return urls.isEmpty ? nil : .photo(RemoteFile(urls: urls, headers: headers))
            }
            guard !items.isEmpty else { throw AppError("This photo post has no pictures") }
            return Extraction(items: items, note: "full-size photos")
        }

        var urls: [URL] = []
        for key in ["direct", "proxied"] {
            if let s = o[key] as? String, let u = URL(string: s), !urls.contains(u) { urls.append(u) }
        }
        guard let first = urls.first else { throw AppError("MusicallyDown gave no video link") }
        // last resort: stream it through the helper
        var p = URLComponents(url: helper, resolvingAgainstBaseURL: false)!
        p.queryItems = [URLQueryItem(name: "file", value: first.absoluteString)]
        if let u = p.url { urls.append(u) }

        let hd = (o["hd"] as? Bool) ?? false
        return Extraction(items: [.video(RemoteFile(urls: urls, headers: headers))],
                          note: hd ? "HD original" : "HD wasn't offered, saved best available")
    }
}
