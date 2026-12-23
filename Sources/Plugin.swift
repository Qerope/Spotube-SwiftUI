import Foundation
import JavaScriptCore
import Observation
import CryptoKit
import WebKit

/// Plugin = one JS file defining `const plugin = { name, version, author, abilities: [...], ... }`. See README.
@MainActor final class JSPlugin: Identifiable {
    let id: String, name: String, version: String, abilities: [String], file: URL
    private let ctx = JSContext()!

    init(file: URL) throws {
        self.file = file
        let src = try String(contentsOf: file, encoding: .utf8)
        ctx.exceptionHandler = { _, e in print("[plugin]", e?.toString() ?? "") }
        let fetch: @convention(block) (String, String, JSValue) -> Void = { url, opts, cb in
            guard let u = URL(string: url) else { cb.call(withArguments: [0, "", "bad url"]); return }
            var r = URLRequest(url: u)
            let o = (try? JSONSerialization.jsonObject(with: Data(opts.utf8))) as? [String: Any] ?? [:]
            r.httpMethod = o["method"] as? String ?? "GET"
            (o["headers"] as? [String: String])?.forEach { r.setValue($1, forHTTPHeaderField: $0) }
            if let b = o["body"] as? String { r.httpBody = Data(b.utf8) }
            if r.value(forHTTPHeaderField: "Cookie") != nil { r.httpShouldHandleCookies = false }
            URLSession.shared.dataTask(with: r) { d, resp, err in
                let h = resp as? HTTPURLResponse, s = h?.statusCode ?? 0, retry = h?.value(forHTTPHeaderField: "Retry-After") ?? ""
                let body = d.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                DispatchQueue.main.async { cb.call(withArguments: [s, body, err?.localizedDescription ?? NSNull(), retry]) }
            }.resume()
        }
        let sleep: @convention(block) (Double, JSValue) -> Void = { ms, cb in
            DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { cb.call(withArguments: []) }
        }
        let pid = file.deletingPathExtension().lastPathComponent
        let get: @convention(block) (String) -> Any = { PluginStorage.get(pid, $0) ?? NSNull() }
        let set: @convention(block) (String, String) -> Void = { k, v in MainActor.assumeIsolated { PluginStorage.set(pid, k, v.isEmpty ? nil : v) } }
        let srvAvail: @convention(block) () -> Bool = { MainActor.assumeIsolated { Cloud.shared.enabled } }
        let srvAudio: @convention(block) (String, JSValue) -> Void = { id, cb in
            Task { @MainActor in
                do {
                    let u = try await Cloud.shared.prepareAudio(id)
                    let r = try JSONSerialization.data(withJSONObject: ["url": u.absoluteString, "key": "yt-" + id])
                    cb.call(withArguments: [String(data: r, encoding: .utf8)!, NSNull()])
                } catch { cb.call(withArguments: [NSNull(), error.localizedDescription]) }
            }
        }
        let hmac: @convention(block) (String, String, String) -> String = { algo, k, d in
            let key = SymmetricKey(data: Data(hex: k)), msg = Data(hex: d)
            switch algo {
            case "sha256": return Data(HMAC<SHA256>.authenticationCode(for: msg, using: key)).hex
            case "sha512": return Data(HMAC<SHA512>.authenticationCode(for: msg, using: key)).hex
            default: return Data(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: key)).hex
            }
        }
        let cookie: @convention(block) (String, String, JSValue) -> Void = { url, name, cb in
            Task { @MainActor in
                do { cb.call(withArguments: [try await WebLogin.shared.cookie(url: url, name: name), NSNull()]) }
                catch { cb.call(withArguments: [NSNull(), error.localizedDescription]) }
            }
        }
        #if os(macOS)
        let ytdlp: @convention(block) (String, JSValue) -> Void = { url, cb in
            Task { @MainActor in
                do { cb.call(withArguments: [try await YtDlp.audio(url).absoluteString, NSNull()]) }
                catch { cb.call(withArguments: [NSNull(), error.localizedDescription]) }
            }
        }
        if YtDlp.bin != nil { ctx.setObject(ytdlp, forKeyedSubscript: "__ytdlp" as NSString) }
        #endif
        ctx.setObject(srvAvail, forKeyedSubscript: "__srvAvail" as NSString)
        ctx.setObject(srvAudio, forKeyedSubscript: "__srvAudio" as NSString)
        ctx.setObject(hmac, forKeyedSubscript: "__hmac" as NSString)
        ctx.setObject(cookie, forKeyedSubscript: "__cookie" as NSString)
        ctx.setObject(sleep, forKeyedSubscript: "__sleep" as NSString)
        ctx.setObject(fetch, forKeyedSubscript: "__fetch" as NSString)
        ctx.setObject(get, forKeyedSubscript: "__lsGet" as NSString)
        ctx.setObject(set, forKeyedSubscript: "__lsSet" as NSString)
        ctx.evaluateScript("""
        globalThis.console={log:(...a)=>{}};
        globalThis.fetch=(u,o={})=>new Promise((res,rej)=>__fetch(String(u),JSON.stringify(o),(s,b,e,ra)=>e?rej(new Error(e)):res({status:s,ok:s<400,retryAfter:Number(ra)||0,text:async()=>b,json:async()=>JSON.parse(b)})));
        globalThis.sleep=ms=>new Promise(r=>__sleep(ms,()=>r()));
        globalThis.localStorage={getItem:k=>__lsGet(k),setItem:(k,v)=>__lsSet(k,String(v)),removeItem:k=>__lsSet(k,"")};
        globalThis.ytdlp=typeof __ytdlp==="function"?{audio:u=>new Promise((res,rej)=>__ytdlp(String(u),(v,e)=>e?rej(new Error(e)):res(v)))}:null;
        globalThis.crypto={hmac:(a,kHex,dHex)=>__hmac(a,kHex,dHex)};
        globalThis.server={available:()=>__srvAvail(),audio:id=>new Promise((res,rej)=>__srvAudio(String(id),(v,e)=>e?rej(new Error(e)):res(JSON.parse(v))))};
        globalThis.webview={cookie:(u,n)=>new Promise((res,rej)=>__cookie(u,n,(v,e)=>e?rej(new Error(e)):res(v)))};
        """)
        ctx.evaluateScript(src + "\n;globalThis.plugin=plugin;")
        ctx.evaluateScript("globalThis.__call=(n,a,cb)=>Promise.resolve().then(()=>plugin[n](...JSON.parse(a))).then(r=>cb(JSON.stringify(r??null),null),e=>cb(null,String(e)));")
        guard let p = ctx.objectForKeyedSubscript("plugin"), !p.isUndefined else { throw URLError(.cannotParseResponse) }
        id = pid
        name = p.forProperty("name").toString()
        version = p.forProperty("version").isUndefined ? "?" : p.forProperty("version").toString()
        abilities = p.forProperty("abilities").toArray() as? [String] ?? []
    }

    func has(_ fn: String) -> Bool { ctx.evaluateScript("typeof plugin.\(fn)==='function'").toBool() }

    /// Calls `plugin[fn](...args)`; fails after `timeout` seconds instead of hanging the UI forever.
    func call<T: Decodable>(_ fn: String, _ args: [Any] = [], timeout: Double = 200) async throws -> T {
        let a = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        let once = CallOnce(), name = self.name
        let json: String = try await withCheckedThrowingContinuation { c in
            let cb: @convention(block) (JSValue, JSValue) -> Void = { r, e in
                guard !once.done else { return }
                once.done = true
                if !e.isNull { c.resume(throwing: NSError(domain: name, code: 1, userInfo: [NSLocalizedDescriptionKey: e.toString()!])) }
                else { c.resume(returning: r.toString()) }
            }
            ctx.objectForKeyedSubscript("__call").call(withArguments: [fn, a, unsafeBitCast(cb, to: AnyObject.self)])
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !once.done else { return }
                once.done = true
                c.resume(throwing: NSError(domain: name, code: 2, userInfo: [NSLocalizedDescriptionKey: "\(name): \(fn) timed out"]))
            }
        }
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
}

@MainActor @Observable final class PluginManager {
    static let shared = PluginManager()
    var plugins: [JSPlugin] = []
    /// Bumped when a login arrives (locally or synced from another device) so views reload.
    var revision = 0
    var metadataID = UserDefaults.standard.string(forKey: "metaPlugin") { didSet { UserDefaults.standard.set(metadataID, forKey: "metaPlugin") } }
    var audioID = UserDefaults.standard.string(forKey: "audioPlugin") { didSet { UserDefaults.standard.set(audioID, forKey: "audioPlugin") } }
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Plugins")

    var metadata: JSPlugin? { plugins.first { $0.id == metadataID } ?? preferred("metadata") }
    var audio: JSPlugin? { plugins.first { $0.id == audioID } ?? preferred("audio") }
    /// Default choice: any real plugin before the bundled iTunes previews sample.
    private func preferred(_ ability: String) -> JSPlugin? {
        let c = plugins.filter { $0.abilities.contains(ability) }
        return c.first { $0.id != "itunes" } ?? c.first
    }

    private init() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in Bundle.main.urls(forResourcesWithExtension: "js", subdirectory: nil) ?? [] {
            let dst = dir.appending(path: f.lastPathComponent)
            try? FileManager.default.removeItem(at: dst); try? FileManager.default.copyItem(at: f, to: dst)
        }
        reload()
    }

    func reload() {
        plugins = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "js" }.sorted { $0.path < $1.path }.compactMap { try? JSPlugin(file: $0) }
    }

    func install(from url: URL) async throws {
        let data: Data
        if url.isFileURL { _ = url.startAccessingSecurityScopedResource(); defer { url.stopAccessingSecurityScopedResource() }; data = try Data(contentsOf: url) }
        else { data = try await URLSession.shared.data(from: url).0 }
        try data.write(to: dir.appending(path: url.deletingPathExtension().lastPathComponent + ".js"))
        reload()
    }

    func remove(_ p: JSPlugin) { try? FileManager.default.removeItem(at: p.file); reload() }
}

extension Data {
    init(hex: String) {
        var d = Data(), i = hex.startIndex
        while let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex), i < j { d.append(UInt8(hex[i..<j], radix: 16) ?? 0); i = j }
        self = d
    }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Native webview used by plugins for login: opens `url`, resolves once cookie `name` appears.
@MainActor @Observable final class WebLogin: NSObject, WKNavigationDelegate {
    static let shared = WebLogin()
    var url: URL?
    @ObservationIgnored private var name = ""
    @ObservationIgnored private var cont: CheckedContinuation<String, Error>?
    @ObservationIgnored let web = WKWebView(frame: .zero, configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); return c }())

    func cookie(url: String, name: String) async throws -> String {
        cont?.resume(throwing: CancellationError())
        self.name = name; web.navigationDelegate = self
        return try await withCheckedThrowingContinuation { c in
            cont = c; self.url = URL(string: url); web.load(URLRequest(url: self.url!))
        }
    }
    func cancel() { url = nil; cont?.resume(throwing: CancellationError()); cont = nil }
    nonisolated func webView(_ w: WKWebView, didFinish _: WKNavigation!) { Task { @MainActor in check() } }
    nonisolated func webView(_ w: WKWebView, didCommit _: WKNavigation!) { Task { @MainActor in check() } }
    private func check() {
        web.configuration.websiteDataStore.httpCookieStore.getAllCookies { cs in
            Task { @MainActor in
                guard let v = cs.first(where: { $0.name == self.name })?.value, let c = self.cont else { return }
                self.cont = nil; self.url = nil; c.resume(returning: v)
            }
        }
    }
}

#if os(macOS)
/// Host helper: downloads a YouTube video's m4a audio with yt-dlp into the audio cache.
@MainActor enum YtDlp {
    static let bin = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first { FileManager.default.isExecutableFile(atPath: $0) }
    private static var inflight: [String: Task<URL, Error>] = [:]

    static func audio(_ url: String) async throws -> URL {
        guard let bin else { throw NSError(domain: "yt-dlp", code: 1, userInfo: [NSLocalizedDescriptionKey: "yt-dlp not installed (brew install yt-dlp deno)"]) }
        let id = URLComponents(string: url)?.queryItems?.first { $0.name == "v" }?.value ?? UUID().uuidString
        let dst = AudioCache.path("yt-\(id)")
        if FileManager.default.fileExists(atPath: dst.path) { return dst }
        if let t = inflight[id] { return try await t.value }
        let tmp = AudioCache.dir.appending(path: "yt-\(id).dl.m4a")
        let task = Task.detached { () throws -> URL in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: bin)
            p.arguments = ["-q", "--no-warnings", "--no-playlist", "--no-part", "--force-overwrites", "-N", "4",
                           "-f", "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]", "-o", tmp.path, url]
            p.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": NSHomeDirectory()]
            let err = Pipe(); p.standardError = err; p.standardOutput = FileHandle.nullDevice
            try p.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 90) { if p.isRunning { p.terminate() } }
            p.waitUntilExit()
            guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: tmp.path) else {
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .split(separator: "\n").last { $0.contains("ERROR") }.map(String.init) ?? "exit \(p.terminationStatus)"
                throw NSError(domain: "yt-dlp", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
            }
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
            AudioCache.trim()
            return dst
        }
        inflight[id] = task
        defer { inflight[id] = nil }
        let f = try await task.value
        // Share with the server cache so the iPhone gets this song instantly.
        Task { await Cloud.shared.share(videoId: id, file: f) }
        return f
    }
}
#endif

/// Plugin `localStorage`. Logins and YouTube matches sync to your other devices through the server.
@MainActor enum PluginStorage {
    static func get(_ pid: String, _ k: String) -> String? { UserDefaults.standard.string(forKey: "pl.\(pid).\(k)").flatMap { $0.isEmpty ? nil : $0 } }
    static func synced(_ k: String) -> Bool { k == "sp_dc" || k.hasPrefix("m2:") || k.hasPrefix("bad:") }

    static func set(_ pid: String, _ k: String, _ v: String?, sync: Bool = true) {
        guard get(pid, k) != v else { return }
        UserDefaults.standard.set(v ?? "", forKey: "pl.\(pid).\(k)")
        if sync, synced(k) { Cloud.shared.record("plugin", "\(pid)/\(k)", v.map { .string($0) }) }
    }

    static func setup() {
        Cloud.shared.handlers["plugin"] = { ch in
            let parts = ch.key.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, synced(parts[1]) else { return }
            let v = ch.deleted ? nil : ch.value?.string
            guard get(parts[0], parts[1]) != v else { return }
            set(parts[0], parts[1], v, sync: false)
            if parts[1] == "sp_dc" {
                set(parts[0], "tok", nil, sync: false)
                PluginManager.shared.revision += 1
                Task { v == nil ? Library.shared.clearSpotify() : await Library.shared.refreshSpotify() }
            }
        }
        // First time on a server: upload what this device already has (e.g. the Mac's Spotify login, matches).
        let flag = "cloud.bootstrapped." + Cloud.shared.url
        guard Cloud.shared.enabled, !UserDefaults.standard.bool(forKey: flag) else { return }
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.hasPrefix("pl.") {
            let parts = key.dropFirst(3).split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, synced(parts[1]), let v = value as? String, !v.isEmpty else { continue }
            Cloud.shared.record("plugin", "\(parts[0])/\(parts[1])", .string(v))
        }
        UserDefaults.standard.set(true, forKey: flag)
    }
}

private final class CallOnce { var done = false }
