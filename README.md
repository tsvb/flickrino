# Shutterkeep

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A native macOS app for managing your own Flickr library: browse and search it
instantly, upload, back up, geotag, clean up tags and duplicates, and describe
photos with AI.

Built with SwiftUI and SwiftPM, with no third-party dependencies. OAuth signing,
the Flickr client, the local search index, and the AI clients are all in
`FlickrKit`.

Shutterkeep is an independent project. This product uses the Flickr API but is not
endorsed or certified by SmugMug, Inc.

## Requirements

- macOS 15 or later, on Apple silicon or Intel. Some Apple Intelligence features
  need macOS 26 or 27.
- A Flickr account, and your own [Flickr API key](https://www.flickr.com/services/apps/create/)
  unless your copy came with one. Flickr's
  [application page](https://www.flickr.com/services/apps/create/apply/) says that a
  non-commercial key is only for your own photos and videos, and that AI and machine
  learning applications aren't allowed with any key. Check with Flickr before you use
  the AI features on photos from there.

## Install

Download the disk image from the
[latest release](https://github.com/tsvb/flickrino/releases/latest), open it, and
drag Shutterkeep to Applications. Up to version 1.0.1 it was called Flickrino: delete
that app, and Shutterkeep picks up its library, settings, and sign-in. The app is signed and notarized by Apple. There is
no automatic updater, so check that page for new versions.

## Build from source

You need Xcode 27.

```sh
git clone https://github.com/tsvb/flickrino.git
cd flickrino
./Scripts/build-app.sh          # builds dist/Shutterkeep.app
open dist/Shutterkeep.app
```

To install your build:

```sh
cp -R dist/Shutterkeep.app /Applications/
```

For development, `swift build` and `swift test` work as usual, and Xcode can
open `Package.swift` directly. Running the bare executable works too, but the
`.app` bundle is what gives you a Dock icon, a real menu bar, and a stable
identity for keychain access.

## First run

1. **Settings → Flickr**: paste your API key and shared secret from
   [flickr.com/services/apps/create](https://www.flickr.com/services/apps/create/), then Save.
2. **Connect to Flickr**: pick an access level and approve in the browser.
   The app listens on a random `127.0.0.1` port to catch the redirect, so you
   land straight back in the app.
   - If your key is registered as a *desktop* app, Flickr refuses custom
     callbacks and shows a nine-digit code instead. Turn off
     "Return automatically via a local callback" and paste the code.
3. **Settings → AI** (optional): pick a provider for photo analysis. Gemini and
   Claude need your own API key, or `GEMINI_API_KEY` (or `GOOGLE_API_KEY`) /
   `ANTHROPIC_API_KEY` from the environment.

The first sync copies your library's details (not the photos) into a local
index. The grid fills in as soon as the first page arrives.

## What it does

**Browse** — photostream, per-album, and photos in no album. Private photos
included. Finder-style selection: click, ⌘-click, ⇧-click. A lightbox shows
photos full size or two side by side.

**Search** — results come from the local index, so they are immediate. Combine
plain words with tokens: `camera:"Nikon Z 7" iso:>=1600`, `place:kyoto
year:2020..2024`, `is:untagged -album:Archive`. Names match in part;
`camera:="Nikon Z 7"` leaves out the Z 7II. Save any search as a Smart View.

**Filter and sort** — a bar above the grid covering sort order (capture date,
upload date, interestingness), capture and upload date ranges, tags with
any/all matching, media type, geotagged or not, visibility, and content type
so you can drop screenshots out of the view.

Until the first sync has started filling the index, filters go straight to Flickr.
Not every Flickr method accepts every filter, and the app says so rather than
ignoring input:

| View | Method | Accepts |
|---|---|---|
| Photostream | `photos.search` | everything |
| Not in an album | `photos.getNotInSet` | dates, media, visibility |
| Album | `photosets.getPhotos` | media, visibility |

Where Flickr can't sort, the app sorts what's loaded and says so, including how
much of the library that covers. Text search accepts `-` to exclude a term
(`sunset -wedding`), as do tags.

**Upload** — drag and drop or file picker. Set title, description, tags,
privacy, and a destination album for the batch. Uploads run serially with
per-file status, so a single rejected file doesn't sink the run. If the
connection drops before Flickr answers, the app looks for the photo there before
sending it again.

**Download and back up** — any size from thumbnail to original, for the
selection, one album, or the whole library, sorted into album folders. Running it
again checks Flickr for changes and fetches only what's missing, incomplete, or
replaced since. It can also write a JSON file next to each photo with its title,
tags, albums, EXIF, and AI results. If you edited a photo in the backup folder,
your copy is kept beside a newer one from Flickr, with "(edited)" in its name, or
"(earlier)" if version 1.0.0 saved it. A hidden `.flickrino-backup.json` in the
backup folder remembers which version of each photo was saved.

**Places** — your geotagged photos on a map. Geotag by dragging photos onto the
map, searching for a place, or matching a GPX track by capture time.

**Duplicates** — finds copies and burst shots, by details and by comparing small
copies of the images on this Mac. Likely copies are compared as soon as you open
it; Visual AI Scan compares the whole library. Merges tags into the photo you keep
before deleting the rest.

**Tags** — rename, merge, or delete a tag across the library, with suggestions
for near-duplicates such as `newyork` and `new-york`.

**Analytics** — cameras, lenses, focal lengths, apertures, ISO, time-of-day,
month and year distributions, and tag frequency, with a CSV export. EXIF costs one
API call per photo the first time and is then stored in the index.

**AI Queue** — a description, suggested title, suggested tags, and a technical
read on sharpness, exposure, and composition, which you can apply back to Flickr.
Choose where it runs:

| Provider | Photos leave your Mac? |
|---|---|
| Apple On-Device | no |
| Local server (Ollama, LM Studio, and others) | no, unless you point it at another machine |
| Apple Private Cloud Compute | yes, to Apple |
| Google Gemini | yes, to Google |
| Anthropic Claude | yes, to Anthropic |

A run analyzes only the photos you started it with. If it sends them off your
Mac, photos you add later wait until you add them to the run yourself.

**Albums** — create from a selection, rename, set cover, reorder, add and remove
photos, delete. Deleting an album leaves the photos in your photostream.

**Editing** — title, description, tags, privacy, license, location, and capture
date, for one photo or many.

## Deletion is gated

Photo deletion needs three things to line up:

1. The access token must carry `delete` scope — chosen at connect time. With a
   `read` or `write` token the API rejects deletes outright, so a mis-scoped
   token cannot delete anything even if the UI is wrong.
2. The toolbar's Delete button stays disabled unless the token has that scope.
3. A confirmation dialog names the count and states that it cannot be undone.

Album deletion is separately confirmed and only ever removes the album.

If you'd rather the app *could not* delete, reconnect and choose
"Read and write" — that's enforced by Flickr, not just by this UI.

## Where things are stored

| What | Where |
|---|---|
| Flickr and AI provider keys, OAuth tokens, account info | login keychain (`com.flickrino.credentials`) |
| UI & AI vision preferences | `UserDefaults` |
| Local index (SQLite + FTS5: metadata, EXIF, AI results) | `~/Library/Application Support/Flickrino/library.sqlite` |
| Thumbnail cache (SHA256-keyed, 500 MB LRU) | `~/Library/Caches/Flickrino/thumbnails` |

Settings → Storage can clear the thumbnail and EXIF caches and rebuild the index
from Flickr. Signing out removes the index, including EXIF and AI results, from
this Mac.

## Layout

```
Sources/FlickrKit/          # no UI, fully testable
  OAuth1.swift              # HMAC-SHA1 request signing
  FlickrClient.swift        # REST plumbing, signs when a token is present
  API+Photos/Albums/Upload  # method wrappers
  AuthService.swift         # three-legged OAuth
  LibraryIndex.swift        # SQLite + FTS5 copy of the library
  LibrarySyncer.swift       # full and incremental sync, deleted-photo detection
  CompactJSON.swift         # fast reads of the index's JSON columns
  LoopbackServer.swift      # catches the browser redirect
  MetadataAnalyzer.swift    # EXIF aggregation
  ClaudeVision, GeminiVision, AppleVisionAnalyzer, LocalServerVision
                            # AI providers
  BackupExporter.swift      # incremental backups into album folders
  BackupRecord.swift        # which version of each photo a backup holds
  MediaFile.swift           # tells whole photos and videos from cut-off ones
  TransferProblem.swift     # problems that end a whole upload or backup
  DuplicateFinder.swift, TagTaxonomy.swift, GPXMatcher.swift
  Downloader.swift, ExifCache.swift, Keychain.swift, JSONValue.swift

Sources/Flickrino/          # SwiftUI app
  AppModel.swift            # all app state, @Observable
  UploadQueue.swift         # staging, scanning, and uploading files
  BackupRun.swift           # one backup's plan, progress, and result
  TransferActivity.swift    # keeps the Mac awake, stops transfers at sign-out
  Views/

Tests/FlickrKitTests/       # OAuth vectors, response parsing, EXIF normalization, sync
Tests/FlickrinoTests/       # edits, syncs, uploads, and backups against a fake Flickr
```

`JSONValue` exists because Flickr is inconsistent about types — `views` comes
back as a string, `ispublic` as an int, `isprimary` as the string `"0"`. Rather
than fight that in `Codable` on every field, the client walks the raw object
graph and coerces at the point of use.

## Notes

- **Keychain prompts after a rebuild.** Without a certificate, the app is ad-hoc
  signed, so its identity changes on every build and macOS asks for keychain
  access again. `build-app.sh` avoids this by signing with your Developer ID
  Application certificate if you have one. To use a different certificate, set
  `CODESIGN_IDENTITY` to its name, or set it to `-` for ad-hoc signing.
- **Rate limit.** Flickr allows roughly 3600 calls per hour per key. Bulk
  EXIF analysis and edits to thousands of photos can get near it. EXIF is cached,
  so you pay for that once; a bulk edit that hits the limit stops, says what is
  left, and keeps those photos selected.
- **The photostream switches methods when you filter before the library is
  indexed.** With no filter set it
  calls `people.getPhotos`; the moment anything is set it calls `photos.search`,
  because that is the only method accepting sort and the richer filters. Both
  should return your private photos on an authenticated call, but if you ever
  see the count shift purely from setting a sort, that difference is the reason
  to look at first.
- **Swift 6 strict concurrency.** All targets compile in Swift 6 language mode
  (macOS 15+). `JSONValue` is a typed `Sendable` enum and `LoopbackServer` uses
  `Synchronization.Mutex`.

## Privacy, contributing, and security

See [PRIVACY.md](PRIVACY.md) for what the app does with your data,
[CONTRIBUTING.md](CONTRIBUTING.md) for how to build, test, and propose a
change, and [SECURITY.md](SECURITY.md) for how to report a vulnerability and what
the app connects to.

## License

[MIT](LICENSE)
