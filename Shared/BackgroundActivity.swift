import Foundation
#if os(iOS)
import UIKit
#endif

/// Tiene viva una richiesta quando il telefono si blocca o l'app va in background:
/// iOS concede circa 30 secondi in più prima di sospendere l'app.
@MainActor
final class KeepAlive {
    #if os(iOS)
    private var task: UIBackgroundTaskIdentifier = .invalid
    #endif

    init(_ name: String) {
        #if os(iOS)
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        #endif
    }

    func end() {
        #if os(iOS)
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
        #endif
    }
}

enum ConnectionDrop {
    /// Errori tipici di una connessione chiusa perché l'app è stata sospesa (telefono bloccato)
    /// o la rete è cambiata: la richiesta si può ripetere.
    static func matches(_ error: Error) -> Bool {
        if let url = error as? URLError {
            return [.networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
                    .backgroundSessionWasDisconnected, .cancelled].contains(url.code)
        }
        let ns = error as NSError
        // 53: "Software caused connection abort", 57: "Socket is not connected" (app sospesa).
        return ns.domain == NSPOSIXErrorDomain && [53, 54, 57, 60].contains(ns.code)
    }

    static let message = "Connessione interrotta mentre il telefono era bloccato. Riprendo appena torni nell'app…"
}
