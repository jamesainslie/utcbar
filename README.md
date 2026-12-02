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

You need Zig 0.17.1. Xcode, the macOS SDK and Apple's command line tools are not required. Every step below runs on Linux too, except the `verify` checks, which use Apple's tools on a Mac.

```sh
zig build test           # run the unit tests
zig build -Drelease      # build zig-out/UTCBar.app
open zig-out/UTCBar.app
```

On a Mac the build targets that Mac's architecture at macOS 13. On Linux or Windows it cross-compiles for Apple Silicon. Add `-Dtarget=x86_64-macos` for an Intel build.

`build.zig.zon` holds the version. The build writes it into `Info.plist` from the template in `macos/Info.plist`. `CFBundleVersion` is derived from it as `major * 10000 + minor * 100 + patch`, so it grows with every release.

### Package

```sh
zig build package        # zig-out/dist/UTCBar-<version>.dmg and its .sha256
```

This builds the app for Apple Silicon and Intel and merges the two into a universal binary. It then lays out `UTCBar.app` and wraps it in a drag-to-install disk image with an Applications shortcut. The image is not signed. [macpack](https://github.com/yaklabco/macpack) does the merging and makes the disk image, and `build.zig.zon` pins it.

On a Mac, `zig build package verify-package` also mounts the image and checks it with `hdiutil`, `lipo` and `plutil`.

### Sign and notarize

```sh
zig build release -Dtag=v0.3.0
```

This does what `package` does and also signs and notarizes. It signs the app with your Developer ID and the hardened runtime, builds the disk image around the signed app and signs the image. It then submits the image to Apple's notary service and staples the ticket. [rcodesign](https://github.com/indygreg/apple-platform-rs) does the signing and notarizing. `build.zig.zon` pins rcodesign 0.29.0 for Linux and macOS, and the build fetches the copy for your machine on first use.

The step fails before signing anything unless the tag matches `.version` in `build.zig.zon` and `CHANGELOG.md` has a section for it. It also fails if any of these environment variables is missing, so it never produces an image that is unsigned or not notarized:

| Variable | Contents |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Base64 of a `.p12` export of the Developer ID Application certificate and its private key |
| `DEVELOPER_ID_P12_PASSWORD` | Password of that `.p12` |
| `NOTARY_API_KEY` | App Store Connect API key (`.p8` contents) with access to the notary service |
| `NOTARY_API_KEY_ID` | ID of that key |
| `NOTARY_ISSUER_ID` | Issuer ID of the App Store Connect team |

The public half of the Developer ID certificate is checked in as `macos/developer-id-application.pem`, and rcodesign signs with it. The `.p12` supplies only the private key, because rcodesign would otherwise sign with the last certificate in the `.p12`, which is Apple's intermediate CA when the export includes the chain. Replace the file when the certificate is renewed. It expires on 20 August 2031.

The build writes the secrets for rcodesign into an owner-only temporary directory and removes it when each step finishes. Output goes to `zig-out/dist`, and that version's changelog section goes to `zig-out/release-notes.md`. On a Mac, `zig build verify-release` checks the signed image and the app inside it with `codesign`, `stapler` and `spctl`.

### Release

The [Release workflow](.github/workflows/release.yml) publishes releases. To cut one:

1. Set the new version in `build.zig.zon`.
2. Add a `## [x.y.z] - YYYY-MM-DD` section to `CHANGELOG.md`.
3. Merge, then tag the merge commit and push the tag:

   ```sh
   git tag v0.3.0
   git push origin v0.3.0
   ```

The workflow runs `zig build release` on Linux with the secrets above, which live in the repository's `release` environment. Only `v*` tags can use that environment. A Mac then runs `zig build verify-release` on the result. Only after that passes does the workflow publish a GitHub release, with the disk image, its SHA-256 file and that version's changelog section as the notes. A tag with a suffix, such as `v0.3.0-rc.1`, publishes a prerelease.

## How it works

UTCBar talks to AppKit through the Objective-C runtime instead of linking against Apple's frameworks:

- `src/objc.zig` opens `libobjc`, Foundation and AppKit with `dlopen` at launch. It sends messages through `objc_msgSend`, cast to the exact C signature of each call. Because nothing links against an Apple SDK, Zig can build the app on any host.
- `src/main.zig` creates the status item and its menu. It registers a small `UTCBarController` class at runtime to receive timer, menu and notification callbacks. One-shot timers run in the common run loop modes, so the clock keeps ticking while the menu is open.
- `src/clock.zig` formats the time and date and works out when the next tick is due. It has no platform code, so its tests run anywhere.

## License

UTCBar is licensed under the [Apache License 2.0](LICENSE).
