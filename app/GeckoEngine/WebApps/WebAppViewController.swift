// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/

import Common
import GeckoView
import UIKit
import WebKit

/// One web app, full screen, in its own Gecko session context with the
/// `standalone` display mode.
@MainActor
final class WebAppViewController: UIViewController, GeckoWebViewNavigationDelegate, DownloadDelegate {
    private let app: WebApp
    private let webView: GeckoWebView
    private var urlObservation: NSKeyValueObservation?
    private var downloads: [Download] = []
    private let themeColor: UIColor?

    init(app: WebApp) {
        self.app = app
        let base = GeckoSessionSettings.default
        webView = GeckoWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration(),
            isPrivate: false,
            settings: GeckoSessionSettings(
                websiteMode: base.websiteMode,
                pageZoom: base.pageZoom,
                language: base.language,
                contextId: app.contextId,
                displayMode: .standalone
            )
        )
        themeColor = UIColor(cssHex: app.themeColor) ?? UIColor(cssHex: app.backgroundColor)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let themeColor else { return .default }
        return themeColor.isLight ? .darkContent : .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = themeColor ?? .systemBackground

        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.allowsBackForwardNavigationGestures = true
        webView.geckoNavigationDelegate = self
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])

        let appId = app.id
        urlObservation = webView.observe(\.url, options: [.new]) { webView, _ in
            MainActor.assumeIsolated {
                guard let url = webView.url, ["http", "https"].contains(url.scheme ?? "") else { return }
                WebAppStore.shared.updateLastURL(url, for: appId)
            }
        }
        let url = app.lastURL ?? app.startURL
        // Web apps added before FireGecko copied the browser's cookies get them
        // once, on their next launch (see AddWebAppViewController.add).
        let key = "FireGeckoWebAppCookiesCopied.\(app.id)"
        if !UserDefaults.standard.bool(forKey: key), let host = app.startURL.host {
            UserDefaults.standard.set(true, forKey: key)
            let contextId = app.contextId
            Task { @MainActor [weak self] in
                _ = try? await GeckoStorageController.copySiteCookies(host: host, toSessionContextId: contextId)
                self?.webView.load(URLRequest(url: url))
            }
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    // MARK: - GeckoWebViewNavigationDelegate

    func geckoWebView(_ webView: GeckoWebView, decidePolicyFor url: URL, isUserGesture: Bool,
                      opensNewWindow: Bool) async -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if ["http", "https", "about", "data", "blob", "javascript"].contains(scheme) { return true }
        await GeckoExternalApps.open(url, from: self) { webView.load(URLRequest(url: $0)) }
        return false
    }

    func geckoWebView(_ webView: GeckoWebView, didStartLoading url: URL?) {}
    func geckoWebView(_ webView: GeckoWebView, didCommit url: URL) {}
    func geckoWebView(_ webView: GeckoWebView, didFinishLoading success: Bool) {}
    func geckoWebView(_ webView: GeckoWebView, didFailWith error: NSError) {}

    func geckoWebView(_ webView: GeckoWebView, createWebViewFor url: URL, background: Bool) -> GeckoWebView? {
        let base = GeckoSessionSettings.default
        let child = GeckoWebView(
            frame: .zero,
            configuration: WKWebViewConfiguration(),
            isPrivate: false,
            settings: GeckoSessionSettings(
                websiteMode: base.websiteMode,
                pageZoom: base.pageZoom,
                language: base.language,
                contextId: app.contextId,
                displayMode: .browser
            )
        )
        let popup = WebAppPopupViewController(webView: child, parentApp: self)
        child.geckoNavigationDelegate = popup
        // Full screen, not a sheet: a sheet's swipe-down-to-close gesture takes
        // every vertical drag, so the page in it could not be scrolled.
        let navigation = UINavigationController(rootViewController: popup)
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
        return child
    }

    func geckoWebViewDidClose(_ webView: GeckoWebView) {}

    func geckoWebViewContentProcessDidTerminate(_ webView: GeckoWebView) {
        webView.reload()
    }

    func geckoWebView(_ webView: GeckoWebView, contextMenuFor element: ContextElement, at point: CGPoint) {
        guard let link = element.linkUri.flatMap(URL.init(string:)) else { return }
        let alert = UIAlertController(title: link.absoluteString, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: fgLocalized("Open", "Ouvrir"), style: .default) { _ in
            webView.load(URLRequest(url: link))
        })
        alert.addAction(UIAlertAction(title: fgLocalized("Copy Link", "Copier le lien"), style: .default) { _ in
            UIPasteboard.general.url = link
        })
        alert.addAction(UIAlertAction(title: fgLocalized("Share…", "Partager…"), style: .default) { [weak self] _ in
            self?.share([link], from: CGRect(origin: point, size: .zero))
        })
        alert.addAction(UIAlertAction(title: fgLocalized("Cancel", "Annuler"), style: .cancel))
        alert.popoverPresentationController?.sourceView = webView
        alert.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
        present(alert, animated: true)
    }

    func geckoWebView(_ webView: GeckoWebView, didReceiveDownload response: WebResponse) {
        guard let windowUUID = UIApplication.shared.connectedScenes
            .compactMap({ ($0.delegate as? SceneDelegate)?.sceneCoordinator?.windowUUID }).first else { return }
        let download = GeckoDownload(originWindow: windowUUID, response: response)
        download.delegate = self
        downloads.append(download)
        download.resume()
    }

    // MARK: - DownloadDelegate

    func download(_ download: Download, didCompleteWithError error: Error?) {
        downloads.removeAll { $0 === download }
    }

    func download(_ download: Download, didDownloadBytes bytesDownloaded: Int64) {}

    func download(_ download: Download, didFinishDownloadingTo location: URL) {
        downloads.removeAll { $0 === download }
        share([location], from: CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0))
    }

    private func share(_ items: [Any], from rect: CGRect) {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = view
        controller.popoverPresentationController?.sourceRect = rect
        (presentedViewController ?? self).present(controller, animated: true)
    }
}

/// A window the web app opened (sign-in pop-ups, target=_blank links).
@MainActor
final class WebAppPopupViewController: UIViewController, GeckoWebViewNavigationDelegate {
    private let webView: GeckoWebView
    private weak var parentApp: WebAppViewController?
    private var titleObservation: NSKeyValueObservation?

    init(webView: GeckoWebView, parentApp: WebAppViewController) {
        self.webView = webView
        self.parentApp = parentApp
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.title = webView.title }
        }
    }

    func geckoWebView(_ webView: GeckoWebView, decidePolicyFor url: URL, isUserGesture: Bool,
                      opensNewWindow: Bool) async -> Bool {
        guard let parentApp else { return true }
        return await parentApp.geckoWebView(webView, decidePolicyFor: url, isUserGesture: isUserGesture,
                                            opensNewWindow: opensNewWindow)
    }

    func geckoWebView(_ webView: GeckoWebView, didStartLoading url: URL?) {}
    func geckoWebView(_ webView: GeckoWebView, didCommit url: URL) {}
    func geckoWebView(_ webView: GeckoWebView, didFinishLoading success: Bool) {}
    func geckoWebView(_ webView: GeckoWebView, didFailWith error: NSError) {}

    func geckoWebView(_ webView: GeckoWebView, createWebViewFor url: URL, background: Bool) -> GeckoWebView? {
        webView.load(URLRequest(url: url))
        return nil
    }

    func geckoWebViewDidClose(_ webView: GeckoWebView) {
        dismiss(animated: true)
    }

    func geckoWebViewContentProcessDidTerminate(_ webView: GeckoWebView) {
        dismiss(animated: true)
    }

    func geckoWebView(_ webView: GeckoWebView, contextMenuFor element: ContextElement, at point: CGPoint) {}

    func geckoWebView(_ webView: GeckoWebView, didReceiveDownload response: WebResponse) {
        parentApp?.geckoWebView(webView, didReceiveDownload: response)
    }
}
