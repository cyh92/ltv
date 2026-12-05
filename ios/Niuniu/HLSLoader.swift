import AVFoundation

/// 播放列表经自定义协议交给这里：用 Net 拉取（放行证书、带浏览器 UA），去广告、相对地址改绝对，再交给 AVPlayer。
/// 分片和密钥仍由 AVPlayer 直接下载。
final class HLSLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let schemeHTTP = "nnhls"
    static let schemeHTTPS = "nnhlss"
    let queue = DispatchQueue(label: "nn.hls")
    var onRemoved: ((Int) -> Void)?
    /// 起播位置（秒）：写进列表的 EXT-X-START，播放器直接从这里开始，预下载也从这里开始
    var startAt = 0.0

    static func wrap(_ url: String) -> String {
        if url.hasPrefix("https://") { return schemeHTTPS + "://" + url.dropFirst(8) }
        if url.hasPrefix("http://") { return schemeHTTP + "://" + url.dropFirst(7) }
        return url
    }

    static func unwrap(_ url: String) -> String {
        if url.hasPrefix(schemeHTTPS + "://") { return "https://" + url.dropFirst(schemeHTTPS.count + 3) }
        if url.hasPrefix(schemeHTTP + "://") { return "http://" + url.dropFirst(schemeHTTP.count + 3) }
        return url
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let u = loadingRequest.request.url?.absoluteString else { return false }
        let real = HLSLoader.unwrap(u)
        Net.shared.get(real, timeout: 15, maxBytes: 8 * 1024 * 1024) { [weak self] r in
            guard let self = self else { return }
            self.queue.async {
                if loadingRequest.isCancelled { return }
                guard r.code >= 200, r.code < 400 else {
                    loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: r.code == 0 ? NSURLErrorTimedOut : NSURLErrorBadServerResponse,
                                                               userInfo: [NSLocalizedDescriptionKey: "http \(r.code) \(r.error ?? "")"]))
                    return
                }
                var text = r.text.replacingOccurrences(of: "\u{FEFF}", with: "")
                let base = r.finalURL ?? URL(string: real)
                guard text.contains("#EXTM3U") || text.contains("#EXTINF") else {
                    loadingRequest.finishLoading(with: NSError(domain: "NotPlaylist", code: -1))
                    return
                }
                if text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-MEDIA:") {
                    // 主列表：子列表也走自定义协议，好去广告
                    var out = [String]()
                    var nextIsVariant = false
                    for raw in text.components(separatedBy: "\n") {
                        let l = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                        if l.hasPrefix("#EXT-X-STREAM-INF") { nextIsVariant = true; out.append(l); continue }
                        if l.hasPrefix("#EXT-X-MEDIA:") || l.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") {
                            out.append(AdFilter.absolutize(l, base: base, uriMap: { HLSLoader.wrap($0) })); continue
                        }
                        if !l.isEmpty && !l.hasPrefix("#") && nextIsVariant {
                            out.append(HLSLoader.wrap(Net.resolve(l, base: base))); nextIsVariant = false; continue
                        }
                        out.append(l)
                    }
                    text = self.addStart(out.joined(separator: "\n"))
                } else {
                    let f = AdFilter.filter(text, base: base?.absoluteString ?? real)
                    text = f.text
                    if f.removed > 0 { self.onRemoved?(f.removed) }
                    text = self.addStart(self.proxify(text, list: real))
                }
                let data = Data(text.utf8)
                if let ci = loadingRequest.contentInformationRequest {
                    ci.contentType = "public.m3u-playlist"
                    ci.contentLength = Int64(data.count)
                    ci.isByteRangeAccessSupported = false
                }
                loadingRequest.dataRequest?.respond(with: data)
                loadingRequest.finishLoading()
            }
        }
        return true
    }

    private func addStart(_ text: String) -> String {
        guard startAt > 1, !text.contains("#EXT-X-START") else { return text }
        guard let r = text.range(of: "#EXTM3U") else { return text }
        let end = text[r.upperBound...].firstIndex(of: "\n") ?? text.endIndex
        return String(text[..<end]) + "\n#EXT-X-START:TIME-OFFSET=\(String(format: "%.3f", startAt)),PRECISE=YES" + String(text[end...])
    }

    /// 点播列表：分片改走本机代理（多路预下载）
    private func proxify(_ text: String, list: String) -> String {
        guard text.contains("#EXT-X-ENDLIST"), !text.contains("#EXT-X-BYTERANGE") else { return text }
        let port = SegProxy.shared.readyPort()
        guard port != 0 else { return text }
        var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var segs = [(url: String, dur: Double)]()
        var idxs = [Int]()
        var inf = 0.0
        for (k, l) in lines.enumerated() {
            if l.hasPrefix("#EXTINF:") {
                inf = Double(l.dropFirst(8).split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                continue
            }
            if l.isEmpty || l.hasPrefix("#") { continue }
            guard l.hasPrefix("http") else { return text }
            segs.append((l, inf)); idxs.append(k); inf = 0
        }
        guard segs.count >= 2 else { return text }
        let jid = SegProxy.shared.register(list: list, segs: segs, startAt: startAt)
        for (n, k) in idxs.enumerated() {
            let path = segs[n].url.split(separator: "?")[0]
            let e = (path.split(separator: ".").last.map(String.init) ?? "").lowercased()
            let ext = ["m4s", "mp4", "m4v", "m4a", "aac"].contains(e) ? e : "ts"
            lines[k] = SegProxy.shared.url(port: port, job: jid, index: n, ext: ext)
        }
        return lines.joined(separator: "\n")
    }
}
