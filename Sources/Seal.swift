import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

// Requests sealed to the server's own key: whatever opens the TLS on the way (Cloudflare, a proxy) sees only sealed
// bytes. The server's half and the format are in seal.py. This file is the same in Pyd and Lyd.

enum Seal {
    /// Where the servers are and their public keys. For these there is no way back to an unsealed request.
    private static let known: [(at: String, key: String)] = {
        var k = [("qerope.me/pyd", "1gTL3BLwr9TPs6IhI3jZJeGq2f9L/j9dVa494LHONmw="),
                 ("pyd.qerope.me", "1gTL3BLwr9TPs6IhI3jZJeGq2f9L/j9dVa494LHONmw="),
                 ("qerope.me/spotube", "9uUoe78s/F+L5wmvaOBLLKyBBaV6///rkl6ZjUXlGkU="),
                 ("qerope.me/lyd", "9uUoe78s/F+L5wmvaOBLLKyBBaV6///rkl6ZjUXlGkU=")]
        #if DEBUG
        if let at = UserDefaults.standard.string(forKey: "sealAt"), let key = UserDefaults.standard.string(forKey: "sealKey") { k.append((at, key)) }
        #endif
        return k
    }()

    struct Target { var base: String, path: String, key: Data }   // base: up to the server's root, path: the rest with its query

    static func target(_ u: URL?) -> Target? {
        guard let u, let host = u.host()?.lowercased(), let scheme = u.scheme else { return nil }
        let port = u.port.map { ":\($0)" } ?? "", path = u.path(percentEncoded: true)
        for (at, key) in known {
            let cut = at.firstIndex(of: "/") ?? at.endIndex, prefix = String(at[cut...])
            guard at[..<cut] == host + port, path.hasPrefix(prefix + "/"), let k = Data(base64Encoded: key) else { continue }
            return Target(base: "\(scheme)://\(host)\(port)\(prefix)",
                          path: path.dropFirst(prefix.count) + (u.query(percentEncoded: true).map { "?" + $0 } ?? ""), key: k)
        }
        return nil
    }

    static let broken = URLError(.cannotDecodeContentData, userInfo: [NSLocalizedDescriptionKey: "The sealed answer was cut short or changed on the way"])
    static let refused = URLError(.secureConnectionFailed, userInfo: [NSLocalizedDescriptionKey: "The server can't open sealed requests from here. Check this device's clock."])

    /// A one-off key for one request, and the two directions it opens.
    static func keys(_ server: Data) throws -> (header: String, up: Box, down: Box) {
        let mine = Curve25519.KeyAgreement.PrivateKey(), pub = mine.publicKey.rawRepresentation
        let shared = try mine.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: server))
        let k = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: pub + server, sharedInfo: Data("seal1".utf8), outputByteCount: 64)
            .withUnsafeBytes { Data($0) }
        return (pub.base64EncodedString(), Box(k.prefix(32)), Box(k.suffix(32)))
    }

    static func hello(_ path: String, method: String? = nil, headers: [String: String]) throws -> Data {
        var h: [String: Any] = ["ts": Date().timeIntervalSince1970, "p": path, "h": headers]
        h["m"] = method
        return try JSONSerialization.data(withJSONObject: h)
    }

    /// ChaCha20-Poly1305 boxes, numbered; the nonce also says whether one is the last.
    struct Box {
        private let key: SymmetricKey
        private var n: UInt64 = 0
        init(_ k: Data) { key = SymmetricKey(data: k) }

        private func nonce(_ last: Bool) throws -> ChaChaPoly.Nonce {
            try .init(data: Data([0, 0, 0]) + withUnsafeBytes(of: n.bigEndian) { Data($0) } + [last ? 1 : 0])
        }
        mutating func seal(_ d: Data, last: Bool = false) throws -> Data {
            let b = try ChaChaPoly.seal(d, using: key, nonce: nonce(last))
            n += 1
            return b.ciphertext + b.tag
        }
        mutating func frame(_ d: Data, last: Bool = false) throws -> Data {
            let b = try seal(d, last: last)
            return withUnsafeBytes(of: UInt32(b.count).bigEndian) { Data($0) } + b
        }
        mutating func open(_ b: Data) throws -> (data: Data, last: Bool) {
            guard b.count >= 16 else { throw Seal.broken }
            for last in [false, true] {
                if let d = try? ChaChaPoly.open(.init(nonce: nonce(last), ciphertext: b.dropLast(16), tag: b.suffix(16)), using: key) {
                    n += 1
                    return (d, last)
                }
            }
            throw Seal.broken
        }
    }

    /// Reads an answer frame by frame from `next(count)`: its head, then each piece of its body.
    static func read(_ down: inout Box, _ next: (Int) throws -> Data, _ body: (Data) throws -> Void) throws -> (status: Int, headers: [String: String]) {
        struct Head: Decodable { var s: Int; var h: [String: String] }
        func frame() throws -> (data: Data, last: Bool) {
            let l = try next(4)
            guard l.count == 4 else { throw broken }
            let n = l.reduce(0) { $0 << 8 | Int($1) }
            guard (16...(8 << 20)).contains(n) else { throw broken }
            let b = try next(n)
            guard b.count == n else { throw broken }
            return try down.open(b)
        }
        let first = try frame()
        let head = try JSONDecoder().decode(Head.self, from: first.data)
        var last = first.last
        while !last {
            let f = try frame()
            last = f.last
            if !f.data.isEmpty { try body(f.data) }
        }
        return (head.s, head.h)
    }
}

/// URLSession's calls, sealed for the servers in `Seal` and as they are for anything else.
struct SealedSession: Sendable {
    let plain: URLSession
    init(_ c: URLSessionConfiguration = .default) { plain = URLSession(configuration: c) }

    func data(for r: URLRequest) async throws -> (Data, URLResponse) { try await upload(for: r, from: r.httpBody ?? Data()) }
    func data(from u: URL) async throws -> (Data, URLResponse) { try await data(for: URLRequest(url: u)) }

    func upload(for r: URLRequest, from body: Data) async throws -> (Data, URLResponse) {
        guard let t = Seal.target(r.url) else {
            return body.isEmpty || r.httpBody != nil ? try await plain.data(for: r) : try await plain.upload(for: r, from: body)
        }
        return try await again(r) {
            var (o, up, down) = try outer(r, t, size: body.count)
            let sealed = try up.hello + Self.frames(&up.box, body)
            o.setValue(nil, forHTTPHeaderField: "Content-Length")
            let (d, resp) = try await plain.upload(for: o, from: sealed)
            return try Self.opened(d, resp, r, &down)
        }
    }

    /// Sealed into a file of its own first, so a big one never has to fit in memory.
    func upload(for r: URLRequest, fromFile file: URL) async throws -> (Data, URLResponse) {
        guard let t = Seal.target(r.url) else { return try await plain.upload(for: r, fromFile: file) }
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        var (o, up, down) = try outer(r, t, size: size)
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sealed")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else { throw URLError(.cannotCreateFile) }
        let i = try FileHandle(forReadingFrom: file), w = try FileHandle(forWritingTo: tmp)
        defer { try? i.close(); try? w.close() }
        try w.write(contentsOf: up.hello)
        var left = size
        repeat {
            try autoreleasepool {
                let d = left > 0 ? try i.read(upToCount: min(left, Self.chunk)) ?? Data() : Data()
                if left > 0, d.isEmpty { throw URLError(.cannotOpenFile) }   // it got shorter meanwhile
                left -= d.count
                try w.write(contentsOf: up.box.frame(d, last: left == 0))
            }
        } while left > 0
        o.setValue(nil, forHTTPHeaderField: "Content-Length")
        let (d, resp) = try await plain.upload(for: o, fromFile: tmp)
        return try Self.opened(d, resp, r, &down)
    }

    func download(from u: URL) async throws -> (URL, URLResponse) { try await download(for: URLRequest(url: u)) }

    /// The caller moves the file away, as with URLSession's own.
    func download(for r: URLRequest) async throws -> (URL, URLResponse) {
        guard let t = Seal.target(r.url) else { return try await plain.download(for: r) }
        return try await again(r) {
            var (o, up, down) = try outer(r, t, size: 0)
            o.httpBody = try up.hello + Self.frames(&up.box, Data())
            let (sealed, resp) = try await plain.download(for: o)
            defer { try? FileManager.default.removeItem(at: sealed) }
            try Self.check(resp)
            let out = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".download")
            guard FileManager.default.createFile(atPath: out.path, contents: nil) else { throw URLError(.cannotCreateFile) }
            do {
                let i = try FileHandle(forReadingFrom: sealed), w = try FileHandle(forWritingTo: out)
                defer { try? i.close(); try? w.close() }
                let head = try Seal.read(&down, { n in try autoreleasepool { try i.read(upToCount: n) ?? Data() } }, { try w.write(contentsOf: $0) })
                return (out, try Self.response(r, head))
            } catch {
                try? FileManager.default.removeItem(at: out)
                throw error
            }
        }
    }

    private static let chunk = 256 << 10

    private static func frames(_ box: inout Seal.Box, _ body: Data) throws -> Data {
        var out = Data(), at = body.startIndex
        repeat {
            let end = min(at + chunk, body.endIndex)
            out += try box.frame(body[at..<end], last: end == body.endIndex)
            at = end
        } while at < body.endIndex
        return out
    }

    private func outer(_ r: URLRequest, _ t: Seal.Target, size: Int) throws -> (URLRequest, (hello: Data, box: Seal.Box), Seal.Box) {
        var (header, up, down) = try Seal.keys(t.key)
        var h = r.allHTTPHeaderFields ?? [:]
        if size > 0 { h["Content-Length"] = String(size) }
        let hello = try up.frame(Seal.hello(t.path, method: r.httpMethod ?? "GET", headers: h))
        var o = r   // keeps its time limit and which networks it may use
        o.url = URL(string: t.base + "/e")
        o.httpMethod = "POST"
        o.httpBody = nil
        o.allHTTPHeaderFields = ["X-Seal": header, "Content-Type": "application/octet-stream"]
        for k in h.keys where !["X-Seal", "Content-Type"].contains(k) { o.setValue(nil, forHTTPHeaderField: k) }
        return (o, (hello, up), down)
    }

    /// The system itself repeats a GET whose kept-open connection turned out dead, but not the POST it is sealed in.
    private func again<T>(_ r: URLRequest, _ go: () async throws -> T) async throws -> T {
        do { return try await go() }
        catch let e as URLError where e.code == .networkConnectionLost && ["GET", "HEAD"].contains(r.httpMethod ?? "GET") { return try await go() }
    }

    /// The outer answer is 200 whenever there is a sealed one inside.
    private static func check(_ resp: URLResponse) throws {
        if (resp as? HTTPURLResponse)?.statusCode == 421 { throw Seal.refused }
    }

    private static func opened(_ d: Data, _ resp: URLResponse, _ r: URLRequest, _ down: inout Seal.Box) throws -> (Data, URLResponse) {
        try check(resp)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return (d, resp) }   // the edge's own: a 502 during a deploy
        var at = d.startIndex, out = Data()
        let head = try Seal.read(&down, { n in defer { at = min(at + n, d.endIndex) }; return d[at..<min(at + n, d.endIndex)] }, { out += $0 })
        return (out, try response(r, head))
    }

    private static func response(_ r: URLRequest, _ head: (status: Int, headers: [String: String])) throws -> URLResponse {
        guard let u = r.url, let h = HTTPURLResponse(url: u, statusCode: head.status, httpVersion: "HTTP/1.1", headerFields: head.headers) else { throw Seal.broken }
        return h
    }
}

/// Plays a file from the server: AVPlayer can't send sealed requests, so it asks here and this fetches the ranges.
final class SealedAsset: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let session: SealedSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = nil
        c.timeoutIntervalForRequest = 60
        return SealedSession(c)
    }()
    nonisolated(unsafe) private static var handle = 0
    private static let first = 256 << 10, chunk = 1 << 20
    private let request: URLRequest
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var start: (data: Data, size: Int64, type: String?)?   // the first piece answers both opening questions

    static func make(_ url: URL, headers: [String: String] = [:]) -> AVURLAsset {
        guard Seal.target(url) != nil, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        c.scheme = "sealed"
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let a = AVURLAsset(url: c.url!), me = SealedAsset(r)
        a.resourceLoader.setDelegate(me, queue: DispatchQueue(label: "sealed.asset"))
        objc_setAssociatedObject(a, &handle, me, .OBJC_ASSOCIATION_RETAIN)   // the loader itself doesn't keep it
        return a
    }

    private init(_ r: URLRequest) { request = r }

    private func get(_ from: Int64, _ count: Int) async throws -> (data: Data, size: Int64, type: String?) {
        var r = request
        r.setValue("bytes=\(from)-\(from + Int64(count) - 1)", forHTTPHeaderField: "Range")
        let (d, resp) = try await Self.session.data(for: r)
        guard let h = resp as? HTTPURLResponse, h.statusCode == 206,
              let size = h.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int64($0) })
        else { throw URLError(.badServerResponse) }
        return (d, size, h.mimeType)
    }

    private func opening() async throws -> (data: Data, size: Int64, type: String?) {
        if let s = lock.withLock({ start }) { return s }
        let s = try await get(0, Self.first)
        lock.withLock { start = s }
        return s
    }

    func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource q: AVAssetResourceLoadingRequest) -> Bool {
        nonisolated(unsafe) let q = q
        let id = ObjectIdentifier(q)
        let t = Task {
            do {
                let s = try await opening()
                if let i = q.contentInformationRequest {
                    i.contentType = s.type.flatMap { UTType(mimeType: $0)?.identifier }
                    i.contentLength = s.size
                    i.isByteRangeAccessSupported = true
                }
                if let d = q.dataRequest {
                    var at = d.currentOffset
                    let end = d.requestsAllDataToEndOfResource ? s.size : min(s.size, d.requestedOffset + Int64(d.requestedLength))
                    while at < end, !Task.isCancelled {
                        let piece = at < Int64(s.data.count) ? s.data.dropFirst(Int(at)).prefix(Int(min(end - at, Int64(Self.chunk))))
                                                             : try await get(at, Int(min(end - at, Int64(Self.chunk)))).data
                        if piece.isEmpty { throw URLError(.badServerResponse) }
                        if Task.isCancelled { break }
                        d.respond(with: Data(piece))
                        at += Int64(piece.count)
                    }
                }
                if !Task.isCancelled { q.finishLoading() }
            } catch { if !Task.isCancelled { q.finishLoading(with: error) } }
            lock.withLock { tasks[id] = nil }
        }
        lock.withLock { tasks[id] = t }
        return true
    }

    func resourceLoader(_ l: AVAssetResourceLoader, didCancel q: AVAssetResourceLoadingRequest) {
        lock.withLock { tasks.removeValue(forKey: ObjectIdentifier(q)) }?.cancel()
    }

    deinit { for t in tasks.values { t.cancel() } }
}
