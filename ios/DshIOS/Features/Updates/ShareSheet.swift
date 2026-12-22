// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Handing the finished IPA to the rest of iOS.
//
// The user is expected to open the share sheet, tap SideStore / AltStore /
// Sideloadly / Files / AirDrop, and re-sign the build themselves — there is no
// App Store install path for this app (docs/INSTALL.md). So the share sheet is a
// first-class part of the update flow, not an afterthought:
// * `ShareSheet` is the `UIActivityViewController` wrapper SwiftUI presents
//   automatically once the file is verified and moved into place;
// * `DocumentInteractionPresenter` / `FilesPresenter` expose the
//   `UIDocumentInteractionController` "Open in…" menu (and a Files-visible copy)
//   for when the user dismissed the share sheet.

import SwiftUI
import UIKit

// MARK: - Share item

/// One file offered to the system share sheet. `Identifiable` so it can drive
/// `.sheet(item:)`, and `Equatable` so repeated `share()` calls are cheap.
struct ShareItem: Identifiable, Equatable {
    let id: UUID
    let url: URL
    var title: String?

    init(url: URL, title: String? = nil) {
        self.id = UUID()
        self.url = url
        self.title = title
    }

    static func == (lhs: ShareItem, rhs: ShareItem) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Activity sheet

/// SwiftUI wrapper around `UIActivityViewController`.
///
/// iPad: a popover needs an anchor or UIKit throws, so the controller's own view
/// is used as the source rect. The update flow presents this in a sheet, which
/// is a form sheet on iPad — the anchor is a safety net for any other caller.
@MainActor
struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    var onComplete: (() -> Void)?

    init(activityItems: [Any], onComplete: (() -> Void)? = nil) {
        self.activityItems = activityItems
        self.onComplete = onComplete
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            // UIKit calls this on an arbitrary queue; hop back before touching
            // view state.
            guard let onComplete else { return }
            DispatchQueue.main.async {
                onComplete()
            }
        }
        configurePopover(for: controller)
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        configurePopover(for: controller)
    }

    private func configurePopover(for controller: UIActivityViewController) {
        guard let popover = controller.popoverPresentationController else { return }
        guard let view = controller.view else { return }
        popover.sourceView = view
        popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        popover.permittedArrowDirections = []
    }
}

// MARK: - Document interaction

/// SwiftUI wrapper that presents `UIDocumentInteractionController`'s options menu
/// ("在文件中显示 / 拷贝到… / 用其他 App 打开") for one file.
///
/// `UIActivityViewController` is the right tool for a fresh share; this one is
/// the "the file is already on disk, let me hand it to a signing app or Files"
/// path.
@MainActor
struct DocumentInteractionPresenter: UIViewControllerRepresentable {
    let url: URL
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> DocumentInteractionHostController {
        let controller = DocumentInteractionHostController()
        controller.fileURL = url
        controller.onDismiss = onDismiss
        return controller
    }

    func updateUIViewController(_ controller: DocumentInteractionHostController, context: Context) {
        controller.fileURL = url
        controller.onDismiss = onDismiss
    }
}

/// A zero-sized view controller whose only job is to own and present a
/// `UIDocumentInteractionController` (which is not itself a view controller).
final class DocumentInteractionHostController: UIViewController, UIDocumentInteractionControllerDelegate {
    var fileURL: URL?
    var onDismiss: (() -> Void)?

    private var interaction: UIDocumentInteractionController?
    private var didPresent = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didPresent, let fileURL else { return }
        didPresent = true

        let interaction = UIDocumentInteractionController(url: fileURL)
        interaction.name = fileURL.lastPathComponent
        interaction.delegate = self
        self.interaction = interaction

        if !interaction.presentOptionsMenu(from: view.bounds, in: view, animated: true) {
            finish()
        }
    }

    func documentInteractionControllerDidDismissOptionsMenu(_ controller: UIDocumentInteractionController) {
        finish()
    }

    private func finish() {
        interaction = nil
        onDismiss?()
    }
}

// MARK: - Open in Files

/// Presents the system "Open in / Save to Files" path for a downloaded IPA.
///
/// Two steps on purpose:
/// 1. copy the file into `Documents/Updates/` — `UIFileSharingEnabled` only
///    exposes `Documents`, so this is what makes the IPA browsable in the Files
///    app after the share sheet was dismissed;
/// 2. present `UIDocumentInteractionController`'s options menu from the top view
///    controller, where "存储到“文件”" and third-party signing apps appear.
@MainActor
enum FilesPresenter {
    /// Controllers are not retained by UIKit; keep the newest one alive while
    /// its menu is up.
    private static var retained: [UIDocumentInteractionController] = []

    /// Returns the Files-visible copy of `url` (or `nil` when there is no window).
    @discardableResult
    static func reveal(_ url: URL) -> URL? {
        let exportURL = (try? UpdateFileStore.exportToDocuments(url)) ?? url
        guard let presenter = topViewController() else { return exportURL }

        retained.removeAll()
        let controller = UIDocumentInteractionController(url: exportURL)
        controller.name = exportURL.lastPathComponent
        retained = [controller]

        let sourceRect = CGRect(
            x: presenter.view.bounds.midX,
            y: presenter.view.bounds.midY,
            width: 0,
            height: 0
        )
        _ = controller.presentOptionsMenu(from: sourceRect, in: presenter.view, animated: true)
        return exportURL
    }

    /// The controller currently on top of everything (sheet, alert, …).
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var controller = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
}
