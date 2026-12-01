import SwiftUI
import AVFoundation

/// Fotocamera rapida per il tasto "Polso": resta aperta, ogni scatto aggiunge la foto alla sequenza
/// e con "Invia" tutte le foto partono insieme verso l'ultima chat usata.
struct BurstCameraView: View {
    /// Chiamata con gli allegati scattati quando si preme "Invia".
    let onSend: ([Attachment]) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraModel()
    @State private var shots: [Attachment] = []
    @State private var confirmDiscard = false

    private let maxShots = 10

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session)

            VStack(spacing: 0) {
                HStack {
                    Button { close() } label: {
                        Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                    }
                    .modifier(GlassCircle())
                    .accessibilityLabel("Chiudi")
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)

                Spacer()

                if !shots.isEmpty { strip }

                // Tre zone di pari larghezza: lo scatto resta sempre al centro.
                HStack {
                    Button { camera.flip() } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .font(.title3).frame(width: 52, height: 52)
                    }
                    .modifier(GlassCircle())
                    .accessibilityLabel("Cambia fotocamera")
                    .frame(maxWidth: .infinity)

                    Button(action: shoot) {
                        ZStack {
                            Circle().strokeBorder(.white, lineWidth: 4).frame(width: 78, height: 78)
                            Circle().fill(.white).frame(width: 64, height: 64)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!camera.isReady || camera.isCapturing || shots.count >= maxShots)
                    .accessibilityLabel("Scatta")

                    ZStack {
                        if !shots.isEmpty { sendButton.transition(.scale.combined(with: .opacity)) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 24)
            }
            .foregroundStyle(.white)

            if camera.denied {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill").font(.largeTitle)
                    Text("Serve l'accesso alla fotocamera").font(.headline)
                    Button("Apri Impostazioni") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .foregroundStyle(.white)
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: camera.shotCount)
        .animation(.snappy, value: shots)
        .task { await camera.start() }
        .onDisappear { camera.stop() }
        .confirmationDialog("Scartare le \(shots.count) foto?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Scarta", role: .destructive) { discard(); dismiss() }
            Button("Continua", role: .cancel) {}
        }
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shots) { shot in
                    AttachmentImage(attachment: shot)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.5)))
                        .onTapGesture {
                            shots.removeAll { $0.id == shot.id }
                            ImageStore.shared.delete(shot.id)
                        }
                        .accessibilityLabel("Foto scattata, tocca per rimuoverla")
                }
            }
            .padding(.horizontal, 20)
        }
        .frame(height: 62)
        .padding(.bottom, 14)
    }

    private var sendButton: some View {
        Button {
            let attachments = shots
            shots = []
            onSend(attachments)
            dismiss()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .modifier(AccentGlassCircle())
                .overlay(alignment: .topTrailing) {
                    Text("\(shots.count)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accent)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(.white, in: Circle())
                        .offset(x: 6, y: -6)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Invia \(shots.count) foto")
    }

    private func shoot() {
        camera.capture { image in
            guard let jpeg = ImageProcessing.prepare(image) else { return }
            shots.append(ImageStore.shared.save(jpeg))
        }
    }

    private func close() {
        if shots.isEmpty { dismiss() } else { confirmDiscard = true }
    }

    private func discard() {
        for shot in shots { ImageStore.shared.delete(shot.id) }
        shots = []
    }
}

/// Cerchio colorato con effetto vetro (iOS 26+) o gradiente sulle versioni precedenti.
struct AccentGlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(Theme.accent).interactive(), in: .circle)
        } else {
            content.background(Theme.gradient, in: Circle())
        }
    }
}
