# Privacy Policy

*Effective December 26, 2026*

Shutterkeep is a Mac app for managing your own Flickr library. It has no server, no
ads, no analytics, and no tracking. **The developer never receives your photos,
your account details, or anything about how you use the app.** Your data stays on
your Mac, apart from what goes directly to the services below.

## What leaves your Mac, and who gets it

- **Flickr** gets what it needs to show and change your library: your sign-in, your
  searches and edits, and the files you upload, including any camera and location
  data in them. [Flickr's privacy policy](https://www.flickr.com/help/privacy) applies.
- **Apple** gets the parts of the map you look at, the places you search for, and
  the coordinates of geotagged photos, to turn them into place names.
  [Apple's privacy policy](https://www.apple.com/legal/privacy/) applies.
- **An AI service** gets a photo only if you choose that service, allow it when
  Shutterkeep asks, and start an analysis. It gets the photo, its title, description,
  tags, and date taken, and any extra instructions you wrote. The camera and
  location data in the file is not sent. The services are:
  - Google Gemini: [privacy policy](https://policies.google.com/privacy). On its free
    tier, Google may use what you send to improve its products. If you sign in with
    Google instead of using an API key, Shutterkeep also reads your email address to
    show which account is connected.
  - Anthropic Claude: [privacy policy](https://www.anthropic.com/legal/privacy).
  - Apple Private Cloud Compute: [privacy policy](https://www.apple.com/legal/privacy/).
  - A model server at an address you enter, if it isn't on your Mac.

  Apple On-Device analysis and a model server on your Mac keep photos on the Mac.
  You can withdraw permission in Settings → AI.

Links open in your browser, where the website's own policy applies. If you share
crash reports with app developers in macOS System Settings, Apple may pass on
reports about Shutterkeep. That is your choice, and it is off unless you turn it on.

## What is stored on your Mac

- **Sign-ins and API keys**, with your Flickr name and user ID, in your keychain.
- **A copy of your library's details**, such as titles, tags, locations, camera data,
  and AI results, along with small copies of photos to show them faster.
- **Your settings**, including saved searches and the last backup folder.
- **Backups and exports** you make, in the folder you choose.

## Deleting your data

- **Sign out** in Settings → Flickr to remove your Flickr sign-in, the copy of your
  library's details, the small copies of photos, and your saved searches.
- **API keys, a Google sign-in, and settings** stay after you sign out of Flickr. You
  can sign out of Google in Settings → AI. To remove everything, delete the item
  named `com.flickrino.credentials` in Keychain Access, then the app.
- **To cut off the app's access to Flickr**, remove Shutterkeep in your account settings
  on flickr.com.
- **What you sent to a service** is covered by that service's policy. Ask it to
  delete that data.
- **Backups and exports** are yours to delete.

## Changes and questions

If this policy changes, the new version will be posted here with a new date.
[Earlier versions](https://github.com/tsvb/flickrino/commits/main/PRIVACY.md) stay
available.

For questions, [open an issue](https://github.com/tsvb/flickrino/issues). Issues are
public, so leave out personal details.
