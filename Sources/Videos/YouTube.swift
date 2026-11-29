import Foundation
import CryptoKit

// Videos: a minimal port of SmartTube (github.com/milika/SmartTubeIOS, GPL-3.0) — InnerTube search / channels,
// HLS playback through the iOS and visionOS clients (no signature deciphering, no ads), SponsorBlock and DeArrow.
// Everything here is only touched once the Videos tab is opened, so music playback pays nothing for it.

struct YTVideo: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var channel: String
    var channelId: String?
    var duration: String?
    var meta: String?           // "1.2M views · 3 days ago"
    var published: Date?
    var thumb: String { "https://i.ytimg.com/vi/\(id)/hqdefault.jpg" }
}

struct YTChannel: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var avatar: String?
}

struct YTStream {
    var url: URL
    var title: String
    var channel: String
    var channelId: String?
    var description: String
    var views: Int?
    var length: Double?
    var live: Bool
}

struct YTPage<T> { var items: [T]; var continuation: String? }

enum YouTube {
    private static let key = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"   // public InnerTube key (also in yt-dlp)
    private static let web: [String: Any] = ["clientName": "WEB", "clientVersion": "2.20260708.00.00", "hl": "en", "gl": "US"]
    private static let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()

    struct Failure: LocalizedError { var errorDescription: String? }

    private static func post(_ url: String, _ body: [String: Any], headers: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (d, resp) = try await session.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { throw Failure(errorDescription: "YouTube didn't answer (\((resp as? HTTPURLResponse)?.statusCode ?? 0))") }
        return j
    }

    private static func webPost(_ endpoint: String, _ body: [String: Any]) async throws -> [String: Any] {
        var b = body; b["context"] = ["client": web]
        return try await post("https://www.youtube.com/youtubei/v1/\(endpoint)?key=\(key)&prettyPrint=false", b,
                              headers: ["User-Agent": safariUA, "Origin": "https://www.youtube.com"])
    }

    // MARK: Browse

    static func search(_ q: String, continuation: String? = nil) async throws -> (videos: YTPage<YTVideo>, channels: [YTChannel]) {
        let j = try await webPost("search", continuation.map { ["continuation": $0] } ?? ["query": q])
        return (YTPage(items: videos(in: j), continuation: token(in: j)), continuation == nil ? channels(in: j) : [])
    }

    /// A channel's videos tab (newest first) and its name / avatar.
    static func channel(_ id: String, continuation: String? = nil) async throws -> (channel: YTChannel?, videos: YTPage<YTVideo>) {
        let j = try await webPost("browse", continuation.map { ["continuation": $0] } ?? ["browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA"])
        var ch: YTChannel?
        if let m = all(j, "channelMetadataRenderer").first as? [String: Any] {
            let av = ((m["avatar"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?.last?["url"] as? String
            ch = YTChannel(id: id, name: m["title"] as? String ?? "", avatar: av)
        }
        var vs = videos(in: j)
        if let ch { for i in vs.indices { vs[i].channel = ch.name; vs[i].channelId = id } }
        return (ch, YTPage(items: vs, continuation: token(in: j)))
    }

    /// Latest uploads from the channel's RSS feed (cheap, no InnerTube) for the subscriptions feed.
    static func feed(_ channelId: String) async throws -> [YTVideo] {
        var r = URLRequest(url: URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)")!)
        r.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        let (d, resp) = try await session.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: "Feed unavailable") }
        return RSS.parse(d, channelId: channelId)
    }

    // MARK: Playback

    /// An HLS stream AVPlayer plays as-is. iOS client first (SmartTube's primary), then visionOS (yt-dlp's JS-less client).
    static func stream(_ id: String) async throws -> YTStream {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osv = "\(os.majorVersion).\(os.minorVersion)"
        let iosUA = "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS \(osv.replacingOccurrences(of: ".", with: "_")) like Mac OS X;)"
        let clients: [(url: String, client: [String: Any], headers: [String: String])] = [
            ("https://youtubei.googleapis.com/youtubei/v1/player?key=\(key)",
             ["clientName": "iOS", "clientVersion": "21.26.4", "deviceMake": "Apple", "deviceModel": "iPhone16,2",
              "osName": "iPhone", "osVersion": osv, "hl": "en", "gl": "US"],
             ["User-Agent": iosUA, "X-YouTube-Client-Name": "5", "X-YouTube-Client-Version": "21.26.4"]),
            ("https://www.youtube.com/youtubei/v1/player?key=\(key)&prettyPrint=false",
             ["clientName": "VISIONOS", "clientVersion": "1.02", "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
              "userAgent": safariUA, "osName": "visionOS", "osVersion": "26.5.23O471"],
             ["User-Agent": safariUA, "Origin": "https://www.youtube.com", "X-YouTube-Client-Name": "101", "X-YouTube-Client-Version": "1.02"]),
        ]
        var reason = "This video can't be played"
        for c in clients {
            let body: [String: Any] = ["context": ["client": c.client], "videoId": id, "racyCheckOk": true, "contentCheckOk": true,
                                       "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]]]
            guard let j = try? await post(c.url, body, headers: c.headers) else { continue }
            let ps = j["playabilityStatus"] as? [String: Any]
            if let r = ps?["reason"] as? String { reason = r }
            guard let hls = (j["streamingData"] as? [String: Any])?["hlsManifestUrl"] as? String, let u = URL(string: hls),
                  let d = j["videoDetails"] as? [String: Any] else { continue }
            return YTStream(url: u, title: d["title"] as? String ?? "", channel: d["author"] as? String ?? "",
                            channelId: d["channelId"] as? String, description: d["shortDescription"] as? String ?? "",
                            views: Int(d["viewCount"] as? String ?? ""), length: Double(d["lengthSeconds"] as? String ?? ""),
                            live: d["isLiveContent"] as? Bool == true && d["isLive"] as? Bool == true)
        }
        throw Failure(errorDescription: reason)
    }

    // MARK: SponsorBlock / DeArrow (sponsor.ajay.app)

    struct Segment: Hashable { var start: Double; var end: Double; var category: String }
    static let sponsorCategories = ["sponsor", "selfpromo", "interaction", "intro", "outro", "preview", "music_offtopic", "filler"]

    /// Uses the hashed-prefix API, so the server never learns which video is being watched.
    static func segments(_ id: String, categories: [String]) async -> [Segment] {
        guard !categories.isEmpty else { return [] }
        let prefix = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined().prefix(4)
        let cats = (try? String(data: JSONSerialization.data(withJSONObject: categories), encoding: .utf8)) ?? "[]"
        var c = URLComponents(string: "https://sponsor.ajay.app/api/skipSegments/\(prefix)")!
        c.queryItems = [URLQueryItem(name: "categories", value: cats)]
        guard let u = c.url, let (d, _) = try? await session.data(from: u),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
              let mine = arr.first(where: { $0["videoID"] as? String == id }) else { return [] }
        return (mine["segments"] as? [[String: Any]] ?? []).compactMap { s in
            guard let r = s["segment"] as? [Double], r.count == 2, (s["actionType"] as? String ?? "skip") == "skip" else { return nil }
            return Segment(start: r[0], end: r[1], category: s["category"] as? String ?? "sponsor")
        }
    }

    /// DeArrow's community title, when there is one better than the original.
    static func betterTitle(_ id: String) async -> String? {
        guard let u = URL(string: "https://sponsor.ajay.app/api/branding?videoID=\(id)"),
              let (d, _) = try? await session.data(from: u),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = (j["titles"] as? [[String: Any]])?.first,
              t["original"] as? Bool != true, (t["votes"] as? Int ?? 0) >= 0 || t["locked"] as? Bool == true,
              let title = t["title"] as? String else { return nil }
        return title.replacingOccurrences(of: ">", with: "")   // DeArrow marks "don't auto-format" with a leading '>'
    }

    // MARK: Parsing (videoRenderer and the newer lockupViewModel)

    private static func all(_ o: Any, _ key: String) -> [Any] {
        var out: [Any] = []
        func walk(_ o: Any) {
            if let d = o as? [String: Any] { for (k, v) in d { if k == key { out.append(v) } else { walk(v) } } }
            else if let a = o as? [Any] { a.forEach(walk) }
        }
        walk(o); return out
    }

    private static func text(_ o: Any?) -> String? {
        guard let d = o as? [String: Any] else { return nil }
        if let s = d["simpleText"] as? String { return s }
        if let s = d["content"] as? String { return s }
        if let runs = d["runs"] as? [[String: Any]] { return runs.compactMap { $0["text"] as? String }.joined() }
        return nil
    }

    private static func token(in j: [String: Any]) -> String? {
        all(j, "continuationCommand").compactMap { ($0 as? [String: Any])?["token"] as? String }.last
    }

    private static func videos(in j: [String: Any]) -> [YTVideo] {
        var seen = Set<String>(), out: [YTVideo] = []
        for v in all(j, "videoRenderer").compactMap({ $0 as? [String: Any] }) {
            guard let id = v["videoId"] as? String, seen.insert(id).inserted else { continue }
            let owner = (v["ownerText"] as? [String: Any])?["runs"] as? [[String: Any]]
            let cid = ((owner?.first?["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
            let meta = [text(v["shortViewCountText"]) ?? text(v["viewCountText"]), text(v["publishedTimeText"])].compactMap { $0 }
            out.append(YTVideo(id: id, title: text(v["title"]) ?? "", channel: owner?.first?["text"] as? String ?? "",
                               channelId: cid, duration: text(v["lengthText"]), meta: meta.joined(separator: " · ")))
        }
        for l in all(j, "lockupViewModel").compactMap({ $0 as? [String: Any] }) {
            guard l["contentType"] as? String == "LOCKUP_CONTENT_TYPE_VIDEO", let id = l["contentId"] as? String,
                  seen.insert(id).inserted,
                  let m = (l["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any] else { continue }
            let rows = all(m, "metadataParts").compactMap { $0 as? [[String: Any]] }
                .map { $0.compactMap { text($0["text"]) } }
            let dur = all(l, "thumbnailBadgeViewModel").compactMap { ($0 as? [String: Any])?["text"] as? String }.first
            let cid = all(m, "browseEndpoint").compactMap { ($0 as? [String: Any])?["browseId"] as? String }.first
            // One row is the channel name only when the video isn't on its own channel page.
            let channel = rows.count > 1 ? rows[0].first ?? "" : ""
            out.append(YTVideo(id: id, title: text(m["title"]) ?? "", channel: channel, channelId: cid, duration: dur,
                               meta: (rows.last ?? []).joined(separator: " · ")))
        }
        return out
    }

    private static func channels(in j: [String: Any]) -> [YTChannel] {
        all(j, "channelRenderer").compactMap { $0 as? [String: Any] }.compactMap { c in
            guard let id = c["channelId"] as? String else { return nil }
            var av = ((c["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?.last?["url"] as? String
            if let a = av, a.hasPrefix("//") { av = "https:" + a }
            return YTChannel(id: id, name: text(c["title"]) ?? "", avatar: av)
        }
    }
}

/// The few fields of a YouTube channel RSS feed the subscriptions feed needs.
private final class RSS: NSObject, XMLParserDelegate {
    private var out: [YTVideo] = [], cur: [String: String]? = nil, el = "", buf = ""
    private let channelId: String
    private static let iso = ISO8601DateFormatter()
    private init(_ c: String) { channelId = c }

    static func parse(_ d: Data, channelId: String) -> [YTVideo] {
        let r = RSS(channelId), p = XMLParser(data: d)
        p.delegate = r; p.parse()
        return r.out
    }
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        if e == "entry" { cur = [:] }
        if e == "media:statistics", let v = a["views"] { cur?["views"] = v }
        el = e; buf = ""
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { buf += s }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if cur != nil, ["yt:videoId", "title", "published", "name"].contains(e), cur?[e] == nil { cur?[e] = buf.trimmingCharacters(in: .whitespacesAndNewlines) }
        if e == "entry", let c = cur, let id = c["yt:videoId"] {
            let views = Int(c["views"] ?? "").map { "\($0.formatted(.number.notation(.compactName))) views" }
            out.append(YTVideo(id: id, title: c["title"] ?? "", channel: c["name"] ?? "", channelId: channelId,
                               meta: views, published: c["published"].flatMap { RSS.iso.date(from: $0) }))
            cur = nil
        }
    }
}
