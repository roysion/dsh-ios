// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The conversation screen: what the host agent said, what it is saying right
// now, and the two ways it can stop and wait for a human.
//
// Shape of the screen (top to bottom):
//
//   • a two-line navigation title — session title + host chip, then a status
//     line (dot + words + the model in use);
//   • the transcript: one `LazyVStack` over `HostChatModel.items`, plus the
//     live todo list and, at the tail, the approval / question cards. The cards
//     are *not* owned by this view: they are rendered from
//     `pendingApprovals` / `pendingQuestions`, so when any client answers (or
//     the turn is cancelled) the request leaves the array and the card goes
//     with it — no local "dismissed" bookkeeping to get out of sync;
//   • the composer, pinned to the bottom edge so the keyboard pushes it up.
//
// Two behaviours are worth calling out because they are the difference between
// "a text box" and "a chat":
//
// 1. **Pacing.** The host delivers assistant text in lumps (one WebSocket item
//    may carry a whole paragraph). Painting each lump as it arrives looks like
//    stuttering. `ChatStreamingText` therefore keeps a *shown* prefix of the
//    arrived text and advances it at a steady rate with a bounded backlog, so
//    text flows out smoothly and fast models never leave the tail behind. The
//    algorithm below is original to this file (the idea, not the code, is
//    shared with dsh-Go's AGPL `stream_pacer.dart` — see THIRD_PARTY_NOTICES).
//
// 2. **Stick to bottom.** Following the tail is a *mode*: it is on while the
//    user is at the bottom and off the moment they scroll up to read. An
//    approval or a question overrides that once (they need attention), and the
//    floating "jump to latest" button restores the mode.
//
// Everything is Dynamic-Type safe (text styles only, no fixed line heights) and
// VoiceOver-labelled; the transcript, the composer and the cards each expose
// their own elements, and the streaming row announces that it is still writing.

import Combine
import SwiftUI
import UIKit

// MARK: - Scroll bookkeeping

/// Identifiers used by the transcript's scroll bookkeeping.
private enum ChatScroll {
    /// Coordinate space of the transcript's viewport.
    static let space = "dsh.chat.transcript"
    /// Anchor pinned to the last pixel of content.
    static let bottomAnchor = "dsh.chat.bottom"
    /// How close to the bottom still counts as "following the tail".
    static let followSlop: CGFloat = 56
    /// Minimum gap between two non-animated tail follows. A streaming reply asks
    /// to follow on every chunk; re-positioning the scroll view that often is
    /// indistinguishable from following continuously and costs the main thread
    /// far more than it is worth.
    static let followInterval: TimeInterval = 0.08
    /// How often the transcript re-sticks to its tail while a reply streams.
    ///
    /// Slower than ``followInterval`` on purpose: the paced text view redraws at
    /// 10 Hz, and a scroll position that is a fifth of a second stale is
    /// indistinguishable from one that is exact. Every follow re-lays out the
    /// visible rows, so this is the knob that keeps a long reply smooth.
    static let streamFollowInterval: TimeInterval = 0.2
}

/// How far the bottom anchor currently sits from the viewport's top edge.
///
/// The transcript is a `ScrollView` with no scroll-geometry API on iOS 16, so
/// the bottom marker reports its own frame: sitting near the viewport's height
/// means the tail is on screen, a large value means the user scrolled up.
private struct TranscriptBottomEdge: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Screen

@MainActor
struct ChatView: View {
    let host: HostRef
    let sessionId: String
    @ObservedObject var model: HostChatModel

    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var store: HostStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A failure that belongs to the screen rather than to one send (a load, a
    /// host rename). The composer shows it above the field, next to its own.
    ///
    /// The draft text and the send state deliberately live in ``ChatComposer``: a
    /// keystroke used to invalidate this whole screen, transcript included, which
    /// is why typing froze on a long conversation.
    @State private var screenFailure: DshError?
    @State private var isAtBottom = true
    /// Whether the *reader* left the tail.
    ///
    /// Geometry alone cannot say so: while a reply streams, every chunk pushes the
    /// bottom anchor further away and the anchor is then past the slop exactly as
    /// it would be after a scroll-up. Treating that as "the user scrolled away"
    /// stopped a fast reply from following the tail at all, so a drag is what sets
    /// this — and only reaching the bottom again clears it.
    @State private var userScrolledUp = false
    @State private var didLoad = false
    @State private var didApplyDefaultSelection = false
    /// Bumped from outside the `ScrollViewReader` (keyboard, send) to ask it to
    /// re-stick to the tail; handlers that already hold the proxy scroll directly.
    @State private var scrollRequests = 0
    /// Timestamp of the last non-animated tail follow (throttled by
    /// `ChatScroll.followInterval`).
    @State private var lastTailFollow: TimeInterval = 0
    /// The composer's quick model switcher.
    @State private var showsModelPicker = false
    @State private var modelChoiceFailure: String?
    @State private var isRenamingHost = false
    @State private var hostRenameText = ""
    /// Set once the loaded transcript has been pinned to its tail (see the
    /// preference handler in `transcript`).
    @State private var didPinToTail = false
    /// Owned here, not by the composer, so a tap on the transcript can clear it.
    ///
    /// A `@FocusState` the composer owns cannot be reached from the transcript; the
    /// UIKit-side resign alone left it `true`, and the field re-took focus the next
    /// time its surrounding stack was rebuilt (adding an attachment was enough).
    @FocusState private var composerFocused: Bool
    @AppStorage(ChatDisplayPreference.showsReasoningKey) private var showsReasoning = true

    // MARK: Body

    var body: some View {
        Group {
            if needsPairing {
                rePairState
            } else {
                conversation
            }
        }
        .background(DshColor.canvas)
        .navigationTitle(displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                overflowMenu
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            headerStrip
        }
        .task { await firstAppearance() }
        // Tapping the composer used to force a scroll to the tail while the
        // keyboard was animating in. The `LazyVStack` had not re-realised its rows
        // at that point, so the transcript could come back blank. The composer
        // moves with the keyboard on its own; the scroll position is the user's.
        .sheet(isPresented: $showsModelPicker) {
            ChatModelPicker(
                catalog: model.catalog,
                current: model.selectedModel,
                failure: modelChoiceFailure,
                isBusy: model.isStreaming || model.isSending,
                onChoose: { selection in
                    Task { await chooseModel(selection) }
                },
                onReload: {
                    Task { await model.loadModelCatalog() }
                }
            )
        }
        .alert("备注主机名", isPresented: $isRenamingHost) {
            TextField("主机名称", text: $hostRenameText)
            Button("取消", role: .cancel) {}
            Button("保存") { commitHostRename() }
        } message: {
            Text("只改本机上的显示名，主机本身看不到。")
        }
    }

    /// The ordinary case: transcript above, composer below.
    private var conversation: some View {
        VStack(spacing: 0) {
            transcript
            // The composer owns the draft text, so a keystroke redraws this strip
            // and not the transcript above it.
            ChatComposer(
                model: model,
                screenFailure: $screenFailure,
                focused: $composerFocused,
                onRetryScreen: { retryScreen() },
                onShowModelPicker: { openModelPicker() },
                onSent: { requestPin() })
        }
    }

    // MARK: Transcript

    private var transcript: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DshSpacing.m) {
                        loadOlderMessagesButton(proxy: proxy)
                        connectionBanner
                        transcriptBody
                        if !model.todos.isEmpty {
                            ChatTodoDisclosure(items: model.todos)
                        }
                        attentionCards
                        bottomAnchor
                    }
                    .padding(.horizontal, DshSpacing.l)
                    .padding(.top, DshSpacing.m)
                    .padding(.bottom, DshSpacing.l)
                    .frame(maxWidth: DshMetrics.readableWidth)
                    .frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: ChatScroll.space)
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 20)
                        .onChanged { _ in
                            // Only the reader's own drag means "stop following".
                            // Minimum distance keeps a tap or a keyboard flick from
                            // disabling it.
                            userScrolledUp = true
                        }
                )
                .onPreferenceChange(TranscriptBottomEdge.self) { maxY in
                    updateTailState(maxY: maxY, viewportHeight: viewport.size.height)
                    // `.onAppear`'s scroll runs before the `LazyVStack` has laid
                    // out a single row, so a long conversation opened at the top
                    // and looked empty. A preference arrives *after* layout: the
                    // first time the content is taller than the viewport, pin.
                    if !didPinToTail,
                       maxY.isFinite,
                       viewport.size.height > 0,
                       maxY > viewport.size.height + ChatScroll.followSlop {
                        didPinToTail = true
                        // Never scroll from inside a layout pass: it re-enters layout.
                        DispatchQueue.main.async {
                            scrollToBottom(proxy: proxy, animated: false)
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    jumpToLatestButton(proxy: proxy)
                }
                .onAppear { scrollToBottom(proxy: proxy, animated: false) }
                .onChange(of: model.transcriptRevision) { _ in followTail(proxy: proxy) }
                // A streaming draft is not published to this view any more, so the
                // tail is followed on a slow poll that only exists while a turn is
                // running. Never animate here: the transcript would wobble.
                .task(id: model.isStreaming) {
                    guard model.isStreaming else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: UInt64(ChatScroll.streamFollowInterval * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        followTail(proxy: proxy, animated: false)
                    }
                }
                .onChange(of: model.isStreaming) { _ in followTail(proxy: proxy) }
                .onChange(of: model.connectionState) { _ in followTail(proxy: proxy) }
                .onChange(of: scrollRequests) { _ in followTail(proxy: proxy) }
                // Cards interrupt: they are the reason the host is waiting.
                .onChange(of: model.pendingApprovals.count) { _ in pinToTail(proxy: proxy) }
                .onChange(of: model.pendingQuestions.count) { _ in pinToTail(proxy: proxy) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("对话记录")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var transcriptBody: some View {
        Group {
            if model.items.isEmpty {
                if model.isConnecting || model.isSending || !didLoad {
                    loadingRows
                } else if model.isStreaming {
                    // A turn can be running before its first durable row has landed
                    // (a resync, or a reply that starts while the prompt is still
                    // being acknowledged).
                    liveDraftRow
                } else {
                    emptyConversation
                }
            } else {
                // `model.rows` is the transcript already folded into rows by the
                // model, so this body pass does no per-item work at all.
                ForEach(model.rows) { chatRow in
                    switch chatRow {
                    case .item(let item):
                        row(for: item)
                    case .process(let items):
                        ChatProcessGroupRow(items: items)
                    }
                }
                liveDraftRow
            }
        }
        // A tap on a message ends editing. It lives here rather than on the
        // `ScrollView` because the question card's own answer field scrolls inside
        // the same view: resigning globally there took the keyboard away from the
        // field the tap had just put it in.
        .simultaneousGesture(TapGesture().onEnded {
            composerFocused = false
            DshKeyboard.dismiss()
        })
    }

    /// The in-flight attempt.
    ///
    /// It is a view of its own so that a streamed chunk invalidates one row
    /// instead of everything above; it draws nothing while no turn is running.
    private var liveDraftRow: some View {
        ChatLiveDraftRow(stream: model.stream, showsReasoning: showsReasoning)
    }

    private var loadingRows: some View {
        VStack(alignment: .leading, spacing: DshSpacing.l) {
            SkeletonRow(lines: 2)
            SkeletonRow(lines: 3)
            SkeletonRow(lines: 2)
        }
        .padding(.top, DshSpacing.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入对话")
    }

    private var emptyConversation: some View {
        EmptyStateView(
            systemImage: "bubble.left.and.text.bubble.right",
            title: "开始这一轮",
            message: "在下面输入消息发给主机上的 DSH。回复会流式出现；需要审批或提问时，卡片会停在这里等你就地作答。"
        )
        .padding(.top, DshSpacing.xxl)
    }

    @ViewBuilder
    private func row(for item: ChatItem) -> some View {
        switch item.role {
        case .user:
            ChatUserBubble(item: item)
        case .assistant:
            ChatAssistantMessage(item: item, showsReasoning: showsReasoning)
        case .tool:
            ChatToolRow(item: item)
        case .notice:
            ChatNoticeRow(item: item)
        }
    }

    /// The last pixel of the transcript; carries the tail-detection preference.
    private var bottomAnchor: some View {
        Color.clear
            .frame(height: 1)
            .id(ChatScroll.bottomAnchor)
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: TranscriptBottomEdge.self,
                        value: geometry.frame(in: .named(ChatScroll.space)).maxY
                    )
                }
            )
            .accessibilityHidden(true)
    }

    @ViewBuilder
    @ViewBuilder
    private func loadOlderMessagesButton(proxy: ScrollViewProxy) -> some View {
        if model.hasMoreHistory {
            // The Host pages the opening snapshot, so a long conversation starts at
            // its tail and the rest is asked for on demand.
            Button {
                loadOlderMessages(proxy: proxy)
            } label: {
                HStack(spacing: DshSpacing.xs) {
                    if model.isLoadingHistory {
                        ProgressView().scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.up.circle")
                            .font(DshFont.caption)
                    }
                    Text(model.isLoadingHistory ? "正在载入更早的消息…" : "载入更早的消息")
                        .font(DshFont.caption)
                }
                .foregroundColor(DshColor.textSecondary)
                .frame(maxWidth: .infinity, minHeight: DshMetrics.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isLoadingHistory)
            // DSH loads the previous page as the reader reaches the top; requiring a
            // tap meant the history they scrolled up for stayed out of reach. The row
            // only exists while there is more, so this fires once per top edge.
            .task { loadOlderMessages(proxy: proxy) }
            .accessibilityLabel("载入更早的消息")
            .accessibilityHint("向主机询问这个会话更早的记录")
        }
    }

    /// Asks for one older page and keeps the reader where they were.
    ///
    /// The page is inserted *above* the window and a `ScrollView` keeps its offset,
    /// so without re-anchoring the text being read jumps down by the height of
    /// everything that just loaded.
    /// @param proxy - the transcript's scroll proxy.
    private func loadOlderMessages(proxy: ScrollViewProxy) {
        guard model.hasMoreHistory, !model.isLoadingHistory else { return }
        let anchor = model.rows.first?.id
        // Only when the reader is looking at history: while the tail is followed,
        // pinning to the newest row is the correct behaviour.
        let keepPlace = didPinToTail && userScrolledUp
        Task {
            // A failure lands in `model.lastError`, which the composer's banner shows.
            try? await model.loadOlderMessages()
            guard keepPlace, let anchor else { return }
            DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
        }
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch model.connectionState {
        case .connecting:
            chatBanner(text: "正在连接主机…", tone: DshColor.busy, showsSpinner: true)
        case .reconnecting:
            chatBanner(text: "连接断开，正在重连…", tone: DshColor.busy, showsSpinner: true)
        case .offline:
            chatBanner(text: "主机离线，只能查看已有内容", tone: DshColor.textSecondary, showsSpinner: false)
        case .connected, .idle, .unauthorized:
            EmptyView()
        }
    }

    private func chatBanner(text: String, tone: Color, showsSpinner: Bool) -> some View {
        HStack(spacing: DshSpacing.s) {
            if showsSpinner {
                ProgressView().scaleEffect(0.8)
            } else {
                StatusDot(tone: tone)
            }
            Text(text)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, DshSpacing.xs)
        .accessibilityElement(children: .combine)
    }

    /// Approval and question cards, in arrival order, at the tail of the
    /// transcript. They leave when the host request settles — this view never
    /// decides that a card is gone.
    @ViewBuilder
    private var attentionCards: some View {
        ForEach(model.pendingApprovals) { request in
            ApprovalCard(request: request) { decision in
                // Answer *this* card: several approvals can be pending at once,
                // and `answer(_:)` alone settles the first one.
                await model.answer(decision, for: request)
            }
            .transition(.opacity)
        }
        ForEach(model.pendingQuestions) { request in
            QuestionCard(
                request: request,
                onAnswer: { answers in
                    // One card per request: an answer settles *that* question,
                    // not whichever one happens to be first.
                    await model.answerQuestions(answers, for: request)
                },
                onReject: {
                    await model.rejectQuestions(for: request)
                }
            )
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func jumpToLatestButton(proxy: ScrollViewProxy) -> some View {
        if !isAtBottom {
            Button {
                // Also resume following: tapping this is a deliberate "catch me
                // up" — without the flag the next chunk would leave me where I
                // was again.
                requestPin()
                scrollToBottom(proxy: proxy, animated: true)
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundColor(DshColor.accent)
                    .background(Circle().fill(DshColor.canvas).padding(3))
                    .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
            }
            .padding(.trailing, DshSpacing.s)
            .padding(.bottom, DshSpacing.s)
            .accessibilityLabel("跳到最新消息")
            .transition(.opacity)
        }
    }

    private func chooseModel(_ selection: ModelSelection) async {
        modelChoiceFailure = nil
        do {
            try await model.selectModel(selection)
            showsModelPicker = false
        } catch {
            modelChoiceFailure = DshError.normalize(error).userMessage
        }
    }

    /// The store's current copy of this host, so a remark made here (or on the
    /// sessions screen) shows up without leaving the conversation.
    private var currentHost: HostRef {
        store.hosts.first(where: { $0.id == host.id }) ?? host
    }

    private func commitHostRename() {
        let name = hostRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        Task {
            do {
                try await store.rename(host, to: name)
            } catch {
                screenFailure = DshError.normalize(error)
            }
        }
    }

    // MARK: Header

    /// The strip under the navigation bar: connection state, the host it belongs
    /// to, and the model in use.
    ///
    /// The session title is the navigation title (so it keeps the system's
    /// Dynamic Type behaviour), and `ViewThatFits` drops the host chip and the
    /// model name at large text sizes rather than truncating the connection
    /// state — that part must always be readable.
    private var headerStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DshSpacing.s) {
                StatusDot(tone: statusTone, size: 7)
                Text(statusLabel)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .lineLimit(1)
                DshBadge(text: currentHost.displayName, tone: DshColor.textSecondary)
                if let modelName = model.selectedModel?.model, !modelName.isEmpty {
                    Text(modelName)
                        .font(DshFont.monoCaption2)
                        .foregroundColor(DshColor.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: DshSpacing.s) {
                StatusDot(tone: statusTone, size: 7)
                Text(statusLabel)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.vertical, DshSpacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.canvas)
        .overlay(alignment: .bottom) {
            DshColor.hairline.frame(height: DshMetrics.hairline)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(currentHost.displayName)，\(statusLabel)")
    }

    private var overflowMenu: some View {
        Menu {
            Button {
                Task { await model.reload() }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            Button {
                requestPin()
            } label: {
                Label("跳到最新", systemImage: "arrow.down.to.line")
            }
            Button {
                UIPasteboard.general.string = sessionId
            } label: {
                Label("复制会话 ID", systemImage: "number")
            }
            Button {
                hostRenameText = currentHost.name ?? ""
                isRenamingHost = true
            } label: {
                Label("备注主机名", systemImage: "pencil")
            }
            Divider()
            NavigationLink(value: AppRoute.settings(host)) {
                Label("主机设置", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(DshFont.body)
                .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
        }
        .accessibilityLabel("更多操作")
    }

    // MARK: Unauthorized state

    private var needsPairing: Bool {
        model.connectionState == .unauthorized || (model.lastError?.needsPairing ?? false)
    }

    private var rePairState: some View {
        ScrollView {
            EmptyStateView(
                systemImage: "key.slash",
                title: "需要重新配对",
                message: "这台主机不认识本设备的凭据了，可能是令牌过期或在主机上被吊销。重新配对后即可继续。"
            ) {
                Button {
                    router.startPairing(.manual, prefillOrigin: URL(string: host.id))
                } label: {
                    Label("重新配对", systemImage: "qrcode")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.top, DshSpacing.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Derived state

    private var displayTitle: String {
        if let title = model.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let summaryTitle = model.sessions.first(where: { $0.id == sessionId })?.title {
            let trimmed = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "会话"
    }

    private var statusLabel: String {
        if model.isConnecting { return "正在连接…" }
        switch model.connectionState {
        case .connected:
            if model.isStreaming { return "生成中…" }
            if model.isSending { return "发送中…" }
            return "已连接"
        case .connecting:
            return "正在连接…"
        case .reconnecting:
            return "重连中…"
        case .offline:
            return "离线"
        case .unauthorized:
            return "需重新配对"
        case .idle:
            return model.isReady ? "已连接" : "未连接"
        }
    }

    private var statusTone: Color {
        if model.isConnecting { return DshColor.busy }
        switch model.connectionState {
        case .connected:
            return model.isStreaming ? DshColor.busy : DshColor.online
        case .connecting, .reconnecting:
            return DshColor.busy
        case .unauthorized:
            return DshColor.danger
        case .offline, .idle:
            return model.isReady ? DshColor.online : DshColor.offline
        }
    }

    // MARK: Scrolling

    private func updateTailState(maxY: CGFloat, viewportHeight: CGFloat) {
        guard viewportHeight > 0, maxY.isFinite else { return }
        let atBottom = maxY <= viewportHeight + ChatScroll.followSlop
        if atBottom != isAtBottom {
            // Not animated: this fires during layout.
            isAtBottom = atBottom
            if atBottom {
                // The reader is back at the tail: following resumes without them
                // having to tap anything.
                userScrolledUp = false
            }
        }
    }

    /// Follows the tail, but only while the user is already there.
    private func followTail(proxy: ScrollViewProxy, animated: Bool = true) {
        guard isAtBottom || !userScrolledUp else { return }
        if !animated {
            let now = Date().timeIntervalSinceReferenceDate
            guard now - lastTailFollow >= ChatScroll.followInterval else { return }
            lastTailFollow = now
        }
        scrollToBottom(proxy: proxy, animated: animated)
    }

    /// Moves to the tail and re-enables following, even if the user scrolled up.
    private func pinToTail(proxy: ScrollViewProxy) {
        scrollToBottom(proxy: proxy, animated: true)
    }

    /// Re-enables tail-following and asks the transcript to scroll there on the
    /// next change (used when this view, not the reader, has to move).
    private func requestPin() {
        isAtBottom = true
        userScrolledUp = false
        scrollRequests += 1
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        let scroll = { proxy.scrollTo(ChatScroll.bottomAnchor, anchor: .bottom) }
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: DshMotion.quick)) { scroll() }
        } else {
            scroll()
        }
    }

    // MARK: Lifecycle

    private func firstAppearance() async {
        guard !didLoad else { return }
        didLoad = true
        do {
            try await model.load()
        } catch {
            screenFailure = DshError.normalize(error)
        }
        // The composer's model chip shows the catalog's display name rather than
        // a raw id, so the catalog is read once the transcript is up.
        await model.loadModelCatalog()
        await applyDefaultSelectionIfNeeded()
        requestPin()
    }

    /// The app-level default model (chosen in Settings) is a *preference*: it is
    /// applied only when the host has not restored a selection for this session,
    /// so it never overrides an explicit choice made on another client.
    private func applyDefaultSelectionIfNeeded() async {
        guard !didApplyDefaultSelection else { return }
        didApplyDefaultSelection = true
        // Only on a live connection: `selectModel` reports failures through
        // `lastError`, and a stale error banner after an offline load would be
        // noise rather than information.
        guard model.isReady,
              model.selectedModel == nil,
              let preference = DefaultModelPreference.load(hostId: host.id) else { return }
        try? await model.selectModel(preference)
    }

    // MARK: Actions

    /// Retries what the screen-level banner is about: a failed load, or whatever
    /// `model.lastError` is holding. Send failures are retried inside the composer,
    /// which owns the text that failed to go out.
    private func retryScreen() {
        if screenFailure != nil {
            screenFailure = nil
            Task {
                do {
                    try await model.load()
                } catch {
                    screenFailure = DshError.normalize(error)
                }
                requestPin()
            }
        } else {
            Task { await model.reload() }
        }
    }

    private func dismissScreenError() {
        if screenFailure != nil {
            screenFailure = nil
        } else {
            model.dismissError()
        }
    }

    /// Opens the quick model switcher (the sheet lives on this screen).
    private func openModelPicker() {
        modelChoiceFailure = nil
        showsModelPicker = true
        Task { await model.loadModelCatalog() }
    }
}

// MARK: - Composer

/// The input strip: error banner, attachment strip, model chip, field and buttons.
///
/// It owns the draft text, the focus and the send state on purpose. While those
/// lived in ``ChatView``, every keystroke re-evaluated the whole chat screen —
/// the transcript fold plus a `LazyVStack` diff over every realised row — which is
/// why typing into a long conversation froze the app (field report:「输入框打字
/// 就卡死」). Here a keystroke invalidates this view and nothing above it.
private struct ChatComposer: View {
    @ObservedObject var model: HostChatModel
    /// A failure that belongs to the screen rather than to one send (a load, a
    /// rename). It shares the banner with this view's own send failure, so the
    /// user still sees one message at a time.
    @Binding var screenFailure: DshError?
    /// The screen owns focus so a tap on the transcript can drop the keyboard.
    var focused: FocusState<Bool>.Binding
    var onRetryScreen: () -> Void
    var onShowModelPicker: () -> Void
    var onSent: () -> Void

    @State private var draft = ""
    @State private var sendFailure: DshError?
    @State private var attachmentFailure: String?
    @State private var isSubmitting = false

    private var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.attachments.isEmpty
    }

    private var visibleError: DshError? {
        sendFailure ?? screenFailure ?? model.lastError
    }

    /// What the chip says: the catalog's display name when known, the raw id
    /// otherwise, and a plain "默认模型" while the session has no selection.
    private var modelLabel: String {
        guard let selection = model.selectedModel else { return "默认模型" }
        if let info = model.catalog?.groups
            .flatMap({ $0.models })
            .first(where: { $0.provider == selection.provider && $0.id == selection.model }) {
            return info.name
        }
        return selection.model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            if let error = visibleError {
                ErrorBanner(
                    error: error,
                    onRetry: { retry() },
                    onDismiss: { dismissError() }
                )
                .transition(.opacity)
            }
            if let attachmentFailure {
                ChatInlineWarning(text: attachmentFailure) {
                    self.attachmentFailure = nil
                }
            }
            if !model.attachments.isEmpty {
                AttachmentStrip(attachments: $model.attachments, isEnabled: !model.isSending)
            }
            HStack(spacing: DshSpacing.s) {
                modelChip
                Spacer(minLength: 0)
            }
            bar
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.top, DshSpacing.s)
        .padding(.bottom, DshSpacing.s)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            DshColor.hairline.frame(height: DshMetrics.hairline)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("输入区")
        .task(id: isSubmitting) {
            // Watchdog: `isSending`/`isSubmitting` are cleared when `send` returns,
            // and a send that never returns used to disable the composer for good.
            guard isSubmitting else { return }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard isSubmitting else { return }
            isSubmitting = false
            model.abortStuckSend()
        }
    }

    private var bar: some View {
        HStack(alignment: .bottom, spacing: DshSpacing.s) {
            AttachmentPicker(
                attachments: $model.attachments,
                isEnabled: !model.isSending,
                onError: { message in attachmentFailure = message }
            )

            TextField("给主机发消息…", text: $draft, axis: .vertical)
                .font(DshFont.body)
                .lineLimit(1...6)
                .focused(focused)
                .textFieldStyle(.plain)
                .padding(.horizontal, DshSpacing.m)
                .padding(.vertical, 9)
                .background(DshColor.well)
                .clipShape(RoundedRectangle(cornerRadius: DshRadius.xl, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DshRadius.xl, style: .continuous)
                        .strokeBorder(DshColor.hairline, lineWidth: 1)
                )
                .accessibilityLabel("消息输入框")
                .accessibilityHint("输入消息后点发送。生成过程中发送会排队")

            if model.isStreaming {
                Button {
                    Task { await model.stop() }
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 30, weight: .regular))
                        .foregroundColor(DshColor.danger)
                        .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止生成")
                .accessibilityHint("中断这一轮，已经生成的内容会保留")
            }

            Button {
                submit()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30, weight: .regular))
                    .foregroundColor(canSubmit ? DshColor.accent : DshColor.textTertiary)
                    .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit || isSubmitting)
            .accessibilityLabel(model.isStreaming && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "排队发送"
                : "发送")
            .accessibilityHint(canSubmit ? "" : "先输入消息或添加附件")
        }
    }

    /// The quick model switcher: one chip above the field, so the model in use is
    /// always visible and one tap away — without leaving the conversation for
    /// Settings, which only holds the *preferred* model anyway.
    private var modelChip: some View {
        Button {
            onShowModelPicker()
        } label: {
            HStack(spacing: DshSpacing.xxs) {
                Image(systemName: "cpu")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(modelLabel)
                    .font(DshFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .accessibilityHidden(true)
            }
            .foregroundColor(model.isStreaming ? DshColor.textTertiary : DshColor.textSecondary)
            .padding(.horizontal, DshSpacing.s)
            .padding(.vertical, 4)
            .background(DshColor.well)
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(DshColor.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换模型，当前 \(modelLabel)")
        .accessibilityHint(model.isStreaming
            ? "生成过程中不能切换，等这一轮结束"
            : "打开模型列表")
    }

    // MARK: Actions

    private func submit() {
        guard canSubmit, !isSubmitting, !model.isSending else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = model.attachments
        sendFailure = nil
        isSubmitting = true
        Task {
            do {
                try await model.send(text: text, attachments: attachments)
                // Only clear what was actually sent: the user may have started
                // typing the next message while the prompt was in flight.
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                    draft = ""
                }
                // Drop exactly what went out; anything queued mid-flight stays,
                // and the staged temp file is no longer needed.
                for attachment in attachments {
                    model.removeAttachment(id: attachment.id)
                    AttachmentStaging.discard(attachment)
                }
                onSent()
            } catch {
                sendFailure = DshError.normalize(error)
            }
            isSubmitting = false
        }
    }

    private func retry() {
        if sendFailure != nil {
            sendFailure = nil
            submit()
        } else if screenFailure != nil {
            onRetryScreen()
        } else {
            Task { await model.reload() }
        }
    }

    private func dismissError() {
        if sendFailure != nil {
            sendFailure = nil
        } else if screenFailure != nil {
            screenFailure = nil
        } else {
            model.dismissError()
        }
    }
}

// MARK: - Streaming text

/// Prints the arrived text at a readable pace and keeps a tail cursor on it.
///
/// The host sends assistant text in irregular lumps. Showing a lump the moment
/// it lands reads as stutter, so this view keeps `shown` (how many characters
/// are visible) behind `text.count` and advances it on a 20 Hz tick:
///
/// * at least `minimumStep` characters per tick, so a slow model's last few
///   characters still arrive promptly;
/// * at most a sixth of the backlog per tick, so a burst is spread over ~6
///   ticks instead of landing in one frame and vanishing.
///
/// When the item stops streaming the full text is shown at once, so the last
/// word can never be held back by the pacer.
private struct ChatStreamingText: View {
    let text: String
    let isStreaming: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = 0
    @State private var cursorVisible = true
    @State private var ticker = Timer.publish(every: 1.0 / 10.0, on: .main, in: .common).autoconnect()

    private static let minimumStep = 2

    private var visible: String {
        guard shown < text.count else { return text }
        return String(text.prefix(max(0, shown)))
    }

    /// Paced redraws re-parse Markdown, which is cheap for a paragraph and not
    /// cheap for a very long reply; past this length the live draft is drawn as
    /// plain body text and the finished message is rendered as Markdown once.
    /// The threshold is a UI cost choice, not a product limit.
    private var usesPlainText: Bool { text.count > 2_000 }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xs) {
            Group {
                if usesPlainText {
                    Text(visible)
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    MarkdownText(text: visible, isSelectable: false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isStreaming && !reduceMotion {
                    tailCursor
                }
            }
            if isStreaming {
                Text("正在生成")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isStreaming ? "助手回复，正在生成" : "助手回复")
        .onReceive(ticker) { _ in advance() }
        .onAppear {
            // A finished reply (or Reduce Motion) is shown in full at once. A
            // live draft starts just behind its tail, so scrolling the row out
            // of view and back does not replay the whole reply.
            if !isStreaming || reduceMotion {
                shown = text.count
            } else {
                shown = max(0, text.count - 120)
            }
        }
        .onChange(of: isStreaming) { streaming in
            if !streaming { shown = text.count }
        }
    }

    private var tailCursor: some View {
        Capsule(style: .continuous)
            .fill(DshColor.accent)
            .frame(width: 3, height: 16)
            .opacity(cursorVisible ? 1 : 0.25)
            .offset(x: 2, y: 3)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                    cursorVisible = false
                }
            }
            .accessibilityHidden(true)
    }

    private func advance() {
        guard isStreaming, !reduceMotion else {
            if shown != text.count { shown = text.count }
            return
        }
        let target = text.count
        if shown > target { shown = target }
        let backlog = target - shown
        guard backlog > 0 else { return }
        let step = max(Self.minimumStep, Int((Double(backlog) / 6.0).rounded(.up)))
        shown = min(target, shown + step)
    }
}

// MARK: - Rows

/// A message the user sent: right-aligned bubble, attachments beneath the text.
private struct ChatUserBubble: View {
    let item: ChatItem

    private var text: String {
        item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: DshSpacing.xxl)
            VStack(alignment: .leading, spacing: DshSpacing.xs) {
                if !text.isEmpty {
                    Text(text)
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if !item.attachments.isEmpty {
                    ChatAttachmentChips(attachments: item.attachments)
                }
            }
            .padding(.horizontal, DshSpacing.m)
            .padding(.vertical, DshSpacing.s + 2)
            .background(DshColor.bubbleBackground)
            .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous)
                    .strokeBorder(DshColor.bubbleBorder, lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if !text.isEmpty { parts.append(text) }
        if !item.attachments.isEmpty {
            parts.append("\(item.attachments.count) 个附件")
        }
        if let time = item.time {
            parts.append(RelativeTime.spoken(time))
        }
        return "我说：\(parts.joined(separator: "，"))"
    }
}

/// One assistant message: optional collapsed reasoning, the body (paced while it
/// streams), and an "interrupted" badge when the turn was stopped.
private struct ChatAssistantMessage: View {
    let item: ChatItem
    /// The client-side choice from Settings; the Host still sends reasoning.
    var showsReasoning: Bool = true

    @State private var reasoningExpanded = false

    private var bodyText: String {
        item.displayText
    }

    private var isThinking: Bool {
        item.streaming && bodyText.isEmpty && !item.reasoning.isEmpty
    }

    private var isPreparing: Bool {
        item.streaming && bodyText.isEmpty && item.reasoning.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            if showsReasoning, !item.reasoning.isEmpty {
                reasoningDisclosure
            }

            if isThinking {
                HStack(spacing: DshSpacing.s) {
                    ProgressView().scaleEffect(0.75)
                    Text("正在思考…")
                        .font(DshFont.footnote)
                        .foregroundColor(DshColor.textSecondary)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("助手正在思考")
            } else if isPreparing {
                HStack(spacing: DshSpacing.s) {
                    ProgressView().scaleEffect(0.75)
                    Text("正在准备…")
                        .font(DshFont.footnote)
                        .foregroundColor(DshColor.textSecondary)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("助手正在准备回复")
            }

            if item.streaming {
                if !bodyText.isEmpty {
                    ChatStreamingText(text: bodyText, isStreaming: true)
                }
            } else if !bodyText.isEmpty {
                MarkdownText(text: bodyText, isSelectable: true)
                    .opacity(item.interrupted ? 0.85 : 1)
            }

            if item.interrupted {
                DshBadge(text: "已中断", tone: DshColor.warning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var reasoningDisclosure: some View {
        DisclosureGroup(isExpanded: $reasoningExpanded) {
            Text(item.reasoning)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, DshSpacing.xs)
        } label: {
            HStack(spacing: DshSpacing.xs) {
                Image(systemName: "brain")
                    .font(DshFont.caption)
                Text(item.streaming ? "思考中…" : "思考过程")
                    .font(DshFont.caption)
                Spacer(minLength: 0)
            }
            .foregroundColor(DshColor.textTertiary)
        }
        .accessibilityLabel("思考过程")
    }
}

/// The attempt that is streaming right now, drawn from ``StreamingDraftStore``.
///
/// This row is the point of the split: the store is the only thing a chunk
/// invalidates, so a reply arriving at 10 Hz redraws this view and leaves the
/// transcript above, the header and the composer untouched. It draws nothing
/// while no turn is running, which is what makes it safe to mount
/// unconditionally at the end of the transcript.
private struct ChatLiveDraftRow: View {
    @ObservedObject var stream: StreamingDraftStore
    /// The client-side choice from Settings; the Host still sends reasoning.
    var showsReasoning: Bool = true

    @State private var reasoningExpanded = false

    var body: some View {
        Group {
            if stream.active {
                VStack(alignment: .leading, spacing: DshSpacing.s) {
                    if showsReasoning, !stream.reasoning.isEmpty {
                        reasoningDisclosure
                    }
                    if stream.text.isEmpty {
                        busyLine
                    } else {
                        ChatStreamingText(text: stream.text, isStreaming: stream.streaming)
                    }
                    if !stream.toolCalls.isEmpty {
                        ChatProcessGroupRow(items: stream.toolCalls)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
            }
        }
    }

    /// Shown until the first text delta (or the first tool call) arrives.
    private var busyLine: some View {
        HStack(spacing: DshSpacing.s) {
            ProgressView().scaleEffect(0.75)
            Text(busyLabel)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("助手正在生成回复")
    }

    private var busyLabel: String {
        if !stream.toolCalls.isEmpty { return "正在使用工具…" }
        // Reasoning arrives before the answer; saying "准备" while it is visibly
        // thinking read as if nothing had started.
        return stream.reasoning.isEmpty ? "正在准备…" : "正在思考…"
    }

    private var reasoningDisclosure: some View {
        DisclosureGroup(isExpanded: $reasoningExpanded) {
            Text(stream.reasoning)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, DshSpacing.xs)
        } label: {
            HStack(spacing: DshSpacing.xs) {
                Image(systemName: "brain")
                    .font(DshFont.caption)
                Text(stream.streaming ? "思考中…" : "思考过程")
                    .font(DshFont.caption)
                Spacer(minLength: 0)
            }
            .foregroundColor(DshColor.textTertiary)
        }
        .accessibilityLabel("思考过程")
    }
}

/// One tool call, folded into a single line until tapped.
/// A run of consecutive tool calls, folded into one row.
///
/// Collapsed it is a single line — how many calls, which tools, how they ended.
/// Tapping it opens every call with its command and output, because "a dozen bash
/// commands" is one step of the agent's work, not a dozen messages to scroll past.
/// One turn's process run: its tool calls, and the settled steps that carried
/// only reasoning.
///
/// DSH keeps both inside a single folded group per turn. Folding only the tool
/// rows left the reasoning-only steps in between as empty bubbles and split one
/// turn into a fold per model step.
private struct ChatProcessGroupRow: View {
    let items: [ChatItem]

    @State private var expanded = false

    private var toolItems: [ChatItem] { items.filter { $0.role == .tool } }

    private var busyCount: Int {
        toolItems.filter { item in
            guard let status = item.toolStatus else { return true }
            switch status {
            case .streaming, .running, .awaitingApproval: return true
            case .succeeded, .failed, .denied, .cancelled: return false
            }
        }.count
    }

    private var failedCount: Int { toolItems.filter { $0.toolStatus == .failed }.count }
    private var awaitingCount: Int { toolItems.filter { $0.toolStatus == .awaitingApproval }.count }

    /// "bash ×4 · read ×2" — tool names in first-seen order.
    private var toolSummary: String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for item in toolItems {
            let name = item.toolName.flatMap { $0.isEmpty ? nil : $0 } ?? "工具"
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        return order
            .map { name in counts[name] == 1 ? name : "\(name) ×\(counts[name] ?? 1)" }
            .joined(separator: " · ")
    }

    /// A run with no tool call at all is pure reasoning ("思考过程").
    private var title: String {
        if toolItems.isEmpty { return "思考过程" }
        return toolItems.count == 1 ? "1 个工具调用" : "\(toolItems.count) 个工具调用"
    }

    private var statusLabel: String {
        if awaitingCount > 0 { return "等待批准" }
        if busyCount > 0 { return "运行中" }
        if failedCount > 0 { return "\(failedCount) 个失败" }
        return "完成"
    }

    private var statusTone: Color {
        if awaitingCount > 0 { return DshColor.warning }
        if busyCount > 0 { return DshColor.busy }
        if failedCount > 0 { return DshColor.danger }
        return DshColor.success
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            Button {
                withAnimation(.easeOut(duration: DshMotion.quick)) {
                    expanded.toggle()
                }
            } label: {
                header
            }
            .buttonStyle(.plain)
            .accessibilityLabel(toolItems.isEmpty ? "思考过程，\(statusLabel)" : "\(title)，\(toolSummary)，\(statusLabel)")
            .accessibilityHint(expanded ? "收起" : "展开这一步的过程")

            if expanded {
                VStack(alignment: .leading, spacing: DshSpacing.xs) {
                    ForEach(items) { item in
                        if item.role == .tool {
                            ChatToolRow(item: item, startsExpanded: true)
                        } else {
                            ChatProcessStepRow(item: item)
                        }
                    }
                }
            }
        }
        .padding(DshSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.card)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                .strokeBorder(DshColor.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            statusIcon
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DshFont.monoCallout)
                    .foregroundColor(DshColor.text)
                if !toolItems.isEmpty {
                    Text(toolSummary)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            Text(statusLabel)
                .font(DshFont.caption2)
                .foregroundColor(statusTone)
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(DshFont.caption2)
                .foregroundColor(DshColor.textTertiary)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusIcon: some View {
        if busyCount > 0 {
            ProgressView().scaleEffect(0.7)
        } else if failedCount > 0 {
            Image(systemName: "xmark.octagon.fill")
                .font(DshFont.caption)
                .foregroundColor(DshColor.danger)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(DshFont.caption)
                .foregroundColor(DshColor.success)
        }
    }
}

/// One settled step inside an opened process run.
///
/// These steps carry no answer text of their own (that is why they are process
/// items at all), so what is left to show is the reasoning: the phone used to
/// draw them as empty bubbles instead.
private struct ChatProcessStepRow: View {
    let item: ChatItem

    private var body_: String {
        let reasoning = item.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reasoning.isEmpty { return reasoning }
        return item.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xs) {
            HStack(spacing: DshSpacing.xs) {
                Image(systemName: "brain")
                    .font(DshFont.caption)
                Text(item.step.map { "第 \($0) 步 · 思考过程" } ?? "思考过程")
                    .font(DshFont.caption)
                Spacer(minLength: 0)
            }
            .foregroundColor(DshColor.textTertiary)
            if body_.isEmpty {
                Text("这一步没有留下可展开的内容。")
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textTertiary)
            } else {
                Text(body_)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, DshSpacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("思考过程")
    }
}

private struct ChatToolRow: View {
    let item: ChatItem
    /// Used inside an opened group: the user already asked for the details.
    var startsExpanded = false

    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            Button {
                withAnimation(.easeOut(duration: DshMotion.quick)) {
                    expanded.toggle()
                }
            } label: {
                header
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityHint(expanded ? "收起调用详情" : "展开调用详情")
            .accessibilityValue(item.toolStatus?.rawValue ?? "")

            if expanded {
                details
            }
        }
        .onAppear {
            if startsExpanded, !expanded { expanded = true }
        }
        .padding(DshSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.card)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                .strokeBorder(DshColor.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            statusIcon
            VStack(alignment: .leading, spacing: 2) {
                Text(item.toolName ?? "工具")
                    .font(DshFont.monoCallout)
                    .foregroundColor(DshColor.text)
                    .lineLimit(1)
                // A bash call's command is part of its detail, not its summary: it
                // made a collapsed row tall and showed the whole command line
                // before the user asked for anything.
                if expanded, let preview = argumentPreview {
                    Text(preview)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Text(statusLabel)
                .font(DshFont.caption2)
                .foregroundColor(statusTone)
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(DshFont.caption2)
                .foregroundColor(DshColor.textTertiary)
        }
        .contentShape(Rectangle())
    }

    /// No status yet (the call just appeared) reads as in-flight, like `running`.
    private var isBusy: Bool {
        guard let status = item.toolStatus else { return true }
        switch status {
        case .streaming, .running, .awaitingApproval: return true
        case .succeeded, .failed, .denied, .cancelled: return false
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if isBusy {
            ProgressView().scaleEffect(0.7)
        } else if let symbol = statusSymbol {
            Image(systemName: symbol)
                .font(DshFont.caption)
                .foregroundColor(statusTone)
        }
    }

    private var statusSymbol: String? {
        guard let status = item.toolStatus else { return nil }
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .denied: return "hand.raised.fill"
        case .cancelled: return "minus.circle.fill"
        case .streaming, .running, .awaitingApproval: return nil
        }
    }

    private var statusLabel: String {
        guard let status = item.toolStatus else { return "运行中" }
        switch status {
        case .streaming, .running: return "运行中"
        case .awaitingApproval: return "等待批准"
        case .succeeded: return "完成"
        case .failed: return "失败"
        case .denied: return "被拒绝"
        case .cancelled: return "已取消"
        }
    }

    private var statusTone: Color {
        guard let status = item.toolStatus else { return DshColor.busy }
        switch status {
        case .failed: return DshColor.danger
        case .denied, .awaitingApproval: return DshColor.warning
        case .succeeded: return DshColor.success
        case .streaming, .running, .cancelled: return DshColor.textTertiary
        }
    }

    /// A one-line hint about what the call is doing, read from the argument JSON
    /// when the shape is one we know; otherwise the raw head of the payload.
    private var argumentPreview: String? {
        guard let raw = item.toolArguments?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if let data = raw.data(using: .utf8), let value = try? JSONValue.decode(from: data) {
            for key in ["command", "path", "file_path", "query", "url", "name", "prompt"] {
                if let text = value.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    return text.replacingOccurrences(of: "\n", with: " ")
                }
            }
            if let argv = value.array("command")?.compactMap({ $0.stringValue }), !argv.isEmpty {
                return argv.joined(separator: " ")
            }
        }
        return raw.count > 160 ? String(raw.prefix(160)) + "…" : raw
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            if let arguments = item.toolArguments?.trimmingCharacters(in: .whitespacesAndNewlines),
               !arguments.isEmpty {
                Text("参数")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .textCase(.uppercase)
                MonoBlock(text: arguments, maxHeight: 200)
            }
            if let result = item.toolResult?.trimmingCharacters(in: .whitespacesAndNewlines),
               !result.isEmpty {
                Text("结果")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .textCase(.uppercase)
                MonoBlock(text: result, maxHeight: 260)
            }
            if let failure = item.failureMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
               !failure.isEmpty {
                Text(failure)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.toolArguments?.isEmpty ?? true, item.toolResult?.isEmpty ?? true,
               item.failureMessage?.isEmpty ?? true {
                Text("这次调用没有附带内容。")
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessibilityTitle: String {
        var parts: [String] = ["工具调用", item.toolName ?? "工具"]
        if let preview = argumentPreview { parts.append(preview) }
        parts.append(statusLabel)
        return parts.joined(separator: "，")
    }
}

/// A system line ("已中断", "达到长度上限", …) and, when the host attached one, a
/// failure message. Never a dead end: it reads as prose, not as an error banner.
private struct ChatNoticeRow: View {
    let item: ChatItem

    var body: some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            Image(systemName: symbol)
                .font(DshFont.caption)
                .foregroundColor(tone)
                .accessibilityHidden(true)
            Text(text)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DshSpacing.m)
        .padding(.vertical, DshSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private var text: String {
        if let failure = item.failureMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !failure.isEmpty {
            return failure
        }
        let body = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { return body }
        switch item.noticeKind ?? "" {
        case "error": return "这一轮出错了。"
        case "aborted": return "这一轮已中断。"
        case "interrupted": return "这一轮已中断。"
        case "max-tokens": return "回复达到长度上限，可以继续让它说下去。"
        case "blocked": return "这一步被安全策略拦住了。"
        case "retry": return "正在重试…"
        default: return "系统提示"
        }
    }

    private var symbol: String {
        switch item.noticeKind ?? "" {
        case "error": return "exclamationmark.triangle.fill"
        case "max-tokens": return "text.badge.xmark"
        case "blocked": return "hand.raised.fill"
        case "retry": return "arrow.clockwise"
        case "aborted", "interrupted": return "stop.circle"
        default: return "info.circle"
        }
    }

    private var tone: Color {
        switch item.noticeKind ?? "" {
        case "error": return DshColor.danger
        case "max-tokens", "blocked": return DshColor.warning
        case "retry": return DshColor.busy
        default: return DshColor.textTertiary
        }
    }
}

/// The live todo list the host agent maintains, folded to one line.
private struct ChatTodoDisclosure: View {
    let items: [TodoItem]

    @State private var expanded = false

    private var doneCount: Int {
        items.filter { isDone($0.status) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            Button {
                withAnimation(.easeOut(duration: DshMotion.quick)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Image(systemName: "checklist")
                        .font(DshFont.subheadline)
                        .foregroundColor(DshColor.textSecondary)
                    Text("待办 \(doneCount)/\(items.count)")
                        .font(DshFont.subheadlineEmphasized)
                        .foregroundColor(DshColor.text)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(DshFont.caption2)
                        .foregroundColor(DshColor.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("待办事项，\(items.count) 项，已完成 \(doneCount) 项")
            .accessibilityHint(expanded ? "收起待办" : "展开待办")

            if expanded {
                VStack(alignment: .leading, spacing: DshSpacing.s) {
                    ForEach(items) { todo in
                        HStack(alignment: .top, spacing: DshSpacing.s) {
                            Image(systemName: symbol(for: todo.status))
                                .font(DshFont.footnote)
                                .foregroundColor(tone(for: todo.status))
                                .accessibilityHidden(true)
                            Text(todo.text)
                                .font(DshFont.footnote)
                                .foregroundColor(isDone(todo.status) ? DshColor.textSecondary : DshColor.text)
                                .strikethrough(isDone(todo.status))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(todo.text)
                        .accessibilityValue(spokenStatus(todo.status))
                    }
                }
            }
        }
        .padding(DshSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.card)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                .strokeBorder(DshColor.hairline, lineWidth: 1)
        )
    }

    private func isDone(_ status: String) -> Bool {
        let value = status.lowercased()
        return value.contains("done") || value.contains("complete") || value.contains("finish")
    }

    private func isActive(_ status: String) -> Bool {
        let value = status.lowercased()
        return value.contains("progress") || value.contains("active") || value.contains("running") || value.contains("doing")
    }

    private func symbol(for status: String) -> String {
        if isDone(status) { return "checkmark.circle.fill" }
        if isActive(status) { return "circle.dotted" }
        return "circle"
    }

    private func tone(for status: String) -> Color {
        if isDone(status) { return DshColor.success }
        if isActive(status) { return DshColor.busy }
        return DshColor.textTertiary
    }

    private func spokenStatus(_ status: String) -> String {
        if isDone(status) { return "已完成" }
        if isActive(status) { return "进行中" }
        return "待开始"
    }
}

/// Attachments shown on a user row: read-only chips (the composer owns editing).
private struct ChatAttachmentChips: View {
    let attachments: [ChatAttachment]

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xxs) {
            ForEach(attachments) { attachment in
                HStack(spacing: DshSpacing.xs) {
                    Image(systemName: attachment.kind == .image ? "photo" : "doc")
                        .font(DshFont.caption2)
                        .foregroundColor(DshColor.textSecondary)
                        .accessibilityHidden(true)
                    Text(attachment.name)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))
                        .font(DshFont.monoCaption2)
                        .foregroundColor(DshColor.textTertiary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("附件 \(attachment.name)")
            }
        }
    }
}

/// An inline, dismissible warning with no retry (attachment problems are fixed by
/// picking again, not by retrying).
private struct ChatInlineWarning: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            Image(systemName: "exclamationmark.circle")
                .font(DshFont.caption)
                .foregroundColor(DshColor.warning)
                .accessibilityHidden(true)
            Text(text)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, DshSpacing.m)
        .padding(.vertical, DshSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.well)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Model switcher

/// The composer's quick model switcher.
///
/// It reads the live `models/catalog` grouped by provider and switches **this
/// session** through `session/selectModel` — the selection the Host records and
/// later restores for the session. The Settings screen keeps the client-wide
/// *default* preference, which is a different thing; both can disagree, and that
/// is intended.
private struct ChatModelPicker: View {
    let catalog: ModelCatalog?
    let current: ModelSelection?
    let failure: String?
    let isBusy: Bool
    let onChoose: (ModelSelection) -> Void
    let onReload: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if isBusy {
                    Section {
                        Label("正在生成回复，本轮结束后可以切换模型", systemImage: "hourglass")
                            .font(DshFont.footnote)
                            .foregroundColor(DshColor.textSecondary)
                    }
                }

                if let failure, !failure.isEmpty {
                    Section {
                        Text(failure)
                            .font(DshFont.footnote)
                            .foregroundColor(DshColor.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let current {
                    Section {
                        HStack(alignment: .top, spacing: DshSpacing.s) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("当前会话")
                                    .font(DshFont.caption)
                                    .foregroundColor(DshColor.textSecondary)
                                Text("\(current.provider)/\(current.model)")
                                    .font(DshFont.monoCaption)
                                    .foregroundColor(DshColor.text)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                if let effort = current.reasoningEffort, !effort.isEmpty {
                                    Text("推理强度 \(effort)")
                                        .font(DshFont.caption2)
                                        .foregroundColor(DshColor.textTertiary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }

                if let catalog, !catalog.groups.isEmpty {
                    ForEach(catalog.groups) { group in
                        Section {
                            ForEach(group.models) { info in
                                Button {
                                    onChoose(selection(for: info))
                                } label: {
                                    row(info)
                                }
                                .buttonStyle(.plain)
                                .disabled(isBusy)
                            }
                        } header: {
                            Text(group.name)
                                .font(DshFont.caption)
                                .foregroundColor(DshColor.textSecondary)
                                .textCase(.uppercase)
                        }
                    }
                } else {
                    Section {
                        HStack(spacing: DshSpacing.s) {
                            if catalog == nil {
                                ProgressView().scaleEffect(0.8)
                            }
                            Text(catalog == nil ? "正在读取主机的模型目录…" : "主机没有报告可选模型。")
                                .font(DshFont.footnote)
                                .foregroundColor(DshColor.textSecondary)
                        }
                    }
                }

                if let catalog, !catalog.failures.isEmpty {
                    Section {
                        ForEach(catalog.failures.keys.sorted(), id: \.self) { provider in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider)
                                    .font(DshFont.monoCaption)
                                    .foregroundColor(DshColor.text)
                                Text(catalog.failures[provider] ?? "")
                                    .font(DshFont.caption)
                                    .foregroundColor(DshColor.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } header: {
                        Text("未就绪的渠道")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .textCase(.uppercase)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("切换模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        onReload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("重新读取模型目录")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func selection(for info: ModelInfo) -> ModelSelection {
        ModelSelection(
            provider: info.provider,
            model: info.id,
            reasoningEffort: info.defaultEffort ?? info.efforts.first?.id
        )
    }

    private func isCurrent(_ info: ModelInfo) -> Bool {
        guard let current else { return false }
        return current.provider == info.provider && current.model == info.id
    }

    private func row(_ info: ModelInfo) -> some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.name)
                    .font(isCurrent(info) ? DshFont.bodyEmphasized : DshFont.body)
                    .foregroundColor(DshColor.text)
                    .multilineTextAlignment(.leading)
                Text(detail(for: info))
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if isCurrent(info) {
                Image(systemName: "checkmark")
                    .font(DshFont.subheadlineEmphasized)
                    .foregroundColor(DshColor.accent)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(info.name)，\(detail(for: info))")
        .accessibilityValue(isCurrent(info) ? "当前使用" : "")
        .accessibilityAddTraits(isCurrent(info) ? [.isSelected] : [])
    }

    private func detail(for info: ModelInfo) -> String {
        var parts: [String] = []
        if let description = info.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            parts.append(description)
        }
        parts.append(info.id)
        if info.efforts.count > 1 {
            parts.append("\(info.efforts.count) 档推理强度")
        }
        return parts.joined(separator: " · ")
    }
}
