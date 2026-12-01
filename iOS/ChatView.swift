import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import PDFKit

struct ChatView: View {
    let conversationID: UUID
    var onMenu: () -> Void = {}
    var onNewChat: () -> Void = {}
    var onSettings: () -> Void = {}

    @Environment(ConversationStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatService.self) private var chat

    @State private var draft = ""
    @State private var pending: [Attachment] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showPDFImporter = false
    @State private var attachmentError: String?
    @State private var viewerAttachment: Attachment?
    @State private var sendCount = 0
    @FocusState private var inputFocused: Bool

    private var conversation: Conversation? { store.conversation(conversationID) }
    private var lastAssistantID: UUID? { conversation?.messages.last { $0.role == .assistant }?.id }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            if let conversation {
                content(conversation)
            } else {
                ContentUnavailableView("Chat eliminata", systemImage: "trash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onMenu) { Image(systemName: "line.3.horizontal") }
                    .accessibilityLabel("Menu delle chat")
            }
            if let conversation {
                ToolbarItem(placement: .principal) { titleMenu(conversation) }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onNewChat) { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("Nuova chat")
                    .disabled(conversation?.messages.isEmpty ?? true)
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 4 - pending.count, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await load(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            QuickCameraView { addImage($0) }
        }
        .fullScreenCover(item: $viewerAttachment) { attachment in
            if attachment.isPDF { PDFViewerScreen(attachment: attachment) } else { ImageViewer(attachment: attachment) }
        }
        .fileImporter(isPresented: $showPDFImporter, allowedContentTypes: [.pdf]) { result in
            if case .success(let url) = result { addPDF(url) }
        }
        .alert("Impossibile allegare il PDF", isPresented: Binding(
            get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachmentError ?? "")
        }
        .onAppear { ReplyNotifier.shared.visibleConversation = conversationID }
        .onDisappear {
            if ReplyNotifier.shared.visibleConversation == conversationID {
                ReplyNotifier.shared.visibleConversation = nil
            }
        }
        .task(id: conversation?.sharedRoom) {
            // Chat condivisa: messaggi e risposte degli altri arrivano in diretta.
            guard conversation?.isShared == true else { return }
            await chat.follow(conversationID)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .sensoryFeedback(.success, trigger: lastAssistantID)
    }

    // MARK: Contenuto

    private func content(_ conversation: Conversation) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 22) {
                    let missingKey = settings.apiKey(for: conversation.providerID) == nil
                    if missingKey && conversation.messages.isEmpty {
                        MissingKeyCard(provider: conversation.providerID, onSettings: onSettings)
                            .padding(.top, 20)
                    } else if conversation.messages.isEmpty && !chat.isSending(conversationID) {
                        EmptyChatView { suggestion in
                            draft = suggestion.prompt
                            if suggestion.wantsPhoto { showPhotos = true } else { inputFocused = true }
                        }
                        .padding(.top, 40)
                    }

                    ForEach(conversation.messages) { message in
                        row(for: message, in: conversation)
                            .id(message.id)
                            .transition(.asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .opacity
                            ))
                    }

                    if chat.isSending(conversationID) {
                        StreamingMessageView(
                            text: chat.streamingText[conversationID] ?? "",
                            assistantName: conversation.assistantName,
                            symbol: conversation.assistantSymbol
                        )
                            .transition(.opacity)
                    }

                    if let error = chat.errors[conversationID] {
                        ErrorCard(
                            message: error,
                            onRetry: conversation.messages.last?.role == .user
                                ? { Task { await chat.generateReply(for: conversationID) } }
                                : nil
                        )
                    }

                    if missingKey && !conversation.messages.isEmpty {
                        MissingKeyCard(provider: conversation.providerID, onSettings: onSettings)
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .animation(.spring(duration: 0.4), value: conversation.messages.count)
                .animation(.easeOut(duration: 0.2), value: chat.isSending(conversationID))
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: conversation.messages.count) {
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: chat.streamingText[conversationID]) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .safeAreaInset(edge: .bottom) {
                ChatInputBar(
                    assistantName: conversation.assistantName,
                    draft: $draft,
                    pending: $pending,
                    focus: $inputFocused,
                    isSending: chat.isSending(conversationID),
                    onPhotos: { showPhotos = true },
                    onCamera: { showCamera = true },
                    onRemoteCamera: { RemoteCameraLink.shared.presentedConversation = conversationID },
                    onPDF: { showPDFImporter = true },
                    onSend: send
                )
            }
        }
    }

    @ViewBuilder
    private func row(for message: ChatMessage, in conversation: Conversation) -> some View {
        switch message.role {
        case .user:
            UserMessageView(message: message) { viewerAttachment = $0 }
        case .assistant:
            let isLast = message.id == conversation.messages.last?.id
            AssistantMessageView(
                message: message,
                modelName: message.model.map(settings.displayName(for:)),
                symbol: conversation.assistantSymbol,
                onRegenerate: isLast && !chat.isSending(conversationID) && !conversation.isShared
                    ? { Task { await chat.regenerate(conversationID) } }
                    : nil
            )
        }
    }

    // MARK: Titolo e modello

    private func titleMenu(_ conversation: Conversation) -> some View {
        Menu {
            Picker("Modello", selection: Binding(
                get: { "\(conversation.providerID.rawValue)|\(conversation.model)" },
                set: { key in
                    guard let model = settings.models.first(where: { $0.key == key }) else { return }
                    var updated = conversation
                    updated.model = model.id
                    updated.provider = model.provider
                    if !updated.messages.isEmpty { updated.updatedAt = Date() }
                    store.upsert(updated)
                }
            )) {
                if !settings.models.contains(where: { $0.key == "\(conversation.providerID.rawValue)|\(conversation.model)" }) {
                    Text(settings.displayName(for: conversation.model))
                        .tag("\(conversation.providerID.rawValue)|\(conversation.model)")
                }
                ForEach(settings.configuredProviders) { provider in
                    Section(provider.name) {
                        ForEach(settings.models(for: provider), id: \.key) { model in
                            Text(settings.displayName(for: model.id)).tag(model.key)
                        }
                    }
                }
            }
            if conversation.isShared {
                Section("Chat condivisa · \(chat.inviteCode(conversationID) ?? "")") {
                    ForEach(conversation.sharedMembers ?? [], id: \.self) { name in
                        Label(name, systemImage: "person")
                    }
                }
            }
        } label: {
            VStack(spacing: 1) {
                Text(conversation.title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 3) {
                    if conversation.isShared {
                        Image(systemName: "person.2.fill").font(.system(size: 9))
                        Text("\(conversation.sharedMembers?.count ?? 1) ·")
                    }
                    if conversation.providerID != .anthropic {
                        Image(systemName: conversation.providerID.icon).font(.system(size: 9))
                    }
                    Text(settings.displayName(for: conversation.model))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: 240)
        }
        .tint(.primary)
        .accessibilityLabel("Modello: \(settings.displayName(for: conversation.model))")
    }

    // MARK: Azioni

    private func send() {
        let text = draft
        let attachments = pending
        draft = ""
        pending = []
        sendCount += 1
        Task { await chat.send(text, attachments: attachments, to: conversationID) }
    }

    private func load(_ items: [PhotosPickerItem]) async {
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                addImage(image)
            }
        }
        photoItems = []
    }

    /// Limiti dei PDF per l'API di Claude: 32 MB e 100 pagine.
    private func addPDF(_ url: URL) {
        guard pending.count < 4 else { attachmentError = "Puoi allegare al massimo 4 file per messaggio."; return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            attachmentError = "Non riesco a leggere il file."
            return
        }
        guard data.count <= 30_000_000 else {
            attachmentError = "Il PDF supera i 30 MB."
            return
        }
        guard let document = PDFDocument(data: data) else {
            attachmentError = "Il file non sembra un PDF valido."
            return
        }
        guard document.pageCount <= 100 else {
            attachmentError = "Il PDF ha \(document.pageCount) pagine: il massimo è 100."
            return
        }
        withAnimation(.snappy) { pending.append(ImageStore.shared.savePDF(data, name: url.lastPathComponent)) }
    }

    private func addImage(_ image: UIImage) {
        guard pending.count < 4, let jpeg = ImageProcessing.prepare(image) else { return }
        withAnimation(.snappy) { pending.append(ImageStore.shared.save(jpeg)) }
    }
}
