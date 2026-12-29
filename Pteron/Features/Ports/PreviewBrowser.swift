import UIKit
import WebKit

/// What the preview browser opens: the address it loads, and the address it shows.
struct PreviewPage: Equatable {
    /// What loads: the page on the phone's own listener, or the address the computer shares.
    var load: URL
    /// The address as the user knows it from the computer (`localhost:3000`, or a tapped link's
    /// own host and port). The chrome shows this and never `load`.
    var shown: String
    /// The scheme of the address as the user knows it.
    var scheme = "http"
    /// Which computer's port this is (`PortActions.source`), for an address typed later.
    var source: String?
    /// `load` is the address the computer hands out to this phone's browsers, which works
    /// outside the app too: Copy Link and Share give it. False: `load` is the phone's own
    /// listener, and they give the address as shown.
    var shared = false
}

/// What the preview browser shows and copies for a page. Pure, so it is tested
/// (docs/terminal.md, Ports).
enum PreviewAddress {
    /// The page on screen is the opened server's own: the same scheme, host and port as what
    /// was loaded. A link that led to another site is not.
    static func isOwn(_ current: URL?, _ page: PreviewPage) -> Bool {
        guard let current else { return true }
        return origin(current) == origin(page.load)
    }

    /// The host line: the computer's address for the server's own pages, whatever loads
    /// underneath; another site's own host for a link that left the server.
    static func display(_ current: URL?, _ page: PreviewPage) -> String {
        guard let current, !isOwn(current, page), let host = current.host else { return page.shown }
        return current.port.map { "\(host):\($0)" } ?? host
    }

    /// Copy Link and Share: the address as shown, with the path of the page on screen. It is
    /// the address that works on the computer. A page loaded from the address the computer
    /// hands out gives that address: it works in the phone's browser, where the page may be
    /// open as well, and the address shown does not.
    static func link(_ current: URL?, _ page: PreviewPage) -> String {
        guard isOwn(current, page) else { return current?.absoluteString ?? "" }
        if page.shared { return (current ?? page.load).absoluteString }
        return "\(page.scheme)://\(page.shown)\(current.map(rest) ?? "/")"
    }

    /// The path, query and fragment of the server's own page on screen; nil for a page of
    /// another site, which Open in Browser has nothing to do with.
    static func ownRest(_ current: URL?, _ page: PreviewPage) -> String? {
        guard isOwn(current, page) else { return nil }
        return current.map(rest) ?? "/"
    }

    /// The page's address as its computer knows it, whatever this phone loads: what an agent there
    /// is told (Mark Up Page). A page of another site has its own.
    static func onComputer(_ current: URL?, _ page: PreviewPage) -> String {
        var page = page
        page.shared = false
        return link(current, page)
    }

    /// The address line's text while it is edited: the address as shown and the path on screen.
    static func editing(_ current: URL?, _ page: PreviewPage) -> String {
        guard isOwn(current, page) else { return current?.absoluteString ?? "" }
        let r = current.map(rest) ?? "/"
        return page.shown + (r == "/" ? "" : r)
    }

    /// Where the same server's page at another path loads: the listener that is open, never
    /// the address typed.
    static func load(_ rest: String, _ page: PreviewPage) -> URL? {
        guard var c = URLComponents(url: page.load, resolvingAgainstBaseURL: false) else { return nil }
        c.percentEncodedPath = ""
        c.percentEncodedQuery = nil
        c.fragment = nil
        return c.url.flatMap { URL(string: $0.absoluteString + (rest.hasPrefix("/") ? rest : "/" + rest)) }
    }

    static func errorTitle(_ current: URL?, _ page: PreviewPage) -> String {
        "Couldn't load \(display(current, page))"
    }

    /// A failed load shows the error page, except one the user or a download ended.
    static func showsError(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled { return false }
        // "Frame load interrupted": the response became a download.
        if e.domain == "WebKitErrorDomain", e.code == 102 { return false }
        return true
    }

    /// A response is handed to the share sheet when the page can't show it or the server says
    /// it is an attachment.
    static func isDownload(canShow: Bool, disposition: String?) -> Bool {
        if !canShow { return true }
        return disposition?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") ?? false
    }

    /// Schemes a page may navigate to inside the view.
    static func loads(_ url: URL?) -> Bool {
        ["http", "https", "about", "blob", "data"].contains(url?.scheme?.lowercased() ?? "")
    }

    private static func origin(_ u: URL) -> String {
        let scheme = u.scheme?.lowercased() ?? ""
        return "\(scheme)://\(u.host?.lowercased() ?? ""):\(u.port ?? (scheme == "https" ? 443 : 80))"
    }

    private static func rest(_ u: URL) -> String {
        guard let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return "/" }
        var r = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        if let q = c.percentEncodedQuery { r += "?" + q }
        if let f = c.percentEncodedFragment { r += "#" + f }
        return r
    }
}

/// The app's own browser for a computer's dev server: one `WKWebView`, made when the page opens
/// and let go when it closes, under a small bar: Done, the page's title over the computer's
/// address, a menu (Copy Link, Share), and back, forward and reload. A tap on the address edits
/// it, as in Safari: Go opens the dev server typed, on whichever computer runs it.
///
/// It has no button that leaves for an address only this app can reach. Downloads go to the
/// share sheet, a link for a new window opens here, a sign-in a server asks for gets a small
/// form, and a load that fails shows "Couldn't load localhost:3000" with Try Again. Done or a swipe
/// down closes it, and the pane that had the keyboard gets it back.
@MainActor
final class PreviewBrowser: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate,
    UIAdaptivePresentationControllerDelegate, UITextFieldDelegate {
    /// The browser's way out to the phone's own browser, for the port it shows.
    struct Outside {
        /// Open in Browser is offered now. Asked each time the menu opens; it asks nothing.
        var offered: @MainActor () -> Bool
        /// Opens the page at this path in the phone's browser. A failure's line goes to `say`.
        var open: @MainActor (_ rest: String, _ say: @escaping @MainActor (String) -> Void) -> Void
        /// The address the computer hands out for this path, when it does now.
        var link: @MainActor (_ rest: String) -> String?
    }

    /// Mark Up Page: a picture of the page, drawn on, for an agent of the page's computer.
    struct Markup {
        /// An agent runs there now. Asked each time the menu opens; it asks nothing.
        var offered: @MainActor () -> Bool
        /// Takes the marked page, with the screen it was drawn on.
        var send: @MainActor (_ page: MarkedPage, _ screen: UIViewController, _ browser: PreviewBrowser) -> Void
    }

    private(set) var page: PreviewPage
    private let outside: Outside?
    private let markup: Markup?
    /// The page's picture is being taken.
    private var picturing = false
    /// A page is on screen and no other is on its way in its place.
    private var pageStands = false
    /// Counts what may have changed the page or its address: a picture taken across one is of
    /// neither for certain.
    private(set) var pageChanges = 0
    /// Takes the picture of the page. Tests put their own here.
    var takePicture: (WKWebView, WKSnapshotConfiguration, @escaping @MainActor (UIImage?) -> Void) -> Void = { web, config, done in
        web.takeSnapshot(with: config) { picture, _ in done(picture) }
    }
    /// Puts something up over the page. Tests refuse or delay it here, as UIKit may.
    var putUp: (PreviewBrowser, UIViewController) -> Void = { $0.present($1, animated: true) }
    private let onClose: () -> Void
    /// Go in the address line, with the text typed.
    private let onAddress: (@MainActor (String, PreviewBrowser) -> Void)?
    private var titleStack: UIStackView?
    private var addressField: UITextField?
    private var closed = false
    private(set) var webView: WKWebView?
    private var observers: [NSKeyValueObservation] = []
    /// The pane's view that held the keyboard when the page came up.
    private weak var keyboardHolder: UIResponder?
    /// The load that failed, for Try Again.
    private var failed: URL?
    /// Files on their way, each at its place in the phone's temporary folder.
    private(set) var downloads: [ObjectIdentifier: URL] = [:]
    /// Files that arrived and are to go to the share sheet, the first one first.
    private var files: [SharedFile] = []
    var arrived: [URL] { files.map(\.url) }
    /// What the page asks and waits for an answer to, the first one first: they go before the files.
    private(set) var questions: [PageQuestion] = []
    /// The first question's alert or the first file's share sheet, from when it was asked for until
    /// it went, and whether it was seen up: the system gets a share sheet ready for a moment, or
    /// longer, before it shows.
    private var asked: UIViewController?
    private var askedWasUp = false
    /// Looks since it was asked for that found nothing up, and how often it was asked for again.
    private var looks = 0
    private var tries = 0
    /// A look at whether what was asked for came up, or went, is on its way.
    private var willLook = false

    private let titleLabel = UILabel()
    private let hostLabel = UILabel()
    /// The error page, put together the first time a load fails.
    private let errorView = UIView()
    private let errorTitle = UILabel()
    private let errorDetail = UILabel()
    private var errorBuilt = false
    /// The bars are up with the menu and the arrows in them (`buildItems`).
    private var itemsBuilt = false
    /// The sheet began to appear, and the bars were asked for.
    private var barsAsked = false
    /// What the web view loads once it exists: the page, or a path typed before it did.
    private var firstLoad: URL?
    /// The bar over the page and its buttons (`buildTopBar`).
    private var topBar: UIView?
    private var doneButton: UIButton?
    private var moreButton: UIButton?
    /// What the top bar shows between Done and the menu: the title stack, or the address field.
    private var titleView: UIView?
    /// The line under the top bar, as an opaque navigation bar draws it.
    private var hairline: UIView?
    /// The bar under the page and its buttons (`buildBottomBar`).
    private var bottomBar: UIView?
    private var backButton: UIButton?
    private var forwardButton: UIButton?
    private var reloadButton: UIButton?
    #if DEBUG
    /// Called when the browser is released, for the tests. The shipped class doesn't have it.
    var gone: (@Sendable () -> Void)?
    #endif
    /// Where pages keep their cookies and storage: the app's one store, so a login on a dev
    /// server is still there the next time its page opens.
    static var siteData: @MainActor () -> WKWebsiteDataStore = { .default() }
    /// Copies a link. Tests put their own here.
    var copy: (String) -> Void = { UIPasteboard.general.string = $0 }

    /// The one shown now; it keeps itself alive while up.
    private static var current: PreviewBrowser?

    init(page: PreviewPage, onAddress: (@MainActor (String, PreviewBrowser) -> Void)? = nil, outside: Outside? = nil,
         markup: Markup? = nil, onClose: @escaping () -> Void) {
        self.page = page
        self.onAddress = onAddress
        self.outside = outside
        self.markup = markup
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows the page over `view`'s window. False when there is no window to present from.
    @discardableResult
    static func present(_ page: PreviewPage, over view: UIView?, onAddress: (@MainActor (String, PreviewBrowser) -> Void)? = nil,
                        outside: Outside? = nil, markup: Markup? = nil, onClose: @escaping () -> Void) -> Bool {
        guard var top = view?.window?.rootViewController else { return false }
        let trace = PreviewTrace.begin("present")
        defer { PreviewTrace.end(trace) }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let browser = PreviewBrowser(page: page, onAddress: onAddress, outside: outside, markup: markup, onClose: onClose)
        if let view, let holder = UIResponder.rexCurrentFirstResponder() as? UIView, holder.isDescendant(of: view) {
            browser.keyboardHolder = holder
        }
        // The browser is the sheet: no navigation controller, so no system bar and no bar items
        // (`buildTopBar` says why).
        current = browser
        top.present(browser, animated: true)
        browser.presentationController?.delegate = browser
        return true
    }

    // MARK: View

    override func loadView() {
        let root = BrowserView()
        root.first = { [weak self] in [self?.doneButton, self?.titleView, self?.moreButton].compactMap { $0 } }
        view = root
    }

    /// The sheet's first frame is the sheet alone. Its bars, with the title, the address, Done,
    /// the menu and the arrows, are shown on the turn after, while the sheet has only begun to
    /// rise: laying out bars is most of what a sheet with bars costs over an empty one, and in
    /// the sheet's own first turn it would hold the main thread for both. The web view is the
    /// one costly thing to make, and WebKit makes it on the main thread only, so it is made on
    /// a turn of its own after that, its load starts at once, and it joins the view on the turn
    /// after: the main thread is never held for all of them together. Nothing is made before a
    /// page opens.
    override func viewDidLoad() {
        super.viewDidLoad()
        let trace = PreviewTrace.begin("viewDidLoad")
        defer { PreviewTrace.end(trace) }
        view.backgroundColor = .systemBackground
        errorView.isHidden = true
        PreviewTrace.measure("buildChrome") { buildChrome() }
        refresh()
    }

    /// The turn in which the sheet starts to rise is UIKit's own and the longest of an open, so
    /// nothing of ours is in it: what the bars hold is asked for from inside that turn and made
    /// on the one after.
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard !barsAsked else { return }
        barsAsked = true
        DispatchQueue.main.async { [weak self] in self?.buildItems() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTopBar()
        layoutBar()
        #if DEBUG || BENCH
        if !laidOut {
            laidOut = true
            PreviewTrace.event("firstLayout")
        }
        #endif
    }

    #if DEBUG || BENCH
    private var transitionTrace: PreviewTrace.Interval?
    private var laidOut = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Once: the view appears again each time something shown over it goes.
        if !laidOut { transitionTrace = PreviewTrace.begin("transition") }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PreviewTrace.end(transitionTrace)
        transitionTrace = nil
    }
    #endif

    private func makeWebView() {
        guard !closed, webView == nil else { return }
        let trace = PreviewTrace.begin("makeWebView")
        defer { PreviewTrace.end(trace) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.siteData()
        config.allowsInlineMediaPlayback = true
        config.userContentController.addUserScript(Self.refusesCapture)
        let web = WKWebView(frame: view.bounds, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        webView = web
        web.load(URLRequest(url: firstLoad ?? page.load))
        firstLoad = nil
        DispatchQueue.main.async { [weak self, weak web] in
            if let self, let web { self.attach(web) }
        }
    }

    private func attach(_ web: WKWebView) {
        guard !closed, webView === web else { return }
        let trace = PreviewTrace.begin("attach")
        defer { PreviewTrace.end(trace) }
        web.translatesAutoresizingMaskIntoConstraints = false
        web.allowsBackForwardNavigationGestures = true
        view.insertSubview(web, at: 0)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        observers = [
            web.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            web.observe(\.url) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.pageChanges += 1
                    self?.refresh()
                }
            },
            web.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
            web.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.refresh() } },
        ]
        refresh()
    }

    private func buildChrome() {
        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        hostLabel.font = .preferredFont(forTextStyle: .caption2)
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.textColor = .secondaryLabel
        hostLabel.textAlignment = .center
        hostLabel.lineBreakMode = .byTruncatingMiddle
        let stack = UIStackView(arrangedSubviews: [titleLabel, hostLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.isAccessibilityElement = true
        if onAddress != nil {
            stack.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(editAddress)))
            stack.accessibilityHint = "Edits the address"
            stack.accessibilityTraits = .button
        }
        titleStack = stack
    }

    /// The bars and what they hold, one turn after the sheet: the menu and the arrows are made
    /// here, and both bars are shown with everything in them at once.
    private func buildItems() {
        guard !closed, !itemsBuilt else { return }
        PreviewTrace.measure("buildItems") {
            buildTopBar()
            buildBottomBar()
            itemsBuilt = true
        }
        refresh()
        DispatchQueue.main.async { [weak self] in self?.makeWebView() }
    }

    /// Done, the title over the address, and the menu, over the page, where a navigation bar
    /// has them and looking as its items do. This bar stands in for the navigation bar: on the
    /// iPhone Duo's iOS 27.2 the system draws that bar with a model that a global observer keeps
    /// after the sheet is gone, and with it every item the bar held (Done, the menu's button,
    /// their views and the menu), one set for every page opened. Nothing here is a bar item, so
    /// nothing of it outlives the page. When the system no longer does that, this can be the
    /// navigation controller's bar again.
    private func buildTopBar() {
        // The look of an opaque navigation bar, taken from the system's own appearance.
        let look = UINavigationBarAppearance()
        look.configureWithOpaqueBackground()
        let bar = UIView()
        bar.backgroundColor = look.backgroundColor ?? .systemBackground
        let line = UIView()
        line.backgroundColor = look.shadowColor
        line.isUserInteractionEnabled = false
        bar.addSubview(line)
        let done = topButton(prominent: true, symbol: "checkmark", label: "Done") { $0.done() }
        let more = topButton(prominent: false, symbol: "ellipsis.circle", label: "More", nil)
        more.menu = makeMenu()
        more.showsMenuAsPrimaryAction = true
        if let titleStack { bar.addSubview(titleStack) }
        titleView = titleStack
        // A navigation bar's title grows with the text only up to a point.
        titleStack?.maximumContentSizeCategory = Self.barTextLimit
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (browser: PreviewBrowser, _) in
            browser.updateBarSymbols()
            browser.view.setNeedsLayout()
        }
        // The buttons are the view's own subviews, not the strip's: the iPhone Duo shows them
        // in its vertical bar, over the page.
        view.addSubview(bar)
        view.addSubview(done)
        view.addSubview(more)
        // As a navigation bar does at the largest text sizes: a long press shows a button large.
        view.addInteraction(UILargeContentViewerInteraction())
        doneButton = done
        moreButton = more
        topBar = bar
        hairline = line
        layoutTopBar()
    }

    /// Puts the top bar where a navigation bar is on this shape (`PreviewBarLayout.top`), and
    /// starts the page under it.
    private func layoutTopBar() {
        guard let bar = topBar, let line = hairline, let done = doneButton, let more = moreButton else { return }
        let shape = barShape()
        // The room is counted from the view's top inset, as a navigation bar's is.
        let system = view.safeAreaInsets.top - additionalSafeAreaInsets.top
        let layout = PreviewBarLayout.top(size: view.bounds.size, inset: system, verticalBar: shape.side,
                                          compactHeight: shape.compactHeight, floats: shape.floats, rightToLeft: shape.rightToLeft)
        if abs(additionalSafeAreaInsets.top - layout.height) > 0.5 { additionalSafeAreaInsets.top = layout.height }
        bar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: system + layout.height)
        let pixel = 1 / max(traitCollection.displayScale, 1)
        line.frame = CGRect(x: 0, y: bar.bounds.height, width: bar.bounds.width, height: pixel)
        done.frame = layout.done
        more.frame = layout.more
        guard let title = titleView else { return }
        // Centred on its line as a navigation bar's title is, and never over a button.
        let room = layout.title
        let size: CGSize
        if title === titleStack {
            let fit = title.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            size = CGSize(width: min(fit.width, room.width), height: fit.height)
        } else {
            size = CGSize(width: min(max(200, view.bounds.width - 150), room.width), height: 36)
        }
        // As a navigation bar does, the title keeps its centre and starts on a whole pixel: it
        // grows by what that takes on each side.
        let scale = max(traitCollection.displayScale, 1)
        func span(_ centre: CGFloat, _ length: CGFloat) -> (CGFloat, CGFloat) {
            let start = floor((centre - length / 2) * scale) / scale
            return (start, max(length, 2 * (centre - start)))
        }
        var (x, width) = span(layout.titleCentre.x, size.width)
        let (y, height) = span(layout.titleCentre.y, size.height)
        if x < room.minX || x + width > room.maxX {
            width = size.width
            x = min(max(layout.titleCentre.x - width / 2, room.minX), room.maxX - width)
        }
        title.frame = CGRect(x: x, y: y, width: width, height: height)
    }

    /// What the bars are placed by: the side of the system's vertical bar, the size class,
    /// whether the sheet floats, and the layout direction.
    private func barShape() -> (side: PreviewBarLayout.Side?, compactHeight: Bool, floats: Bool, rightToLeft: Bool) {
        var side: PreviewBarLayout.Side?
        let rightToLeft = traitCollection.layoutDirection == .rightToLeft
        if #available(iOS 27.1, *) {
            switch traitCollection.verticalBarEdge {
            case .leading: side = rightToLeft ? .right : .left
            case .trailing: side = rightToLeft ? .left : .right
            default: side = nil
            }
        }
        let floats = view.window.map { $0.bounds.maxY - view.convert(view.bounds, to: $0).maxY > 1 } ?? false
        return (side, traitCollection.verticalSizeClass == .compact, floats, rightToLeft)
    }

    /// Puts the title stack or the address field between Done and the menu.
    private func showInBar(_ shown: UIView) {
        guard let bar = topBar else { return }
        if titleView !== shown { titleView?.removeFromSuperview() }
        titleView = shown
        bar.addSubview(shown)
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func topButton(prominent: Bool, symbol: String, label: String,
                           _ action: (@MainActor (PreviewBrowser) -> Void)?) -> UIButton {
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) { style = prominent ? .prominentGlass() : .glass() } else { style = prominent ? .filled() : .plain() }
        style.image = barSymbol(symbol)
        style.cornerStyle = .capsule
        let button = UIButton(configuration: style, primaryAction: action.map { action in
            UIAction { [weak self] _ in if let self { action(self) } }
        })
        button.isAccessibilityElement = true
        button.accessibilityLabel = label
        button.accessibilityTraits = .button
        button.showsLargeContentViewer = true
        button.largeContentTitle = label
        return button
    }

    /// A bar item's symbol: the body text's size, 17 points by default, growing with the text up
    /// to the size where a navigation bar stops (`barTextLimit`).
    private func barSymbol(_ name: String) -> UIImage? {
        let size = min(traitCollection.preferredContentSizeCategory, Self.barTextLimit)
        let points = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: size)).pointSize
        guard let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: points, weight: .medium)) else { return nil }
        // On a 3x screen a bar item's symbol sits a sixth of a point right of where the
        // button centres it and a third of a point lower: its alignment rectangle, which the
        // button centres, grows up and to the left by twice that. On a 2x screen they match.
        guard traitCollection.displayScale >= 3 else { return image }
        let a = image.alignmentRectInsets
        return image.withAlignmentRectInsets(UIEdgeInsets(top: a.top - 2.0 / 3, left: a.left - 1.0 / 3, bottom: a.bottom, right: a.right))
    }

    /// The text size a navigation bar's title and items stop growing at.
    private static let barTextLimit = UIContentSizeCategory.extraExtraLarge

    /// Done's and the menu's symbols follow the text size.
    private func updateBarSymbols() {
        for (button, name) in [(doneButton, "checkmark"), (moreButton, "ellipsis.circle")] {
            guard let button, var style = button.configuration else { continue }
            style.image = barSymbol(name)
            button.configuration = style
        }
    }

    /// Back, forward and reload, under the page, where a toolbar has them and looking as its
    /// buttons do. This bar stands in for a `UIToolbar`: on iOS 27.2 a toolbar that has held
    /// items keeps them, their buttons and its model alive after it is gone, about 90 KB of
    /// the app's memory for every page opened (`-portsLoop` measures it). When the system no
    /// longer does that, this can be the navigation controller's toolbar again.
    private func buildBottomBar() {
        let bar = UIView()
        let back = barButton("chevron.backward", "Back") { $0.webView?.goBack() }
        let forward = barButton("chevron.forward", "Forward") { $0.webView?.goForward() }
        let reload = barButton("arrow.clockwise", "Reload") { $0.reload() }
        for button in [back, forward, reload] { bar.addSubview(button) }
        // As a toolbar does at the largest text sizes: a long press shows the button large.
        bar.addInteraction(UILargeContentViewerInteraction())
        backButton = back
        forwardButton = forward
        reloadButton = reload
        bottomBar = bar
        view.addSubview(bar)
        // The iPhone Duo's bar can change sides or go while a page is up.
        if #available(iOS 27.1, *) {
            registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (browser: PreviewBrowser, _) in
                browser.view.setNeedsLayout()
            }
        }
        layoutBar()
    }

    /// Puts the bar and its buttons where a toolbar's are on this shape (`PreviewBarLayout`),
    /// and ends the page above them. Run on every layout: a rotation, a fold, a resized sheet.
    private func layoutBar() {
        guard let bar = bottomBar, let back = backButton, let forward = forwardButton, let reload = reloadButton else { return }
        let shape = barShape()
        let layout = PreviewBarLayout.make(size: view.bounds.size, verticalBar: shape.side, compactHeight: shape.compactHeight,
                                           floats: shape.floats, rightToLeft: shape.rightToLeft)
        // The room is counted from the view's edge; the system's own inset is part of it.
        let system = view.safeAreaInsets.bottom - additionalSafeAreaInsets.bottom
        let added = max(0, layout.room - system)
        if abs(additionalSafeAreaInsets.bottom - added) > 0.5 { additionalSafeAreaInsets.bottom = added }
        let frame = layout.strip ?? layout.back.union(layout.reload)
        bar.frame = frame
        bar.backgroundColor = layout.strip == nil ? .clear : .systemBackground
        for (button, place) in [(back, layout.back), (forward, layout.forward), (reload, layout.reload)] {
            button.frame = place.offsetBy(dx: -frame.minX, dy: -frame.minY)
        }
    }

    private func barButton(_ symbol: String, _ label: String, _ action: @escaping @MainActor (PreviewBrowser) -> Void) -> UIButton {
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) { style = .glass() } else { style = .plain() }
        style.image = UIImage(systemName: symbol)
        // A fixed size, as a toolbar's items have: a symbol that grew with the text size would
        // outgrow its button. The large content viewer shows it bigger.
        style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        style.cornerStyle = .capsule
        let button = UIButton(configuration: style, primaryAction: UIAction { [weak self] _ in
            if let self { action(self) }
        })
        // Said outright: UIKit works these out only while an assistive technology runs.
        button.isAccessibilityElement = true
        button.accessibilityLabel = label
        button.accessibilityTraits = .button
        button.showsLargeContentViewer = true
        button.largeContentTitle = label
        return button
    }

    /// Copy Link and Share, and Open in Browser only while the computer can hand the page to
    /// the phone's browser: looked up each time the menu opens, so the item is never there
    /// without a way to open, and never for a page of another site. Mark Up Page likewise only
    /// while an agent runs on the computer and a page is on screen.
    private func makeMenu() -> UIMenu {
        let fixed = [
            UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { [weak self] _ in self?.copyLink() },
            UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.share() },
        ]
        let mark = UIDeferredMenuElement.uncached { [weak self] done in
            MainActor.assumeIsolated {
                guard let self, self.offersMarkup else { return done([]) }
                done([UIAction(title: "Mark Up Page", image: UIImage(systemName: "pencil.tip.crop.circle")) { [weak self] _ in self?.markUp() }])
            }
        }
        let rows = fixed + (markup == nil ? [] : [mark])
        guard outside != nil else { return UIMenu(children: rows) }
        let out = UIDeferredMenuElement.uncached { [weak self] done in
            // UIKit asks on the main thread, as the menu opens.
            MainActor.assumeIsolated {
                guard let self, self.offersOutside else { return done([]) }
                done([UIAction(title: "Open in Browser", image: UIImage(systemName: "safari")) { [weak self] _ in self?.openOutside() }])
            }
        }
        return UIMenu(children: [out] + rows)
    }

    /// Mark Up Page is in the menu now (tests read it).
    var offersMarkup: Bool { failed == nil && pageStands && webView?.url != nil && markup?.offered() == true }

    /// The page as it is on screen, scrolled and zoomed as it is, becomes a still picture to draw
    /// on. The picture comes a moment after it is asked for, so it counts only when the page and
    /// its address are the same then.
    func markUp() {
        guard offersMarkup, !picturing, let web = webView, let url = web.url else { return }
        // The address a tap or a typed one asked for shows before its page does.
        guard web.backForwardList.currentItem?.url == url else { return say(Messages.pageChanged) }
        picturing = true
        let address = PreviewAddress.onComputer(url, page), change = pageChanges
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = MarkupPicture.width(of: web.bounds.size, scale: traitCollection.displayScale) as NSNumber
        takePicture(web, config) { [weak self, weak web] picture in
            guard let self, !self.closed else { return }
            self.picturing = false
            guard self.pageChanges == change, self.pageStands, self.failed == nil, let web, web === self.webView, web.url == url else {
                return self.say(Messages.pageChanged)
            }
            guard let picture, picture.size.width > 0, picture.size.height > 0 else {
                return self.say("Couldn't take a picture of this page.")
            }
            self.present(PageMarkup(picture: picture) { [weak self] screen, png in
                guard let self else { return }
                self.markup?.send(MarkedPage(address: address, png: png), screen, self)
            }, animated: true)
        }
    }

    /// Open in Browser is in the menu now (tests read it).
    var offersOutside: Bool {
        guard let outside, PreviewAddress.ownRest(failed ?? webView?.url, page) != nil else { return false }
        return outside.offered()
    }

    func openOutside() {
        guard let outside, let rest = PreviewAddress.ownRest(failed ?? webView?.url, page) else { return }
        outside.open(rest) { [weak self] text in self?.say(text) }
    }

    /// What Copy Link and Share give: the address the computer hands out when it does, for the
    /// page on screen, else the address as shown.
    var linkText: String {
        let current = failed ?? webView?.url
        if let rest = PreviewAddress.ownRest(current, page), let handed = outside?.link(rest) { return handed }
        return PreviewAddress.link(current, page)
    }

    private func buildErrorView() {
        guard !errorBuilt else { return }
        errorBuilt = true
        errorView.backgroundColor = .systemBackground
        errorView.frame = view.bounds
        errorView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        errorTitle.font = .preferredFont(forTextStyle: .headline)
        errorTitle.adjustsFontForContentSizeCategory = true
        errorTitle.textAlignment = .center
        errorTitle.numberOfLines = 0
        errorDetail.font = .preferredFont(forTextStyle: .subheadline)
        errorDetail.adjustsFontForContentSizeCategory = true
        errorDetail.textColor = .secondaryLabel
        errorDetail.textAlignment = .center
        errorDetail.numberOfLines = 0
        var style = UIButton.Configuration.tinted()
        style.title = "Try Again"
        style.cornerStyle = .capsule
        let retry = UIButton(configuration: style, primaryAction: UIAction { [weak self] _ in self?.retry() })
        let stack = UIStackView(arrangedSubviews: [errorTitle, errorDetail, retry])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.setCustomSpacing(18, after: errorDetail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        errorView.addSubview(stack)
        // Under both bars: reload is how a failed page is tried again from there.
        if let below = topBar ?? bottomBar { view.insertSubview(errorView, belowSubview: below) } else { view.addSubview(errorView) }
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: errorView.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: errorView.layoutMarginsGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: errorView.layoutMarginsGuide.trailingAnchor, constant: -16),
        ])
    }

    /// The title, the address and the arrows, from the page on screen. WebKit reports its
    /// title, address and history several times a load; only what changed is touched.
    private func refresh() {
        let current = failed ?? webView?.url
        let host = PreviewAddress.display(current, page)
        // A failed load has no title of its own: the page before it must not name it.
        let title = failed == nil ? (webView?.title.flatMap { $0.isEmpty ? nil : $0 } ?? host) : host
        if titleLabel.text != title || hostLabel.text != host {
            titleLabel.text = title
            hostLabel.text = host
            hostLabel.isHidden = title == host
            titleStack?.accessibilityLabel = "\(title), \(host)"
            if titleView === titleStack { view.setNeedsLayout() }
        }
        let back = webView?.canGoBack ?? false, forward = webView?.canGoForward ?? false
        for (button, on) in [(backButton, back), (forwardButton, forward)] {
            guard let button, button.isEnabled != on else { continue }
            button.isEnabled = on
            // Said outright, so VoiceOver hears "dimmed" whatever UIKit works out by itself.
            button.accessibilityTraits = on ? .button : [.button, .notEnabled]
        }
    }

    #if DEBUG
    deinit { gone?() }
    #endif

    // MARK: The address line

    /// The title becomes a field holding the address as shown. Go hands the text on; leaving
    /// the field any other way puts the title back.
    @objc func editAddress() {
        guard onAddress != nil, addressField == nil else { return }
        let field = UITextField()
        field.text = PreviewAddress.editing(failed ?? webView?.url, page)
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.borderStyle = .roundedRect
        field.keyboardType = .URL
        field.returnKeyType = .go
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.smartDashesType = .no
        field.spellCheckingType = .no
        field.clearButtonMode = .whileEditing
        field.accessibilityLabel = "Address"
        field.maximumContentSizeCategory = Self.barTextLimit
        field.delegate = self
        addressField = field
        showInBar(field)
        field.becomeFirstResponder()
    }

    /// The whole address is selected, so typing replaces it, as in Safari. On the next turn:
    /// a selection made while the field takes the keyboard doesn't hold.
    func textFieldDidBeginEditing(_ textField: UITextField) {
        DispatchQueue.main.async { [weak textField] in
            guard let f = textField, f.isFirstResponder else { return }
            f.selectedTextRange = f.textRange(from: f.beginningOfDocument, to: f.endOfDocument)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let text = textField.text ?? ""
        textField.resignFirstResponder()
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { onAddress?(text, self) }
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        guard addressField === textField else { return }
        addressField = nil
        if let titleStack { showInBar(titleStack) }
        refresh()
    }

    /// What `say` showed, newest last (tests read it).
    private(set) var said: [String] = []
    private weak var sayLabel: UIView?

    /// One quiet line over the page for a few seconds: why what was typed opened nothing. The
    /// app's own notices sit under this sheet, where nobody would see them.
    func say(_ text: String) {
        said.append(text)
        guard isViewLoaded else { return }
        sayLabel?.removeFromSuperview()
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        label.textAlignment = .center
        label.numberOfLines = 0
        let pill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
        pill.layer.cornerRadius = 14
        pill.layer.cornerCurve = .continuous
        pill.clipsToBounds = true
        pill.isUserInteractionEnabled = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.contentView.addSubview(label)
        view.addSubview(pill)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: pill.contentView.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -14),
            pill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32),
        ])
        sayLabel = pill
        pill.alpha = 0
        UIView.animate(withDuration: 0.2) { pill.alpha = 1 }
        UIAccessibility.announce(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak pill] in
            UIView.animate(withDuration: 0.3, animations: { pill?.alpha = 0 }, completion: { _ in pill?.removeFromSuperview() })
        }
    }

    /// The same server's page at another path, shown under the address as typed.
    func move(to address: PortAddress) {
        page.shown = address.shown
        page.scheme = address.scheme
        failed = nil
        errorView.isHidden = true
        if let url = PreviewAddress.load(address.rest, page) {
            if let webView { webView.load(URLRequest(url: url)) } else { firstLoad = url }
        }
        refresh()
    }

    // MARK: What the chrome shows (tests read these)

    var shownTitle: String? { titleLabel.text }
    var shownHost: String? { hostLabel.text }
    var shownError: String? { errorView.isHidden ? nil : errorTitle.text }
    var shownReason: String? { errorView.isHidden ? nil : errorDetail.text }
    var editedText: String? { addressField?.text }
    /// Back, forward and reload, once the bars are up.
    var barButtons: [UIButton] { [backButton, forwardButton, reloadButton].compactMap { $0 } }
    /// Done and the menu's button, once the bars are up.
    var topButtons: [UIButton] { [doneButton, moreButton].compactMap { $0 } }
    /// What the top bar shows between them: the title over the address, or the address line.
    var shownTitleView: UIView? { titleView }

    // MARK: Actions

    private func reload() {
        if failed != nil { retry() } else { webView?.reload() }
    }

    private func retry() {
        let url = failed ?? webView?.url ?? page.load
        failed = nil
        errorView.isHidden = true
        webView?.load(URLRequest(url: url))
    }

    func copyLink() {
        copy(linkText)
    }

    private func share() {
        guard let url = URL(string: linkText) else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceItem = moreButton
        present(sheet, animated: true)
    }

    private func done(then: (() -> Void)? = nil) {
        (presentingViewController ?? self).dismiss(animated: true, completion: then)
        finish()
    }

    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        MainActor.assumeIsolated { finish() }
    }

    /// Closes the page as Done does, for a caller that isn't a tap. `then` runs once it is gone.
    /// Without `returningKeyboard` the pane that had the keyboard doesn't get it back: another is
    /// about to take it.
    func close(returningKeyboard: Bool = true, then: (() -> Void)? = nil) {
        if !returningKeyboard { keyboardHolder = nil }
        done(then: then)
    }

    /// The page is gone: the web view is let go, so its process can end, and the forward closes.
    private func finish() {
        guard !closed else { return }
        closed = true
        observers = []
        if let web = webView {
            web.stopLoading()
            web.navigationDelegate = nil
            web.uiDelegate = nil
            web.removeFromSuperview()
        }
        webView = nil
        for file in downloads.values { Self.remove(file) }
        downloads = [:]
        // One in a share sheet goes when that sheet is done, or gone.
        files = []
        asked = nil
        // The page still waits for these answers, and WebKit with it.
        for question in questions { question.cancel() }
        questions = []
        onClose()
        if Self.current === self { Self.current = nil }
        if let holder = keyboardHolder { Self.giveKeyboardBack(to: holder, tries: 20) }
    }

    /// Once the page is gone (Done calls `finish` before the page slides away), the pane takes
    /// the keyboard again, unless something else took it or the pane left the screen meanwhile.
    static func giveKeyboardBack(to holder: UIResponder, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak holder] in
            guard let view = holder as? UIView, let window = view.window, !view.isFirstResponder,
                  UIResponder.rexCurrentFirstResponder() == nil else { return }
            if window.rootViewController?.presentedViewController != nil {
                if tries > 0 { giveKeyboardBack(to: view, tries: tries - 1) }
                return
            }
            _ = view.becomeFirstResponder()
        }
    }

    // MARK: Loads

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pageStands = false
        pageChanges += 1
        failed = nil
        errorView.isHidden = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageStands = true
        pageChanges += 1
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // The page before it, if there was one, is still on screen (`failed` says when not).
        pageStands = webView.backForwardList.currentItem != nil
        pageChanges += 1
        show(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        show(error)
    }

    /// The error page, in the app's own words: the address as the user knows it, never the one
    /// that loads underneath.
    private func show(_ error: Error) {
        guard PreviewAddress.showsError(error) else { return }
        pageChanges += 1
        let e = error as NSError
        failed = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView?.url ?? page.load
        buildErrorView()
        errorTitle.text = PreviewAddress.errorTitle(failed, page)
        errorDetail.text = Self.reason(e)
        errorView.isHidden = false
        refresh()
    }

    /// Why a load failed, in a few words that name no address.
    static func reason(_ e: NSError) -> String {
        guard e.domain == NSURLErrorDomain else { return "The page didn't load." }
        switch e.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost: return "Nothing answered there. Is it still running?"
        case NSURLErrorTimedOut: return "It took too long to answer."
        case NSURLErrorNotConnectedToInternet: return "This \(DeviceWord.current) is offline."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            return "Its secure connection couldn't be trusted."
        default: return "The page didn't load."
        }
    }

    // These three answer through WebKit's handler and are not `async`: a page waits for each answer,
    // and an `async` one first waits for a thread of the pool that all tasks share. While that pool
    // stood still, a page that had arrived ran into WebKit's 60 s and showed as too slow.

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { return decisionHandler(.download) }
        decisionHandler(PreviewAddress.loads(action.request.url) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        guard response.isForMainFrame else { return decisionHandler(.allow) }
        decisionHandler(PreviewAddress.isDownload(canShow: response.canShowMIMEType, disposition: disposition) ? .download : .allow)
    }

    /// A link for a new window or tab opens here: there is one view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, PreviewAddress.loads(action.request.url) { webView.load(action.request) }
        return nil
    }

    // MARK: Camera and microphone

    /// A page never gets the camera or the microphone: the page's call fails as if the person had
    /// said no. WebKit asks iOS's own question for the app before it asks the delegate below, so
    /// the call is refused in the page first and nobody is asked for nothing. A file field that
    /// takes a photo or a video is another way, the person's own tap, and still works.
    static let refusesCapture = WKUserScript(source: """
        if (window.MediaDevices) MediaDevices.prototype.getUserMedia = function () {
            return Promise.reject(new DOMException("Permission denied", "NotAllowedError"));
        };
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false)

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        .deny
    }

    // MARK: Sign-in

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              challenge.previousFailureCount < 3 else { return (.performDefaultHandling, nil) }
        let host = PreviewAddress.display(webView.url, page)
        return await withCheckedContinuation { answer in
            let alert = UIAlertController(title: "Sign in to \(host)", message: challenge.protectionSpace.realm, preferredStyle: .alert)
            alert.addTextField { $0.placeholder = "Name"; $0.autocapitalizationType = .none; $0.autocorrectionType = .no; $0.textContentType = .username }
            alert.addTextField { $0.placeholder = "Password"; $0.isSecureTextEntry = true; $0.textContentType = .password }
            let question = PageQuestion(alert) { answer.resume(returning: (.cancelAuthenticationChallenge, nil)) }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak question] _ in question?.cancel() })
            alert.addAction(UIAlertAction(title: "Sign In", style: .default) { [weak alert, weak question] _ in
                let user = alert?.textFields?.first?.text ?? "", password = alert?.textFields?.last?.text ?? ""
                question?.answered {
                    answer.resume(returning: (.useCredential, URLCredential(user: user, password: password, persistence: .forSession)))
                }
            })
            ask(question)
        }
    }

    // MARK: Page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            let question = PageQuestion(alert) { done.resume() }
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak question] _ in question?.cancel() })
            ask(question)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await withCheckedContinuation { done in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            let question = PageQuestion(alert) { done.resume(returning: false) }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak question] _ in question?.cancel() })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak question] _ in question?.answered { done.resume(returning: true) } })
            ask(question)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            let question = PageQuestion(alert) { done.resume(returning: nil) }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak question] _ in question?.cancel() })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert, weak question] _ in
                question?.answered { done.resume(returning: alert?.textFields?.first?.text ?? "") }
            })
            ask(question)
        }
    }

    // MARK: What waits to come up over the page

    /// The page stands still until it has its answer, so none may get lost.
    private func ask(_ question: PageQuestion) {
        guard !closed else { return question.cancel() }
        questions.append(question)
        showNext()
    }

    /// One thing at a time is over the page: what the page asks, and a file that arrived, wait
    /// under each other, the menu, a share sheet and Mark Up Page until that has gone. UIKit drops
    /// what is asked for meanwhile, also when the other thing was asked for first and isn't up yet,
    /// and tells the view below neither that nor when something over it goes. So while something
    /// waits, this looks again a few times a second.
    ///
    /// UIKit can also refuse with nothing else over the page. What isn't up after `patience` looks is
    /// asked for again, `mostTries` times in all; then a question is answered as cancelled.
    private func showNext() {
        guard !closed else { return }
        if let up = asked {
            if presentedViewController === up {
                askedWasUp = true
            } else if askedWasUp {
                return gone(up)
            } else if presentedViewController != nil {
                asked = nil
            } else if UIApplication.shared.applicationState != .background {
                looks += 1
                if looks >= Self.patience(for: up) {
                    tries += 1
                    if tries >= Self.mostTries { return giveUp(up) }
                    asked = nil
                }
            }
        }
        if asked == nil, presentedViewController == nil,
           let next: UIViewController = questions.first?.alert ?? files.first.map({ shareSheet($0) }) {
            asked = next
            looks = 0
            // An alert UIKit took but still holds back must not be asked for twice: that is an exception.
            if next.presentingViewController == nil { putUp(self, next) }
            askedWasUp = presentedViewController === next
        }
        // A share sheet says itself when it is done: up, with nothing behind it, there is nothing
        // to look for. A question's alert can go without a tap on it.
        let sharesLast = askedWasUp && asked is UIActivityViewController && files.count == 1
        guard !willLook, !questions.isEmpty || !(files.isEmpty || sharesLast) else { return }
        willLook = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.willLook = false
            self?.showNext()
        }
    }

    static let mostTries = 3

    /// Two seconds for an alert, which comes up at once or not at all, and ten for a share sheet,
    /// which the system gets ready first.
    private static func patience(for up: UIViewController) -> Int { up is UIActivityViewController ? 40 : 8 }

    private func giveUp(_ up: UIViewController) {
        if up is UIActivityViewController { say(Messages.downloadFailed) }
        gone(up)
    }

    private func shareSheet(_ file: SharedFile) -> UIViewController {
        let sheet = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceItem = moreButton
        // The sheet holds the file until it is done, also when the browser closed or went on.
        sheet.completionWithItemsHandler = { [weak self, weak sheet] _, _, _, _ in
            file.remove()
            guard let self else { return }
            // Also by a sheet that came up so late that another was asked for.
            self.files.removeAll { $0 === file }
            if let sheet, sheet === self.asked { self.asked = nil }
            self.next()
        }
        return sheet
    }

    /// The question or the file that was up is done with: the next one's turn.
    private func gone(_ up: UIViewController) {
        guard up === asked else { return }
        asked = nil
        if let i = questions.firstIndex(where: { $0.alert === up }) {
            let question = questions.remove(at: i)
            // A tapped button gives its answer as the alert goes; one that went without gets it here.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { question.cancel() }
        } else if !files.isEmpty {
            files.removeFirst()
        }
        next()
    }

    private func next() {
        if asked == nil {
            askedWasUp = false
            tries = 0
        }
        showNext()
    }

    // MARK: Downloads

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        completionHandler(place(for: ObjectIdentifier(download), named: suggestedFilename))
    }

    func downloadDidFinish(_ download: WKDownload) { finished(ObjectIdentifier(download)) }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) { failed(ObjectIdentifier(download)) }

    // What the three do. They take the download's identity, because nothing but WebKit can make a download:
    // a test that is not about WebKit's part hands its file over here.

    /// Where the file goes: a folder of its own.
    func place(for download: ObjectIdentifier, named suggestedFilename: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            say(Messages.downloadFailed)
            return nil
        }
        let name = (suggestedFilename as NSString).lastPathComponent
        let file = folder.appendingPathComponent(name.isEmpty ? "download" : name)
        downloads[download] = file
        return file
    }

    /// The file goes to the share sheet, and leaves the phone's temporary folder with it.
    func finished(_ download: ObjectIdentifier) {
        guard let file = downloads.removeValue(forKey: download) else { return }
        guard !closed else { return Self.remove(file) }
        files.append(SharedFile(file))
        showNext()
    }

    private static func remove(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    func failed(_ download: ObjectIdentifier) {
        if let file = downloads.removeValue(forKey: download) { Self.remove(file) }
        guard !closed else { return }
        say(Messages.downloadFailed)
    }
}

/// Something a page asks (an alert, a confirm, a prompt, the sign-in form) and stands still for. It is answered
/// once: by the button tapped, or as cancelled when its alert went without one or the browser closed.
@MainActor
final class PageQuestion {
    let alert: UIAlertController
    private var cancelled: (() -> Void)?

    init(_ alert: UIAlertController, cancelled: @escaping () -> Void) {
        self.alert = alert
        self.cancelled = cancelled
    }

    func answered(_ answer: () -> Void) {
        guard cancelled != nil else { return }
        cancelled = nil
        answer()
    }

    func cancel() {
        guard let cancelled else { return }
        answered(cancelled)
    }
}

/// A file that arrived, in a folder of its own in the phone's temporary folder. It is deleted once: when
/// its share sheet says it is done, or when neither the browser nor a sheet holds it any more.
@MainActor
private final class SharedFile {
    let url: URL
    private var removed = false

    init(_ url: URL) { self.url = url }

    func remove() {
        guard !removed else { return }
        removed = true
        Self.delete(url)
    }

    deinit {
        if !removed { Self.delete(url) }
    }

    private nonisolated static func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// The browser's view. VoiceOver reads the top bar first, as it reads a navigation bar: Done,
/// the title, the menu; then the rest in the order UIKit gives it. Done and the menu are the
/// view's own subviews (the iPhone Duo shows them in its vertical bar, under the strip).
private final class BrowserView: UIView {
    var first: () -> [UIView] = { [] }

    override var accessibilityElements: [Any]? {
        get {
            let top = first()
            guard !top.isEmpty else { return nil }
            let rest = subviews.filter { view in !view.isHidden && view.alpha > 0 && !top.contains { $0 === view || $0.superview === view } }
            return top + rest
        }
        set {}
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
}
