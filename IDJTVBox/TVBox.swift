import UIKit
import AVKit
import AVFoundation

// MARK: - 数据模型

struct TVSite: Codable {
    var key: String
    var name: String
    var type: Int          // 0=XML采集 1=JSON采集 3=spider(不支持)
    var api: String
    var searchable: Int = 1
    var adult: Bool = false
    var enabled: Bool = true
    var manual: Bool = false
    var supported: Bool { (type == 0 || type == 1) && api.hasPrefix("http") }
}

struct TVLiveSrc: Codable {
    var name: String
    var url: String
    var epg: String? = nil
    var manual: Bool = false
}

struct TVConfig: Codable {
    var id: String
    var name: String
    var url: String
    var sites: [TVSite]
    var lives: [TVLiveSrc]
    var updatedAt: Double
}

struct TVFav: Codable {
    var title: String
    var pic: String
    var siteKey: String
    var siteName: String
    var api: String
    var type: Int
    var vodId: String
    var configId: String
}

struct TVHistory: Codable {
    var title: String
    var pic: String
    var epName: String
    var playUrl: String
    var siteName: String
    var time: Double
}

struct TVChannel: Codable {
    var name: String
    var group: String
    var urls: [String]
    var logo: String? = nil
    var tvgId: String? = nil
}

// MARK: - 存储（只用 idjtv.* 前缀，不碰宿主数据）

enum TVStore {
    static let d = UserDefaults.standard
    static func load<T: Decodable>(_ key: String, _ def: T) -> T {
        guard let data = d.data(forKey: key), let v = try? JSONDecoder().decode(T.self, from: data) else { return def }
        return v
    }
    static func save<T: Encodable>(_ key: String, _ v: T) {
        if let data = try? JSONEncoder().encode(v) { d.set(data, forKey: key) }
    }
    static var configs: [TVConfig] {
        get { load("idjtv.configs", []) }
        set { save("idjtv.configs", newValue) }
    }
    static var activeId: String? {
        get { d.string(forKey: "idjtv.active") }
        set { d.set(newValue, forKey: "idjtv.active") }
    }
    static var active: TVConfig? {
        let all = configs
        return all.first(where: { $0.id == activeId }) ?? all.first
    }
    static func update(_ cfg: TVConfig) {
        var all = configs
        if let i = all.firstIndex(where: { $0.id == cfg.id }) { all[i] = cfg } else { all.append(cfg) }
        configs = all
    }
    static var favs: [TVFav] {
        get { load("idjtv.favs", []) }
        set { save("idjtv.favs", newValue) }
    }
    static var history: [TVHistory] {
        get { load("idjtv.history", []) }
        set { save("idjtv.history", Array(newValue.prefix(100))) }
    }
    static var favChannels: [TVChannel] {
        get { load("idjtv.favChannels", []) }
        set { save("idjtv.favChannels", newValue) }
    }
    static var manualLives: [TVLiveSrc] {
        get { load("idjtv.manualLives", []) }
        set { save("idjtv.manualLives", newValue) }
    }
    static var searchWords: [String] {
        get { load("idjtv.searchWords", []) }
        set { save("idjtv.searchWords", Array(newValue.prefix(20))) }
    }
}

// MARK: - 网络

enum TVNet {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"]
        return URLSession(configuration: c)
    }()

    static func get(_ urlStr: String, completion: @escaping (Result<Data, Error>) -> Void) {
        guard let url = URL(string: urlStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? urlStr) else {
            completion(.failure(NSError(domain: "idjtv", code: -1, userInfo: [NSLocalizedDescriptionKey: "链接无效"])))
            return
        }
        session.dataTask(with: url) { data, resp, err in
            DispatchQueue.main.async {
                if let err = err { completion(.failure(err)); return }
                guard let data = data, !data.isEmpty else {
                    completion(.failure(NSError(domain: "idjtv", code: -2, userInfo: [NSLocalizedDescriptionKey: "站点无响应"])))
                    return
                }
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    completion(.failure(NSError(domain: "idjtv", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "站点返回 \(http.statusCode)"])))
                    return
                }
                completion(.success(data))
            }
        }.resume()
    }

    static func getText(_ urlStr: String, completion: @escaping (Result<String, Error>) -> Void) {
        get(urlStr) { r in
            switch r {
            case .success(let data):
                let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))) ?? ""
                completion(.success(s))
            case .failure(let e): completion(.failure(e))
            }
        }
    }
}

// 图片缓存
enum TVImg {
    static var cache = NSCache<NSString, UIImage>()
    static func load(_ urlStr: String, into iv: UIImageView) {
        iv.image = nil
        guard !urlStr.isEmpty, let url = URL(string: urlStr) else { return }
        if let img = cache.object(forKey: urlStr as NSString) { iv.image = img; return }
        TVNet.session.dataTask(with: url) { data, _, _ in
            guard let data = data, let img = UIImage(data: data) else { return }
            cache.setObject(img, forKey: urlStr as NSString)
            DispatchQueue.main.async { if iv.tag == urlStr.hashValue { iv.image = img } }
        }.resume()
        iv.tag = urlStr.hashValue
    }
}

// MARK: - TVBox 配置解析

enum TVConfigParser {
    // 配置可能是 JSON，也可能是 base64 包裹；容错处理注释与尾逗号
    static func parse(data: Data, url: String) -> TVConfig? {
        var text = String(data: data, encoding: .utf8) ?? ""
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasPrefix("{"), let decoded = Data(base64Encoded: text.filter { !$0.isWhitespace }),
           let s = String(data: decoded, encoding: .utf8) { text = s }
        // 去掉 // 注释行
        let lines = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        text = lines.joined(separator: "\n")
        guard let jsonData = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return nil }
        var sites: [TVSite] = []
        for raw in (obj["sites"] as? [[String: Any]]) ?? [] {
            let key = "\(raw["key"] ?? UUID().uuidString)"
            let name = "\(raw["name"] ?? key)"
            let type = (raw["type"] as? NSNumber)?.intValue ?? 0
            let api = "\(raw["api"] ?? "")"
            let searchable = (raw["searchable"] as? NSNumber)?.intValue ?? 1
            sites.append(TVSite(key: key, name: name, type: type, api: api, searchable: searchable))
        }
        var lives: [TVLiveSrc] = []
        for raw in (obj["lives"] as? [[String: Any]]) ?? [] {
            let name = "\(raw["name"] ?? "直播")"
            let u = "\(raw["url"] ?? "")"
            if u.hasPrefix("http") {
                lives.append(TVLiveSrc(name: name, url: u, epg: raw["epg"] as? String))
            }
        }
        let host = URL(string: url)?.host ?? "配置"
        return TVConfig(id: UUID().uuidString, name: host, url: url, sites: sites, lives: lives,
                        updatedAt: Date().timeIntervalSince1970)
    }
}

// MARK: - 采集站 API（Apple CMS）

struct TVCategory { var id: String; var name: String }
struct TVVod {
    var id: String; var name: String; var pic: String; var remarks: String
    var year: String = ""; var area: String = ""; var actor: String = ""
    var director: String = ""; var content: String = ""
    var playFrom: [String] = []; var playUrls: [[(String, String)]] = []  // 线路 -> [(集名,url)]
}

enum TVCMS {
    static func join(_ api: String, _ query: String) -> String {
        api + (api.contains("?") ? "&" : "?") + query
    }

    // 分类 + 首页列表
    static func home(site: TVSite, completion: @escaping (Result<([TVCategory], [TVVod]), Error>) -> Void) {
        if site.type == 1 {
            TVNet.get(join(site.api, "ac=list")) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let data):
                    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        completion(.failure(NSError(domain: "idjtv", code: -3, userInfo: [NSLocalizedDescriptionKey: "站点数据解析失败"]))); return
                    }
                    let cats = ((obj["class"] as? [[String: Any]]) ?? []).map {
                        TVCategory(id: "\($0["type_id"] ?? "")", name: "\($0["type_name"] ?? "")")
                    }
                    let vods = parseJSONList(obj)
                    completion(.success((cats, vods)))
                }
            }
        } else {
            TVNet.getText(join(site.api, "ac=list")) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let text):
                    let p = TVXMLParser(text: text)
                    completion(.success((p.categories, p.vods)))
                }
            }
        }
    }

    static func list(site: TVSite, categoryId: String?, page: Int, keyword: String?,
                     completion: @escaping (Result<([TVVod], Int), Error>) -> Void) {
        var q = "ac=detail&pg=\(page)"
        if let c = categoryId, !c.isEmpty { q += "&t=\(c)" }
        if let k = keyword, !k.isEmpty { q += "&wd=\(k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k)" }
        if site.type == 1 {
            TVNet.get(join(site.api, q)) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let data):
                    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        completion(.failure(NSError(domain: "idjtv", code: -3, userInfo: [NSLocalizedDescriptionKey: "站点数据解析失败"]))); return
                    }
                    let pageCount = (obj["pagecount"] as? NSNumber)?.intValue ?? 1
                    completion(.success((parseJSONList(obj), pageCount)))
                }
            }
        } else {
            TVNet.getText(join(site.api, q)) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let text):
                    let p = TVXMLParser(text: text)
                    completion(.success((p.vods, max(p.pageCount, 1))))
                }
            }
        }
    }

    static func detail(site: TVSite, vodId: String, completion: @escaping (Result<TVVod, Error>) -> Void) {
        if site.type == 1 {
            TVNet.get(join(site.api, "ac=detail&ids=\(vodId)")) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let data):
                    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let v = parseJSONList(obj).first else {
                        completion(.failure(NSError(domain: "idjtv", code: -4, userInfo: [NSLocalizedDescriptionKey: "详情获取失败"]))); return
                    }
                    completion(.success(v))
                }
            }
        } else {
            TVNet.getText(join(site.api, "ac=detail&ids=\(vodId)")) { r in
                switch r {
                case .failure(let e): completion(.failure(e))
                case .success(let text):
                    let p = TVXMLParser(text: text)
                    if let v = p.vods.first { completion(.success(v)) }
                    else { completion(.failure(NSError(domain: "idjtv", code: -4, userInfo: [NSLocalizedDescriptionKey: "详情获取失败"]))) }
                }
            }
        }
    }

    static func parseJSONList(_ obj: [String: Any]) -> [TVVod] {
        ((obj["list"] as? [[String: Any]]) ?? []).map { raw in
            var v = TVVod(id: "\(raw["vod_id"] ?? "")", name: "\(raw["vod_name"] ?? "")",
                          pic: "\(raw["vod_pic"] ?? "")", remarks: "\(raw["vod_remarks"] ?? "")")
            v.year = "\(raw["vod_year"] ?? "")"; v.area = "\(raw["vod_area"] ?? "")"
            v.actor = "\(raw["vod_actor"] ?? "")"; v.director = "\(raw["vod_director"] ?? "")"
            v.content = stripHTML("\(raw["vod_content"] ?? "")")
            let from = "\(raw["vod_play_from"] ?? "")"
            let urls = "\(raw["vod_play_url"] ?? "")"
            if !urls.isEmpty {
                v.playFrom = from.components(separatedBy: "$$$")
                v.playUrls = urls.components(separatedBy: "$$$").map { parseEpisodes($0) }
                while v.playFrom.count < v.playUrls.count { v.playFrom.append("线路\(v.playFrom.count + 1)") }
            }
            return v
        }
    }

    static func parseEpisodes(_ s: String) -> [(String, String)] {
        s.components(separatedBy: "#").compactMap { ep in
            let parts = ep.components(separatedBy: "$")
            if parts.count >= 2 {
                let u = parts[1].trimmingCharacters(in: .whitespaces)
                return u.hasPrefix("http") ? (parts[0], u) : nil
            }
            let u = ep.trimmingCharacters(in: .whitespaces)
            return u.hasPrefix("http") ? ("播放", u) : nil
        }
    }

    static func stripHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// XML 采集（type 0）
final class TVXMLParser: NSObject, XMLParserDelegate {
    var categories: [TVCategory] = []
    var vods: [TVVod] = []
    var pageCount = 1
    private var cur: TVVod?
    private var curTag = ""
    private var buf = ""
    private var curTyId = ""
    private var ddFlag = ""
    private var ddText = ""

    init(text: String) {
        super.init()
        if let data = text.data(using: .utf8) {
            let p = XMLParser(data: data)
            p.delegate = self
            p.parse()
        }
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        curTag = elementName; buf = ""
        if elementName == "ty" { curTyId = attributeDict["id"] ?? "" }
        if elementName == "video" { cur = TVVod(id: "", name: "", pic: "", remarks: "") }
        if elementName == "dd" { ddFlag = attributeDict["flag"] ?? "线路"; ddText = "" }
        if elementName == "list" { pageCount = Int(attributeDict["pagecount"] ?? "1") ?? 1 }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buf += string
        if curTag == "dd" { ddText += string }
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        let s = String(data: CDATABlock, encoding: .utf8) ?? ""
        buf += s
        if curTag == "dd" { ddText += s }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let val = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "ty": if !val.isEmpty { categories.append(TVCategory(id: curTyId, name: val)) }
        case "id": cur?.id = val
        case "name": if cur != nil && cur!.name.isEmpty { cur!.name = val }
        case "pic": cur?.pic = val
        case "note": cur?.remarks = val
        case "year": cur?.year = val
        case "area": cur?.area = val
        case "actor": cur?.actor = val
        case "director": cur?.director = val
        case "des": cur?.content = TVCMS.stripHTML(val)
        case "dd":
            let eps = TVCMS.parseEpisodes(ddText.trimmingCharacters(in: .whitespacesAndNewlines))
            if !eps.isEmpty { cur?.playFrom.append(ddFlag); cur?.playUrls.append(eps) }
        case "video": if let v = cur, !v.name.isEmpty { vods.append(v) }; cur = nil
        default: break
        }
        buf = ""
    }
}

// MARK: - 直播源解析（m3u / txt）

enum TVLiveParser {
    static func parse(text: String) -> [TVChannel] {
        if text.contains("#EXTM3U") || text.contains("#EXTINF") { return parseM3U(text) }
        return parseTXT(text)
    }

    static func parseM3U(_ text: String) -> [TVChannel] {
        var result: [TVChannel] = []
        var name = "", group = "默认分组", logo: String? = nil, tvgId: String? = nil
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                name = line.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? ""
                group = attr(line, "group-title") ?? "默认分组"
                logo = attr(line, "tvg-logo")
                tvgId = attr(line, "tvg-id") ?? attr(line, "tvg-name")
            } else if line.hasPrefix("http") {
                if name.isEmpty { name = "频道" }
                if let i = result.firstIndex(where: { $0.name == name && $0.group == group }) {
                    if !result[i].urls.contains(line) { result[i].urls.append(line) }
                } else {
                    result.append(TVChannel(name: name, group: group, urls: [line], logo: logo, tvgId: tvgId))
                }
                name = ""; logo = nil; tvgId = nil
            }
        }
        return result
    }

    static func attr(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let v = String(rest[..<end])
        return v.isEmpty ? nil : v
    }

    static func parseTXT(_ text: String) -> [TVChannel] {
        var result: [TVChannel] = []
        var group = "默认分组"
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasSuffix(",#genre#") || line.hasSuffix("，#genre#") {
                group = String(line.dropLast(8)).trimmingCharacters(in: .whitespaces)
                continue
            }
            // 名称,url#url2 或 名称 url
            var name = "", urls: [String] = []
            if let idx = line.firstIndex(of: ",") ?? line.firstIndex(of: "，") {
                name = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                let rest = String(line[line.index(after: idx)...])
                urls = rest.components(separatedBy: "#").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("http") }
            }
            if name.isEmpty || urls.isEmpty { continue }
            if let i = result.firstIndex(where: { $0.name == name && $0.group == group }) {
                for u in urls where !result[i].urls.contains(u) { result[i].urls.append(u) }
            } else {
                result.append(TVChannel(name: name, group: group, urls: urls))
            }
        }
        return result
    }

    // EPG：支持 {name}/{date} 占位或 XMLTV
    static func fetchEPG(template: String, channel: TVChannel, completion: @escaping (String?) -> Void) {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        let date = fmt.string(from: Date())
        var url = template
            .replacingOccurrences(of: "{name}", with: channel.tvgId ?? channel.name)
            .replacingOccurrences(of: "{date}", with: date)
        if url == template && !url.contains("?") { completion(nil); return }
        url = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url
        TVNet.getText(url) { r in
            switch r {
            case .failure: completion(nil)
            case .success(let text):
                completion(parseEPG(text: text, channel: channel))
            }
        }
    }

    static func parseEPG(text: String, channel: TVChannel) -> String? {
        // JSON 格式 {"epg_data":[{start,end,title}]}
        if let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = obj["epg_data"] as? [[String: Any]], !arr.isEmpty {
            let now = DateFormatter(); now.dateFormat = "HH:mm"
            let cur = now.string(from: Date())
            var lines: [String] = []
            for item in arr.prefix(12) {
                let s = "\(item["start"] ?? "")", e = "\(item["end"] ?? "")", t = "\(item["title"] ?? "")"
                let mark = (s <= cur && cur < e) ? "▶ " : "　"
                lines.append("\(mark)\(s)-\(e) \(t)")
            }
            return lines.joined(separator: "\n")
        }
        // XMLTV 简易提取
        if text.contains("<programme") {
            var lines: [String] = []
            let parts = text.components(separatedBy: "<programme")
            for part in parts.dropFirst().prefix(200) {
                guard part.contains("channel=\"\(channel.tvgId ?? channel.name)\"") || part.contains("channel=\"\(channel.name)\"") else { continue }
                if let t = extract(part, "<title", "</title>"), let s = attrVal(part, "start") {
                    let hhmm = s.count >= 12 ? "\(s.dropFirst(8).prefix(2)):\(s.dropFirst(10).prefix(2))" : s
                    lines.append("\(hhmm) \(t)")
                }
                if lines.count >= 12 { break }
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        return nil
    }

    static func extract(_ s: String, _ open: String, _ close: String) -> String? {
        guard let a = s.range(of: open), let gt = s.range(of: ">", range: a.upperBound..<s.endIndex),
              let b = s.range(of: close, range: gt.upperBound..<s.endIndex) else { return nil }
        return String(s[gt.upperBound..<b.lowerBound])
    }
    static func attrVal(_ s: String, _ key: String) -> String? {
        guard let r = s.range(of: "\(key)=\"") else { return nil }
        let rest = s[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

// MARK: - UI 基础（液态玻璃深色风格）

enum TVUI {
    static let bg = UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
    static let card = UIColor(white: 1, alpha: 0.08)
    static let accent = UIColor(red: 0.30, green: 0.64, blue: 1, alpha: 1)
    static func styleNav(_ vc: UIViewController) {
        vc.view.backgroundColor = bg
        vc.navigationController?.navigationBar.tintColor = .white
        let ap = UINavigationBarAppearance()
        ap.configureWithTransparentBackground()
        ap.backgroundColor = UIColor(white: 0.08, alpha: 0.75)
        ap.titleTextAttributes = [.foregroundColor: UIColor.white]
        vc.navigationController?.navigationBar.standardAppearance = ap
        vc.navigationController?.navigationBar.scrollEdgeAppearance = ap
    }
    static func toast(_ vc: UIViewController, _ msg: String) {
        let a = UIAlertController(title: nil, message: msg, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default))
        vc.present(a, animated: true)
    }
    static func loading(_ vc: UIViewController, _ on: Bool) {
        if on {
            let ind = UIActivityIndicatorView(style: .large)
            ind.color = .white; ind.tag = 9911
            ind.center = vc.view.center
            ind.startAnimating()
            vc.view.addSubview(ind)
        } else {
            vc.view.subviews.filter { $0.tag == 9911 }.forEach { $0.removeFromSuperview() }
        }
    }
    static func emptyLabel(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text; l.textColor = UIColor(white: 1, alpha: 0.5)
        l.textAlignment = .center; l.numberOfLines = 0
        l.font = .systemFont(ofSize: 15)
        return l
    }
}

class TVTableVC: UITableViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        TVUI.styleNav(self)
        tableView.backgroundColor = TVUI.bg
        tableView.separatorColor = UIColor(white: 1, alpha: 0.08)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
    }
    func cell(_ text: String, _ detail: String? = nil, accessory: UITableViewCell.AccessoryType = .disclosureIndicator) -> UITableViewCell {
        let c = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        c.backgroundColor = .clear
        c.textLabel?.text = text
        c.textLabel?.textColor = .white
        c.textLabel?.font = .systemFont(ofSize: 16)
        c.detailTextLabel?.text = detail
        c.detailTextLabel?.textColor = UIColor(white: 1, alpha: 0.5)
        c.detailTextLabel?.font = .systemFont(ofSize: 12)
        c.accessoryType = accessory
        c.selectionStyle = .none
        return c
    }
}

// MARK: - 首页

final class TVHomeVC: TVTableVC {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "TVBox"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "关闭", style: .plain, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "管理", style: .plain, target: self, action: #selector(manage))
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }
    @objc func close() { TVBoxEntry.shared.hide() }
    @objc func manage() { navigationController?.pushViewController(TVManageVC(), animated: true) }

    var cfg: TVConfig? { TVStore.active }
    var sites: [TVSite] { (cfg?.sites ?? []).filter { $0.enabled } }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["", "站点", ""][section]
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 5
        case 1: return max(sites.count, 1)
        default: return 1
        }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            let items = [
                ("🔍 搜索", "跨站点搜索影片"),
                ("📺 直播", "分组频道 · 收藏 · 换源"),
                ("⭐ 我的收藏", "\(TVStore.favs.count) 部影片 · \(TVStore.favChannels.count) 个频道"),
                ("🕘 播放历史", "\(TVStore.history.count) 条"),
                ("⚙️ 配置：\(cfg?.name ?? "未导入")", cfg == nil ? "点右上角管理导入配置" : "\(cfg!.sites.count) 个站点 · \(cfg!.lives.count) 个直播源，点管理切换"),
            ]
            let it = items[indexPath.row]
            return cell(it.0, it.1)
        case 1:
            if sites.isEmpty { return cell("暂无站点", "先导入 TVBox 配置或手动添加采集站", accessory: .none) }
            let s = sites[indexPath.row]
            let tag = s.supported ? (s.type == 1 ? "JSON采集" : "XML采集") : "spider 站点 · iOS 不支持"
            return cell(s.name, tag + (s.adult ? " · 成人" : ""))
        default:
            return cell("TVBox 独立注入版 v1.0", "spider/jar 类站点 iOS 无法运行，已标注不支持", accessory: .none)
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        switch indexPath.section {
        case 0:
            switch indexPath.row {
            case 0: navigationController?.pushViewController(TVSearchVC(), animated: true)
            case 1: navigationController?.pushViewController(TVLiveHomeVC(), animated: true)
            case 2: navigationController?.pushViewController(TVFavVC(), animated: true)
            case 3: navigationController?.pushViewController(TVHistoryVC(), animated: true)
            default: manage()
            }
        case 1:
            guard !sites.isEmpty else { return }
            let s = sites[indexPath.row]
            if !s.supported {
                TVUI.toast(self, "「\(s.name)」是 spider/jar 类站点，需要安卓环境，iOS 跑不了。\n请用采集站（type 0/1）站点。")
                return
            }
            navigationController?.pushViewController(TVSiteVC(site: s), animated: true)
        default: break
        }
    }
}

// MARK: - 配置管理

final class TVManageVC: TVTableVC {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "配置管理"
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["已导入配置（点选切换，左滑删除）", "添加", "当前配置站点（开关启用/停用）"][section]
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return max(TVStore.configs.count, 1)
        case 1: return 3
        default: return TVStore.active?.sites.count ?? 0
        }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            let all = TVStore.configs
            if all.isEmpty { return cell("暂无配置", "在下面粘贴配置链接导入", accessory: .none) }
            let c = all[indexPath.row]
            let cur = c.id == TVStore.active?.id
            return cell((cur ? "✓ " : "") + c.name, "\(c.sites.count) 站点 · \(c.lives.count) 直播源 · \(c.url)",
                        accessory: cur ? .checkmark : .none)
        case 1:
            return cell(["粘贴配置链接导入", "手动添加采集站", "手动添加直播源"][indexPath.row],
                        ["TVBox JSON 配置地址", "Apple CMS 接口 api.php/provide/vod/", "m3u / txt 直播源链接"][indexPath.row])
        default:
            guard let cfg = TVStore.active else { return cell("", nil, accessory: .none) }
            let s = cfg.sites[indexPath.row]
            let c = cell(s.name, s.supported ? s.api : "spider 站点 · 不支持", accessory: .none)
            let sw = UISwitch()
            sw.isOn = s.enabled
            sw.tag = indexPath.row
            sw.addTarget(self, action: #selector(toggleSite(_:)), for: .valueChanged)
            c.accessoryView = sw
            return c
        }
    }
    @objc func toggleSite(_ sw: UISwitch) {
        guard var cfg = TVStore.active, sw.tag < cfg.sites.count else { return }
        cfg.sites[sw.tag].enabled = sw.isOn
        TVStore.update(cfg)
    }
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        indexPath.section == 0 && !TVStore.configs.isEmpty
    }
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        var all = TVStore.configs
        let removed = all.remove(at: indexPath.row)
        TVStore.configs = all
        if TVStore.activeId == removed.id { TVStore.activeId = all.first?.id }
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        switch indexPath.section {
        case 0:
            let all = TVStore.configs
            guard !all.isEmpty else { return }
            TVStore.activeId = all[indexPath.row].id
            tableView.reloadData()
        case 1:
            switch indexPath.row {
            case 0: importConfig()
            case 1: addManualSite()
            default: addManualLive()
            }
        default: break
        }
    }

    func importConfig() {
        let a = UIAlertController(title: "导入配置", message: "粘贴 TVBox 配置链接（JSON）", preferredStyle: .alert)
        a.addTextField { $0.placeholder = "https://…/config.json"; $0.keyboardType = .URL }
        a.addTextField { $0.placeholder = "配置名称（可不填）" }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "导入", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let url = (a.textFields?[0].text ?? "").trimmingCharacters(in: .whitespaces)
            let name = (a.textFields?[1].text ?? "").trimmingCharacters(in: .whitespaces)
            guard url.hasPrefix("http") else { TVUI.toast(self, "链接无效，要以 http 开头"); return }
            TVUI.loading(self, true)
            TVNet.get(url) { [weak self] r in
                guard let self = self else { return }
                TVUI.loading(self, false)
                switch r {
                case .failure(let e):
                    TVUI.toast(self, "配置拉取失败：\(e.localizedDescription)\n检查链接后重试")
                case .success(let data):
                    guard var cfg = TVConfigParser.parse(data: data, url: url) else {
                        TVUI.toast(self, "配置解析失败，不是有效的 TVBox JSON 配置"); return
                    }
                    if !name.isEmpty { cfg.name = name }
                    // 同链接重复导入则覆盖旧的（保留站点启停状态）
                    if let old = TVStore.configs.first(where: { $0.url == url }) {
                        cfg.id = old.id
                        for i in cfg.sites.indices {
                            if let o = old.sites.first(where: { $0.key == cfg.sites[i].key }) {
                                cfg.sites[i].enabled = o.enabled
                            }
                        }
                        cfg.sites += old.sites.filter { $0.manual }
                    }
                    TVStore.update(cfg)
                    TVStore.activeId = cfg.id
                    self.tableView.reloadData()
                    let sup = cfg.sites.filter { $0.supported }.count
                    TVUI.toast(self, "导入成功：\(cfg.sites.count) 个站点（可用 \(sup) 个），\(cfg.lives.count) 个直播源")
                }
            }
        })
        present(a, animated: true)
    }

    func addManualSite() {
        let a = UIAlertController(title: "手动添加采集站", message: "Apple CMS 接口，如 https://xxx.com/api.php/provide/vod/", preferredStyle: .alert)
        a.addTextField { $0.placeholder = "站点名称" }
        a.addTextField { $0.placeholder = "接口地址"; $0.keyboardType = .URL }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "添加", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let name = (a.textFields?[0].text ?? "").trimmingCharacters(in: .whitespaces)
            let api = (a.textFields?[1].text ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, api.hasPrefix("http") else { TVUI.toast(self, "名称和接口地址都要填，地址以 http 开头"); return }
            // 先探活：拉分类确认接口可用，并判断 JSON/XML
            TVUI.loading(self, true)
            TVNet.getText(TVCMS.join(api, "ac=list")) { [weak self] r in
                guard let self = self else { return }
                TVUI.loading(self, false)
                switch r {
                case .failure(let e):
                    TVUI.toast(self, "接口连不上：\(e.localizedDescription)，未添加")
                case .success(let text):
                    let isJSON = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")
                    let site = TVSite(key: "manual-\(UUID().uuidString.prefix(8))", name: name,
                                      type: isJSON ? 1 : 0, api: api, manual: true)
                    var cfg = TVStore.active ?? TVConfig(id: UUID().uuidString, name: "手动添加", url: "",
                                                         sites: [], lives: [], updatedAt: Date().timeIntervalSince1970)
                    cfg.sites.append(site)
                    TVStore.update(cfg)
                    TVStore.activeId = cfg.id
                    self.tableView.reloadData()
                    TVUI.toast(self, "添加成功（\(isJSON ? "JSON" : "XML")采集）")
                }
            }
        })
        present(a, animated: true)
    }

    func addManualLive() {
        let a = UIAlertController(title: "手动添加直播源", message: "m3u / m3u8 / txt 直播源链接", preferredStyle: .alert)
        a.addTextField { $0.placeholder = "源名称" }
        a.addTextField { $0.placeholder = "https://…/live.m3u"; $0.keyboardType = .URL }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "添加", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let name = (a.textFields?[0].text ?? "").trimmingCharacters(in: .whitespaces)
            let url = (a.textFields?[1].text ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, url.hasPrefix("http") else { TVUI.toast(self, "名称和链接都要填"); return }
            TVUI.loading(self, true)
            TVNet.getText(url) { [weak self] r in
                guard let self = self else { return }
                TVUI.loading(self, false)
                switch r {
                case .failure(let e): TVUI.toast(self, "直播源拉取失败：\(e.localizedDescription)，未添加")
                case .success(let text):
                    let channels = TVLiveParser.parse(text: text)
                    guard !channels.isEmpty else { TVUI.toast(self, "没解析出频道，未添加"); return }
                    var lives = TVStore.manualLives
                    lives.append(TVLiveSrc(name: name, url: url, manual: true))
                    TVStore.manualLives = lives
                    TVUI.toast(self, "添加成功，共 \(channels.count) 个频道")
                }
            }
        })
        present(a, animated: true)
    }
}

// MARK: - 影片列表格

final class TVVodCell: UITableViewCell {
    let pic = UIImageView()
    let nameL = UILabel()
    let subL = UILabel()
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        pic.contentMode = .scaleAspectFill
        pic.clipsToBounds = true
        pic.layer.cornerRadius = 8
        pic.backgroundColor = TVUI.card
        nameL.textColor = .white
        nameL.font = .systemFont(ofSize: 16, weight: .medium)
        nameL.numberOfLines = 2
        subL.textColor = UIColor(white: 1, alpha: 0.5)
        subL.font = .systemFont(ofSize: 12)
        subL.numberOfLines = 2
        for v in [pic, nameL, subL] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        NSLayoutConstraint.activate([
            pic.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            pic.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            pic.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            pic.widthAnchor.constraint(equalToConstant: 64),
            pic.heightAnchor.constraint(equalToConstant: 88),
            nameL.leadingAnchor.constraint(equalTo: pic.trailingAnchor, constant: 12),
            nameL.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            nameL.topAnchor.constraint(equalTo: pic.topAnchor, constant: 2),
            subL.leadingAnchor.constraint(equalTo: nameL.leadingAnchor),
            subL.trailingAnchor.constraint(equalTo: nameL.trailingAnchor),
            subL.topAnchor.constraint(equalTo: nameL.bottomAnchor, constant: 6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func config(_ v: TVVod, extra: String = "") {
        nameL.text = v.name
        var parts = [v.remarks, v.year, v.area].filter { !$0.isEmpty }
        if !extra.isEmpty { parts.insert(extra, at: 0) }
        subL.text = parts.joined(separator: " · ")
        TVImg.load(v.pic, into: pic)
    }
}

// MARK: - 站点浏览（分类筛选 + 分页）

final class TVSiteVC: TVTableVC {
    let site: TVSite
    var categories: [TVCategory] = []
    var currentCat: TVCategory?
    var vods: [TVVod] = []
    var page = 1
    var pageCount = 1
    var loadingMore = false
    let catBar = UIScrollView()
    let catStack = UIStackView()

    init(site: TVSite) { self.site = site; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = site.name
        tableView.register(TVVodCell.self, forCellReuseIdentifier: "vod")
        tableView.rowHeight = 104
        catBar.showsHorizontalScrollIndicator = false
        catBar.backgroundColor = UIColor(white: 0.08, alpha: 0.9)
        catStack.axis = .horizontal
        catStack.spacing = 8
        catStack.translatesAutoresizingMaskIntoConstraints = false
        catBar.addSubview(catStack)
        NSLayoutConstraint.activate([
            catStack.leadingAnchor.constraint(equalTo: catBar.leadingAnchor, constant: 12),
            catStack.trailingAnchor.constraint(equalTo: catBar.trailingAnchor, constant: -12),
            catStack.topAnchor.constraint(equalTo: catBar.topAnchor, constant: 8),
            catStack.bottomAnchor.constraint(equalTo: catBar.bottomAnchor, constant: -8),
            catStack.heightAnchor.constraint(equalToConstant: 32),
        ])
        catBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 48)
        tableView.tableHeaderView = catBar
        refreshControl = UIRefreshControl()
        refreshControl?.tintColor = .white
        refreshControl?.addTarget(self, action: #selector(reload), for: .valueChanged)
        loadHome()
    }

    @objc func reload() { loadHome() }

    func loadHome() {
        TVUI.loading(self, true)
        TVCMS.home(site: site) { [weak self] r in
            guard let self = self else { return }
            TVUI.loading(self, false)
            self.refreshControl?.endRefreshing()
            switch r {
            case .failure(let e):
                self.showRetry("站点无响应：\(e.localizedDescription)") { self.loadHome() }
            case .success(let (cats, vods)):
                self.categories = cats
                self.buildCatBar()
                if vods.isEmpty, let first = cats.first {
                    self.selectCat(first)
                } else {
                    self.currentCat = nil
                    self.vods = vods
                    self.page = 1; self.pageCount = 1
                    self.tableView.reloadData()
                }
            }
        }
    }

    func buildCatBar() {
        catStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let all = [TVCategory(id: "", name: "全部")] + categories
        for (i, c) in all.enumerated() {
            let b = UIButton(type: .system)
            b.setTitle(c.name, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14)
            b.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
            b.layer.cornerRadius = 16
            b.tag = i - 1
            b.addTarget(self, action: #selector(catTapped(_:)), for: .touchUpInside)
            catStack.addArrangedSubview(b)
        }
        highlightCats()
    }
    func highlightCats() {
        for case let b as UIButton in catStack.arrangedSubviews {
            let selected = (b.tag == -1 && currentCat == nil) || (b.tag >= 0 && categories[b.tag].id == currentCat?.id)
            b.backgroundColor = selected ? TVUI.accent : TVUI.card
            b.setTitleColor(.white, for: .normal)
        }
    }
    @objc func catTapped(_ b: UIButton) {
        if b.tag == -1 { currentCat = nil; loadList(reset: true) }
        else { selectCat(categories[b.tag]) }
    }
    func selectCat(_ c: TVCategory) { currentCat = c; loadList(reset: true) }

    func loadList(reset: Bool) {
        if reset { page = 1 }
        highlightCats()
        TVUI.loading(self, true)
        TVCMS.list(site: site, categoryId: currentCat?.id, page: page, keyword: nil) { [weak self] r in
            guard let self = self else { return }
            TVUI.loading(self, false)
            self.loadingMore = false
            switch r {
            case .failure(let e):
                if reset { self.showRetry("加载失败：\(e.localizedDescription)") { self.loadList(reset: true) } }
                else { TVUI.toast(self, "加载更多失败：\(e.localizedDescription)") }
            case .success(let (list, pc)):
                self.pageCount = pc
                if reset { self.vods = list } else { self.vods += list }
                self.tableView.reloadData()
                if reset && list.isEmpty { TVUI.toast(self, "这个分类暂无影片") }
            }
        }
    }

    func showRetry(_ msg: String, _ retry: @escaping () -> Void) {
        let a = UIAlertController(title: "出错了", message: msg, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "重试", style: .default) { _ in retry() })
        a.addAction(UIAlertAction(title: "返回", style: .cancel) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        present(a, animated: true)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { vods.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let c = tableView.dequeueReusableCell(withIdentifier: "vod", for: indexPath) as! TVVodCell
        c.config(vods[indexPath.row])
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        navigationController?.pushViewController(TVDetailVC(site: site, vod: vods[indexPath.row]), animated: true)
    }
    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.row >= vods.count - 3, page < pageCount, !loadingMore {
            loadingMore = true
            page += 1
            loadList(reset: false)
        }
    }
}

// MARK: - 详情（选集 / 换线路 / 收藏）

final class TVDetailVC: UIViewController {
    let site: TVSite
    var vod: TVVod
    var lineIndex = 0
    let scroll = UIScrollView()
    let stack = UIStackView()
    let epGrid = UIStackView()
    let lineBar = UIScrollView()
    let lineStack = UIStackView()

    init(site: TVSite, vod: TVVod) { self.site = site; self.vod = vod; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        TVUI.styleNav(self)
        title = vod.name
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: isFaved() ? "★ 已收藏" : "☆ 收藏",
                                                            style: .plain, target: self, action: #selector(toggleFav))
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -32),
        ])
        buildHeader()
        if vod.playUrls.isEmpty { fetchDetail() } else { buildLinesAndEps() }
    }

    func buildHeader() {
        let row = UIStackView()
        row.axis = .horizontal; row.spacing = 12; row.alignment = .top
        let pic = UIImageView()
        pic.contentMode = .scaleAspectFill; pic.clipsToBounds = true
        pic.layer.cornerRadius = 10; pic.backgroundColor = TVUI.card
        pic.translatesAutoresizingMaskIntoConstraints = false
        pic.widthAnchor.constraint(equalToConstant: 110).isActive = true
        pic.heightAnchor.constraint(equalToConstant: 152).isActive = true
        TVImg.load(vod.pic, into: pic)
        let info = UILabel()
        info.numberOfLines = 0
        info.textColor = UIColor(white: 1, alpha: 0.85)
        info.font = .systemFont(ofSize: 14)
        var lines = [vod.name]
        if !vod.remarks.isEmpty { lines.append(vod.remarks) }
        if !vod.year.isEmpty || !vod.area.isEmpty { lines.append([vod.year, vod.area].filter { !$0.isEmpty }.joined(separator: " · ")) }
        if !vod.actor.isEmpty { lines.append("主演：\(vod.actor)") }
        if !vod.director.isEmpty { lines.append("导演：\(vod.director)") }
        lines.append("站点：\(site.name)")
        info.text = lines.joined(separator: "\n")
        row.addArrangedSubview(pic)
        row.addArrangedSubview(info)
        stack.addArrangedSubview(row)
        if !vod.content.isEmpty {
            let c = UILabel()
            c.numberOfLines = 0
            c.textColor = UIColor(white: 1, alpha: 0.6)
            c.font = .systemFont(ofSize: 13)
            c.text = vod.content
            stack.addArrangedSubview(c)
        }
    }

    func fetchDetail() {
        TVUI.loading(self, true)
        TVCMS.detail(site: site, vodId: vod.id) { [weak self] r in
            guard let self = self else { return }
            TVUI.loading(self, false)
            switch r {
            case .failure(let e):
                let a = UIAlertController(title: "详情获取失败", message: e.localizedDescription, preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "重试", style: .default) { _ in self.fetchDetail() })
                a.addAction(UIAlertAction(title: "返回", style: .cancel) { _ in self.navigationController?.popViewController(animated: true) })
                self.present(a, animated: true)
            case .success(let v):
                self.vod = v
                self.buildLinesAndEps()
            }
        }
    }

    func buildLinesAndEps() {
        // 线路选择
        lineBar.showsHorizontalScrollIndicator = false
        lineStack.axis = .horizontal; lineStack.spacing = 8
        lineStack.translatesAutoresizingMaskIntoConstraints = false
        lineBar.addSubview(lineStack)
        NSLayoutConstraint.activate([
            lineStack.leadingAnchor.constraint(equalTo: lineBar.leadingAnchor),
            lineStack.trailingAnchor.constraint(equalTo: lineBar.trailingAnchor),
            lineStack.topAnchor.constraint(equalTo: lineBar.topAnchor),
            lineStack.bottomAnchor.constraint(equalTo: lineBar.bottomAnchor),
            lineStack.heightAnchor.constraint(equalToConstant: 34),
        ])
        lineBar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        stack.addArrangedSubview(lineBar)
        epGrid.axis = .vertical; epGrid.spacing = 8
        stack.addArrangedSubview(epGrid)
        refreshLines()
    }

    func refreshLines() {
        lineStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, name) in vod.playFrom.enumerated() {
            let b = UIButton(type: .system)
            b.setTitle(name.isEmpty ? "线路\(i + 1)" : name, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14)
            b.contentEdgeInsets = UIEdgeInsets(top: 7, left: 16, bottom: 7, right: 16)
            b.layer.cornerRadius = 17
            b.backgroundColor = i == lineIndex ? TVUI.accent : TVUI.card
            b.setTitleColor(.white, for: .normal)
            b.tag = i
            b.addTarget(self, action: #selector(lineTapped(_:)), for: .touchUpInside)
            lineStack.addArrangedSubview(b)
        }
        refreshEps()
    }
    @objc func lineTapped(_ b: UIButton) { lineIndex = b.tag; refreshLines() }

    func refreshEps() {
        epGrid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard lineIndex < vod.playUrls.count else {
            epGrid.addArrangedSubview(TVUI.emptyLabel("暂无播放地址"))
            return
        }
        let eps = vod.playUrls[lineIndex]
        if eps.isEmpty { epGrid.addArrangedSubview(TVUI.emptyLabel("这条线路暂无剧集，换条线路试试")); return }
        let perRow = 4
        var i = 0
        while i < eps.count {
            let row = UIStackView()
            row.axis = .horizontal; row.spacing = 8; row.distribution = .fillEqually
            for j in 0..<perRow {
                if i + j < eps.count {
                    let b = UIButton(type: .system)
                    b.setTitle(eps[i + j].0, for: .normal)
                    b.titleLabel?.font = .systemFont(ofSize: 13)
                    b.titleLabel?.lineBreakMode = .byTruncatingTail
                    b.backgroundColor = TVUI.card
                    b.setTitleColor(.white, for: .normal)
                    b.layer.cornerRadius = 10
                    b.heightAnchor.constraint(equalToConstant: 40).isActive = true
                    b.tag = i + j
                    b.addTarget(self, action: #selector(epTapped(_:)), for: .touchUpInside)
                    row.addArrangedSubview(b)
                } else {
                    row.addArrangedSubview(UIView())
                }
            }
            epGrid.addArrangedSubview(row)
            i += perRow
        }
    }

    @objc func epTapped(_ b: UIButton) {
        let ep = vod.playUrls[lineIndex][b.tag]
        TVPlayer.play(from: self, title: "\(vod.name) \(ep.0)", url: ep.1,
                      fallbacks: vod.playUrls.enumerated().filter { $0.offset != lineIndex }
                        .compactMap { $0.element.indices.contains(b.tag) ? $0.element[b.tag].1 : $0.element.first?.1 })
        var h = TVStore.history
        h.removeAll { $0.playUrl == ep.1 }
        h.insert(TVHistory(title: vod.name, pic: vod.pic, epName: ep.0, playUrl: ep.1,
                           siteName: site.name, time: Date().timeIntervalSince1970), at: 0)
        TVStore.history = h
    }

    func isFaved() -> Bool {
        TVStore.favs.contains { $0.vodId == vod.id && $0.api == site.api }
    }
    @objc func toggleFav() {
        var favs = TVStore.favs
        if isFaved() {
            favs.removeAll { $0.vodId == vod.id && $0.api == site.api }
        } else {
            favs.insert(TVFav(title: vod.name, pic: vod.pic, siteKey: site.key, siteName: site.name,
                              api: site.api, type: site.type, vodId: vod.id,
                              configId: TVStore.active?.id ?? ""), at: 0)
        }
        TVStore.favs = favs
        navigationItem.rightBarButtonItem?.title = isFaved() ? "★ 已收藏" : "☆ 收藏"
    }
}

// MARK: - 播放器（失败自动切备源）

enum TVPlayer {
    static var observer: NSObjectProtocol?
    static func play(from vc: UIViewController, title: String, url: String, fallbacks: [String] = []) {
        guard let u = URL(string: url) else { TVUI.toast(vc, "播放地址无效"); return }
        let player = AVPlayer(url: u)
        let pvc = AVPlayerViewController()
        pvc.player = player
        pvc.title = title
        vc.present(pvc, animated: true) { player.play() }
        var tried = 0
        if let ob = observer { NotificationCenter.default.removeObserver(ob) }
        observer = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { _ in
            if tried < fallbacks.count, let fu = URL(string: fallbacks[tried]) {
                tried += 1
                player.replaceCurrentItem(with: AVPlayerItem(url: fu))
                player.play()
            }
        }
        // 起播失败检测：8 秒后仍未播放且有备源则切换
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            if player.timeControlStatus != .playing, player.currentItem?.status == .failed {
                if tried < fallbacks.count, let fu = URL(string: fallbacks[tried]) {
                    tried += 1
                    player.replaceCurrentItem(with: AVPlayerItem(url: fu))
                    player.play()
                } else if pvc.presentingViewController != nil {
                    let a = UIAlertController(title: "播放失败", message: "源无响应，换条线路或稍后重试", preferredStyle: .alert)
                    a.addAction(UIAlertAction(title: "好", style: .default))
                    pvc.present(a, animated: true)
                }
            }
        }
    }
}

// MARK: - 搜索（跨站点）

final class TVSearchVC: TVTableVC, UISearchBarDelegate {
    struct Hit { var site: TVSite; var vod: TVVod }
    var hits: [Hit] = []
    var searching = false
    let searchBar = UISearchBar()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "搜索"
        tableView.register(TVVodCell.self, forCellReuseIdentifier: "vod")
        tableView.rowHeight = 104
        searchBar.placeholder = "输入片名，跨站点搜索"
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.tintColor = .white
        if let tf = searchBar.value(forKey: "searchField") as? UITextField {
            tf.textColor = .white
            tf.backgroundColor = TVUI.card
        }
        tableView.tableHeaderView = searchBar
        searchBar.sizeToFit()
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        let kw = (searchBar.text ?? "").trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searchBar.resignFirstResponder()
        var words = TVStore.searchWords
        words.removeAll { $0 == kw }
        words.insert(kw, at: 0)
        TVStore.searchWords = words
        doSearch(kw)
    }

    func doSearch(_ kw: String) {
        let sites = (TVStore.active?.sites ?? []).filter { $0.enabled && $0.supported && $0.searchable != 0 }
        guard !sites.isEmpty else { TVUI.toast(self, "没有可搜索的站点，先导入配置"); return }
        hits = []
        searching = true
        tableView.reloadData()
        TVUI.loading(self, true)
        let group = DispatchGroup()
        for site in sites {
            group.enter()
            TVCMS.list(site: site, categoryId: nil, page: 1, keyword: kw) { [weak self] r in
                if case .success(let (list, _)) = r {
                    self?.hits += list.map { Hit(site: site, vod: $0) }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.searching = false
            TVUI.loading(self, false)
            self.tableView.reloadData()
            if self.hits.isEmpty { TVUI.toast(self, "没搜到「\(kw)」，换个词或换配置试试") }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { hits.isEmpty && !searching ? 2 : 1 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        hits.isEmpty && section == 1 ? "搜索历史" : nil
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if !hits.isEmpty { return hits.count }
        return section == 0 ? 1 : TVStore.searchWords.count
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if !hits.isEmpty {
            let c = tableView.dequeueReusableCell(withIdentifier: "vod", for: indexPath) as! TVVodCell
            c.config(hits[indexPath.row].vod, extra: hits[indexPath.row].site.name)
            return c
        }
        if indexPath.section == 0 {
            return cell(searching ? "搜索中…" : "输入片名开始搜索", "会同时搜当前配置里所有启用的采集站", accessory: .none)
        }
        return cell(TVStore.searchWords[indexPath.row], nil, accessory: .none)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if !hits.isEmpty {
            let h = hits[indexPath.row]
            navigationController?.pushViewController(TVDetailVC(site: h.site, vod: h.vod), animated: true)
        } else if indexPath.section == 1 {
            let kw = TVStore.searchWords[indexPath.row]
            searchBar.text = kw
            doSearch(kw)
        }
    }
}

// MARK: - 收藏 / 历史

final class TVFavVC: TVTableVC {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "我的收藏"
        tableView.register(TVVodCell.self, forCellReuseIdentifier: "vod")
        tableView.rowHeight = 104
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }
    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["收藏影片（左滑删除）", "收藏频道"][section]
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? max(TVStore.favs.count, 1) : max(TVStore.favChannels.count, 1)
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            if TVStore.favs.isEmpty { return cell("暂无收藏影片", "在影片详情页点 ☆ 收藏", accessory: .none) }
            let f = TVStore.favs[indexPath.row]
            let c = tableView.dequeueReusableCell(withIdentifier: "vod", for: indexPath) as! TVVodCell
            c.config(TVVod(id: f.vodId, name: f.title, pic: f.pic, remarks: ""), extra: f.siteName)
            return c
        }
        if TVStore.favChannels.isEmpty { return cell("暂无收藏频道", "在直播频道长按收藏", accessory: .none) }
        let ch = TVStore.favChannels[indexPath.row]
        return cell("📺 \(ch.name)", "\(ch.group) · \(ch.urls.count) 个源")
    }
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { true }
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        if indexPath.section == 0 {
            var f = TVStore.favs; if indexPath.row < f.count { f.remove(at: indexPath.row) }; TVStore.favs = f
        } else {
            var f = TVStore.favChannels; if indexPath.row < f.count { f.remove(at: indexPath.row) }; TVStore.favChannels = f
        }
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if indexPath.section == 0 {
            guard indexPath.row < TVStore.favs.count else { return }
            let f = TVStore.favs[indexPath.row]
            let site = TVSite(key: f.siteKey, name: f.siteName, type: f.type, api: f.api)
            navigationController?.pushViewController(
                TVDetailVC(site: site, vod: TVVod(id: f.vodId, name: f.title, pic: f.pic, remarks: "")), animated: true)
        } else {
            guard indexPath.row < TVStore.favChannels.count else { return }
            let ch = TVStore.favChannels[indexPath.row]
            TVPlayer.play(from: self, title: ch.name, url: ch.urls.first ?? "", fallbacks: Array(ch.urls.dropFirst()))
        }
    }
}

final class TVHistoryVC: TVTableVC {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "播放历史"
        tableView.register(TVVodCell.self, forCellReuseIdentifier: "vod")
        tableView.rowHeight = 104
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "清空", style: .plain, target: self, action: #selector(clear))
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }
    @objc func clear() { TVStore.history = []; tableView.reloadData() }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(TVStore.history.count, 1)
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if TVStore.history.isEmpty { return cell("暂无播放历史", nil, accessory: .none) }
        let h = TVStore.history[indexPath.row]
        let c = tableView.dequeueReusableCell(withIdentifier: "vod", for: indexPath) as! TVVodCell
        let fmt = DateFormatter(); fmt.dateFormat = "MM-dd HH:mm"
        c.config(TVVod(id: "", name: h.title, pic: h.pic, remarks: h.epName),
                 extra: "\(h.siteName) · \(fmt.string(from: Date(timeIntervalSince1970: h.time)))")
        return c
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard indexPath.row < TVStore.history.count else { return }
        let h = TVStore.history[indexPath.row]
        TVPlayer.play(from: self, title: "\(h.title) \(h.epName)", url: h.playUrl)
    }
}

// MARK: - 直播

final class TVLiveHomeVC: TVTableVC {
    var sources: [TVLiveSrc] {
        (TVStore.active?.lives ?? []) + TVStore.manualLives
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "直播"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "加源", style: .plain, target: self, action: #selector(addSrc))
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); tableView.reloadData() }
    @objc func addSrc() {
        // 复用管理页的添加逻辑：直接弹同样的表单
        let a = UIAlertController(title: "添加直播源", message: "m3u / m3u8 / txt 直播源链接", preferredStyle: .alert)
        a.addTextField { $0.placeholder = "源名称" }
        a.addTextField { $0.placeholder = "https://…/live.m3u"; $0.keyboardType = .URL }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "添加", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let name = (a.textFields?[0].text ?? "").trimmingCharacters(in: .whitespaces)
            let url = (a.textFields?[1].text ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, url.hasPrefix("http") else { TVUI.toast(self, "名称和链接都要填"); return }
            TVUI.loading(self, true)
            TVNet.getText(url) { [weak self] r in
                guard let self = self else { return }
                TVUI.loading(self, false)
                switch r {
                case .failure(let e): TVUI.toast(self, "拉取失败：\(e.localizedDescription)")
                case .success(let text):
                    let n = TVLiveParser.parse(text: text).count
                    guard n > 0 else { TVUI.toast(self, "没解析出频道，未添加"); return }
                    var lives = TVStore.manualLives
                    lives.append(TVLiveSrc(name: name, url: url, manual: true))
                    TVStore.manualLives = lives
                    self.tableView.reloadData()
                    TVUI.toast(self, "添加成功，共 \(n) 个频道")
                }
            }
        })
        present(a, animated: true)
    }
    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        ["收藏频道", "直播源（左滑删除手动源）"][section]
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? max(TVStore.favChannels.count, 1) : max(sources.count, 1)
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            if TVStore.favChannels.isEmpty { return cell("暂无收藏频道", "进入直播源后长按频道收藏", accessory: .none) }
            let ch = TVStore.favChannels[indexPath.row]
            return cell("⭐ \(ch.name)", "\(ch.group) · \(ch.urls.count) 个源，点播自动切备源")
        }
        if sources.isEmpty { return cell("暂无直播源", "导入带 lives 的配置，或点右上角加源", accessory: .none) }
        let s = sources[indexPath.row]
        return cell(s.name, s.url + (s.epg != nil ? " · 带节目单" : ""))
    }
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        indexPath.section == 1 && indexPath.row < sources.count && sources[indexPath.row].manual
    }
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        let src = sources[indexPath.row]
        var lives = TVStore.manualLives
        lives.removeAll { $0.url == src.url && $0.name == src.name }
        TVStore.manualLives = lives
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if indexPath.section == 0 {
            guard indexPath.row < TVStore.favChannels.count else { return }
            let ch = TVStore.favChannels[indexPath.row]
            TVPlayer.play(from: self, title: ch.name, url: ch.urls.first ?? "", fallbacks: Array(ch.urls.dropFirst()))
        } else {
            guard indexPath.row < sources.count else { return }
            navigationController?.pushViewController(TVChannelsVC(src: sources[indexPath.row]), animated: true)
        }
    }
}

final class TVChannelsVC: TVTableVC, UISearchBarDelegate {
    let src: TVLiveSrc
    var channels: [TVChannel] = []
    var groups: [String] = []
    var currentGroup: String?
    var keyword = ""
    let groupBar = UIScrollView()
    let groupStack = UIStackView()
    let searchBar = UISearchBar()

    init(src: TVLiveSrc) { self.src = src; super.init(style: .plain) }
    required init?(coder: NSCoder) { fatalError() }

    var shown: [TVChannel] {
        channels.filter {
            (currentGroup == nil || $0.group == currentGroup) &&
            (keyword.isEmpty || $0.name.localizedCaseInsensitiveContains(keyword))
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = src.name
        searchBar.placeholder = "搜索频道"
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.tintColor = .white
        if let tf = searchBar.value(forKey: "searchField") as? UITextField {
            tf.textColor = .white; tf.backgroundColor = TVUI.card
        }
        searchBar.sizeToFit()
        groupBar.showsHorizontalScrollIndicator = false
        groupBar.backgroundColor = UIColor(white: 0.08, alpha: 0.9)
        groupStack.axis = .horizontal; groupStack.spacing = 8
        groupStack.translatesAutoresizingMaskIntoConstraints = false
        groupBar.addSubview(groupStack)
        NSLayoutConstraint.activate([
            groupStack.leadingAnchor.constraint(equalTo: groupBar.leadingAnchor, constant: 12),
            groupStack.trailingAnchor.constraint(equalTo: groupBar.trailingAnchor, constant: -12),
            groupStack.topAnchor.constraint(equalTo: groupBar.topAnchor, constant: 8),
            groupStack.bottomAnchor.constraint(equalTo: groupBar.bottomAnchor, constant: -8),
            groupStack.heightAnchor.constraint(equalToConstant: 32),
        ])
        let header = UIStackView(arrangedSubviews: [searchBar, groupBar])
        header.axis = .vertical
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 104)
        groupBar.heightAnchor.constraint(equalToConstant: 48).isActive = true
        tableView.tableHeaderView = header
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
        tableView.addGestureRecognizer(lp)
        load()
    }

    func load() {
        TVUI.loading(self, true)
        TVNet.getText(src.url) { [weak self] r in
            guard let self = self else { return }
            TVUI.loading(self, false)
            switch r {
            case .failure(let e):
                let a = UIAlertController(title: "直播源拉取失败", message: e.localizedDescription, preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "重试", style: .default) { _ in self.load() })
                a.addAction(UIAlertAction(title: "返回", style: .cancel) { _ in self.navigationController?.popViewController(animated: true) })
                self.present(a, animated: true)
            case .success(let text):
                self.channels = TVLiveParser.parse(text: text)
                var seen = Set<String>()
                self.groups = self.channels.compactMap { seen.insert($0.group).inserted ? $0.group : nil }
                self.buildGroupBar()
                self.tableView.reloadData()
                if self.channels.isEmpty { TVUI.toast(self, "这个源没解析出频道") }
            }
        }
    }

    func buildGroupBar() {
        groupStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, g) in (["全部"] + groups).enumerated() {
            let b = UIButton(type: .system)
            b.setTitle(g, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 14)
            b.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
            b.layer.cornerRadius = 16
            b.tag = i - 1
            b.addTarget(self, action: #selector(groupTapped(_:)), for: .touchUpInside)
            groupStack.addArrangedSubview(b)
        }
        highlightGroups()
    }
    func highlightGroups() {
        for case let b as UIButton in groupStack.arrangedSubviews {
            let selected = (b.tag == -1 && currentGroup == nil) || (b.tag >= 0 && groups[b.tag] == currentGroup)
            b.backgroundColor = selected ? TVUI.accent : TVUI.card
            b.setTitleColor(.white, for: .normal)
        }
    }
    @objc func groupTapped(_ b: UIButton) {
        currentGroup = b.tag == -1 ? nil : groups[b.tag]
        highlightGroups()
        tableView.reloadData()
    }
    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        keyword = searchText.trimmingCharacters(in: .whitespaces)
        tableView.reloadData()
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { shown.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let ch = shown[indexPath.row]
        let faved = TVStore.favChannels.contains { $0.name == ch.name && $0.group == ch.group }
        return cell((faved ? "⭐ " : "📺 ") + ch.name, "\(ch.group) · \(ch.urls.count) 个源（长按收藏/节目单）")
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let ch = shown[indexPath.row]
        TVPlayer.play(from: self, title: ch.name, url: ch.urls.first ?? "", fallbacks: Array(ch.urls.dropFirst()))
    }
    @objc func longPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began,
              let ip = tableView.indexPathForRow(at: g.location(in: tableView)) else { return }
        let ch = shown[ip.row]
        let faved = TVStore.favChannels.contains { $0.name == ch.name && $0.group == ch.group }
        let a = UIAlertController(title: ch.name, message: nil, preferredStyle: .actionSheet)
        a.addAction(UIAlertAction(title: faved ? "取消收藏" : "收藏频道", style: .default) { [weak self] _ in
            var favs = TVStore.favChannels
            if faved { favs.removeAll { $0.name == ch.name && $0.group == ch.group } }
            else { favs.insert(ch, at: 0) }
            TVStore.favChannels = favs
            self?.tableView.reloadData()
        })
        if ch.urls.count > 1 {
            a.addAction(UIAlertAction(title: "换源播放（\(ch.urls.count) 个源）", style: .default) { [weak self] _ in
                guard let self = self else { return }
                let picker = UIAlertController(title: "选源", message: nil, preferredStyle: .actionSheet)
                for (i, u) in ch.urls.enumerated() {
                    picker.addAction(UIAlertAction(title: "源\(i + 1)：\(URL(string: u)?.host ?? u)", style: .default) { _ in
                        var rest = ch.urls; rest.remove(at: i)
                        TVPlayer.play(from: self, title: ch.name, url: u, fallbacks: rest)
                    })
                }
                picker.addAction(UIAlertAction(title: "取消", style: .cancel))
                self.present(picker, animated: true)
            })
        }
        if let epg = src.epg {
            a.addAction(UIAlertAction(title: "节目单", style: .default) { [weak self] _ in
                guard let self = self else { return }
                TVUI.loading(self, true)
                TVLiveParser.fetchEPG(template: epg, channel: ch) { text in
                    TVUI.loading(self, false)
                    TVUI.toast(self, text ?? "节目单获取失败或源里没有这个频道")
                }
            })
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = a.popoverPresentationController {
            pop.sourceView = tableView
            pop.sourceRect = tableView.rectForRow(at: ip)
        }
        present(a, animated: true)
    }
}

// MARK: - 注入入口（悬浮按钮 + 独立窗口）

final class TVBoxEntry {
    static let shared = TVBoxEntry()
    var window: UIWindow?
    var button: UIButton?
    var started = false

    func start() {
        guard !started else { return }
        started = true
        // 等宿主窗口就绪
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.installButton() }
    }

    func hostWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? UIApplication.shared.windows.first
    }

    func installButton() {
        guard button == nil, let host = hostWindow() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.installButton() }
            return
        }
        let b = UIButton(type: .system)
        b.setTitle("TV", for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        b.setTitleColor(.white, for: .normal)
        b.backgroundColor = UIColor(white: 0.1, alpha: 0.72)
        b.layer.cornerRadius = 24
        b.layer.borderWidth = 1
        b.layer.borderColor = UIColor(white: 1, alpha: 0.35).cgColor
        b.frame = CGRect(x: host.bounds.width - 64, y: host.bounds.height * 0.62, width: 48, height: 48)
        b.addTarget(self, action: #selector(open), for: .touchUpInside)
        b.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        host.addSubview(b)
        button = b
    }

    @objc func drag(_ g: UIPanGestureRecognizer) {
        guard let b = button, let host = b.superview else { return }
        let t = g.translation(in: host)
        var c = CGPoint(x: b.center.x + t.x, y: b.center.y + t.y)
        c.x = min(max(c.x, 28), host.bounds.width - 28)
        c.y = min(max(c.y, 60), host.bounds.height - 60)
        b.center = c
        g.setTranslation(.zero, in: host)
        if g.state == .ended {
            UIView.animate(withDuration: 0.25) {
                b.center.x = b.center.x < host.bounds.width / 2 ? 28 : host.bounds.width - 28
            }
        }
    }

    @objc func open() {
        if window != nil { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.backgroundColor = TVUI.bg
        let nav = UINavigationController(rootViewController: TVHomeVC())
        nav.modalPresentationStyle = .fullScreen
        w.rootViewController = nav
        w.makeKeyAndVisible()
        window = w
        button?.isHidden = true
    }

    func hide() {
        window?.isHidden = true
        window = nil
        button?.isHidden = false
        hostWindow()?.makeKeyAndVisible()
    }
}

@_cdecl("idjtv_start")
public func idjtv_start() {
    TVBoxEntry.shared.start()
}
