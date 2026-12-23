import FlickrKit
import SwiftUI

@main
struct FlickrinoApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Flickrino", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Upload Photos…") { NotificationCenter.default.post(name: .showUpload, object: nil) }
                    .keyboardShortcut("u")
            }
            CommandGroup(after: .toolbar) {
                Button("Toggle Inspector") { NotificationCenter.default.post(name: .toggleInspector, object: nil) }
                    .keyboardShortcut("i")
                Divider()
                Button("Refresh Library") { NotificationCenter.default.post(name: .refreshLibrary, object: nil) }
                    .keyboardShortcut("r")
                Button("AI Vision Queue") { NotificationCenter.default.post(name: .showAnalyze, object: nil) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Link("Flickr API Documentation", destination: URL(string: "https://www.flickr.com/services/api/")!)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

extension Notification.Name {
    static let showUpload = Notification.Name("flickrino.showUpload")
    static let showAnalyze = Notification.Name("flickrino.showAnalyze")
    static let refreshLibrary = Notification.Name("flickrino.refreshLibrary")
    static let toggleInspector = Notification.Name("flickrino.toggleInspector")
}
