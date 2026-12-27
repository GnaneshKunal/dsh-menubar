import AppKit
import WebKit

/// The chat window: a floating, draggable panel whose content is the web UI in
/// `Resources/ui.html`.
///
/// The composer is a real web composer on purpose — pasting text, images and
/// files, drag-and-drop, and rich rendering are things the web platform already
/// does well; re-implementing them in AppKit would be a permanent tax for a
/// worse result.
final class QuickAskController: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, PasteHandling, NSWindowDelegate, NSSearchFieldDelegate {

    let panel: ChatPanel
    private let webView: WKWebView
    private var loaded = false
    private var pendingBootstrap: String?
    /// The last bootstrap, replayed if WebKit's page process dies.
    private var lastBootstrap: String?
    /// ui.html is on screen or on its way, so it must not be loaded twice: the
    /// second load would discard a bootstrap the first one already received.
    /// Nil while the host's own interface is loaded instead.
    private var nativeOrigin: URL?
    /// The surface the preference asked for; `embedded` is the one on screen,
    /// which differs when the host offers no signed-in URL.
    private var wantsEmbedded: Bool?

    private static let frameKey = "windowFrame"
    private static let keepOnTopKey = "keepOnTop"
    private let fixedSize = ProcessInfo.processInfo.environment["DSHBRIDGE_WINDOW_SIZE"] != nil

    /// Float above other windows (default), or behave like a normal one.
    var keepOnTop: Bool {
        get { UserDefaults.standard.object(forKey: Self.keepOnTopKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.keepOnTopKey)
            panel.level = newValue ? .floating : .normal
        }
    }

    /// `native` renders Resources/ui.html; `embedded` boots the host's own GUI
    /// inside the window so its real components (chat, tool cards, approvals,
    /// themes) are used instead of ours.
    /// Surface choice: env wins for testing, otherwise the stored preference.
    private var embedded = ProcessInfo.processInfo.environment["DSH_MENUBAR_UI"] != "native"
    private var appURL: URL?
    private var pasteMonitor: Any?
    private var concealTask: Task<Void, Never>?
    private let closeOverlay = NSButton()
    private let findBar = NSVisualEffectView()
    private let findField = NSSearchField()
    private let findStatus = NSTextField(labelWithString: "")
    private var lastCloseAt = Date.distantPast
    var closedRecently: Bool { Date().timeIntervalSince(lastCloseAt) < 0.25 }
    var isShown: Bool { panel.isVisible }

    override init() {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        config.userContentController = controller
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let frame = NSRect(x: 0, y: 0, width: 640, height: 580)
        panel = ChatPanel(contentRect: frame, styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 460, height: 420)
        // Closing the panel must not deallocate it: the app is a long-lived
        // status item that reuses one window.
        panel.isReleasedWhenClosed = false
        // DSHBRIDGE_WINDOW_SIZE=1180x760 gives screenshots and tests a known
        // frame instead of the default compact one.
        if let spec = ProcessInfo.processInfo.environment["DSHBRIDGE_WINDOW_SIZE"] {
            let parts = spec.lowercased().split(separator: "x").compactMap { Double($0) }
            if parts.count == 2, parts[0] >= 460, parts[1] >= 420 {
                panel.setContentSize(NSSize(width: parts[0], height: parts[1]))
            }
        }
        webView = WKWebView(frame: frame, configuration: config)

        super.init()

        controller.add(self, name: "dsh")
        panel.pasteTarget = self
        panel.onClose = { [weak self] in self?.close() }

        // Capture page errors from the embedded GUI: a failing boot entry only
        // reports "1 entry did not activate" in the UI, not the reason.
        let errorHook = WKUserScript(source: #"""
        (() => {
          const post = (message) => {
            try { window.webkit.messageHandlers.dsh.postMessage({ type: 'log', message: 'page: ' + message }); } catch (_) {}
          };
          window.addEventListener('error', (e) => post('error ' + (e.message || '') + ' @' + (e.filename || '') + ':' + (e.lineno || 0)));
          window.addEventListener('unhandledrejection', (e) => post('rejection ' + String(e.reason)));
          window.dshInsertText = (text) => {
            const el = document.activeElement;
            if (!el) return false;
            if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') {
              const start = el.selectionStart == null ? el.value.length : el.selectionStart;
              const end = el.selectionEnd == null ? start : el.selectionEnd;
              el.value = el.value.slice(0, start) + text + el.value.slice(end);
              el.selectionStart = el.selectionEnd = start + text.length;
              el.dispatchEvent(new Event('input', { bubbles: true }));
              return true;
            }
            if (el.isContentEditable) {
              return document.execCommand('insertText', false, text);
            }
            return false;
          };
          window.addEventListener('paste', (e) => {
            const files = e.clipboardData && e.clipboardData.files ? e.clipboardData.files.length : -1;
            const text = e.clipboardData ? (e.clipboardData.getData('text/plain') || '').slice(0, 40) : '';
            post('paste event files=' + files + ' text=' + JSON.stringify(text));
          }, true);
          window.addEventListener('keydown', (e) => {
            if ((e.metaKey || e.ctrlKey) && String(e.key).toLowerCase() === 'v') {
              const el = document.activeElement;
              post('cmd-v target=' + (el ? el.tagName + '.' + String(el.className || '').slice(0, 30) : 'none'));
            }
          }, true);
          for (const level of ['warn', 'log']) {
            const originalLevel = console[level];
            console[level] = function (...args) {
              const text = args.map((a) => (a && a.stack) ? a.stack : String(a)).join(' ');
              if (/menubar|boot|activat|plugin/i.test(text)) post('console.' + level + ' ' + text.slice(0, 500));
              originalLevel.apply(console, args);
            };
          }
          const original = console.error;
          console.error = function (...args) {
            post('console.error ' + args.map((a) => (a && a.stack) ? a.stack : String(a)).join(' ').slice(0, 600));
            original.apply(console, args);
          };
        })();
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: true)

        // A local monitor runs before the event is dispatched, so ⌘V cannot be
        // swallowed by WebKit's DOM paste handling (which reports no files for
        // our own page). Returning nil consumes the event.
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            let isPaste = event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers?.lowercased() == "v"
            let key = (event.charactersIgnoringModifiers ?? "").lowercased()
            if event.keyCode == 53, !self.findBar.isHidden { self.hideFind(); return nil }
            let findChord = key == "f" && (event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control))
            if findChord { self.showFind(); return nil }
            if key == "g" && event.modifierFlags.contains(.command) {
                if event.modifierFlags.contains(.shift) { self.findPrevious() } else { self.findNext() }
                return nil
            }
            debugLog("monitor key: \(event.charactersIgnoringModifiers ?? "?") cmd=\(event.modifierFlags.contains(.command))")
            guard isPaste else { return event }
            return self.handlePaste() ? nil : event
        }

        panel.isFloatingPanel = true
        panel.level = keepOnTop ? .floating : .normal
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false

        let container = NSView(frame: frame)
        container.wantsLayer = true
        container.layer?.cornerRadius = 16
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")
        container.addSubview(webView)
        panel.contentView = container

        // Find bar: WebKit's own find, driven from a native field, because a
        // bare agent app has no Find command for ⌘F to reach.
        findBar.material = .menu
        findBar.blendingMode = .withinWindow
        findBar.state = .active
        findBar.wantsLayer = true
        findBar.layer?.cornerRadius = 8
        findBar.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(findBar)

        findField.placeholderString = "Find in page"
        findField.sendsWholeSearchString = false
        findField.target = self
        findField.action = #selector(findFieldSubmitted)
        findField.translatesAutoresizingMaskIntoConstraints = false
        findField.delegate = self

        findStatus.font = .systemFont(ofSize: 11)
        findStatus.textColor = .secondaryLabelColor
        findStatus.translatesAutoresizingMaskIntoConstraints = false
        findStatus.stringValue = ""

        findBar.addSubview(findField)
        findBar.addSubview(findStatus)
        NSLayoutConstraint.activate([
            findBar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            findBar.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            findBar.heightAnchor.constraint(equalToConstant: 34),
            findBar.widthAnchor.constraint(equalToConstant: 330),

            findField.leadingAnchor.constraint(equalTo: findBar.leadingAnchor, constant: 8),
            findField.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
            findField.widthAnchor.constraint(equalToConstant: 210),

            findStatus.leadingAnchor.constraint(equalTo: findField.trailingAnchor, constant: 8),
            findStatus.trailingAnchor.constraint(lessThanOrEqualTo: findBar.trailingAnchor, constant: -8),
            findStatus.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
        ])

        // The embedded GUI has no window chrome, so the close control lives
        // here; it is hidden in native mode, where the page draws its own.
        closeOverlay.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeOverlay.isBordered = false
        closeOverlay.contentTintColor = .secondaryLabelColor
        closeOverlay.target = self
        closeOverlay.action = #selector(closeClicked)
        closeOverlay.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(closeOverlay)
        NSLayoutConstraint.activate([
            closeOverlay.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            closeOverlay.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            closeOverlay.widthAnchor.constraint(equalToConstant: 20),
            closeOverlay.heightAnchor.constraint(equalToConstant: 20),
        ])

        // Title strip is draggable; it stops short of the close button so that
        // control keeps receiving clicks.
        let drag = DragHandle(frame: .zero)
        drag.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(drag)
        NSLayoutConstraint.activate([
            drag.topAnchor.constraint(equalTo: container.topAnchor),
            drag.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            drag.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -56),
            drag.heightAnchor.constraint(equalToConstant: embedded ? 12 : 38),
        ])

        panel.dragBandHeight = embedded ? 12 : 38
        panel.delegate = self
        if embedded { config.userContentController.addUserScript(errorHook) }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        closeOverlay.isHidden = !embedded
        if !embedded { loadPage() }
    }

    deinit {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
    }

    func windowDidMove(_ notification: Notification) {
        debugLog("window moved to \(panel.frame.origin)")
        saveFrame()
    }

    // MARK: - Page

    /// Load the bundled page under the host's own origin.
    ///
    /// dsh 0.4 refuses a WebSocket whose `Origin` is not its own address, and a
    /// `file://` page can never satisfy that. Only the origin is borrowed: the
    /// markup is ours, so it also renders while the host is down.
    private func loadPage(origin: URL = QuickAskController.defaultOrigin) {
        guard let url = Bundle.module.url(forResource: "ui", withExtension: "html"),
              var html = try? String(contentsOf: url, encoding: .utf8)
        else {
            debugLog("ui.html missing from bundle")
            return
        }
        // Relative scripts would now be asked of the host, so they go inline.
        for name in ["marked.min.js", "purify.min.js"] {
            let file = url.deletingLastPathComponent().appendingPathComponent("vendor/\(name)")
            guard let code = try? String(contentsOf: file, encoding: .utf8) else {
                debugLog("vendor/\(name) missing from bundle")
                continue
            }
            html = html.replacingOccurrences(of: "<script src=\"vendor/\(name)\"></script>",
                                             with: "<script>\(code)</script>")
        }
        nativeOrigin = origin
        loaded = false
        webView.loadHTMLString(html, baseURL: origin)
    }

    private static let defaultOrigin = URL(string: "http://127.0.0.1:3080/")!

    /// The page origin a bridge URL expects: `ws://host:port/x` → `http://host:port/`.
    static func pageOrigin(of bridge: String) -> URL? {
        guard var parts = URLComponents(string: bridge) else { return nil }
        parts.scheme = parts.scheme == "wss" ? "https" : "http"
        parts.path = "/"
        parts.query = nil
        return parts.url
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        if embedded {
            // The GUI mounts its React tree after the document finishes loading,
            // so chrome-hiding has to be retried until the shell is up.
            // Chrome-hiding is disabled: guessing at the shell's internals
            // collapsed the layout. Report the real viewport instead.
            concealTask?.cancel()
            concealTask = Task { [weak self] in
                for attempt in 0..<3 {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await MainActor.run { self?.reportViewport(tag: "boot #\(attempt)") }
                }
                await self?.runDebugHooks()
            }
            return
        }
        if let pending = pendingBootstrap {
            evaluate(pending)
            pendingBootstrap = nil
        }
        debugLog("web ui loaded")
        concealTask?.cancel()
        concealTask = Task { [weak self] in await self?.runDebugHooks() }
    }

    /// The snapshot and eval hooks, on whichever surface finished loading.
    private func runDebugHooks() async {
        let environment = ProcessInfo.processInfo.environment
        // DSHBRIDGE_SNAPSHOT_DELAY gives the page time to settle, or the operator
        // time to arrange the window, before the shot.
        let delay = Double(environment["DSHBRIDGE_SNAPSHOT_DELAY"] ?? "2") ?? 2
        // DSHBRIDGE_EVAL runs one snippet after load — used to arrange the
        // page (e.g. collapse the sidebar) before a snapshot.
        if let script = environment["DSHBRIDGE_EVAL"], !script.isEmpty {
            await MainActor.run {
                webView.evaluateJavaScript(script) { value, error in
                    debugLog("eval: \(error?.localizedDescription ?? String(describing: value))")
                }
            }
        }
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        if Task.isCancelled { return }
        await MainActor.run { maybeSnapshot() }
    }

    /// WebKit runs the page in its own process and may kill it (memory
    /// pressure, a long sleep), which leaves an empty window until relaunch.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        debugLog("page process died; reloading")
        loaded = false
        if embedded {
            webView.reload()   // the session cookie outlives the process
        } else {
            pendingBootstrap = lastBootstrap
            loadPage(origin: nativeOrigin ?? Self.defaultOrigin)
        }
    }

    // MARK: - Links

    /// Hand a URL to the system: the default browser for web pages, the
    /// registered handler for `mailto:`, `tel:` and app deep links.
    ///
    /// `NSWorkspace.open` is the only thing that respects the user's browser
    /// choice; asking WebKit to load the page would replace the dsh interface
    /// in this window instead.
    private func openInSystemBrowser(_ url: URL) {
        if NSWorkspace.shared.open(url) {
            debugLog("opened in system browser: \(Self.withoutQuery(url))")
        } else {
            debugLog("system open failed: \(Self.withoutQuery(url))")
        }
    }

    /// Queries can carry a login token; logs must not.
    private static func withoutQuery(_ url: URL) -> String {
        String(url.absoluteString.split(separator: "?", maxSplits: 1).first ?? "")
    }

    /// `scheme://host:port` of an http(s) URL, nil for anything else.
    private static func webOrigin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased()
        else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// True when the URL is a different site than the interface this window
    /// embeds. Local files, `about:` and `data:` addresses stay: they are part
    /// of the page, not a destination.
    private func leavesApp(_ url: URL) -> Bool {
        guard let target = Self.webOrigin(url) else { return false }
        guard let appURL, let app = Self.webOrigin(appURL) else { return true }
        return target != app
    }

    /// A clicked link must not navigate the panel away from the interface.
    ///
    /// Everything the page does to itself — the embedded GUI's own routes, its
    /// boot request, reloads, form posts, subframes — is allowed; an address
    /// that leaves this site, a new window, and any non-web scheme are handed
    /// to the system.
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        let pageScheme = ["http", "https", "file", "about", "data", "blob"].contains(scheme)
        let newWindow = navigationAction.targetFrame == nil
        let leaving = navigationAction.navigationType == .linkActivated && leavesApp(url)
        if !pageScheme || newWindow || leaving {
            openInSystemBrowser(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// `target="_blank"` and `window.open` need a window WebKit cannot give
    /// here. Without this method and a `uiDelegate`, WebKit drops them
    /// silently — which is why a link click did nothing at all.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { openInSystemBrowser(url) }
        return nil
    }

    /// Log the page's viewport against the window, so a layout mismatch is
    /// visible in the log instead of guessed at.
    private func reportViewport(tag: String) {
        let script = #"""
        JSON.stringify({
          innerW: window.innerWidth, innerH: window.innerHeight,
          kids: [...document.body.children].map((el) => {
            const r = el.getBoundingClientRect();
            return (el.tagName + '.' + String(el.className || '')).slice(0, 40)
              + ' ' + Math.round(r.width) + 'x' + Math.round(r.height)
              + '@' + Math.round(r.left) + ',' + Math.round(r.top);
          }),
          sidebarVisible: [...document.querySelectorAll('aside, [class*="sidebar"], [class*="Sidebar"]')]
            .some((el) => el.getBoundingClientRect().width > 100),
          composer: (() => {
            const el = document.querySelector('textarea, [contenteditable="true"]');
            if (!el) return null;
            const r = el.getBoundingClientRect();
            return { tag: el.tagName, x: Math.round(r.left), y: Math.round(r.top),
                     w: Math.round(r.width), h: Math.round(r.height),
                     focused: document.activeElement === el,
                     text: String(el.innerText || el.value || '').slice(0, 40) };
          })(),
        })
        """#
        webView.evaluateJavaScript(script) { value, error in
            if let error {
                debugLog("\(tag) viewport error: \(error.localizedDescription)")
            } else {
                debugLog("\(tag) window=\(self.panel.frame.size) viewport=\(value ?? "?")")
            }
        }
    }

    /// DSHBRIDGE_SNAPSHOT=/path/to.png writes the page exactly as rendered —
    /// used to produce the README screenshots without desktop cropping.
    private func maybeSnapshot() {
        guard let path = ProcessInfo.processInfo.environment["DSHBRIDGE_SNAPSHOT"], !path.isEmpty else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        webView.takeSnapshot(with: configuration) { image, error in
            guard let image, let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                debugLog("snapshot failed: \(error?.localizedDescription ?? "no image")")
                return
            }
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? png.write(to: url)
            debugLog("snapshot written: \(path) \(image.size)")
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSSearchField) === findField else { return }
        runFind(backwards: false)
    }

    func windowDidResize(_ notification: Notification) {
        debugLog("window resized to \(panel.frame.size)")
        saveFrame()
        reportViewport(tag: "resize")
    }

    /// Hide the GUI's own navigation so the window shows the conversation only.
    /// Retried because the tree is mounted asynchronously.
    private func concealChrome(attempt: Int) {
        let script = #"""
        (() => {
          const report = { hid: 0, composer: false, text: '' };
          document.querySelectorAll('aside, nav, [class*="sidebar"], [class*="Sidebar"], [class*="SidebarRoot"]').forEach((el) => {
            const r = el.getBoundingClientRect();
            if (r.width > 100 && r.height > 200) { el.style.display = 'none'; report.hid += 1; }
          });
          report.composer = !!document.querySelector('textarea, [contenteditable="true"]');
          report.text = document.body.innerText.replace(/\s+/g, ' ').slice(0, 100);
          if (\#(attempt) % 6 === 0 || report.composer) {
            window.webkit.messageHandlers.dsh.postMessage({
              type: 'log',
              message: 'conceal #\#(attempt) hid=' + report.hid + ' composer=' + report.composer + ' text=' + report.text,
            });
          }
          return report;
        })();
        """#
        webView.evaluateJavaScript(script) { _, error in
            if let error { debugLog("conceal js error: \(error.localizedDescription)") }
        }
    }

    private func evaluate(_ script: String) {
        webView.evaluateJavaScript(script) { _, error in
            if let error { debugLog("js error: \(error.localizedDescription)") }
        }
    }

    /// Hand the page its token and bridge URL, then let it connect.
    func configure(wsURL: String, token: String, workspacePath: String, appUrl: String?, embedded requested: Bool?) {
        wantsEmbedded = Self.surface(requested) ?? wantsEmbedded
        let target = appUrl.flatMap { URL(string: $0) }
        // Without a signed-in URL the host's own page is a login wall, so the
        // compact window stands in rather than leaving this one blank.
        embedded = (wantsEmbedded ?? true) && target != nil
        panel.dragBandHeight = embedded ? 12 : 38
        closeOverlay.isHidden = !embedded
        if embedded, let url = target {
            appURL = url
            loaded = false
            pendingBootstrap = nil
            nativeOrigin = nil
            webView.load(URLRequest(url: url))
            debugLog("embedded ui: loading \(url.absoluteString.split(separator: "?").first ?? "?")")
            return
        }
        let config: [String: Any] = ["wsUrl": wsURL, "token": token, "workspacePath": workspacePath]
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8)
        else { return }
        let script = "window.dshBootstrap(\(json))"
        lastBootstrap = script
        let origin = Self.pageOrigin(of: wsURL) ?? Self.defaultOrigin
        if nativeOrigin == origin, loaded {
            evaluate(script)
            return
        }
        pendingBootstrap = script
        if nativeOrigin != origin {
            concealTask?.cancel()
            loadPage(origin: origin)
        }
    }

    /// The environment override wins; nil means nobody stated a choice.
    private static func surface(_ requested: Bool?) -> Bool? {
        switch ProcessInfo.processInfo.environment["DSH_MENUBAR_UI"] {
        case "native": return false
        case "embedded": return true
        default: return requested
        }
    }

    /// Whether this preference differs from what is on screen, which includes a
    /// compact window standing in for an interface that was not available yet.
    func wouldSwitch(to requested: Bool?) -> Bool {
        guard let next = Self.surface(requested) else { return false }
        return next != wantsEmbedded || (next && !embedded)
    }

    // MARK: - Presentation

    func present() {
        if !restoreFrame() { centerNearTop() }
        // An accessory app cannot reliably become the active app, and a web view
        // needs real key focus for typing and ⌘V. Promoting to `.regular` while
        // the window is open is the reliable way to claim focus; the Dock icon
        // disappears again when the window closes.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        if loaded {
            // Every reopen starts a fresh conversation: the window is sticky, so
            // "open it again" is the natural "new session" gesture.
            evaluate("window.dshReset && window.dshReset()")
            evaluate("window.dshFocus && window.dshFocus()")
        }
        debugLog("window shown at \(panel.frame)")
    }

    @objc private func closeClicked() { close() }

    /// Show the find bar and focus its field.
    @objc func showFind() {
        findBar.isHidden = false
        panel.makeKey()
        panel.makeFirstResponder(findField)
        findField.selectText(nil)
        if !findField.stringValue.isEmpty { runFind(backwards: false) }
    }

    /// Hide the bar and clear WebKit's selection highlight.
    func hideFind() {
        findBar.isHidden = true
        findField.stringValue = ""
        findStatus.stringValue = ""
        if #available(macOS 13.3, *) {
            webView.find("", configuration: WKFindConfiguration()) { _ in }
        }
        panel.makeFirstResponder(webView)
    }

    @objc func findNext() { if !findBar.isHidden { runFind(backwards: false) } else { showFind() } }
    @objc func findPrevious() { if findBar.isHidden { showFind() } else { runFind(backwards: true) } }

    @objc private func findFieldSubmitted() { runFind(backwards: false) }

    private func runFind(backwards: Bool) {
        let query = findField.stringValue
        guard !query.isEmpty else { findStatus.stringValue = ""; return }
        guard #available(macOS 13.3, *) else { findStatus.stringValue = "unsupported"; return }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(query, configuration: configuration) { [weak self] result in
            guard let self else { return }
            let found = result.matchFound
            self.findStatus.stringValue = found ? "found" : "not found"
            self.findStatus.textColor = found ? .secondaryLabelColor : .systemRed
            debugLog("find \"\(query)\" backwards=\(backwards) → \(found)")
        }
    }

    func close() {
        lastCloseAt = Date()
        panel.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        debugLog("window closed")
    }

    // MARK: - Frame

    /// Remember where the user left the window. Moves made while it is hidden
    /// are ours, not theirs.
    private func saveFrame() {
        guard panel.isVisible, !fixedSize else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.frameKey)
    }

    /// Put the window back, unless its title strip would land off every screen
    /// (an unplugged display), where it could not be dragged back.
    private func restoreFrame() -> Bool {
        guard !fixedSize, let saved = UserDefaults.standard.string(forKey: Self.frameKey) else { return false }
        let frame = NSRectFromString(saved)
        guard frame.width >= panel.minSize.width, frame.height >= panel.minSize.height else { return false }
        let strip = NSRect(x: frame.minX, y: frame.maxY - 38, width: frame.width, height: 38)
        let reachable = NSScreen.screens.contains { screen in
            let overlap = screen.visibleFrame.intersection(strip)
            return overlap.width >= 120 && overlap.height >= 12
        }
        guard reachable else { return false }
        panel.setFrame(frame, display: false)
        return true
    }

    /// Forget the remembered frame and go back to the default one.
    func resetFrame() {
        panel.setContentSize(NSSize(width: 640, height: 580))
        centerNearTop()
        UserDefaults.standard.removeObject(forKey: Self.frameKey)
    }

    private func centerNearTop() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                     y: visible.maxY - size.height - 110))
    }

    // MARK: - Page messages

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else { return }
        switch type {
        case "close":
            close()
        case "log":
            debugLog("ui: \(body["message"] as? String ?? "")")
        case "answer":
            debugLog("ui answer: \(body["text"] as? String ?? "")")
        default:
            break
        }
    }

    // MARK: - Paste (native clipboard)

    /// Read `NSPasteboard` and hand the payload to the page.
    ///
    /// Order matters: an image dragged from a browser often also carries a
    /// string and a URL, and the image is what the user meant.
    func handlePaste() -> Bool {
        debugLog("handlePaste called; isShown=\(panel.isVisible) key=\(panel.isKeyWindow)")
        let pasteboard = NSPasteboard.general
        var payloads: [[String: Any]] = []

        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png, .tiff, NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
        ]
        if let type = pasteboard.availableType(from: imageTypes),
           let data = pasteboard.data(forType: type) {
            let mediaType = type == .png ? "image/png" : "image/jpeg"
            let base64 = data.base64EncodedString()
            payloads.append([
                "kind": "image",
                "name": "pasted image",
                "mediaType": mediaType,
                "dataURL": "data:\(mediaType);base64,\(base64)",
            ])
        } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
                  !urls.isEmpty {
            for url in urls {
                if let image = NSImage(contentsOf: url),
                   let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    payloads.append([
                        "kind": "image",
                        "name": url.lastPathComponent,
                        "mediaType": "image/png",
                        "dataURL": "data:image/png;base64,\(png.base64EncodedString())",
                    ])
                } else if let text = try? String(contentsOf: url, encoding: .utf8), text.count < 20000 {
                    payloads.append(["kind": "file", "name": url.lastPathComponent, "text": text])
                } else {
                    payloads.append(["kind": "file", "name": url.lastPathComponent, "text": NSNull()])
                }
            }
        } else if let string = pasteboard.string(forType: .string) {
            payloads.append(["kind": "text", "text": string])
        }

        guard !payloads.isEmpty else {
            debugLog("native paste: nothing usable on the pasteboard")
            return false
        }

        if embedded {
            // The embedded shell owns its own paste pipeline, and a menu item
            // cannot drive it. Inject the text into whatever holds focus; image
            // parts would need the shell's upload route, so they are reported
            // rather than silently dropped.
            let text = payloads.compactMap { $0["kind"] as? String == "text" ? $0["text"] as? String : nil }.first
            let nonText = payloads.filter { ($0["kind"] as? String) != "text" }.count
            if nonText > 0 {
                debugLog("embedded paste: \(nonText) non-text item(s) ignored — paste images in the dsh browser window")
            }
            guard let text, !text.isEmpty else { return false }
            if let script = Self.insertScript(for: text) {
                evaluate(script)
                debugLog("embedded paste: injected \(text.count) chars")
                return true
            }
            return false
        }
        debugLog("native paste: \(payloads.map { $0["kind"] as? String ?? "?" }.joined(separator: ","))")
        guard let data = try? JSONSerialization.data(withJSONObject: payloads),
              let json = String(data: data, encoding: .utf8)
        else { return false }
        evaluate("window.dshNativePaste ? window.dshNativePaste(\(json)) : null")
        return true
    }

    /// The page call that types `text` into the focused element.
    ///
    /// JSON is the escaping: hand-rolled quoting missed \r, so text with
    /// Windows line endings was a syntax error and vanished.
    static func insertScript(for text: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return "window.dshInsertText && window.dshInsertText(\(json)[0])"
    }

    /// Automation hook used for headless verification.
    func evaluateForTesting(_ script: String, completion: @escaping (Any?, Error?) -> Void) {
        webView.evaluateJavaScript(script) { value, error in completion(value, error) }
    }
}

/// Native drag strip.
///
/// `-webkit-app-region: drag` is an Electron feature — WKWebView ignores it and
/// swallows the mouse, so background dragging never reaches the window. A thin
/// AppKit view over the title strip restores normal window dragging.
final class DragHandle: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

/// Anything that can service a paste for a panel.
protocol PasteHandling: AnyObject {
    /// Handle ⌘V from the real pasteboard.
    /// - Returns: true when the panel consumed the shortcut.
    func handlePaste() -> Bool
}

/// Escape closes the window even when the page holds focus, and ⌘V is
/// intercepted here.
///
/// WebKit's paste event does not reliably expose image and file clipboard
/// payloads to the page, so the panel reads `NSPasteboard` itself and
/// injects the result into the page. Text, images and file URLs all take the
/// same path, and the page never needs a clipboard permission.
final class ChatPanel: NSPanel {
    weak var pasteTarget: PasteHandling?
    /// Every way of closing goes through the controller, which also drops the
    /// Dock icon that `present()` claimed.
    var onClose: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onClose?()
    }

    /// ⌘W. A borderless panel has no close button, so AppKit's version beeps.
    override func performClose(_ sender: Any?) {
        onClose?()
    }

    /// Drag from the title strip, before the web view can consume the press.
    ///
    /// Overlay views lose the hit-test to a WKWebView, so the strip is handled
    /// here: a left press in the top band (short of the close button) becomes a
    /// window drag instead of a page interaction.
    /// Height of the draggable title band. The embedded GUI draws its own
    /// header, so it gets a thin strip; our own page can spare the full row.
    var dragBandHeight: CGFloat = 38

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let point = event.locationInWindow
            let inStrip = point.y > frame.height - dragBandHeight && point.x < frame.width - 56
            if inStrip {
                performDrag(with: event)
                return
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘V belongs to the local monitor in QuickAskController, which runs
        // before key equivalents reach this view. Handling it here as well made
        // a single keystroke paste three times.
        super.performKeyEquivalent(with: event)
    }
}

/// Optional stderr tracing, enabled with DSHBRIDGE_DEBUG=1.
func debugLog(_ message: String) {
    guard ProcessInfo.processInfo.environment["DSHBRIDGE_DEBUG"] == "1" else { return }
    FileHandle.standardError.write("dshmenubar: \(message)\n".data(using: .utf8)!)
}
