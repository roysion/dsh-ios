// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The system document picker as a sheet.
//
// `.fileImporter` driven by a Menu action never calls back: the menu's view is torn
// down the instant its action runs, and the modifier that owns the completion
// closure goes with it. The picker still appears, the reader picks a file, taps
// 打开… and nothing happens — no chip, no error, nothing to report. A representable
// keeps the delegate (and therefore the callback) alive for as long as the sheet is
// on screen, which is the whole fix.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Multi-select document picker, presented as a sheet.
struct DocumentPicker: UIViewControllerRepresentable {
    /// Whether several documents may be picked at once.
    var allowsMultipleSelection = true
    /// Called once with the picked URLs (copies inside the app's container).
    var onPick: ([URL]) -> Void
    /// Called when the reader backs out, so the caller can clear its sheet flag.
    var onCancel: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // `asCopy` hands over the app's own copy: the URLs stay readable after the
        // picker closes, without an open security scope.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    /// Holds the callbacks and forwards the delegate's results.
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            // The picker dismisses itself, but the sheet that hosts it is driven by a
            // binding only this callback can clear.
            onCancel()
        }
    }
}
