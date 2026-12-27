# Contributing

Bug reports and focused pull requests are welcome. For anything large, open an
issue first so the approach can be agreed on.

## Building and testing

You need macOS 15 or later to run the app, and Xcode 27 to build it.

```sh
swift build
swift test
./Scripts/build-app.sh   # builds dist/Shutterkeep.app
```

To try the app in the App Sandbox, which the Mac App Store requires, build it with
`SANDBOX=1 ./Scripts/build-app.sh`. The result, `dist/Shutterkeep-Sandbox.app`, keeps
its own library, settings, and credentials, so you have to connect it to Flickr
separately. Releases on GitHub are not sandboxed.

There is no hosted CI, so please run every check before you open a pull request:

```sh
./Scripts/check.sh
```

It runs all the tests, builds the app, and verifies its signature. To run it
automatically before each push, turn on the hook once per clone:

```sh
git config core.hooksPath .githooks
```

The speed tests have time limits that assume an idle Apple silicon Mac. If only
those fail, close what else is running and try again.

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
