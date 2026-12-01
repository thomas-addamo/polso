import SwiftUI
import UIKit

/// Schermata principale: la chat a tutto schermo, con il menu delle chat che si apre di lato.
struct RootView: View {
    @Environment(ConversationStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatService.self) private var chat

    @State private var selectedID: UUID?
    @State private var menuOpen = false
    @State private var dragOffset: CGFloat = 0
    @State private var showSettings = false
    @State private var remoteCamera = RemoteCameraLink.shared
    @State private var showRemoteCamera = false
    @State private var cameraLaunch = CameraLaunch.shared
    @State private var showBurstCamera = false

    private let spring = Animation.spring(response: 0.38, dampingFraction: 0.86)

    var body: some View {
        GeometryReader { geo in
            let menuWidth = min(geo.size.width * 0.82, 340)
            let progress = openProgress(menuWidth: menuWidth)

            ZStack(alignment: .leading) {
                Theme.sidebarBackground.ignoresSafeArea()

                SidebarView(
                    selectedID: selectedID,
                    onSelect: select,
                    onNewChat: { select(newChat()) },
                    onSettings: { showSettings = true }
                )
                .frame(width: menuWidth)
                .opacity(0.3 + 0.7 * progress)
                .offset(x: -40 * (1 - progress))

                mainContent
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 44 * progress, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 44 * progress, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08 * progress))
                    }
                    .shadow(color: .black.opacity(0.25 * progress), radius: 24)
                    .overlay {
                        if menuOpen {
                            Color.black.opacity(0.001)
                                .onTapGesture { setMenu(false) }
                        }
                    }
                    .offset(x: menuWidth * progress)
            }
            .simultaneousGesture(dragGesture(menuWidth: menuWidth))
        }
        .ignoresSafeArea()
        .onAppear {
            selectInitialChat()
            // Toccando l'avviso "risposta pronta" si apre quella chat.
            ReplyNotifier.shared.onOpen = { id in
                if store.conversation(id) != nil { select(id) }
            }
        }
        .onChange(of: store.conversations.map(\.id)) {
            // La chat aperta è stata eliminata (anche dal Watch): ne apre un'altra.
            if let selectedID, store.conversation(selectedID) == nil { selectInitialChat() }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        // Fotocamera comandata dal Watch: si apre dal menu "+" o direttamente dal Watch.
        .fullScreenCover(isPresented: $showRemoteCamera, onDismiss: {
            remoteCamera.presentedConversation = nil
        }) {
            if let id = remoteCamera.presentedConversation {
                RemoteCameraView(conversationID: id)
            }
        }
        .onChange(of: remoteCamera.presentedConversation) { _, id in
            guard let id else { showRemoteCamera = false; return }
            if store.conversation(id) != nil, id != selectedID { select(id) }
            setMenu(false)
            // Da qualsiasi schermata: se sono aperte le Impostazioni, prima le chiude.
            if showSettings {
                showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if remoteCamera.presentedConversation == id { showRemoteCamera = true }
                }
            } else {
                showRemoteCamera = true
            }
        }
        // Tasto "Polso" (schermata di blocco, Centro di Controllo, tasto Azione): fotocamera in sequenza.
        .fullScreenCover(isPresented: $showBurstCamera) {
            BurstCameraView { attachments in sendBurst(attachments) }
        }
        .onChange(of: cameraLaunch.pending, initial: true) { _, pending in
            guard pending else { return }
            cameraLaunch.pending = false
            setMenu(false)
            if showSettings {
                showSettings = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showBurstCamera = true }
            } else {
                showBurstCamera = true
            }
        }
        .onChange(of: remoteCamera.sentConversation) { _, id in
            // Foto inviata dal Watch: sull'iPhone si apre quella chat (anche se è nuova).
            if let id, store.conversation(id) != nil { select(id) }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        NavigationStack {
            if let selectedID {
                ChatView(
                    conversationID: selectedID,
                    onMenu: { setMenu(true) },
                    onNewChat: { select(newChat()) },
                    onSettings: { showSettings = true }
                )
                .id(selectedID)
            } else {
                Theme.background.ignoresSafeArea()
            }
        }
    }

    // MARK: Apertura del menu

    private func openProgress(menuWidth: CGFloat) -> CGFloat {
        let base: CGFloat = menuOpen ? 1 : 0
        return min(1, max(0, base + dragOffset / menuWidth))
    }

    private func dragGesture(menuWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) else { return }
                if menuOpen {
                    dragOffset = min(0, dx)
                } else if value.startLocation.x < 60 {
                    // Da chiuso il menu si apre trascinando dal bordo sinistro.
                    dragOffset = max(0, dx)
                }
            }
            .onEnded { value in
                let predicted = value.predictedEndTranslation.width
                let wasDragging = dragOffset != 0
                withAnimation(spring) {
                    if menuOpen, predicted < -menuWidth / 3 {
                        menuOpen = false
                    } else if !menuOpen, wasDragging, predicted > menuWidth / 3 {
                        menuOpen = true
                        dismissKeyboard()
                    }
                    dragOffset = 0
                }
            }
    }

    private func setMenu(_ open: Bool) {
        if open { dismissKeyboard() }
        withAnimation(spring) { menuOpen = open }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: Selezione delle chat

    private func select(_ id: UUID) {
        selectedID = id
        setMenu(false)
    }

    /// L'ultima chat usata: quella con l'ultima attività; se non ce ne sono, una chat nuova.
    private func sendBurst(_ attachments: [Attachment]) {
        guard !attachments.isEmpty else { return }
        let last = store.conversations.filter { !$0.messages.isEmpty }.max { $0.updatedAt < $1.updatedAt }
        let id = last?.id ?? newChat()
        select(id)
        Task { await chat.send("", attachments: attachments, to: id) }
    }

    private func selectInitialChat() {
        selectedID = store.visibleConversations.first?.id ?? newChat()
    }

    /// Riusa una chat vuota se c'è, altrimenti ne crea una con il modello predefinito.
    private func newChat() -> UUID {
        if var empty = store.conversations.first(where: { $0.messages.isEmpty }) {
            if empty.model != settings.defaultModel || empty.providerID != settings.defaultProvider {
                empty.model = settings.defaultModel
                empty.provider = settings.defaultProvider
                store.upsert(empty)
            }
            return empty.id
        }
        return store.create(model: settings.defaultModel, provider: settings.defaultProvider).id
    }
}

// MARK: - Menu laterale

struct SidebarView: View {
    let selectedID: UUID?
    let onSelect: (UUID) -> Void
    let onNewChat: () -> Void
    let onSettings: () -> Void

    @Environment(ConversationStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatService.self) private var chat

    @State private var searching = false
    @State private var invite: InviteInfo?
    @State private var joining = false
    @State private var joinCode = ""
    @State private var sharedError: String?
    @State private var leaving: Conversation?
    @State private var working = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var renaming: Conversation?
    @State private var newTitle = ""
    @State private var deleting: Conversation?

    private var chats: [Conversation] {
        let list = store.visibleConversations
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || $0.messages.contains { $0.text.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if searching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Cerca nelle chat", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .modifier(GlassCapsule())
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let pinned = chats.filter(\.isPinned)
                    if !pinned.isEmpty {
                        sectionTitle("Fissate")
                        ForEach(pinned) { chatRow($0) }
                    }

                    sectionTitle("Recenti").padding(.top, pinned.isEmpty ? 0 : 10)

                    if chats.isEmpty {
                        Text(query.isEmpty ? "Le tue chat compariranno qui." : "Nessun risultato.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 8)
                    }

                    ForEach(chats.filter { !$0.isPinned }) { conversation in
                        chatRow(conversation)
                    }

                    sectionTitle("Altro").padding(.top, 14)

                    if chat.canShareLive {
                        menuRow(icon: "person.2", title: "Entra in chat condivisa", trailing: working ? "…" : nil) {
                            joinCode = UIPasteboard.general.hasStrings
                                ? (UIPasteboard.general.string.flatMap(SharedCode.extract).map(SharedCode.format) ?? "")
                                : ""
                            joining = true
                        }
                    }

                    menuRow(icon: "chart.bar", title: "Spesa del mese", trailing: "≈ \(Pricing.format(store.spendingThisMonth))") {}
                        .allowsHitTesting(false)
                    menuRow(icon: "key", title: "Provider e chiavi API", action: onSettings)
                    menuRow(icon: "gearshape", title: "Impostazioni", action: onSettings)
                }
                .padding(.bottom, 100)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.top, 60)
        .overlay(alignment: .bottom) { bottomBar }
        .animation(.snappy, value: searching)
        .animation(.snappy, value: store.visibleConversations.map(\.id))
        .alert("Rinomina chat", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("Titolo", text: $newTitle)
            Button("Annulla", role: .cancel) { renaming = nil }
            Button("Salva") {
                if let renaming { store.rename(renaming.id, to: newTitle) }
                renaming = nil
            }
        }
        .alert("Entra in chat condivisa", isPresented: $joining) {
            TextField("ABCD-EFGH-JKLM", text: $joinCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("Annulla", role: .cancel) {}
            Button("Entra") { join(joinCode) }
        } message: {
            Text("Incolla il codice che ti hanno mandato. Serve un accesso allo stesso bridge: il tuo codice del bridge oppure, in Impostazioni → Chat condivise, un codice \"solo chat condivise\".")
        }
        .alert("Chat condivisa", isPresented: Binding(
            get: { sharedError != nil }, set: { if !$0 { sharedError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sharedError ?? "")
        }
        .sheet(item: $invite) { InviteSheet(info: $0) }
        .confirmationDialog(
            "Uscire dalla chat condivisa?",
            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
            titleVisibility: .visible,
            presenting: leaving
        ) { conversation in
            Button("Esci dalla chat condivisa", role: .destructive) {
                Task {
                    do { try await chat.leaveShared(conversation.id) } catch { sharedError = error.localizedDescription }
                }
                leaving = nil
            }
        } message: { _ in
            Text("Non riceverai più i nuovi messaggi. La chat resta sul telefono come chat normale.")
        }
        .confirmationDialog(
            "Eliminare questa chat?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { conversation in
            Button("Elimina chat", role: .destructive) {
                if let room = conversation.sharedRoom { Task { await chat.leaveRoom(code: room) } }
                withAnimation { store.delete(conversation.id) }
                deleting = nil
            }
        } message: { conversation in
            Text(conversation.isShared
                 ? "«\(conversation.title)» verrà eliminata da questo telefono e dall'Apple Watch e uscirai dalla chat condivisa. Gli altri la conservano."
                 : "«\(conversation.title)» verrà eliminata anche dall'Apple Watch. L'operazione non si può annullare.")
        }
    }

    private var header: some View {
        HStack {
            Text("Polso")
                .font(.system(size: 34, weight: .semibold, design: .serif))
            Spacer()
            Button {
                searching.toggle()
                if searching { searchFocused = true } else { query = "" }
            } label: {
                Image(systemName: searching ? "xmark" : "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 46, height: 46)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .modifier(GlassCircle())
            .accessibilityLabel(searching ? "Chiudi ricerca" : "Cerca")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 22)
            .padding(.top, 6)
            .padding(.bottom, 6)
    }

    private func chatRow(_ conversation: Conversation) -> some View {
        let selected = conversation.id == selectedID
        return HStack(spacing: 0) {
            Button { onSelect(conversation.id) } label: {
                HStack(spacing: 14) {
                    Image(systemName: conversation.isShared ? "person.2.fill"
                          : conversation.providerID == .anthropic ? "bubble.left" : conversation.providerID.icon)
                        .font(.system(size: 17))
                        .foregroundStyle(selected ? Theme.accent : .secondary)
                        .frame(width: 24)
                    Text(conversation.title)
                        .font(.body)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Rinomina", systemImage: "pencil") {
                    newTitle = conversation.title
                    renaming = conversation
                }
                Button(conversation.isPinned ? "Rimuovi dalle fissate" : "Fissa in alto",
                       systemImage: conversation.isPinned ? "pin.slash" : "pin") {
                    store.togglePin(conversation.id)
                }
                ShareLink(item: conversation.transcript, subject: Text(conversation.title)) {
                    Label("Condividi come testo", systemImage: "square.and.arrow.up")
                }
                if conversation.isShared {
                    Button("Invita altre persone", systemImage: "person.badge.plus") {
                        if let code = chat.inviteCode(conversation.id) {
                            invite = InviteInfo(code: code, title: conversation.title, members: conversation.sharedMembers ?? [])
                        }
                    }
                    Button("Esci dalla chat condivisa", systemImage: "person.2.slash") {
                        leaving = conversation
                    }
                } else if chat.canShareLive {
                    Button("Condividi in tempo reale", systemImage: "person.2") {
                        share(conversation)
                    }
                }
                Divider()
                Button("Elimina", systemImage: "trash", role: .destructive) {
                    deleting = conversation
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .tint(.secondary)
            .accessibilityLabel("Opzioni per \(conversation.title)")
        }
        .padding(.trailing, 2)
        .background(
            selected ? Color.primary.opacity(0.08) : .clear,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .padding(.horizontal, 8)
    }

    // MARK: Chat condivise

    private func share(_ conversation: Conversation) {
        working = true
        Task {
            defer { working = false }
            do {
                let code = try await chat.shareLive(conversation.id)
                let updated = store.conversation(conversation.id)
                invite = InviteInfo(code: code, title: updated?.title ?? conversation.title, members: updated?.sharedMembers ?? [])
            } catch {
                sharedError = error.localizedDescription
            }
        }
    }

    private func join(_ code: String) {
        working = true
        Task {
            defer { working = false }
            do {
                onSelect(try await chat.joinShared(code))
            } catch {
                sharedError = error.localizedDescription
            }
        }
    }

    private func menuRow(icon: String, title: String, trailing: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(title)
                Spacer(minLength: 0)
                if let trailing {
                    Text(trailing).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            Button(action: onSettings) {
                Image(systemName: "person.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)
            .modifier(GlassCircle())
            .accessibilityLabel("Impostazioni")

            Spacer(minLength: 0)

            Button(action: onNewChat) {
                Label("Nuova chat", systemImage: "plus")
                    .font(.headline)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 16)
                    .background(Color.primary, in: Capsule())
                    .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 34)
    }
}

// MARK: - Invito a una chat condivisa

struct InviteInfo: Identifiable {
    let code: String
    let title: String
    let members: [String]
    var id: String { code }

    var message: String {
        "Ti invito alla chat «\(title)» su Polso.\n\nIn Polso apri il menu → «Entra in chat condivisa» e inserisci il codice:\n\(code)"
    }
}

struct InviteSheet: View {
    let info: InviteInfo
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 24)
                Text("Chat condivisa")
                    .font(.title2.weight(.semibold))
                Text("Chi riceve il codice vede tutta la chat e i nuovi messaggi in diretta. Claude risponde una volta sola per tutti: con il bridge, oppure con la chiave API di chi scrive se ha un accesso \"solo chat condivise\".")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                Text(info.code)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.vertical, 14)
                    .padding(.horizontal, 22)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                if !info.members.isEmpty {
                    Text("Ci sono: " + info.members.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = info.code
                        copied = true
                    } label: {
                        Label(copied ? "Copiato" : "Copia codice", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    ShareLink(item: info.message) {
                        Label("Invia invito", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
                .padding(.horizontal)

                Text("Serve che l'altra persona abbia un accesso al tuo bridge: completo, oppure \"solo chat condivise\" se deve rispondere con la sua chiave API (Impostazioni → Claude (bridge) → Persone autorizzate).")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                Spacer()
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - Vetro

/// Liquid Glass su iOS 26+, materiale sulle versioni precedenti.
struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}
