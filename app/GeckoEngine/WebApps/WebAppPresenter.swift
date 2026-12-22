// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/

import UIKit

/// Shows web apps full screen, in a window above the browser.
///
/// A web app's home screen icon opens `firegecko-webapp://open?id=…`. When
/// FireGecko comes back to the foreground any other way (its own icon, its card
/// in the app switcher), the browser is shown again; the web app stays in
/// memory for the next time. Unlocking the device keeps the web app.
@MainActor
final class WebAppPresenter {
    static let shared = WebAppPresenter()

    private var window: UIWindow?
    private var controllers: [String: WebAppViewController] = [:]
    private var lastOpen = Date.distantPast
    private var lockedWhileShowing = false
    private var wentToBackground = false
    private init() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { WebAppPresenter.shared.deviceDidLock() }
                }
            },
            "com.apple.springboard.lockcomplete" as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func deviceDidLock() {
        if isShowing { lockedWhileShowing = true }
    }

    var isShowing: Bool { window.map { !$0.isHidden } ?? false }

    /// Returns true when the URL was a web app link.
    func handle(_ url: URL, scene: UIScene?) -> Bool {
        guard url.scheme?.lowercased() == WebAppInstaller.urlScheme else { return false }
        let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value
        guard let id, let app = WebAppStore.shared.apps[id], let scene = scene as? UIWindowScene else { return true }
        lastOpen = Date()
        show(app, in: scene)
        return true
    }

    func sceneDidEnterBackground() {
        if isShowing { wentToBackground = true }
    }

    /// Only a return from the background counts: Face ID, the password AutoFill
    /// sheet, Control Center or a call make the app inactive without leaving it.
    func sceneDidBecomeActive() {
        guard isShowing, wentToBackground else { return }
        wentToBackground = false
        Task { @MainActor [self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            defer { lockedWhileShowing = false }
            guard isShowing, Date().timeIntervalSince(lastOpen) > 1.5, !lockedWhileShowing else { return }
            hide()
        }
    }

    func hide() {
        window?.isHidden = true
        window?.rootViewController = nil
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0 !== window && !$0.isHidden }?
            .makeKey()
    }

    func forget(_ id: String) {
        if let controller = controllers.removeValue(forKey: id), window?.rootViewController === controller {
            hide()
        }
    }

    /// Muse accounts: one live account at a time (proxy prefs are global).
    func showAccount(_ app: WebApp, in scene: UIWindowScene) {
        controllers = controllers.filter { $0.key == app.id }
        show(app, in: scene)
    }

    private func show(_ app: WebApp, in scene: UIWindowScene) {
        let controller = controllers[app.id] ?? WebAppViewController(app: app)
        controllers[app.id] = controller
        let window = self.window ?? UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        if window.rootViewController !== controller {
            window.rootViewController = controller
        }
        self.window = window
        window.makeKeyAndVisible()
    }
}
