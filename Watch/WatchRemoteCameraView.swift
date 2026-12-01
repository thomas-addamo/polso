import SwiftUI
import WatchKit

/// Comanda la fotocamera dell'iPhone dal Watch: anteprima dal vivo, scatto
/// (anche con timer), cambio fotocamera, flash e invio nella chat.
struct WatchRemoteCameraView: View {
    let conversationID: UUID
    /// Avviata dall'elenco delle chat: la foto parte in una chat nuova (la crea l'iPhone).
    var newChat = false

    @Environment(\.dismiss) private var dismiss
    @State private var link = RemoteCameraLink.shared
    @State private var timerOn = false
    @State private var sentAtStart = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let photo = link.photo {
                review(photo)
            } else {
                live
            }
        }
        .navigationTitle(newChat ? "Nuova chat" : "Fotocamera")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Finché la schermata è aperta chiede l'anteprima all'iPhone (e così lo tiene sveglio).
            link.reset()
            sentAtStart = link.sentCount
            while !Task.isCancelled {
                await link.send(RemoteCameraCommand(name: "preview", conversation: conversationID))
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
        .onDisappear {
            Task { await link.send(RemoteCameraCommand(name: "close")) }
        }
        .onChange(of: link.sentCount) { _, count in
            // Foto inviata: si torna alla chat, dove arriva il messaggio.
            if count > sentAtStart {
                WKInterfaceDevice.current().play(.success)
                dismiss()
            }
        }
        .onChange(of: link.state.countdown) { _, value in
            if value > 0 { WKInterfaceDevice.current().play(.click) }
        }
    }

    // MARK: Anteprima e comandi

    private var live: some View {
        VStack(spacing: 6) {
            ZStack {
                if let preview = link.preview {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        if link.hint == nil { ProgressView() }
                        Text(link.hint ?? "Collegamento all'iPhone…")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding(6)
                }
                if link.state.countdown > 0 {
                    Text("\(link.state.countdown)")
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                        .shadow(radius: 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            smallButton(link.state.front ? "camera.rotate.fill" : "camera.rotate", label: "Cambia fotocamera") {
                Task { await link.send(RemoteCameraCommand(name: "switch")) }
            }

            Button {
                WKInterfaceDevice.current().play(.click)
                Task { await link.send(RemoteCameraCommand(name: "shoot", timer: timerOn ? 3 : 0)) }
            } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 3).frame(width: 46, height: 46)
                    Circle().fill(.white).frame(width: 38, height: 38)
                }
            }
            .buttonStyle(.plain)
            // Doppio tap (pollice e indice) = scatta.
            .handGestureShortcut(.primaryAction)
            .disabled(!link.state.ready || link.state.countdown > 0)
            .opacity(link.state.ready ? 1 : 0.4)
            .accessibilityLabel(timerOn ? "Scatta tra 3 secondi" : "Scatta")

            VStack(spacing: 4) {
                Button {
                    timerOn.toggle()
                } label: {
                    Text(timerOn ? "3s" : "0s")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(timerOn ? Theme.accentLight : .white)
                        .frame(width: 30, height: 22)
                }
                .buttonStyle(.plain)
                .background(Color.white.opacity(0.15), in: Capsule())
                .accessibilityLabel(timerOn ? "Timer 3 secondi attivo" : "Timer spento")

                if link.state.hasFlash {
                    Button {
                        Task { await link.send(RemoteCameraCommand(name: "flash")) }
                    } label: {
                        Image(systemName: link.state.flash ? "bolt.fill" : "bolt.slash")
                            .font(.caption)
                            .foregroundStyle(link.state.flash ? .yellow : .white)
                            .frame(width: 30, height: 22)
                    }
                    .buttonStyle(.plain)
                    .background(Color.white.opacity(0.15), in: Capsule())
                    .accessibilityLabel(link.state.flash ? "Flash attivo" : "Flash spento")
                }
            }
        }
        .padding(.bottom, 2)
    }

    private func smallButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.footnote)
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .background(Color.white.opacity(0.15), in: Circle())
        .disabled(!link.state.ready)
        .accessibilityLabel(label)
    }

    // MARK: Foto scattata

    private func review(_ photo: UIImage) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                TextFieldLink(prompt: Text("Cosa chiedi su questa foto?")) {
                    Label("Invia con testo", systemImage: "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .modifier(WatchGlassCapsule(prominent: true))
                } onSubmit: { text in
                    Task { await link.send(RemoteCameraCommand(name: "send", conversation: conversationID, text: text)) }
                }
                .buttonStyle(.plain)

                Button {
                    Task { await link.send(RemoteCameraCommand(name: "send", conversation: conversationID)) }
                } label: {
                    Label("Invia solo foto", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }

                Button {
                    Task { await link.send(RemoteCameraCommand(name: "retake")) }
                } label: {
                    Label("Rifai", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}
