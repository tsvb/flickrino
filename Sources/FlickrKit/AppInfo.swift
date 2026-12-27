import Foundation

/// What this build is called, from Info.plist.
///
/// The app was called Flickrino up to version 1.0.1. Folders, the keychain item, backup records, and the
/// code's own modules keep that name, so that libraries and backups from then still work.
public enum AppInfo {
    public static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Shutterkeep"
}
