import UIKit
import WebKit

/// 网页界面（与安卓手机版同一套），原生层 NN 负责跨域请求、测速、播放
final class MainVC: UIViewController, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
    private var web: WKWebView!
    private let appScheme = AppScheme()
    private let imgScheme = ImgScheme()
    weak var player: PlayerVC?
    private let toastLabel = UILabel()

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = bgColor
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(appScheme, forURLScheme: "nn")
        cfg.setURLSchemeHandler(imgScheme, forURLScheme: "nnimg")
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let uc = WKUserContentController()
        uc.add(WeakHandler(self), name: "nn")
        uc.addUserScript(WKUserScript(source: MainVC.bridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = uc
        web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = bgColor
        web.scrollView.backgroundColor = bgColor
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.uiDelegate = self
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) { web.isInspectable = true }
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])
        // 左边缘右滑 = 安卓返回键
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeBack(_:)))
        edge.edges = .left
        view.addGestureRecognizer(edge)

        toastLabel.textColor = .white
        toastLabel.backgroundColor = UIColor(white: 0.12, alpha: 0.92)
        toastLabel.font = .systemFont(ofSize: 15)
        toastLabel.textAlignment = .center
        toastLabel.numberOfLines = 0
        toastLabel.layer.cornerRadius = 10
        toastLabel.clipsToBounds = true
        toastLabel.alpha = 0
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toastLabel)
        NSLayoutConstraint.activate([
            toastLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -90),
            toastLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -60),
        ])

        web.load(URLRequest(url: URL(string: "nn://app/index.html")!))
        NotificationCenter.default.addObserver(self, selector: #selector(appActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func edgeBack(_ g: UIScreenEdgePanGestureRecognizer) {
        if g.state == .ended { web.evaluateJavaScript("window.nnBack&&nnBack()", completionHandler: nil) }
    }

    @objc private func appActive() {
        if presentedViewController == nil { js("window.nnResume&&nnResume()") }
    }

    func playerClosed() { js("window.nnResume&&nnResume()") }

    func js(_ code: String) {
        DispatchQueue.main.async { self.web?.evaluateJavaScript(code, completionHandler: nil) }
    }

    func toast(_ msg: String) {
        DispatchQueue.main.async {
            self.toastLabel.text = "  " + msg + "  "
            UIView.animate(withDuration: 0.2) { self.toastLabel.alpha = 1 }
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(self.hideToast), object: nil)
            self.perform(#selector(self.hideToast), with: nil, afterDelay: 2.4)
        }
    }

    @objc private func hideToast() { UIView.animate(withDuration: 0.3) { self.toastLabel.alpha = 0 } }

    private func callback(_ id: String, _ code: Int, _ body: String, _ ms: Int) {
        let arr: [Any] = [id, code, body, ms]
        guard let d = try? JSONSerialization.data(withJSONObject: arr), let s = String(data: d, encoding: .utf8) else { return }
        js("window.__nnCb&&__nnCb.apply(null,\(s))")
    }

    /// 豆瓣图片要带 Referer：把返回数据里的图片地址换成 nnimg://，由 ImgScheme 带 Referer 去拉
    private static let imgRe = try! NSRegularExpression(pattern: "https?:(\\\\?/\\\\?/)(img\\d+\\.doubanio\\.com)")
    private static func rewriteImages(_ s: String) -> String {
        imgRe.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "nnimg:$1$2")
    }

    // MARK: 异步调用

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let o = message.body as? [String: Any], let m = o["m"] as? String else { return }
        let a = o["a"] as? [Any] ?? []
        func s(_ i: Int) -> String { i < a.count ? (a[i] as? String ?? (a[i] as? NSNumber)?.stringValue ?? "") : "" }
        func n(_ i: Int) -> Int { i < a.count ? ((a[i] as? NSNumber)?.intValue ?? Int(s(i)) ?? 0) : 0 }
        switch m {
        case "fetch":
            let id = s(0), url = s(1), hs = s(2), timeout = n(3)
            var headers: [String: String]?
            if !hs.isEmpty, let d = hs.data(using: .utf8), let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                headers = h.mapValues { "\($0)" }
            }
            Net.shared.get(url, headers: headers, timeout: Double(timeout <= 0 ? 10000 : timeout) / 1000, maxBytes: 8 * 1024 * 1024) { [weak self] r in
                var body = r.code == 0 ? (r.error ?? "") : r.text
                if url.contains("douban.com") { body = MainVC.rewriteImages(body) }
                self?.callback(id, r.code, body, r.ms)
            }
        case "probe":
            let id = s(0), url = s(1), budget = n(2), max = n(3)
            Task {
                let o = await Net.shared.probe(url, budgetMs: budget > 0 ? budget : 8000, maxBytes: max > 0 ? max : 524288)
                let d = (try? JSONSerialization.data(withJSONObject: o)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"bps\":-1}"
                self.callback(id, 200, d, 0)
            }
        case "play":
            let json = s(0)
            DispatchQueue.main.async { self.openPlayer(json) }
        case "searchDone":
            DispatchQueue.main.async { self.player?.searchEnded() }
        case "addSrc":
            let key = s(0), json = s(1)
            DispatchQueue.main.async { self.player?.addSource(key: key, json: json) }
        case "toast":
            toast(s(0))
        case "upgrade":
            DispatchQueue.main.async {
                UIApplication.shared.open(URL(string: "https://github.com/zknjjjx/NiuniuTV")!)
            }
        default: break
        }
    }

    private func openPlayer(_ json: String) {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if let p = player { p.dismiss(animated: false) }
        let p = PlayerVC(data: o)
        p.onClose = { [weak self] in self?.playerClosed() }
        p.modalPresentationStyle = .fullScreen
        player = p
        present(p, animated: true)
    }

    // MARK: 同步调用（prompt）

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard prompt.hasPrefix("__nn__"), let d = prompt.dropFirst(6).data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let m = o["m"] as? String else {
            let ac = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            ac.addTextField { $0.text = defaultText }
            ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(ac.textFields?.first?.text) })
            present(ac, animated: true)
            return
        }
        let a = o["a"] as? [Any] ?? []
        func s(_ i: Int) -> String { i < a.count ? (a[i] as? String ?? "") : "" }
        switch m {
        case "version": completionHandler(MainVC.version)
        case "cfg": completionHandler(Cfg.get(s(0)))
        case "setCfg": Cfg.set(s(0), s(1)); completionHandler("")
        case "history": completionHandler(Hist.json())
        case "delHistory": Hist.remove(s(0)); completionHandler("")
        case "cacheInfo":
            let used = SegProxy.shared.usedBytes() + MainVC.dirSize(FileManager.default.temporaryDirectory)
                + (URLCache.shared.currentDiskUsage) + imgScheme.usedBytes
            let mb = (Double(used) / 1048576 * 10).rounded() / 10
            completionHandler("{\"mb\":\(mb),\"max\":\(SegProxy.savedLimitMB())}")
        case "cacheClear":
            if player == nil { SegProxy.shared.reset() }
            URLCache.shared.removeAllCachedResponses()
            imgScheme.clear()
            if let l = try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil) {
                for f in l { try? FileManager.default.removeItem(at: f) }
            }
            WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
            completionHandler("")
        case "setCacheMax": SegProxy.shared.setLimitMB(Int(s(0)) ?? 1024); completionHandler("")
        default: completionHandler("")
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(ac, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(ac, animated: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = navigationAction.request.url, let sc = u.scheme, sc == "http" || sc == "https", navigationAction.targetFrame?.isMainFrame ?? true {
            UIApplication.shared.open(u)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    static let bridgeJS = """
    (function(){
      function s(m,a){try{return prompt("__nn__"+JSON.stringify({m:m,a:a||[]}));}catch(e){return "";}}
      function p(m,a){try{window.webkit.messageHandlers.nn.postMessage({m:m,a:a||[]});}catch(e){}}
      window.NN={
        phone:function(){return true;},
        version:function(){return s("version")||"0";},
        cfg:function(k){var v=s("cfg",[String(k)]);return v==null?"":v;},
        setCfg:function(k,v){s("setCfg",[String(k),v==null?"":String(v)]);},
        history:function(){return s("history")||"[]";},
        delHistory:function(k){s("delHistory",[String(k)]);},
        lan:function(){return "{}";},
        apkInfo:function(){return '{"n":0}';},
        apkClean:function(){return 0;},
        cacheInfo:function(){return s("cacheInfo")||'{"mb":0,"max":1024}';},
        cacheClear:function(){s("cacheClear");},
        setCacheMax:function(n){s("setCacheMax",[String(n)]);},
        fetch:function(id,u,h,t){p("fetch",[id,u,h||"",t||0]);},
        probe:function(id,u,b,m){p("probe",[id,u,b||0,m||0]);},
        play:function(j){p("play",[j]);},
        searchDone:function(){p("searchDone");},
        addSrc:function(k,j){p("addSrc",[k,j]);},
        prefetch:function(){},
        upgrade:function(u){p("upgrade",[u]);},
        toast:function(m){p("toast",[String(m)]);},
        exit:function(){},
        splashDone:function(){}
      };
    })();
    (function(){
      var opts=[512,1024,2048,4096];
      function info(){try{return JSON.parse(NN.cacheInfo());}catch(e){return {mb:0,max:1024};}}
      function gb(m){return m>=1024?(m/1024)+" GB":m+" MB";}
      function fix(){
        var a=document.getElementById("sApk");
        if(!a||a._nnios)return;
        a._nnios=1;
        a.innerHTML='<span>清除缓存</span><small id="sApkS"></small>';
        var sm=a.querySelector("small");
        function show(){sm.textContent="已用 "+info().mb+" MB，点一下清除";}
        show();
        var ok=function(){NN.cacheClear();setTimeout(show,400);NN.toast("缓存已清除");};
        Object.defineProperty(a,"_ok",{get:function(){return ok;},set:function(){},configurable:true});
        var b=document.createElement("div");
        b.className="setrow f";b.id="sCacheMax";
        b.innerHTML='<span>缓存上限</span><small></small>';
        var bs=b.querySelector("small");
        function showMax(){bs.textContent="播放缓存最多 "+gb(info().max)+"，点一下切换";}
        showMax();
        b._ok=function(){var k=opts.indexOf(info().max);NN.setCacheMax(opts[(k+1)%opts.length]);showMax();};
        a.parentNode.insertBefore(b,a.nextSibling);
      }
      function go(){new MutationObserver(fix).observe(document.documentElement,{childList:true,subtree:true});}
      if(document.documentElement)go();else document.addEventListener("DOMContentLoaded",go);
    })();
    """

    static func dirSize(_ u: URL) -> Int {
        var n = 0
        if let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e { n += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        }
        return n
    }
}

/// 避免 WKUserContentController 强引用控制器
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(uc, didReceive: message)
    }
}

/// nn://app/... → App 包里的 web 目录
final class AppScheme: NSObject, WKURLSchemeHandler {
    private static let types = ["html": "text/html", "js": "application/javascript", "css": "text/css", "png": "image/png",
                                "jpg": "image/jpeg", "json": "application/json", "svg": "image/svg+xml", "woff2": "font/woff2"]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let root = Bundle.main.bundleURL.appendingPathComponent("web")
        let file = root.appendingPathComponent(String(path.dropFirst()))
        guard file.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path), let data = try? Data(contentsOf: file) else {
            task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let mime = AppScheme.types[file.pathExtension.lowercased()] ?? "application/octet-stream"
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mime + (mime.hasPrefix("text") || mime.hasSuffix("javascript") ? "; charset=utf-8" : ""),
                                                  "Content-Length": "\(data.count)", "Cache-Control": "no-cache"])!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// nnimg://imgN.doubanio.com/... → 带 Referer 拉豆瓣图片
final class ImgScheme: NSObject, WKURLSchemeHandler {
    private var stopped = Set<ObjectIdentifier>()
    private let lock = NSLock()
    private let cache: NSCache<NSString, NSData> = { let c = NSCache<NSString, NSData>(); c.totalCostLimit = 64 << 20; return c }()
    private var used = 0
    var usedBytes: Int { used }
    func clear() { cache.removeAllObjects(); used = 0 }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let real = "https" + url.absoluteString.dropFirst("nnimg".count)
        let id = ObjectIdentifier(task)
        if let d = cache.object(forKey: real as NSString) { deliver(task, id, url, d as Data, "image/jpeg"); return }
        Net.shared.get(real, headers: ["Referer": "https://movie.douban.com/"], timeout: 15) { [weak self] r in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if r.code >= 200 && r.code < 300 && !r.body.isEmpty {
                    self.cache.setObject(r.body as NSData, forKey: real as NSString, cost: r.body.count)
                    self.used = min(64 << 20, self.used + r.body.count)
                    self.deliver(task, id, url, r.body, r.type.isEmpty ? "image/jpeg" : r.type)
                } else {
                    self.lock.lock(); let gone = self.stopped.remove(id) != nil; self.lock.unlock()
                    if !gone { task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)) }
                }
            }
        }
    }

    private func deliver(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, _ url: URL, _ data: Data, _ type: String) {
        lock.lock(); let gone = stopped.remove(id) != nil; lock.unlock()
        if gone { return }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": type, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*"])!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task)); lock.unlock()
    }
}
