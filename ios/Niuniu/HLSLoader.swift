import AVFoundation

/// 播放列表经自定义协议交给这里：用 Net 拉取（放行证书、带浏览器 UA），去广告、相对地址改绝对，再交给 AVPlayer。
/// 分片和密钥仍由 AVPlayer 直接下载。
final class HLSLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let schemeHTTP = "nnhls"
    static let schemeHTTPS = "nnhlss"
    let queue = DispatchQueue(label: "nn.hls")
    var onRemoved: ((Int) -> Void)?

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
                    text = out.joined(separator: "\n")
                } else {
                    let f = AdFilter.filter(text, base: base?.absoluteString ?? real)
                    text = f.text
                    if f.removed > 0 { self.onRemoved?(f.removed) }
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
}
