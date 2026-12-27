# Shutterkeep Help

Shutterkeep is a Mac app for managing your own Flickr library. You need a Flickr
account.

## Connect to Flickr

1. Click **Connect to Flickr** and pick an access level. "Read and write" covers
   everything except deleting photos.
2. Click **Open Flickr**. Sign in and approve in your browser, which then returns you
   to the app.

The first sync copies your library's details, not the photos, to your Mac. The grid
fills in as soon as the first page arrives.

**If the app asks for an API key**, your copy didn't come with one. Get your own at
[flickr.com/services/apps/create](https://www.flickr.com/services/apps/create/) and
paste the key and shared secret into Settings → Flickr. Read what Flickr says there
about what a key may be used for: a non-commercial key only covers your own photos, and
AI applications aren't allowed.

## Everyday tasks

- **Upload**: choose File → Upload Photos, or drop files on the window. Set titles, tags,
  privacy, and an album for the whole batch.
- **Back up**: choose File → Export or Back Up. Backing up to the same folder again
  fetches only what changed.
- **Search**: type words, or combine them with filters such as `camera:"Nikon Z 7"`,
  `place:kyoto`, `year:2020..2024`, or `is:untagged`. Save a search as a Smart View.
- **Place photos on the map**: open Places and drag photos onto the map, or match a GPX
  track.
- **Find duplicates**: open Duplicates. You choose which copy to keep, and nothing is
  deleted until you confirm.
- **Delete photos**: reconnect in Settings → Flickr with "Read, write, and delete".
  Deleting from Flickr can't be undone.

## AI suggestions

AI is optional. Choose a service in Settings → AI. Apple On-Device keeps photos on your
Mac. Google Gemini and Anthropic Claude need your own API key with them. The app asks
before it sends the first photo to a company, and you can withdraw that in the same place.

## If something isn't working

- **Large edits, or fetching EXIF in Analytics, are slow.** Flickr limits how many requests
  an app can make each hour, and everyone who uses Shutterkeep's key shares that limit. The
  first 100 or so go ahead at once, and then the app sends one every few seconds. You can
  stop and go on later: photos that a stopped edit didn't reach stay selected, and
  Analytics keeps what it fetched. Keep Analytics open while it fetches. With your own key,
  everything runs at full speed.
- **Flickr says there were too many requests.** Wait an hour and try again.
- **A backup folder can't be found.** Reconnect its drive, or choose the folder again.
- **Changes made on flickr.com don't show up.** Choose View → Refresh Library.

## Contact and privacy

For help, questions, or ideas, write to [tim@timvbs.com](mailto:tim@timvbs.com). You can also
[open an issue on GitHub](https://github.com/tsvb/flickrino/issues). Issues are public, so
leave out personal details. See also the [privacy policy](PRIVACY.md).

Shutterkeep is an independent project. This product uses the Flickr API but is not
endorsed or certified by SmugMug, Inc.
