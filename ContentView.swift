import Security
import SwiftUI
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = BrowserModel()
    @State private var showSettings = false
    @State private var showBookmarks = false
    @FocusState private var addressFocused: Bool

    @AppStorage("manga.sourceLanguage") private var sourceLanguage = "auto"
    @AppStorage("manga.targetLanguage") private var targetLanguage = "ar"
    @AppStorage("manga.fontScale") private var fontScale = 1.0
    @AppStorage("manga.autoTranslate") private var autoTranslate = false
    @AppStorage("manga.engine") private var engine = "muse"
    @AppStorage("manga.museModel") private var museModel = "muse-spark-1.3"
    @AppStorage("manga.fallbackToFree") private var fallbackToFree = true
    @State private var museAPIKey = Keychain.load()

    var body: some View {
        VStack(spacing: 0) {
            if model.isLoading && !model.showHome {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
            }

            ZStack {
                WebViewContainer(webView: model.webView)
                    .opacity(model.showHome ? 0 : 1)
                if model.showHome {
                    homeView
                }
            }

            if let status = model.statusMessage {
                Text(status)
                    .font(.footnote.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity)
                    .background(Color.accentColor.opacity(0.14))
            }

            toolbar
        }
        .onAppear { syncSettings() }
        .onChange(of: sourceLanguage) { _ in syncSettings() }
        .onChange(of: targetLanguage) { _ in syncSettings() }
        .onChange(of: fontScale) { _ in syncSettings() }
        .onChange(of: autoTranslate) { _ in syncSettings() }
        .onChange(of: engine) { _ in syncSettings() }
        .onChange(of: museModel) { _ in syncSettings() }
        .onChange(of: fallbackToFree) { _ in syncSettings() }
        .onChange(of: museAPIKey) { newValue in
            Keychain.save(newValue)
            syncSettings()
        }
        .sheet(isPresented: $showSettings) { settingsView }
        .sheet(isPresented: $showBookmarks) { bookmarksView }
    }

    private func syncSettings() {
        model.sourceLanguage = sourceLanguage
        model.targetLanguage = targetLanguage
        model.fontScale = fontScale
        model.autoTranslate = autoTranslate
        model.engine = engine
        model.museModel = museModel
        model.museAPIKey = museAPIKey
        model.fallbackToFree = fallbackToFree
    }

    // MARK: - Home

    private var homeView: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 40)
                Image(systemName: "character.book.closed.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.tint)
                Text("متصفح المانقا")
                    .font(.largeTitle.bold())
                Text("افتح أي موقع مانقا، واضغط زر الترجمة،\nوبيترجم كلام الصور ويعرضه فوق الفقاعات بالعربي.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)

                HStack {
                    TextField("ابحث أو اكتب رابط موقع…", text: $model.addressText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { model.load(input: model.addressText) }
                    Button {
                        model.load(input: model.addressText)
                    } label: {
                        Image(systemName: "arrow.left.circle.fill")
                            .font(.title2)
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(alignment: .leading, spacing: 10) {
                    Label("يقرأ الياباني والإنجليزي والكوري والصيني من الصور نفسها", systemImage: "text.viewfinder")
                    Label("الترجمة تظهر فوق فقاعة الكلام، واضغطها لعرض الأصل", systemImage: "bubble.left.and.text.bubble.right")
                    Label("فعّل الترجمة التلقائية من الإعدادات وبيترجم أثناء التمرير", systemImage: "wand.and.stars")
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

                if !model.bookmarks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("المفضلة").font(.headline)
                        ForEach(model.bookmarks.prefix(6)) { bookmark in
                            Button {
                                model.load(input: bookmark.url)
                            } label: {
                                HStack {
                                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                                    Text(bookmark.title).lineLimit(1)
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 30)
            }
            .padding(.horizontal, 24)
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { model.webView.goBack() } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoBack || model.showHome)

                Button { model.webView.goForward() } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoForward || model.showHome)

                TextField("ابحث أو اكتب رابطًا", text: $model.addressText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .environment(\.layoutDirection, .leftToRight)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .onSubmit { model.load(input: model.addressText) }

                if model.isLoading && !model.showHome {
                    Button { model.webView.stopLoading() } label: {
                        Image(systemName: "xmark")
                    }
                } else {
                    Button { model.webView.reload() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.showHome)
                }
            }

            HStack(spacing: 14) {
                Button { model.goHome() } label: {
                    Label("الرئيسية", systemImage: "house")
                }

                Button {
                    Task { await model.translateVisibleImages() }
                } label: {
                    if model.isTranslating {
                        HStack(spacing: 6) {
                            ProgressView()
                            Text("يترجم…")
                        }
                    } else {
                        Label("ترجم الصور", systemImage: "character.bubble")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.showHome || model.isTranslating)

                Button { model.toggleBookmark() } label: {
                    Image(systemName: model.isBookmarked ? "star.fill" : "star")
                        .foregroundStyle(model.isBookmarked ? .yellow : .primary)
                }
                .disabled(model.showHome)

                Button { showBookmarks = true } label: {
                    Image(systemName: "bookmark")
                }

                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: - Settings

    private var settingsView: some View {
        NavigationView {
            Form {
                Section {
                    Picker("محرك الترجمة", selection: $engine) {
                        Text("Muse (ذكاء اصطناعي)").tag("muse")
                        Text("مجاني سريع").tag("free")
                    }
                    if engine == "muse" {
                        Picker("نموذج Muse", selection: $museModel) {
                            Text("Muse Spark 1.3 — الأرخص").tag("muse-spark-1.3")
                            Text("Muse Wonder 1.0 — الأقوى").tag("muse-wonder-1.0")
                        }
                        SecureField("مفتاح Meta Model API", text: $museAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .environment(\.layoutDirection, .leftToRight)
                        Link("أنشئ مفتاحك من dev.meta.ai",
                             destination: URL(string: "https://dev.meta.ai")!)
                        Toggle("الرجوع للمجاني إذا فشل Muse", isOn: $fallbackToFree)
                    }
                } header: {
                    Text("الترجمة عبر Muse")
                } footer: {
                    Text("مع Muse تُرسل صورة الصفحة والنص المستخرج إلى Meta Model API فيترجم بفهم للسياق ومن المتكلم. يحتاج مفتاح API مع فوترة مفعّلة (اشتراك Muse وحده ما يكفي)، والتكلفة تقريبًا أجزاء من السنت للصفحة مع Spark. المفتاح يُحفظ في Keychain على جهازك فقط.")
                }

                Section("لغة المانقا") {
                    Picker("اللغة الأصلية", selection: $sourceLanguage) {
                        Text("تلقائي").tag("auto")
                        Text("ياباني").tag("ja")
                        Text("إنجليزي").tag("en")
                        Text("كوري").tag("ko")
                        Text("صيني").tag("zh")
                    }
                    Picker("الترجمة إلى", selection: $targetLanguage) {
                        Text("العربية").tag("ar")
                        Text("الإنجليزية").tag("en")
                    }
                }

                Section("العرض") {
                    VStack(alignment: .leading) {
                        Text("حجم خط الترجمة")
                        Slider(value: $fontScale, in: 0.7...1.6, step: 0.05)
                    }
                    Toggle("ترجمة تلقائية أثناء التمرير", isOn: $autoTranslate)
                    Toggle("وضع سطح المكتب", isOn: Binding(
                        get: { model.desktopMode },
                        set: { _ in model.toggleDesktopMode() }
                    ))
                }

                Section {
                    Button("إزالة الترجمات من الصفحة الحالية", role: .destructive) {
                        model.clearOverlays()
                        showSettings = false
                    }
                } footer: {
                    Text("قراءة النص من الصور تتم على جهازك. الترجمة تحتاج اتصالًا بالإنترنت: مع Muse تُرسل الصورة والنص إلى Meta، ومع المجاني يُرسل النص فقط.")
                }
            }
            .navigationTitle("الإعدادات")
            .toolbar {
                Button("تم") { showSettings = false }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    // MARK: - Bookmarks

    private var bookmarksView: some View {
        NavigationView {
            List {
                if model.bookmarks.isEmpty {
                    Text("ما عندك مواقع محفوظة بعد. افتح موقعًا واضغط النجمة.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.bookmarks) { bookmark in
                    Button {
                        showBookmarks = false
                        model.load(input: bookmark.url)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bookmark.title).lineLimit(1)
                            Text(bookmark.url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                    }
                }
                .onDelete { offsets in
                    let removed = offsets.map { model.bookmarks[$0] }
                    for bookmark in removed {
                        model.bookmarks.removeAll { $0.url == bookmark.url }
                    }
                    if let data = try? JSONEncoder().encode(model.bookmarks) {
                        UserDefaults.standard.set(data, forKey: "manga.bookmarks")
                    }
                }
            }
            .navigationTitle("المفضلة")
            .toolbar {
                Button("تم") { showBookmarks = false }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }
}

/// Minimal Keychain storage for the Meta Model API key.
enum Keychain {
    private static let service = "com.moabd58.mangabrowser"
    private static let account = "meta-model-api-key"

    static func save(_ value: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return "" }
        return value
    }
}
