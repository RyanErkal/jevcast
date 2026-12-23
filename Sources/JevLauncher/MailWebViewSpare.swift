import WebKit

/// One empty web view, kept from the last message for the next. Making a view starts a web
/// process, which takes longer than showing the message. Every view has the same fixed settings:
/// no scripts, and nothing stored on disk.
@MainActor
enum MailWebViewSpare {
    private static var spare: WKWebView?

    static func take() -> WKWebView {
        if let view = spare { spare = nil; return view }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        return WKWebView(frame: .zero, configuration: config)
    }

    /// Empties `view`, so the message and anything it still loads are gone, and keeps it. One is
    /// enough: the reader shows one message at a time.
    static func keep(_ view: WKWebView) {
        view.navigationDelegate = nil
        view.stopLoading()
        guard spare == nil else { return }
        view.loadHTMLString("", baseURL: nil)
        view.pageZoom = 1
        view.alphaValue = 1
        spare = view
    }
}
