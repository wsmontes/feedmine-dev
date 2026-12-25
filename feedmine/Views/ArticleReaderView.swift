import SwiftUI
import WebKit

struct ArticleReaderView: View {
    let item: FeedItem
    @Environment(\.dismiss) private var dismiss
    @Environment(FeedLoader.self) private var loader
    @State private var didFail = false

    private var address: URL? { loader.page(for: item)?.url ?? URL(string: item.url) }

    var body: some View {
        NavigationStack {
            page
                .navigationTitle(item.sourceTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            let impact = UIImpactFeedbackGenerator(style: .light)
                            impact.impactOccurred()
                            dismiss()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.quiet)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if let url = address {
                            Link(destination: url) {
                                Image(systemName: "safari")
                                    .font(.title3)
                            }
                        }
                    }
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MiniPlayerBar()
                .background(.ultraThinMaterial)
        }
    }

    @ViewBuilder
    private var page: some View {
        if didFail {
            ContentUnavailableView {
                Label("Couldn’t load this page", systemImage: "wifi.exclamationmark")
            } actions: {
                // A new web view, so a new load.
                Button("Retry") { didFail = false }
                    .buttonStyle(.borderedProminent)
                    .tint(CircadianEngine.shared.fill)
                if let url = address {
                    Link("Open in Browser", destination: url)
                }
            }
            .accessibilityIdentifier("reader-failed")
        } else {
            ArticleWebView(url: address, onFailure: { didFail = true })
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

struct ArticleWebView: UIViewRepresentable {
    let url: URL?
    /// The page never came: without this the reader looks at an empty screen.
    var onFailure: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.onFailure = onFailure
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = prefs

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.navigationDelegate = context.coordinator

        // Thin progress bar at top of web content
        let progressView = UIProgressView(progressViewStyle: .bar)
        progressView.tintColor = .systemBlue
        progressView.translatesAutoresizingMaskIntoConstraints = false
        webView.addSubview(progressView)
        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: webView.topAnchor),
            progressView.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 2)
        ])
        context.coordinator.progressView = progressView

        // Observe loading progress
        context.coordinator.progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { webView, _ in
            let progress = Float(webView.estimatedProgress)
            context.coordinator.progressView?.progress = progress
            context.coordinator.progressView?.isHidden = progress >= 1.0
        }

        if let url {
            context.coordinator.requestedURL = url
            webView.load(URLRequest(url: url))
        } else {
            // No address. Said once the view exists: a view may not change its owner while it is being made.
            context.coordinator.report(succeeded: false)
            Task { @MainActor in onFailure() }
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Reload only when the *input* changed (e.g. reused for different article, #46). Comparing
        // `webView.url` against it restarted the article after a redirect or an in-page navigation:
        // the browser's current URL is the result of a load, never the input the representable was
        // given, so any environment-driven `updateUIView` sent the reader back to the original URL.
        guard context.coordinator.requestedURL != url else { return }
        context.coordinator.requestedURL = url
        if let url {
            webView.load(URLRequest(url: url))
        }
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        var progressView: UIProgressView?
        var progressObservation: NSKeyValueObservation?
        /// The URL this representable was last asked to load. It is the only input allowed to restart a
        /// load; the web view's own current URL is not an input.
        var requestedURL: URL?
        private var hasReported = false
        private var hasContent = false
        /// The page never came, and nothing is on screen.
        var onFailure: () -> Void = {}

        /// Once per opening: later navigations are the reader's own.
        func report(succeeded: Bool) {
            guard !hasReported else { return }
            hasReported = true
            FeedHealth.shared.opened(.page, succeeded: succeeded)
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse
        ) async -> WKNavigationResponsePolicy {
            if navigationResponse.isForMainFrame,
               let status = (navigationResponse.response as? HTTPURLResponse)?.statusCode, status >= 400 {
                report(succeeded: false)
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { hasContent = true }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            report(succeeded: true)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard (error as? URLError)?.code != .cancelled else { return }
            report(succeeded: false)
            // A link that fails leaves the reader on the page they were on.
            if !hasContent { onFailure() }
        }

        deinit {
            progressObservation?.invalidate()
        }
    }
}
