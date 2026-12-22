import SwiftUI

@main
struct S3ProbeApp: App {
    @StateObject private var probe = ProbeManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(probe)
        }
    }
}
