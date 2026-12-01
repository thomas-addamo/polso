import SwiftUI

@main
struct PolsoApp: App {
    @State private var store: ConversationStore
    @State private var settings: SettingsStore
    @State private var chat: ChatService
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let store = ConversationStore()
        let settings = SettingsStore()
        _store = State(initialValue: store)
        _settings = State(initialValue: settings)
        _chat = State(initialValue: ChatService(store: store, settings: settings))
        SyncManager.shared.start(store: store, settings: settings)
        ReplyNotifier.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(settings)
                .environment(chat)
                .tint(Theme.accent)
                .task { await settings.refreshModels() }
                .task { ReplyNotifier.shared.requestPermissionIfNeeded(settings.replyAlert) }
                .onChange(of: scenePhase) { _, phase in
                    // Chat condivise: recupera quello che è arrivato mentre l'app era chiusa.
                    if phase == .active {
                        Task {
                            await chat.refreshAllShared()
                            await chat.resumeInterrupted()
                        }
                    }
                }
        }
    }
}
