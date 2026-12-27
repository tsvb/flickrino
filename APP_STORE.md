# The Mac App Store version

The App Store gets the same source as the download on GitHub, built by Xcode from
`AppStore/Flickrino.xcodeproj` instead of `Scripts/build-app.sh`.

**Don't submit it until Flickr has approved a key for it**, and said whether its AI
features may stay. See step 3 of the setup.

What differs from the download:

- It runs in the App Sandbox, so it only sees files and folders that people choose
  or drop on it.
- It comes with a Flickr key, so people sign in without getting their own.
- The first time it opens, macOS **moves** the library, thumbnails, and settings of
  the downloaded version into the App Store version's container
  (`AppStore/container-migration.plist`). The downloaded version then starts with an
  empty library and reads it from Flickr again. macOS may ask for the login
  password once, so that the new version can read the saved sign-in.

## One-time setup

1. **Agreements.** Accept the current ones in App Store Connect → Business.
2. **Bundle ID.** It is `com.shutterkeep.app`, and can't change after the first upload.
   To change it before that, edit `PRODUCT_BUNDLE_IDENTIFIER` in the Xcode project and
   the new settings file's name in `container-migration.plist`. The app isn't called
   Flickrino anymore because Flickr's guidelines for developers don't allow its
   trademarks, the word "Flickr" and its two dots included, without written permission.
3. **A Flickr key for everyone.** This needs a commercial key, even though the
   app is free. As of December 2026, Flickr's
   [application page](https://www.flickr.com/services/apps/create/apply/) says that:

   - A non-commercial key can only access its owner's own content, so it can't be
     shared with everyone who installs the app.
   - Commercial keys are reviewed one by one, and only some are approved.
   - AI and machine learning applications aren't allowed with any key. Ask whether that
     covers suggested titles and tags, and finding duplicates by how they look. Unless
     Flickr allows them, take them out of the app, the listing, the screenshots, and the
     review notes.

   Once Flickr approves, register the key under the name Shutterkeep, as a web
   application, because a desktop key can't return to the app by itself. Then create
   `AppStore/Secrets.xcconfig`, which git ignores:

   ```
   FLICKR_API_KEY = …
   FLICKR_API_SECRET = …
   ```

   The key can be read out of the app by someone determined, as with any key in an
   app. It opens nobody's account, but it could be misused in the app's name, so be
   ready to replace it. Flickr allows a key 3,600 requests an hour, for all of its users
   together. So with this key, one person's large edits and camera details in Analytics
   share a pace of one request every 4 seconds, a quarter of that, after a first 100 at
   once. People can enter their own key in Settings → Flickr.
4. **Signing.** Sign in to Xcode → Settings → Accounts with the developer Apple ID.
   Xcode creates the certificates and the profile on the first export.
5. **The app record.** App Store Connect → Apps → + → New App → macOS.

## Each version

1. Raise `CFBundleShortVersionString` in `Resources/Info.plist` and commit. The build
   number is the commit count.
2. `Scripts/check.sh`, then `Scripts/app-store.sh --check`.
3. `Scripts/app-store.sh` makes `dist/app-store/*.pkg`. Upload it with Apple's
   Transporter.
4. Try it with TestFlight before submitting. Mind that opening it moves your library,
   as described above.

## Listing

**Name**: Shutterkeep

**Subtitle** (30 characters at most): Manage your Flickr library

**Category**: Photography. **Price**: Free. Tell Flickr before charging for it, because
its approval would be for a free app.

**Keywords** (100 at most):
photo,library,backup,upload,geotag,tags,duplicates,album,metadata,exif,organize,manager,batch

**Description**:

> Browse, search, and look after your whole Flickr library in a native Mac app.
>
> FIND ANYTHING
> Search titles, tags, places, cameras, and lenses as you type. Save a search as a Smart View.
>
> UPLOAD AND BACK UP
> Drop in photos and set titles, tags, privacy, and an album for the whole batch. Back up your library into album folders; the next backup fetches only what changed.
>
> TIDY UP
> Edit many photos at once. Find duplicates by how they look. Merge tags that mean the same thing. Place photos on a map by dragging them, or by matching a GPX track.
>
> DESCRIBE PHOTOS WITH AI, IF YOU LIKE
> Get suggested titles, descriptions, and tags, and choose what to keep. Apple's on-device analysis keeps photos on your Mac. You can also use your own Google Gemini or Anthropic Claude account, or a model server you run. The app asks before it sends the first photo to any company.
>
> PRIVATE BY DESIGN
> No ads, no tracking, and no server of ours. Your library's index stays on your Mac.
>
> Requires a Flickr account. Some Apple Intelligence features need macOS 26 or later.
>
> This product uses the Flickr API but is not endorsed or certified by SmugMug, Inc.

**Support URL**: https://github.com/tsvb/flickrino/blob/main/HELP.md. Apple wants an easy
way to reach the developer there, so keep the email address in its contact section:
GitHub issues need an account.
**Privacy policy URL**: https://github.com/tsvb/flickrino/blob/main/PRIVACY.md
**Screenshots**: `AppStore/Screenshots`, 2880 × 1800. The photos in them are drawn by a
program, so nobody else has rights to them.

## Answers for App Store Connect

- **App Privacy**: Data Not Collected. Nothing reaches the developer.
  `AppStore/PrivacyInfo.xcprivacy` says the same, so change them together. Photos and
  details go to the person's own Flickr account, and to an AI service only if they
  choose one, agree, and use their own account with it.
- **Encryption**: only HTTPS and standard hashing, so exempt. Info.plist says so.
- **Age rating**: the app shows the person's own library. It has no public feed,
  browsing of other people's photos, chat, or web browser.
- **Content rights**: it shows third-party content, meaning the person's own photos from
  Flickr through Flickr's API.

## Notes for App Review

Fill in the account before sending. Reviewers can't sign in without one. Flickr may email a
one-time code when someone signs in on a new device, so use an account made only for this,
with a mailbox made only for this, and give reviewers both sign-ins. Try it first in a
browser that has never signed in to Flickr.

> The app manages the user's own Flickr library, so it needs a Flickr account. Please use this one, which holds sample photos:
> Email: …  Password: …
> If Flickr asks for a code, it is in this mailbox: … (address of its website)  Password: …
>
> 1. Click Connect to Flickr, then Open Flickr. Sign in and approve in the browser, which returns to the app. The app listens on 127.0.0.1 during sign-in only, to receive that answer; this is why it has the network server entitlement.
> 2. The library appears. Upload with File > Upload Photos. Back up with File > Export or Back Up.
> 3. AI analysis works without an account: Settings > AI is set to Apple On-Device. With Google Gemini or Anthropic Claude, which need the user's own API key, the app names the company and what is sent, and asks for permission before the first photo.
>
> Accounts are created and deleted at flickr.com, not in the app. Signing out in Settings removes the local copy of the library.
