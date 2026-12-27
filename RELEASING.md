# Releasing Shutterkeep

This is about the download on GitHub. For the Mac App Store, see
[APP_STORE.md](APP_STORE.md).

Shutterkeep is distributed outside the App Store as a disk image. The app and the
disk image are both signed with a Developer ID and notarized by Apple, so it
opens without a Gatekeeper warning. `Scripts/release.sh` does all of it on a
developer's Mac. No signing credentials are stored in this repository.

## One-time setup

1. **A Developer ID Application certificate** in your login keychain. It needs a
   paid Apple Developer Program membership. Create it in Xcode → Settings →
   Accounts → Manage Certificates → + → Developer ID Application. To check:

   ```sh
   security find-identity -v -p codesigning
   ```

2. **Notary credentials** in your keychain. Create an app-specific password at
   <https://account.apple.com>, then run this and enter it when asked:

   ```sh
   xcrun notarytool store-credentials PhotoDropNotary --apple-id <apple-id> --team-id <team-id>
   ```

   `PhotoDropNotary` is the profile the maintainer's apps share. To use another
   name, set `NOTARY_PROFILE` when you run the script.

3. **Rosetta**, to test the Intel half: `softwareupdate --install-rosetta`

## Releasing

1. Set `CFBundleShortVersionString` in `Resources/Info.plist` to the new version
   (`X.Y.Z`), commit it, and push it to `main`. The build number is the commit
   count, so it needs no change.
2. Optionally, rehearse. This does everything, notarization included, but builds
   from the working tree as it is and tags nothing:

   ```sh
   ./Scripts/release.sh --rehearse
   ```

3. Build the release:

   ```sh
   ./Scripts/release.sh
   ```

   It stops unless the working tree is clean and matches `main` on GitHub. It then
   runs the tests on Apple silicon and Intel, builds both, signs, notarizes, checks
   the result the way Gatekeeper treats a download, and tags the commit.
4. Open the app from `dist/Shutterkeep-X.Y.Z.dmg` and try it. The script never
   launches it, because that would open your real library.
5. Run the two commands the script printed, which push the tag and create the
   GitHub release.

## If something goes wrong

- **Notarization is refused.** The script prints Apple's answer with a submission
  ID. `xcrun notarytool log <id> --keychain-profile PhotoDropNotary` says why.
- **You need to redo a release that isn't published yet.** Delete the local tag
  with `git tag -d vX.Y.Z` and run the script again.
