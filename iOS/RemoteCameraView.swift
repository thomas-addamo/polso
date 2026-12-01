import SwiftUI
import AVFoundation
import CoreImage
import UIKit

/// Fotocamera dell'iPhone comandata dall'Apple Watch: anteprima sul Watch,
/// scatto con timer, cambio fotocamera, flash e invio nella chat.
struct RemoteCameraView: View {
    let conversationID: UUID

    @Environment(ChatService.self) private var chat
    @Environment(ConversationStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera = RemoteCameraController()
    @State private var link = RemoteCameraLink.shared
    /// Modalità discreta: schermo nero, luminosità al minimo, tocchi bloccati.
    @State private var discreet = true
    @State private var savedBrightness: CGFloat?
    @State private var exitProgress = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session)

            if let photo = camera.captured {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .background(Color.black)
                    .ignoresSafeArea()
            }

            if camera.state.countdown > 0 {
                Text("\(camera.state.countdown)")
                    .font(.system(size: 140, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(radius: 12)
                    .contentTransition(.numericText(countsDown: true))
            }

            VStack {
                topBar
                Spacer()
                if camera.captured != nil { reviewBar } else { shutterBar }
            }
            .foregroundStyle(.white)

            if discreet && !camera.denied {
                discreetOverlay
            }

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
        .statusBarHidden()
        .persistentSystemOverlays(discreet ? .hidden : .automatic)
        .defersSystemGestures(on: discreet ? .all : [])
        .sensoryFeedback(.impact(weight: .medium), trigger: camera.shotCount)
        .sensoryFeedback(.success, trigger: discreet)
        .onChange(of: discreet) { _, on in setDim(on) }
        .onChange(of: scenePhase) { _, phase in
            // iPhone bloccato (o app lasciata): la fotocamera si chiude e torna la luminosità di prima.
            if phase == .background { dismiss() }
        }
        .task {
            camera.conversationID = conversationID
            camera.onSend = { jpeg, text, target in
                let attachment = ImageStore.shared.save(jpeg)
                let id = target ?? conversationID
                // Avviata dall'elenco delle chat del Watch: la chat non esiste ancora, la creo.
                if store.conversation(id) == nil {
                    var conversation = Conversation(model: settings.defaultModel, provider: settings.defaultProvider)
                    conversation.id = id
                    store.upsert(conversation)
                }
                Task { await chat.send(text, attachments: [attachment], to: id) }
                RemoteCameraLink.shared.sentConversation = id
                RemoteCameraLink.shared.pushEvent("sent")
                // Resta aperta, nera e al minimo: si può scattare ancora dal Watch,
                // altrimenti l'iPhone si blocca da solo (sotto).
                discreet = true
            }
            link.host = camera
            UIApplication.shared.isIdleTimerDisabled = true
            setDim(discreet)
            await camera.start()
            // Lo schermo resta acceso solo mentre il Watch usa la fotocamera: quando
            // esce, torna il blocco automatico e l'iPhone si blocca da solo.
            while !Task.isCancelled {
                let watchActive = Date().timeIntervalSince(link.lastWatchContact) < 4
                if UIApplication.shared.isIdleTimerDisabled != watchActive {
                    UIApplication.shared.isIdleTimerDisabled = watchActive
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear {
            setDim(false)
            if link.host === camera { link.host = nil }
            link.noAutoOpenUntil = Date().addingTimeInterval(5)
            link.presentedConversation = nil
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
        }
    }

    // MARK: Modalità discreta

    /// Nero pieno (sull'OLED i pixel sono spenti), niente tocchi: si esce tenendo premuto 2 secondi.
    private var discreetOverlay: some View {
        Color.black
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                Text(exitProgress ? "Continua a tenere premuto…" : "Tieni premuto 2 secondi per uscire")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(exitProgress ? 0.5 : 0.12))
                    .padding(.bottom, 30)
            }
            .onTapGesture {}
            .onLongPressGesture(minimumDuration: 2, maximumDistance: 60) {
                discreet = false
            } onPressingChanged: { pressing in
                exitProgress = pressing
            }
            .accessibilityLabel("Schermo bloccato. Tieni premuto due secondi per uscire.")
    }

    /// Luminosità al minimo in modalità discreta, poi torna com'era.
    private func setDim(_ on: Bool) {
        guard let screen = (UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)?.screen
        else { return }
        if on {
            if savedBrightness == nil { savedBrightness = screen.brightness }
            screen.brightness = 0
        } else if let saved = savedBrightness {
            screen.brightness = saved
            savedBrightness = nil
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
            }
            .modifier(GlassCircle())
            .accessibilityLabel("Chiudi")

            Button { discreet = true } label: {
                Image(systemName: "moon.fill").font(.headline).frame(width: 44, height: 44)
            }
            .modifier(GlassCircle())
            .accessibilityLabel("Modalità discreta: schermo nero e bloccato")

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let connected = context.date.timeIntervalSince(link.lastWatchContact) < 4
                Label(connected ? "Watch collegato" : "Apri questa chat sul Watch e tocca 📷",
                      systemImage: connected ? "applewatch.radiowaves.left.and.right" : "applewatch")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .modifier(GlassCapsule())
            }

            Spacer()

            if camera.state.hasFlash {
                Button { camera.handle(RemoteCameraCommand(name: "flash")) } label: {
                    Image(systemName: camera.state.flash ? "bolt.fill" : "bolt.slash")
                        .font(.headline).frame(width: 44, height: 44)
                }
                .modifier(GlassCircle())
                .accessibilityLabel(camera.state.flash ? "Flash attivo" : "Flash spento")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var shutterBar: some View {
        ZStack {
            Button { camera.handle(RemoteCameraCommand(name: "shoot")) } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 4).frame(width: 78, height: 78)
                    Circle().fill(.white).frame(width: 64, height: 64)
                }
            }
            .buttonStyle(.plain)
            .disabled(!camera.state.ready || camera.isCapturing || camera.state.countdown > 0)
            .accessibilityLabel("Scatta")

            HStack {
                Spacer()
                Button { camera.handle(RemoteCameraCommand(name: "switch")) } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.title3).frame(width: 52, height: 52)
                }
                .modifier(GlassCircle())
                .accessibilityLabel("Cambia fotocamera")
            }
            .padding(.horizontal, 28)
        }
        .padding(.bottom, 28)
    }

    private var reviewBar: some View {
        VStack(spacing: 10) {
            Text("Scegli dal Watch: Invia o Rifai")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .modifier(GlassCapsule())
            HStack(spacing: 14) {
                Button("Rifai", systemImage: "arrow.counterclockwise") {
                    camera.handle(RemoteCameraCommand(name: "retake"))
                }
                .buttonStyle(.bordered)
                Button("Invia", systemImage: "paperplane.fill") {
                    camera.handle(RemoteCameraCommand(name: "send", conversation: conversationID))
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .tint(.white)
        }
        .padding(.bottom, 32)
    }
}

// MARK: - Controller della fotocamera

@MainActor @Observable
final class RemoteCameraController: NSObject, RemoteCameraHost {
    @ObservationIgnored let session = AVCaptureSession()
    private(set) var state = RemoteCameraState()
    private(set) var captured: UIImage?
    private(set) var isCapturing = false
    private(set) var denied = false
    private(set) var shotCount = 0

    @ObservationIgnored var conversationID: UUID?
    /// Invia la foto nella chat: (jpeg, testo, chat scelta dal Watch).
    @ObservationIgnored var onSend: ((Data, String, UUID?) -> Void)?

    @ObservationIgnored private let photoOutput = AVCapturePhotoOutput()
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let frameQueue = DispatchQueue(label: "polso.remote-camera.frames")
    @ObservationIgnored private let gate = FrameGate()
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var capturedJPEG: Data?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?

    func start() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { denied = true; return }
        default:
            denied = true
            return
        }
        if !configured { configure(position: .back) }
        let session = session
        await Task.detached { if !session.isRunning { session.startRunning() } }.value
        state.ready = configured
        RemoteCameraLink.shared.pushState(state)
    }

    func stop() {
        countdownTask?.cancel()
        gate.stop()
        state.ready = false
        RemoteCameraLink.shared.pushState(state)
        let session = session
        Task.detached { if session.isRunning { session.stopRunning() } }
    }

    private func configure(position: AVCaptureDevice.Position) {
        session.beginConfiguration()
        session.sessionPreset = .photo
        defer { session.commitConfiguration() }
        for input in session.inputs { session.removeInput(input) }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        session.addInput(input)
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: frameQueue)
            session.addOutput(videoOutput)
        }
        rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        state.front = position == .front
        state.hasFlash = device.hasFlash
        if !device.hasFlash { state.flash = false }
        updateRotation()
        configured = true
    }

    /// Fotogrammi e foto dritti rispetto all'orizzonte, come li tieni.
    private func updateRotation() {
        guard let angle = rotation?.videoRotationAngleForHorizonLevelCapture else { return }
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)] {
            if let connection, connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
                connection.videoRotationAngle = angle
            }
        }
    }

    // MARK: Comandi (dal Watch o dai pulsanti sullo schermo)

    func handle(_ command: RemoteCameraCommand) {
        switch command.name {
        case "hello", "preview":
            // Il Watch guarda l'anteprima: fotogrammi per i prossimi 4 secondi.
            updateRotation()
            gate.keepAlive(for: 4)
        case "close":
            gate.stop()
        case "shoot":
            shoot(after: command.timer)
        case "switch":
            guard captured == nil else { break }
            configure(position: state.front ? .back : .front)
        case "flash":
            if state.hasFlash { state.flash.toggle() }
        case "retake":
            captured = nil
            capturedJPEG = nil
            state.photoPending = false
        case "send":
            guard let jpeg = capturedJPEG else { break }
            let text = command.text.trimmingCharacters(in: .whitespacesAndNewlines)
            captured = nil
            capturedJPEG = nil
            state.photoPending = false
            onSend?(jpeg, text, command.conversation ?? conversationID)
            return
        default:
            break
        }
        RemoteCameraLink.shared.pushState(state)
    }

    private func shoot(after seconds: Int) {
        guard state.ready, !isCapturing, captured == nil, state.countdown == 0 else { return }
        countdownTask?.cancel()
        guard seconds > 0 else { return capture() }
        countdownTask = Task { [weak self] in
            for remaining in stride(from: min(seconds, 10), through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                withAnimation { self.state.countdown = remaining }
                RemoteCameraLink.shared.pushState(self.state)
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled else { return }
            self.state.countdown = 0
            self.capture()
        }
    }

    private func capture() {
        isCapturing = true
        shotCount += 1
        updateRotation()
        let settings = AVCapturePhotoSettings()
        if state.flash, photoOutput.supportedFlashModes.contains(.on) { settings.flashMode = .on }
        photoOutput.capturePhoto(with: settings, delegate: self)
        RemoteCameraLink.shared.pushState(state)
    }

    fileprivate func finishCapture(_ image: UIImage?) {
        isCapturing = false
        guard let image, let jpeg = ImageProcessing.prepare(image) else {
            RemoteCameraLink.shared.pushState(state)
            return
        }
        captured = image
        capturedJPEG = jpeg
        state.photoPending = true
        RemoteCameraLink.shared.pushState(state)
        // Anteprima della foto per il Watch: piccola ma nitida.
        if let small = Self.resize(image, maxSide: 360)?.jpegData(compressionQuality: 0.6) {
            RemoteCameraLink.shared.pushData(RemoteCameraWire.photo, small)
        }
    }

    private static func resize(_ image: UIImage, maxSide: CGFloat) -> UIImage? {
        let size = image.size
        let factor = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

extension RemoteCameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap(UIImage.init(data:))
        Task { @MainActor in self.finishCapture(image) }
    }
}

extension RemoteCameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Anteprima per il Watch: ~4 fotogrammi al secondo, 240 px, JPEG leggero.
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard gate.shouldSendFrame(), let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = 240 / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let jpeg = FrameGate.context.jpegRepresentation(
            of: small,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.45]
        ) else { return }
        RemoteCameraLink.shared.pushData(RemoteCameraWire.frame, jpeg)
    }
}

/// Decide quando mandare un fotogramma (thread della fotocamera).
final class FrameGate: @unchecked Sendable {
    static let context = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private var activeUntil = Date.distantPast
    private var lastFrame = Date.distantPast
    private let interval: TimeInterval = 0.25

    func keepAlive(for seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        activeUntil = Date().addingTimeInterval(seconds)
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        activeUntil = .distantPast
    }

    func shouldSendFrame() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now < activeUntil, now.timeIntervalSince(lastFrame) >= interval else { return false }
        lastFrame = now
        return true
    }
}
