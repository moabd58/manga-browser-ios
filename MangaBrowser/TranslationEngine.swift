import Foundation
import UIKit
import Vision

/// One block of recognised speech, in normalised image coordinates
/// (origin at the top-left, values in 0...1).
struct SpeechBlock: Codable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var original: String
    var translated: String
}

enum MangaError: LocalizedError {
    case badImage
    case translationFailed
    case museFailed(String)

    var errorDescription: String? {
        switch self {
        case .badImage: return "تعذّرت قراءة الصورة"
        case .translationFailed: return "تعذّر الاتصال بخدمة الترجمة"
        case .museFailed(let message): return message
        }
    }
}

enum TranslationEngine {

    // MARK: - OCR (on device, Apple Vision)

    /// Recognise text in a manga page image and group nearby lines into
    /// speech-bubble sized blocks. `source` is "auto", "ja", "en", "ko" or "zh".
    static func recogniseBlocks(in image: UIImage, source: String) async throws -> [SpeechBlock] {
        guard let cgImage = downscaledCGImage(from: image) else { throw MangaError.badImage }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        switch source {
        case "ja": request.recognitionLanguages = ["ja-JP", "en-US"]
        case "ko": request.recognitionLanguages = ["ko-KR", "en-US"]
        case "zh": request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        case "en": request.recognitionLanguages = ["en-US"]
        default:
            request.recognitionLanguages = ["ja-JP", "ko-KR", "zh-Hans", "zh-Hant", "en-US"]
            request.automaticLanguageDetection = true
        }

        let observations: [VNRecognizedTextObservation] = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
                do {
                    try handler.perform([request])
                    continuation.resume(returning: request.results ?? [])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        struct Line {
            var rect: CGRect          // normalised, top-left origin
            var text: String
        }

        var lines: [Line] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence > 0.25 else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isUsefulText(text) else { continue }
            let box = observation.boundingBox   // Vision: bottom-left origin
            let rect = CGRect(x: box.origin.x,
                              y: 1 - box.origin.y - box.height,
                              width: box.width,
                              height: box.height)
            lines.append(Line(rect: rect, text: text))
        }

        // Cluster lines that sit close together: they usually belong to the
        // same speech bubble, and translating them together reads far better
        // than translating line by line.
        var clusters: [[Line]] = []
        for line in lines.sorted(by: { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }) {
            if let index = clusters.firstIndex(where: { cluster in
                cluster.contains { other in
                    let expanded = other.rect.insetBy(dx: -0.02, dy: -0.025)
                    return expanded.intersects(line.rect)
                }
            }) {
                clusters[index].append(line)
            } else {
                clusters.append([line])
            }
        }

        return clusters.map { cluster in
            let union = cluster.map(\.rect).reduce(CGRect.null) { $0.union($1) }
            // Vertical Japanese columns read right-to-left; everything else
            // reads top-to-bottom.
            let vertical = cluster.filter { $0.rect.height > $0.rect.width * 1.6 }.count * 2 > cluster.count
            let ordered = vertical
                ? cluster.sorted { ($1.rect.minX, $0.rect.minY) < ($0.rect.minX, $1.rect.minY) }
                : cluster.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
            let joined = ordered.map(\.text).joined(separator: " ")
            return SpeechBlock(x: Double(union.minX), y: Double(union.minY),
                               w: Double(union.width), h: Double(union.height),
                               original: joined, translated: "")
        }
    }

    private static func isUsefulText(_ text: String) -> Bool {
        guard text.count >= 1 else { return false }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return false }
        let lower = text.lowercased()
        if lower.contains("http") || lower.contains("www.") { return false }
        return true
    }

    private static func downscaledCGImage(from image: UIImage) -> CGImage? {
        let maxDimension: CGFloat = 2600
        let size = image.size
        guard max(size.width, size.height) > maxDimension else { return image.cgImage }
        let scale = maxDimension / max(size.width, size.height)
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.cgImage
    }

    // MARK: - Language detection

    static func detectLanguage(of text: String, fallback: String) -> String {
        if fallback != "auto" { return fallback }
        var kana = 0, hangul = 0, han = 0, latin = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF: kana += 1          // hiragana / katakana
            case 0xAC00...0xD7AF, 0x1100...0x11FF: hangul += 1        // Korean
            case 0x4E00...0x9FFF: han += 1                             // CJK ideographs
            case 0x0041...0x005A, 0x0061...0x007A: latin += 1
            default: break
            }
        }
        if kana > 0 { return "ja" }
        if hangul > 0 && hangul >= han { return "ko" }
        if han > 0 && latin == 0 { return "zh" }
        if han > latin { return "ja" }   // kanji-heavy Japanese without kana in this bubble
        return "en"
    }

    // MARK: - Translation via Muse (Meta Model API)

    /// Send the page image plus the OCR'd bubbles to a Muse model and get
    /// back natural, context-aware translations, one per bubble, in order.
    /// The image lets Muse correct OCR mistakes and use who-is-speaking
    /// context; the OCR boxes decide where each translation is painted.
    static func translateWithMuse(blocks: [SpeechBlock], image: UIImage,
                                  source: String, target: String,
                                  apiKey: String, model: String) async throws -> [SpeechBlock] {
        let targetName = target == "ar" ? "Arabic" : "English"
        let sourceName: String
        switch source {
        case "ja": sourceName = "Japanese"
        case "ko": sourceName = "Korean"
        case "zh": sourceName = "Chinese"
        case "en": sourceName = "English"
        default: sourceName = "the original language (Japanese, Korean, Chinese or English)"
        }

        let numbered = blocks.enumerated()
            .map { "\($0.offset + 1). \($0.element.original)" }
            .joined(separator: "\n")

        let developerPrompt = """
        You are an expert manga translator. You receive one manga page image and \
        a numbered list of speech bubbles extracted from it by OCR, in reading order. \
        Translate every bubble into natural, fluent \(targetName) as spoken dialogue, \
        using the image for context: who is speaking, tone, and to fix OCR errors. \
        Keep character names as they are. Translate sound effects briefly. \
        Keep each translation short enough to fit a speech bubble. \
        Reply with ONLY a JSON array of strings: exactly \(blocks.count) items, \
        item i is the translation of bubble i. No explanations, no markdown.
        """
        let userPrompt = """
        Translate these \(blocks.count) bubbles from \(sourceName) into \(targetName):

        \(numbered)
        """

        var userContent: [[String: Any]] = [["type": "text", "text": userPrompt]]
        if let dataURL = jpegDataURL(from: image) {
            userContent.append(["type": "image_url", "image_url": ["url": dataURL]])
        }

        let body: [String: Any] = [
            "model": model,
            "reasoning_effort": "minimal",
            "max_completion_tokens": 3000,
            "messages": [
                ["role": "developer", "content": developerPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        guard let url = URL(string: "https://api.meta.ai/v1/chat/completions") else {
            throw MangaError.translationFailed
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw MangaError.museFailed(museErrorMessage(status: status, data: data))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              let translations = parseTranslationArray(content),
              translations.count == blocks.count else {
            throw MangaError.museFailed("رد Muse ما كان بصيغة مفهومة — جرّب مرة ثانية")
        }

        var result = blocks
        for index in result.indices {
            let translated = translations[index].trimmingCharacters(in: .whitespacesAndNewlines)
            result[index].translated = translated.isEmpty ? blocks[index].original : translated
        }
        return result
    }

    private static func museErrorMessage(status: Int, data: Data) -> String {
        switch status {
        case 401, 403:
            return "مفتاح Muse API مرفوض — تأكد من المفتاح ومن تفعيل الفوترة في dev.meta.ai"
        case 429:
            return "وصلت لحد طلبات Muse API — انتظر شوي وجرّب"
        default:
            var detail = ""
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = json["error"] as? [String: Any],
               let message = error["message"] as? String {
                detail = ": \(String(message.prefix(140)))"
            }
            return "خطأ من Muse API (\(status))\(detail)"
        }
    }

    private static func parseTranslationArray(_ content: String) -> [String]? {
        guard let start = content.firstIndex(of: "["),
              let end = content.lastIndex(of: "]"), start < end else { return nil }
        let slice = String(content[start...end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    private static func jpegDataURL(from image: UIImage) -> String? {
        let maxDimension: CGFloat = 1400
        var resized = image
        if max(image.size.width, image.size.height) > maxDimension {
            let scale = maxDimension / max(image.size.width, image.size.height)
            let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            resized = UIGraphicsImageRenderer(size: newSize).image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        }
        guard let data = resized.jpegData(compressionQuality: 0.72) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    // MARK: - Free translation (fallback)

    /// Translate every block, grouping by detected language and batching
    /// requests so a whole page needs only a call or two.
    static func translate(blocks: [SpeechBlock], source: String, target: String) async -> [SpeechBlock] {
        var result = blocks
        var byLanguage: [String: [Int]] = [:]
        for (index, block) in blocks.enumerated() {
            let language = detectLanguage(of: block.original, fallback: source)
            if language == target {
                result[index].translated = block.original
            } else {
                byLanguage[language, default: []].append(index)
            }
        }

        for (language, indices) in byLanguage {
            let texts = indices.map { blocks[$0].original }
            let translated = await translateBatch(texts, from: language, to: target)
            for (offset, index) in indices.enumerated() {
                result[index].translated = offset < translated.count ? translated[offset] : blocks[index].original
            }
        }
        return result
    }

    private static func translateBatch(_ texts: [String], from source: String, to target: String) async -> [String] {
        let separator = "\n@@@\n"
        var output: [String] = []
        var chunk: [String] = []
        var chunkLength = 0

        func flush() async {
            guard !chunk.isEmpty else { return }
            let joined = chunk.joined(separator: separator)
            if let translated = await translateText(joined, from: source, to: target) {
                let parts = translated.components(separatedBy: "@@@")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                if parts.count == chunk.count {
                    output.append(contentsOf: parts)
                    chunk = []
                    chunkLength = 0
                    return
                }
            }
            // Batching failed or the separator was mangled: go one by one.
            for text in chunk {
                let single = await translateText(text, from: source, to: target)
                output.append(single ?? text)
            }
            chunk = []
            chunkLength = 0
        }

        for text in texts {
            if chunkLength + text.count > 800, !chunk.isEmpty { await flush() }
            chunk.append(text)
            chunkLength += text.count + separator.count
        }
        await flush()
        return output
    }

    /// Google Translate's public web endpoint first (best quality for manga
    /// dialogue), MyMemory as a fallback. Only the recognised text is sent.
    private static func translateText(_ text: String, from source: String, to target: String) async -> String? {
        if let google = await googleTranslate(text, from: source, to: target), !google.isEmpty {
            return google
        }
        return await myMemoryTranslate(text, from: source, to: target)
    }

    private static func googleTranslate(_ text: String, from source: String, to target: String) async -> String? {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: source),
            URLQueryItem(name: "tl", value: target),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = json.first as? [Any] else { return nil }
        var translated = ""
        for segment in segments {
            if let parts = segment as? [Any], let piece = parts.first as? String {
                translated += piece
            }
        }
        return translated.isEmpty ? nil : translated
    }

    private static func myMemoryTranslate(_ text: String, from source: String, to target: String) async -> String? {
        // MyMemory caps each query at 500 characters.
        let query = String(text.prefix(480))
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "langpair", value: "\(source)|\(target)")
        ]
        guard let url = components?.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseData = json["responseData"] as? [String: Any],
              let translated = responseData["translatedText"] as? String,
              !translated.isEmpty else { return nil }
        return translated
    }
}
