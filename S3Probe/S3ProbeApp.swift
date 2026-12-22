import SwiftUI

@main
struct S3ProbeApp: App {
    @StateObject private var link = WatchLink()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(link)
        }
    }
}
