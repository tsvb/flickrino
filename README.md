# Flickrino

A native macOS app for managing a personal Flickr library: browse, upload,
download, analyze, and organize albums.

Built with SwiftUI and SwiftPM. No third-party dependencies — OAuth signing,
the Flickr REST client, and the Claude API client are all in `FlickrKit`.

## Build and run

```sh
./Scripts/build-app.sh          # builds dist/Flickrino.app
open dist/Flickrino.app
```

To install it properly:

```sh
cp -R dist/Flickrino.app /Applications/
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
3. **Settings → AI** (optional): add an Anthropic API key for vision analysis.
   Leave it blank to fall back to `ANTHROPIC_API_KEY` from the environment.

## What it does

**Browse** — photostream, per-album, and photos in no album. Private photos
included. Finder-style selection: click, ⌘-click, ⇧-click. Pages in more as
you scroll.

**Filter and sort** — a bar above the grid covering sort order (capture date,
upload date, interestingness), capture and upload date ranges, tags with
any/all matching, media type, geotagged or not, visibility, and content type
so you can drop screenshots out of the view.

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
per-file status, so a single rejected file doesn't sink the run.

**Download** — any size from thumbnail to original, four at a time, into a
folder you choose. Originals keep full EXIF. When Flickr won't serve an
original, it falls back to the largest size on offer rather than failing.

**Analyze → Metadata** — cameras, lenses, focal lengths, apertures, ISO,
time-of-day, month and year distributions, tag frequency, plus counts for
untagged, geotagged, and private photos. EXIF costs one API call per photo the
first time and is cached to disk, so re-running is instant.

**Analyze → AI Vision** — sends photos to Claude for a description, a suggested
title, suggested tags, and a technical read on sharpness, exposure, and
composition. Runs three at a time, shows a running token cost, and can apply
titles or merge tags back to Flickr in bulk. Per-photo analysis also appears in
the inspector.

**Albums** — create from a selection, rename, set cover, add and remove photos,
delete. Deleting an album leaves the photos in your photostream.

**Editing** — title, description, tags, and public/private, per photo from the
inspector.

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
| API keys, OAuth tokens, account info, Anthropic key | login keychain (`com.flickrino.credentials`) |
| UI & AI vision preferences | `UserDefaults` |
| Local index (SQLite + FTS5: metadata, EXIF, AI results) | `~/Library/Application Support/Flickrino/library.sqlite` |
| Thumbnail cache (SHA256-keyed, 500 MB LRU) | `~/Library/Caches/Flickrino/thumbnails` |

Both caches can be cleared from Settings → Storage.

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
  ClaudeVision.swift        # Anthropic Messages API
  Downloader.swift, ExifCache.swift, Keychain.swift, JSONValue.swift

Sources/Flickrino/          # SwiftUI app
  AppModel.swift            # all app state, @Observable
  Views/

Tests/FlickrKitTests/       # OAuth vectors, response parsing, EXIF normalization, sync
Tests/FlickrinoTests/       # AppModel writes and deletes against a fake Flickr
```

`JSONValue` exists because Flickr is inconsistent about types — `views` comes
back as a string, `ispublic` as an int, `isprimary` as the string `"0"`. Rather
than fight that in `Codable` on every field, the client walks the raw object
graph and coerces at the point of use.

## Notes

- **Keychain prompts after a rebuild.** The bundle is ad-hoc signed, so its
  identity changes on every build and macOS re-asks for keychain access. Set
  `CODESIGN_IDENTITY` to a real signing identity to stop this:
  `CODESIGN_IDENTITY="Developer ID Application: …" ./Scripts/build-app.sh`
- **Rate limit.** Flickr allows roughly 3600 calls per hour per key. Bulk EXIF
  analysis is the only thing that gets near it, and its cache means you pay
  that once.
- **The photostream switches methods when you filter.** With no filter set it
  calls `people.getPhotos`; the moment anything is set it calls `photos.search`,
  because that is the only method accepting sort and the richer filters. Both
  should return your private photos on an authenticated call, but if you ever
  see the count shift purely from setting a sort, that difference is the reason
  to look at first.
- **Swift 6 strict concurrency.** All targets compile in Swift 6 language mode
  (macOS 15+). `JSONValue` is a typed `Sendable` enum and `LoopbackServer` uses
  `Synchronization.Mutex`.
- Not affiliated with Flickr or SmugMug.
