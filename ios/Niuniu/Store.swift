import Foundation

/// 观看记录：key = 豆瓣类型+id（无豆瓣 id 时用片名），最多 60 条
enum Hist {
    private static let k = "hist.list"
    private static let lock = NSLock()

    static func all() -> [[String: Any]] {
        guard let s = UserDefaults.standard.string(forKey: k), let d = s.data(using: .utf8),
              let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
        return a
    }

    static func json() -> String { UserDefaults.standard.string(forKey: k) ?? "[]" }

    private static func write(_ a: [[String: Any]]) {
        if let d = try? JSONSerialization.data(withJSONObject: a), let s = String(data: d, encoding: .utf8) {
            UserDefaults.standard.set(s, forKey: k)
        }
    }

    static func put(_ item: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        let key = item["key"] as? String ?? ""
        var out = [item]
        for o in all() where (o["key"] as? String ?? "") != key && out.count < 60 { out.append(o) }
        write(out)
    }

    static func get(_ key: String) -> [String: Any]? { all().first { ($0["key"] as? String) == key } }

    static func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        write(all().filter { ($0["key"] as? String ?? "") != key })
    }
}

enum Cfg {
    static func get(_ k: String) -> String { UserDefaults.standard.string(forKey: "cfg." + k) ?? "" }
    static func set(_ k: String, _ v: String) { UserDefaults.standard.set(v, forKey: "cfg." + k) }
}
