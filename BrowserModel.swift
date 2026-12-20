import Combine
import Foundation
import UIKit
import WebKit

struct Bookmark: Codable, Identifiable, Hashable {
    var title: String
    var url: String
    var id: String { url }
}

private struct PageImage: Decodable {
    var id: String
    var src: String
}

/// Weak proxy so the web view's script-message handler does not retain the model.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    @Published var addressText = ""
    @Published var pageTitle = ""
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var showHome = true
    @Published var isTranslating = false
    @Published var statusMessage: String?
    @Published var bookmarks: [Bookmark] = []
    @Published var desktopMode = false

    // Settings, mirrored from the settings sheet.
    var sourceLanguage = "auto"
    var targetLanguage = "ar"
    var fontScale = 1.0
    var autoTranslate = false
    var engine = "muse"                 // "muse" or "free"
    var museModel = "muse-spark-1.3"
    var museAPIKey = ""
    var fallbackToFree = true

    let webView: WKWebView
    private var translatedKeys: Set<String> = []
    private var statusTask: Task<Void, Never>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        let controller = WKUserContentController()
        configuration.userContentController = controller
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        let controller = webView.configuration.userContentController
        controller.add(WeakMessageHandler(self), name: "mangaScroll")
        let scrollScript = WKUserScript(source: Self.scrollWatcherJS,
                                        injectionTime: .atDocumentEnd,
                                        forMainFrameOnly: true)
        controller.addUserScript(scrollScript)

        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = Self.mobileUserAgent

        webView.publisher(for: \.estimatedProgress)
            .receive(on: DispatchQueue.main)
            .assign(to: &$progress)
        webView.publisher(for: \.canGoBack)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canGoBack)
        webView.publisher(for: \.canGoForward)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canGoForward)
        webView.publisher(for: \.isLoading)
            .receive(on: DispatchQueue.main)
            .assign(to: &$isLoading)

        loadBookmarks()
    }

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // MARK: - Navigation

    func load(input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let url: URL?
        if trimmed.contains(" ") || (!trimmed.contains(".") && !trimmed.hasPrefix("http")) {
            var components = URLComponents(string: "https://duckduckgo.com/")
            components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
            url = components?.url
        } else if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            url = URL(string: trimmed)
        } else {
            url = URL(string: "https://" + trimmed)
        }
        guard let url else { return }
        showHome = false
        webView.load(URLRequest(url: url))
    }

    func goHome() {
        showHome = true
        statusMessage = nil
    }

    func toggleDesktopMode() {
        desktopMode.toggle()
        webView.customUserAgent = desktopMode ? Self.desktopUserAgent : Self.mobileUserAgent
        webView.reload()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        translatedKeys.removeAll()
        currentURL = webView.url
        if let url = webView.url { addressText = url.absoluteString }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        currentURL = webView.url
        pageTitle = webView.title ?? ""
        if let url = webView.url { addressText = url.absoluteString }
        if autoTranslate, !showHome {
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                await translateVisibleImages()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showStatus("تعذّر تحميل الصفحة: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // -999 is a cancelled load (redirects, stopping), not a real failure.
        if nsError.code != -999 {
            showStatus("تعذّر تحميل الصفحة: \(error.localizedDescription)")
        }
    }

    // MARK: - Bookmarks

    private let bookmarksKey = "manga.bookmarks"

    private func loadBookmarks() {
        if let data = UserDefaults.standard.data(forKey: bookmarksKey),
           let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            bookmarks = saved
        }
    }

    func toggleBookmark() {
        guard let url = currentURL else { return }
        let key = url.absoluteString
        if bookmarks.contains(where: { $0.url == key }) {
            bookmarks.removeAll { $0.url == key }
            showStatus("حُذفت من المفضلة")
        } else {
            bookmarks.insert(Bookmark(title: pageTitle.isEmpty ? (url.host ?? key) : pageTitle, url: key), at: 0)
            showStatus("أُضيفت إلى المفضلة ⭐")
        }
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: bookmarksKey)
        }
    }

    var isBookmarked: Bool {
        guard let url = currentURL else { return false }
        return bookmarks.contains { $0.url == url.absoluteString }
    }

    // MARK: - Auto-translate on scroll

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "mangaScroll", autoTranslate, !showHome, !isTranslating else { return }
        Task { await translateVisibleImages() }
    }

    // MARK: - Manga translation

    func clearOverlays() {
        translatedKeys.removeAll()
        webView.evaluateJavaScript("window.__mangaClear && window.__mangaClear();", completionHandler: nil)
        showStatus("أُزيلت الترجمات من الصفحة")
    }

    /// Find the manga images on screen (plus the next screenful), OCR them on
    /// device, translate the speech, and paint Arabic bubbles over the page.
    func translateVisibleImages() async {
        guard !isTranslating, !showHome else { return }
        if engine == "muse", museAPIKey.trimmingCharacters(in: .whitespaces).isEmpty {
            showStatus("الترجمة عبر Muse تحتاج مفتاح API — أضفه من الإعدادات ⚙️")
            return
        }
        isTranslating = true
        defer { isTranslating = false }

        do {
            let raw = try await webView.evaluateJavaScript(Self.collectImagesJS)
            guard let json = raw as? String,
                  let data = json.data(using: .utf8) else {
                showStatus("ما لقيت صور مانقا في هذه الصفحة")
                return
            }
            let images = try JSONDecoder().decode([PageImage].self, from: data)
            let pending = images.filter { !translatedKeys.contains(cacheKey(for: $0)) }
            guard !pending.isEmpty else {
                showStatus(images.isEmpty ? "ما لقيت صور مانقا ظاهرة — مرّر لصفحة الفصل ثم جرّب"
                                          : "الصور الظاهرة مترجمة ✓ مرّر للأسفل وترجم اللي بعدها")
                return
            }

            var totalBlocks = 0
            var usedFallback = false
            var lastError: String?
            for (offset, image) in pending.enumerated() {
                statusMessage = engine == "muse"
                    ? "Muse يترجم الصورة \(offset + 1) من \(pending.count)…"
                    : "أترجم الصورة \(offset + 1) من \(pending.count)…"
                do {
                    let uiImage = try await downloadImage(image.src)
                    let blocks = try await TranslationEngine.recogniseBlocks(in: uiImage, source: sourceLanguage)
                    if blocks.isEmpty {
                        translatedKeys.insert(cacheKey(for: image))
                        continue
                    }
                    let translated: [SpeechBlock]
                    if engine == "muse" {
                        do {
                            translated = try await TranslationEngine.translateWithMuse(
                                blocks: blocks, image: uiImage,
                                source: sourceLanguage, target: targetLanguage,
                                apiKey: museAPIKey.trimmingCharacters(in: .whitespaces),
                                model: museModel)
                        } catch {
                            lastError = error.localizedDescription
                            guard fallbackToFree else { throw error }
                            usedFallback = true
                            translated = await TranslationEngine.translate(
                                blocks: blocks, source: sourceLanguage, target: targetLanguage)
                        }
                    } else {
                        translated = await TranslationEngine.translate(
                            blocks: blocks, source: sourceLanguage, target: targetLanguage)
                    }
                    try await applyOverlay(imageID: image.id, blocks: translated)
                    translatedKeys.insert(cacheKey(for: image))
                    totalBlocks += translated.count
                } catch {
                    // One bad image should not stop the rest of the chapter.
                    if lastError == nil { lastError = error.localizedDescription }
                    continue
                }
            }

            if totalBlocks > 0 {
                if usedFallback, let lastError {
                    showStatus("ترجمت \(totalBlocks) فقاعة بالمجاني لأن Muse فشل: \(lastError)")
                } else {
                    showStatus("تمت ترجمة \(totalBlocks) فقاعة كلام ✓ اضغط أي فقاعة لعرض الأصل")
                }
            } else if let lastError {
                showStatus(lastError)
            } else {
                showStatus("ما قدرت أقرأ كلامًا في الصور الظاهرة — جرّب تكبّر الصفحة أو تنتظر تحميلها")
            }
        } catch {
            showStatus("صار خطأ أثناء الترجمة: \(error.localizedDescription)")
        }
    }

    private func cacheKey(for image: PageImage) -> String {
        "\(image.src)|\(sourceLanguage)|\(targetLanguage)|\(engine)|\(museModel)"
    }

    private func downloadImage(_ src: String) async throws -> UIImage {
        if src.hasPrefix("data:") {
            guard let comma = src.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(src[src.index(after: comma)...])),
                  let image = UIImage(data: data) else { throw MangaError.badImage }
            return image
        }
        guard let url = URL(string: src) else { throw MangaError.badImage }
        var request = URLRequest(url: url)
        request.setValue(webView.customUserAgent ?? Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        if let page = currentURL {
            // Many manga CDNs refuse hotlinking without the chapter page as referer.
            request.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        }
        let cookies = await allCookies()
        let matching = cookies.filter { cookie in
            guard let host = url.host else { return false }
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        if !matching.isEmpty {
            let header = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data) else { throw MangaError.badImage }
        return image
    }

    private func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private func applyOverlay(imageID: String, blocks: [SpeechBlock]) async throws {
        struct Payload: Encodable {
            var imageID: String
            var blocks: [SpeechBlock]
            var rtl: Bool
            var fontScale: Double
        }
        let payload = Payload(imageID: imageID, blocks: blocks,
                              rtl: targetLanguage == "ar", fontScale: fontScale)
        let data = try JSONEncoder().encode(payload)
        guard let json = String(data: data, encoding: .utf8) else { throw MangaError.badImage }
        _ = try await webView.evaluateJavaScript(Self.overlayJS + "\nwindow.__mangaApply(\(json));")
    }

    private func showStatus(_ message: String) {
        statusMessage = message
        statusTask?.cancel()
        statusTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { statusMessage = nil }
        }
    }

    // MARK: - Injected JavaScript

    private static let scrollWatcherJS = """
    (function() {
      var timer = null;
      window.addEventListener('scroll', function() {
        if (timer) clearTimeout(timer);
        timer = setTimeout(function() {
          try { window.webkit.messageHandlers.mangaScroll.postMessage('scroll'); } catch (e) {}
        }, 1400);
      }, { passive: true });
    })();
    """

    /// Collect large images in or just below the viewport. Each gets a stable
    /// data attribute so overlays can find it again after layout shifts.
    private static let collectImagesJS = """
    (function() {
      var out = [];
      var imgs = Array.prototype.slice.call(document.images);
      var counter = window.__mangaCounter || 0;
      for (var i = 0; i < imgs.length && out.length < 10; i++) {
        var img = imgs[i];
        var rect = img.getBoundingClientRect();
        if (rect.width < 180 || rect.height < 180) continue;
        if (rect.bottom < -window.innerHeight * 0.5) continue;
        if (rect.top > window.innerHeight * 2.2) continue;
        var src = img.currentSrc || img.src ||
                  img.getAttribute('data-src') || img.getAttribute('data-lazy-src') || '';
        if (!src || src.indexOf('data:image/svg') === 0) continue;
        if (img.naturalWidth > 0 && img.naturalWidth < 300) continue;
        if (!img.dataset.mangaId) { counter += 1; img.dataset.mangaId = 'm' + counter; }
        out.push({ id: img.dataset.mangaId, src: src });
      }
      window.__mangaCounter = counter;
      return JSON.stringify(out);
    })();
    """

    private static let overlayJS = """
    (function() {
      if (window.__mangaApply) return;
      var items = [];   // {img, block, el, rtl, fontScale, showingOriginal}

      function container() {
        var c = document.getElementById('manga-translate-overlay');
        if (!c) {
          c = document.createElement('div');
          c.id = 'manga-translate-overlay';
          c.style.cssText = 'position:absolute;top:0;left:0;width:0;height:0;' +
            'z-index:2147483647;pointer-events:none;';
          document.body.appendChild(c);
        }
        return c;
      }

      function position(item) {
        var rect = item.img.getBoundingClientRect();
        if (rect.width === 0) { item.el.style.display = 'none'; return; }
        item.el.style.display = 'flex';
        var w = Math.max(item.block.w * rect.width, 56);
        w = Math.min(w, rect.width);
        var h = Math.max(item.block.h * rect.height, 30);
        var left = rect.left + window.scrollX + item.block.x * rect.width;
        var top = rect.top + window.scrollY + item.block.y * rect.height;
        if (left + w > rect.left + window.scrollX + rect.width) {
          left = rect.left + window.scrollX + rect.width - w;
        }
        item.el.style.left = left + 'px';
        item.el.style.top = top + 'px';
        item.el.style.width = w + 'px';
        item.el.style.minHeight = h + 'px';
        var len = Math.max(item.el.textContent.length, 1);
        var size = Math.min(h * 0.62, (w * 1.9) / Math.sqrt(len));
        size = Math.max(10, Math.min(30, size)) * item.fontScale;
        item.el.style.fontSize = size + 'px';
        item.el.style.lineHeight = '1.25';
      }

      function repositionAll() { items.forEach(position); }

      window.__mangaApply = function(payload) {
        var img = document.querySelector('img[data-manga-id="' + payload.imageID + '"]');
        if (!img) return;
        // Replace any older bubbles for this image.
        items = items.filter(function(item) {
          if (item.img === img) { item.el.remove(); return false; }
          return true;
        });
        var c = container();
        payload.blocks.forEach(function(block) {
          var el = document.createElement('div');
          el.textContent = block.translated || block.original;
          el.style.cssText = 'position:absolute;display:flex;align-items:center;' +
            'justify-content:center;text-align:center;box-sizing:border-box;' +
            'background:rgba(255,255,255,0.95);color:#111;border-radius:12px;' +
            'padding:5px 7px;font-weight:600;pointer-events:auto;cursor:pointer;' +
            'box-shadow:0 1px 6px rgba(0,0,0,0.25);overflow:hidden;' +
            'font-family:-apple-system,"Segoe UI",Tahoma,sans-serif;' +
            'direction:' + (payload.rtl ? 'rtl' : 'ltr') + ';';
          var item = { img: img, block: block, el: el,
                       fontScale: payload.fontScale || 1, showingOriginal: false };
          el.addEventListener('click', function(ev) {
            ev.preventDefault(); ev.stopPropagation();
            item.showingOriginal = !item.showingOriginal;
            el.textContent = item.showingOriginal ? block.original : (block.translated || block.original);
            el.style.direction = item.showingOriginal ? 'ltr' : (payload.rtl ? 'rtl' : 'ltr');
            position(item);
          });
          c.appendChild(el);
          items.push(item);
          position(item);
        });
        if (!window.__mangaListening) {
          window.__mangaListening = true;
          window.addEventListener('scroll', repositionAll, { passive: true });
          window.addEventListener('resize', repositionAll);
          // Lazy-loaded chapter pages shift layout as images arrive.
          setInterval(repositionAll, 900);
        }
      };

      window.__mangaClear = function() {
        items.forEach(function(item) { item.el.remove(); });
        items = [];
      };
    })();
    """
}
