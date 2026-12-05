import UIKit
import AVFoundation

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        SegProxy.shared.start()
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 64 << 20, diskPath: nil)
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.backgroundColor = UIColor(red: 0x0B / 255.0, green: 0x0C / 255.0, blue: 0x10 / 255.0, alpha: 1)
        w.rootViewController = MainVC()
        w.makeKeyAndVisible()
        window = w
        return true
    }

    /// 首页只竖屏（iPad 不限）；播放器可横可竖
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        var top = window?.rootViewController
        while let p = top?.presentedViewController { top = p }
        if let m = top?.supportedInterfaceOrientations { return m }
        return .portrait
    }
}

let bgColor = UIColor(red: 0x0B / 255.0, green: 0x0C / 255.0, blue: 0x10 / 255.0, alpha: 1)
let accent = UIColor(red: 1.0, green: 0xA4 / 255.0, blue: 0x77 / 255.0, alpha: 1)
