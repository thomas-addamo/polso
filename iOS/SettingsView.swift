import SwiftUI

struct SettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            Form {
                Section {
                    ForEach(ProviderID.allCases) { provider in
                        NavigationLink {
                            ProviderKeyView(provider: provider)
                        } label: {
                            ProviderRow(provider: provider, connected: settings.apiKey(for: provider) != nil)
                        }
                    }
                } header: {
                    Text("Provider")
                } footer: {
                    Text("Collega uno o più servizi con la tua chiave API, oppure il bridge Claude per usare il tuo abbonamento. Le chiavi restano nel Portachiavi e vengono inviate solo al tuo Apple Watch.")
                }

                if settings.apiKey(for: .bridge) == nil {
                    Section {
                        NavigationLink {
                            SharedChatCodeView()
                        } label: {
                            Label {
                                Text("Chat condivise")
                            } icon: {
                                Image(systemName: settings.sharedChatCode == nil ? "person.2" : "person.2.fill")
                            }
                        }
                    } footer: {
                        Text("Hai un codice \"solo chat condivise\" del bridge di qualcun altro? Incollalo qui per entrare nelle sue chat condivise. Claude risponde ai tuoi messaggi con la tua chiave API.")
                    }
                }

                Section {
                    Picker("Modello per le nuove chat", selection: Binding(
                        get: { "\(settings.defaultProvider.rawValue)|\(settings.defaultModel)" },
                        set: { key in
                            guard let model = settings.models.first(where: { $0.key == key }) else { return }
                            settings.defaultProvider = model.provider
                            settings.defaultModel = model.id
                        }
                    )) {
                        if !settings.models.contains(where: { $0.key == "\(settings.defaultProvider.rawValue)|\(settings.defaultModel)" }) {
                            Text(settings.displayName(for: settings.defaultModel))
                                .tag("\(settings.defaultProvider.rawValue)|\(settings.defaultModel)")
                        }
                        ForEach(settings.configuredProviders) { provider in
                            Section(provider.name) {
                                ForEach(settings.models(for: provider), id: \.key) { model in
                                    Text(settings.displayName(for: model.id)).tag(model.key)
                                }
                            }
                        }
                    }
                    .pickerStyle(.navigationLink)

                    Picker("Effort (solo Claude)", selection: $settings.effort) {
                        ForEach(Effort.allCases) { Text($0.label).tag($0) }
                    }

                    Button {
                        Task { await settings.refreshModels() }
                    } label: {
                        HStack {
                            Text("Aggiorna l'elenco dei modelli")
                            if settings.isLoadingModels { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!settings.hasAPIKey || settings.isLoadingModels)
                } header: {
                    Text("Modelli")
                } footer: {
                    if let error = settings.modelsError {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text("\(settings.models.count) modelli disponibili dai provider collegati. Il costo stimato e la spesa del mese valgono solo per i modelli Claude.")
                    }
                }

                Section {
                    Picker("Avviso a risposta pronta", selection: $settings.replyAlert) {
                        ForEach(ReplyAlert.allCases) { Text($0.label).tag($0) }
                    }
                    .onChange(of: settings.replyAlert) { _, mode in
                        ReplyNotifier.shared.requestPermissionIfNeeded(mode)
                    }
                } header: {
                    Text("Avvisi")
                } footer: {
                    Text("Ti avvisa quando Claude ha finito di rispondere e non stai guardando quella chat (telefono bloccato, app in background o un'altra chat aperta). Con «Solo vibrazione» il telefono vibra senza suono. Se non arriva niente, attiva le notifiche di Polso in Impostazioni di iOS.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Impostazioni")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } }
            }
        }
    }
}

private struct ProviderRow: View {
    let provider: ProviderID
    let connected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: provider.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    connected ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.gray.opacity(0.5)),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(provider.name)
                Text(provider.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if connected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("Collegato")
            }
        }
    }
}

struct ProviderKeyView: View {
    let provider: ProviderID

    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    private var connected: Bool { settings.apiKey(for: provider) != nil }
    private var isBridge: Bool { provider == .bridge }
    private var draftIsValid: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        return isBridge ? BridgeLink(trimmed) != nil : !trimmed.isEmpty
    }

    var body: some View {
        Form {
            Section {
                SecureField(provider.keyPlaceholder, text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(isBridge ? (connected ? "Sostituisci codice" : "Salva codice") : (connected ? "Sostituisci chiave" : "Salva chiave")) {
                    settings.setAPIKey(draft, for: provider)
                    draft = ""
                    Task { await settings.refreshModels() }
                    dismiss()
                }
                .disabled(!draftIsValid)
                if connected {
                    Button(isBridge ? "Rimuovi codice" : "Rimuovi chiave", role: .destructive) {
                        settings.setAPIKey(nil, for: provider)
                    }
                }
            } header: {
                Text(isBridge ? "Codice di collegamento" : "Chiave API")
            } footer: {
                if isBridge, !draft.isEmpty, !draftIsValid {
                    Text("Il codice deve avere la forma http://indirizzo:8790/v1#token.").foregroundStyle(.red)
                } else if isBridge, connected, let link = settings.apiKey(for: provider).flatMap(BridgeLink.init) {
                    Text("Collegato a \(link.baseURL.host() ?? link.baseURL.absoluteString).")
                } else {
                    Text(connected ? "Chiave salvata nel Portachiavi." : "Nessuna chiave salvata.")
                }
            }

            if isBridge, connected {
                Section {
                    NavigationLink {
                        BridgeAccessView()
                    } label: {
                        Label("Persone autorizzate", systemImage: "person.2")
                    }
                } footer: {
                    Text("Chi può usare il tuo bridge e le tue chat condivise. Puoi togliere l'accesso in qualsiasi momento.")
                }
            }

            if isBridge {
                Section("Come funziona") {
                    Text("Sul tuo computer o Raspberry Pi sempre acceso, con Claude Code già collegato al tuo account, avvia il bridge di Polso (cartella bridge del progetto): `npm install` e poi `node server.mjs`. All'avvio stampa il codice di collegamento da incollare qui.")
                    Text("Le risposte usano il tuo abbonamento Claude, senza chiave API. Fuori casa serve una VPN come Tailscale per raggiungere il server.")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            } else {
                Section {
                    Link(destination: provider.keysURL) {
                        Label("Crea una chiave su \(provider.name)", systemImage: "arrow.up.right.square")
                    }
                } footer: {
                    Text("L'uso dell'API è a pagamento secondo il listino di \(provider.name), salvo eventuali piani gratuiti del servizio.")
                }
            }

            if connected {
                Section("Modelli disponibili") {
                    let models = settings.models(for: provider)
                    if models.isEmpty {
                        Text("Nessun modello caricato.").foregroundStyle(.secondary)
                    }
                    ForEach(models, id: \.key) { model in
                        Text(settings.displayName(for: model.id))
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(provider.name)
    }
}

// MARK: - Persone autorizzate sul bridge

/// Solo per il proprietario del bridge: vede chi ha accesso, aggiunge persone e toglie l'accesso.
struct BridgeAccessView: View {
    @Environment(SettingsStore.self) private var settings

    @State private var me: (name: String, owner: Bool)?
    @State private var users: [BridgeUser] = []
    @State private var loading = true
    @State private var error: String?
    @State private var adding = false
    @State private var newName = ""
    @State private var choosingKind = false
    @State private var removing: BridgeUser?
    @State private var created: NewAccess?

    private var client: SharedRoomClient? { SharedRoomClient(bridgeCode: settings.apiKey(for: .bridge)) }

    var body: some View {
        Form {
            if let me, !me.owner {
                Section {
                    Label("Sei collegato come \(me.name)", systemImage: "person")
                } footer: {
                    Text("Solo il proprietario del bridge può vedere e gestire gli accessi.")
                }
            } else if let me {
                Section {
                    Label("\(me.name) · proprietario", systemImage: "person.crop.circle.badge.checkmark")
                    ForEach(users) { user in
                        HStack {
                            Label(user.name, systemImage: "person")
                            if user.chatOnly {
                                Text("solo chat").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let date = user.created?.prefix(10) {
                                Text("dal \(String(date))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Togli accesso", role: .destructive) { removing = user }
                        }
                        .contextMenu {
                            Button("Togli accesso", systemImage: "person.badge.minus", role: .destructive) { removing = user }
                        }
                    }
                    Button {
                        newName = ""
                        adding = true
                    } label: {
                        Label("Aggiungi persona", systemImage: "person.badge.plus")
                    }
                } header: {
                    Text("Hanno accesso")
                } footer: {
                    Text(users.isEmpty
                         ? "Per ora il bridge lo usi solo tu."
                         : "Scorri a sinistra su un nome per togliere l'accesso: il suo codice smette subito di funzionare ed esce dalle chat condivise.")
                }
            }

            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .overlay { if loading && me == nil { ProgressView() } }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Persone autorizzate")
        .refreshable { await load() }
        .task { await load() }
        .alert("Aggiungi persona", isPresented: $adding) {
            TextField("Nome", text: $newName)
            Button("Annulla", role: .cancel) {}
            Button("Avanti") { choosingKind = true }
        } message: {
            Text("Riceverà un codice personale.")
        }
        .confirmationDialog(
            "Cosa può fare \(newName.trimmingCharacters(in: .whitespacesAndNewlines))?",
            isPresented: $choosingKind,
            titleVisibility: .visible
        ) {
            Button("Claude del bridge e chat condivise") { Task { await add(newName, chatOnly: false) } }
            Button("Solo chat condivise") { Task { await add(newName, chatOnly: true) } }
            Button("Annulla", role: .cancel) {}
        } message: {
            Text("Con \"solo chat condivise\" entra nelle tue chat condivise ma non usa il tuo abbonamento: ai suoi messaggi Claude risponde con la sua chiave API.")
        }
        .confirmationDialog(
            "Togliere l'accesso?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { user in
            Button("Togli l'accesso a \(user.name)", role: .destructive) { Task { await remove(user) } }
        } message: { user in
            Text("Il codice di \(user.name) smette subito di funzionare ed esce da tutte le chat condivise. Per ridargli accesso dovrai creare un codice nuovo.")
        }
        .sheet(item: $created) { NewAccessSheet(access: $0) }
    }

    private func load() async {
        guard let client else { error = SharedChatError.noBridge.localizedDescription; loading = false; return }
        loading = true
        defer { loading = false }
        do {
            let me = try await client.me()
            self.me = me
            if me.owner { users = try await client.users() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func add(_ name: String, chatOnly: Bool) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let client, !trimmed.isEmpty else { return }
        do {
            let code = try await client.addUser(trimmed, chatOnly: chatOnly)
            created = NewAccess(name: trimmed, code: code, chatOnly: chatOnly)
            await load()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ user: BridgeUser) async {
        guard let client else { return }
        do {
            try await client.removeUser(user.name)
            withAnimation { users.removeAll { $0.name == user.name } }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        removing = nil
    }
}

struct NewAccess: Identifiable {
    let name: String
    let code: String
    var chatOnly = false
    var id: String { code }

    /// Dove incollarlo in Polso.
    var destination: String { chatOnly ? "Chat condivise" : "Claude (bridge)" }
}

struct NewAccessSheet: View {
    let access: NewAccess
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var message: String {
        access.chatOnly
            ? "Ecco il tuo codice per le mie chat condivise su Polso. Apri Polso → Impostazioni → Chat condivise, incollalo e tocca Salva codice. Claude risponde ai tuoi messaggi con la tua chiave API:\n\n\(access.code)"
            : "Ecco il tuo codice per Polso. Apri Polso → Impostazioni → Provider e chiavi API → Claude (bridge), incollalo e tocca Salva codice:\n\n\(access.code)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(access.code)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = access.code
                        copied = true
                    } label: {
                        Label(copied ? "Copiato" : "Copia codice", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    ShareLink(item: message) {
                        Label("Invia a \(access.name)", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("Codice di \(access.name)")
                } footer: {
                    Text("È personale, come una password: mandalo solo a \(access.name). Lo incolla in Polso → \(access.destination). Puoi togliergli l'accesso quando vuoi da Persone autorizzate.")
                }
            }
            .navigationTitle("Accesso creato")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } }
            }
        }
    }
}

// MARK: - Codice "solo chat condivise"

/// Per chi non ha un bridge suo: entra nelle chat condivise del bridge di qualcun altro.
struct SharedChatCodeView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    private var connected: Bool { settings.sharedChatCode != nil }
    private var draftIsValid: Bool { BridgeLink(draft.trimmingCharacters(in: .whitespaces)) != nil }

    var body: some View {
        Form {
            Section {
                SecureField("http://indirizzo:8790/v1#token", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(connected ? "Sostituisci codice" : "Salva codice") {
                    settings.setSharedChatCode(draft)
                    draft = ""
                    dismiss()
                }
                .disabled(!draftIsValid)
                if connected {
                    Button("Rimuovi codice", role: .destructive) { settings.setSharedChatCode(nil) }
                }
            } header: {
                Text("Codice per le chat condivise")
            } footer: {
                if !draft.isEmpty, !draftIsValid {
                    Text("Il codice deve avere la forma http://indirizzo:8790/v1#token.").foregroundStyle(.red)
                } else if let link = settings.sharedChatCode.flatMap(BridgeLink.init) {
                    Text("Collegato a \(link.baseURL.host() ?? link.baseURL.absoluteString).")
                } else {
                    Text("Nessun codice salvato.")
                }
            }

            Section("Come funziona") {
                Text("Il proprietario del bridge ti crea un accesso \"solo chat condivise\". Con questo codice entri nelle chat condivise con il codice ABCD-EFGH-JKLM e le vedi in diretta.")
                Text("Ai tuoi messaggi Claude risponde con la tua chiave API (il provider e il modello predefiniti), non con l'abbonamento di chi ha il bridge. La risposta la vedono tutti.")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Chat condivise")
    }
}
