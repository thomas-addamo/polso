import SwiftUI
import WidgetKit
import AppIntents

/// Tasto "Polso" con l'icona della fotocamera: si può mettere nella schermata di blocco al posto
/// della fotocamera, oppure nel Centro di Controllo o sul tasto Azione.
struct PolsoCameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.thomasaddamo.polso.camera") {
            ControlWidgetButton(action: OpenPolsoCameraIntent()) {
                Label("Polso", systemImage: "camera.fill")
            }
        }
        .displayName("Polso · Fotocamera")
        .description("Scatta una o più foto e le invia all'ultima chat usata.")
    }
}

@main
struct PolsoControlsBundle: WidgetBundle {
    var body: some Widget {
        PolsoCameraControl()
    }
}
