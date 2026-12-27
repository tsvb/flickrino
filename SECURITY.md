# Security Policy

## Reporting a vulnerability

Report security issues privately through **[GitHub's private vulnerability
reporting](https://github.com/tsvb/flickrino/security/advisories/new)** rather
than a public issue.

If that is unavailable to you, open a public issue containing only *"I have a
security report, please provide a contact"*, with no details, and a contact
route will be posted.

Please include the app version (Shutterkeep → About Shutterkeep) or the commit you
built from, your macOS version, and the smallest reproduction you can manage.
There is no bounty; this is a one-developer project.

## Supported versions

Only the [latest release](https://github.com/tsvb/flickrino/releases/latest) and
the latest commit on `main` are supported. There is no back-porting. The
download has no automatic updater, so check the releases page for fixes. The Mac App
Store updates the version from there.

## What Shutterkeep protects, and how

- **Credentials** (Flickr keys and tokens, and any AI provider keys) are stored
  in your login keychain. They are redacted from error messages.
- **Deleting photos** needs an access token with `delete` permission, which you
  choose when connecting. With a `read` or `write` token, Flickr itself refuses.
- **Downloads** follow redirects only to Flickr's media hosts, and backups refuse
  to write outside the folder you chose or through symbolic links.
- **Releases** on GitHub are signed with a Developer ID and notarized by Apple, and
  each has a SHA-256 checksum next to it. They are not sandboxed. The Mac App Store
  version runs in the App Sandbox, so it only sees files and folders that you choose.
  All builds use the Hardened Runtime.

## Where your data goes

See the [privacy policy](PRIVACY.md) for the full details. In short: there is no
telemetry, analytics, or crash reporting. Shutterkeep connects to:

- **Flickr**, for everything it does with your library.
- **Apple**, for maps and for turning coordinates into place names.
- **The AI provider you pick**, and only for photos you send for analysis. They go
  to Google Gemini, Anthropic Claude, or Apple Private Cloud Compute only if you
  select that provider. Apple On-Device and a model server running on the same Mac
  keep photos on the Mac; a server elsewhere needs HTTPS and your explicit OK.
  Shutterkeep asks before it sends the first photo to each of these services, says what
  is sent, and lets you withdraw that in Settings → AI.
