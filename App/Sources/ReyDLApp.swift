import SwiftUI

@main
struct ReyDLApp: App {
    @StateObject private var manager = DownloadManager()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(manager)
                .onOpenURL { manager.handle(openURL: $0) }
                .task { await AdsManager.shared.start() }
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            DownloadsView()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
            BrowserView()
                .tabItem { Label("Browser", systemImage: "globe") }
            FilesView()
                .tabItem { Label("Files", systemImage: "folder") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
