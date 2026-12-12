//
//  ChatView.swift
//  PingIsland
//
//  Redesigned chat interface with clean visual hierarchy
//

import Combine
import SwiftUI
import os.log

/// Natural inner height of the chat transcript (LazyVStack pre-frame), used to
/// hug the panel tightly around short conversations when a question form is
/// shown beneath. Local to ChatView — distinct from the cross-view
/// OpenedChatContentHeightPreferenceKey that drives panel sizing.
struct ChatTranscriptNaturalHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ChatView: View {
    let sessionId: String
    let initialSession: SessionState
    let sessionMonitor: SessionMonitor
    @ObservedObject var viewModel: NotchViewModel

    @State private var inputText: String = ""
    @State private var history: [ChatHistoryItem] = []
    @State private var session: SessionState
    @State private var isLoading: Bool = true
    @State private var hasLoadedOnce: Bool = false
    @State private var shouldScrollToBottom: Bool = false
    @State private var isAutoscrollPaused: Bool = false
    @State private var newMessageCount: Int = 0
    @State private var previousHistoryCount: Int = 0
    @State private var isBottomVisible: Bool = true
    @State private var measuredTranscriptHeight: CGFloat = 0
    @FocusState private var isInputFocused: Bool

    init(sessionId: String, initialSession: SessionState, sessionMonitor: SessionMonitor, viewModel: NotchViewModel) {
        self.sessionId = sessionId
        self.initialSession = initialSession
        self.sessionMonitor = sessionMonitor
        self._viewModel = ObservedObject(wrappedValue: viewModel)
        self._session = State(initialValue: initialSession)

        // Initialize from cache if available (prevents loading flicker on view recreation)
        let cachedHistory = ChatHistoryManager.shared.history(for: sessionId)
        let alreadyLoaded = !cachedHistory.isEmpty
        self._history = State(initialValue: cachedHistory)
        self._isLoading = State(initialValue: !alreadyLoaded)
        self._hasLoadedOnce = State(initialValue: alreadyLoaded)
    }

    /// Whether we're waiting for approval
    private var isWaitingForApproval: Bool {
        session.phase.isWaitingForApproval
    }

    /// Extract the tool name if waiting for approval
    private var approvalTool: String? {
        session.phase.approvalToolName
    }

    private var activeQuestionIntervention: SessionIntervention? {
        guard session.intervention?.kind == .question else { return nil }
        return session.intervention
    }

    /// When an external client like Qoder is waiting for input, top-align sparse
    /// history so the reminder area doesn't leave a large empty gap above it.
    private var shouldTopAlignMessages: Bool {
        activeQuestionIntervention != nil
    }

    /// Initial AskUserQuestion popups usually have only a few history rows.
    /// Cap the transcript region so the panel hugs the content instead of
    /// reserving a large empty column above the question form.
    private var compactTranscriptMaxHeight: CGFloat? {
        guard activeQuestionIntervention != nil else { return nil }
        return 300
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                // Header
                chatHeader

                // Messages
                if isLoading {
                    loadingState
                } else if history.isEmpty {
                    emptyState
                } else {
                    messageList
                        .frame(maxHeight: compactTranscriptMaxHeight, alignment: .top)
                }

                // Approval bar, question form, or Input bar
                if let intervention = activeQuestionIntervention {
                    questionForm(intervention)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .bottom)),
                            removal: .opacity
                        ))
                } else if let tool = approvalTool {
                    approvalBar(tool: tool)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .bottom)),
                            removal: .opacity
                        ))
                } else if canSendMessages {
                    inputBar
                        .transition(.opacity)
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isWaitingForApproval)
        .animation(nil, value: viewModel.status)
        .task {
            // Skip if already loaded (prevents redundant work on view recreation)
            guard !hasLoadedOnce else { return }
            hasLoadedOnce = true

            // Check if already loaded (from previous visit)
            if ChatHistoryManager.shared.isLoaded(sessionId: sessionId) {
                history = ChatHistoryManager.shared.history(for: sessionId)
                isLoading = false
                return
            }

            // Load in background, show loading state
            await ChatHistoryManager.shared.loadFromFile(sessionId: sessionId, cwd: session.cwd)
            history = ChatHistoryManager.shared.history(for: sessionId)

            withAnimation(.easeOut(duration: 0.2)) {
                isLoading = false
            }
        }
        .onReceive(ChatHistoryManager.shared.$histories) { histories in
            // Update when count changes, last item differs, or content changes (e.g., tool status)
            if let newHistory = histories[sessionId] {
                let countChanged = newHistory.count != history.count
                let lastItemChanged = newHistory.last?.id != history.last?.id
                // Always update - the @Published ensures we only get notified on real changes
                // This allows tool status updates (waitingForApproval -> running) to reflect
                if countChanged || lastItemChanged || newHistory != history {
                    // Track new messages when autoscroll is paused
                    if isAutoscrollPaused && newHistory.count > previousHistoryCount {
                        let addedCount = newHistory.count - previousHistoryCount
                        newMessageCount += addedCount
                        previousHistoryCount = newHistory.count
                    }

                    history = newHistory

                    // Auto-scroll to bottom only if autoscroll is NOT paused
                    if !isAutoscrollPaused && countChanged {
                        shouldScrollToBottom = true
                    }

                    // If we have data, skip loading state (handles view recreation)
                    if isLoading && !newHistory.isEmpty {
                        isLoading = false
                    }
                }
            } else if hasLoadedOnce {
                // Session was loaded but is now gone (removed via /clear) - navigate back
                viewModel.exitChat()
            }
        }
        .onReceive(sessionMonitor.$instances) { sessions in
            if let updated = sessions.first(where: { $0.sessionId == sessionId }),
               updated != session {
                // Check if permission was just accepted (transition from waitingForApproval to processing)
                let wasWaiting = isWaitingForApproval
                session = updated
                let isNowProcessing = updated.phase == .processing

                if wasWaiting && isNowProcessing {
                    // Scroll to bottom after permission accepted (with slight delay)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        shouldScrollToBottom = true
                    }
                }
            }
        }
        .onChange(of: canSendMessages) { _, canSend in
            // Auto-focus input when tmux messaging becomes available
            if canSend && !isInputFocused {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isInputFocused = true
                }
            }
        }
        .onAppear {
            syncSessionFromMonitor()

            // Auto-focus input when chat opens and tmux messaging is available
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if canSendMessages {
                    isInputFocused = true
                }
            }
        }
        .onPreferenceChange(ChatTranscriptNaturalHeightPreferenceKey.self) { height in
            measuredTranscriptHeight = height
        }
    }

    // MARK: - Header

    @State private var isHeaderHovered = false

    private var chatHeader: some View {
        Button {
            viewModel.exitChat()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white.opacity(isHeaderHovered ? 1.0 : 0.6))
                    .frame(width: 24, height: 24)

                chatHeaderTitle
                    .lineLimit(1)
                    .opacity(isHeaderHovered ? 1.0 : 0.92)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isHeaderHovered ? Color.white.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHeaderHovered = $0 }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.2))
        .overlay(alignment: .bottom) {
            LinearGradient(
                colors: [fadeColor.opacity(0.7), fadeColor.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
            .offset(y: 24) // Push below header
            .allowsHitTesting(false)
        }
        .zIndex(1) // Render above message list
    }

    /// Title styled to match the session list rows: "project · session title"
    /// with the project prefix slightly smaller/lighter than the session title.
    private var chatHeaderTitle: Text {
        let baseSize = CGFloat(AppSettings.contentFontSize)
        let projectSize = max(11, baseSize - 1)
        let titleSize = max(12, baseSize + 1)

        if session.usesTitleOnlySubagentPresentation || session.shouldHideProjectContextInUI {
            return Text(session.titleOnlySubagentDisplayTitle)
                .font(.system(size: titleSize, weight: .bold))
                .foregroundColor(.white)
        }

        return Text(session.projectName)
            .font(.system(size: projectSize, weight: .semibold))
            .foregroundColor(.white.opacity(0.84))
        + Text(" · ")
            .font(.system(size: projectSize, weight: .bold))
            .foregroundColor(.white.opacity(0.34))
        + Text(session.displayTitle)
            .font(.system(size: titleSize, weight: .bold))
            .foregroundColor(.white)
    }

    /// Whether the session is currently processing
    private var isProcessing: Bool {
        session.phase == .processing || session.phase == .compacting
    }

    private var assistantAccentColor: Color {
        session.clientTintColor
    }

    private var assistantTextColor: Color {
        .white.opacity(0.9)
    }

    private var processingAccentColor: Color {
        session.clientTintColor
    }

    /// Get the last user message ID for stable text selection per turn
    private var lastUserMessageId: String {
        for item in history.reversed() {
            if case .user = item.type {
                return item.id
            }
        }
        return ""
    }

    // MARK: - Loading State

    private var loadingState: some View {
        VStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white.opacity(0.4)))
                .scaleEffect(0.8)
            Text("Loading messages...")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 24))
                .foregroundColor(.white.opacity(0.2))
            Text("No messages yet")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Message List

    /// Background color for fade gradients
    private let fadeColor = Color(red: 0.00, green: 0.00, blue: 0.00)

    private var messageList: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 16) {
                        // Invisible anchor at bottom (first due to flip)
                        Color.clear
                            .frame(height: 1)
                            .id("bottom")

                        // Processing indicator at bottom (first due to flip)
                        if isProcessing {
                            ProcessingIndicatorView(turnId: lastUserMessageId, color: processingAccentColor)
                                .padding(.horizontal, 16)
                                .scaleEffect(x: 1, y: -1)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.95)).combined(with: .offset(y: -4)),
                                    removal: .opacity
                                ))
                        }

                        ForEach(history.reversed()) { item in
                            MessageItemView(
                                item: item,
                                sessionId: sessionId,
                                assistantAccentColor: assistantAccentColor,
                                assistantTextColor: assistantTextColor,
                                onActivateSession: { focusTerminal() }
                            )
                                .padding(.horizontal, 16)
                                .scaleEffect(x: 1, y: -1)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.98)),
                                    removal: .opacity
                                ))
                        }
                    }
                    .padding(.top, shouldTopAlignMessages ? 10 : 20)
                    .padding(.bottom, shouldTopAlignMessages ? 12 : 20)
                    .background(
                        // Publish the transcript's natural content height so the
                        // panel can hug it tightly when the conversation above an
                        // active question is short, instead of always reserving
                        // the full compactTranscriptMaxHeight.
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: ChatTranscriptNaturalHeightPreferenceKey.self,
                                value: geo.size.height
                            )
                        }
                    )
                    .frame(
                        maxWidth: .infinity,
                        // Skip the fill-available minHeight while a question is
                        // active — let the LazyVStack take its natural inner
                        // height so the parent's maxHeight cap (compactTranscriptMaxHeight)
                        // hugs the actual transcript.
                        minHeight: shouldTopAlignMessages ? nil : geometry.size.height,
                        // The scroll view is vertically flipped below. `.top` keeps sparse
                        // chats visually anchored near the footer, while `.bottom` moves
                        // intervention reminders upward so they don't leave a large blank area.
                        alignment: shouldTopAlignMessages ? .bottom : .top
                    )
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isProcessing)
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: history.count)
                }
                .scaleEffect(x: 1, y: -1)
                .onChange(of: shouldScrollToBottom) { _, shouldScroll in
                    if shouldScroll {
                        withAnimation(.easeOut(duration: 0.3)) {
                            // In inverted scroll, use .bottom anchor to scroll to the visual bottom
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                        shouldScrollToBottom = false
                        resumeAutoscroll()
                    }
                }
                // New messages indicator overlay
                .overlay(alignment: .bottom) {
                    if isAutoscrollPaused && newMessageCount > 0 {
                        NewMessagesIndicator(count: newMessageCount) {
                            withAnimation(.easeOut(duration: 0.3)) {
                                // In inverted scroll, use .bottom anchor to scroll to the visual bottom
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                            resumeAutoscroll()
                        }
                        .padding(.bottom, 16)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .bottom)),
                            removal: .opacity
                        ))
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isAutoscrollPaused && newMessageCount > 0)
            }
        }
    }

    // MARK: - Input Bar

    /// Can send messages only to a live session that runs in tmux.
    /// See `ChatMessageDelivery.canSend(to:)`.
    private var canSendMessages: Bool {
        ChatMessageDelivery.canSend(to: session)
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("Message Claude...", text: $inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(.white)
                .focused($isInputFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20)
                                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
                        )
                )
                .onSubmit {
                    sendMessage()
                }

            Button {
                sendMessage()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundColor(inputText.isEmpty ? .white.opacity(0.2) : .white.opacity(0.9))
            }
            .buttonStyle(.plain)
            .disabled(inputText.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.2))
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [fadeColor.opacity(0), fadeColor.opacity(0.7)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
            .offset(y: -24) // Push above input bar
            .allowsHitTesting(false)
        }
        .zIndex(1) // Render above message list
    }

    // MARK: - Approval Bar

    private func approvalBar(tool: String) -> some View {
        // Capture the permission this bar renders, so a click answers exactly it
        // even if a newer permission replaces it before the click is handled.
        let renderedToolUseId = session.activePermission?.toolUseId
        return ChatApprovalBar(
            tool: tool,
            toolInput: session.pendingToolInput,
            sessionAction: session.scopedApprovalAction,
            onApprove: { approvePermission(toolUseId: renderedToolUseId) },
            onApproveForSession: { approvePermissionForSession(toolUseId: renderedToolUseId) },
            onDeny: { denyPermission(toolUseId: renderedToolUseId) }
        )
    }

    // MARK: - Question Form

    private func questionForm(_ intervention: SessionIntervention) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            questionFormContent(intervention)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, intervention.metadata["responseMode"] == "external_only" ? 10 : 12)
        .background(Color.black.opacity(0.2))
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [fadeColor.opacity(0), fadeColor.opacity(0.7)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
            .offset(y: -24)
            .allowsHitTesting(false)
        }
        .zIndex(1)
    }

    /// Space taken by the chat header + section paddings when a question
    /// intervention is active. The transcript area is added on top of this
    /// using its measured natural height, so the panel can hug a short
    /// conversation tightly instead of always reserving the full cap.
    private static let questionChromeHeight: CGFloat = 52 + 24

    @ViewBuilder
    private func questionFormContent(_ intervention: SessionIntervention) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(intervention.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Text(intervention.message)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }

            if intervention.awaitsExternalContinuation,
               session.clientInfo.prefersAnsweredQuestionFollowupAction {
                VStack(alignment: .leading, spacing: 10) {
                    SessionQuestionForm(
                        intervention: intervention,
                        initialAnswers: intervention.submittedAnswers,
                        onSubmit: { _ in },
                        secondaryActionTitle: AppLocalization.format("打开 %@", session.interactionDisplayName),
                        onSecondaryAction: { openClientApplication() },
                        isEditable: false
                    )

                    if let statusMessage = intervention.externalContinuationStatusMessage {
                        Text(statusMessage)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.62))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if intervention.metadata["responseMode"] == "external_only",
                      session.clientInfo.kind == .codexCLI {
                HStack(spacing: 8) {
                    Button {
                        Task {
                            _ = await SessionLauncher.shared.activate(session)
                        }
                    }
                    label: {
                        Text(verbatim: AppLocalization.format("打开 %@", session.interactionDisplayName))
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.white.opacity(0.9)))
                }
            } else if intervention.supportsInlineResponse {
                SessionQuestionForm(
                    intervention: intervention,
                    submitLabel: "提交所有回答",
                    onSubmit: { payload in
                        sessionMonitor.answerIntervention(sessionId: sessionId, answers: payload)
                    },
                    secondaryActionTitle: session.isInTmux ? AppLocalization.string("Go to Terminal") : nil,
                    onSecondaryAction: session.isInTmux ? { focusTerminal() } : nil
                )
                .onAppear { viewModel.beginInteractionLock() }
                .onDisappear { viewModel.endInteractionLock() }
            } else {
                HStack(spacing: 8) {
                    Button {
                        openClientApplication()
                    }
                    label: {
                        Text(verbatim: AppLocalization.format("打开 %@ 回答", session.interactionDisplayName))
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.white.opacity(0.9)))

                    if session.isInTmux {
                        Button {
                            focusTerminal()
                        }
                        label: {
                            Text(appLocalized: "Go to Terminal")
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                }
            }
        }
        .background(
            // Report the form's natural height plus the chrome (header + paddings)
            // plus the transcript's measured natural height (capped at its visual
            // max) so the panel can grow past maxPanelHeight and render the full
            // question inside its hit rect, while still hugging short transcripts.
            GeometryReader { geo in
                let transcript = min(
                    measuredTranscriptHeight,
                    compactTranscriptMaxHeight ?? measuredTranscriptHeight
                )
                Color.clear.preference(
                    key: OpenedChatContentHeightPreferenceKey.self,
                    value: geo.size.height + Self.questionChromeHeight + transcript
                )
            }
        )
    }

    // MARK: - Autoscroll Management

    /// Pause autoscroll (user scrolled away from bottom)
    private func pauseAutoscroll() {
        isAutoscrollPaused = true
        previousHistoryCount = history.count
    }

    /// Resume autoscroll and reset new message count
    private func resumeAutoscroll() {
        isAutoscrollPaused = false
        newMessageCount = 0
        previousHistoryCount = history.count
    }

    // MARK: - Actions

    private func focusTerminal() {
        Task {
            _ = await SessionLauncher.shared.activate(session)
        }
    }

    private func openClientApplication() {
        Task {
            _ = await SessionLauncher.shared.activateClientApplication(session)
        }
    }

    private func syncSessionFromMonitor() {
        if let liveSession = sessionMonitor.instances.first(where: { $0.sessionId == sessionId }),
           liveSession != session {
            session = liveSession
        }
    }

    private func approvePermission(toolUseId: String?) {
        sessionMonitor.approvePermission(sessionId: sessionId, toolUseId: toolUseId)
    }

    private func approvePermissionForSession(toolUseId: String?) {
        sessionMonitor.approvePermission(sessionId: sessionId, toolUseId: toolUseId, forSession: true)
    }

    private func denyPermission(toolUseId: String?) {
        sessionMonitor.denyPermission(sessionId: sessionId, toolUseId: toolUseId, reason: nil)
    }

    private func sendMessage() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let draft = inputText
        inputText = ""

        // Resume autoscroll when user sends a message
        resumeAutoscroll()
        shouldScrollToBottom = true

        // Use the freshest known session state, not the copy seeded when the view opened.
        let target = sessionMonitor.instances.first(where: { $0.sessionId == sessionId }) ?? session

        // Don't add to history here - it will be synced from JSONL when UserPromptSubmit event fires
        Task { @MainActor in
            let sent = await ChatMessageDelivery.send(text, to: target)
            // Restore the draft when nothing was sent, unless the user already typed again.
            if !sent && inputText.isEmpty {
                inputText = draft
            }
        }
    }
}

// MARK: - Chat Message Delivery

/// Sends chat input into the tmux pane that hosts a Claude session.
///
/// Text typed here goes to the pane as keystrokes. If the pane no longer runs
/// Claude (the session ended and a shell owns the pane again), the text would
/// run as a shell command. So delivery is refused unless the session is live and
/// the pane's foreground process is verifiably Claude.
enum ChatMessageDelivery {
    /// Whether the chat input should be offered for this session.
    ///
    /// Real Claude hook envelopes carry no pid, so `isInTmux` stays false for them.
    /// A non-empty `clientInfo.tmuxPaneIdentifier` also counts as "in tmux".
    nonisolated static func canSend(to session: SessionState) -> Bool {
        guard session.phase != .ended else { return false }
        if let pane = paneIdentifier(for: session) {
            return !pane.isEmpty
        }
        return session.isInTmux && session.tty?.isEmpty == false
    }

    nonisolated static func paneIdentifier(for session: SessionState) -> String? {
        guard let pane = session.clientInfo.tmuxPaneIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !pane.isEmpty
        else { return nil }
        return pane
    }

    /// Finds the pane id whose tty matches `tty` in the output of
    /// `tmux list-panes -a -F "#{pane_id}<TAB>#{pane_tty}"`.
    /// A tab separator keeps session names with spaces intact.
    nonisolated static func paneId(inListPanesOutput output: String, matchingTTY tty: String) -> String? {
        let wanted = normalizedTTY(tty)
        guard !wanted.isEmpty else { return nil }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let paneId = String(parts[0]).trimmingCharacters(in: .whitespaces)
            guard !paneId.isEmpty else { continue }
            if normalizedTTY(String(parts[1])) == wanted {
                return paneId
            }
        }
        return nil
    }

    /// True when `ps -t <tty> -o stat=,comm=` output lists a foreground process
    /// (`+` in its stat) whose command basename is `claude`.
    ///
    /// `comm` (argv[0]) is used on purpose: the native Claude binary lives at
    /// `.../claude/versions/<version>`, so its kernel name (and tmux's
    /// `pane_current_command`) is the version string, while argv[0] is `claude`.
    nonisolated static func hasForegroundClaude(inPSOutput output: String) -> Bool {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let space = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let stat = line[..<space]
            let command = line[space...].trimmingCharacters(in: .whitespaces)
            guard stat.contains("+") else { continue }
            if isClaudeCommandName(command) {
                return true
            }
        }
        return false
    }

    nonisolated static func isClaudeCommandName(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let basename = (trimmed as NSString).lastPathComponent
        return basename == "claude"
    }

    nonisolated static func normalizedTTY(_ tty: String) -> String {
        let trimmed = tty.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/dev/") {
            return String(trimmed.dropFirst("/dev/".count))
        }
        return trimmed
    }

    /// Sends `text` + Enter to the session's pane. Returns false (and sends
    /// nothing) when the session is not live or the pane is not running Claude.
    static func send(_ text: String, to session: SessionState) async -> Bool {
        guard canSend(to: session) else { return false }
        guard let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() else { return false }

        let paneTarget: String
        if let pane = paneIdentifier(for: session) {
            paneTarget = pane
        } else if let tty = session.tty,
                  let output = try? await ProcessExecutor.shared.run(
                    tmuxPath,
                    arguments: ["list-panes", "-a", "-F", "#{pane_id}\t#{pane_tty}"]
                  ),
                  let pane = paneId(inListPanesOutput: output, matchingTTY: tty) {
            paneTarget = pane
        } else {
            return false
        }

        guard await paneRunsClaude(paneTarget, tmuxPath: tmuxPath) else { return false }

        return await ToolApprovalHandler.shared.sendMessage(text, toTargetString: paneTarget)
    }

    /// Verifies the pane's foreground process is Claude right before typing into it.
    private static func paneRunsClaude(_ paneTarget: String, tmuxPath: String) async -> Bool {
        guard let output = try? await ProcessExecutor.shared.run(
            tmuxPath,
            arguments: ["display-message", "-p", "-t", paneTarget, "#{pane_tty}\t#{pane_current_command}"]
        ) else {
            return false
        }

        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        let paneTTY = parts.first.map { normalizedTTY(String($0)) } ?? ""
        let currentCommand = parts.count > 1 ? String(parts[1]) : ""

        if isClaudeCommandName(currentCommand) {
            return true
        }

        guard !paneTTY.isEmpty,
              let psOutput = try? await ProcessExecutor.shared.run(
                "/bin/ps",
                arguments: ["-t", paneTTY, "-o", "stat=,comm="]
              )
        else {
            return false
        }
        return hasForegroundClaude(inPSOutput: psOutput)
    }
}

// MARK: - Message Item View

struct MessageItemView: View {
    let item: ChatHistoryItem
    let sessionId: String
    let assistantAccentColor: Color
    let assistantTextColor: Color
    let onActivateSession: () -> Void

    var body: some View {
        switch item.type {
        case .user(let text):
            UserMessageView(text: text, onTap: onActivateSession)
        case .assistant(let text):
            AssistantMessageView(
                text: text,
                accentColor: assistantAccentColor,
                textColor: assistantTextColor,
                onTap: onActivateSession
            )
        case .toolCall(let tool):
            ToolCallView(tool: tool, sessionId: sessionId)
        case .thinking(let text):
            ThinkingView(text: text)
        case .interrupted:
            InterruptedMessageView()
        }
    }
}

// MARK: - User Message

struct UserMessageView: View {
    let text: String
    let onTap: () -> Void
    private let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "ChatTap")

    var body: some View {
        HStack {
            Spacer(minLength: 60)

            MarkdownText(text, color: .white, fontSize: 13)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.white.opacity(0.15))
                )
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            logger.debug("User message tapped")
            onTap()
        })
    }
}

// MARK: - Assistant Message

struct AssistantMessageView: View {
    let text: String
    let accentColor: Color
    let textColor: Color
    let onTap: () -> Void
    private let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "ChatTap")

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            // White dot indicator
            Circle()
                .fill(accentColor)
                .frame(width: 6, height: 6)
                .padding(.top, 5)

            MarkdownText(text, color: textColor, fontSize: 13)

            Spacer(minLength: 60)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            logger.debug("Assistant message tapped")
            onTap()
        })
    }
}

// MARK: - Processing Indicator

struct ProcessingIndicatorView: View {
    private let baseTexts = ["Processing", "Working"]
    private let color: Color
    private let baseText: String

    @State private var dotCount: Int = 1
    private let timer = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()

    /// Use a turnId to select text consistently per user turn
    init(turnId: String = "", color: Color = Color(red: 0.85, green: 0.47, blue: 0.34)) {
        // Use hash of turnId to pick base text consistently for this turn
        let index = abs(turnId.hashValue) % baseTexts.count
        baseText = AppLocalization.string(baseTexts[index])
        self.color = color
    }

    private var dots: String {
        String(repeating: ".", count: dotCount)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            ProcessingSpinner()
                .frame(width: 6)

            Text(baseText + dots)
                .font(.system(size: 13))
                .foregroundColor(color)

            Spacer()
        }
        .onReceive(timer) { _ in
            dotCount = (dotCount % 3) + 1
        }
    }
}

// MARK: - Tool Call View

struct ToolCallView: View {
    let tool: ToolCallItem
    let sessionId: String

    @State private var pulseOpacity: Double = 0.6
    @State private var isExpanded: Bool = false
    @State private var isHovering: Bool = false

    private var statusColor: Color {
        switch tool.status {
        case .running:
            return Color.white
        case .waitingForApproval:
            return Color.orange
        case .success:
            return Color.green
        case .error, .interrupted:
            return Color.red
        }
    }

    private var textColor: Color {
        switch tool.status {
        case .running:
            return .white.opacity(0.6)
        case .waitingForApproval:
            return Color.orange.opacity(0.9)
        case .success:
            return .white.opacity(0.7)
        case .error, .interrupted:
            return Color.red.opacity(0.8)
        }
    }

    private var hasResult: Bool {
        tool.result != nil || tool.structuredResult != nil
    }

    /// Whether the tool can be expanded (has result, NOT Task tools, NOT Edit tools)
    private var canExpand: Bool {
        tool.name != "Task" && tool.name != "Edit" && hasResult
    }

    private var showContent: Bool {
        tool.name == "Edit" || isExpanded
    }

    private var agentDescription: String? {
        guard tool.name == "AgentOutputTool",
              let agentId = tool.input["agentId"],
              let sessionDescriptions = ChatHistoryManager.shared.agentDescriptions[sessionId] else {
            return nil
        }
        return sessionDescriptions[agentId]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor.opacity(tool.status == .running || tool.status == .waitingForApproval ? pulseOpacity : 0.6))
                    .frame(width: 6, height: 6)
                    .id(tool.status)  // Forces view recreation, cancelling repeatForever animation
                    .onAppear {
                        if tool.status == .running || tool.status == .waitingForApproval {
                            startPulsing()
                        }
                    }

                // Tool name (formatted for MCP tools)
                Text(MCPToolFormatter.formatToolName(tool.name))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(textColor)
                    .fixedSize()

                if tool.name == "Task" && !tool.subagentTools.isEmpty {
                    let taskDesc = tool.input["description"] ?? AppLocalization.string("Running agent...")
                    Text(verbatim: AppLocalization.format("%@ (%lld tools)", taskDesc, tool.subagentTools.count))
                        .font(.system(size: 11))
                        .foregroundColor(textColor.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if tool.name == "AgentOutputTool", let desc = agentDescription {
                    let blocking = tool.input["block"] == "true"
                    Text(blocking ? "Waiting: \(desc)" : desc)
                        .font(.system(size: 11))
                        .foregroundColor(textColor.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if MCPToolFormatter.isMCPTool(tool.name) && !tool.input.isEmpty {
                    Text(MCPToolFormatter.formatArgs(tool.input))
                        .font(.system(size: 11))
                        .foregroundColor(textColor.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(tool.statusDisplay.text)
                        .font(.system(size: 11))
                        .foregroundColor(textColor.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer()

                // Expand indicator (only for expandable tools)
                if canExpand && tool.status != .running && tool.status != .waitingForApproval {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.white.opacity(0.3))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isExpanded)
                }
            }

            // Subagent tools list (for Task tools)
            if tool.name == "Task" && !tool.subagentTools.isEmpty {
                SubagentToolsList(tools: tool.subagentTools)
                    .padding(.leading, 12)
                    .padding(.top, 2)
            }

            // Result content (Edit always shows, others when expanded)
            // Edit tools bypass hasResult check - fallback in ToolResultContent renders from input params
            if showContent && tool.status != .running && tool.name != "Task" && (hasResult || tool.name == "Edit") {
                ToolResultContent(tool: tool)
                    .padding(.leading, 12)
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Edit tools show diff from input even while running
            if tool.name == "Edit" && tool.status == .running {
                EditInputDiffView(input: tool.input)
                    .padding(.leading, 12)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(canExpand && isHovering ? Color.white.opacity(0.05) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            if canExpand {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    isExpanded.toggle()
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: isHovering)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isExpanded)
    }

    private func startPulsing() {
        withAnimation(
            .easeInOut(duration: 0.6)
            .repeatForever(autoreverses: true)
        ) {
            pulseOpacity = 0.15
        }
    }
}

// MARK: - Subagent Views

/// List of subagent tools (shown during Task execution)
struct SubagentToolsList: View {
    let tools: [SubagentToolCall]

    /// Number of hidden tools (all except last 2)
    private var hiddenCount: Int {
        max(0, tools.count - 2)
    }

    /// Recent tools to show (last 2, regardless of status)
    private var recentTools: [SubagentToolCall] {
        Array(tools.suffix(2))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Show count of older hidden tools at top
            if hiddenCount > 0 {
                Text(verbatim: AppLocalization.format("+%lld more tool uses", hiddenCount))
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.4))
            }

            // Show last 2 tools (most recent activity)
            ForEach(recentTools) { tool in
                SubagentToolRow(tool: tool)
            }
        }
    }
}

/// Single subagent tool row
struct SubagentToolRow: View {
    let tool: SubagentToolCall

    @State private var dotOpacity: Double = 0.5

    private var statusColor: Color {
        switch tool.status {
        case .running, .waitingForApproval: return .orange
        case .success: return .green
        case .error, .interrupted: return .red
        }
    }

    /// Get status text using the same logic as regular tools
    private var statusText: String {
        if tool.status == .interrupted {
            return AppLocalization.string("Interrupted")
        } else if tool.status == .running {
            return ToolStatusDisplay.running(for: tool.name, input: tool.input).text
        } else {
            // For completed subagent tools, we don't have the result data
            // so use a simple display based on tool name and input
            return ToolStatusDisplay.running(for: tool.name, input: tool.input).text
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            // Status dot
            Circle()
                .fill(statusColor.opacity(tool.status == .running ? dotOpacity : 0.6))
                .frame(width: 4, height: 4)
                .id(tool.status)  // Forces view recreation, cancelling repeatForever animation
                .onAppear {
                    if tool.status == .running {
                        withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) {
                            dotOpacity = 0.2
                        }
                    }
                }

            // Tool name
            Text(tool.name)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.6))

            // Status text (same format as regular tools)
            Text(statusText)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// Summary of subagent tools (shown when Task is expanded after completion)
struct SubagentToolsSummary: View {
    let tools: [SubagentToolCall]

    private var toolCounts: [(String, Int)] {
        var counts: [String: Int] = [:]
        for tool in tools {
            counts[tool.name, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: AppLocalization.format("Subagent used %lld tools:", tools.count))
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.5))

            HStack(spacing: 8) {
                ForEach(toolCounts.prefix(5), id: \.0) { name, count in
                    HStack(spacing: 2) {
                        Text(name)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.4))
                        Text("×\(count)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.white.opacity(0.3))
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.03))
        )
    }
}

// MARK: - Thinking View

struct ThinkingView: View {
    let text: String

    @State private var isExpanded = false

    private var canExpand: Bool {
        text.count > 80
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(Color.gray.opacity(0.5))
                .frame(width: 6, height: 6)
                .padding(.top, 4)

            Text(isExpanded ? text : String(text.prefix(80)) + (canExpand ? "..." : ""))
                .font(.system(size: 11))
                .foregroundColor(.gray)
                .italic()
                .lineLimit(isExpanded ? nil : 1)
                .multilineTextAlignment(.leading)

            Spacer()

            if canExpand {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.gray.opacity(0.5))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .padding(.top, 3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if canExpand {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    isExpanded.toggle()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}

// MARK: - Interrupted Message

struct InterruptedMessageView: View {
    var body: some View {
        HStack {
            Text("Interrupted")
                .font(.system(size: 13))
                .foregroundColor(.red)
            Spacer()
        }
    }
}

// MARK: - Chat Interactive Prompt Bar

/// Bar for interactive tools like AskUserQuestion that need terminal input
struct ChatInteractivePromptBar: View {
    let isInTmux: Bool
    let onGoToTerminal: () -> Void

    @State private var showContent = false
    @State private var showButton = false

    var body: some View {
        HStack(spacing: 12) {
            // Tool info - same style as approval bar
            VStack(alignment: .leading, spacing: 2) {
                Text(MCPToolFormatter.formatToolName("AskUserQuestion"))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(TerminalColors.amber)
                Text("Claude Code needs your input")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
            }
            .opacity(showContent ? 1 : 0)
            .offset(x: showContent ? 0 : -10)

            Spacer()

            // Terminal button on right (similar to Allow button)
            Button {
                if isInTmux {
                    onGoToTerminal()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .medium))
                    Text("Terminal")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundColor(isInTmux ? .black : .white.opacity(0.4))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(isInTmux ? Color.white.opacity(0.95) : Color.white.opacity(0.1))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(showButton ? 1 : 0)
            .scaleEffect(showButton ? 1 : 0.8)
        }
        .frame(minHeight: 44)  // Consistent height with other bars
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.2))
        .onAppear {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.05)) {
                showContent = true
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7).delay(0.1)) {
                showButton = true
            }
        }
    }
}

// MARK: - Chat Approval Bar

/// Approval bar for the chat view with animated buttons
struct ChatApprovalBar: View {
    let tool: String
    let toolInput: String?
    let sessionAction: SessionScopedApprovalAction?
    let onApprove: () -> Void
    let onApproveForSession: () -> Void
    let onDeny: () -> Void

    @State private var showContent = false
    @State private var showAllowButton = false
    @State private var showDenyButton = false
    @State private var showSessionButton = false

    var body: some View {
        HStack(spacing: 12) {
            // Tool info
            VStack(alignment: .leading, spacing: 2) {
                Text(MCPToolFormatter.formatToolName(tool))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(TerminalColors.amber)
                if let input = toolInput {
                    Text(input)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
            .opacity(showContent ? 1 : 0)
            .offset(x: showContent ? 0 : -10)

            Spacer()

            // Deny button
            Button {
                onDeny()
            } label: {
                Text("Deny")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.7))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(showDenyButton ? 1 : 0)
            .scaleEffect(showDenyButton ? 1 : 0.8)

            if let sessionAction {
                Button {
                    onApproveForSession()
                } label: {
                    Text(AppLocalization.string(sessionAction.buttonTitleKey))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(TerminalColors.blue.opacity(0.26))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .opacity(showSessionButton ? 1 : 0)
                .scaleEffect(showSessionButton ? 1 : 0.8)
            }

            // Allow button
            Button {
                onApprove()
            } label: {
                Text("Allow")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.95))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(showAllowButton ? 1 : 0)
            .scaleEffect(showAllowButton ? 1 : 0.8)
        }
        .frame(minHeight: 44)  // Consistent height with other bars
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.2))
        .onAppear {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.05)) {
                showContent = true
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7).delay(0.1)) {
                showDenyButton = true
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7).delay(0.15)) {
                showSessionButton = sessionAction != nil
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7).delay(0.2)) {
                showAllowButton = true
            }
        }
    }
}

// MARK: - New Messages Indicator

/// Floating indicator showing count of new messages when user has scrolled up
struct NewMessagesIndicator: View {
    let count: Int
    let onTap: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))

                Text(verbatim: count == 1
                    ? AppLocalization.string("1 new message")
                    : AppLocalization.format("%lld new messages", count)
                )
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(Color(red: 0.85, green: 0.47, blue: 0.34)) // Claude orange
                    .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 4)
            )
            .scaleEffect(isHovering ? 1.05 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.spring(response: 0.2, dampingFraction: 0.7)) {
                isHovering = hovering
            }
        }
    }
}
