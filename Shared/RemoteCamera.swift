import Foundation
import Observation
import WatchConnectivity
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Fotocamera dell'iPhone comandata dal Watch
//
// Il Watch manda comandi all'iPhone con `sendMessage` (anteprima, scatta, timer,
// cambia fotocamera, flash, invia, rifai). L'iPhone risponde con il suo stato e,
// finché il Watch chiede l'anteprima, gli manda ~4 fotogrammi al secondo piccoli
// e compressi con `sendMessageData`. La foto vera resta sull'iPhone, che la
// manda nella chat. iOS permette di usare la fotocamera solo con l'app in primo
// piano: l'iPhone deve essere sbloccato con Polso aperta.

enum RemoteCameraWire {
    static let key = "cam"
    /// Primo byte dei dati binari: fotogramma dell'anteprima o foto scattata.
    static let frame: UInt8 = 1
    static let photo: UInt8 = 2
}

/// Comando dal Watch, già estratto dal dizionario (per passarlo tra thread).
struct RemoteCameraCommand: Sendable {
    var name: String
    var timer = 0
    var conversation: UUID?
    var text = ""

    init(name: String, timer: Int = 0, conversation: UUID? = nil, text: String = "") {
        self.name = name
        self.timer = timer
        self.conversation = conversation
        self.text = text
    }

    init?(_ message: [String: Any]) {
        guard let name = message[RemoteCameraWire.key] as? String else { return nil }
        self.name = name
        timer = message["timer"] as? Int ?? 0
        conversation = (message["conversation"] as? String).flatMap(UUID.init(uuidString:))
        text = message["text"] as? String ?? ""
    }

    var message: [String: Any] {
        var out: [String: Any] = [RemoteCameraWire.key: name, "timer": timer, "text": text]
        if let conversation { out["conversation"] = conversation.uuidString }
        return out
    }
}

/// Stato della fotocamera sull'iPhone, come lo vede il Watch.
struct RemoteCameraState: Sendable, Equatable {
    /// Schermata della fotocamera aperta e pronta sull'iPhone.
    var ready = false
    /// Polso è in primo piano sull'iPhone (la fotocamera si può aprire da sola).
    var phoneActive = false
    var front = false
    var flash = false
    var hasFlash = false
    var photoPending = false
    var countdown = 0

    init() {}

    init(_ dict: [String: Any]) {
        ready = dict["ready"] as? Bool ?? false
        phoneActive = dict["phoneActive"] as? Bool ?? false
        front = dict["front"] as? Bool ?? false
        flash = dict["flash"] as? Bool ?? false
        hasFlash = dict["hasFlash"] as? Bool ?? false
        photoPending = dict["photoPending"] as? Bool ?? false
        countdown = dict["countdown"] as? Int ?? 0
    }

    var dict: [String: Any] {
        ["ready": ready, "phoneActive": phoneActive, "front": front, "flash": flash,
         "hasFlash": hasFlash, "photoPending": photoPending, "countdown": countdown]
    }
}

@MainActor @Observable
final class RemoteCameraLink {
    static let shared = RemoteCameraLink()

    @ObservationIgnored private var session: WCSession? { WCSession.isSupported() ? .default : nil }

    #if os(iOS)
    // MARK: iPhone

    /// Chat per cui è aperta la fotocamera remota (la schermata la presenta RootView).
    var presentedConversation: UUID?
    /// Chat in cui è appena partita una foto (per aprirla sull'iPhone).
    var sentConversation: UUID?
    /// Ultimo segnale del Watch: per mostrare "Watch collegato".
    var lastWatchContact: Date = .distantPast
    /// La fotocamera aperta in questo momento.
    @ObservationIgnored weak var host: RemoteCameraHost?
    /// Dopo un invio o una chiusura il Watch può mandare ancora un segnale: non riaprire subito.
    @ObservationIgnored var noAutoOpenUntil: Date = .distantPast

    /// Comando arrivato dal Watch: restituisce lo stato da rimandare.
    func handle(_ command: RemoteCameraCommand) -> [String: Any] {
        lastWatchContact = Date()
        let active = UIApplication.shared.applicationState == .active
        guard let host else {
            // Polso aperta ma fotocamera chiusa: la apre da sola per la chat del Watch.
            if active, ["hello", "preview"].contains(command.name), Date() > noAutoOpenUntil,
               let id = command.conversation {
                presentedConversation = id
            }
            var state = RemoteCameraState()
            state.phoneActive = active
            return state.dict
        }
        host.handle(command)
        var state = host.state
        state.phoneActive = active
        return state.dict
    }

    func pushState(_ state: RemoteCameraState) {
        guard let session, session.activationState == .activated, session.isReachable else { return }
        var dict = state.dict
        dict["phoneActive"] = UIApplication.shared.applicationState == .active
        dict[RemoteCameraWire.key] = "state"
        session.sendMessage(dict, replyHandler: nil, errorHandler: nil)
    }

    func pushEvent(_ name: String) {
        if name == "sent" { noAutoOpenUntil = Date().addingTimeInterval(5) }
        guard let session, session.activationState == .activated, session.isReachable else { return }
        session.sendMessage([RemoteCameraWire.key: name], replyHandler: nil, errorHandler: nil)
    }

    nonisolated func pushData(_ kind: UInt8, _ jpeg: Data) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessageData(Data([kind]) + jpeg, replyHandler: nil, errorHandler: nil)
    }

    #else
    // MARK: Watch

    var state = RemoteCameraState()
    var preview: UIImage?
    var photo: UIImage?
    /// Messaggio da mostrare quando la fotocamera non è disponibile.
    var hint: String?
    var sentCount = 0
    var lastFrame: Date = .distantPast

    /// Manda un comando all'iPhone e aggiorna lo stato con la risposta.
    @discardableResult
    func send(_ command: RemoteCameraCommand) async -> Bool {
        guard let session, session.activationState == .activated else {
            hint = "Collegamento con l'iPhone non attivo."
            return false
        }
        guard session.isReachable else {
            hint = "iPhone non raggiungibile: tienilo vicino, con il Bluetooth acceso."
            state.ready = false
            return false
        }
        let message = command.message
        let reply: [String: Any]? = await withCheckedContinuation { continuation in
            session.sendMessage(message, replyHandler: { reply in
                continuation.resume(returning: reply)
            }, errorHandler: { _ in
                continuation.resume(returning: nil)
            })
        }
        guard let reply else {
            hint = "L'iPhone non risponde. Sbloccalo e apri Polso."
            state.ready = false
            return false
        }
        apply(RemoteCameraState(reply))
        return true
    }

    func apply(_ new: RemoteCameraState) {
        state = new
        if new.ready {
            hint = nil
        } else {
            preview = nil
            hint = new.phoneActive
                ? "Apro la fotocamera sull'iPhone…"
                : "Sblocca l'iPhone e apri Polso: la fotocamera si apre da sola."
        }
        if !new.photoPending { photo = nil }
    }

    func receiveData(_ data: Data) {
        guard let kind = data.first, let image = UIImage(data: data.dropFirst()) else { return }
        if kind == RemoteCameraWire.photo {
            photo = image
            state.photoPending = true
        } else {
            preview = image
            lastFrame = Date()
        }
    }

    func receiveEvent(_ message: [String: Any]) {
        switch message[RemoteCameraWire.key] as? String {
        case "state": apply(RemoteCameraState(message))
        case "sent":
            photo = nil
            state.photoPending = false
            sentCount += 1
        default: break
        }
    }

    func reset() {
        preview = nil
        photo = nil
        hint = nil
        state = RemoteCameraState()
    }
    #endif
}

#if os(iOS)
/// La schermata della fotocamera sull'iPhone, comandata dal Watch.
@MainActor
protocol RemoteCameraHost: AnyObject {
    var state: RemoteCameraState { get }
    func handle(_ command: RemoteCameraCommand)
}
#endif
