import SwiftUI

/// The notice that Flickr's API terms require apps to show prominently, and the app's privacy policy.
struct FlickrNotice: View {
    /// Word for word from https://www.flickr.com/services/api/tos/. The About window shows it too, from
    /// `NSHumanReadableCopyright` in Info.plist.
    static let text = "This product uses the Flickr API but is not endorsed or certified by SmugMug, Inc."
    static let privacyPolicy = URL(string: "https://github.com/tsvb/flickrino/blob/main/PRIVACY.md")!

    static let help = URL(string: "https://github.com/tsvb/flickrino/blob/main/HELP.md")!
    static let support = URL(string: "https://github.com/tsvb/flickrino/issues")!

    var body: some View {
        VStack(spacing: 4) {
            Text(Self.text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Link("Privacy Policy", destination: Self.privacyPolicy)
        }
        .font(.caption)
        .frame(maxWidth: .infinity)
    }
}
