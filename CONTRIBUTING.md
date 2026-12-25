# Contributing

Bug reports and focused pull requests are welcome. For anything large, open an
issue first so the approach can be agreed on.

## Building and testing

You need macOS 15 or later to run the app, and Xcode 27 to build it.

```sh
swift build
swift test
./Scripts/build-app.sh   # builds dist/Flickrino.app
```

CI runs the tests and builds the app on every pull request. It skips the
`PerformanceRegressionTests` suite, whose time limits assume a development Mac,
so run that one locally if you change indexing, duplicates, tags, or backups.

## Ground rules

- **Tests never touch a real account, keychain, or library.** Create the model
  with `AppModel(libraryIndex: LibraryIndex(inMemory: true))` and a fake Flickr
  session. Never call `loadCredentials`, `adopt`, or `signOut` in a test.
- **A change to anything that writes, uploads, backs up, or deletes needs a test**
  that fails without it.
- **No third-party dependencies.**
- `FlickrKit` has no UI code. Swift 6 strict concurrency stays on.
- Use American English in code, comments, and interface text.
- Never commit credentials, and use made-up values in tests.

## Releases

The maintainer builds, signs, and notarizes releases. See
[RELEASING.md](RELEASING.md).
