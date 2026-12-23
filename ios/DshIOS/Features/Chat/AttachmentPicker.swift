// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Attachment picking: PhotosPicker for images, the document picker for files.
//
// The picker hands the core layer `ChatAttachment` values with either in-memory
// `data` (images) or a staged file `url` (files copied into the app's temp
// directory, so the security-scoped URL can go away). Whether an image goes
// inline or through `fileUploads/upload` is the core's decision — the UI never
// uploads anything itself.

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Compact strip of pending attachments with size and a remove button.
struct AttachmentStrip: View {
    @Binding var attachments: [ChatAttachment]
    var isEnabled: Bool = true

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DshSpacing.s) {
                ForEach(attachments) { attachment in
                    attachmentChip(attachment)
                }
            }
            .padding(.horizontal, DshSpacing.l)
            .padding(.vertical, DshSpacing.xs)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("待发送的附件，共 \(attachments.count) 个")
    }

    private func attachmentChip(_ attachment: ChatAttachment) -> some View {
        HStack(spacing: DshSpacing.xs) {
            Image(systemName: attachment.kind == .image ? "photo" : "doc")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(attachment.name)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .leading)
                Text(byteCount(attachment.byteCount))
                    .font(DshFont.monoCaption2)
                    .foregroundColor(DshColor.textTertiary)
            }

            if isEnabled {
                Button {
                    attachments.removeAll { $0.id == attachment.id }
                    AttachmentStaging.discard(attachment)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        // 44 pt: the HIG minimum, and this is a control people hit
                        // one-handed while holding the phone.
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除附件 \(attachment.name)")
            }
        }
        .padding(.horizontal, DshSpacing.s)
        .padding(.vertical, 6)
        .background(DshColor.well)
        .clipShape(Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("附件 \(attachment.name)，\(byteCount(attachment.byteCount))")
    }

    private func byteCount(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

/// The composer's "+" button: a menu with Photos and Files, doing the loading.
struct AttachmentPicker: View {
    @Binding var attachments: [ChatAttachment]
    var isEnabled: Bool = true
    var onError: (String) -> Void = { _ in }

    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var isImportingFile = false
    @State private var isLoading = false

    var body: some View {
        Menu {
            PhotosPicker(
                selection: $photoSelection,
                maxSelectionCount: 8,
                matching: .images,
                photoLibrary: .shared()
            ) {
                Label("从照片选择", systemImage: "photo.on.rectangle")
            }

            Button {
                isImportingFile = true
            } label: {
                Label("从文件选择", systemImage: "folder")
            }
        } label: {
            ZStack {
                if isLoading {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundColor(isEnabled ? DshColor.accent : DshColor.textTertiary)
                }
            }
            .frame(width: 44, height: 44)
        }
        .disabled(!isEnabled || isLoading)
        .accessibilityLabel("添加图片或文件")
        .onChange(of: photoSelection) { items in
            guard !items.isEmpty else { return }
            loadPhotos(items)
        }
        .fileImporter(
            isPresented: $isImportingFile,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
    }

    // MARK: Photos

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        isLoading = true
        Task {
            var loaded: [ChatAttachment] = []
            for item in items {
                do {
                    guard let raw = try await item.loadTransferable(type: Data.self) else {
                        onError("有一张图片无法读取。")
                        continue
                    }
                    // A camera-roll photo arrives as HEIC, which the Host's image
                    // branch does not accept (png/jpeg/webp/gif only). Re-encode
                    // anything else to JPEG so it is accepted as an image instead
                    // of being rejected on the first real device.
                    let type = item.supportedContentTypes.first
                    let declared = (type?.preferredMIMEType ?? "image/jpeg").lowercased()
                    let data: Data
                    let mediaType: String
                    let ext: String
                    if SessionApi.hostImageMediaTypes.contains(declared) {
                        data = raw
                        mediaType = declared
                        ext = type?.preferredFilenameExtension ?? "jpg"
                    } else if let image = UIImage(data: raw), let jpeg = image.jpegData(compressionQuality: 0.85) {
                        data = jpeg
                        mediaType = "image/jpeg"
                        ext = "jpg"
                    } else {
                        onError("有一张图片的格式无法转换，已跳过。")
                        continue
                    }
                    loaded.append(
                        ChatAttachment(
                            id: UUID().uuidString,
                            kind: .image,
                            name: "图片-\(loaded.count + 1).\(ext)",
                            mediaType: mediaType,
                            byteCount: data.count,
                            data: data,
                            url: nil
                        )
                    )
                } catch {
                    onError("图片读取失败：\(error.localizedDescription)")
                }
            }
            let finished = loaded
            await MainActor.run {
                attachments.append(contentsOf: finished)
                photoSelection = []
                isLoading = false
            }
        }
    }

    // MARK: Files

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            var loaded: [ChatAttachment] = []
            for url in urls {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer {
                    if didAccess {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    // Copy into our own temp directory: the security-scoped URL
                    // stops being valid as soon as the picker's scope ends, and
                    // the core may upload it later.
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(url.pathExtension.isEmpty ? "bin" : url.pathExtension)
                    try FileManager.default.copyItem(at: url, to: destination)

                    let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? 0
                    let type = UTType(filenameExtension: url.pathExtension)

                    loaded.append(
                        ChatAttachment(
                            id: UUID().uuidString,
                            kind: .file,
                            name: url.lastPathComponent,
                            mediaType: type?.preferredMIMEType,
                            byteCount: size,
                            data: nil,
                            url: destination
                        )
                    )
                } catch {
                    onError("文件读取失败：\(error.localizedDescription)")
                }
            }
            attachments.append(contentsOf: loaded)
        case .failure(let error):
            onError("选择文件失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - Staging

/// Staged file attachments live in the app's temporary directory, because the
/// picker's security-scoped URL stops being valid the moment its scope ends. iOS
/// never reclaims app temp on its own, and nothing used to delete these, so every
/// file ever sent stayed on disk until the app was removed.
enum AttachmentStaging {
    /// Removes the staged copy behind one attachment. Anything outside our temp
    /// directory is left alone, so a picker URL can be passed safely.
    static func discard(_ attachment: ChatAttachment) {
        guard let url = attachment.url,
              url.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Sweeps leftovers from earlier launches. Only UUID-named entries are ours:
    /// the staging scheme is `UUID().uuidString` plus the original extension.
    static func discardAll() {
        let directory = FileManager.default.temporaryDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items where UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: item)
        }
    }
}
