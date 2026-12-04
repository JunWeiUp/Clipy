import AppKit
import PDFKit
import SwiftUI
import WebKit

struct PDFFilePreviewRepresentable: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.backgroundColor = .textBackgroundColor
        context.coordinator.load(url: url, into: pdfView)
        return pdfView
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        context.coordinator.load(url: url, into: pdfView)
    }

    final class Coordinator {
        private var loadedPath: String?

        func load(url: URL, into pdfView: PDFView) {
            guard loadedPath != url.path else { return }
            loadedPath = url.path
            pdfView.document = PDFDocument(url: url)
        }
    }
}

struct PDFDataPreviewRepresentable: NSViewRepresentable {
    let key: String
    let data: Data

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.backgroundColor = .textBackgroundColor
        context.coordinator.load(key: key, data: data, into: pdfView)
        return pdfView
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        context.coordinator.load(key: key, data: data, into: pdfView)
    }

    final class Coordinator {
        private var loadedKey: String?

        func load(key: String, data: Data, into pdfView: PDFView) {
            guard loadedKey != key else { return }
            loadedKey = key
            pdfView.document = PDFDocument(data: data)
        }
    }
}

/// Hardens HTML history/file previews against untrusted clipboard/LAN content:
/// disables JavaScript, uses an ephemeral non-persistent data store, blocks all
/// network/external navigations, and injects a strict Content-Security-Policy.
enum HTMLPreviewSecurity {
    static let cspMeta = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:;\">"

    static func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        return configuration
    }

    static func wrapWithCSP(_ html: String) -> String {
        if let range = html.range(of: "<head>", options: .caseInsensitive) {
            var copy = html
            copy.insert(contentsOf: cspMeta, at: range.upperBound)
            return copy
        }
        return "<!doctype html><html><head>\(cspMeta)</head><body>\(html)</body></html>"
    }

    final class NavigationDelegate: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Allow only the initial `loadHTMLString(..., baseURL: nil)` (`about:blank`).
            if navigationAction.navigationType == .other,
               navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}

struct HTMLPreviewRepresentable: NSViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: HTMLPreviewSecurity.makeConfiguration())
        webView.navigationDelegate = context.coordinator.navigationDelegate
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.load(html: html, into: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.load(html: html, into: webView)
    }

    final class Coordinator {
        let navigationDelegate = HTMLPreviewSecurity.NavigationDelegate()
        private var loadedHTML: String?

        func load(html: String, into webView: WKWebView) {
            guard loadedHTML != html else { return }
            loadedHTML = html
            webView.loadHTMLString(HTMLPreviewSecurity.wrapWithCSP(html), baseURL: nil)
        }
    }
}

struct HTMLFilePreviewRepresentable: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: HTMLPreviewSecurity.makeConfiguration())
        webView.navigationDelegate = context.coordinator.navigationDelegate
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.load(url: url, into: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.load(url: url, into: webView)
    }

    final class Coordinator {
        let navigationDelegate = HTMLPreviewSecurity.NavigationDelegate()
        private var loadedPath: String?

        func load(url: URL, into webView: WKWebView) {
            guard loadedPath != url.path else { return }
            loadedPath = url.path
            // Never grant WebKit `allowingReadAccessTo:` on parent directories (e.g. ~/Downloads/Clipy).
            // Read bounded bytes locally and render sandboxed with `baseURL: nil` + strict CSP.
            let html = HistoryPreviewSupport.readTextFile(at: url)?.content ?? ""
            webView.loadHTMLString(HTMLPreviewSecurity.wrapWithCSP(html), baseURL: nil)
        }
    }
}

struct PlainTextPreviewRepresentable: NSViewRepresentable {
    let text: String
    var highlight: String = ""

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        configure(textView)
        textView.string = text
        applyHighlight(to: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        applyHighlight(to: textView)
    }

    /// Marks search hits like the V3 `<mark>` (bounded to the first 500 hits).
    private func applyHighlight(to textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.backgroundColor, range: whole)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        storage.addAttribute(.paragraphStyle, value: paragraph, range: whole)
        let source = storage.string as NSString
        var hits = 0
        let markColor = NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 0.35)
        for term in highlight.split(whereSeparator: \.isWhitespace).map(String.init) where !term.isEmpty {
            var searchRange = whole
            while hits < 500 {
                let found = source.range(of: term, options: .caseInsensitive, range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                storage.addAttribute(.backgroundColor, value: markColor, range: found)
                hits += 1
                let next = found.location + found.length
                searchRange = NSRange(location: next, length: whole.length - next)
            }
        }
        storage.endEditing()
    }

    private func configure(_ textView: NSTextView) {
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: AppFont.bodySize, weight: .regular)
        textView.textColor = .textColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 21, height: 20)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textView.defaultParagraphStyle = paragraph
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
    }
}

struct AsyncTextFilePreviewView: View {
    let url: URL
    let kind: HistoryPreviewSupport.FileKind

    @State private var loaded: HistoryPreviewSupport.TextPreviewPayload?
    @State private var isLoading = true

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loaded {
                TextPreviewPanel(payload: loaded)
            } else {
                EmptyStateView(message: L10n.t(.historyPreviewLoadFailed))
            }
        }
        .task(id: url) {
            isLoading = true
            loaded = nil
            let result = await HistoryPreviewSupport.loadTextPreview(from: url, kind: kind)
            loaded = result
            isLoading = false
        }
    }
}

struct TextPreviewPanel: View {
    let payload: HistoryPreviewSupport.TextPreviewPayload
    /// Search text to mark in the preview (case-insensitive, whitespace-split terms).
    var highlight: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            if payload.truncated {
                Text(L10n.t(.historyPreviewTruncated))
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 26)
                    .padding(.top, 14)
            }
            PlainTextPreviewRepresentable(text: payload.displayText, highlight: highlight)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

enum HistoryPreviewSupport {
    enum FileKind {
        case image
        case pdf
        case html
        case json
        case markdown
        case plainText
        case other
    }

    struct TextPreviewPayload {
        let displayText: String
        let truncated: Bool
        let kind: FileKind
    }

    private static let jsonExtensions: Set<String> = ["json", "jsonc"]
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdx"]
    private static let plainTextExtensions: Set<String> = [
        "txt", "text", "log", "csv", "tsv", "xml", "yaml", "yml",
        "swift", "py", "js", "ts", "jsx", "tsx", "rb", "go", "rs", "java",
        "kt", "kts", "c", "cc", "cpp", "h", "hpp", "m", "mm", "sh", "bash", "zsh",
        "sql", "ini", "cfg", "conf", "env", "toml", "properties", "plist", "css", "scss",
    ]

    static let maxTextPreviewBytes = 128_000
    static let swiftUITextThreshold = 8_000

    static func fileKind(for url: URL) -> FileKind {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "heic", "svg", "ico":
            return .image
        case "pdf":
            return .pdf
        case "html", "htm":
            return .html
        default:
            break
        }
        if jsonExtensions.contains(ext) { return .json }
        if markdownExtensions.contains(ext) { return .markdown }
        if plainTextExtensions.contains(ext) { return .plainText }
        return .other
    }

    /// Slices `data` up to `maxBytes` without splitting a trailing multi-byte UTF-8 sequence,
    /// preventing valid UTF-8 (e.g. CJK) from failing strict UTF-8 decode and falling back to mojibake.
    static func utf8SafePrefix(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes, maxBytes > 0 else { return data }
        var end = maxBytes
        // Walk back past trailing continuation bytes (10xxxxxx) to find the lead byte.
        var back = 0
        while end > 0 && back < 4 && (data[data.index(data.startIndex, offsetBy: end - 1)] & 0xC0) == 0x80 {
            end -= 1
            back += 1
        }
        if end > 0 {
            let lead = data[data.index(data.startIndex, offsetBy: end - 1)]
            let expectedLen: Int
            if (lead & 0x80) == 0 { expectedLen = 1 }
            else if (lead & 0xE0) == 0xC0 { expectedLen = 2 }
            else if (lead & 0xF0) == 0xE0 { expectedLen = 3 }
            else if (lead & 0xF8) == 0xF0 { expectedLen = 4 }
            else { expectedLen = 1 }
            let available = maxBytes - (end - 1)
            if available < expectedLen {
                end -= 1
            } else {
                end = maxBytes
            }
        }
        return Data(data.prefix(end))
    }

    static func textString(from data: Data) -> String? {
        if let string = String(data: data, encoding: .utf8) { return string }
        if let string = String(data: data, encoding: .utf16) { return string }
        return String(data: data, encoding: .isoLatin1)
    }

    static func htmlString(from data: Data) -> String? {
        textString(from: data)
    }

    static func readTextFile(at url: URL) -> (content: String, truncated: Bool)? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
        let truncated = data.count > maxTextPreviewBytes
        let slice = truncated ? utf8SafePrefix(data, maxBytes: maxTextPreviewBytes) : data
        guard let content = textString(from: slice) else { return nil }
        return (content, truncated)
    }

    static func loadTextPreview(from url: URL, kind: FileKind) async -> TextPreviewPayload? {
        await Task.detached(priority: .userInitiated) {
            guard let loaded = readTextFile(at: url) else { return nil }
            var resolvedKind = kind == .other ? fileKind(for: url) : kind
            if resolvedKind == .plainText, looksLikeJSON(loaded.content) {
                resolvedKind = .json
            }
            let display = displayText(for: loaded.content, kind: resolvedKind)
            return TextPreviewPayload(displayText: display, truncated: loaded.truncated, kind: resolvedKind)
        }.value
    }

    static func textPreviewPayload(for text: String, kind: FileKind) -> TextPreviewPayload {
        let truncated = text.utf8.count > maxTextPreviewBytes
        let content: String
        if truncated, let data = text.data(using: .utf8) {
            let slice = utf8SafePrefix(data, maxBytes: maxTextPreviewBytes)
            content = textString(from: slice) ?? String(text.prefix(swiftUITextThreshold))
        } else {
            content = text
        }
        return TextPreviewPayload(
            displayText: displayText(for: content, kind: kind),
            truncated: truncated,
            kind: kind
        )
    }

    static func displayText(for content: String, kind: FileKind) -> String {
        switch kind {
        case .json:
            return formatJSON(content) ?? content
        default:
            return content
        }
    }

    static func resolvedTextKind(for text: String) -> FileKind {
        if looksLikeHTML(text) { return .html }
        if looksLikeJSON(text) { return .json }
        return .plainText
    }

    static func formatJSON(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let result = String(data: formatted, encoding: .utf8) else {
            return nil
        }
        return result
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return false }
        guard let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) != nil else {
            return false
        }
        return true
    }

    static func isLikelyPlainTextFile(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              !data.isEmpty else { return false }
        let sample = utf8SafePrefix(data, maxBytes: 4096)
        guard let text = textString(from: sample) else { return false }
        let nonPrintable = text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: return false
            case 0x20...0x7E, 0x80...: return false
            default: return true
            }
        }
        return Double(nonPrintable.count) / Double(max(text.count, 1)) < 0.05
    }

    static func looksLikeHTML(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html") {
            return true
        }
        return trimmed.contains("<") && trimmed.contains(">") && trimmed.contains("</")
    }

    static func usesEmbeddedScroller(for item: HistoryItem) -> Bool {
        switch item {
        case .pdf, .html:
            return true
        case .text:
            return true
        case .files(let urls):
            guard urls.count == 1 else { return false }
            switch fileKind(for: urls[0]) {
            case .pdf, .html, .json, .markdown, .plainText:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }
}
