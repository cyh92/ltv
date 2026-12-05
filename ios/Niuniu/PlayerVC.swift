import UIKit
import AVFoundation
import AVKit
import MediaPlayer

final class Src {
    var site: String
    var eps: [(name: String, url: String)]
    var bps: Int64
    var h: Int
    var dur: Int64
    var br: Int64
    init(_ o: [String: Any]) {
        site = o["site"] as? String ?? ""
        eps = (o["eps"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", $0["url"] as? String ?? "") }
        bps = (o["bps"] as? NSNumber)?.int64Value ?? 0
        h = (o["h"] as? NSNumber)?.intValue ?? 0
        dur = (o["dur"] as? NSNumber)?.int64Value ?? 0
        br = (o["br"] as? NSNumber)?.int64Value ?? 0
    }
}

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// 播放器：自动换源（起播 12 秒没画面、卡顿 20 秒、播放出错）、选集、换源、画中画、续播记录
final class PlayerVC: UIViewController, UITableViewDataSource, UITableViewDelegate, AVPictureInPictureControllerDelegate, UIGestureRecognizerDelegate {
    var onClose: (() -> Void)?
    private let data: [String: Any]
    private var sources: [Src]
    private var si: Int, ei: Int
    private var resumePos: Double
    private let wantDur: Int64
    private var searchOver: Bool
    private var autoSrc = true
    private var failed = Set<Int>()

    private let player = AVPlayer()
    private let pv = PlayerLayerView()
    private var pip: AVPictureInPictureController?
    private var loader: HLSLoader?
    private var obs = [NSKeyValueObservation]()
    private var itemObs = [NSKeyValueObservation]()
    private var timeObs: Any?
    private var curUrl = ""
    private var started = false
    private var loadAt = Date()
    private var bufSince: Date?
    private var seekAt = Date.distantPast
    private var errN = 0
    private var errAt = Date.distantPast
    private var watchdog: Timer?
    private var saver: Timer?
    private var gone = false
    private var probeQ = [Int]()
    private var probing = false, probeBusy = false, settled = false
    private var sliding = false
    private var landscape = false
    private var pendingSeek = 0.0
    /// 最近一次确认的播放进度（换源、重试都从这里接着播）
    private var lastPos = 0.0
    private let stage = UIView()
    private var fullB: UIButton!
    private var epB: UIButton!, srcB: UIButton!
    private var lastFull: Bool?

    // UI
    private let osd = UIView()
    private let topBar = UIView(), bottomBar = UIView()
    private let titleL = UILabel()
    private let statusL = PaddedLabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let playB = UIButton(type: .system)
    private let slider = UISlider()
    private let curL = UILabel(), durL = UILabel()
    private let panel = UIView()
    private let seg = UISegmentedControl(items: ["选集", "片源"])
    private let table = UITableView(frame: .zero, style: .plain)
    private var curTab = 0
    private var hideTimer: Timer?

    init(data: [String: Any]) {
        self.data = data
        sources = (data["sources"] as? [[String: Any]] ?? []).map(Src.init)
        si = (data["si"] as? NSNumber)?.intValue ?? 0
        ei = (data["ei"] as? NSNumber)?.intValue ?? 0
        resumePos = ((data["pos"] as? NSNumber)?.doubleValue ?? 0) / 1000
        wantDur = (data["want"] as? NSNumber)?.int64Value ?? 0
        searchOver = !((data["searching"] as? Bool) ?? false)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var isFull: Bool { view.bounds.width > view.bounds.height }
    override var prefersStatusBarHidden: Bool { isFull }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { isFull }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { landscape ? .landscape : .portrait }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        pv.playerLayer.player = player
        pv.playerLayer.videoGravity = .resizeAspect
        stage.backgroundColor = .black
        stage.clipsToBounds = true
        view.addSubview(stage)
        pv.frame = stage.bounds
        pv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stage.addSubview(pv)
        player.automaticallyWaitsToMinimizeStalling = true
        if AVPictureInPictureController.isPictureInPictureSupported() {
            pip = AVPictureInPictureController(playerLayer: pv.playerLayer)
            pip?.delegate = self
            if #available(iOS 14.2, *) { pip?.canStartPictureInPictureAutomaticallyFromInline = true }
        }
        buildUI()
        obs.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in DispatchQueue.main.async { self?.statusChanged() } })
        timeObs = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in self?.tick() }
        NotificationCenter.default.addObserver(self, selector: #selector(ended(_:)), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(failedToEnd(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        setupRemote()

        if resumePos <= 0, let old = Hist.get(data["key"] as? String ?? ""), (old["ei"] as? NSNumber)?.intValue == ei {
            resumePos = ((old["pos"] as? NSNumber)?.doubleValue ?? 0) / 1000
        }
        load(resumePos)
        saver = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.save() }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showOsd()
    }

    private func close() {
        save()
        gone = true
        watchdog?.invalidate(); saver?.invalidate(); hideTimer?.invalidate()
        if let t = timeObs { player.removeTimeObserver(t); timeObs = nil }
        obs.removeAll(); itemObs.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
        SegProxy.shared.reset()
        NotificationCenter.default.removeObserver(self)
        UIApplication.shared.isIdleTimerDisabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let rc = MPRemoteCommandCenter.shared()
        [rc.playCommand, rc.pauseCommand, rc.togglePlayPauseCommand, rc.skipForwardCommand, rc.skipBackwardCommand, rc.changePlaybackPositionCommand].forEach { $0.removeTarget(nil) }
        landscape = false
        rotate(landscape: false)
        dismiss(animated: true) { [onClose] in onClose?() }
    }

    /// 竖屏：上面 16:9 播放、下面选集/片源；横屏（点全屏）：铺满，选集/片源改成右侧浮层
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        let full = isFull
        if full {
            stage.frame = b
            let w = min(b.width, b.width * 0.46 + 60)
            panel.frame = CGRect(x: b.width - w, y: 0, width: w, height: b.height)
        } else {
            let top = view.safeAreaInsets.top
            let h = (b.width * 9 / 16).rounded()
            stage.frame = CGRect(x: 0, y: top, width: b.width, height: h)
            panel.frame = CGRect(x: 0, y: top + h, width: b.width, height: max(0, b.height - top - h))
        }
        if lastFull != full {
            lastFull = full
            applyMode(full)
        }
    }

    private func applyMode(_ full: Bool) {
        fullB?.setImage(UIImage(systemName: full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        epB?.isHidden = !full
        srcB?.isHidden = !full
        panel.backgroundColor = full ? UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 0.96) : bgColor
        if full {
            panel.isHidden = true
        } else {
            refreshSegTitles()
            panel.isHidden = false
            table.reloadData()
            scrollToCurrent()
        }
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private func refreshSegTitles() {
        seg.selectedSegmentIndex = curTab
        seg.setTitle("选集 \(eps(si).count)", forSegmentAt: 0)
        seg.setTitle("片源 \(sources.count)", forSegmentAt: 1)
    }

    private func rotate(landscape l: Bool) {
        landscape = l
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            presentingViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: l ? .landscape : .portrait)) { _ in }
        } else {
            UIDevice.current.setValue((l ? UIInterfaceOrientation.landscapeRight : .portrait).rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    // MARK: - 播放

    private func eps(_ s: Int) -> [(name: String, url: String)] { s >= 0 && s < sources.count ? sources[s].eps : [] }
    private func epName() -> String { let a = eps(si); return ei >= 0 && ei < a.count ? a[ei].name : "" }

    private func load(_ pos: Double) {
        let a = eps(si)
        if a.isEmpty { switchSource("没有剧集"); return }
        if ei >= a.count { ei = a.count - 1 }
        let url = a[ei].url
        started = false
        lastPos = pos
        curUrl = url
        loadAt = Date()
        bufSince = Date()
        updateTitle()
        let lower = url.lowercased()
        let direct = [".mp4", ".mkv", ".flv", ".mov", ".m4v", ".webm"].contains { lower.components(separatedBy: "?")[0].hasSuffix($0) }
        if direct || !(lower.hasPrefix("http")) {
            start(url: url, hls: false, pos: pos)
        } else if lower.contains(".m3u8") {
            start(url: url, hls: true, pos: pos)
        } else {
            // 地址不带扩展名：先看内容是不是播放列表
            Net.shared.get(url, timeout: 8, maxBytes: 4096) { [weak self] r in
                DispatchQueue.main.async {
                    guard let self = self, !self.gone, self.curUrl == url else { return }
                    self.start(url: url, hls: r.text.contains("#EXTM3U") || r.text.contains("#EXTINF"), pos: pos)
                }
            }
        }
        armWatchdog()
    }

    private func start(url: String, hls: Bool, pos: Double) {
        SegProxy.shared.reset()
        let opts: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": Net.UA]]
        let asset: AVURLAsset
        if hls, let u = URL(string: HLSLoader.wrap(url)) {
            let l = HLSLoader()
            l.startAt = pos
            l.onRemoved = { [weak self] sec in DispatchQueue.main.async { if sec >= 5 { self?.showStatus("已跳过 \(sec) 秒广告", 2500) } } }
            loader = l
            asset = AVURLAsset(url: u, options: opts)
            asset.resourceLoader.setDelegate(l, queue: l.queue)
        } else if let u = URL(string: SegProxy.wantsFile(url) ? (SegProxy.shared.registerFile(url) ?? url) : url) {
            asset = AVURLAsset(url: u, options: opts)
        } else { switchSource("地址无效"); return }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 60
        itemObs = [item.observe(\.status, options: [.new]) { [weak self] it, _ in
            DispatchQueue.main.async {
                guard let self = self, it === self.player.currentItem else { return }
                if it.status == .failed { self.playError(it.error) }
                else if it.status == .readyToPlay, self.pendingSeek > 1 {
                    let t = self.pendingSeek
                    it.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)) { [weak self] ok in
                        DispatchQueue.main.async {
                            guard let self = self, it === self.player.currentItem else { return }
                            if ok || self.started { self.pendingSeek = 0 }
                        }
                    }
                }
            }
        }, item.observe(\.presentationSize, options: [.new]) { [weak self] it, _ in
            DispatchQueue.main.async { self?.sizeChanged(it.presentationSize) }
        }]
        pendingSeek = pos
        player.replaceCurrentItem(with: item)
        player.play()
        updateNowPlaying()
    }

    private func sizeChanged(_ sz: CGSize) {
        guard sz.width > 0, sz.height > 0 else { return }
        sources[safe: si]?.h = max(Int(sz.height), Int(sz.width) * 9 / 16)
        // 竖屏短剧：切到竖屏 9:16 铺满
        if sz.height > sz.width * 1.2, landscape, !started { rotate(landscape: false) }
    }

    private func statusChanged() {
        guard !gone else { return }
        switch player.timeControlStatus {
        case .playing:
            spinner.stopAnimating()
            bufSince = nil
            if !started {
                started = true
                failed.removeAll()
                if wantDur > 0, let d = player.currentItem?.duration.seconds, d.isFinite, d > 60 { sources[safe: si]?.dur = Int64(d) }
                probeRest()
            }
        case .waitingToPlayAtSpecifiedRate:
            spinner.startAnimating()
            if bufSince == nil { bufSince = Date() }
        default:
            spinner.stopAnimating()
            bufSince = nil
        }
        refreshPlayButton()
        updateNowPlaying()
    }

    private func armWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkWatchdog() }
    }

    private func checkWatchdog() {
        guard !gone else { return }
        let now = Date()
        if !started {
            if player.timeControlStatus == .paused && player.currentItem?.status == .readyToPlay { return }
            if now.timeIntervalSince(loadAt) >= 12 { switchSource("起播太慢"); return }
        } else if let b = bufSince, player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            let limit: Double = now.timeIntervalSince(seekAt) < 10 ? 25 : 20
            if now.timeIntervalSince(b) >= limit { switchSource("卡顿太久") }
        }
    }

    private func playError(_ e: Error?) {
        guard !gone else { return }
        let now = Date()
        if now.timeIntervalSince(errAt) > 90 { errN = 0 }
        errAt = now
        let ns = e as NSError?
        let net = ns?.domain == NSURLErrorDomain || (ns?.code ?? 0) == -11800 || (ns?.code ?? 0) == -12938
        if started && net && errN < 3 {
            errN += 1
            showStatus("网络波动，重试中（\(errN)/3）", 2500)
            let pos = currentPos()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 * Double(errN)) { [weak self] in
                guard let self = self, !self.gone else { return }
                let keep = self.started
                self.load(pos.isFinite ? pos : 0)
                self.started = keep
            }
            return
        }
        errN = 0
        switchSource("播放出错")
    }

    @objc private func ended(_ n: Notification) {
        guard (n.object as? AVPlayerItem) === player.currentItem, !gone else { return }
        nextEpisode()
    }

    @objc private func failedToEnd(_ n: Notification) {
        guard (n.object as? AVPlayerItem) === player.currentItem, !gone else { return }
        playError(n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
    }

    private func currentPos() -> Double {
        if pendingSeek > 0 { return pendingSeek }
        if !started { return lastPos }
        let t = player.currentTime().seconds
        return t.isFinite && t > 0 ? t : lastPos
    }

    /// 当前源不行 → 同一集换下一个源，保留进度
    private func switchSource(_ why: String) {
        guard !gone else { return }
        let pos = currentPos()
        failed.insert(si)
        let name = epName()
        var c = -1, idx = -1
        var bs = Int64.min
        for i in sources.indices where i != si && !failed.contains(i) {
            let a = eps(i)
            if a.isEmpty { continue }
            let k = matchEp(a, name, ei)
            if k < 0 { continue }
            let sc = Int64(tierOf(sources[i])) * 10_000_000_000 + sources[i].bps
            if sc > bs { bs = sc; c = i; idx = k }
        }
        if c >= 0 {
            si = c; ei = idx
            showStatus("\(why)，自动换到「\(sources[si].site)」", 3500)
            load(pos)
            if panelOn { refreshSegTitles(); table.reloadData() }
            return
        }
        watchdog?.invalidate()
        showStatus("所有片源都试过了，点「换源」手动选", 0)
        failed.removeAll()
    }

    private func matchEp(_ a: [(name: String, url: String)], _ name: String, _ idx: Int) -> Int {
        let want = digits(name)
        if !want.isEmpty { if let i = a.firstIndex(where: { digits($0.name) == want }) { return i } }
        if a.count == 1 && idx > 0 { return -1 }
        return idx < a.count ? idx : -1
    }

    private func digits(_ s: String) -> String {
        guard let r = s.range(of: "\\d+", options: .regularExpression), let n = Int(s[r]) else { return "" }
        return String(n)
    }

    private func nextEpisode() {
        let a = eps(si)
        save()
        if ei + 1 < a.count {
            ei += 1
            failed.removeAll()
            showStatus("自动播放下一集：\(epName())", 3000)
            load(0)
        } else {
            close()
        }
    }

    private func save() {
        guard player.currentItem != nil, si < sources.count else { return }
        let pos = currentPos()
        if !started && pos <= 0 { return }
        let d = player.currentItem?.duration.seconds ?? 0
        let o: [String: Any] = [
            "key": data["key"] as? String ?? "", "title": data["title"] as? String ?? "", "pic": data["pic"] as? String ?? "",
            "id": "\(data["id"] ?? "")", "type": data["type"] as? String ?? "", "year": "\(data["year"] ?? "")",
            "ei": ei, "epName": epName(), "eps": eps(si).count, "pos": Int64(pos * 1000),
            "dur": d.isFinite ? Int64(d * 1000) : 0, "site": sources[si].site, "t": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        Hist.put(o)
    }

    // MARK: - 后台测速与搜源

    private func durOff(_ s: Src) -> Bool { wantDur > 0 && s.dur > 0 && abs(s.dur - wantDur) > max(600, Int64(Double(wantDur) * 0.12)) }

    private func tierOf(_ s: Src) -> Int {
        let b = s.bps
        if b < 0 { return 0 }
        if b == 0 { return 1 }
        if durOff(s) { return 1 }
        let r = s.h >= 1000 ? 3 : (s.h >= 700 || s.h == 0) ? 2 : 1
        let need: Double = r == 3 ? 0.2 * 1048576 : r == 2 ? 0.15 * 1048576 : 0
        return (Double(b) >= need ? r : 1) + 1
    }

    private func bestSource() -> Int {
        let name = epName()
        var best = si
        var bs = Int64.min
        for i in sources.indices {
            if failed.contains(i) && i != si { continue }
            let a = eps(i)
            if a.isEmpty || matchEp(a, name, ei) < 0 { continue }
            let sc = Int64(tierOf(sources[i])) * 10_000_000_000 + max(0, sources[i].bps)
            if sc > bs { bs = sc; best = i }
        }
        return best
    }

    private func probeRest() {
        if probing { return }
        probing = true
        for (i, s) in sources.enumerated() where s.bps == 0 && !s.eps.isEmpty { probeQ.append(i) }
        kickProbe()
        DispatchQueue.main.asyncAfter(deadline: .now() + 100) { [weak self] in self?.searchOver = true; self?.checkAllDone() }
        checkAllDone()
    }

    func searchEnded() { searchOver = true; checkAllDone() }

    func addSource(key: String, json: String) {
        guard !gone, (data["key"] as? String) == key, let d = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        let n = Src(o)
        guard let u = n.eps.first?.url else { return }
        if sources.contains(where: { $0.site == n.site && $0.eps.first?.url == u }) { return }
        n.bps = 0
        sources.append(n)
        if probing { probeQ.append(sources.count - 1); kickProbe() }
        if panelOn && curTab == 1 { table.reloadData() }
    }

    private func kickProbe() {
        guard probing, !probeBusy, !gone, !probeQ.isEmpty else { return }
        probeBusy = true
        let k = probeQ.removeFirst()
        guard let url = sources[safe: k]?.eps.first?.url else { probeBusy = false; kickProbe(); return }
        Task { [weak self] in
            let o = await Net.shared.probe(url, budgetMs: 8000, maxBytes: 524288)
            await MainActor.run {
                guard let self = self, !self.gone else { return }
                if let s = self.sources[safe: k] {
                    s.bps = (o["bps"] as? Int64) ?? 0
                    if let h = o["h"] as? Int { s.h = h }
                    if let d = o["dur"] as? Int64, s.dur == 0 { s.dur = d }
                    if let b = o["br"] as? Int64 { s.br = b }
                }
                if self.panelOn { self.refreshSegTitles(); if self.curTab == 1 { self.table.reloadData() } }
                self.probeBusy = false
                if self.probeQ.isEmpty { self.checkAllDone() } else { self.kickProbe() }
            }
        }
    }

    /// 搜源和测速全部结束：换源列表按自动选源顺序重排；自动模式下若当前不是 1080 或缓存不到 1 分钟、且有档次更高的源，就换过去一次
    private func checkAllDone() {
        guard !settled, !gone, started, searchOver, probeQ.isEmpty, !probeBusy else { return }
        settled = true
        let order = sources.indices.sorted {
            let a = Int64(tierOf(sources[$0])) * 10_000_000_000 + max(0, sources[$0].bps)
            let b = Int64(tierOf(sources[$1])) * 10_000_000_000 + max(0, sources[$1].bps)
            return a > b
        }
        var map = [Int](repeating: 0, count: sources.count)
        for (k, o) in order.enumerated() { map[o] = k }
        sources = order.map { sources[$0] }
        failed = Set(failed.compactMap { $0 < map.count ? map[$0] : nil })
        si = map[si]
        if panelOn { refreshSegTitles(); table.reloadData() }
        guard autoSrc else { return }
        let cur = sources[si]
        let pos = currentPos()
        let ahead: Double = {
            guard let r = player.currentItem?.loadedTimeRanges.first?.timeRangeValue else { return 0 }
            return r.end.seconds - pos
        }()
        if cur.h >= 1000 && ahead >= 60 { return }
        let to = bestSource()
        if to == si || tierOf(sources[to]) <= tierOf(cur) { return }
        let idx = matchEp(eps(to), epName(), ei)
        if idx < 0 { return }
        si = to; ei = idx; failed.removeAll()
        showStatus("测完了，换到更清楚的「\(sources[si].site)」", 3500)
        load(pos)
    }

    // MARK: - 界面

    private func buildUI() {
        osd.frame = stage.bounds
        osd.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stage.addSubview(osd)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        let dbl = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        dbl.numberOfTapsRequired = 2
        dbl.delegate = self
        tap.require(toFail: dbl)
        stage.addGestureRecognizer(tap)
        stage.addGestureRecognizer(dbl)

        for b in [topBar, bottomBar] {
            b.translatesAutoresizingMaskIntoConstraints = false
            osd.addSubview(b)
        }
        let topGrad = GradientView(top: true), botGrad = GradientView(top: false)
        for (g, b) in [(topGrad, topBar), (botGrad, bottomBar)] {
            g.translatesAutoresizingMaskIntoConstraints = false
            b.insertSubview(g, at: 0)
            NSLayoutConstraint.activate([g.leadingAnchor.constraint(equalTo: osd.leadingAnchor), g.trailingAnchor.constraint(equalTo: osd.trailingAnchor),
                                         g.topAnchor.constraint(equalTo: b.topAnchor, constant: b === topBar ? -40 : 0),
                                         g.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: b === bottomBar ? 40 : 0)])
        }
        let g = osd.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 8), topBar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -8),
            topBar.topAnchor.constraint(equalTo: g.topAnchor, constant: 4), topBar.heightAnchor.constraint(equalToConstant: 48),
            bottomBar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 8), bottomBar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -8),
            bottomBar.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -4), bottomBar.heightAnchor.constraint(equalToConstant: 52),
        ])

        let back = iconButton("chevron.backward", #selector(backTapped))
        titleL.textColor = .white
        titleL.font = .systemFont(ofSize: 17, weight: .semibold)
        titleL.lineBreakMode = .byTruncatingTail
        epB = textButton("选集", #selector(epTapped))
        srcB = textButton("换源", #selector(srcTapped))
        let pipB = iconButton("pip.enter", #selector(pipTapped))
        let airplay = AVRoutePickerView()
        airplay.tintColor = .white
        airplay.activeTintColor = accent
        let top = UIStackView(arrangedSubviews: [back, titleL, UIView(), epB, srcB, pipB, airplay])
        top.spacing = 10
        top.alignment = .center
        titleL.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pipB.isHidden = pip == nil
        fill(topBar, top)
        airplay.widthAnchor.constraint(equalToConstant: 36).isActive = true

        let rew = iconButton("gobackward.10", #selector(rewTapped))
        let fwd = iconButton("goforward.10", #selector(fwdTapped))
        playB.tintColor = .white
        playB.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)
        playB.widthAnchor.constraint(equalToConstant: 40).isActive = true
        refreshPlayButton()
        for l in [curL, durL] {
            l.textColor = .white
            l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            l.text = "0:00"
            l.setContentHuggingPriority(.required, for: .horizontal)
        }
        slider.minimumTrackTintColor = accent
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.setThumbImage(thumb(), for: .normal)
        slider.addTarget(self, action: #selector(slideBegin), for: .touchDown)
        slider.addTarget(self, action: #selector(slideChange), for: .valueChanged)
        slider.addTarget(self, action: #selector(slideEnd), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        fullB = iconButton("arrow.up.left.and.arrow.down.right", #selector(rotateTapped))
        let bottom = UIStackView(arrangedSubviews: [playB, rew, fwd, curL, slider, durL, fullB])
        bottom.spacing = 12
        bottom.alignment = .center
        fill(bottomBar, bottom)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(spinner)
        statusL.textColor = .white
        statusL.font = .systemFont(ofSize: 15)
        statusL.backgroundColor = UIColor(white: 0, alpha: 0.6)
        statusL.layer.cornerRadius = 8
        statusL.clipsToBounds = true
        statusL.numberOfLines = 0
        statusL.textAlignment = .center
        statusL.alpha = 0
        statusL.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(statusL)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: stage.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            statusL.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            statusL.bottomAnchor.constraint(equalTo: stage.safeAreaLayoutGuide.bottomAnchor, constant: -64),
            statusL.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -40),
        ])
        spinner.startAnimating()

        // 选集 / 换源面板（右侧）
        panel.backgroundColor = UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 0.96)
        panel.isHidden = true
        view.addSubview(panel)
        seg.selectedSegmentTintColor = accent
        seg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
        seg.setTitleTextAttributes([.foregroundColor: UIColor.black], for: .selected)
        seg.addTarget(self, action: #selector(segChanged), for: .valueChanged)
        seg.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(seg)
        table.backgroundColor = .clear
        table.separatorColor = UIColor(white: 1, alpha: 0.08)
        table.dataSource = self
        table.delegate = self
        table.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(table)
        let pg = panel.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            seg.topAnchor.constraint(equalTo: pg.topAnchor, constant: 14), seg.leadingAnchor.constraint(equalTo: pg.leadingAnchor, constant: 14),
            seg.trailingAnchor.constraint(equalTo: pg.trailingAnchor, constant: -14),
            table.topAnchor.constraint(equalTo: seg.bottomAnchor, constant: 10), table.bottomAnchor.constraint(equalTo: pg.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: pg.leadingAnchor), table.trailingAnchor.constraint(equalTo: pg.trailingAnchor),
        ])
    }

    private func fill(_ host: UIView, _ v: UIView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(v)
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: host.leadingAnchor), v.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                                     v.topAnchor.constraint(equalTo: host.topAnchor), v.bottomAnchor.constraint(equalTo: host.bottomAnchor)])
    }

    private func iconButton(_ name: String, _ sel: Selector) -> UIButton {
        let b = UIButton(type: .system)
        b.setImage(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)), for: .normal)
        b.tintColor = .white
        b.addTarget(self, action: sel, for: .touchUpInside)
        b.widthAnchor.constraint(equalToConstant: 36).isActive = true
        return b
    }

    private func textButton(_ t: String, _ sel: Selector) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(t, for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
        b.addTarget(self, action: sel, for: .touchUpInside)
        return b
    }

    private func thumb() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { _ in
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 14, height: 14)).fill()
        }
    }

    private func updateTitle() {
        let t = data["title"] as? String ?? ""
        let e = eps(si).count > 1 ? "  " + epName() : ""
        titleL.text = t + e
    }

    private func refreshPlayButton() {
        let playing = player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        playB.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)), for: .normal)
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s), h = t / 3600, m = t % 3600 / 60, x = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, x) : String(format: "%d:%02d", m, x)
    }

    private func tick() {
        guard let it = player.currentItem else { return }
        if started, pendingSeek == 0, player.timeControlStatus == .playing {
            let t = player.currentTime().seconds
            if t.isFinite && t > 0 { lastPos = t }
        }
        if sliding { return }
        let d = it.duration.seconds, c = currentPos()
        curL.text = fmt(c)
        if d.isFinite && d > 0 { durL.text = fmt(d); slider.value = Float(c / d) } else { durL.text = "直播"; slider.value = 0 }
    }

    @objc private func slideBegin() { sliding = true; keepOsd() }
    @objc private func slideChange() {
        if let d = player.currentItem?.duration.seconds, d.isFinite { curL.text = fmt(Double(slider.value) * d) }
    }
    @objc private func slideEnd() {
        sliding = false
        if let d = player.currentItem?.duration.seconds, d.isFinite { seek(to: Double(slider.value) * d) }
        scheduleHide()
    }

    private func seek(to t: Double) {
        seekAt = Date()
        lastPos = max(0, t)
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
    }

    @objc private func rewTapped() { seek(to: currentPos() - 10); keepOsd(); scheduleHide() }
    @objc private func fwdTapped() { seek(to: currentPos() + 10); keepOsd(); scheduleHide() }
    @objc private func togglePlay() {
        if player.rate > 0 { player.pause() } else { player.play() }
        refreshPlayButton(); keepOsd(); scheduleHide()
    }
    @objc private func backTapped() { if isFull { rotate(landscape: false) } else { close() } }
    @objc private func rotateTapped() { rotate(landscape: !landscape); scheduleHide() }
    @objc private func pipTapped() {
        guard let p = pip else { return }
        if p.isPictureInPictureActive { p.stopPictureInPicture() } else { p.startPictureInPicture() }
    }
    @objc private func epTapped() { showPanel(0) }
    @objc private func srcTapped() { showPanel(1) }
    @objc private func segChanged() { curTab = seg.selectedSegmentIndex; table.reloadData(); scrollToCurrent() }

    @objc private func tapped() {
        if isFull && panelOn { hidePanel(); return }
        if osd.alpha > 0.5 { hideOsd() } else { showOsd() }
    }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        let x = g.location(in: stage).x, w = stage.bounds.width
        if x < w * 0.3 { rewTapped() } else if x > w * 0.7 { fwdTapped() } else { togglePlay() }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var v = touch.view
        while let x = v { if x is UIControl || x === panel || x === topBar || x === bottomBar { return x === osd }; v = x.superview }
        return true
    }

    private func showOsd() {
        UIView.animate(withDuration: 0.2) { self.osd.alpha = 1 }
        scheduleHide()
    }
    private func hideOsd() { UIView.animate(withDuration: 0.25) { self.osd.alpha = 0 } }
    private func keepOsd() { hideTimer?.invalidate(); if osd.alpha < 1 { UIView.animate(withDuration: 0.2) { self.osd.alpha = 1 } } }
    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self = self, !self.sliding, !(self.isFull && self.panelOn), self.player.rate > 0 else { return }
            self.hideOsd()
        }
    }

    private func showStatus(_ msg: String, _ ms: Int) {
        statusL.text = msg
        UIView.animate(withDuration: 0.2) { self.statusL.alpha = 1 }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideStatus), object: nil)
        if ms > 0 { perform(#selector(hideStatus), with: nil, afterDelay: Double(ms) / 1000) }
    }
    @objc private func hideStatus() { UIView.animate(withDuration: 0.3) { self.statusL.alpha = 0 } }

    private var panelOn: Bool { !panel.isHidden }

    private func showPanel(_ which: Int) {
        curTab = which
        refreshSegTitles()
        table.reloadData()
        panel.isHidden = false
        hideOsd()
        scrollToCurrent()
    }

    private func hidePanel() { if isFull { panel.isHidden = true } }

    private func scrollToCurrent() {
        let cur = curTab == 0 ? ei : (autoSrc ? 0 : si + 1)
        let n = table.numberOfRows(inSection: 0)
        if cur >= 0 && cur < n { table.scrollToRow(at: IndexPath(row: cur, section: 0), at: .middle, animated: false) }
    }

    private func resName(_ hh: Int) -> String {
        if hh >= 2000 { return "4K" }
        if hh >= 1300 { return "2K" }
        if hh >= 1000 { return "1080P" }
        if hh >= 700 { return "720P" }
        if hh >= 450 { return "480P" }
        return hh > 0 ? "\(hh)P" : ""
    }

    private func durName(_ s: Src) -> String {
        let d = s.dur
        if d <= 0 { return "" }
        return (d >= 3600 ? "\(d / 3600)小时\(d % 3600 / 60)分" : "\(d / 60)分钟") + (durOff(s) ? "（时长不符）" : "")
    }

    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { curTab == 0 ? eps(si).count : sources.count + 1 }

    func tableView(_ t: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let c = t.dequeueReusableCell(withIdentifier: "c") ?? UITableViewCell(style: .value1, reuseIdentifier: "c")
        c.backgroundColor = .clear
        c.selectionStyle = .none
        c.textLabel?.font = .systemFont(ofSize: 16)
        c.detailTextLabel?.font = .systemFont(ofSize: 12)
        let i = ip.row
        var left = "", right = ""
        let cur = curTab == 0 ? ei : (autoSrc ? 0 : si + 1)
        if curTab == 0 {
            left = eps(si)[safe: i]?.name ?? ""
            if i == cur { right = "正在播放" }
        } else if i == 0 {
            left = "自动选择"
            right = autoSrc ? "当前 · " + (sources[safe: si]?.site ?? "") : "高清优先，卡了自动换"
        } else if let s = sources[safe: i - 1] {
            left = s.site
            var res = resName(s.h)
            let dn = durName(s)
            if !dn.isEmpty { res = res.isEmpty ? dn : res + " · " + dn }
            let sp = s.bps > 0 ? String(format: "%.1f MB/s · ", Double(s.bps) / 1048576) : (s.bps < 0 ? "不通 · " : "")
            right = (res.isEmpty ? "" : res + " · ") + sp + (i - 1 == si ? "正在播放" : "\(s.eps.count) 集")
        }
        c.textLabel?.text = left
        c.detailTextLabel?.text = right
        c.textLabel?.textColor = i == cur ? accent : UIColor(white: 1, alpha: 0.9)
        c.detailTextLabel?.textColor = i == cur ? accent.withAlphaComponent(0.8) : UIColor(white: 1, alpha: 0.5)
        return c
    }

    func tableView(_ t: UITableView, didSelectRowAt ip: IndexPath) {
        let i = ip.row
        let pos = currentPos()
        if curTab == 0 {
            if i != ei { save(); ei = i; failed.removeAll(); load(0) }
        } else if i == 0 {
            autoSrc = true
            let to = bestSource()
            if to != si, let idx = Optional(matchEp(eps(to), epName(), ei)), idx >= 0 { si = to; ei = idx; failed.removeAll(); load(pos) }
        } else {
            autoSrc = false
            let to = i - 1
            if to != si {
                let idx = matchEp(eps(to), epName(), ei)
                if idx < 0 { showStatus("这个片源没有这一集", 2500); return }
                si = to; ei = idx; failed.removeAll(); load(pos)
                showStatus("已换到「\(sources[si].site)」", 2500)
            }
        }
        hidePanel()
    }

    // MARK: - 锁屏/控制中心

    private func setupRemote() {
        let rc = MPRemoteCommandCenter.shared()
        rc.playCommand.addTarget { [weak self] _ in self?.player.play(); return .success }
        rc.pauseCommand.addTarget { [weak self] _ in self?.player.pause(); return .success }
        rc.togglePlayPauseCommand.addTarget { [weak self] _ in self?.togglePlay(); return .success }
        rc.skipForwardCommand.preferredIntervals = [10]
        rc.skipBackwardCommand.preferredIntervals = [10]
        rc.skipForwardCommand.addTarget { [weak self] _ in self?.fwdTapped(); return .success }
        rc.skipBackwardCommand.addTarget { [weak self] _ in self?.rewTapped(); return .success }
        rc.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { self?.seek(to: e.positionTime) }
            return .success
        }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [MPMediaItemPropertyTitle: titleL.text ?? "", MPNowPlayingInfoPropertyPlaybackRate: player.rate,
                                   MPNowPlayingInfoPropertyElapsedPlaybackTime: currentPos()]
        if let d = player.currentItem?.duration.seconds, d.isFinite { info[MPMediaItemPropertyPlaybackDuration] = d }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 画中画

    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        done(true)
    }
}

final class PaddedLabel: UILabel {
    override func drawText(in rect: CGRect) { super.drawText(in: rect.insetBy(dx: 14, dy: 8)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + 28, height: s.height + 16)
    }
}

final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    init(top: Bool) {
        super.init(frame: .zero)
        let g = layer as! CAGradientLayer
        let c = [UIColor(white: 0, alpha: 0.65).cgColor, UIColor.clear.cgColor]
        g.colors = top ? c : c.reversed()
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
}

extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
