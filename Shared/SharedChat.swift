import Foundation

// MARK: - Chat condivise in tempo reale
//
// Facoltative: servono un bridge Claude oppure un codice "solo chat condivise"
// di un bridge altrui. La chat vive sul bridge (una "stanza" con un codice); chi
// ha il codice e un accesso autorizzato a quel bridge può entrarci. Claude
// risponde una volta sola per tutti e il testo arriva in diretta a chi ha la
// chat aperta. Con un accesso "solo chat condivise" il bridge non risponde ai
// miei messaggi: la risposta la chiede questa app con la mia chiave API e la
// manda alla stanza.

struct RoomMessageDTO: Codable, Sendable {
    let id: String
    let role: String
    let author: String?
    let text: String
    let attachments: Int?
    let model: String?
    let createdAt: Double
}

struct RoomDTO: Codable, Sendable {
    let id: String
    let code: String
    let title: String
    let model: String
    let members: [String]
    let messages: [RoomMessageDTO]
    let you: String
    let busy: Bool
    let streaming: String
    let updatedAt: Double
}

struct BridgeUser: Identifiable, Hashable, Sendable {
    let name: String
    let created: String?
    var chatOnly = false
    var id: String { name }
}

enum RoomEvent: Sendable {
    case room(RoomDTO)
    case start
    case delta(String)
    case error(String)
    case queued
    case done
}

enum SharedChatError: LocalizedError {
    case noBridge
    case invalidCode
    case server(String)

    var errorDescription: String? {
        switch self {
        case .noBridge: "Le chat condivise passano da un bridge Claude: nelle impostazioni aggiungi il codice del tuo bridge oppure, in Chat condivise, il codice che ti hanno dato."
        case .invalidCode: "Il codice non è valido. È fatto così: ABCD-EFGH-JKLM."
        case .server(let message): message
        }
    }
}

enum SharedCode {
    /// Trova il codice (12 caratteri, anche con trattini o dentro un testo) e lo normalizza.
    static func extract(_ text: String) -> String? {
        let upper = text.uppercased()
        let pattern = #"[A-HJ-NP-Z2-9]{4}-?[A-HJ-NP-Z2-9]{4}-?[A-HJ-NP-Z2-9]{4}"#
        guard let range = upper.range(of: pattern, options: .regularExpression) else { return nil }
        return upper[range].replacingOccurrences(of: "-", with: "")
    }

    static func format(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 4).map { i -> String in
            let start = code.index(code.startIndex, offsetBy: i)
            let end = code.index(start, offsetBy: min(4, code.count - i))
            return String(code[start..<end])
        }.joined(separator: "-")
    }
}

struct SharedRoomClient: Sendable {
    let link: BridgeLink
    var session: URLSession = .shared

    init?(bridgeCode: String?) {
        guard let bridgeCode, let link = BridgeLink(bridgeCode) else { return nil }
        self.link = link
    }

    private func request(_ path: String, method: String = "GET", body: JSONValue? = nil, timeout: TimeInterval = 30, prefix: String = "sync/") throws -> URLRequest {
        var request = URLRequest(url: link.baseURL.appendingPathComponent(prefix + path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(link.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    private static func failure(status: Int, data: Data) -> SharedChatError {
        let json = try? JSONValue.parse(data)
        return .server(json?["error"]?["message"]?.string ?? "Errore del bridge (HTTP \(status))")
    }

    private func roomRequest(_ request: URLRequest) async throws -> RoomDTO {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Self.failure(status: status, data: data) }
        return try JSONDecoder().decode(RoomDTO.self, from: data)
    }

    func create(title: String, model: String, messages: [JSONValue]) async throws -> RoomDTO {
        try await roomRequest(request("rooms", method: "POST", body: [
            "title": .string(title), "model": .string(model), "messages": .array(messages),
        ]))
    }

    /// Entra nella stanza (se non c'è già) e la restituisce.
    func room(_ code: String) async throws -> RoomDTO {
        try await roomRequest(request("rooms/\(code)"))
    }

    func leave(_ code: String) async throws {
        let (data, response) = try await session.data(for: request("rooms/\(code)/leave", method: "POST", body: [:]))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) || status == 404 else { throw Self.failure(status: status, data: data) }
    }

    // MARK: Accessi al bridge (solo proprietario)

    private func json(_ request: URLRequest) async throws -> JSONValue {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Self.failure(status: status, data: data) }
        return try JSONValue.parse(data)
    }

    /// Con chi sono collegato: nome e se sono il proprietario del bridge.
    func me() async throws -> (name: String, owner: Bool) {
        let json = try await json(request("me"))
        return (json["name"]?.string ?? "", json["owner"]?.bool ?? false)
    }

    func users() async throws -> [BridgeUser] {
        let json = try await json(request("users", prefix: "admin/"))
        return (json["users"]?.array ?? []).compactMap { item in
            item["name"]?.string.map {
                BridgeUser(name: $0, created: item["created"]?.string, chatOnly: item["chatOnly"]?.bool ?? false)
            }
        }
    }

    /// Aggiunge una persona e restituisce il suo codice di collegamento.
    /// Con `chatOnly` può usare solo le chat condivise: Claude lo paga con la sua chiave API.
    func addUser(_ name: String, chatOnly: Bool = false) async throws -> String {
        let json = try await json(request("users", method: "POST", body: [
            "name": .string(name), "chatOnly": .bool(chatOnly),
        ], prefix: "admin/"))
        guard let code = json["code"]?.string else { throw SharedChatError.server("Risposta del bridge non valida") }
        return code
    }

    /// Toglie l'accesso: il suo codice smette subito di funzionare.
    func removeUser(_ name: String) async throws {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? name
        _ = try await json(request("users/\(encoded)", method: "DELETE", prefix: "admin/"))
    }

    /// Eventi in diretta della stanza; finisce quando la connessione si chiude.
    func events(_ code: String) -> AsyncThrowingStream<RoomEvent, Error> {
        stream { try request("rooms/\(code)/events", timeout: 3600) }
    }

    /// Manda un messaggio (o, con message nil, chiede di nuovo la risposta) e segue la risposta di Claude.
    func post(_ code: String, message: JSONValue?, model: String, effort: String?, system: String) -> AsyncThrowingStream<RoomEvent, Error> {
        var body: [String: JSONValue] = ["model": .string(model), "system": .string(system)]
        if let effort { body["effort"] = .string(effort) }
        if let message { body["message"] = message }
        let path = message == nil ? "rooms/\(code)/reply" : "rooms/\(code)/messages"
        return stream { try request(path, method: "POST", body: .object(body), timeout: 600) }
    }

    /// Manda alla stanza la risposta di Claude chiesta da questa app con la mia chiave API.
    func answer(_ code: String, replyTo: UUID, text: String, model: String) async throws -> RoomDTO {
        try await roomRequest(request("rooms/\(code)/answer", method: "POST", body: [
            "replyTo": .string(replyTo.uuidString.lowercased()),
            "text": .string(text),
            "model": .string(model),
        ]))
    }

    private func stream(_ make: @escaping @Sendable () throws -> URLRequest) -> AsyncThrowingStream<RoomEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: make())
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var data = Data()
                        for try await byte in bytes { data.append(byte) }
                        throw Self.failure(status: status, data: data)
                    }
                    var name = "message"
                    for try await line in bytes.lines {
                        if line.hasPrefix("event:") {
                            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            let payload = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
                            if let event = Self.decode(name, payload) { continuation.yield(event) }
                            name = "message"
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func decode(_ name: String, _ data: Data) -> RoomEvent? {
        switch name {
        case "room": return (try? JSONDecoder().decode(RoomDTO.self, from: data)).map(RoomEvent.room)
        case "start": return .start
        case "delta": return (try? JSONValue.parse(data))?["text"]?.string.map(RoomEvent.delta)
        case "error": return .error((try? JSONValue.parse(data))?["message"]?.string ?? "Errore sconosciuto")
        case "queued": return .queued
        case "done": return .done
        default: return nil
        }
    }
}

// MARK: - ChatService

extension ChatService {
    /// Il mio bridge se c'è, altrimenti il codice "solo chat condivise".
    var sharedClient: SharedRoomClient? {
        SharedRoomClient(bridgeCode: settings.apiKey(for: .bridge)) ?? SharedRoomClient(bridgeCode: settings.sharedChatCode)
    }
    var canShareLive: Bool { sharedClient != nil }
    /// Senza bridge mio: nelle chat condivise rispondo io con la mia chiave API.
    var answersWithOwnKey: Bool {
        settings.apiKey(for: .bridge).flatMap(BridgeLink.init) == nil && sharedClient != nil
    }

    /// Codice da mostrare per una chat condivisa.
    func inviteCode(_ id: UUID) -> String? {
        store.conversation(id)?.sharedRoom.map(SharedCode.format)
    }

    /// Rende condivisa una chat esistente e ne restituisce il codice di invito.
    func shareLive(_ id: UUID) async throws -> String {
        guard let client = sharedClient else { throw SharedChatError.noBridge }
        guard var conversation = store.conversation(id) else { throw SharedChatError.server("Chat non trovata") }
        if let room = conversation.sharedRoom { return SharedCode.format(room) }
        let model = bridgeModel(for: conversation)
        let messages: [JSONValue] = conversation.messages.filter { !$0.isRefusal }.map { message in
            var item: [String: JSONValue] = [
                "id": .string(message.id.uuidString.lowercased()),
                "role": .string(message.role == .assistant ? "assistant" : "user"),
                "text": .string(message.text),
                "createdAt": .number(message.createdAt.timeIntervalSince1970 * 1000),
            ]
            if let model = message.model { item["model"] = .string(model) }
            if let count = message.attachments?.count, count > 0 { item["attachments"] = .number(Double(count)) }
            return .object(item)
        }
        let room = try await client.create(title: conversation.title, model: model, messages: messages)
        conversation = store.conversation(id) ?? conversation
        conversation.sharedRoom = room.id
        if !answersWithOwnKey {
            conversation.provider = .bridge
            conversation.model = model
        }
        apply(room, to: &conversation)
        store.upsert(conversation)
        return room.code
    }

    /// Entra in una chat condivisa da un codice (anche incollato dentro un testo).
    func joinShared(_ text: String) async throws -> UUID {
        guard let client = sharedClient else { throw SharedChatError.noBridge }
        guard let code = SharedCode.extract(text) else { throw SharedChatError.invalidCode }
        if let existing = store.conversations.first(where: { $0.sharedRoom == code }) {
            await refreshShared(existing.id)
            return existing.id
        }
        let room = try await client.room(code)
        var conversation = Conversation(title: room.title, model: room.model, provider: .bridge)
        conversation.sharedRoom = room.id
        if answersWithOwnKey {
            conversation.provider = settings.defaultProvider
            conversation.model = settings.defaultModel
        } else {
            conversation.model = bridgeModel(for: conversation)
        }
        apply(room, to: &conversation)
        store.upsert(conversation)
        return conversation.id
    }

    /// Esce dalla chat condivisa: la copia resta sul telefono come chat normale.
    func leaveShared(_ id: UUID) async throws {
        guard var conversation = store.conversation(id), let room = conversation.sharedRoom else { return }
        try await sharedClient?.leave(room)
        conversation.sharedRoom = nil
        conversation.sharedMembers = nil
        conversation.updatedAt = Date()
        store.upsert(conversation)
    }

    /// Per l'eliminazione: esce dalla stanza senza toccare la chat locale.
    func leaveRoom(code: String) async {
        try? await sharedClient?.leave(code)
    }

    /// Aggiorna tutte le chat condivise (all'apertura dell'app).
    func refreshAllShared() async {
        for conversation in store.conversations where conversation.isShared {
            await refreshShared(conversation.id)
        }
    }

    func refreshShared(_ id: UUID) async {
        guard let client = sharedClient, let room = store.conversation(id)?.sharedRoom,
              let dto = try? await client.room(room), var conversation = store.conversation(id) else { return }
        if apply(dto, to: &conversation) { store.upsert(conversation) }
    }

    /// Segue la chat in diretta finché la schermata è aperta (si riconnette da sola).
    func follow(_ id: UUID) async {
        while !Task.isCancelled {
            guard let client = sharedClient, let room = store.conversation(id)?.sharedRoom else { return }
            do {
                for try await event in client.events(room) {
                    handleLive(event, in: id)
                }
            } catch {
                if Task.isCancelled { break }
            }
            if !ownSharedRequests.contains(id) {
                sending.remove(id)
                streamingText[id] = nil
            }
            try? await Task.sleep(for: .seconds(3))
        }
        if !ownSharedRequests.contains(id) {
            sending.remove(id)
            streamingText[id] = nil
        }
    }

    private func handleLive(_ event: RoomEvent, in id: UUID) {
        let mine = ownSharedRequests.contains(id)
        switch event {
        case .room(let dto):
            if var conversation = store.conversation(id), apply(dto, to: &conversation) {
                store.upsert(conversation)
            }
            guard !mine else { return }
            if dto.busy {
                sending.insert(id)
                streamingText[id] = dto.streaming
            } else {
                sending.remove(id)
                streamingText[id] = nil
            }
        case .start:
            guard !mine else { return }
            errors[id] = nil
            sending.insert(id)
            streamingText[id] = ""
        case .delta(let text):
            guard !mine else { return }
            streamingText[id, default: ""] += text
        case .error(let message):
            guard !mine else { return }
            errors[id] = message
            sending.remove(id)
            streamingText[id] = nil
        case .queued, .done:
            break
        }
    }

    /// Manda il mio messaggio alla stanza (o con nil chiede di nuovo la risposta) e segue Claude.
    func sendShared(_ message: ChatMessage?, in id: UUID) async {
        guard let conversation = store.conversation(id), let room = conversation.sharedRoom else { return }
        guard let client = sharedClient else {
            errors[id] = SharedChatError.noBridge.localizedDescription
            return
        }
        guard !ownSharedRequests.contains(id) else { return }

        ownSharedRequests.insert(id)
        sending.insert(id)
        errors[id] = nil
        interrupted.remove(id)
        streamingText[id] = ""
        let keepAlive = KeepAlive("Chat condivisa di Polso")
        defer {
            ownSharedRequests.remove(id)
            sending.remove(id)
            streamingText[id] = nil
            keepAlive.end()
        }

        var payload: JSONValue?
        if let message {
            var item: [String: JSONValue] = [
                "id": .string(message.id.uuidString.lowercased()),
                "text": .string(message.text),
            ]
            if let attachments = message.attachments, !attachments.isEmpty {
                item["attachments"] = .number(Double(attachments.count))
                // Immagini e testo dei PDF vanno a Claude solo per questo turno.
                var single = conversation
                single.messages = [message]
                if let content = PayloadBuilder.openAIMessages(for: single).first?["content"] {
                    item["content"] = content
                }
            }
            payload = .object(item)
        }

        do {
            // Solo chat condivise: il messaggio va alla stanza, ma la risposta la chiedo io (sotto).
            if answersWithOwnKey && message == nil {
                try await answerWithOwnKey(in: id, room: room, client: client)
                return
            }
            let events = client.post(
                room,
                message: payload,
                model: bridgeModel(for: conversation),
                effort: settings.effort.rawValue,
                system: AppConstants.systemPrompt
            )
            for try await event in events {
                switch event {
                case .room(let dto):
                    if var latest = store.conversation(id), apply(dto, to: &latest) { store.upsert(latest) }
                case .start:
                    streamingText[id] = ""
                case .delta(let text):
                    streamingText[id, default: ""] += text
                case .error(let message):
                    errors[id] = message
                case .queued, .done:
                    break
                }
            }
            if answersWithOwnKey { try await answerWithOwnKey(in: id, room: room, client: client) }
            if errors[id] == nil, let latest = store.conversation(id),
               let last = latest.messages.last, last.role == .assistant {
                ReplyNotifier.shared.replyReady(conversation: latest, text: last.text, mode: settings.replyAlert)
            }
        } catch is CancellationError {
            errors[id] = "Richiesta annullata."
        } catch where ConnectionDrop.matches(error) {
            interrupted.insert(id)
            errors[id] = ConnectionDrop.message
        } catch {
            errors[id] = error.localizedDescription
        }
    }

    /// Chiede a Claude (o all'altro provider della chat) la risposta all'ultimo messaggio
    /// con la mia chiave API e la manda alla stanza, così la vedono tutti.
    private func answerWithOwnKey(in id: UUID, room: String, client: SharedRoomClient) async throws {
        guard let conversation = store.conversation(id),
              let last = conversation.messages.last, last.role == .user else { return }
        var provider = conversation.providerID
        if provider == .bridge || settings.apiKey(for: provider) == nil { provider = settings.defaultProvider }
        guard let apiKey = settings.apiKey(for: provider), !apiKey.isEmpty, provider != .bridge else {
            throw SharedChatError.server("Per rispondere in questa chat serve una tua chiave API: aggiungila nelle impostazioni.")
        }
        var context = conversation
        context.provider = provider
        if provider != conversation.providerID { context.model = settings.defaultModel }
        // Con più persone Claude deve sapere chi scrive: "[Nome]: testo".
        let me = UserDefaults.standard.string(forKey: "sharedChatName") ?? "Io"
        let members = (conversation.sharedMembers ?? []).joined(separator: ", ")
        context.messages = conversation.messages.filter { !$0.isRefusal }.enumerated().map { index, message in
            guard message.role == .user else { return message }
            var copy = message
            let prefix = "[\(message.author ?? me)]: "
            copy.text = index == 0 && !members.isEmpty
                ? "(Chat condivisa tra: \(members). Rispondi a tutto il gruppo.)\n\n" + prefix + message.text
                : prefix + message.text
            return copy
        }
        streamingText[id] = ""
        let reply = try await streamReply(for: context, provider: provider, apiKey: apiKey, id: id)
        let dto = try await client.answer(room, replyTo: last.id, text: reply.text, model: reply.model ?? context.model)
        if var latest = store.conversation(id) {
            apply(dto, to: &latest)
            // La copia locale tiene anche costo e utilizzo della risposta.
            if let index = latest.messages.lastIndex(where: { $0.role == .assistant && $0.text == reply.text }) {
                latest.messages[index].usage = reply.usage
                latest.messages[index].costUSD = reply.costUSD
            }
            store.upsert(latest)
        }
    }

    /// Modello da usare sul bridge: quello della chat se è del bridge, altrimenti il primo disponibile.
    func bridgeModel(for conversation: Conversation) -> String {
        let available = settings.models(for: .bridge).map(\.id)
        if conversation.providerID == .bridge || available.contains(conversation.model) || available.isEmpty,
           conversation.model.hasPrefix("claude-") {
            return conversation.model
        }
        return available.first ?? AppConstants.defaultModel
    }

    /// Porta nella chat locale lo stato della stanza. Restituisce true se qualcosa è cambiato.
    @discardableResult
    func apply(_ room: RoomDTO, to conversation: inout Conversation) -> Bool {
        UserDefaults.standard.set(room.you, forKey: "sharedChatName")
        let local = Dictionary(conversation.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let messages: [ChatMessage] = room.messages.compactMap { item in
            guard let uuid = UUID(uuidString: item.id) else { return nil }
            let role: Role = item.role == "assistant" ? .assistant : .user
            var message = local[uuid] ?? ChatMessage(
                id: uuid, role: role, text: item.text,
                createdAt: Date(timeIntervalSince1970: item.createdAt / 1000)
            )
            message.text = item.text
            if role == .assistant {
                message.model = item.model ?? message.model
                message.author = nil
            } else {
                message.author = item.author == room.you ? nil : item.author
                if message.attachments == nil, let count = item.attachments, count > 0, item.text.isEmpty {
                    message.text = count == 1 ? "📎 1 allegato" : "📎 \(count) allegati"
                }
            }
            return message
        }

        let changed = messages.map(\.id) != conversation.messages.map(\.id)
            || zip(messages, conversation.messages).contains { $0.text != $1.text || $0.author != $1.author }
            || conversation.sharedMembers != room.members
        guard changed else { return false }
        conversation.messages = messages
        conversation.sharedMembers = room.members
        if conversation.title == Conversation.untitled { conversation.title = room.title }
        conversation.updatedAt = max(conversation.updatedAt, Date(timeIntervalSince1970: room.updatedAt / 1000), Date())
        return true
    }
}
