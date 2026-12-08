import AppKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import WebKit

/*
 * 书架：EPUB / MOBI（AZW3、PRC）/ PDF / TXT。
 * 不引入任何第三方库：EPUB 用系统的 ditto 解压 + Foundation 的 XMLParser 读目录；
 * 章节一章一页交给信息页现成的阅读器（ReaderController 的 WKWebView）排版，
 * 所以字体、字号、主题、划线、翻译、AI 助手、阅读进度、阅读计时都和读文章完全一样。
 * PDF 用系统的 PDFKit；TXT 按「第X章」切成章节后和 EPUB 走同一条路。
 */

struct BookTocEntry: Codable, Hashable, Identifiable {
    var id: Int
    var title: String
    var level: Int
    /// 对应书脊（章节文件）的序号（EPUB / TXT）
    var spine: Int?
    var frag: String?
    /// PDF 页码（从 0 起）
    var page: Int?
}

struct BookItem: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var author: String
    /// epub / mobi / pdf / txt
    var format: String
    var addedMs: Int64
    var openedMs: Int64 = 0
    /// 章节文件（相对解压目录），按阅读顺序
    var spine: [String] = []
    var toc: [BookTocEntry] = []
    var pages: Int = 0
    /// 读到第几章 / 第几页（从 0 起）
    var lastIndex: Int = 0
    var hasCover = false
    /// PDF：扫描版已经做过文字识别（有 book.ocr.pdf）
    var ocrDone: Bool?
}

struct BookError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

// MARK: 导入（解压、解析目录、取封面），都在后台线程做

enum BookImporter {
    static func id(for url: URL) -> String {
        let a = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let size = (a[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        var h: UInt64 = 0xcbf29ce484222325
        for b in "\(url.lastPathComponent)|\(size)|\(Int(mtime))".utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    static func build(src: URL, id: String, base: URL) throws -> BookItem {
        let fm = FileManager.default
        let dir = base.appendingPathComponent(id, isDirectory: true)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            switch src.pathExtension.lowercased() {
            case "epub": return try buildEPUB(src: src, dir: dir, id: id)
            case "mobi", "azw", "azw3", "prc": return try buildMOBI(src: src, dir: dir, id: id)
            case "pdf": return try buildPDF(src: src, dir: dir, id: id)
            case "txt": return try buildTXT(src: src, dir: dir, id: id)
            default: throw BookError("不支持这种格式")
            }
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    // MARK: EPUB

    private static func buildEPUB(src: URL, dir: URL, id: String) throws -> BookItem {
        let fm = FileManager.default
        let x = dir.appendingPathComponent("x", isDirectory: true)
        try fm.createDirectory(at: x, withIntermediateDirectories: true)
        // 用 ditto 而不是 unzip：unzip 遇到中文 / GBK 文件名的 EPUB 会中途报错
        try run("/usr/bin/ditto", ["-x", "-k", src.path, x.path])
        removeSymlinks(in: x)

        if let enc = try? String(contentsOf: x.appendingPathComponent("META-INF/encryption.xml"), encoding: .utf8) {
            let algos = matches(enc, #"Algorithm\s*=\s*"([^"]+)""#)
            if algos.contains(where: { !$0.contains("idpf.org/2008/embedding") && !$0.contains("ns.adobe.com/pdf/enc#RC") }) {
                throw BookError("这本书有 DRM 保护，打不开")
            }
        }
        guard let ctn = try? String(contentsOf: x.appendingPathComponent("META-INF/container.xml"), encoding: .utf8),
              let opfPath = matches(ctn, #"full-path\s*=\s*"([^"]+)""#).first else { throw BookError("不是有效的 EPUB") }
        let opfRel = normalize(opfPath.removingPercentEncoding ?? opfPath)
        let opfDir = (opfRel as NSString).deletingLastPathComponent
        guard let opfData = try? Data(contentsOf: x.appendingPathComponent(opfRel)) else { throw BookError("找不到书的目录文件") }
        let opf = OPFParser()
        let xp = XMLParser(data: opfData)
        xp.delegate = opf
        xp.parse()

        var spine: [String] = []
        var index: [String: Int] = [:]
        for ref in opf.spine {
            guard let it = opf.manifest[ref], isHTML(it) else { continue }
            let p = resolve(opfDir, it.href)
            guard index[key(p)] == nil, fm.fileExists(atPath: x.appendingPathComponent(p).path) else { continue }
            index[key(p)] = spine.count
            spine.append(p)
        }
        guard !spine.isEmpty else { throw BookError("这本书里没有可读的章节") }

        // 目录：EPUB3 的 nav 优先，没有就用 EPUB2 的 NCX
        var raw: [(title: String, level: Int, href: String)] = []
        var tocBase = opfDir
        if let nav = opf.manifest.values.first(where: { $0.props.split(separator: " ").contains("nav") }) {
            let rel = resolve(opfDir, nav.href)
            if var s = try? String(contentsOf: x.appendingPathComponent(rel), encoding: .utf8) {
                s = s.replacingOccurrences(of: "&nbsp;", with: " ")
                let np = NavParser()
                let p = XMLParser(data: Data(s.utf8))
                p.delegate = np
                p.parse()
                raw = np.entries
                tocBase = (rel as NSString).deletingLastPathComponent
            }
        }
        if raw.isEmpty {
            let ncx = opf.ncxID.flatMap { opf.manifest[$0] } ?? opf.manifest.values.first(where: { $0.type == "application/x-dtbncx+xml" })
            if let ncx {
                let rel = resolve(opfDir, ncx.href)
                if let d = try? Data(contentsOf: x.appendingPathComponent(rel)) {
                    let np = NCXParser()
                    let p = XMLParser(data: d)
                    p.delegate = np
                    p.parse()
                    raw = np.entries
                    tocBase = (rel as NSString).deletingLastPathComponent
                }
            }
        }
        var toc: [BookTocEntry] = []
        for r in raw {
            let path = resolve(tocBase, r.href)
            guard let si = index[key(path)] else { continue }
            let frag = r.href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first.map(String.init)
            toc.append(BookTocEntry(id: toc.count, title: r.title, level: r.level, spine: si, frag: (frag?.isEmpty ?? true) ? nil : frag?.removingPercentEncoding ?? frag, page: nil))
        }
        if toc.isEmpty {
            toc = spine.indices.map { BookTocEntry(id: $0, title: "第 \($0 + 1) 部分", level: 0, spine: $0, frag: nil, page: nil) }
        }

        // 封面
        var hasCover = false
        let coverItem = opf.manifest.values.first(where: { $0.props.split(separator: " ").contains("cover-image") })
            ?? opf.coverID.flatMap { opf.manifest[$0] }
            ?? opf.manifest.first(where: { $0.key.lowercased().contains("cover") && $0.value.type.hasPrefix("image/") })?.value
        if let c = coverItem, let d = try? Data(contentsOf: x.appendingPathComponent(resolve(opfDir, c.href))) {
            hasCover = saveCover(data: d, to: dir.appendingPathComponent("cover.jpg"))
        }

        let title = opf.title.isEmpty ? src.deletingPathExtension().lastPathComponent : opf.title
        return BookItem(id: id, title: title, author: opf.authors.prefix(3).joined(separator: "、"), format: "epub",
                        addedMs: now(), spine: spine, toc: toc, pages: 0, lastIndex: 0, hasCover: hasCover)
    }

    private static func isHTML(_ it: OPFParser.Item) -> Bool {
        let t = it.type.lowercased()
        if t.contains("html") { return true }
        let h = it.href.lowercased()
        return t.isEmpty && (h.hasSuffix(".xhtml") || h.hasSuffix(".html") || h.hasSuffix(".htm"))
    }

    // MARK: MOBI / AZW / AZW3 / PRC（Kindle 格式）：解出章节和图片后，和 EPUB 走同一条路

    private static func buildMOBI(src: URL, dir: URL, id: String) throws -> BookItem {
        let fm = FileManager.default
        let data = try Data(contentsOf: src, options: .mappedIfSafe)
        let book: MobiBook
        do { book = try MobiReader.read(data) } catch { throw BookError(error.localizedDescription) }
        let x = dir.appendingPathComponent("x", isDirectory: true)
        try fm.createDirectory(at: x.appendingPathComponent("images", isDirectory: true), withIntermediateDirectories: true)
        var spine: [String] = []
        for (i, p) in book.parts.enumerated() {
            let name = String(format: "p%04d.xhtml", i + 1)
            try p.write(to: x.appendingPathComponent(name), atomically: true, encoding: .utf8)
            spine.append(name)
        }
        guard !spine.isEmpty else { throw BookError("这本书里没有可读的章节") }
        for im in book.images { try? im.data.write(to: x.appendingPathComponent(im.name)) }
        var toc = book.toc.compactMap { t -> BookTocEntry? in
            guard t.part >= 0, t.part < spine.count else { return nil }
            return BookTocEntry(id: 0, title: t.title, level: t.level, spine: t.part, frag: (t.frag?.isEmpty ?? true) ? nil : t.frag, page: nil)
        }
        if toc.isEmpty { toc = spine.indices.map { BookTocEntry(id: 0, title: "第 \($0 + 1) 部分", level: 0, spine: $0, frag: nil, page: nil) } }
        for i in toc.indices { toc[i].id = i }
        var hasCover = false
        if let c = book.cover { hasCover = saveCover(data: c, to: dir.appendingPathComponent("cover.jpg")) }
        let title = book.title.isEmpty ? src.deletingPathExtension().lastPathComponent : book.title
        return BookItem(id: id, title: title, author: book.author, format: "mobi", addedMs: now(),
                        spine: spine, toc: toc, pages: 0, lastIndex: 0, hasCover: hasCover)
    }

    // MARK: PDF

    private static func buildPDF(src: URL, dir: URL, id: String) throws -> BookItem {
        guard let doc = PDFDocument(url: src) else { throw BookError("打不开这个 PDF") }
        if doc.isLocked { throw BookError("这个 PDF 有密码") }
        let dest = dir.appendingPathComponent("book.pdf")
        try FileManager.default.copyItem(at: src, to: dest)
        let attrs = doc.documentAttributes ?? [:]
        var title = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if title.isEmpty { title = src.deletingPathExtension().lastPathComponent }
        let author = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var toc: [BookTocEntry] = []
        func walk(_ o: PDFOutline, _ level: Int) {
            for i in 0 ..< o.numberOfChildren {
                guard toc.count < 3000, let c = o.child(at: i) else { continue }
                if let l = c.label, !l.isEmpty, let pg = c.destination?.page {
                    toc.append(BookTocEntry(id: toc.count, title: l, level: level, spine: nil, frag: nil, page: doc.index(for: pg)))
                }
                walk(c, level + 1)
            }
        }
        if let root = doc.outlineRoot { walk(root, 0) }

        var hasCover = false
        if let page = doc.page(at: 0) {
            let img = page.thumbnail(of: CGSize(width: 360, height: 480), for: .mediaBox)
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
                hasCover = (try? jpg.write(to: dir.appendingPathComponent("cover.jpg"))) != nil
            }
        }
        return BookItem(id: id, title: title, author: author, format: "pdf", addedMs: now(),
                        spine: [], toc: toc, pages: doc.pageCount, lastIndex: 0, hasCover: hasCover)
    }

    // MARK: TXT：按「第X章」切章；没有章节标题就按长度切成几段

    private static func buildTXT(src: URL, dir: URL, id: String) throws -> BookItem {
        let data = try Data(contentsOf: src, options: .mappedIfSafe)
        guard data.count < 80_000_000 else { throw BookError("文件太大") }
        let text = decode(data)
        let title = src.deletingPathExtension().lastPathComponent
        let x = dir.appendingPathComponent("x", isDirectory: true)
        try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)

        let pad = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))
        let head = try NSRegularExpression(pattern: #"^(第\s*[零〇一二三四五六七八九十百千两0-9０-９]{1,9}\s*[章回节卷集部篇幕]|[Cc][Hh][Aa][Pp][Tt][Ee][Rr]\s*\d+|序章|楔子|引子|尾声|后记|番外|前言|序言)"#)
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: pad) }.filter { !$0.isEmpty }
        func isHead(_ s: String) -> Bool {
            guard s.count <= 42 else { return false }
            return head.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        var chapters: [(title: String, titled: Bool, paras: [String])] = []
        if lines.filter(isHead).count >= 3 {
            var cur: (title: String, titled: Bool, paras: [String])?
            var preface: [String] = []
            for l in lines {
                if isHead(l) {
                    if let c = cur { chapters.append(c) }
                    cur = (l, true, [])
                } else if cur != nil {
                    cur?.paras.append(l)
                } else {
                    preface.append(l)
                }
            }
            if let c = cur { chapters.append(c) }
            if !preface.isEmpty { chapters.insert(("开头", false, preface), at: 0) }
        } else {
            var cur: [String] = []
            var chars = 0
            for l in lines {
                cur.append(l)
                chars += l.count
                if chars >= 12000 { chapters.append(("", false, cur)); cur = []; chars = 0 }
            }
            if !cur.isEmpty { chapters.append(("", false, cur)) }
            if chapters.count == 1 { chapters[0].title = title } else {
                for i in chapters.indices { chapters[i].title = "第 \(i + 1) 部分" }
            }
        }
        guard !chapters.isEmpty else { throw BookError("这个文件是空的") }

        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        var spine: [String] = []
        var toc: [BookTocEntry] = []
        for (i, c) in chapters.enumerated() {
            let name = String(format: "c%04d.xhtml", i + 1)
            var html = "<html><body>"
            if c.titled { html += "<h2>\(esc(c.title))</h2>" }
            for p in c.paras { html += "<p>\(esc(p))</p>" }
            html += "</body></html>"
            try html.write(to: x.appendingPathComponent(name), atomically: true, encoding: .utf8)
            spine.append(name)
            toc.append(BookTocEntry(id: i, title: c.title, level: 0, spine: i, frag: nil, page: nil))
        }
        return BookItem(id: id, title: title, author: "", format: "txt", addedMs: now(),
                        spine: spine, toc: toc, pages: 0, lastIndex: 0, hasCover: false)
    }

    // MARK: 章节排版页

    /// 一章可能由好几个文件拼成（不少 EPUB 把一章切成很多小文件，目录里只列章的第一个文件）。
    /// 分章规则：目录里的每一条（不管第几层）都是一页的开头，到下一条目录之前的文件都归它；第一条目录之前的前言归第一页。
    /// 返回的每个区间是书脊（章节文件）序号的一段，覆盖整本书、互不重叠。
    static func groupChapters(count n: Int, toc: [BookTocEntry], size: (Int) -> Int, cap: Int = 450_000) -> [Range<Int>] {
        guard n > 0 else { return [] }
        var starts = Set(toc.compactMap { e -> Int? in
            guard let s = e.spine, s > 0, s < n else { return nil }
            return s
        })
        starts.insert(0)
        let cut = starts.sorted()
        return cut.enumerated().map { i, s in s ..< (i + 1 < cut.count ? cut[i + 1] : n) }
    }

    /// 取出一章文件的正文（章节原来的样式表一律不用，排版全部由阅读器统一负责；脚本一律去掉）。
    /// 排版页写在这一章第一个文件旁边；别的目录里的文件，图片 / 链接的相对地址要改成相对排版页的。
    static func body(raw: URL, fileRel: String, pageRel: String) -> String? {
        guard let data = try? Data(contentsOf: raw) else { return nil }
        var s = decode(data)
        if let r = s.range(of: "<body", options: .caseInsensitive), let gt = s[r.upperBound...].firstIndex(of: ">") {
            let start = s.index(after: gt)
            if let e = s.range(of: "</body>", options: [.caseInsensitive, .backwards]), e.lowerBound >= start {
                s = String(s[start ..< e.lowerBound])
            } else {
                s = String(s[start...])
            }
        }
        s = replace(s, #"<script\b[\s\S]*?</script\s*>"#, "")
        // 页面是当 HTML 读的：<a id="x"/> 这类自闭合的非空元素会吞掉后面的内容，改写成成对标签
        s = replace(s, #"<(a|abbr|b|big|blockquote|center|cite|code|dd|div|dl|dt|em|font|h[1-6]|i|li|ol|p|pre|q|s|section|small|span|strike|strong|sub|sup|table|tbody|td|th|thead|tr|u|ul|figure|figcaption|nav|header|footer|article|label|button)(\s[^<>]*?)?\s*/>"#, "<$1$2></$1>")
        // 阅读器会把 <aside> 当侧栏藏掉，脚注就看不到了：改成普通块
        s = replace(s, #"<(/?)aside\b"#, "<$1div")
        let fd = dirParts(fileRel), pd = dirParts(pageRel)
        if fd != pd { s = rebase(s, from: fd, to: pd) }
        return s
    }

    /// 脚注浮框：从章节原文件里取出锚点 `id` 对应的注释文字（目标在别的章节文件里时用）
    static func footnote(raw: URL, id: String) -> String? {
        guard let data = try? Data(contentsOf: raw), !id.isEmpty else { return nil }
        let s = decode(data)
        let e = NSRegularExpression.escapedPattern(for: id)
        guard let re = try? NSRegularExpression(pattern: #"<([A-Za-z][A-Za-z0-9]*)\b[^<>]*?\b(?:id|name)\s*=\s*["']"# + e + #"["'][^<>]*>"#),
              let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
        let ns = s as NSString
        let tag = ns.substring(with: m.range(at: 1)).lowercased()
        let after = m.range.location + m.range.length
        let tail = ns.substring(from: after) as NSString
        var end = tail.length
        let blocks: Set<String> = ["p", "li", "dd", "aside", "div", "blockquote", "td", "section"]
        let stop = blocks.contains(tag)
            ? "</" + tag + ">"
            : #"</(?:p|li|dd|aside|div|blockquote|td|section)>|<(?:a|p|li|div)\b[^<>]*\b(?:id|name)\s*="#
        let sr = tail.range(of: stop, options: [.regularExpression, .caseInsensitive])
        if sr.location != NSNotFound { end = sr.location }
        var chunk = tail.substring(to: min(end, 6000))
        // 目标只是个空锚点、后面紧跟着块结束：往上取整块
        var text = plainText(chunk)
        if text.count < 2 {
            let head = ns.substring(to: m.range.location) as NSString
            let open = head.range(of: #"<(?:p|li|dd|aside|div|blockquote|td)\b[^<>]*>(?:(?!<(?:p|li|dd|aside|div|blockquote|td)\b)[\s\S])*$"#, options: [.regularExpression, .caseInsensitive])
            if open.location != NSNotFound {
                chunk = head.substring(from: open.location) + chunk
                text = plainText(chunk)
            }
        }
        guard text.count >= 1 else { return nil }
        return text.count > 700 ? String(text.prefix(700)) + "…" : text
    }

    private static func plainText(_ html: String) -> String {
        var t = replace(html, #"<br\s*/?>|</p>|</li>|</div>"#, "\n")
        t = replace(t, #"<[^>]*>"#, "")
        for (a, b) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")] { t = t.replacingOccurrences(of: a, with: b) }
        for c in ["\u{21a9}", "\u{21b5}", "\u{2191}", "\u{23ce}", "\u{fe0e}", "\u{fe0f}"] { t = t.replacingOccurrences(of: c, with: "") }
        return t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func dirParts(_ rel: String) -> [String] {
        ((rel as NSString).deletingLastPathComponent).split(separator: "/").map(String.init)
    }

    /// 把 src / href / xlink:href 里的相对地址，从相对 `from` 目录改成相对 `to` 目录
    private static func rebase(_ s: String, from: [String], to: [String]) -> String {
        guard let re = try? NSRegularExpression(pattern: #"(\b(?:src|href|xlink:href|poster)\s*=\s*)(["'])(.*?)\2"#, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        var out = s
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            let ref = ns.substring(with: m.range(at: 3))
            guard !ref.isEmpty, !ref.hasPrefix("#"), !ref.hasPrefix("/"), !ref.contains(":") else { continue }
            let cut = ref.firstIndex(where: { $0 == "#" || $0 == "?" }) ?? ref.endIndex
            let path = (String(ref[..<cut])).removingPercentEncoding ?? String(ref[..<cut])
            let tail = String(ref[cut...])
            var comps = from
            for c in path.split(separator: "/", omittingEmptySubsequences: true) {
                if c == "." { continue }
                if c == ".." { if !comps.isEmpty { comps.removeLast() }; continue }
                comps.append(String(c))
            }
            var common = 0
            while common < to.count, common < comps.count - 1, to[common] == comps[common] { common += 1 }
            let rel = Array(repeating: "..", count: to.count - common) + comps[common...]
            let enc = rel.map { $0 == ".." ? $0 : ($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0) }
            let new = ns.substring(with: m.range(at: 1)) + ns.substring(with: m.range(at: 2)) + enc.joined(separator: "/") + tail + ns.substring(with: m.range(at: 2))
            out = (out as NSString).replacingCharacters(in: m.range, with: new)
        }
        return out
    }

    /// 把一章（一个或几个文件的正文）包成阅读器认得的页面（<article data-sy-feed>）。每个文件一个 <section id="sy-file-序号">，章内跳转用。
    static func page(title: String, files: [(index: Int, html: String)], prev: String?, next: String?) -> String {
        func esc(_ t: String) -> String {
            t.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        func short(_ t: String) -> String { t.count > 18 ? String(t.prefix(18)) + "…" : t }
        var foot = ""
        if prev != nil || next != nil {
            foot = "<div style=\"display:flex;justify-content:space-between;gap:16px;margin-top:56px;padding-top:20px;border-top:1px solid rgba(127,127,127,.28);font-size:14px;line-height:1.5\">"
            foot += prev.map { "<a href=\"shiyi-book://prev\">← \(esc(short($0)))</a>" } ?? "<span></span>"
            foot += next.map { "<a href=\"shiyi-book://next\">\(esc(short($0))) →</a>" } ?? "<span></span>"
            foot += "</div>"
        }
        // 脚注图标（「注」「①」这类小图）：章节原来的样式表不用了，图标要按文字大小显示，不然是原图大小
        let ico = [#"sup img"#, #"a[class*="foot"] img"#, #"a[class*="note"] img"#, #"a[epub\:type="noteref"] img"#, #"img[class*="foot"]"#, #"img[class*="note"]"#, #"img[class*="icon"]"#]
            .map { "html.sy-r .sy-root " + $0 }.joined(separator: ",")
        let css = "<style>\(ico){height:1.15em !important;max-height:1.15em !important;width:auto !important;max-width:none !important;display:inline !important;vertical-align:-0.2em !important;margin:0 .1em !important;border-radius:3px !important}</style>"
        let sections = files.map { "<section id=\"sy-file-\($0.index)\">\($0.html)</section>" }.joined()
        return "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>\(esc(title))</title>\(css)</head><body><article data-sy-feed=\"1\">\(sections)\(foot)</article></body></html>"
    }

    // MARK: 小工具

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func run(_ exe: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw BookError("解压失败，文件可能已损坏") }
    }

    private static func removeSymlinks(in dir: URL) {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        var bad: [URL] = []
        for case let u as URL in en where (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { bad.append(u) }
        for u in bad { try? FileManager.default.removeItem(at: u) }
    }

    static func saveCover(data: Data, to dest: URL) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 400]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(out, cg, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        return CGImageDestinationFinalize(out)
    }

    static func decode(_ d: Data) -> String {
        if let s = String(data: d, encoding: .utf8) { return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s }
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]), let s = String(data: d, encoding: .utf16) { return s }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        for enc in [gb, big5] { if let s = String(data: d, encoding: enc) { return s } }
        return String(decoding: d, as: UTF8.self)
    }

    /// 去掉 . / .. 和多余的斜杠
    static func normalize(_ p: String) -> String {
        var out: [Substring] = []
        for c in p.split(separator: "/", omittingEmptySubsequences: true) {
            if c == "." { continue }
            if c == ".." { if !out.isEmpty { out.removeLast() }; continue }
            out.append(c)
        }
        return out.joined(separator: "/")
    }

    /// `base`（相对解压目录的文件夹）下的 `href`（可能带 #锚点、百分号编码）→ 相对解压目录的路径
    static func resolve(_ base: String, _ href: String) -> String {
        let h = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? href
        let dec = h.removingPercentEncoding ?? h
        return normalize(base.isEmpty ? dec : base + "/" + dec)
    }

    /// 比较文件名用：统一 Unicode 写法
    static func key(_ p: String) -> String { p.precomposedStringWithCanonicalMapping }

    private static func matches(_ s: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            $0.numberOfRanges > 1 ? Range($0.range(at: 1), in: s).map { String(s[$0]) } : nil
        }
    }

    private static func replace(_ s: String, _ pattern: String, _ template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    fileprivate static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

// MARK: EPUB 的 XML 解析

private func localName(_ n: String) -> String { n.split(separator: ":").last.map(String.init) ?? n }

private final class OPFParser: NSObject, XMLParserDelegate {
    struct Item { var href: String; var type: String; var props: String }
    var title = ""
    var authors: [String] = []
    var coverID: String?
    var manifest: [String: Item] = [:]
    var spine: [String] = []
    var ncxID: String?
    private var capture: String?
    private var buf = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes a: [String: String]) {
        switch localName(elementName) {
        case "title": if title.isEmpty { capture = "title"; buf = "" }
        case "creator": capture = "creator"; buf = ""
        case "meta": if a["name"] == "cover", let c = a["content"] { coverID = c }
        case "item": if let id = a["id"], let h = a["href"] { manifest[id] = Item(href: h, type: a["media-type"] ?? "", props: a["properties"] ?? "") }
        case "spine": ncxID = a["toc"]
        case "itemref": if let r = a["idref"] { spine.append(r) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capture != nil { buf += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let c = capture, localName(elementName) == c else { return }
        let t = BookImporter.collapse(buf)
        if c == "title" { title = t } else if !t.isEmpty { authors.append(t) }
        capture = nil
    }
}

/// EPUB3 的目录页（nav.xhtml 里 epub:type="toc" 的那个 <nav>）
private final class NavParser: NSObject, XMLParserDelegate {
    var entries: [(title: String, level: Int, href: String)] = []
    private var inToc = false
    private var done = false
    private var ol = 0
    private var href: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes a: [String: String]) {
        let n = localName(elementName)
        if n == "nav" {
            let t = a["epub:type"] ?? a["type"] ?? ""
            if !done, t.contains("toc") { inToc = true }
            return
        }
        guard inToc else { return }
        if n == "ol" { ol += 1 } else if n == "a" { href = a["href"]; text = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if href != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let n = localName(elementName)
        if n == "nav", inToc { inToc = false; done = true; return }
        guard inToc else { return }
        if n == "ol" { ol -= 1 }
        else if n == "a", let h = href {
            let t = BookImporter.collapse(text)
            if !t.isEmpty { entries.append((t, max(ol - 1, 0), h)) }
            href = nil
        }
    }
}

/// EPUB2 的目录（toc.ncx）
private final class NCXParser: NSObject, XMLParserDelegate {
    var entries: [(title: String, level: Int, href: String)] = []
    private var depth = 0
    private var inLabel = false
    private var capText = false
    private var label = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes a: [String: String]) {
        switch localName(elementName) {
        case "navPoint": depth += 1; label = ""
        case "navLabel": inLabel = true
        case "text": if inLabel { capText = true; label = "" }
        case "content": if depth > 0, let s = a["src"] { entries.append((BookImporter.collapse(label), depth - 1, s)) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capText { label += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "navPoint": depth -= 1
        case "navLabel": inLabel = false
        case "text": capText = false
        default: break
        }
    }
}

// MARK: 书架

@MainActor
final class BookStore: ObservableObject {
    static let shared = BookStore()

    @Published private(set) var books: [BookItem] = []
    /// 正在读的那本（nil = 在书架）
    @Published private(set) var openID: String?
    /// 正在读的章（EPUB / TXT：这一章第一个文件的书脊序号；PDF：页码），从 0 起
    @Published private(set) var index = 0
    @Published private(set) var importing = false
    /// 目录里点了 PDF 的某一页：书页视图据此跳转
    @Published private(set) var pdfJump = 0
    private(set) var pdfJumpPage = 0

    private static let file = "books.json"
    private var saveTask: Task<Void, Never>?
    private var chapterCache: [String: [Range<Int>]] = [:]
    /// 本次运行里已经生成过的排版页（路径），再翻到这一章不用重新生成
    private var builtPages: Set<String> = []
    private var openToken = 0
    private let reader = ReaderController.shared
    private let nav = ReadingNav.shared

    static var dir: URL {
        let d = LocalStore.dir.appendingPathComponent("Books", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private init() {
        if let s = LocalStore.read(Self.file), let d = s.data(using: .utf8),
           let list = try? JSONDecoder().decode([BookItem].self, from: d) {
            books = list.filter { FileManager.default.fileExists(atPath: Self.dir.appendingPathComponent($0.id).path) }
        }
    }

    var current: BookItem? { openID.flatMap { id in books.first { $0.id == id } } }

    /// 书架顺序：最近读的在前，没读过的按添加时间
    var shelf: [BookItem] {
        books.sorted { ($0.openedMs, $0.addedMs) > ($1.openedMs, $1.addedMs) }
    }

    // MARK: 路径

    func bookDir(_ b: BookItem) -> URL { Self.dir.appendingPathComponent(b.id, isDirectory: true) }
    func root(_ b: BookItem) -> URL { bookDir(b).appendingPathComponent("x", isDirectory: true) }
    /// 导入时的原始 PDF（划线、阅读记录都用它的地址当键，识别文字之后也不变）
    func pdfOriginalURL(_ b: BookItem) -> URL { bookDir(b).appendingPathComponent("book.pdf") }
    /// 文字识别过的副本（带隐形文字层）
    func pdfOCRURL(_ b: BookItem) -> URL { bookDir(b).appendingPathComponent("book.ocr.pdf") }
    func pdfOCRCacheURL(_ b: BookItem) -> URL { bookDir(b).appendingPathComponent("ocr.json") }
    /// 实际显示的 PDF：识别过就用副本
    func pdfURL(_ b: BookItem) -> URL {
        FileManager.default.fileExists(atPath: pdfOCRURL(b).path) ? pdfOCRURL(b) : pdfOriginalURL(b)
    }

    func markOCRDone(_ id: String) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        books[i].ocrDone = true
        save()
    }
    func coverURL(_ b: BookItem) -> URL { bookDir(b).appendingPathComponent("cover.jpg") }

    private func rawURL(_ b: BookItem, _ i: Int) -> URL { URL(fileURLWithPath: root(b).path + "/" + b.spine[i]) }
    /// 排版页：写在这一章第一个文件旁边
    private func wrappedURL(_ b: BookItem, _ i: Int) -> URL { URL(fileURLWithPath: root(b).path + "/" + b.spine[i] + ".sy.html") }

    // MARK: 章（一章可能由几个文件拼成）

    func chapters(_ b: BookItem) -> [Range<Int>] {
        if let c = chapterCache[b.id] { return c }
        let c = BookImporter.groupChapters(count: b.spine.count, toc: b.toc, size: { _ in 0 })
        chapterCache[b.id] = c
        return c
    }

    /// 书脊序号所在的是第几章
    func chapterNo(_ b: BookItem, spine i: Int) -> Int {
        chapters(b).firstIndex(where: { $0.contains(i) }) ?? 0
    }

    /// 这一章的阅读记录键（目录里的进度环、划线、译文都按它存）；`spine` 不是某一章的开头就没有
    func chapterKey(_ b: BookItem, startingAt i: Int) -> String? {
        let cs = chapters(b)
        guard cs.contains(where: { $0.lowerBound == i }) else { return nil }
        return wrappedURL(b, i).absoluteString
    }

    /// 书脊序号 → 目录里的标题：同一个文件有几条目录时取层级最浅、不带锚点的那条
    func title(_ b: BookItem, spine i: Int) -> String {
        let c = b.toc.filter { $0.spine == i }
        return (c.filter { $0.frag == nil }.min { $0.level < $1.level } ?? c.min { $0.level < $1.level })?.title ?? "第 \(i + 1) 部分"
    }

    // MARK: 封面

    private static let covers = NSCache<NSString, NSImage>()

    func cover(_ b: BookItem) -> NSImage? {
        guard b.hasCover else { return nil }
        if let c = Self.covers.object(forKey: b.id as NSString) { return c }
        guard let img = NSImage(contentsOf: coverURL(b)) else { return nil }
        Self.covers.setObject(img, forKey: b.id as NSString)
        return img
    }

    // MARK: 进度

    /// 整本读到哪里（0...1）
    func progress(_ b: BookItem) -> Double {
        if b.format == "pdf" { return b.pages > 1 ? min(1, Double(b.lastIndex) / Double(b.pages - 1)) : 0 }
        let cs = chapters(b)
        guard !cs.isEmpty else { return 0 }
        let c = chapterNo(b, spine: min(b.lastIndex, b.spine.count - 1))
        let r = ReaderPositions.shared.ratio(for: wrappedURL(b, cs[c].lowerBound).absoluteString) ?? 0
        return min(1, (Double(c) + r) / Double(cs.count))
    }

    /// 目录里当前高亮的那一条
    func currentTocID(_ b: BookItem) -> Int? {
        func pos(_ e: BookTocEntry) -> Int? { e.spine ?? e.page }
        guard let m = b.toc.compactMap(pos).filter({ $0 <= index }).max() else { return b.toc.first?.id }
        return b.toc.first(where: { pos($0) == m })?.id
    }

    // MARK: 导入

    func importFiles(_ urls: [URL]) async {
        let ok = urls.filter { ["epub", "mobi", "azw", "azw3", "prc", "pdf", "txt"].contains($0.pathExtension.lowercased()) }
        guard !ok.isEmpty else {
            AppModel.current?.showNotice("书架支持 EPUB、MOBI（AZW3）、PDF、TXT")
            return
        }
        importing = true
        defer { importing = false }
        let base = Self.dir
        var last: BookItem?
        for u in ok {
            let id = BookImporter.id(for: u)
            if let ex = books.first(where: { $0.id == id }) { last = ex; continue }
            do {
                let b = try await Task.detached(priority: .userInitiated) { try BookImporter.build(src: u, id: id, base: base) }.value
                books.insert(b, at: 0)
                last = b
            } catch {
                AppModel.current?.showNotice("《\(u.deletingPathExtension().lastPathComponent)》导入失败：\(error.localizedDescription)")
            }
        }
        save()
        if ok.count == 1, let l = last { open(l.id) }
    }

    func remove(_ id: String) {
        guard let b = books.first(where: { $0.id == id }) else { return }
        if openID == id { close() }
        try? FileManager.default.removeItem(at: bookDir(b))
        Self.covers.removeObject(forKey: id as NSString)
        chapterCache[id] = nil
        books.removeAll { $0.id == id }
        save()
    }

    // MARK: 打开 / 关闭

    func open(_ id: String) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        openID = id
        books[i].openedMs = BookImporter.now()
        index = books[i].lastIndex
        scheduleSave()
        resume()
    }

    /// 回到书架
    func close() {
        reader.savePosition()
        ReadingLog.shared.finish()
        openID = nil
        nav.webShown = false
        save()
    }

    /// 切到别的来源再回来：右边的网页已经被别处占用，把当前这章 / 这本重新摆出来
    func resume() {
        guard let b = current else { return }
        if b.format == "pdf" {
            nav.webShown = false
            ReadingLog.shared.begin(title: b.title, link: pdfOriginalURL(b).absoluteString, source: "书架")
        } else {
            openChapter(min(max(index, 0), b.spine.count - 1))
        }
    }

    /// 打开书脊序号 `spine` 所在的那一章（整章拼在一页里）；`spine` 不是这章第一个文件、或带了 `frag` 锚点，就滚到那里
    func openChapter(_ spine: Int, frag: String? = nil) {
        guard let b = current, b.spine.indices.contains(spine) else { return }
        let cs = chapters(b)
        let c = chapterNo(b, spine: spine)
        let range = cs[c]
        let chTitle = title(b, spine: range.lowerBound)
        let prev = c > 0 ? title(b, spine: cs[c - 1].lowerBound) : nil
        let next = c + 1 < cs.count ? title(b, spine: cs[c + 1].lowerBound) : nil
        let pageRel = b.spine[range.lowerBound] + ".sy.html"
        let page = wrappedURL(b, range.lowerBound)
        // 排版页的生成（读文件、解码、正则清洗、写盘）放到后台做，主线程不卡；本次运行里生成过的页面直接复用
        openToken += 1
        let token = openToken
        let jobs = range.map { (index: $0, raw: rawURL(b, $0), rel: b.spine[$0]) }
        let pageTitle = "\(b.title) · \(chTitle)"
        let cached = builtPages.contains(page.path) && FileManager.default.fileExists(atPath: page.path)
        Task { [weak self] in
            if !cached {
                let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                    var files: [(index: Int, html: String)] = []
                    for j in jobs {
                        if let h = BookImporter.body(raw: j.raw, fileRel: j.rel, pageRel: pageRel) { files.append((j.index, h)) }
                    }
                    guard !files.isEmpty else { return false }
                    let html = BookImporter.page(title: pageTitle, files: files, prev: prev, next: next)
                    do { try html.write(to: page, atomically: true, encoding: .utf8) } catch { return false }
                    return true
                }.value
                guard let self, self.openToken == token else { return }
                guard ok else {
                    AppModel.current?.showNotice("这一章打不开")
                    return
                }
                self.builtPages.insert(page.path)
            }
            guard let self, self.openToken == token else { return }
            self.show(book: b, range: range, page: page, chTitle: chTitle, spine: spine, frag: frag)
        }
    }

    /// 排版页准备好之后：记进度、交给阅读器加载
    private func show(book b: BookItem, range: Range<Int>, page: URL, chTitle: String, spine: Int, frag: String?) {
        guard openID == b.id else { return }
        index = range.lowerBound
        if let k = books.firstIndex(where: { $0.id == b.id }), books[k].lastIndex != index {
            books[k].lastIndex = index
            scheduleSave()
        }
        var anchor = frag
        if (anchor ?? "").isEmpty, spine != range.lowerBound { anchor = "sy-file-\(spine)" }
        var load = page
        if let f = anchor, !f.isEmpty, let enc = f.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
           let u = URL(string: page.absoluteString + "#" + enc) { load = u }
        reader.openFile(load, readRoot: root(b), key: page.absoluteString) { [weak self] url in
            self?.handleLink(url) ?? true
        }
        reader.bookNote = { [weak self] u in await self?.footnote(u) }
        nav.webShown = true
        ReadingLog.shared.begin(title: "\(b.title) · \(chTitle)", link: page.absoluteString, source: "书架")
    }

    func step(_ d: Int) {
        guard let b = current, b.format != "pdf" else { return }
        let cs = chapters(b)
        let n = chapterNo(b, spine: index) + d
        if n < 0 { AppModel.current?.showNotice("已经是第一章"); return }
        if n >= cs.count { AppModel.current?.showNotice("已经读到最后"); return }
        openChapter(cs[n].lowerBound)
    }

    func openTOC(_ e: BookTocEntry) {
        if let p = e.page {
            index = p
            pdfJumpPage = p
            pdfJump += 1
        } else if let s = e.spine {
            openChapter(s, frag: e.frag)
        }
    }

    /// 从别处（阅读记录、AI 对话历史）带着章节页面的地址跳回来
    @discardableResult
    func openLink(_ u: URL) -> Bool {
        let path = u.path.precomposedStringWithCanonicalMapping
        // PDF 的划线：地址就是原始 PDF 的地址，回到这本书
        if let b = books.first(where: { $0.format == "pdf" && pdfOriginalURL($0).path.precomposedStringWithCanonicalMapping == path }) {
            if openID != b.id { open(b.id) }
            return true
        }
        for b in books where b.format != "pdf" {
            let r = root(b).path.precomposedStringWithCanonicalMapping + "/"
            guard path.hasPrefix(r) else { continue }
            var rel = String(path.dropFirst(r.count))
            if rel.hasSuffix(".sy.html") { rel.removeLast(8) }
            guard let i = b.spine.firstIndex(where: { BookImporter.key($0) == BookImporter.key(rel) }) else { return false }
            if openID != b.id {
                openID = b.id
                if let k = books.firstIndex(where: { $0.id == b.id }) { books[k].openedMs = BookImporter.now() }
            }
            openChapter(i)
            return true
        }
        return false
    }

    func pageChanged(_ p: Int) {
        guard let id = openID, let k = books.firstIndex(where: { $0.id == id }), books[k].lastIndex != p else { return }
        index = p
        books[k].lastIndex = p
        scheduleSave()
    }

    /// 脚注浮框：点的注释标记指向别的章节文件时，从原文件里取出注释文字
    func footnote(_ url: URL) async -> String? {
        guard let b = current, b.format != "pdf", url.isFileURL, let id = url.fragment.flatMap({ $0.removingPercentEncoding ?? $0 }), !id.isEmpty else { return nil }
        var path = url.path.precomposedStringWithCanonicalMapping
        let r = root(b).path.precomposedStringWithCanonicalMapping + "/"
        guard path.hasPrefix(r) else { return nil }
        if path.hasSuffix(".sy.html") { path.removeLast(8) }
        let raw = URL(fileURLWithPath: root(b).path + "/" + String(path.dropFirst(r.count)))
        return await Task.detached(priority: .userInitiated) { BookImporter.footnote(raw: raw, id: id) }.value
    }

    /// 章节页里的链接：true = 已处理（取消网页自己的跳转）
    private func handleLink(_ url: URL) -> Bool {
        guard let b = current, b.format != "pdf" else { return true }
        if url.scheme == "shiyi-book" {
            step(url.host == "prev" ? -1 : 1)
            return true
        }
        guard url.isFileURL else { return true }
        let path = url.path.precomposedStringWithCanonicalMapping
        let r = root(b).path.precomposedStringWithCanonicalMapping + "/"
        guard path.hasPrefix(r) else { return true }
        var rel = String(path.dropFirst(r.count))
        if rel.hasSuffix(".sy.html") { rel.removeLast(8) }
        guard let i = b.spine.firstIndex(where: { BookImporter.key($0) == BookImporter.key(rel) }) else { return true }
        let frag = (url.fragment?.removingPercentEncoding ?? url.fragment).flatMap { $0.isEmpty ? nil : $0 }
        let range = chapters(b)[chapterNo(b, spine: i)]
        if range.contains(index) {
            // 同一章里：滚过去（锚点优先，没有锚点就滚到那个文件的开头）
            var tid: String?
            var tfile = ""
            if let f = frag {
                tid = f
                if i != range.lowerBound { tfile = "sy-file-\(i)" }
            } else if i != range.lowerBound {
                tid = "sy-file-\(i)"
            }
            if let tid, let d = try? JSONSerialization.data(withJSONObject: ["id": tid, "file": tfile]), let o = String(data: d, encoding: .utf8) {
                reader.webView.evaluateJavaScript("(function(t){var e=document.getElementById(t.id)||document.getElementsByName(t.id)[0]||(t.file&&document.getElementById(t.file));if(e){e.scrollIntoView({block:'start'});}})(\(o))", completionHandler: nil)
            }
            return true
        }
        openChapter(i, frag: frag)
        return true
    }

    // MARK: 保存

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func save() {
        saveTask?.cancel()
        if let d = try? JSONEncoder().encode(books), let s = String(data: d, encoding: .utf8) { LocalStore.write(Self.file, s) }
    }
}
