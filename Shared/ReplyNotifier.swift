import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#endif

/// Come avvisare quando Claude ha finito di rispondere.
enum ReplyAlert: String, CaseIterable, Identifiable, Sendable {
    case sound
    case vibration
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sound: "Suono"
        case .vibration: "Solo vibrazione"
        case .off: "Disattivato"
        }
    }
}

/// Avviso locale "risposta pronta" (solo iPhone: sul Watch arriva comunque
/// l'inoltro della notifica quando l'iPhone è bloccato).
@MainActor
final class ReplyNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReplyNotifier()

    /// Chat aperta sullo schermo in questo momento (per non avvisare di una risposta che stai già leggendo).
    var visibleConversation: UUID?
    /// Chiamata quando si tocca un avviso: apre quella chat.
    var onOpen: ((UUID) -> Void)?

    /// Suono vuoto: senza suono iOS non vibra, con questo resta solo la vibrazione.
    static let silentSound = "polso-silenzio.caf"

    func start() {
        #if os(iOS)
        UNUserNotificationCenter.current().delegate = self
        #endif
    }

    /// Chiede il permesso alla prima occasione (all'avvio, se l'avviso è attivo).
    func requestPermissionIfNeeded(_ mode: ReplyAlert) {
        #if os(iOS)
        guard mode != .off else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
        #endif
    }

    /// Avvisa che la risposta è pronta, se non la stai già guardando.
    func replyReady(conversation: Conversation, text: String, mode: ReplyAlert) {
        #if os(iOS)
        guard mode != .off else { return }
        let active = UIApplication.shared.applicationState == .active
        if active && visibleConversation == conversation.id { return }

        let content = UNMutableNotificationContent()
        content.title = conversation.title
        content.body = Self.preview(text)
        content.threadIdentifier = conversation.id.uuidString
        content.userInfo = ["conversationID": conversation.id.uuidString]
        content.sound = mode == .sound ? .default : UNNotificationSound(named: UNNotificationSoundName(Self.silentSound))

        let request = UNNotificationRequest(identifier: "reply-\(conversation.id.uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        #endif
    }

    private static func preview(_ text: String) -> String {
        let plain = text
            .replacingOccurrences(of: #"[*_`#>]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return plain.count > 180 ? String(plain.prefix(180)) + "…" : plain
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Con l'app aperta (ma un'altra chat sullo schermo) l'avviso compare come banner.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let raw = response.notification.request.content.userInfo["conversationID"] as? String,
              let id = UUID(uuidString: raw) else { return }
        await MainActor.run { self.onOpen?(id) }
    }
}
