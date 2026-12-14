import SwiftUI

@main struct LightReferenceApp: App {
    @State private var link = PhoneLink()
    @State private var model = AppModel.launch()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(link)
                .environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0

    var body: some View {
        @Bindable var model = model
        TabView(selection: $tab) {
            Tab("Setup", systemImage: "slider.horizontal.3", value: 0) { SetupScreen() }
            Tab("Shoot", systemImage: "camera.aperture", value: 1) { ShootScreen() }
            Tab("Room", systemImage: "cube.transparent", value: 2) { RoomScreen() }
            Tab("Review", systemImage: "photo", value: 3) { ReviewScreen() }
            Tab("Library", systemImage: "tray.full", value: 4) { LibraryScreen(showReview: { tab = 3 }) }
        }
        .fullScreenCover(isPresented: Binding(get: { !model.firstRunDone }, set: { model.firstRunDone = !$0 })) {
            FirstRunScreen()
        }
        .task(id: tab) {
            // The camera and room tracking cannot run together.
            await model.source.setRoomTracking(tab == 2)
            if tab == 0 || tab == 1 { await model.source.start() } else { model.source.stop() }
        }
    }
}

/// The status line every capture screen shows under its controls.
struct MessageLine: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let message = model.message {
            Text(message).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("message")
        }
    }
}
