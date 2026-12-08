import Foundation

/*
 * MOBI / AZW / AZW3（KF8）读取：只依赖 Foundation，不引入第三方库。
 *
 * 一本 Kindle 电子书是一个 PalmDB 容器：第 0 条记录是文件头（压缩方式、MOBI 头、EXTH 元数据），
 * 后面是压缩的正文记录（PalmDOC LZ77 或 HUFF/CDIC），再往后是图片和各种索引。
 *   - 老格式（MOBI 6）：正文是一整段旧式 HTML，章节靠 <mbp:pagebreak/> 和目录索引（NCX）里的字节偏移分；
 *     链接写成 filepos=字节偏移，图片写成 recindex=第几张图。
 *   - 新格式（KF8，azw3）：正文是「骨架 + 片段」，要按骨架索引和片段索引把片段插回骨架才是完整的 HTML 文件；
 *     链接写成 kindle:pos:fid:片段号:off:偏移，图片写成 kindle:embed:图号。
 * 读出来之后统一交给书架：每个「部分」（part）一个 HTML 文件，目录里每一条对应某个部分（可带锚点）。
 * 带 DRM 的书读不了。
 */

struct MobiFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

struct MobiBook {
    struct TocItem { var title: String; var level: Int; var part: Int; var frag: String? }
    var title = ""
    var author = ""
    /// 每个部分的 HTML（已解码成字符串）
    var parts: [String] = []
    var toc: [TocItem] = []
    /// 图片：相对路径（如 images/00012.jpg）+ 数据
    var images: [(name: String, data: Data)] = []
    var cover: Data?
}

enum MobiReader {
    static func read(_ file: Data) throws -> MobiBook {
        try MobiImpl([UInt8](file)).run()
    }
}

// MARK: - 实现

private struct MobiTagX { var tag: Int; var n: Int; var mask: Int; var eof: Int }
private struct MobiIdxEntry { var label: [UInt8]; var tags: [Int: [Int]] }

private final class MobiImpl {
    let b: [UInt8]
    var recs: [(Int, Int)] = []

    var compression = 0
    var textRecords = 0
    var codepage = 65001
    var version = 0
    var hlen = 0
    var firstImage = 0
    var extra = 0
    var r0: [UInt8] = []
    var exth: [Int: [[UInt8]]] = [:]
    var text: [UInt8] = []

    init(_ bytes: [UInt8]) { b = bytes }

    // MARK: 小工具

    func rec(_ i: Int) -> [UInt8] {
        guard i >= 0, i < recs.count else { return [] }
        let (s, e) = recs[i]
        return Array(b[s ..< e])
    }
    func u16(_ a: [UInt8], _ o: Int) -> Int { (o >= 0 && o + 2 <= a.count) ? (Int(a[o]) << 8 | Int(a[o + 1])) : 0 }
    func u32(_ a: [UInt8], _ o: Int) -> Int { (o >= 0 && o + 4 <= a.count) ? (Int(a[o]) << 24 | Int(a[o + 1]) << 16 | Int(a[o + 2]) << 8 | Int(a[o + 3])) : 0 }
    func tag4(_ a: [UInt8], _ o: Int) -> String {
        guard o >= 0, o + 4 <= a.count else { return "" }
        return String(decoding: a[o ..< o + 4], as: UTF8.self)
    }

    func decode(_ bytes: [UInt8]) -> String {
        switch codepage {
        case 65001: return String(decoding: bytes, as: UTF8.self)
        case 936: return String(data: Data(bytes), encoding: cf(CFStringEncodings.GB_18030_2000)) ?? String(decoding: bytes, as: UTF8.self)
        case 950: return String(data: Data(bytes), encoding: cf(CFStringEncodings.big5)) ?? String(decoding: bytes, as: UTF8.self)
        case 1252: return String(data: Data(bytes), encoding: .windowsCP1252) ?? String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        default: return String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        }
    }
    func cf(_ e: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue)))
    }

    // MARK: 总流程

    func run() throws -> MobiBook {
        guard b.count > 100, String(decoding: b[60 ..< 68], as: UTF8.self) == "BOOKMOBI" else { throw MobiFailure("不是有效的 MOBI 文件") }
        let n = Int(b[76]) << 8 | Int(b[77])
        guard n > 2, 78 + 8 * n <= b.count else { throw MobiFailure("不是有效的 MOBI 文件") }
        var offs: [Int] = []
        for i in 0 ..< n { offs.append(u32(b, 78 + 8 * i)) }
        for i in 0 ..< n {
            let s = offs[i], e = i + 1 < n ? offs[i + 1] : b.count
            guard s <= e, e <= b.count else { throw MobiFailure("文件已损坏") }
            recs.append((s, e))
        }
        r0 = rec(0)
        guard r0.count > 0x100, tag4(r0, 16) == "MOBI" else { throw MobiFailure("不是有效的 MOBI 文件") }
        compression = u16(r0, 0)
        textRecords = u16(r0, 8)
        let enc = u16(r0, 12)
        hlen = u32(r0, 20)
        codepage = u32(r0, 28)
        version = u32(r0, 36)
        firstImage = u32(r0, 0x6C)
        if enc != 0 { throw MobiFailure("这本书有 DRM 保护，打不开") }
        let drmOff = u32(r0, 0xA8), drmCount = u32(r0, 0xAC)
        if drmOff != 0xFFFF_FFFF, drmCount > 0 { throw MobiFailure("这本书有 DRM 保护，打不开") }
        extra = hlen >= 0xE4 ? u16(r0, 0xF2) : 0
        readEXTH()
        try loadText()

        var book = MobiBook()
        book.title = metaTitle()
        book.author = (exth[100] ?? []).map { decode($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(3).joined(separator: "、")
        let imgName = collectImages(into: &book)
        if version >= 8 {
            try buildKF8(&book, imgName)
        } else {
            try buildMobi6(&book, imgName)
        }
        // 封面
        if let co = (exth[201] ?? []).first, co.count == 4 {
            let rec = firstImage + u32(co, 0)
            if let name = imgName(rec), let d = book.images.first(where: { $0.name == name })?.data { book.cover = d }
        }
        if book.cover == nil, let f = book.images.first { book.cover = f.data }
        guard !book.parts.isEmpty else { throw MobiFailure("这本书里没有可读的章节") }
        return book
    }

    func metaTitle() -> String {
        if let t = (exth[503] ?? []).first, !t.isEmpty {
            return String(decoding: t, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let off = u32(r0, 0x54), len = u32(r0, 0x58)
        if len > 0, len < 1000, off + len <= r0.count { return decode(Array(r0[off ..< off + len])).trimmingCharacters(in: .whitespacesAndNewlines) }
        return ""
    }

    func readEXTH() {
        guard u32(r0, 0x80) & 0x40 != 0 else { return }
        let p = 16 + hlen
        guard tag4(r0, p) == "EXTH" else { return }
        let count = u32(r0, p + 8)
        var o = p + 12
        for _ in 0 ..< min(count, 500) {
            guard o + 8 <= r0.count else { break }
            let type = u32(r0, o), len = u32(r0, o + 4)
            guard len >= 8, o + len <= r0.count else { break }
            exth[type, default: []].append(Array(r0[o + 8 ..< o + len]))
            o += len
        }
    }

    // MARK: 正文解压

    func trailingSize(_ r: [UInt8]) -> Int {
        guard extra != 0, !r.isEmpty else { return 0 }
        func entry(_ size: Int) -> Int {
            var bit = 0, res = 0, s = size
            while true {
                guard s > 0 else { return res }
                let v = Int(r[s - 1])
                res |= (v & 0x7F) << bit
                bit += 7
                s -= 1
                if v & 0x80 != 0 || bit >= 28 || s == 0 { return res }
            }
        }
        var num = 0
        var f = extra >> 1
        while f != 0 {
            if f & 1 != 0 { num += entry(r.count - num) }
            f >>= 1
        }
        if extra & 1 != 0 {
            let i = r.count - num - 1
            if i >= 0 { num += Int(r[i] & 3) + 1 }
        }
        return min(num, r.count)
    }

    func loadText() throws {
        guard compression == 1 || compression == 2 || compression == 17480 else { throw MobiFailure("不支持这本书的压缩方式") }
        var huff: MobiHuff?
        if compression == 17480 {
            let first = u32(r0, 0x70), cnt = u32(r0, 0x74)
            guard cnt >= 2, first > 0, first + cnt <= recs.count else { throw MobiFailure("文件已损坏") }
            huff = try MobiHuff((first ..< first + cnt).map { rec($0) })
        }
        var out: [UInt8] = []
        out.reserveCapacity(u32(r0, 4) + 4096)
        guard textRecords > 0, textRecords < recs.count else { throw MobiFailure("文件已损坏") }
        for i in 1 ... textRecords {
            var r = rec(i)
            r.removeLast(trailingSize(r))
            switch compression {
            case 1: out += r
            case 2: MobiImpl.palm(r, into: &out)
            default: out += huff!.unpack(r)
            }
        }
        text = out
    }

    /// PalmDOC LZ77
    static func palm(_ d: [UInt8], into out: inout [UInt8]) {
        let n = d.count
        var i = 0
        d.withUnsafeBufferPointer { src in
            while i < n {
                let c = Int(src[i])
                i += 1
                if c >= 1 && c <= 8 {
                    let e = min(i + c, n)
                    out.append(contentsOf: src[i ..< e])
                    i = e
                } else if c <= 0x7F {
                    out.append(UInt8(c))
                } else if c >= 0xC0 {
                    out.append(0x20)
                    out.append(UInt8(c ^ 0x80))
                } else {
                    guard i < n else { return }
                    let m = (c << 8) | Int(src[i])
                    i += 1
                    let dist = (m >> 3) & 0x7FF, len = (m & 7) + 3
                    guard dist > 0, dist <= out.count else { continue }
                    let base = out.count - dist
                    for k in 0 ..< len { out.append(out[base + k]) }
                }
            }
        }
    }

    // MARK: 图片

    func sniff(_ r: [UInt8]) -> String? {
        guard r.count > 8 else { return nil }
        if r[0] == 0xFF, r[1] == 0xD8, r[2] == 0xFF { return "jpg" }
        if r[0] == 0x89, r[1] == 0x50, r[2] == 0x4E, r[3] == 0x47 { return "png" }
        if r[0] == 0x47, r[1] == 0x49, r[2] == 0x46, r[3] == 0x38 { return "gif" }
        if r[0] == 0x42, r[1] == 0x4D { return "bmp" }
        return nil
    }

    /// 把所有图片记录收进 book.images；返回「记录号 → 相对路径」
    func collectImages(into book: inout MobiBook) -> (Int) -> String? {
        var names: [Int: String] = [:]
        if firstImage > 0, firstImage < recs.count {
            for i in firstImage ..< recs.count {
                let (s, e) = recs[i]
                guard e - s > 8 else { continue }
                let head = Array(b[s ..< min(s + 16, e)])
                guard let ext = sniff(head) else { continue }
                let name = String(format: "images/%05d.%@", i, ext)
                names[i] = name
                book.images.append((name, Data(b[s ..< e])))
            }
        }
        return { names[$0] }
    }

    // MARK: 索引（INDX）

    func varint(_ a: [UInt8], _ p: inout Int) -> Int {
        var v = 0
        while p < a.count {
            let c = a[p]
            p += 1
            v = (v << 7) | Int(c & 0x7F)
            if c & 0x80 != 0 { break }
        }
        return v
    }

    func tagMap(_ data: [UInt8], _ ctrlCount: Int, _ tagx: [MobiTagX]) -> [Int: [Int]] {
        guard data.count >= ctrlCount, ctrlCount > 0 else { return [:] }
        var cb = 0
        let ctrl = Array(data[0 ..< ctrlCount])
        var p = ctrlCount
        struct P { var tag: Int; var n: Int; var count: Int?; var bytes: Int? }
        var ptags: [P] = []
        for x in tagx {
            if x.eof == 1 { cb += 1; continue }
            guard cb < ctrl.count else { break }
            var value = Int(ctrl[cb]) & x.mask
            if value != 0 {
                var vc: Int?, vb: Int?
                if value == x.mask {
                    if x.mask.nonzeroBitCount > 1 { vb = varint(data, &p) } else { vc = 1 }
                } else {
                    var m = x.mask
                    while m & 1 == 0 { m >>= 1; value >>= 1 }
                    vc = value
                }
                ptags.append(P(tag: x.tag, n: x.n, count: vc, bytes: vb))
            }
        }
        var ans: [Int: [Int]] = [:]
        for x in ptags {
            var vals: [Int] = []
            if let c = x.count {
                for _ in 0 ..< x.n * c { vals.append(varint(data, &p)) }
            } else if let vb = x.bytes {
                var consumed = 0
                while consumed < vb, p < data.count {
                    let s = p
                    vals.append(varint(data, &p))
                    consumed += p - s
                }
            }
            ans[x.tag] = vals
        }
        return ans
    }

    /// 读一个索引：返回条目和 CNCX（字符串表：偏移 → 文本）
    func readIndex(_ start: Int) -> (entries: [MobiIdxEntry], cncx: [Int: [UInt8]])? {
        guard start > 0, start < recs.count else { return nil }
        let h = rec(start)
        guard tag4(h, 0) == "INDX" else { return nil }
        let hl = u32(h, 4), count = u32(h, 24), nctoc = u32(h, 52)
        guard count > 0, count < 3000, hl + 12 <= h.count, tag4(h, hl) == "TAGX" else { return nil }
        let firstEntry = u32(h, hl + 4), ctrl = u32(h, hl + 8)
        var tagx: [MobiTagX] = []
        var p = hl + 12
        while p + 4 <= min(hl + firstEntry, h.count) {
            tagx.append(MobiTagX(tag: Int(h[p]), n: Int(h[p + 1]), mask: Int(h[p + 2]), eof: Int(h[p + 3])))
            p += 4
        }
        var cncx: [Int: [UInt8]] = [:]
        if nctoc > 0, start + 1 + count + nctoc <= recs.count {
            for k in 0 ..< nctoc {
                let r = rec(start + 1 + count + k)
                var q = 0
                while q < r.count {
                    let at = q
                    let len = varint(r, &q)
                    guard len > 0, q + len <= r.count else { break }
                    cncx[k * 0x10000 + at] = Array(r[q ..< q + len])
                    q += len
                }
            }
        }
        var entries: [MobiIdxEntry] = []
        for i in 0 ..< count {
            guard start + 1 + i < recs.count else { break }
            let r = rec(start + 1 + i)
            guard tag4(r, 0) == "INDX" else { continue }
            let idxt = u32(r, 20), n = u32(r, 24)
            guard idxt + 4 + 2 * n <= r.count, tag4(r, idxt) == "IDXT" else { continue }
            var offs: [Int] = []
            for j in 0 ..< n { offs.append(u16(r, idxt + 4 + 2 * j)) }
            offs.append(idxt)
            for j in 0 ..< n {
                let o = offs[j], e = offs[j + 1]
                guard o < e, e <= r.count else { continue }
                let ilen = Int(r[o])
                guard o + 1 + ilen <= e else { continue }
                entries.append(MobiIdxEntry(label: Array(r[o + 1 ..< o + 1 + ilen]), tags: tagMap(Array(r[o + 1 + ilen ..< e]), ctrl, tagx)))
            }
        }
        return (entries, cncx)
    }

    /// 目录索引（NCX）：标题、层级、位置（MOBI6：字节偏移；KF8：片段号 + 偏移）
    struct NcxItem { var title: String; var level: Int; var offset: Int?; var fid: Int?; var off: Int? }
    func readNCX() -> [NcxItem] {
        let idx = u32(r0, 0xF4)
        guard 16 + hlen >= 0xF8, idx != 0xFFFF_FFFF, let (entries, cncx) = readIndex(idx) else { return [] }
        var out: [NcxItem] = []
        var levels: [Int] = []
        for e in entries {
            guard let lo = e.tags[3]?.first, let t = cncx[lo] else { levels.append(0); continue }
            var level = 0
            if let par = e.tags[21]?.first, par >= 0, par < levels.count { level = levels[par] + 1 }
            levels.append(level)
            var it = NcxItem(title: decode(t).trimmingCharacters(in: .whitespacesAndNewlines), level: min(level, 4), offset: nil, fid: nil, off: nil)
            if let pf = e.tags[6], pf.count >= 2 { it.fid = pf[0]; it.off = pf[1] } else if let o = e.tags[1]?.first { it.offset = o }
            out.append(it)
        }
        return out
    }

    // MARK: MOBI 6

    func buildMobi6(_ book: inout MobiBook, _ imgName: (Int) -> String?) throws {
        let ns = NSString(bytes: text, length: text.count, encoding: String.Encoding.isoLatin1.rawValue) ?? ""
        let len = ns.length
        guard len > 0 else { throw MobiFailure("这本书是空的") }
        let ch: (Int) -> unichar = { $0 >= 0 && $0 < len ? ns.character(at: $0) : 0 }
        let lt = unichar(0x3C), gt = unichar(0x3E)
        /// 偏移落在标签中间 → 退到标签开头；落在文字中间 → 退到这段文字的开头
        func snap(_ p0: Int) -> Int {
            let p = max(0, min(p0, len))
            if ch(p) == lt { return p }
            var i = p - 1
            while i >= 0, ch(i) != lt, ch(i) != gt { i -= 1 }
            if i >= 0, ch(i) == lt { return i }
            return i + 1
        }
        func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
        let whole = NSRange(location: 0, length: len)

        // 目录索引、链接目标
        let ncx = readNCX()
        var targets = Set<Int>()
        for m in regex(#"filepos\s*=\s*["']?(\d+)"#).matches(in: ns as String, range: whole) {
            if let v = Int(ns.substring(with: m.range(at: 1))), v < len { targets.insert(v) }
        }
        for n in ncx { if let o = n.offset, o < len { targets.insert(o) } }

        // 切分点
        var cuts = Set<Int>([0])
        for m in regex(#"<mbp:pagebreak[^>]*>"#).matches(in: ns as String, range: whole) { cuts.insert(m.range.location + m.range.length) }
        for n in ncx { if let o = n.offset, o < len { cuts.insert(snap(o)) } }
        if cuts.count < 3 {
            // 文本是按字节（Latin1）读的：汉字要展开成 UTF-8 字节序列，字符类也要改成「或」
            func lit(_ t: String) -> String { var o = ""; for b in t.utf8 { o.unicodeScalars.append(Unicode.Scalar(b)) }; return o }
            func alt(_ list: [String]) -> String { "(?:" + list.map(lit).joined(separator: "|") + ")" }
            let nums = alt("零〇一二三四五六七八九十百千两".map { String($0) })
            let sufs = alt("章回节卷集部篇幕".map { String($0) })
            let words = alt(["序章", "楔子", "引子", "尾声", "后记", "前言", "序言"])
            let head = regex("<(?:h[1-6]|p|div|b)\\b[^>]*>\\s*(?:<[^>]+>\\s*)*(?:" + lit("第") + "\\s*(?:" + nums + "|[0-9]){1,9}\\s*" + sufs + "|Chapter\\s*\\d+|" + words + ")")
            for m in head.matches(in: ns as String, range: whole) { cuts.insert(m.range.location) }
        }
        if cuts.count < 3, len > 90_000 {
            var p = 60_000
            while p < len {
                let r = ns.range(of: "</p>", options: [], range: NSRange(location: p, length: len - p))
                if r.location == NSNotFound { break }
                cuts.insert(r.location + r.length)
                p = r.location + r.length + 60_000
            }
        }
        var sorted = cuts.sorted()
        // 太小的段并进前一段（连续的分页符之间没有内容）
        var merged: [Int] = []
        for c in sorted { if let l = merged.last, c - l < 40 { continue }; merged.append(c) }
        sorted = merged
        if sorted.isEmpty { sorted = [0] }
        func partOf(_ p: Int) -> Int {
            var lo = 0, hi = sorted.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if sorted[mid] <= p { lo = mid } else { hi = mid - 1 }
            }
            return lo
        }
        // 锚点：目标偏移 → 吸附后的位置
        var anchors: [Int: [Int]] = [:]
        for t in targets { anchors[snap(t), default: []].append(t) }
        let anchorKeys = anchors.keys.sorted()

        let fileName: (Int) -> String = { String(format: "p%04d.xhtml", $0 + 1) }
        let linkRe = regex(#"(<a\b[^>]*?)\sfilepos\s*=\s*["']?0*(\d+)["']?"#)
        let imgRe = regex(#"\brecindex\s*=\s*["']?0*(\d+)["']?"#)
        let mbpRe = regex(#"</?mbp:[^>]*>"#)

        var ai = 0
        for (k, start) in sorted.enumerated() {
            let end = k + 1 < sorted.count ? sorted[k + 1] : len
            var s = ""
            var last = start
            while ai < anchorKeys.count, anchorKeys[ai] < start { ai += 1 }
            var aj = ai
            while aj < anchorKeys.count, anchorKeys[aj] < end {
                let p = anchorKeys[aj]
                if p > last { s += ns.substring(with: NSRange(location: last, length: p - last)); last = p }
                for t in anchors[p] ?? [] { s += "<a id=\"fp\(t)\"></a>" }
                aj += 1
            }
            if end > last { s += ns.substring(with: NSRange(location: last, length: end - last)) }
            s = MobiImpl.sub(s, mbpRe) { _ in "" }
            s = MobiImpl.sub(s, linkRe) { m, str in
                let t = Int(str.substring(with: m.range(at: 2))) ?? 0
                let tp = partOf(snap(t))
                return str.substring(with: m.range(at: 1)) + " href=\"\(fileName(tp))#fp\(t)\""
            }
            s = MobiImpl.sub(s, imgRe) { m, str in
                let n = Int(str.substring(with: m.range(at: 1))) ?? 0
                if let nm = imgName(firstImage + n - 1) { return "src=\"\(nm)\"" }
                return "src=\"\""
            }
            let bytes = [UInt8](s.data(using: .isoLatin1, allowLossyConversion: true) ?? Data())
            book.parts.append(decode(bytes))
        }

        // 目录
        for n in ncx {
            guard !n.title.isEmpty, let o = n.offset, o < len else { continue }
            let sp = snap(o), k = partOf(sp)
            book.toc.append(MobiBook.TocItem(title: n.title, level: n.level, part: k, frag: sp == sorted[k] ? nil : "fp\(o)"))
        }
        if book.toc.isEmpty { book.toc = MobiImpl.headingToc(book.parts) }
    }

    /// 按匹配逐个替换（从后往前，位置不乱）
    static func sub(_ s: String, _ re: NSRegularExpression, _ f: (NSTextCheckingResult) -> String) -> String {
        sub(s, re) { m, _ in f(m) }
    }
    static func sub(_ s: String, _ re: NSRegularExpression, _ f: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = s as NSString
        let ms = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !ms.isEmpty else { return s }
        let out = NSMutableString(string: s)
        for m in ms.reversed() { out.replaceCharacters(in: m.range, with: f(m, ns)) }
        return out as String
    }

    /// 没有目录索引时：每个部分取第一个标题（或开头几个字）当目录
    static func headingToc(_ parts: [String]) -> [MobiBook.TocItem] {
        let tag = try! NSRegularExpression(pattern: "<[^>]+>", options: [])
        let hd = try! NSRegularExpression(pattern: #"<h[1-4]\b[^>]*>([\s\S]*?)</h[1-4]>"#, options: [.caseInsensitive])
        var out: [MobiBook.TocItem] = []
        func clean(_ s: String) -> String {
            let t = tag.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
            return t.replacingOccurrences(of: "&nbsp;", with: " ").split(whereSeparator: { $0.isWhitespace || $0 == "\u{3000}" }).joined(separator: " ")
        }
        for (i, p) in parts.enumerated() {
            var title = ""
            if let m = hd.firstMatch(in: p, range: NSRange(location: 0, length: (p as NSString).length)) {
                title = clean((p as NSString).substring(with: m.range(at: 1)))
            }
            if title.isEmpty {
                let body = p.range(of: "<body", options: .caseInsensitive).map { String(p[$0.lowerBound...]) } ?? p
                let t = clean(String(body.prefix(600)))
                title = t.count > 24 ? String(t.prefix(24)) + "…" : t
            }
            if title.isEmpty { title = "第 \(i + 1) 部分" }
            out.append(MobiBook.TocItem(title: title, level: 0, part: i, frag: nil))
        }
        return out
    }

    // MARK: KF8

    func buildKF8(_ book: inout MobiBook, _ imgName: (Int) -> String?) throws {
        let fragIdx = u32(r0, 0xF8), skelIdx = u32(r0, 0xFC)
        guard 16 + hlen >= 0x100, let sk = readIndex(skelIdx), let fr = readIndex(fragIdx) else { throw MobiFailure("这本书的结构解析失败") }
        struct Skel { var chunks: Int; var start: Int; var length: Int }
        struct Frag { var insert: Int; var length: Int }
        let skels = sk.entries.map { Skel(chunks: $0.tags[1]?.first ?? 0, start: $0.tags[6]?.first ?? 0, length: ($0.tags[6]?.count ?? 0) > 1 ? $0.tags[6]![1] : 0) }
        let frags = fr.entries.map { Frag(insert: Int(String(decoding: $0.label, as: UTF8.self)) ?? 0, length: ($0.tags[6]?.count ?? 0) > 1 ? $0.tags[6]![1] : 0) }
        guard !skels.isEmpty else { throw MobiFailure("这本书的结构解析失败") }

        // 把片段插回骨架
        var parts: [[UInt8]] = []
        var starts: [Int] = []
        var fp = 0
        for s in skels {
            guard s.start >= 0, s.start + s.length <= text.count else { throw MobiFailure("这本书的结构解析失败") }
            var out = Array(text[s.start ..< s.start + s.length])
            var base = s.start + s.length
            for _ in 0 ..< s.chunks {
                guard fp < frags.count else { break }
                let f = frags[fp]
                fp += 1
                guard f.length >= 0, base + f.length <= text.count else { break }
                let slice = text[base ..< base + f.length]
                base += f.length
                let at = max(0, min(f.insert - s.start, out.count))
                out.insert(contentsOf: slice, at: at)
            }
            parts.append(out)
            starts.append(s.start)
        }
        func locate(_ fid: Int, _ off: Int) -> (part: Int, local: Int)? {
            guard fid >= 0, fid < frags.count else { return nil }
            let pos = frags[fid].insert + off
            var lo = 0, hi = starts.count - 1
            guard pos >= starts[0] else { return nil }
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if starts[mid] <= pos { lo = mid } else { hi = mid - 1 }
            }
            let local = pos - starts[lo]
            guard local >= 0, local <= parts[lo].count else { return nil }
            return (lo, local)
        }
        func snap(_ a: [UInt8], _ p0: Int) -> Int {
            let p = min(max(p0, 0), a.count)
            if p < a.count, a[p] == 0x3C { return p }
            var i = p - 1
            while i >= 0, a[i] != 0x3C, a[i] != 0x3E { i -= 1 }
            if i >= 0, a[i] == 0x3C { return i }
            return p
        }

        // 收集所有要跳到的位置（正文里的链接 + 目录）
        let posRe = try NSRegularExpression(pattern: #"kindle:pos:fid:([0-9A-Za-z]+):off:([0-9A-Za-z]+)"#, options: [])
        var wanted: [Int: Set<Int>] = [:]   // part → 原始 local 偏移
        func want(_ fid: Int, _ off: Int) {
            if let t = locate(fid, off) { wanted[t.part, default: []].insert(t.local) }
        }
        for p in parts {
            let s = String(decoding: p, as: UTF8.self)
            guard s.contains("kindle:pos:") else { continue }
            for m in posRe.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let ns = s as NSString
                if let f = Int(ns.substring(with: m.range(at: 1)), radix: 32), let o = Int(ns.substring(with: m.range(at: 2)), radix: 32) { want(f, o) }
            }
        }
        let ncx = readNCX()
        for n in ncx { if let f = n.fid, let o = n.off { want(f, o) } }

        // 插锚点（每个部分从后往前插，位置不乱）
        var bodyEnd: [Int] = []
        for (k, p0) in parts.enumerated() {
            var p = p0
            if let ws = wanted[k], !ws.isEmpty {
                var ins: [(Int, Int)] = ws.map { (snap(p0, $0), $0) }
                ins.sort { $0.0 > $1.0 }
                for (at, orig) in ins { p.insert(contentsOf: Array("<a id=\"kp\(orig)\"></a>".utf8), at: at) }
            }
            parts[k] = p
            bodyEnd.append(0)
        }
        // 文本化、改写链接和图片
        let embedRe = try NSRegularExpression(pattern: #"kindle:embed:([0-9A-Za-z]+)(?:\?mime=[^"')\s<>]*)?"#, options: [])
        let hrefRe = try NSRegularExpression(pattern: #"href\s*=\s*["']kindle:pos:fid:([0-9A-Za-z]+):off:([0-9A-Za-z]+)[^"']*["']"#, options: [])
        let otherRe = try NSRegularExpression(pattern: #"\s(?:href|src)\s*=\s*["']kindle:(?:flow|resource)[^"']*["']"#, options: [])
        var htmls: [String] = []
        for p in parts {
            var s = String(decoding: p, as: UTF8.self)
            s = MobiImpl.sub(s, hrefRe) { m, str in
                guard let f = Int(str.substring(with: m.range(at: 1)), radix: 32), let o = Int(str.substring(with: m.range(at: 2)), radix: 32), let t = locate(f, o) else { return "" }
                return "href=\"\(String(format: "p%04d.xhtml", t.part + 1))#kp\(t.local)\""
            }
            s = MobiImpl.sub(s, embedRe) { m, str in
                let n = Int(str.substring(with: m.range(at: 1)), radix: 32) ?? 0
                return imgName(firstImage + n - 1) ?? ""
            }
            s = MobiImpl.sub(s, otherRe) { _ in "" }
            htmls.append(s)
        }
        book.parts = htmls
        _ = bodyEnd

        // 目录
        for n in ncx {
            guard !n.title.isEmpty, let f = n.fid, let o = n.off, let t = locate(f, o) else { continue }
            // 落在部分开头附近的，不用带锚点
            let h = htmls[t.part]
            var near = false
            if let r = h.range(of: "<body", options: .caseInsensitive), let g = h[r.upperBound...].firstIndex(of: ">") {
                let startBody = h.utf8.distance(from: h.startIndex, to: g)
                near = t.local <= startBody + 400
            } else {
                near = t.local < 400
            }
            book.toc.append(MobiBook.TocItem(title: n.title, level: n.level, part: t.part, frag: near ? nil : "kp\(t.local)"))
        }
        if book.toc.isEmpty { book.toc = MobiImpl.headingToc(htmls) }
    }
}

// MARK: - HUFF / CDIC

private final class MobiHuff {
    var dict1: [(codelen: Int, term: Bool, maxcode: UInt64)] = []
    var mincode: [UInt64] = []
    var maxcode: [UInt64] = []
    var dictionary: [(slice: [UInt8], flag: Bool)] = []

    init(_ recs: [[UInt8]]) throws {
        let h = recs[0]
        func u32(_ a: [UInt8], _ o: Int) -> Int { (o >= 0 && o + 4 <= a.count) ? (Int(a[o]) << 24 | Int(a[o + 1]) << 16 | Int(a[o + 2]) << 8 | Int(a[o + 3])) : 0 }
        func u16(_ a: [UInt8], _ o: Int) -> Int { (o >= 0 && o + 2 <= a.count) ? (Int(a[o]) << 8 | Int(a[o + 1])) : 0 }
        guard h.count > 24, String(decoding: h[0 ..< 4], as: UTF8.self) == "HUFF" else { throw MobiFailure("文件已损坏") }
        let off1 = u32(h, 8), off2 = u32(h, 12)
        guard off1 + 1024 <= h.count, off2 + 256 <= h.count else { throw MobiFailure("文件已损坏") }
        for i in 0 ..< 256 {
            let v = u32(h, off1 + 4 * i)
            let codelen = v & 0x1F, term = v & 0x80 != 0
            var mc = UInt64(v >> 8)
            guard codelen != 0 else { throw MobiFailure("文件已损坏") }
            mc = ((mc + 1) << UInt64(32 - codelen)) - 1
            dict1.append((codelen, term, mc))
        }
        var d2: [UInt64] = []
        for i in 0 ..< 64 { d2.append(UInt64(u32(h, off2 + 4 * i))) }
        mincode = [0]
        maxcode = [(1 << 32) - 1]
        for i in 0 ..< 32 {
            let codelen = i + 1
            mincode.append(d2[2 * i] << UInt64(32 - codelen))
            maxcode.append(((d2[2 * i + 1] + 1) << UInt64(32 - codelen)) - 1)
        }
        for c in recs.dropFirst() {
            guard c.count > 16, String(decoding: c[0 ..< 4], as: UTF8.self) == "CDIC" else { throw MobiFailure("文件已损坏") }
            let phrases = u32(c, 8), bits = u32(c, 12)
            let n = min(1 << bits, phrases - dictionary.count)
            guard n >= 0, 16 + 2 * n <= c.count else { throw MobiFailure("文件已损坏") }
            for i in 0 ..< n {
                let off = u16(c, 16 + 2 * i)
                let blen = u16(c, 16 + off)
                let l = blen & 0x7FFF
                guard 18 + off + l <= c.count else { throw MobiFailure("文件已损坏") }
                dictionary.append((Array(c[18 + off ..< 18 + off + l]), blen & 0x8000 != 0))
            }
        }
    }

    func unpack(_ input: [UInt8], depth: Int = 0) -> [UInt8] {
        guard depth < 32 else { return [] }
        var data = input
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))
        var bitsLeft = input.count * 8
        var pos = 0
        func be64(_ p: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in 0 ..< 8 { v = (v << 8) | (p + i < data.count ? UInt64(data[p + i]) : 0) }
            return v
        }
        var x = be64(0)
        var n = 32
        var out: [UInt8] = []
        while true {
            if n <= 0 {
                pos += 4
                x = be64(pos)
                n += 32
            }
            let code = (x >> UInt64(n)) & 0xFFFF_FFFF
            var (codelen, term, mc) = dict1[Int(code >> 24)]
            if !term {
                while codelen < 32, code < mincode[codelen] { codelen += 1 }
                mc = maxcode[codelen]
            }
            n -= codelen
            bitsLeft -= codelen
            if bitsLeft < 0 { break }
            guard mc >= code else { break }
            let r = Int((mc - code) >> UInt64(32 - codelen))
            guard r < dictionary.count else { break }
            var e = dictionary[r]
            if !e.flag {
                e = (unpack(e.slice, depth: depth + 1), true)
                dictionary[r] = e
            }
            out += e.slice
        }
        return out
    }
}
