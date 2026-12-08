import AppKit
import SwiftUI
import WebKit

// 阅读器：每篇读到哪里，下次打开自动滚回去
extension ReaderController {
    func beginPosition(_ key: String) {
        savePosition()
        positionKey = key
        reachedEndKey = nil
        restoreRatio = ReaderPositions.shared.ratio(for: key)
        posRestoring = restoreRatio != nil
    }

    /// 把当前滚动位置记下来（每几秒一次，换文章 / 回到列表 / 离开阅读页时也记）
    func savePosition() {
        guard !posRestoring, article, let key = positionKey,
              let cur = webView.url, cur.path == URL(string: key)?.path else { return }
        webView.evaluateJavaScript(Self.ratioJS) { [weak self] r, _ in
            guard let a = r as? [NSNumber], a.count == 2, a[0].doubleValue.isFinite else { return }
            let v = a[0].doubleValue
            let chars = a[1].intValue
            MainActor.assumeIsolated {
                ReaderPositions.shared.set(v, for: key)
                guard let self else { return }
                if v >= 0.95 { self.reachedEndKey = key }
                // 读完 = 滚到过结尾 + 累计读的时间够这篇的长度（扫一眼拖到底不算）
                if self.reachedEndKey == key, !ReaderPositions.shared.isDone(key),
                   ReadingLog.shared.currentArticleSeconds >= ReaderPositions.needSeconds(chars: chars) {
                    ReaderPositions.shared.markDone(key)
                }
            }
        }
    }

    /// 页面加载完：滚到上次读到的位置。页面排版 / 图片还在撑高，隔几次再对一下；用户已经自己往下滚了就不动
    func restorePosition() {
        guard let r = restoreRatio, let key = positionKey else { posRestoring = false; return }
        let js = "(function(){var e=document.scrollingElement||document.documentElement;if(e.scrollTop<40){window.scrollTo({top:\(r)*Math.max(1,e.scrollHeight-window.innerHeight),behavior:'instant'});}})()"
        for (i, delay) in [0.5, 1.4, 3.0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.positionKey == key else { return }
                self.webView.evaluateJavaScript(js, completionHandler: nil)
                if i == 2 { self.restoreRatio = nil; self.posRestoring = false }
            }
        }
    }
}
