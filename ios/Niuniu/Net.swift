import Foundation

/// 简单 HTTP：给网页层用（绕过跨域）、给测速和播放列表用。片源站证书五花八门，统一放行。
final class Net: NSObject, URLSessionDataDelegate {
    static let shared = Net()
    static let UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36"

    struct Res {
        var code = 0
        var body = Data()
        var type = ""
        var finalURL: URL?
        var ms = 0          // 总耗时
        var firstByteMs = 0 // 收到响应头的时刻（相对开始）
        var dataMs = 0      // 从响应头到读完的时长
        var length: Int64 = -1
        var contentRange: String?
        var error: String?
        var text: String { String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self) }
    }

    private final class Job {
        var res = Res()
        var maxBytes = 0
        var t0 = Date()
        var tResp: Date?
        var done: ((Res) -> Void)?
        var finished = false
    }

    private var jobs = [Int: Job]()
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 10
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForResource = 120
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        return URLSession(configuration: c, delegate: self, delegateQueue: q)
    }()

    /// 请求；maxBytes > 0 时读够就断开。timeout 为整体上限（秒）。
    @discardableResult
    func get(_ url: String, headers: [String: String]? = nil, timeout: Double = 10, maxBytes: Int = 0, done: @escaping (Res) -> Void) -> URLSessionDataTask? {
        guard let u = URL(string: url) ?? URL(string: url.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "") else {
            var r = Res(); r.error = "BadURL"; done(r); return nil
        }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: min(timeout, 15))
        req.setValue(Net.UA, forHTTPHeaderField: "User-Agent")
        headers?.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        let task = session.dataTask(with: req)
        let job = Job()
        job.maxBytes = maxBytes
        job.done = done
        lock.lock(); jobs[task.taskIdentifier] = job; lock.unlock()
        task.resume()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self, weak task] in
            guard let self = self, let task = task else { return }
            self.finish(task, error: "Timeout")
        }
        return task
    }

    func get(_ url: String, headers: [String: String]? = nil, timeout: Double = 10, maxBytes: Int = 0) async -> Res {
        await withCheckedContinuation { c in
            get(url, headers: headers, timeout: timeout, maxBytes: maxBytes) { c.resume(returning: $0) }
        }
    }

    private func job(_ task: URLSessionTask) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[task.taskIdentifier]
    }

    private func finish(_ task: URLSessionTask, error: String?) {
        lock.lock()
        guard let j = jobs.removeValue(forKey: task.taskIdentifier), !j.finished else { lock.unlock(); return }
        j.finished = true
        lock.unlock()
        let now = Date()
        j.res.ms = Int(now.timeIntervalSince(j.t0) * 1000)
        if let tr = j.tResp { j.res.dataMs = max(1, Int(now.timeIntervalSince(tr) * 1000)) }
        if j.res.code == 0 { j.res.error = error ?? "Error" }
        else if let e = error, j.res.body.isEmpty { j.res.error = e }
        if task.state == .running { task.cancel() }
        j.done?(j.res)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let j = job(dataTask) {
            j.tResp = Date()
            j.res.firstByteMs = Int(Date().timeIntervalSince(j.t0) * 1000)
            if let h = response as? HTTPURLResponse {
                j.res.code = h.statusCode
                j.res.contentRange = h.value(forHTTPHeaderField: "Content-Range")
            }
            j.res.type = response.mimeType ?? ""
            j.res.finalURL = response.url
            j.res.length = response.expectedContentLength
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let j = job(dataTask) else { return }
        j.res.body.append(data)
        if j.maxBytes > 0 && j.res.body.count >= j.maxBytes { finish(dataTask, error: nil) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error as NSError?, e.code == NSURLErrorCancelled { finish(task, error: nil); return }
        finish(task, error: error.map { ($0 as NSError).localizedDescription })
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let t = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: t))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    // MARK: - 测速

    static func resolve(_ ref: String, base: URL?) -> String {
        let s = ref.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return s }
        guard let b = base, let u = URL(string: s, relativeTo: b) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "", relativeTo: b) else { return s }
        return u.absoluteString
    }

    private static func firstMatch(_ pattern: String, _ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// m3u8 → (子列表) → 第一个切片下载最多 maxBytes，返回 bps（字节/秒，不通 -1）、h、dur、br、ttfb
    func probe(_ url: String, budgetMs: Int, maxBytes: Int) async -> [String: Any] {
        var o = [String: Any]()
        let t0 = Date()
        var u = url
        var seg: String?
        var segSec = 0.0
        var bw: Int64 = 0
        var whole = false
        do {
            for _ in 0..<3 {
                if seg != nil { break }
                let r = await get(u, timeout: Double(max(2000, budgetMs)) / 1000, maxBytes: 2 * 1024 * 1024)
                if r.code == 0 || r.code >= 400 { throw NSError(domain: r.error ?? "http \(r.code)", code: 1) }
                var body = r.text
                if !body.contains("#EXT") { seg = u; whole = true; break }
                let base = r.finalURL ?? URL(string: u)
                let variant = body.contains("#EXT-X-STREAM-INF")
                if !variant {
                    body = AdFilter.filter(body, base: base?.absoluteString ?? u).text
                    if body.contains("#EXT-X-ENDLIST") {
                        var sum = 0.0
                        for line in body.components(separatedBy: "\n") where line.hasPrefix("#EXTINF:") {
                            sum += Double(line.dropFirst(8).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                        }
                        if sum > 60 { o["dur"] = Int64(sum) }
                    }
                }
                var h = 0
                var next: String?
                var lastInf = 0.0
                for raw in body.components(separatedBy: "\n") {
                    let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("#EXTINF:") { lastInf = Double(line.dropFirst(8).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0 }
                    if line.hasPrefix("#EXT-X-STREAM-INF") {
                        if let v = Net.firstMatch("RESOLUTION=\\d+x(\\d+)", line), let n = Int(v) { h = max(h, n) }
                        if let v = Net.firstMatch("[^-]BANDWIDTH=(\\d+)", line), let n = Int64(v) { bw = max(bw, n) }
                    }
                    if line.isEmpty || line.hasPrefix("#") { continue }
                    next = Net.resolve(line, base: base)
                    segSec = lastInf
                    break
                }
                if h > 0 { o["h"] = h }
                guard let nx = next else { throw NSError(domain: "empty", code: 2) }
                if variant { u = nx } else { seg = nx }
            }
            guard let sg = seg else { throw NSError(domain: "no seg", code: 3) }
            let used = Int(Date().timeIntervalSince(t0) * 1000)
            o["ttfb"] = used
            let left = max(1500, budgetMs - used)
            let r = await get(sg, timeout: Double(left) / 1000 + 1, maxBytes: maxBytes)
            if r.code == 0 || r.code >= 400 { throw NSError(domain: "seg \(r.code)", code: 4) }
            if r.length > 65536 && segSec >= 1 { o["br"] = Int64(Double(r.length) / segSec) }
            else if bw > 0 { o["br"] = bw / 8 }
            let got = r.body.count
            if got < 4096 { throw NSError(domain: "tiny", code: 5) }
            o["bps"] = Int64(got) * 1000 / Int64(max(1, r.dataMs))
            if whole, o["dur"] == nil, let d = Vprobe.mp4Dur(r.body), d > 60 { o["dur"] = d }
        } catch {
            o["bps"] = -1
            o["err"] = (error as NSError).domain
        }
        return o
    }
}

enum Vprobe {
    /// 从 mp4 开头的 moov/mvhd 读时长（秒）
    static func mp4Dur(_ d: Data) -> Int64? {
        let b = [UInt8](d)
        let pat: [UInt8] = Array("mvhd".utf8)
        guard b.count > 40 else { return nil }
        var i = 4
        while i + 4 < b.count - 32 {
            if b[i] == pat[0] && b[i + 1] == pat[1] && b[i + 2] == pat[2] && b[i + 3] == pat[3] {
                let v = b[i + 4]
                func be32(_ p: Int) -> UInt64 { (UInt64(b[p]) << 24) | (UInt64(b[p + 1]) << 16) | (UInt64(b[p + 2]) << 8) | UInt64(b[p + 3]) }
                func be64(_ p: Int) -> UInt64 { (be32(p) << 32) | be32(p + 4) }
                if v == 1 {
                    guard i + 8 + 28 < b.count else { return nil }
                    let ts = be32(i + 8 + 16), du = be64(i + 8 + 20)
                    return ts > 0 ? Int64(du / ts) : nil
                } else {
                    guard i + 8 + 16 < b.count else { return nil }
                    let ts = be32(i + 8 + 8), du = be32(i + 8 + 12)
                    return ts > 0 ? Int64(du / ts) : nil
                }
            }
            i += 1
        }
        return nil
    }
}
