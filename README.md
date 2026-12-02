# UTCBar

[![CI](https://github.com/jamesainslie/utcbar/actions/workflows/ci.yml/badge.svg)](https://github.com/jamesainslie/utcbar/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

UTCBar puts the current time in UTC in your Mac's menu bar.

```text
14:05 UTC
```

It is a single universal binary of about 300 KB, written in [Zig](https://ziglang.org). It has no Dock icon, no settings window, and no network access.

## Install

1. Download `UTCBar-<version>.dmg` from the [latest release](https://github.com/jamesainslie/utcbar/releases/latest).
2. Open the disk image and drag **UTCBar** onto **Applications**.
3. Open UTCBar from Applications. macOS asks once whether to open an app downloaded from the internet. The app is signed with a Developer ID and notarized by Apple, so the prompt names the developer.

UTCBar needs macOS 13 Ventura or later and runs natively on Apple Silicon and Intel Macs.

UTCBar starts when you log in. The first time it runs from `/Applications` or `~/Applications`, it adds itself to **System Settings > General > Login Items**. To stop that, turn off **Start at Login** in its menu. It never re-adds itself after you turn it off, whether you do it in the menu or in System Settings. A copy run from the disk image or a build folder does not add itself.

To verify a download, compare it with the `.sha256` file published next to it:

```sh
shasum -a 256 -c UTCBar-0.1.0.dmg.sha256
```

## Use

Click the time to open the menu:

| Item | What it does |
| --- | --- |
| Date | Shows the full UTC date, such as `Tuesday, 1 December 2026` |
| Show Seconds | Switches between `14:05 UTC` and `14:05:09 UTC`. UTCBar remembers the choice |
| Start at Login | Adds UTCBar to or removes it from your login items. A dash means macOS is waiting for you to allow it in System Settings |
| Copy ISO 8601 Timestamp | Copies the current time, such as `2026-12-01T14:05:09Z` |
| Quit UTCBar | Quits the app |

UTCBar redraws just after each minute boundary, or each second with seconds turned on. It does not poll. It also re-syncs when the Mac wakes from sleep and when the system clock changes.

To uninstall, turn off **Start at Login**, quit UTCBar and move it from Applications to the Trash. Its saved settings are the seconds toggle and a note that it has set up the login item, which you can remove with `defaults delete io.github.jamesainslie.utcbar`.

## Build from source

You need Zig 0.17.1. Xcode and the macOS SDK are not required.

```sh
zig build test           # run the unit tests
zig build -Drelease      # build zig-out/UTCBar.app
open zig-out/UTCBar.app
```

On a Mac the build targets that Mac's architecture at macOS 13. On Linux or Windows it cross-compiles for Apple Silicon. Add `-Dtarget=x86_64-macos` for an Intel build.

### Package a release

`scripts/package.sh` runs on macOS. It builds both architectures and merges them into a universal binary with `lipo`. It then signs the app and wraps it in a disk image with an Applications shortcut. With a Developer ID it signs the app with the hardened runtime and also signs the disk image. With notary credentials as well, it notarizes the image and staples the ticket.

```sh
export CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
export NOTARY_PROFILE=my-notary-profile   # from `xcrun notarytool store-credentials`
./scripts/package.sh                       # writes dist/UTCBar-<version>.dmg and .sha256
```

Instead of `NOTARY_PROFILE` you can set `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_P8_PATH` to use an App Store Connect API key. Without `CODESIGN_IDENTITY` the script signs ad-hoc and skips notarization. CI builds an image that way on every pull request. Set `REQUIRE_NOTARIZATION=1` to make the script fail instead of skipping notarization. The Release workflow sets it.

### Release

The [Release workflow](.github/workflows/release.yml) publishes releases. To cut one:

1. Set the new version in `macos/Info.plist` (`CFBundleShortVersionString`, and bump `CFBundleVersion`) and in `build.zig.zon`.
2. Add a `## [x.y.z] - YYYY-MM-DD` section to `CHANGELOG.md`.
3. Merge, then tag the merge commit and push the tag:

   ```sh
   git tag v0.2.0
   git push origin v0.2.0
   ```

The workflow checks that the tag matches both version fields and the changelog. It runs the tests, then builds, signs and notarizes the disk image. It publishes a GitHub release with the image, its SHA-256 file, and that version's changelog section as the notes. A tag with a suffix, such as `v0.2.0-rc.1`, publishes a prerelease.

The workflow signs with secrets stored in the repository's `release` environment, which only `v*` tags can use:

| Secret | Contents |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Base64 of a `.p12` export of the Developer ID Application certificate and its private key |
| `DEVELOPER_ID_P12_PASSWORD` | Password of that `.p12` |
| `NOTARY_API_KEY` | App Store Connect API key (`.p8` contents) with access to the notary service |
| `NOTARY_API_KEY_ID` | ID of that key |
| `NOTARY_ISSUER_ID` | Issuer ID of the App Store Connect team |

## How it works

UTCBar talks to AppKit through the Objective-C runtime instead of linking against Apple's frameworks:

- `src/objc.zig` opens `libobjc`, Foundation and AppKit with `dlopen` at launch. It sends messages through `objc_msgSend`, cast to the exact C signature of each call. Because nothing links against an Apple SDK, Zig can build the app on any host.
- `src/main.zig` creates the status item and its menu. It registers a small `UTCBarController` class at runtime to receive timer, menu and notification callbacks. One-shot timers run in the common run loop modes, so the clock keeps ticking while the menu is open.
- `src/clock.zig` formats the time and date and works out when the next tick is due. It has no platform code, so its tests run anywhere.

## License

UTCBar is licensed under the [Apache License 2.0](LICENSE).
