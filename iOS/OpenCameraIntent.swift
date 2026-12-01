import AppIntents
import Observation

/// Richiesta di aprire la fotocamera rapida: la imposta il tasto "Polso" della schermata di blocco
/// (o del Centro di Controllo) e la legge l'app all'avvio.
@Observable @MainActor
final class CameraLaunch {
    static let shared = CameraLaunch()
    var pending = false
}

/// Azione del tasto Polso. Con `openAppWhenRun` iOS apre l'app, e questo codice gira dentro l'app.
/// Richiede il telefono sbloccato (Face ID / codice) prima di aprire la fotocamera.
struct OpenPolsoCameraIntent: AppIntent {
    static let title: LocalizedStringResource = "Scatta con Polso"
    static let description = IntentDescription("Apre la fotocamera di Polso: le foto vanno nell'ultima chat usata.")
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        CameraLaunch.shared.pending = true
        return .result()
    }
}
