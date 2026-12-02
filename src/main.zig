// SPDX-License-Identifier: Apache-2.0

//! UTCBar: a macOS menu bar item that shows the current time in UTC.

const std = @import("std");
const objc = @import("objc.zig");
const clock = @import("clock.zig");
const login = @import("login.zig");

const Id = objc.Id;
const Sel = objc.Sel;
const msg = objc.msg;

const log = std.log.scoped(.utcbar);

const show_seconds_key = "ShowSeconds";
/// Set once UTCBar has turned Start at Login on by itself, or the user has
/// toggled it, so a later launch leaves the user's choice alone.
const login_item_configured_key = "LoginItemConfigured";

// NSApplicationActivationPolicyAccessory: no Dock icon, no app menu.
const activation_policy_accessory: isize = 1;
const variable_status_item_length: f64 = -1;
const control_state_on: isize = 1;
const control_state_off: isize = 0;
const font_weight_regular: f64 = 0;

/// Everything the Objective-C callbacks need. There is one menu bar item per
/// process, so global state keeps the callbacks simple.
const State = struct {
    controller: Id,
    button: Id,
    date_item: Id,
    seconds_item: Id,
    login_item: Id,
    run_loop_modes: Id,
    timer: ?Id = null,
    precision: clock.Precision,
};

var state: State = undefined;

pub fn main() !void {
    try objc.load();

    const pool = objc.poolPush();
    try setUp();
    objc.poolPop(pool);

    const app = msg(Id, try objc.class("NSApplication"), "sharedApplication", .{});
    msg(void, app, "run", .{});
}

fn setUp() !void {
    const app = msg(Id, try objc.class("NSApplication"), "sharedApplication", .{});
    msg(void, app, "setActivationPolicy:", .{activation_policy_accessory});

    const controller_class = try objc.defineClass("UTCBarController", "NSObject", &.{
        .{ .selector = "tick:", .imp = &tick, .types = "v@:@" },
        .{ .selector = "refresh:", .imp = &refresh, .types = "v@:@" },
        .{ .selector = "toggleSeconds:", .imp = &toggleSeconds, .types = "v@:@" },
        .{ .selector = "toggleLoginItem:", .imp = &toggleLoginItem, .types = "v@:@" },
        .{ .selector = "copyTimestamp:", .imp = &copyTimestamp, .types = "v@:@" },
        .{ .selector = "menuNeedsUpdate:", .imp = &menuNeedsUpdate, .types = "v@:@" },
    });
    const controller = msg(Id, msg(Id, controller_class, "alloc", .{}), "init", .{});

    // The status bar holds its items weakly, so keep this one alive for good.
    const status_bar = msg(Id, try objc.class("NSStatusBar"), "systemStatusBar", .{});
    const status_item = msg(Id, status_bar, "statusItemWithLength:", .{variable_status_item_length});
    _ = msg(Id, status_item, "retain", .{});
    const button = msg(?Id, status_item, "button", .{}) orelse return error.NoStatusItemButton;

    // Tabular digits keep the item from changing width as the time ticks.
    const ns_font = try objc.class("NSFont");
    const menu_bar_font = msg(Id, ns_font, "menuBarFontOfSize:", .{@as(f64, 0)});
    const size = msg(f64, menu_bar_font, "pointSize", .{});
    const font = msg(Id, ns_font, "monospacedDigitSystemFontOfSize:weight:", .{ size, font_weight_regular });
    msg(void, button, "setFont:", .{font});

    const menu = msg(Id, msg(Id, try objc.class("NSMenu"), "alloc", .{}), "initWithTitle:", .{objc.string("")});
    msg(void, menu, "setDelegate:", .{controller});
    const date_item = addItem(menu, "", null, "");
    addSeparator(menu);
    const seconds_item = addItem(menu, "Show Seconds", "toggleSeconds:", "s");
    msg(void, seconds_item, "setTarget:", .{controller});
    const login_item = addItem(menu, "Start at Login", "toggleLoginItem:", "");
    msg(void, login_item, "setTarget:", .{controller});
    const copy_item = addItem(menu, "Copy ISO 8601 Timestamp", "copyTimestamp:", "c");
    msg(void, copy_item, "setTarget:", .{controller});
    addSeparator(menu);
    const quit_item = addItem(menu, "Quit UTCBar", "terminate:", "q");
    msg(void, quit_item, "setTarget:", .{app});
    msg(void, status_item, "setMenu:", .{menu});

    const defaults = msg(Id, try objc.class("NSUserDefaults"), "standardUserDefaults", .{});
    const show_seconds = objc.toBool(msg(objc.BOOL, defaults, "boolForKey:", .{objc.string(show_seconds_key)}));

    state = .{
        .controller = controller,
        .button = button,
        .date_item = date_item,
        .seconds_item = seconds_item,
        .login_item = login_item,
        .run_loop_modes = try objc.constant(.foundation, "NSRunLoopCommonModes"),
        .precision = if (show_seconds) .seconds else .minutes,
    };
    setItemState(seconds_item, show_seconds);
    try enableLoginItemOnFirstLaunch(defaults);

    // Timers do not count time asleep, and the wall clock can jump, so
    // re-sync on wake and on clock changes.
    const workspace = msg(Id, try objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const workspace_center = msg(Id, workspace, "notificationCenter", .{});
    observe(workspace_center, try objc.constant(.appkit, "NSWorkspaceDidWakeNotification"));
    const default_center = msg(Id, try objc.class("NSNotificationCenter"), "defaultCenter", .{});
    observe(default_center, try objc.constant(.foundation, "NSSystemClockDidChangeNotification"));

    update();
}

fn addItem(menu: Id, title: []const u8, action: ?[*:0]const u8, key: []const u8) Id {
    const selector: ?Sel = if (action) |a| objc.sel(a) else null;
    return msg(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string(title), selector, objc.string(key) });
}

fn addSeparator(menu: Id) void {
    const separator = msg(Id, objc.class("NSMenuItem") catch unreachable, "separatorItem", .{});
    msg(void, menu, "addItem:", .{separator});
}

fn setItemState(item: Id, on: bool) void {
    msg(void, item, "setState:", .{if (on) control_state_on else control_state_off});
}

fn observe(center: Id, name: Id) void {
    msg(void, center, "addObserver:selector:name:object:", .{ state.controller, objc.sel("refresh:"), name, @as(?Id, null) });
}

fn now() f64 {
    const date = msg(Id, objc.class("NSDate") catch unreachable, "date", .{});
    return msg(f64, date, "timeIntervalSince1970", .{});
}

fn unixSeconds(t: f64) u64 {
    return @intFromFloat(@max(0, @floor(t)));
}

/// Redraw the title and schedule the next redraw just past the next boundary.
fn update() void {
    const t = now();
    var buf: [16]u8 = undefined;
    const title = clock.formatTitle(&buf, unixSeconds(t), state.precision);
    msg(void, state.button, "setTitle:", .{objc.string(title)});
    log.debug("title {s} at {d:.3}", .{ title, t });
    schedule(t);
}

fn schedule(t: f64) void {
    if (state.timer) |old| {
        msg(void, old, "invalidate", .{});
        // Autorelease rather than release: this may run inside the old
        // timer's own callback.
        _ = msg(Id, old, "autorelease", .{});
    }

    const ns_timer = objc.class("NSTimer") catch unreachable;
    const timer = msg(Id, ns_timer, "timerWithTimeInterval:target:selector:userInfo:repeats:", .{
        clock.secondsUntilNextTick(t, state.precision),
        state.controller,
        objc.sel("tick:"),
        @as(?Id, null),
        objc.fromBool(false),
    });
    // A little tolerance lets macOS coalesce wakeups.
    const tolerance: f64 = switch (state.precision) {
        .seconds => 0.05,
        .minutes => 0.5,
    };
    msg(void, timer, "setTolerance:", .{tolerance});
    _ = msg(Id, timer, "retain", .{});
    state.timer = timer;

    // Common modes keep the clock ticking while the menu is open.
    const run_loop = msg(Id, objc.class("NSRunLoop") catch unreachable, "mainRunLoop", .{});
    msg(void, run_loop, "addTimer:forMode:", .{ timer, state.run_loop_modes });
}

fn tick(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    update();
}

fn refresh(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    update();
}

fn toggleSeconds(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    const show_seconds = state.precision == .minutes;
    state.precision = if (show_seconds) .seconds else .minutes;
    setItemState(state.seconds_item, show_seconds);

    const defaults = msg(Id, objc.class("NSUserDefaults") catch unreachable, "standardUserDefaults", .{});
    msg(void, defaults, "setBool:forKey:", .{ objc.fromBool(show_seconds), objc.string(show_seconds_key) });
    update();
}

fn loginService() Id {
    const sm_app_service = objc.class("SMAppService") catch unreachable; // loaded with ServiceManagement
    return msg(Id, sm_app_service, "mainAppService", .{});
}

fn loginStatus() login.Status {
    return @fromBackingInt(@intCast(msg(isize, loginService(), "status", .{})));
}

/// `std.mem.span` of an NSString's UTF-8 bytes, valid while `s` is alive.
fn utf8(s: Id) []const u8 {
    return std.mem.span(msg([*:0]const u8, s, "UTF8String", .{}));
}

/// Register or unregister the app as a login item. Logs and returns false
/// when ServiceManagement refuses.
fn applyLoginAction(action: login.Action) bool {
    var err: ?Id = null;
    const selector: [*:0]const u8 = switch (action) {
        .register => "registerAndReturnError:",
        .unregister => "unregisterAndReturnError:",
    };
    if (objc.toBool(msg(objc.BOOL, loginService(), selector, .{&err}))) return true;
    if (err) |e| {
        log.err("{s} failed: {s}", .{ @tagName(action), utf8(msg(Id, e, "localizedDescription", .{})) });
    }
    return false;
}

fn enableLoginItemOnFirstLaunch(defaults: Id) !void {
    const configured = objc.toBool(msg(objc.BOOL, defaults, "boolForKey:", .{objc.string(login_item_configured_key)}));
    if (configured) return;

    const bundle = msg(Id, try objc.class("NSBundle"), "mainBundle", .{});
    const file_manager = msg(Id, try objc.class("NSFileManager"), "defaultManager", .{});
    const home_url = msg(Id, file_manager, "homeDirectoryForCurrentUser", .{});
    const bundle_path = utf8(msg(Id, bundle, "bundlePath", .{}));
    const home = utf8(msg(Id, home_url, "path", .{}));
    if (!login.shouldEnableOnLaunch(configured, bundle_path, home)) return;

    // Leave the flag unset on failure so the next launch tries again.
    if (!applyLoginAction(.register)) return;
    msg(void, defaults, "setBool:forKey:", .{ objc.fromBool(true), objc.string(login_item_configured_key) });
}

fn toggleLoginItem(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    const action = login.toggleAction(loginStatus());
    if (applyLoginAction(action)) {
        const defaults = msg(Id, objc.class("NSUserDefaults") catch unreachable, "standardUserDefaults", .{});
        msg(void, defaults, "setBool:forKey:", .{ objc.fromBool(true), objc.string(login_item_configured_key) });
    }
    // macOS may hold a new login item until the user allows it.
    if (action == .register and loginStatus() == .requires_approval) {
        const sm_app_service = objc.class("SMAppService") catch unreachable;
        msg(void, sm_app_service, "openSystemSettingsLoginItems", .{});
    }
}

fn copyTimestamp(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    var buf: [24]u8 = undefined;
    const stamp = clock.formatIso8601(&buf, unixSeconds(now()));
    const pasteboard = msg(Id, objc.class("NSPasteboard") catch unreachable, "generalPasteboard", .{});
    _ = msg(isize, pasteboard, "clearContents", .{});
    const string_type = objc.constant(.appkit, "NSPasteboardTypeString") catch return;
    _ = msg(objc.BOOL, pasteboard, "setString:forType:", .{ objc.string(stamp), string_type });
}

fn menuNeedsUpdate(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    var buf: [40]u8 = undefined;
    msg(void, state.date_item, "setTitle:", .{objc.string(clock.formatDate(&buf, unixSeconds(now())))});
    // Read the status each time: it can also change in System Settings.
    msg(void, state.login_item, "setState:", .{@backingInt(login.menuState(loginStatus()))});
}

test {
    _ = clock;
    _ = login;
}
