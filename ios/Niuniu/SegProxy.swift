import Foundation
import Network

/// 本机分片代理 + 多路预下载（对应安卓版 Pre.java）：
/// - 点播 m3u8 的分片地址改写成 http://127.0.0.1:端口/作业/序号，AVPlayer 来这里取。
/// - 后台 5 路同时下载，领先播放位置 10 分钟，存到缓存目录；采集站多是按单条连接限速，多路能快好几倍。
/// - 播放器要的那一片优先下；下好了直接从磁盘给。换源 / 换集时清掉旧作业。
final class SegProxy {
    static let shared = SegProxy()
    static let workers = 5
    static let aheadSec = 600.0
    static let keepBehind = 8

    private let q = DispatchQueue(label: "nn.seg")
    private let connQ = DispatchQueue(label: "nn.seg.conn", attributes: .concurrent)
    private var listener: NWListener?
    private var _port: UInt16 = 0
    var port: UInt16 { q.sync { _port } }

    private final class Seg {
        let url: String
        let dur: Double
        var state = 0          // 0 未下 1 下载中 2 已下 3 失败
        var tries = 0
        var type = "video/mp2t"
        var waiters = [(Bool) -> Void]()
        init(url: String, dur: Double) { self.url = url; self.dur = dur }
    }
    private final class Job {
        let id: Int
        let list: String
        var segs: [Seg]
        var cursor = 0
        init(id: Int, list: String, segs: [Seg]) { self.id = id; self.list = list; self.segs = segs }
    }
    private var jobs = [Int: Job]()
    private var active = 0          // 正在下载的数量
    private var activeJob = 0
    private var nextId = 1
    private let dir: URL

    private init() {
        dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("nnseg", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - 监听

    func start() {
        q.async { self.listen() }
    }

    private func listen() {
        if listener != nil { return }
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: p) else { return }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            self.q.async {
                switch st {
                case .ready: self._port = l.port?.rawValue ?? 0
                case .failed, .cancelled:
                    if self.listener === l { self.listener = nil; self._port = 0 }
                    self.q.asyncAfter(deadline: .now() + 1) { self.listen() }
                default: break
                }
            }
        }
        listener = l
        l.start(queue: q)
    }

    /// 等监听就绪（最多 2 秒），返回端口；0 表示不可用
    func readyPort() -> UInt16 {
        for _ in 0..<20 {
            let p = port
            if p != 0 { return p }
            start()
            Thread.sleep(forTimeInterval: 0.1)
        }
        return 0
    }

    // MARK: - 作业

    /// 新的播放开始：清掉所有旧作业和缓存
    func reset() {
        q.async {
            for j in self.jobs.values { for s in j.segs { let w = s.waiters; s.waiters = []; w.forEach { $0(false) } } }
            self.jobs.removeAll()
            self.activeJob = 0
            if let l = try? FileManager.default.contentsOfDirectory(at: self.dir, includingPropertiesForKeys: nil) {
                for f in l { try? FileManager.default.removeItem(at: f) }
            }
        }
    }

    /// 登记一个媒体列表的分片，返回作业号；startAt 为起播秒数（预下载从那里开始）
    func register(list: String, segs: [(url: String, dur: Double)], startAt: Double) -> Int {
        q.sync {
            if let j = jobs.values.first(where: { $0.list == list && $0.segs.count == segs.count }) { return j.id }
            let id = nextId; nextId += 1
            let j = Job(id: id, list: list, segs: segs.map { Seg(url: $0.url, dur: $0.dur) })
            var acc = 0.0
            for (i, s) in j.segs.enumerated() {
                if acc + s.dur > startAt { j.cursor = i; break }
                acc += s.dur
            }
            jobs[id] = j
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent("\(id)"), withIntermediateDirectories: true)
            if activeJob == 0 || jobs[activeJob] == nil { activeJob = id }
            pump()
            return id
        }
    }

    func url(port: UInt16, job: Int, index: Int, ext: String) -> String {
        "http://127.0.0.1:\(port)/\(job)/\(index).\(ext)"
    }

    private func file(_ job: Int, _ i: Int) -> URL { dir.appendingPathComponent("\(job)/\(i)") }

    /// 在 q 上调用：按需开新的下载，保持 workers 路在忙
    private func pump() {
        guard let j = jobs[activeJob] else { return }
        var acc = 0.0
        var i = j.cursor
        while active < SegProxy.workers && i < j.segs.count {
            let s = j.segs[i]
            acc += s.dur
            if acc > SegProxy.aheadSec && i > j.cursor + 2 { break }
            if s.state == 0 || (s.state == 3 && s.tries < 2) { fetch(j, i) }
            i += 1
        }
    }

    private func fetch(_ j: Job, _ i: Int) {
        let s = j.segs[i]
        s.state = 1
        active += 1
        let jid = j.id
        Net.shared.get(s.url, timeout: 40) { [weak self] r in
            guard let self = self else { return }
            self.q.async {
                self.active -= 1
                guard let jj = self.jobs[jid], jj === j else { self.pump(); return }
                let ok = r.code >= 200 && r.code < 300 && r.body.count > 0
                if ok, (try? r.body.write(to: self.file(jid, i))) != nil {
                    s.state = 2
                    if r.type.contains("mp4") { s.type = "video/mp4" }
                    let w = s.waiters; s.waiters = []
                    w.forEach { $0(true) }
                } else {
                    s.tries += 1
                    s.state = 3
                    if !s.waiters.isEmpty && s.tries < 3 {
                        self.fetch(j, i)
                    } else {
                        let w = s.waiters; s.waiters = []
                        w.forEach { $0(false) }
                    }
                }
                self.pump()
            }
        }
    }

    /// 播放位置往前走了：删掉身后太远的片，腾空间
    private func trim(_ j: Job) {
        let lim = j.cursor - SegProxy.keepBehind
        if lim <= 0 { return }
        for i in 0..<lim where j.segs[i].state == 2 {
            j.segs[i].state = 0
            j.segs[i].tries = 0
            try? FileManager.default.removeItem(at: file(j.id, i))
        }
    }

    // MARK: - HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: connQ)
        readHeader(c, Data())
    }

    private func readHeader(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, done, err in
            guard let self = self else { c.cancel(); return }
            var b = buf
            if let d = d { b.append(d) }
            if let r = b.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: b[..<r.lowerBound], as: UTF8.self)
                self.handle(c, head)
            } else if err != nil || done || b.count > 65536 {
                c.cancel()
            } else {
                self.readHeader(c, b)
            }
        }
    }

    private func handle(_ c: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { respond(c, 400, nil, "", nil); return }
        let isHead = parts[0] == "HEAD"
        var range: (Int, Int?)?
        for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") {
            let v = l.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased()
            if v.hasPrefix("bytes=") {
                let ab = v.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                if ab.count == 2, let a = Int(ab[0]) { range = (a, Int(ab[1])) }
            }
        }
        let path = String(parts[1]).split(separator: "?")[0].split(separator: "/")
        guard path.count == 2, let jid = Int(path[0]), let idx = Int(path[1].split(separator: ".")[0]) else {
            respond(c, 404, nil, "", nil); return
        }
        q.async {
            guard let j = self.jobs[jid], idx >= 0, idx < j.segs.count else { self.respond(c, 404, nil, "", nil); return }
            if self.activeJob != jid { self.activeJob = jid }
            if idx >= j.cursor || idx < j.cursor - 2 { j.cursor = idx }
            self.trim(j)
            let s = j.segs[idx]
            let serve: (Bool) -> Void = { ok in
                if ok, let data = try? Data(contentsOf: self.file(jid, idx)) {
                    self.respond(c, 200, isHead ? nil : data, s.type, range, total: data.count)
                } else {
                    self.respond(c, 502, nil, "", nil)
                }
            }
            if s.state == 2 {
                serve(true)
            } else {
                s.waiters.append(serve)
                if s.state != 1 { s.tries = 0; self.fetch(j, idx) }
            }
            self.pump()
        }
    }

    private func respond(_ c: NWConnection, _ code: Int, _ body: Data?, _ type: String, _ range: (Int, Int?)?, total: Int = 0) {
        var status = code
        var payload = body ?? Data()
        var extra = ""
        if code == 200, let r = range, total > 0, r.0 < total {
            let end = min(r.1 ?? (total - 1), total - 1)
            if let b = body { payload = b.subdata(in: r.0..<(end + 1)) }
            status = 206
            extra = "Content-Range: bytes \(r.0)-\(end)/\(total)\r\n"
        }
        var len = 0
        if code == 200 {
            if status == 206, let r = range { len = min(r.1 ?? (total - 1), total - 1) - r.0 + 1 } else { len = total }
        }
        let text = status == 200 ? "OK" : status == 206 ? "Partial Content" : status == 404 ? "Not Found" : status == 400 ? "Bad Request" : "Bad Gateway"
        var h = "HTTP/1.1 \(status) \(text)\r\nContent-Length: \(len)\r\nAccept-Ranges: bytes\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if !type.isEmpty { h += "Content-Type: \(type)\r\n" }
        h += extra + "\r\n"
        var out = Data(h.utf8)
        if code == 200 { out.append(payload) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}
