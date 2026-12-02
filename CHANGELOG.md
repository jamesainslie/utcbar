# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.1] - 2026-12-02

### Changed

- Releases are built, signed and notarized on Linux by `zig build release`, then checked on a Mac with `codesign`, `stapler` and `spctl` before the workflow publishes them. [macpack](https://github.com/yaklabco/macpack) merges the universal binary and makes the disk image. [rcodesign](https://github.com/indygreg/apple-platform-rs) signs and notarizes. `build.zig.zon` pins both.
- `zig build package` makes an unsigned universal disk image on any host. On a Mac, `zig build verify-package` mounts it and checks it.
- Releases are signed with the Developer ID certificate in `macos/developer-id-application.pem` and the private key from the `.p12` secret.
- `build.zig.zon` is the only place the version is set. The build writes it into `Info.plist` and derives `CFBundleVersion` from it.
- Classes and constants used after launch are resolved once at startup. The tick reads the clock with `clock_gettime` and formats the title without a calendar conversion.
- `Id`, `Sel` and `Class` are distinct types, and the formatters take fixed-size buffers sized for five-digit years.
- `zig build -Dtarget=<non-macOS>` reports a build failure instead of panicking, and `zig build test` runs with any target.
- CI checkouts no longer persist credentials, and superseded pull request runs are cancelled.

### Removed

- The shell scripts in `scripts/`. Their work moved into `build.zig` and a tested Zig tool, `tools/release.zig`.

### Fixed

- A release fails instead of publishing a disk image that was not signed and notarized. It also fails before signing anything if the tag, `build.zig.zon` and the changelog disagree.
- A native `zig build` on a Mac now targets macOS 13, matching `LSMinimumSystemVersion`, instead of the build host's version.
- Each timer and menu callback runs in its own autorelease pool, so per-tick objects are freed even when the app receives no events.
- Copy ISO 8601 Timestamp no longer risks clearing the pasteboard without writing to it.

## [0.2.0] - 2026-12-02

### Added

- Start at Login menu item. On its first launch from `/Applications` or `~/Applications`, UTCBar adds itself to the login items with `SMAppService`. After that the choice stays with the user, whether made in the menu or in System Settings.

## [0.1.0] - 2026-12-01

### Added

- Menu bar item that shows the current time in UTC as `HH:MM UTC`. Tabular digits keep its width fixed as the time changes.
- Menu with the full UTC date, a Show Seconds toggle that is remembered between launches, Copy ISO 8601 Timestamp, and Quit.
- Redraws just after each minute or second boundary instead of polling, and re-syncs after the Mac wakes or the system clock changes.
- Runs as an accessory app with no Dock icon.
- Universal build for Apple Silicon and Intel Macs running macOS 13 or later.
- `scripts/package.sh`, which builds a signed and notarized drag-to-install disk image.
- GitHub Actions workflow that tests and builds on Linux and macOS.
- Release workflow: pushing a `v*` tag builds, signs and notarizes the disk image and publishes it as a GitHub release, with notes from this changelog.

[Unreleased]: https://github.com/jamesainslie/utcbar/compare/v0.2.1...HEAD
[0.2.1]: https://github.com/jamesainslie/utcbar/releases/tag/v0.2.1
[0.2.0]: https://github.com/jamesainslie/utcbar/releases/tag/v0.2.0
[0.1.0]: https://github.com/jamesainslie/utcbar/releases/tag/v0.1.0
