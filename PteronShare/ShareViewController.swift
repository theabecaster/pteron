import GlanceModel
import notify
import SwiftUI
import UIKit

/// Pteron in another app's share sheet. It copies what is shared into the App Group, lets the
/// person pick an agent, and leaves the item for the app, which puts it in that agent's draft
/// (docs/architecture.md, Share to Pteron). It sends nothing and can't open the app.
final class ShareViewController: UIViewController {
    private let model = ShareModel()
    private let id = UUID()
    private var box: ShareBox?
    /// The item's folder until it is the app's.
    private var folder: URL?
    private var content = ShareLoader.Content()
    private var loading: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        model.add = { [weak self] in self?.add() }
        model.cancel = { [weak self] in self?.cancel() }
        model.readList = { await Task.detached(priority: .userInitiated) { ShareBox.shared()?.targets() }.value }
        for name in [Notification.Name.NSExtensionHostWillEnterForeground, .NSExtensionHostDidBecomeActive] {
            NotificationCenter.default.addObserver(self, selector: #selector(cameToFront), name: name, object: nil)
        }
        let host = UIHostingController(rootView: ShareScreen(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        loading = Task { [weak self] in await self?.load() }
    }

    @objc private func cameToFront() {
        Task { await model.askAgain() }
    }

    /// Also when the sheet was dragged away: what wasn't added leaves no copy.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !model.isAdding else { return }
        discard()
    }

    private func load() async {
        let (box, targets, palette) = await Task.detached(priority: .userInitiated) {
            let box = ShareBox.shared()
            box?.sweep()
            return (box, box?.targets(), GlanceStore.shared()?.read().snapshot?.palette ?? .standard)
        }.value
        guard !Task.isCancelled else { return }
        self.box = box
        model.palette = palette
        model.now = Date()
        model.targets = targets
        model.listRead = true
        // Nothing to pick from: nothing is copied.
        guard let box, ShareTargets.hint(targets) == nil else { return }
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        do {
            let folder = try box.begin(id)
            self.folder = folder
            content = try await ShareLoader(box: box, folder: folder)
                .load(items.map { .init(providers: $0.attachments ?? [], note: $0.attributedContentText?.string) })
            guard !Task.isCancelled else { return }
            model.what = ShareModel.What(text: content.text, link: content.link, files: content.files)
            model.phase = .ready
        } catch {
            guard !Task.isCancelled else { return }
            fail(error)
        }
    }

    private func fail(_ error: any Error) {
        discard()
        model.phase = .failed((error as? ShareProblem ?? .unreadable).text)
    }

    private func add() {
        guard model.canAdd, let box, let folder else { return }
        let row = model.selected
        let item = SharedItem(id: id, made: Date(), target: row, message: model.message, text: content.text, link: content.link,
                              files: content.files)
        model.trouble = nil
        model.phase = .adding(row)
        Task {
            // The person picks in the app instead, and taps Add again.
            if await model.askAgain(), row != nil {
                model.phase = .ready
                if view.window == nil { discard() }
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) { try box.commit(item, in: folder) }.value
            } catch {
                // Swept away meanwhile: nobody is left to try again.
                guard view.window != nil, model.tryAgain(after: error) else { return fail(error) }
                return UIAccessibility.post(notification: .announcement, argument: model.trouble)
            }
            self.folder = nil
            // For the app beside the share sheet; one that isn't running looks when it opens.
            notify_post(ShareBox.addedNote)
            await model.askAgain()
            model.phase = .added(row)
            UIAccessibility.post(notification: .announcement, argument: model.addedText)
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 3.5 : 1.2))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func cancel() {
        discard()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private func discard() {
        loading?.cancel()
        guard let folder else { return }
        self.folder = nil
        try? FileManager.default.removeItem(at: folder)
    }
}
