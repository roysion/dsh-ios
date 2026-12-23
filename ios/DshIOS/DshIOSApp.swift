// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// App entry point: one `HostStore` for the whole process, a single
// `NavigationStack`, `dshios://pair?…` URL handling (scan → pair → go to the
// host's sessions), and a scene-phase hook that reconnects after backgrounding.
//
// The app is sideloaded as an unsigned IPA, so there is no App Store
// auto-update: `UpdateCoordinator` adds a GitHub-Release update flow (banner,
// download with byte progress, automatic share sheet) that is installed on the
// root view here with `.updateFlow(_:)`.
//
// Everything the UI needs from the core layer is declared in `Core/`; this file
// only wires it up.

import SwiftUI

// MARK: - Entry point

@main
struct DshIOSApp: App {
    /// Exactly one store for the process: hosts, credentials and cached sessions
    /// all hang off it.
    @StateObject private var store = HostStore()
    @StateObject private var router = AppRouter()
    /// One update state machine for the process: the root banner, the automatic
    /// share sheet and the settings section all read this instance.
    @StateObject private var updates = UpdateCoordinator.shared

    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw: String = AppearanceMode.system.rawValue

    private var appearance: AppearanceMode {
        AppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup {
            RootView(store: store, router: router)
                .updateFlow(updates)
                .preferredColorScheme(appearance.colorScheme)
                .onOpenURL { url in
                    router.open(url: url)
                }
        }
    }
}

// MARK: - Routing

/// Every pushed screen. `HostRef` is `Hashable`, so this rides a `NavigationPath`.
enum AppRoute: Hashable {
    case sessions(HostRef)
    case chat(HostRef, sessionId: String)
    case settings(HostRef)
}

/// Navigation + presentation state that lives above the screens.
///
/// Pairing is presented from the root (not from the host list) so a
/// `dshios://pair?…` deep link and the "add host" button share one sheet.
@MainActor
final class AppRouter: ObservableObject {
    struct PairingInvitation: Identifiable, Equatable {
        let id = UUID()
        var link: PairingLink?
        var mode: PairingMode
        /// Pre-filled origin when the sheet was opened from an existing host row
        /// that needs (re)pairing.
        var prefillOrigin: URL?

        static func == (lhs: PairingInvitation, rhs: PairingInvitation) -> Bool {
            lhs.id == rhs.id
        }
    }

    @Published var pairing: PairingInvitation?
    /// Set when a URL could not be understood; the root shows an alert.
    @Published var pairingError: String?

    func open(url: URL) {
        guard url.scheme?.lowercased() == "dshios" else { return }
        if let link = PairingLink(url: url) {
            DiagnosticsLog.shared.record("pairing", "opened pairing link for \(link.origin.absoluteString)")
            pairing = PairingInvitation(link: link, mode: .scan, prefillOrigin: nil)
        } else {
            DiagnosticsLog.shared.record("pairing", "unparseable pairing url: \(url.absoluteString)")
            pairingError = "这个配对链接无法识别。请在主机上重新生成二维码，或手动粘贴 dshios://pair?… 链接。"
        }
    }

    func startPairing(_ mode: PairingMode = .scan, prefillOrigin: URL? = nil) {
        pairing = PairingInvitation(link: nil, mode: mode, prefillOrigin: prefillOrigin)
    }
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var router: AppRouter

    @Environment(\.scenePhase) private var scenePhase
    @State private var path = NavigationPath()
    @State private var didRequestInitialRefresh = false

    var body: some View {
        NavigationStack(path: $path) {
            HostListView(path: $path)
                .navigationDestination(for: AppRoute.self) { route in
                    destination(for: route)
                }
        }
        .environmentObject(store)
        .environmentObject(router)
        .tint(DshColor.accent)
        .sheet(item: $router.pairing, onDismiss: { router.pairing = nil }) { invitation in
            PairingView(
                store: store,
                initialLink: invitation.link,
                initialMode: invitation.mode,
                prefillOrigin: invitation.prefillOrigin
            ) { host in
                router.pairing = nil
                path.append(AppRoute.sessions(host))
            }
        }
        .alert("配对链接无法识别", isPresented: pairingErrorBinding) {
            Button("好", role: .cancel) {
                router.pairingError = nil
            }
        } message: {
            Text(router.pairingError ?? "")
        }
        .onChange(of: scenePhase) { phase in
            // Coming back from the background: the mux socket is almost
            // certainly dead, so re-establish every known host. Failures are
            // surfaced through each host's status, not as a modal.
            guard phase == .active else { return }
            // A background suspension is not a freeze: restart the watchdog's
            // clock so the first tick back does not log hours of phantom silence.
            MainThreadWatchdog.shared.reset()
            Task { await store.refreshAll() }
            // A release may have been published while the app sat in the
            // background; the update card is checked again (throttled).
            Task { await UpdateCoordinator.shared.checkOnForeground() }
        }
        .task {
            // Records a frozen main thread to the persisted diagnostics log, so the
            // report exported after a force-quit says when it stopped answering.
            MainThreadWatchdog.shared.start()
            // Staged attachment copies from earlier launches (see AttachmentStaging).
            AttachmentStaging.discardAll()
            guard !didRequestInitialRefresh else { return }
            didRequestInitialRefresh = true
            await store.refreshAll()
        }
    }

    private var pairingErrorBinding: Binding<Bool> {
        Binding(
            get: { router.pairingError != nil },
            set: { isPresented in
                if !isPresented { router.pairingError = nil }
            }
        )
    }

    @ViewBuilder
    private func destination(for route: AppRoute) -> some View {
        switch route {
        case .sessions(let host):
            SessionListView(host: host, store: store)
        case .chat(let host, let sessionId):
            ChatView(
                host: host,
                sessionId: sessionId,
                model: store.chatModel(host: host, sessionId: sessionId)
            )
        case .settings(let host):
            SettingsView(host: host, store: store)
        }
    }
}
