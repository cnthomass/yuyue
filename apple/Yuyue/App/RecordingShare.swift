import AVFoundation
import Foundation
import Network
import YuyueCore

/// 局域网传录音: the map of a recording syncs, its files don't. A Mac with the recording offers
/// it on the local network (Bonjour `_yuyue-rec._tcp`); a phone that has the map but not the
/// files finds it and takes them over, a piece at a time, then brings them in as the same
/// recording (its id is the files' own), so the map and the progress are there already.
///
/// Only this person's devices: requests prove knowledge of the secret shared through 同步 with
/// signed HMAC v2 headers (legacy `token` header accepted from older peers); others are refused.
nonisolated enum RecordingShare {
    static let type = "_yuyue-rec._tcp"
    /// Each piece asked for.
    static let piece = 8 << 20
}

private enum TakeError: Error {
    case invalidName
}

#if os(macOS)
/// The Mac's side: answers who has which recording, and hands out pieces of its files.
@MainActor final class RecordingServer {
    static let shared = RecordingServer()
    private var listener: NWListener?
    private var core: YuyueCore?
    private var dataDir: URL?
    private var nonces: [String: Int64] = [:]

    /// Records a v2 nonce for 10 minutes; false if it was already used.
    fileprivate func useNonce(_ nonce: String, now: Int64) -> Bool {
        nonces = nonces.filter { now - $0.value < 600_000 }
        if nonces[nonce] != nil { return false }
        nonces[nonce] = now
        return true
    }

    func start(core: YuyueCore, dataDir: URL) {
        guard listener == nil, let token = try? core.lanToken() else { return }
        self.core = core
        self.dataDir = dataDir
        let parameters = NWParameters.tcp
        guard let l = try? NWListener(using: parameters) else { return }
        l.service = NWListener.Service(name: Library.deviceName, type: RecordingShare.type)
        l.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated { self.map { ShareExchange(connection: c, token: token, core: core, server: $0).start() } }
        }
        l.start(queue: .main)
        listener = l
    }

    /// The answer to one request.
    fileprivate func respond(path: String, query: [String: String]) -> (Int, String, Data) {
        guard let core, let id = query["id"] else { return (404, "application/json", Data()) }
        guard let rec = try? core.audioRecording(bookId: id) else { return (404, "application/json", Data()) }
        switch path {
        case "/has":
            let files = rec.files.map { f -> [String: Any] in
                let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
                return ["name": URL(filePath: f.path).lastPathComponent, "size": size, "seconds": f.seconds]
            }
            let title = (try? core.book(id: id).summary.title) ?? ""
            let body = (try? JSONSerialization.data(withJSONObject: ["title": title, "files": files])) ?? Data()
            return (200, "application/json", body)
        case "/piece":
            guard let n = query["n"].flatMap(Int.init), rec.files.indices.contains(n),
                  let from = query["from"].flatMap(UInt64.init),
                  let h = try? FileHandle(forReadingFrom: URL(filePath: rec.files[n].path)) else { return (404, "application/json", Data()) }
            defer { try? h.close() }
            try? h.seek(toOffset: from)
            let data = (try? h.read(upToCount: RecordingShare.piece)) ?? Data()
            return (200, "application/octet-stream", data)
        default:
            return (404, "application/json", Data())
        }
    }
}

/// One request on one connection.
private final class ShareExchange {
    let connection: NWConnection
    let token: String
    let core: YuyueCore
    weak var server: RecordingServer?
    private var buffer = Data()

    init(connection: NWConnection, token: String, core: YuyueCore, server: RecordingServer) {
        self.connection = connection
        self.token = token
        self.core = core
        self.server = server
    }

    func start() {
        connection.start(queue: .main)
        read()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, complete, error in
            MainActor.assumeIsolated {
                if let data { self.buffer.append(data) }
                if error != nil || self.buffer.count > 64 << 10 { return self.connection.cancel() }
                guard let end = self.buffer.firstRange(of: Data("\r\n\r\n".utf8)) else { return complete ? self.connection.cancel() : self.read() }
                let head = String(decoding: self.buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let parts = head.first?.split(separator: " ") ?? []
                var headers: [String: String] = [:]
                for line in head.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let method = (parts.first.map(String.init) ?? "GET").uppercased()
                let rawTarget = parts.count >= 2 ? String(parts[1]) : ""
                let ts = headers["x-yuyue-ts"].flatMap(Int64.init)
                let nonce = headers["x-yuyue-nonce"]
                let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
                let legacyOk = headers["x-yuyue-token"] == self.token
                var proofContext: (ts: Int64, nonce: String, method: String, target: String)? = nil
                if headers["x-yuyue-auth"] == "v2",
                   let ts, let nonce, !nonce.isEmpty, nonce.count <= 128,
                   let proof = headers["x-yuyue-proof"],
                   ts >= now - 300_000, ts <= now + 300_000,
                   (try? self.core.lanAuthVerify(role: "client", timestampMs: ts, nonce: nonce, method: method, target: rawTarget, proof: proof)) == true,
                   let server = self.server, server.useNonce(nonce, now: now) {
                    // Sign a server proof ONLY for authenticated v2 requests (never a signing oracle on 403).
                    proofContext = (ts, nonce, method, rawTarget)
                }
                guard parts.count >= 2, (legacyOk || proofContext != nil), let target = URLComponents(string: rawTarget) else {
                    return self.send(403, "text/plain", Data(), proofContext: nil)
                }
                var query: [String: String] = [:]
                for item in target.queryItems ?? [] { query[item.name] = item.value }
                guard let (status, type, body) = self.server?.respond(path: target.path, query: query) else { return self.connection.cancel() }
                self.send(status, type, body, proofContext: proofContext)
            }
        }
    }

    private func send(_ status: Int, _ type: String, _ body: Data, proofContext: (ts: Int64, nonce: String, method: String, target: String)?) {
        var proofLine = ""
        if let ctx = proofContext,
           let proof = try? core.lanAuthProof(role: "server", timestampMs: ctx.ts, nonce: ctx.nonce, method: ctx.method, target: ctx.target) {
            proofLine = "x-yuyue-proof: \(proof)\r\n"
        }
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "No")\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(proofLine)Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            MainActor.assumeIsolated { self.connection.cancel() }
        })
    }
}
#endif

/// The phone's side: Macs offering recordings nearby, and taking one over.
@MainActor @Observable final class RecordingFetch {
    static let shared = RecordingFetch()

    struct Offer: Equatable {
        let device: String
        let url: URL
        let files: [(name: String, size: Int, seconds: Double)]
        static func == (a: Offer, b: Offer) -> Bool { a.url == b.url && a.files.map(\.name) == b.files.map(\.name) }
    }

    /// The devices found, by name, and where to ask them.
    private var hosts: [String: URL] = [:]
    private var browser: NWBrowser?
    /// Taking one over: recording id → 0–1.
    private(set) var taking: [String: Double] = [:]
    private(set) var problem: [String: String] = [:]

    func browse() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: RecordingShare.type, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                for r in results {
                    guard case let .service(name, _, _, _) = r.endpoint, name != Library.deviceName else { continue }
                    self?.resolve(r.endpoint, name: name)
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// The service's address, by connecting to it once.
    private func resolve(_ endpoint: NWEndpoint, name: String) {
        let c = NWConnection(to: endpoint, using: .tcp)
        c.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard case .ready = state, case let .hostPort(host, port) = c.currentPath?.remoteEndpoint else { return }
                var h = "\(host)"
                if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
                if h.contains(":") { h = "[\(h)]" }
                self?.hosts[name] = URL(string: "http://\(h):\(port)")
                c.cancel()
            }
        }
        c.start(queue: .main)
    }

    private struct SignedRequest {
        let request: URLRequest
        let timestamp: Int64
        let nonce: String
        let target: String
    }

    private func signedRequest(_ base: URL, _ path: String, _ query: [String: String], core: YuyueCore) throws -> SignedRequest {
        var u = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        u.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = u.url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        let target = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?\($0)" } ?? "")
        let ts = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let nonce = UUID().uuidString
        let proof = try core.lanAuthProof(role: "client", timestampMs: ts, nonce: nonce, method: "GET", target: target)
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.setValue("v2", forHTTPHeaderField: "x-yuyue-auth")
        r.setValue("\(ts)", forHTTPHeaderField: "x-yuyue-ts")
        r.setValue(nonce, forHTTPHeaderField: "x-yuyue-nonce")
        r.setValue(proof, forHTTPHeaderField: "x-yuyue-proof")
        return SignedRequest(request: r, timestamp: ts, nonce: nonce, target: target)
    }

    private func verified(_ signed: SignedRequest, core: YuyueCore) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await URLSession.shared.data(for: signed.request)
        guard let http = resp as? HTTPURLResponse,
              let proof = http.value(forHTTPHeaderField: "x-yuyue-proof"),
              (try? core.lanAuthVerify(role: "server", timestampMs: signed.timestamp, nonce: signed.nonce, method: "GET", target: signed.target, proof: proof)) == true else {
            throw URLError(.cannotParseResponse)
        }
        return (data, http)
    }

    /// A device nearby that has recording `id`, when one does.
    func offer(for id: String, core: YuyueCore) async -> Offer? {
        for (device, base) in hosts {
            guard let signed = try? signedRequest(base, "/has", ["id": id], core: core),
                  let (data, resp) = try? await verified(signed, core: core),
                  resp.statusCode == 200,
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let files = o["files"] as? [[String: Any]] else { continue }
            return Offer(device: device, url: base, files: files.map { ($0["name"] as? String ?? "", $0["size"] as? Int ?? 0, $0["seconds"] as? Double ?? 0) })
        }
        return nil
    }

    /// Takes recording `id` over from `offer` and brings it onto the shelf.
    func take(_ id: String, from offer: Offer, core: YuyueCore, library: Library) {
        guard taking[id] == nil else { return }
        let cap: Int64 = 64 << 30
        let fileCap: Int64 = 16 << 30
        var declared: Int64 = 0
        for f in offer.files {
            let size = Int64(clamping: max(0, f.size))
            if f.size < 0 || size > fileCap || size > cap - declared {
                problem[id] = String(localized: "对方发来的录音文件超出大小上限，已停止传输")
                return
            }
            declared += size
        }
        if offer.files.contains(where: { !safeLeafName(raw: $0.name) }) {
            problem[id] = String(localized: "对方发来的录音文件名无效，已停止传输")
            return
        }
        taking[id] = 0
        problem[id] = nil
        let total = max(1, Int(declared))
        Task {
            let dir = FileManager.default.temporaryDirectory.appending(path: "take-\(id)", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let root = dir.standardizedFileURL.path(percentEncoded: false)
            var got = 0
            var paths: [AudioFile] = []
            do {
                for (n, f) in offer.files.enumerated() {
                    guard safeLeafName(raw: f.name) else { throw TakeError.invalidName }
                    let out = dir.appending(path: f.name)
                    let targetPath = out.standardizedFileURL.path(percentEncoded: false)
                    guard targetPath.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { throw TakeError.invalidName }
                    // Going on from what came before, if a take was cut off.
                    var have = (try? FileManager.default.attributesOfItem(atPath: out.path(percentEncoded: false))[.size] as? Int) ?? 0
                    if have == 0 { FileManager.default.createFile(atPath: out.path(percentEncoded: false), contents: nil) }
                    let h = try FileHandle(forWritingTo: out)
                    try h.seekToEnd()
                    while have < f.size {
                        let signed = try signedRequest(offer.url, "/piece", ["id": id, "n": "\(n)", "from": "\(have)"], core: core)
                        let (data, resp) = try await verified(signed, core: core)
                        guard resp.statusCode == 200, !data.isEmpty else { throw URLError(.badServerResponse) }
                        try h.write(contentsOf: data)
                        have += data.count
                        taking[id] = Double(got + have) / Double(total)
                    }
                    try h.close()
                    got += f.size
                    paths.append(AudioFile(path: out.path(percentEncoded: false), seconds: f.seconds))
                }
                let title = (try? core.book(id: id).summary.title) ?? offer.device
                try await Self.importAudiobook(core, files: paths, title: title)
                AirTraffic.trackBookImported(format: "audio", source: "share_in")
                try? FileManager.default.removeItem(at: dir)
                taking[id] = nil
                library.reload()
                Audiobooks.shared?.reload()
            } catch let error as TakeError {
                taking[id] = nil
                switch error {
                case .invalidName: problem[id] = String(localized: "对方发来的录音文件名无效，已停止传输")
                }
            } catch {
                taking[id] = nil
                problem[id] = String(localized: "传输中断，连接同一 Wi‑Fi 后点击即可继续传输")
            }
        }
    }

    @concurrent nonisolated private static func importAudiobook(_ core: YuyueCore, files: [AudioFile], title: String) async throws {
        _ = try core.importAudiobook(import: AudioImport(files: files, title: title, authors: [], marks: [], cover: nil))
    }
}
