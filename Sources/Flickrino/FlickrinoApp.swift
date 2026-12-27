import AppKit
import FlickrKit
import SwiftUI

@main
struct FlickrinoApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model = AppModel()

    init() {
        Task.detached(priority: .utility) {
            FlickrClient.cleanupStaleUploadTempFiles()
        }
    }

    var body: some Scene {
        Window(AppInfo.name, id: "main") {
            RootView()
                .environment(model)
                .environment(model.activity)
                .environment(model.syncStatus)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { appDelegate.model = model }
        }
        .commands {
            FlickrinoCommands(model: model)
        }

        Settings {
            SettingsView()
                .environment(model)
                .environment(model.activity)
                .environment(model.syncStatus)
        }
    }
}

/// Asks before quitting while there is something to lose. Closing the only window quits too.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var isQuitting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !isQuitting else { return .terminateLater }
        if let unfinished = model.unfinishedWork {
            let alert = NSAlert()
            alert.messageText = "Quit \(AppInfo.name)?"
            alert.informativeText = unfinished
            alert.addButton(withTitle: "Don\u{2019}t Quit")
            alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        // Settings and AI results are written a moment after they change.
        isQuitting = true
        Task {
            await model.finishSaving()
            quit(sender)
        }
        Task {
            // Never keep the Mac from shutting down over a save that doesn't finish.
            try? await Task.sleep(for: .seconds(5))
            quit(sender)
        }
        return .terminateLater
    }

    private func quit(_ sender: NSApplication) {
        guard isQuitting else { return }
        isQuitting = false
        sender.reply(toApplicationShouldTerminate: true)
    }
}

private struct FlickrinoCommands: Commands {
    let model: AppModel

    private var canEditSelection: Bool {
        model.canWrite && model.hasSelection && !model.isSheetOpen
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Upload Photos…") { post(.showUpload) }
                .keyboardShortcut("u")
                .disabled(!model.isConnected || !model.canWrite || model.isSheetOpen)
            Button("Export or Back Up…") { post(.showExport) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!model.isConnected || model.isSheetOpen)
        }
        CommandGroup(after: .toolbar) {
            Button("Toggle Inspector") { post(.toggleInspector) }
                .keyboardShortcut("i")
            Divider()
            Button("Refresh Library") { post(.refreshLibrary) }
                .keyboardShortcut("r")
                .disabled(!model.isConnected)
            Button("AI Vision Queue") { post(.showAnalyze) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!model.isConnected || model.isSheetOpen)
        }
        CommandMenu("Photo") {
            Button("New Album from Selection…") { post(.showNewAlbum) }
                .disabled(!canEditSelection)
            Button("Add to Album…") { post(.showAddToAlbum) }
                .disabled(!canEditSelection)
            Divider()
            // No shortcut here: ⌘⌫ has to keep deleting text while someone is typing.
            Button("Delete from Flickr…") { post(.deleteSelection) }
                .disabled(!model.canDelete || !model.hasSelection || model.source.isWorkspace || model.isSheetOpen)
        }
        CommandGroup(replacing: .help) {
            Link("\(AppInfo.name) Help", destination: FlickrNotice.help)
            Link("Report a Problem", destination: FlickrNotice.support)
            Divider()
            Link("Privacy Policy", destination: FlickrNotice.privacyPolicy)
            Link("Flickr API Documentation", destination: URL(string: "https://www.flickr.com/services/api/")!)
        }
    }
}

extension Notification.Name {
    static let showUpload = Notification.Name("flickrino.showUpload")
    static let showAnalyze = Notification.Name("flickrino.showAnalyze")
    static let showExport = Notification.Name("flickrino.showExport")
    static let showNewAlbum = Notification.Name("flickrino.showNewAlbum")
    static let showAddToAlbum = Notification.Name("flickrino.showAddToAlbum")
    static let deleteSelection = Notification.Name("flickrino.deleteSelection")
    static let refreshLibrary = Notification.Name("flickrino.refreshLibrary")
    static let toggleInspector = Notification.Name("flickrino.toggleInspector")
}
