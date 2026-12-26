import SwiftUI
import WebKit

/// Интерактивный запасной вариант для индексаторов, чью проверку headless-движок
/// не может пройти. Страница загружается в WKWebView с непостоянным хранилищем
/// данных; cookies остаются в памяти и передаются решателю на loopback только когда
/// пользователь подтверждает.
struct ManualChallengeView: View {
    @Bindable var model: AppModel

    @State private var urlText = ""
    @State private var targetURL: URL?
    @State private var loadToken = 0
    @State private var webView: WKWebView?
    @State private var cookies: [SolverCookie] = []
    @State private var userAgent = ""
    @State private var isLoading = false
    @State private var isSubmitting = false
    @State private var statusText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            HStack(spacing: 8) {
                TextField(model.localization[.manualURL], text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(load)
                Button(model.localization[.manualLoad], action: load)
                    .keyboardShortcut(.defaultAction)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.quaternary.opacity(0.4))
                if targetURL == nil {
                    VStack(spacing: 8) {
                        Image(systemName: "globe")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(model.localization[.manualIntro])
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                    }
                } else {
                    SolverWebView(
                        url: targetURL,
                        loadToken: loadToken,
                        onReady: { webView = $0 },
                        onFinish: {
                            statusText = model.localization[.manualSolved]
                            Task { await refreshCookies() }
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    if isLoading {
                        ProgressView()
                            .padding(20)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .frame(minHeight: 320)

            footer
        }
        .padding(20)
        .frame(width: 760, height: 620)
        .task {
            if urlText.isEmpty {
                urlText = model.manualChallengeURL
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.localization[.manualTitle]).font(.headline)
            Text(model.localization[.manualIntro])
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !statusText.isEmpty {
                Image(systemName: cookies.isEmpty ? "hourglass" : "checkmark.seal.fill")
                    .foregroundStyle(cookies.isEmpty ? .orange : .green)
                Text(
                    cookies.isEmpty
                        ? model.localization[.manualWaiting]
                        : model.localization.format(.manualCookieCount, cookies.count)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.localization[.actionClose]) {
                model.showManualChallenge = false
            }
            Button(model.localization[.actionRefresh]) {
                Task { await refreshCookies() }
            }
            .disabled(webView == nil)
            Button(model.localization[.manualSubmit]) {
                Task { await submit() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(webView == nil || targetURL == nil || isSubmitting)
            if isSubmitting {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func load() {
        guard let url = normalizedURL() else { return }
        targetURL = url
        loadToken += 1
        cookies = []
        statusText = model.localization[.manualWaiting]
        isLoading = true
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            isLoading = false
        }
    }

    private func normalizedURL() -> URL? {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        if let url = URL(string: "https://" + trimmed) {
            return url
        }
        return nil
    }

    @MainActor
    private func refreshCookies() async {
        guard let webView else { return }
        let all = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        cookies = all
            .filter { !$0.name.isEmpty && !$0.domain.isEmpty }
            .map { cookie in
                SolverCookie(
                    name: cookie.name,
                    value: cookie.value,
                    domain: cookie.domain,
                    path: cookie.path.isEmpty ? "/" : cookie.path,
                    expires: cookie.expiresDate?.timeIntervalSince1970,
                    httpOnly: cookie.isHTTPOnly,
                    secure: cookie.isSecure,
                    sameSite: nil
                )
            }
        if let value = try? await webView.evaluateJavaScript("navigator.userAgent"),
           let text = value as? String {
            userAgent = text
        }
    }

    @MainActor
    private func submit() async {
        guard let url = targetURL else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        await refreshCookies()
        let result = ManualChallengeResult(
            url: url,
            cookies: cookies,
            userAgent: userAgent
        )
        await model.submitManualChallenge(result)
    }
}

/// Обёртка над WKWebView. Страница проверки работает, пока пользователь не
/// отметит, что она пройдена; колбэки навигации только обновляют счётчик cookies.
private struct SolverWebView: NSViewRepresentable {
    let url: URL?
    let loadToken: Int
    let onReady: (WKWebView) -> Void
    let onFinish: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        onReady(webView)
        if let url {
            context.coordinator.lastToken = loadToken
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onFinish = onFinish
        guard let url, context.coordinator.lastToken != loadToken else { return }
        context.coordinator.lastToken = loadToken
        webView.load(URLRequest(url: url))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onFinish: () -> Void
        var lastToken = -1

        init(onFinish: @escaping () -> Void) {
            self.onFinish = onFinish
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onFinish()
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            onFinish()
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            onFinish()
        }
    }
}
