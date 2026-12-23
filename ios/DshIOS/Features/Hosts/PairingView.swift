// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Pairing: scan the host's QR code, paste a pairing link, or type origin + code.
//
// The QR reader is an `AVCaptureSession` wrapped in a `UIViewRepresentable`
// (`QRScannerController` owns the session off the main thread). Pairing itself
// is one call — `HostStore.pair(_:label:)` — which persists the `HostCredential`
// in the Keychain; the UI never sees a token.
//
// Error copy is mapped centrally in `DshError.userTitle/userMessage`
// (PAIRING_CLOSED / PAIRING_INVALID / RATE_LIMITED / UNAUTHENTICATED).

import AVFoundation
import SwiftUI
import UIKit

// MARK: - Mode

enum PairingMode: String, CaseIterable, Identifiable {
    case scan
    case paste
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .scan: return "扫码"
        case .paste: return "链接"
        case .manual: return "手动"
        }
    }

    var systemImage: String {
        switch self {
        case .scan: return "qrcode.viewfinder"
        case .paste: return "link"
        case .manual: return "keyboard"
        }
    }
}

// MARK: - Screen

struct PairingView: View {
    @ObservedObject var store: HostStore

    let initialLink: PairingLink?
    let initialMode: PairingMode
    let prefillOrigin: URL?
    let onPaired: (HostRef) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = QRScannerController()

    @State private var mode: PairingMode
    @State private var pastedText = ""
    @State private var manualOrigin: String
    @State private var manualCode = ""
    @State private var deviceLabel = "iPhone"
    @State private var isPairing = false
    @State private var failure: PairingFailure?
    @State private var validationMessage: String?
    @State private var didBindScanner = false

    struct PairingFailure: Identifiable {
        let id = UUID()
        let error: DshError
    }

    init(
        store: HostStore,
        initialLink: PairingLink?,
        initialMode: PairingMode,
        prefillOrigin: URL?,
        onPaired: @escaping (HostRef) -> Void
    ) {
        self.store = store
        self.initialLink = initialLink
        self.initialMode = initialMode
        self.prefillOrigin = prefillOrigin
        self.onPaired = onPaired
        // A deep link or a "re-pair this host" tap lands on the confirm card
        // rather than pairing silently.
        _mode = State(initialValue: initialLink != nil ? .paste : initialMode)
        _pastedText = State(initialValue: initialLink?.url.absoluteString ?? "")
        _manualOrigin = State(initialValue: prefillOrigin?.absoluteString ?? "")
    }

    // MARK: Body

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DshSpacing.l) {
                    modePicker

                    Group {
                        switch mode {
                        case .scan:
                            scanSection
                        case .paste:
                            pasteSection
                        case .manual:
                            manualSection
                        }
                    }

                    deviceSection

                    if let validationMessage {
                        inlineWarning(validationMessage)
                    }

                    if let failure {
                        ErrorBanner(error: failure.error, onRetry: {
                            retry()
                        }, onDismiss: {
                            self.failure = nil
                        })
                    }
                }
                .padding(DshSpacing.l)
                .frame(maxWidth: DshMetrics.readableWidth)
                .frame(maxWidth: .infinity)
            }
            .background(DshColor.groupedCanvas)
            .navigationTitle("添加主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isPairing)
                }
            }
            .interactiveDismissDisabled(isPairing)
            .overlay {
                if isPairing {
                    pairingOverlay
                }
            }
            .onAppear(perform: handleAppear)
            .onDisappear {
                scanner.stop()
            }
            .onChange(of: mode) { newMode in
                validationMessage = nil
                if newMode == .scan {
                    if scanner.permissionDenied || scanner.unavailable {
                        // Keep the fallback visible; no point restarting a dead camera.
                    } else {
                        scanner.start()
                    }
                } else {
                    scanner.stop()
                }
            }
            // Watchdog: if store.pair/addManual never returns (half-dead
            // host, hung socket), `isPairing` would stay true — the overlay
            // spins forever and `interactiveDismissDisabled` traps the sheet.
            // The `.task(id:)` restarts when isPairing flips, so one watchdog
            // covers both pairing paths that share the flag.
            .task(id: isPairing) {
                guard isPairing else { return }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard isPairing else { return }
                isPairing = false
                validationMessage = "配对超时：主机没有回应。请确认主机在运行、地址正确，然后重试。"
                DiagnosticsLog.shared.record("pairing", "pair timeout")
            }
        }
    }

    // MARK: Sections

    private var modePicker: some View {
        Picker("配对方式", selection: $mode) {
            ForEach(PairingMode.allCases) { mode in
                Label(mode.title, systemImage: mode.systemImage).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("配对方式")
    }

    @ViewBuilder
    private var scanSection: some View {
        VStack(alignment: .leading, spacing: DshSpacing.m) {
            if scanner.permissionDenied {
                cameraDeniedCard
            } else if scanner.unavailable {
                cameraUnavailableCard
            } else {
                ZStack {
                    QRScannerView(controller: scanner)
                        .frame(height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))

                    scanReticle

                    if !scanner.running {
                        VStack(spacing: DshSpacing.s) {
                            ProgressView()
                            Text("正在启动相机…")
                                .font(DshFont.caption)
                                .foregroundColor(.white)
                        }
                        .padding(DshSpacing.m)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("相机取景器")
                .accessibilityHint("将主机配对面板上的二维码对准取景框")

                Text("对准主机配对面板上的二维码。识别后会先让你确认，再写入设备凭据。")
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    mode = .paste
                } label: {
                    Label("用链接配对", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var scanReticle: some View {
        RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
            .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
            .frame(width: 200, height: 200)
            .overlay(
                RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.25), lineWidth: 4)
                    .frame(width: 204, height: 204)
            )
            .accessibilityHidden(true)
    }

    private var cameraDeniedCard: some View {
        DshCard(tone: .attention, title: "相机不可用", subtitle: "没有相机权限，无法扫码") {
            Text("可以在系统设置里允许 DSH 使用相机，或者改用链接 / 手动配对。")
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DshSpacing.s) {
                Button("打开设置") {
                    openSystemSettings()
                }
                .buttonStyle(.bordered)
                Button("改用链接") {
                    mode = .paste
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var cameraUnavailableCard: some View {
        DshCard(tone: .attention, title: "找不到相机", subtitle: "这台设备没有可用的视频输入") {
            Text("模拟器或受限设备上无法扫码，请改用链接或手动配对。")
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
            Button("改用链接") {
                mode = .paste
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var pasteSection: some View {
        VStack(alignment: .leading, spacing: DshSpacing.m) {
            DshCard(tone: .neutral, title: "粘贴配对链接") {
                TextField("dshios://pair?o=…&i=…&k=…", text: $pastedText, axis: .vertical)
                    .font(DshFont.monoFootnote)
                    .textFieldStyle(.plain)
                    .lineLimit(2...4)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .padding(DshSpacing.s)
                    .background(DshColor.well)
                    .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
                    .accessibilityLabel("配对链接")
                    .onChange(of: pastedText) { _ in
                        validationMessage = nil
                    }

                Text("在主机配对面板上复制链接，或直接粘贴二维码里读到的内容。")
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
            }

            if let link = pastedLink {
                linkConfirmCard(link)
            } else if !pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inlineWarning("链接格式不对，应以 dshios://pair? 开头，并带有 o、i、k 三个参数。")
            }

            Button {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    pastedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    validationMessage = "剪贴板里没有内容。"
                }
            } label: {
                Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    private func linkConfirmCard(_ link: PairingLink) -> some View {
        DshCard(tone: .ask, title: "确认主机", subtitle: link.origin.absoluteString) {
            VStack(alignment: .leading, spacing: DshSpacing.xs) {
                KeyValueRow(label: "实例标识", value: String(link.instanceId.prefix(16)), monospaced: true, selectable: true)
                Text("配对成功后，主机会把本机登记为一台设备。请确认地址是你自己的主机。")
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PrimaryActionButton(title: "配对这台主机", busyTitle: "正在配对…", busy: isPairing) {
                pair(with: link)
            }
        }
    }

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: DshSpacing.m) {
            DshCard(tone: .neutral, title: "手动填写") {
                VStack(alignment: .leading, spacing: DshSpacing.s) {
                    Text("主机地址")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                    TextField("http://192.168.1.5:3445", text: $manualOrigin)
                        .font(DshFont.monoFootnote)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .padding(DshSpacing.s)
                        .background(DshColor.well)
                        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
                        .accessibilityLabel("主机地址")

                    Text("配对码")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .padding(.top, DshSpacing.xs)
                    TextField("dsh1.<实例>.<令牌>", text: $manualCode)
                        .font(DshFont.monoFootnote)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(DshSpacing.s)
                        .background(DshColor.well)
                        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
                        .accessibilityLabel("配对码")

                    Text("配对码是主机面板上 dsh1. 开头的一整串，只能用一次。")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: DshSpacing.s) {
                    PrimaryActionButton(
                        title: "添加并配对",
                        busyTitle: "正在配对…",
                        busy: isPairing,
                        enabled: !manualCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        pairManually()
                    }
                    Button {
                        addOriginOnly()
                    } label: {
                        Text("仅添加地址，稍后再配对")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isPairing)
                }
            }
        }
    }

    private var deviceSection: some View {
        DshCard(tone: .neutral, title: "这台设备的名字") {
            TextField("设备名称", text: $deviceLabel)
                .font(DshFont.body)
                .textFieldStyle(.plain)
                .padding(DshSpacing.s)
                .background(DshColor.well)
                .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
                .accessibilityLabel("设备名称")
            Text("配对后，主机的设备列表会显示这个名字。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    private var pairingOverlay: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
            VStack(spacing: DshSpacing.m) {
                ProgressView()
                Text("正在配对…")
                    .font(DshFont.headline)
                Text("正在与主机握手并保存设备凭据")
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
            }
            .padding(DshSpacing.xl)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("正在配对，请稍候")
        }
    }

    private func inlineWarning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            Image(systemName: "exclamationmark.circle")
                .foregroundColor(DshColor.warning)
                .accessibilityHidden(true)
            Text(text)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DshSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.well)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: Parsing

    /// The link currently typed/pasted, if it parses.
    private var pastedLink: PairingLink? {
        let text = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let url = URL(string: text) else { return nil }
        return PairingLink(url: url)
    }

    // MARK: Actions

    private func handleAppear() {
        if !didBindScanner {
            didBindScanner = true
            scanner.onCode = { code in
                // A scanned code is shown on the confirm card, never paired silently.
                pastedText = code
                mode = .paste
                scanner.stop()
            }
        }
        if mode == .scan {
            scanner.start()
        }
    }

    private func pair(with link: PairingLink) {
        guard !isPairing else { return }
        isPairing = true
        failure = nil
        validationMessage = nil
        let label = trimmedLabel
        Task {
            do {
                let host = try await store.pair(link, label: label)
                isPairing = false
                scanner.stop()
                DiagnosticsLog.shared.record("pairing", "paired host \(host.id)")
                onPaired(host)
                dismiss()
            } catch let error as DshError {
                isPairing = false
                failure = PairingFailure(error: error)
                DiagnosticsLog.shared.record("pairing", "pair failed \(error.code): \(error.message)")
            } catch {
                isPairing = false
                validationMessage = error.localizedDescription
                DiagnosticsLog.shared.record("pairing", "pair failed: \(error.localizedDescription)")
            }
        }
    }

    private func pairManually() {
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            validationMessage = "请填写配对码。"
            return
        }
        // A full link pasted into the code field is accepted as-is.
        if code.lowercased().hasPrefix("dshios://"), let url = URL(string: code) {
            if let link = PairingLink(url: url) {
                pair(with: link)
                return
            }
            validationMessage = "链接格式不对，应带有 o、i、k 三个参数。"
            return
        }

        guard let origin = normalizedOrigin(manualOrigin), let originString = canonicalOriginString(origin) else {
            validationMessage = "主机地址无法解析，例如 http://192.168.1.5:3445。"
            return
        }
        guard let instanceId = instanceId(fromKey: code), let encodedOrigin = base64URL(originString) else {
            validationMessage = "配对码应为 dsh1.<实例>.<令牌>。只填令牌无法确定是哪台主机。"
            return
        }

        var components = URLComponents()
        components.scheme = "dshios"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "o", value: encodedOrigin),
            URLQueryItem(name: "i", value: instanceId),
            URLQueryItem(name: "k", value: code)
        ]
        guard let url = components.url, let link = PairingLink(url: url) else {
            validationMessage = "配对码无法组合成配对链接，请检查是否完整。"
            return
        }
        pair(with: link)
    }

    private func addOriginOnly() {
        guard let origin = normalizedOrigin(manualOrigin) else {
            validationMessage = "主机地址无法解析，例如 http://192.168.1.5:3445。"
            return
        }
        guard !isPairing else { return }
        isPairing = true
        validationMessage = nil
        let label = trimmedLabel
        Task {
            do {
                let host = try await store.addManual(origin: origin, label: label)
                isPairing = false
                DiagnosticsLog.shared.record("pairing", "added manual host \(host.id)")
                onPaired(host)
                dismiss()
            } catch let error as DshError {
                isPairing = false
                failure = PairingFailure(error: error)
            } catch {
                isPairing = false
                validationMessage = error.localizedDescription
            }
        }
    }

    private func retry() {
        failure = nil
        switch mode {
        case .paste:
            if let link = pastedLink { pair(with: link) }
        case .manual:
            pairManually()
        case .scan:
            scanner.start()
        }
    }

    // MARK: Helpers

    private var trimmedLabel: String {
        let label = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "iPhone" : label
    }

    private func normalizedOrigin(_ text: String) -> URL? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.contains("://") {
            raw = "http://" + raw
        }
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Canonical origin string: no trailing slash, lowercased scheme+host.
    private func canonicalOriginString(_ url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.path == "/" {
            components.path = ""
        }
        return components.url?.absoluteString
    }

    /// `dsh1.<instanceId>.<token>` → instanceId.
    private func instanceId(fromKey key: String) -> String? {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "dsh1" else { return nil }
        let instance = String(parts[1])
        let token = String(parts[2])
        guard !instance.isEmpty, !token.isEmpty else { return nil }
        return instance
    }

    /// base64url without padding, per CONTRACT §1 (`o=<b64url(origin)>`).
    private func base64URL(_ string: String) -> String? {
        guard let data = string.data(using: .utf8) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - Camera

/// Owns the capture session. Deliberately not `@MainActor`: the session is
/// configured and started on a private queue (starting it on the main thread
/// stalls the UI), while `@Published` updates hop back to the main queue.
final class QRScannerController: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate {
    let session = AVCaptureSession()

    @Published private(set) var running = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var unavailable = false

    /// Called on the main queue with the decoded string.
    var onCode: ((String) -> Void)?

    private let sessionQueue = DispatchQueue(label: "dev.dshios.qr.session")
    private var configured = false
    private var lastCode: String?
    private var lastCodeAt = Date.distantPast

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.begin()
                    } else {
                        self.permissionDenied = true
                    }
                }
            }
        default:
            permissionDenied = true
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.running = false
            }
        }
    }

    private func begin() {
        guard !permissionDenied, !unavailable else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                self.configure()
            }
            guard self.configured else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.running = self.session.isRunning
            }
        }
    }

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            publish { $0.unavailable = true }
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            publish { $0.unavailable = true }
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)

        guard output.availableMetadataObjectTypes.contains(.qr) else {
            publish { $0.unavailable = true }
            return
        }
        output.metadataObjectTypes = [.qr]
        configured = true
    }

    private func publish(_ update: @escaping (QRScannerController) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            update(self)
        }
    }

    // AVCaptureMetadataOutputObjectsDelegate

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue,
              !value.isEmpty else { return }

        // The delegate fires many times per second; treat a repeat within two
        // seconds as the same scan so we do not thrash the confirm card.
        let now = Date()
        if value == lastCode, now.timeIntervalSince(lastCodeAt) < 2 { return }
        lastCode = value
        lastCodeAt = now
        onCode?(value)
    }
}

/// `AVCaptureVideoPreviewLayer` host view.
final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // `layerClass` guarantees this cast.
        layer as! AVCaptureVideoPreviewLayer
    }
}

struct QRScannerView: UIViewRepresentable {
    @ObservedObject var controller: QRScannerController

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = controller.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: CameraPreviewView, context: Context) {
        if uiView.previewLayer.session !== controller.session {
            uiView.previewLayer.session = controller.session
        }
    }
}
