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

                ZStack {
                    Button(action: shoot) {
                        ZStack {
                            Circle().strokeBorder(.white, lineWidth: 4).frame(width: 78, height: 78)
                            Circle().fill(.white).frame(width: 64, height: 64)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!camera.isReady || camera.isCapturing || shots.count >= maxShots)
                    .accessibilityLabel("Scatta")

                    HStack {
                        if shots.isEmpty {
                            Spacer()
                            Button { camera.flip() } label: {
                                Image(systemName: "arrow.triangle.2.circlepath.camera")
                                    .font(.title3).frame(width: 52, height: 52)
                            }
                            .modifier(GlassCircle())
                            .accessibilityLabel("Cambia fotocamera")
                        } else {
                            Spacer()
                            sendButton
                        }
                    }
                    .padding(.horizontal, 24)
                }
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
        .padding(.bottom, 12)
    }

    private var sendButton: some View {
        Button {
            let attachments = shots
            shots = []
            onSend(attachments)
            dismiss()
        } label: {
            HStack(spacing: 6) {
                Text("Invia")
                Text("\(shots.count)")
                    .font(.footnote.weight(.bold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.white.opacity(0.25), in: Capsule())
                Image(systemName: "arrow.up")
            }
            .font(.headline)
            .padding(.horizontal, 16)
            .frame(height: 52)
        }
        .modifier(ProminentActionStyle())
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
