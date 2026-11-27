import SwiftUI
import WebKit
import Network

/// Built-in WKWebView browser that can route through the active SSH SOCKS5 proxy
/// (`ProxyConfiguration(socksv5Proxy:)` on macOS 14+) or directly hit a `-L` local forward.
@MainActor
final class SocksBrowserModel: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var urlText = "https://api.ipify.org"
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress = 0.0
    @Published var pageTitle = ""
    @Published var loadError: String?
    @Published var useSocksProxy = true
    @Published private(set) var activeSocksPort: Int = 1088
    @Published private(set) var webViewVersion: Int = 0

    private(set) var webView: WKWebView
    private var observers: [NSKeyValueObservation] = []

    override init() {
        self.webView = SocksBrowserModel.makeWebView(socksPort: 1088, useSocksProxy: true)
        super.init()
        attachObservers()
    }

    func configure(socksPort: Int, useSocksProxy: Bool) {
        let normalizedPort = max(1024, min(65535, socksPort))
        guard normalizedPort != activeSocksPort || useSocksProxy != self.useSocksProxy else {
            return
        }
        self.activeSocksPort = normalizedPort
        self.useSocksProxy = useSocksProxy
        let currentUrl = webView.url ?? URL(string: urlText)
        observers.removeAll()
        webView.stopLoading()
        webView = SocksBrowserModel.makeWebView(socksPort: normalizedPort, useSocksProxy: useSocksProxy)
        webViewVersion += 1
        attachObservers()
        if let currentUrl {
            webView.load(URLRequest(url: currentUrl))
        }
    }

    private static func makeWebView(socksPort: Int, useSocksProxy: Bool) -> WKWebView {
        let dataStore = WKWebsiteDataStore.nonPersistent()
        if useSocksProxy, #available(macOS 14.0, *) {
            let endpoint = NWEndpoint.hostPort(
                host: "127.0.0.1",
                port: NWEndpoint.Port(integerLiteral: UInt16(socksPort & 0xffff))
            )
            let proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            dataStore.proxyConfigurations = [proxy]
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        return WKWebView(frame: .zero, configuration: config)
    }

    private func attachObservers() {
        webView.navigationDelegate = self
        observers = [
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoBack = wv.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoForward = wv.canGoForward }
            },
            webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] wv, _ in
                Task { @MainActor in self?.isLoading = wv.isLoading }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.progress = wv.estimatedProgress }
            },
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.pageTitle = wv.title ?? "" }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in
                    if let u = wv.url?.absoluteString {
                        self?.urlText = u
                    }
                }
            }
        ]
    }

    func loadURL(_ raw: String) {
        urlText = raw
        go()
    }

    func go() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var target = trimmed
        if !target.contains("://") {
            let lower = target.lowercased()
            if lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]") {
                target = "http://\(target)"
            } else if target.contains(" ") || !target.contains(".") {
                let q = target.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target
                target = "https://www.google.com/search?q=\(q)"
            } else {
                target = "https://\(target)"
            }
        }
        guard let url = URL(string: target) else {
            loadError = "Invalid URL: \(target)"
            return
        }
        loadError = nil
        urlText = url.absoluteString
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            loadError = nil
            webView.reload()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            loadError = nil
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        Task { @MainActor in
            loadError = error.localizedDescription
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        Task { @MainActor in
            loadError = error.localizedDescription
        }
    }
}

private struct MacWebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if nsView !== webView {
            // Re-hosted when SOCKS proxy config toggles
        }
    }
}

struct SocksBrowserView: View {
    @ObservedObject var vpn: VPNManager
    let socksPort: Int

    @StateObject private var model = SocksBrowserModel()
    @State private var useSocksProxy = true

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoBack)

                Button { model.goForward() } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoForward)

                Button { model.reloadOrStop() } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                }

                TextField("URL (e.g. https://api.ipify.org)", text: $model.urlText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        model.configure(socksPort: socksPort, useSocksProxy: useSocksProxy)
                        model.go()
                    }

                Button("Go") {
                    model.configure(socksPort: socksPort, useSocksProxy: useSocksProxy)
                    model.go()
                }
                .buttonStyle(.borderedProminent)

                Picker("", selection: $useSocksProxy) {
                    Text("SOCKS5 :\(String(socksPort))").tag(true)
                    Text("Direct / -L").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
                .onChange(of: useSocksProxy) { newVal in
                    model.configure(socksPort: socksPort, useSocksProxy: newVal)
                }
            }

            HStack(spacing: 8) {
                Text("Quick Check:")
                    .font(.caption)
                    .foregroundColor(.secondary)

                ForEach([
                    ("api.ipify.org", "https://api.ipify.org"),
                    ("ifconfig.me", "https://ifconfig.me"),
                    ("google.com", "https://www.google.com")
                ], id: \.0) { label, url in
                    Button(label) {
                        model.configure(socksPort: socksPort, useSocksProxy: useSocksProxy)
                        model.loadURL(url)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                if #unavailable(macOS 14.0) {
                    Text("Per-WebView SOCKS5 requires macOS 14+")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }

            if model.isLoading {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
            }

            if let loadError = model.loadError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(loadError)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(6)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(6)
            }

            if !vpn.state.isConnected && useSocksProxy {
                Text("Connect SSH first so 127.0.0.1:\(socksPort) is listening, then click Go or a Quick Check button.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // `.id(ObjectIdentifier(model.webView))` recreates the NSView if WebView config switches proxy mode.
            MacWebViewContainer(webView: model.webView)
                .id(model.webViewVersion)
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )
        }
        .onAppear {
            model.configure(socksPort: socksPort, useSocksProxy: useSocksProxy)
        }
        .onChange(of: socksPort) { newPort in
            model.configure(socksPort: newPort, useSocksProxy: useSocksProxy)
        }
    }
}
