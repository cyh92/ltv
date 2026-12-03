import Foundation

/// m3u8 去广告：按 #EXT-X-DISCONTINUITY 分组，去掉目录/域名与正片不同、重复插播、夹在正片中间的短段（与安卓版同一算法）
enum AdFilter {
    private final class Seg { var lines: [String] = []; var uri = ""; var dur = 0.0 }

    private static func dir(_ base: URL?, _ u: String) -> String {
        guard let r = URL(string: Net.resolve(u, base: base)) else { return "" }
        let p = r.path
        let d = p.range(of: "/", options: .backwards).map { String(p[..<$0.lowerBound]) } ?? ""
        return (r.host ?? "") + d
    }

    private static func name(_ u: String) -> String {
        var n = u.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? u
        if let q = n.firstIndex(of: "?") { n = String(n[..<q]) }
        return n
    }

    private static let headerTags = ["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-PLAYLIST-TYPE",
                                     "#EXT-X-ALLOW-CACHE", "#EXT-X-DISCONTINUITY-SEQUENCE", "#EXT-X-INDEPENDENT"]

    /// 返回过滤后的列表与去掉的秒数；所有分片/密钥地址都改成绝对地址
    static func filter(_ text: String, base: String) -> (text: String, removed: Int) {
        let baseURL = URL(string: base)
        guard text.contains("#EXTINF"), text.contains("#EXT-X-DISCONTINUITY"), text.contains("#EXT-X-ENDLIST") else {
            return (absolutize(text, base: baseURL), 0)
        }
        let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var header = [String]()
        var groups = [[Seg]]()
        var group = [Seg]()
        var pending = [String]()
        for ln in lines {
            if ln.hasPrefix("#EXT-X-DISCONTINUITY") && !ln.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                if !group.isEmpty { groups.append(group); group = [] }
                continue
            }
            if groups.isEmpty && group.isEmpty && pending.isEmpty && headerTags.contains(where: { ln.hasPrefix($0) }) {
                header.append(ln); continue
            }
            if ln.hasPrefix("#EXT-X-ENDLIST") { continue }
            pending.append(ln)
            if !ln.isEmpty && !ln.hasPrefix("#") {
                let s = Seg(); s.lines = pending; s.uri = ln
                for p in pending where p.hasPrefix("#EXTINF:") {
                    s.dur = Double(p.dropFirst(8).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                }
                group.append(s); pending = []
            }
        }
        if !group.isEmpty { groups.append(group) }
        if groups.count <= 1 { return (absolutize(text, base: baseURL), 0) }
        var counts = [String: Int]()
        for g in groups { for s in g { counts[dir(baseURL, s.uri), default: 0] += 1 } }
        let mainDir = counts.max(by: { $0.value < $1.value })?.key ?? ""
        let n = groups.count
        var gd = [Double](repeating: 0, count: n)
        var sig = [String](repeating: "", count: n)
        var total = 0.0, longest = 0.0
        for i in 0..<n {
            var sb = ""
            for (k, s) in groups[i].enumerated() { gd[i] += s.dur; if k < 3 { sb += name(s.uri) + "|" } }
            sig[i] = sb; total += gd[i]; longest = max(longest, gd[i])
        }
        var sc = [String: Int]()
        for s in sig { sc[s, default: 0] += 1 }
        var shorts = Set<Int>()
        for i in 0..<n where gd[i] <= 60 && gd[i] < longest * 0.1 { shorts.insert(i) }
        var removed = 0.0
        var carry = false
        var kept = [[Seg]]()
        for i in 0..<n {
            let g = groups[i]
            let inMain = g.filter { dir(baseURL, $0.uri) == mainDir }.count
            let ratio = Double(inMain) / Double(g.count)
            let nbLong = (i > 0 && gd[i - 1] >= 120) || (i < n - 1 && gd[i + 1] >= 120)
            let shortAd = shorts.contains(i) && nbLong && (shorts.count >= 2 || (i > 0 && i < n - 1))
            let ad = ratio < 0.5 || ((sc[sig[i]] ?? 0) > 1 && gd[i] <= 90) || shortAd
            if ad && removed + gd[i] < total * 0.3 {
                removed += gd[i]
                if g.contains(where: { $0.lines.contains(where: { $0.hasPrefix("#EXT-X-KEY") }) }) { carry = true }
                continue
            }
            if carry {
                let has = g[0].lines.contains { $0.hasPrefix("#EXT-X-KEY") }
                if !has, let k = lastKey(kept) { g[0].lines.insert(k, at: 0) }
                carry = false
            }
            kept.append(g)
        }
        if removed <= 0 { return (absolutize(text, base: baseURL), 0) }
        var out = header.joined(separator: "\n") + "\n"
        for (j, g) in kept.enumerated() {
            if j > 0 { out += "#EXT-X-DISCONTINUITY\n" }
            for s in g { for l in s.lines { out += l + "\n" } }
        }
        out += "#EXT-X-ENDLIST\n"
        return (absolutize(out, base: baseURL), Int(removed))
    }

    private static func lastKey(_ kept: [[Seg]]) -> String? {
        for g in kept.reversed() { for s in g.reversed() { if let k = s.lines.last(where: { $0.hasPrefix("#EXT-X-KEY") }) { return k } } }
        return nil
    }

    /// 相对地址（分片、URI="..."）改成绝对地址
    static func absolutize(_ text: String, base: URL?, uriMap: ((String) -> String)? = nil, lineMap: ((String) -> String)? = nil) -> String {
        var out = [String]()
        for raw in text.components(separatedBy: "\n") {
            let l = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if l.isEmpty { out.append(l); continue }
            if l.hasPrefix("#") {
                if let r = l.range(of: "URI=\""), let e = l[r.upperBound...].firstIndex(of: "\"") {
                    let u = String(l[r.upperBound..<e])
                    var abs = Net.resolve(u, base: base)
                    if let m = uriMap { abs = m(abs) }
                    out.append(String(l[..<r.upperBound]) + abs + String(l[e...]))
                } else { out.append(l) }
            } else {
                var abs = Net.resolve(l, base: base)
                if let m = lineMap { abs = m(abs) }
                out.append(abs)
            }
        }
        return out.joined(separator: "\n")
    }
}
