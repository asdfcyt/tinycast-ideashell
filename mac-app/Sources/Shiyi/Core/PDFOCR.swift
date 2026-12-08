import AppKit
import Foundation
import PDFKit
import Vision

/// 扫描版 PDF 的文字识别：用系统自带的 Vision（离线、中英文）逐页识别，
/// 再生成一份「原图 + 隐形文字层」的副本——文字层让 PDFKit 能选字、划线、搜索；原文件不动。
struct OCRLine: Codable {
    var t: String
    /// 在页面里的位置（0~1，原点在左下角）
    var x: Double
    var y: Double
    var w: Double
    var h: Double
}

enum PDFOCR {
    typealias Cache = [String: [OCRLine]]

    /// 抽几页看看有没有文字层；大半都没有就是扫描版
    static func needsOCR(_ url: URL) -> Bool {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0, !doc.isLocked else { return false }
        let n = doc.pageCount
        let idx = n <= 6 ? Array(0 ..< n) : (0 ..< 6).map { 1 + $0 * (n - 2) / 5 }
        var empty = 0
        for i in idx {
            let s = doc.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if s.count < 8 { empty += 1 }
        }
        return Double(empty) / Double(idx.count) >= 0.6
    }

    static func load(_ url: URL) -> Cache {
        guard let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(Cache.self, from: d) else { return [:] }
        return c
    }

    static func save(_ c: Cache, to url: URL) {
        if let d = try? JSONEncoder().encode(c) { try? d.write(to: url, options: .atomic) }
    }

    /// 已经识别了几页（接着识别时显示）
    static func doneCount(_ cacheURL: URL) -> Int { load(cacheURL).count }

    /// 逐页识别，结果随时存进 `cacheURL`（取消后再开始会接着做）。全部识别完返回 true，被取消返回 false
    static func recognize(_ url: URL, cacheURL: URL, progress: @escaping @Sendable (Int, Int) -> Void) throws -> Bool {
        guard let doc = PDFDocument(url: url) else { throw BookError("打不开这个 PDF") }
        var cache = load(cacheURL)
        let n = doc.pageCount
        var unsaved = 0
        let wanted = ["zh-Hans", "zh-Hant", "en-US"]
        for i in 0 ..< n {
            if Task.isCancelled { save(cache, to: cacheURL); return false }
            if cache[String(i)] != nil { progress(i + 1, n); continue }
            try autoreleasepool {
                var lines: [OCRLine] = []
                if let page = doc.page(at: i) {
                    let b = page.bounds(for: .cropBox)
                    if b.width > 1, b.height > 1 {
                        // 最长边约 1800 像素：够认清小字，又不会太慢
                        let s = min(4, 1800 / max(b.width, b.height))
                        let img = page.thumbnail(of: CGSize(width: b.width * s, height: b.height * s), for: .cropBox)
                        if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                            let req = VNRecognizeTextRequest()
                            req.recognitionLevel = .accurate
                            req.usesLanguageCorrection = false
                            let sup = (try? req.supportedRecognitionLanguages()) ?? []
                            let langs = wanted.filter { sup.contains($0) }
                            if !langs.isEmpty { req.recognitionLanguages = langs }
                            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                            for o in req.results ?? [] {
                                guard let c = o.topCandidates(1).first, !c.string.isEmpty else { continue }
                                let bb = o.boundingBox
                                lines.append(OCRLine(t: c.string, x: bb.minX, y: bb.minY, w: bb.width, h: bb.height))
                            }
                        }
                    }
                }
                cache[String(i)] = lines
            }
            unsaved += 1
            if unsaved >= 8 { save(cache, to: cacheURL); unsaved = 0 }
            progress(i + 1, n)
        }
        save(cache, to: cacheURL)
        return true
    }

    /// 把识别结果写成隐形文字层，和原来每一页的画面合成一份新的 PDF
    static func buildSearchable(src: URL, cacheURL: URL, dst: URL) throws {
        guard let doc = PDFDocument(url: src) else { throw BookError("打不开这个 PDF") }
        let cache = load(cacheURL)
        let tmp = dst.deletingLastPathComponent().appendingPathComponent("book.ocr.tmp.pdf")
        try? FileManager.default.removeItem(at: tmp)
        guard let ctx = CGContext(tmp as CFURL, mediaBox: nil, nil) else { throw BookError("没法写出识别后的 PDF") }
        for i in 0 ..< doc.pageCount {
            autoreleasepool {
                guard let page = doc.page(at: i) else { return }
                let b = page.bounds(for: .cropBox)
                var box = CGRect(origin: .zero, size: b.size)
                let info = [kCGPDFContextMediaBox as String: NSData(bytes: &box, length: MemoryLayout<CGRect>.size)] as CFDictionary
                ctx.beginPDFPage(info)
                if let cg = page.pageRef {
                    ctx.saveGState()
                    ctx.concatenate(cg.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
                    ctx.drawPDFPage(cg)
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.setTextDrawingMode(.invisible)
                for l in cache[String(i)] ?? [] {
                    let w = l.w * box.width, h = l.h * box.height
                    guard w > 1, h > 1 else { continue }
                    let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, max(4, h * 0.9), nil)
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: l.t, attributes: [.font: font]))
                    let lw = CTLineGetTypographicBounds(line, nil, nil, nil)
                    guard lw > 0 else { continue }
                    ctx.textMatrix = CGAffineTransform(a: w / lw, b: 0, c: 0, d: 1, tx: l.x * box.width, ty: l.y * box.height + h * 0.2)
                    CTLineDraw(line, ctx)
                }
                ctx.restoreGState()
                ctx.endPDFPage()
            }
        }
        ctx.closePDF()
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: tmp, to: dst)
    }
}
