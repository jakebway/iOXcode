import SwiftUI

@main
struct IOXcodeApp: App {
    @StateObject private var model = AppModel()
    init() { GitHubCredentials.importBuiltInIfNeeded() }
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(model)
        }
    }
}
