# Security Policy

## Reporting a vulnerability

Report security issues privately through **[GitHub's private vulnerability
reporting](https://github.com/tsvb/flickrino/security/advisories/new)** rather
than a public issue.

If that is unavailable to you, open a public issue containing only *"I have a
security report, please provide a contact"*, with no details, and a contact
route will be posted.

Please include the commit you built from, your macOS version, and the smallest
reproduction you can manage. There is no bounty; this is a one-developer
project.

## Supported versions

Only the latest commit on `main` is supported. There is no back-porting.

## What Flickrino protects, and how

- **Credentials** (Flickr keys and tokens, and any AI provider keys) are stored
  in your login keychain. They are redacted from error messages.
- **Deleting photos** needs an access token with `delete` permission, which you
  choose when connecting. With a `read` or `write` token, Flickr itself refuses.
- **Downloads** follow redirects only to Flickr's media hosts, and backups refuse
  to write outside the folder you chose or through symbolic links.
- **Builds** use the Hardened Runtime. The app is not sandboxed.

## Where your data goes

There is no telemetry, analytics, or crash reporting. Flickrino connects to:

- **Flickr**, for everything it does with your library.
- **Apple**, for maps and for turning coordinates into place names.
- **The AI provider you pick**, and only for photos you send for analysis. They go
  to Google Gemini, Anthropic Claude, or Apple Private Cloud Compute only if you
  select that provider. Apple On-Device and a model server running on the same Mac
  keep photos on the Mac; a server elsewhere needs HTTPS and your explicit OK.
