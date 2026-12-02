// SPDX-License-Identifier: Apache-2.0

//! The decisions behind Start at Login. The ServiceManagement calls live in
//! main.zig. This file has no platform dependencies, so it is tested on any
//! host with `zig build test`.

const std = @import("std");

/// SMAppServiceStatus, as returned by `-[SMAppService status]`.
pub const Status = enum(isize) {
    not_registered = 0,
    enabled = 1,
    requires_approval = 2,
    not_found = 3,
    _,
};

/// Whether the app bundle sits in /Applications or ~/Applications. An app
/// run from a disk image, a build folder or a translocated path is not
/// installed, and must not add itself to the login items.
pub fn isInstalled(bundle_path: []const u8, home: ?[]const u8) bool {
    if (isUnder(bundle_path, "/Applications")) return true;
    const h = std.mem.trimEnd(u8, home orelse return false, "/");
    if (h.len == 0) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const user_apps = std.fmt.bufPrint(&buf, "{s}/Applications", .{h}) catch return false;
    return isUnder(bundle_path, user_apps);
}

/// Whether `path` is strictly inside the directory `dir`.
fn isUnder(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len + 1 and
        std.mem.startsWith(u8, path, dir) and
        path[dir.len] == '/';
}

/// UTCBar turns Start at Login on the first time it runs from an installed
/// location. After that the choice belongs to the user, including turning it
/// off in System Settings, so `configured` stops it from happening again.
pub fn shouldEnableOnLaunch(configured: bool, bundle_path: []const u8, home: ?[]const u8) bool {
    return !configured and isInstalled(bundle_path, home);
}

pub const Action = enum { register, unregister };

/// What clicking Start at Login does for the current status. A login item
/// waiting for approval in System Settings counts as on, so the click
/// withdraws it.
pub fn toggleAction(status: Status) Action {
    return switch (status) {
        .enabled, .requires_approval => .unregister,
        else => .register,
    };
}

/// NSControlStateValue for the menu item's checkmark.
pub const MenuState = enum(isize) { mixed = -1, off = 0, on = 1 };

/// A dash marks a login item that still waits for approval.
pub fn menuState(status: Status) MenuState {
    return switch (status) {
        .enabled => .on,
        .requires_approval => .mixed,
        else => .off,
    };
}

const testing = std.testing;

test "isInstalled accepts /Applications and ~/Applications" {
    try testing.expect(isInstalled("/Applications/UTCBar.app", "/Users/ada"));
    try testing.expect(isInstalled("/Applications/Utilities/UTCBar.app", null));
    try testing.expect(isInstalled("/Users/ada/Applications/UTCBar.app", "/Users/ada"));
    try testing.expect(isInstalled("/Users/ada/Applications/UTCBar.app", "/Users/ada/"));
}

test "isInstalled rejects disk images, build folders and translocated paths" {
    try testing.expect(!isInstalled("/Volumes/UTCBar/UTCBar.app", "/Users/ada"));
    try testing.expect(!isInstalled("/Users/ada/Code/utcbar/zig-out/UTCBar.app", "/Users/ada"));
    try testing.expect(!isInstalled("/private/var/folders/xy/T/AppTranslocation/ABC/d/UTCBar.app", "/Users/ada"));
    try testing.expect(!isInstalled("/Users/ada/Applications/UTCBar.app", null));
    try testing.expect(!isInstalled("/Users/ada/Applications/UTCBar.app", ""));
    try testing.expect(!isInstalled("/Users/bob/Applications/UTCBar.app", "/Users/ada"));
    try testing.expect(!isInstalled("/ApplicationsOld/UTCBar.app", "/Users/ada"));
    try testing.expect(!isInstalled("/Applications", "/Users/ada"));
}

test "shouldEnableOnLaunch only on the first installed launch" {
    try testing.expect(shouldEnableOnLaunch(false, "/Applications/UTCBar.app", "/Users/ada"));
    try testing.expect(!shouldEnableOnLaunch(true, "/Applications/UTCBar.app", "/Users/ada"));
    try testing.expect(!shouldEnableOnLaunch(false, "/Volumes/UTCBar/UTCBar.app", "/Users/ada"));
}

test "toggleAction turns an enabled or pending login item off" {
    try testing.expectEqual(Action.unregister, toggleAction(.enabled));
    try testing.expectEqual(Action.unregister, toggleAction(.requires_approval));
    try testing.expectEqual(Action.register, toggleAction(.not_registered));
    try testing.expectEqual(Action.register, toggleAction(.not_found));
    try testing.expectEqual(Action.register, toggleAction(@fromBackingInt(@intCast(42))));
}

test "menuState checks the item only when enabled" {
    try testing.expectEqual(MenuState.on, menuState(.enabled));
    try testing.expectEqual(MenuState.mixed, menuState(.requires_approval));
    try testing.expectEqual(MenuState.off, menuState(.not_registered));
    try testing.expectEqual(MenuState.off, menuState(.not_found));
}
